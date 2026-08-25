import AppKit

/// Fusion voice coordinator for voice AND typed input.
///
/// Pipeline:
///   utterance → pending-gate → IntentParser (command fast path)
///            → Fusion LLM router (command | dictate | converse | clarify)
///            → SafetyGate → WindowManager tools → SpeechFeedback (selected TTS)
///
/// Conversation tools (`status`, `show_all`, focus/open/send via intents) are
/// the only side effects — the LLM never writes a PTY itself.
///
/// Realtime duplex (Qwen Omni) is intentionally not wired here yet; if added,
/// it may only power the **converse** lane and must still exit through
/// SafetyGate for any mutating action.
///
/// Voice-specific pre-processing (TTS echo guard, cut-off fragment memory,
/// task rewrite) stays in the voice entry; everything downstream is
/// modality-agnostic via InputSource + FeedbackChannel.
final class VoiceCoordinator {
    private let windowManager: WindowManager
    private let speechController: SpeechController
    private var config: AppConfig

    /// Drives the menu checkmark / bar mic state.
    var onListeningChanged: ((Bool) -> Void)?
    /// Bar placeholder feed — fired AFTER the echo guard, so a dropped TTS
    /// echo never becomes the visible transcript.
    var onVoiceTranscript: ((String) -> Void)?
    /// AppDelegate owns the shared visual/audio feedback session. Keeping the
    /// hook here preserves the coordinator's testable voice preprocessing.
    var onVoiceCommand: ((String) -> Void)?
    /// Grok Realtime owns its own pending slot. Typed Yes/No in the dock
    /// reaches that slot through this hook instead of being rejected as a
    /// foreign confirmation.
    var onExternalConfirmationAnswer: ((GrokConfirmationDecision) -> Bool)?
    /// Mission Control / sticky note are AppDelegate overlays. Opening them
    /// must not go through MCP or the peer inbox.
    var onShowDesk: ((WorkspaceDeskPage) -> Void)?

    // MARK: Pending confirmation (spec Sicherheitsmodell)

    private struct PendingAction {
        enum Kind {
            case sendPeer(
                id: String,
                name: String,
                text: String,
                conversationID: String?,
                replyToID: String?,
                alreadyRewritten: Bool
            )
            case boardAssign(id: String, name: String, text: String)
            case close(id: String, name: String)
        }
        let kind: Kind
        /// The rewrite decision belongs to the TEXT's origin, not the
        /// confirmation's — a typed task confirmed by spoken "ja" still
        /// skips the rewrite.
        let source: InputSource
        /// The original command session. A confirmation answer must advance
        /// this entry instead of creating a second, detached history row.
        let feedback: FeedbackChannel

        init(kind: Kind, source: InputSource, feedback: FeedbackChannel = SilentFeedbackChannel()) {
            self.kind = kind
            self.source = source
            self.feedback = feedback
        }
    }

    private let confirmationCoordinator: ConfirmationCoordinator
    private var pendingAction: PendingAction?
    /// The coordinator is shared with Grok Realtime and the user bridge.  A
    /// Fusion instance therefore reports the global slot, not just its local
    /// action payload.
    private var confirmationHandle: ConfirmationCoordinator.Handle?
    private var confirmationPreparationFeedback: FeedbackChannel?
    var hasPendingConfirmation: Bool { confirmationCoordinator.hasPending }
    var isAwaitingConfirmation: Bool { pendingAction != nil }

    // MARK: Conversation state

    /// Bumped on every dispatch — a newer utterance drops in-flight routes.
    private var routeGeneration = 0
    private var lastIncomplete: String?
    private var lastExchange: (user: String, app: String)?
    /// Per-target send chains keep tasks for the same agent in order.
    private var sendChains: [String: Task<Void, Never>] = [:]

    private var bargeInMonitor: Any?

    deinit {
        if let bargeInMonitor { NSEvent.removeMonitor(bargeInMonitor) }
    }

    init(
        windowManager: WindowManager,
        config: AppConfig,
        confirmationCoordinator: ConfirmationCoordinator = ConfirmationCoordinator()
    ) {
        self.windowManager = windowManager
        self.config = config
        self.confirmationCoordinator = confirmationCoordinator
        self.speechController = SpeechController(config: config)
        speechController.onTranscript = { [weak self] result in
            self?.handle(result)
        }
        speechController.onStateChange = { [weak self] listening in
            self?.onListeningChanged?(listening)
        }
        speechController.voiceInputEnabled = config.voiceInterfaceEnabled

        // Barge-in: pressing Control immediately stops the app's speaking and
        // drops any in-flight router verdict or pending confirmation, so the
        // user can always cut in.
        bargeInMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting(.capsLock)
            if flags.contains(.control), let self {
                self.windowManager.speech.interrupt()
                self.routeGeneration += 1
                // Deliberately NOT clearing the pending gate here: pressing
                // Control is how the user ANSWERS a confirmation question —
                // dispatch() classifies "ja"/"nein" against the gate, and a
                // genuinely new utterance clears it via the .unclear branch
                // (bounded by the 20s TTL regardless).
            }
            return event
        }

    }

    func toggleDictation() {
        speechController.toggle()
    }

    func cancelVoiceInput() {
        speechController.cancel()
    }

    var isAvailable: Bool {
        speechController.available
    }

    /// Settings changes apply to the next command immediately; no restart is
    /// required to enter or leave the explicit YOLO confirmation mode.
    func setConfirmationMode(_ mode: String) {
        guard AppConfig.confirmationModes.contains(mode) else { return }
        config.confirmMode = mode
        clearPending()
    }

    /// Full config hot-reload after Settings (keys, TTS, routing flags).
    func applyConfig(_ config: AppConfig) {
        self.config = config
        speechController.applyConfig(config)
        speechController.voiceInputEnabled = config.voiceInterfaceEnabled
        if !config.voiceInterfaceEnabled {
            speechController.cancel()
        }
    }

    /// Fusion capture is independent of the Voice settings page once Voice
    /// is on. Realtime still turns this off so Control cannot start a second
    /// microphone next to the WebSocket session.
    func setVoiceCaptureEnabled(_ enabled: Bool) {
        speechController.voiceInputEnabled = enabled && config.voiceInterfaceEnabled
        if !speechController.voiceInputEnabled {
            speechController.cancel()
        }
    }

    /// Board-path SafetyGate for the explicit compatibility commands.
    /// Does not deliver until the user confirms (same singular confirmation slot).
    @discardableResult
    func dispatchBridgedBoardAssign(targetName: String, text: String) -> Bool {
        let feedback = windowManager.speech
        guard !hasPendingConfirmation else {
            feedback.commandFailed("A security-sensitive action is already being processed or confirmed.")
            feedback.respond("A security-sensitive action is already being processed or confirmed.")
            return false
        }
        guard let target = windowManager.agentRecord(idOrName: targetName) else {
            feedback.commandFailed("The target agent is no longer open.")
            feedback.respond("The target agent is no longer open.")
            return false
        }
        guard !config.bypassesConfirmations else {
            do {
                _ = try windowManager.assignBoardTask(
                    toNameOrID: target.id,
                    text: text,
                    assignedBy: "user",
                    authority: .user
                )
                feedback.commandComplete("Sent task to \(target.name)", targetName: target.name)
                feedback.respond("Sent task to \(target.name)")
                return true
            } catch {
                feedback.commandFailed("Could not deliver task to \(target.name).", targetName: target.name)
                feedback.respond("Could not deliver task to \(target.name).")
                return false
            }
        }
        let quoted = "«\(text)»"
        return ask(
            PendingAction(kind: .boardAssign(id: target.id, name: target.name, text: text), source: .typed),
            question: "This would send \(quoted) as a board task to \(target.name). Should I send it?",
            feedback: feedback
        )
    }

    /// User-capability bridge sends use the same final-text SafetyGate as the
    /// typed/Fusion path. Agent-to-agent bridge sends intentionally bypass this
    /// user gate and continue through WindowManager's peer authority path.
    @discardableResult
    func dispatchBridgedPeerSend(
        targetName: String,
        text: String,
        conversationID: String?,
        replyToID: String?
    ) -> Bool {
        guard let target = windowManager.agentRecord(idOrName: targetName) else {
            return false
        }
        guard SafetyGate.requiresConfirmationForUserMutation(
            text: text,
            confirmationMode: config.confirmMode,
            bypassesConfirmations: config.bypassesConfirmations
        ) else {
            return false
        }
        let feedback = windowManager.speech
        return ask(
            PendingAction(
                kind: .sendPeer(
                    id: target.id,
                    name: target.name,
                    text: text,
                    conversationID: conversationID,
                    replyToID: replyToID,
                    alreadyRewritten: true
                ),
                source: .typed
            ),
            question: "This would send \u{AB}\(text)\u{BB} as a peer message to \(target.name). Should I send it?",
            feedback: feedback
        )
    }

    // MARK: Voice entry (pre-processing only)

    private func handle(_ result: Result<String, SpeechController.SpeechFailure>) {
        let speech = windowManager.speech
        switch result {
        case .failure(let failure):
            PaintADELog.failure("Voice", "transcription failed", error: failure)
            speech.speak(message(for: failure))
        case .success(let transcript):
            PaintADELog.sensitive("Voice", "transcript received", value: transcript)
            // Echo guard stays VOICE-ONLY — applying it to typed input would
            // silently drop a user typing back "Chase ist fertig".
            if speech.wasSpeakingRecently(within: 1.0),
               let lastUtterance = speech.lastUtterance,
               EchoGuard.isEcho(transcript: transcript, spoken: lastUtterance) {
                PaintADELog.event("Voice", "dropped apparent TTS echo")
                return
            }
            onVoiceTranscript?(transcript)
            if let onVoiceCommand {
                onVoiceCommand(transcript)
            } else {
                dispatch(transcript, source: .voice, feedback: speech)
            }
        }
    }

    private func message(for failure: SpeechController.SpeechFailure) -> String {
        switch failure {
        case .micDenied:
            return "Microphone access is not enabled. Allow it in System Settings."
        case .speechAuthDenied:
            return "Speech recognition access is not enabled. Allow it in System Settings."
        case .recognizerUnavailable:
            return "Speech recognition is currently unavailable."
        case .noSpeech:
            return "I didn’t understand that. Please try again."
        case .network:
            return "Network error during transcription. Please try again."
        }
    }

    // MARK: Shared dispatch (voice + typed)

    func dispatch(_ raw: String, source: InputSource, feedback: FeedbackChannel) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return } // empty Enter must never type ""
        routeGeneration += 1

        // (1) Pending-gate answer FIRST: typed "ja" must confirm a pending
        // action, not fall through to the chat fallback (which would type
        // "ja" into an agent's terminal while the gate dangles). Both
        // modalities may answer a gate raised by the other.
        if pendingAction != nil {
            switch SafetyGate.classifyConfirmation(trimmed) {
            case .yes:
                let action = pendingAction
                clearPending()
                if let action {
                    let actionFeedback: FeedbackChannel = action.source == source
                        ? action.feedback
                        : CompositeFeedbackChannel([action.feedback, feedback])
                    perform(action, feedback: actionFeedback)
                }
                return
            case .no:
                let action = pendingAction
                clearPending()
                action?.feedback.commandCancelled("Confirmation declined")
                action?.feedback.respond("Okay, I won’t do that.")
                if let action, action.source != source { feedback.respond("Okay, I won’t do that.") }
                return
            case .unclear:
                // Ambiguous is not consent: clear the gate, do NOT let the
                // ambiguous text fall through to the parser/router/typed
                // fallback (it could end up typed into a live PTY).
                let action = pendingAction
                clearPending()
                let message = "That was not a clear yes or no — nothing was executed for safety. Please say what you want again."
                action?.feedback.commandCancelled("No clear confirmation")
                action?.feedback.respond(message)
                if let action, action.source != source { feedback.respond(message) }
                return
            }
        }

        if confirmationCoordinator.hasPending {
            let decision = GrokConfirmationGate.decisionFromTypedUtterance(trimmed)
            if onExternalConfirmationAnswer?(decision) == true {
                return
            }
            feedback.commandFailed("Another safety confirmation is already pending.")
            feedback.respond("Another safety confirmation is already pending. Please wait for it to finish.")
            return
        }

        // (2) Parser (shared) — Fusion command / smalltalk fast path.
        let knownNames = windowManager.visibleAgents().map { $0.name }
        switch IntentParser.parseResult(trimmed, knownNames: knownNames) {
        case .intent(let intent):
            lastIncomplete = nil
            PaintADELog.event("Fusion", "lane=command source=parser")
            execute(intent, transcript: trimmed, source: source, feedback: feedback)
            return
        case .smallTalk(let kind):
            lastIncomplete = nil
            lastExchange = (trimmed, "smalltalk")
            PaintADELog.event("Fusion", "lane=converse source=parser-canned")
            feedback.commandComplete(CannedReplies.reply(for: kind))
            feedback.respond(CannedReplies.reply(for: kind))
            return
        case .incomplete:
            // Fragment memory drives SPOKEN completion only.
            if source == .voice { lastIncomplete = trimmed }
            PaintADELog.event("Fusion", "lane=clarify source=parser-incomplete")
            feedback.commandComplete(CannedReplies.incompleteReply)
            feedback.respond(CannedReplies.incompleteReply)
            return
        case .none:
            break
        }

        // (3) TYPED-ONLY provider shortcut — positioned after the parser so
        // "sag chase codex" (parses as sendTask) can never open a window;
        // the shortcut only sees bare tokens the parser rejected.
        if source == .typed, let provider = ProviderShortcut.resolve(trimmed) {
            let name = windowManager.openWindow(for: provider)
            feedback.commandComplete("\(name) started", targetName: name)
            feedback.respond("\(name) started")
            return
        }

        // (4) Router (routes .unknown into speakBack / typedFallback).
        if config.llmRouting && config.usesGroq {
            routeAsync(trimmed, source: source, feedback: feedback)
            return
        }

        // (5) Offline end of the line.
        switch source {
        case .voice:
            speakBack(trimmed, feedback: feedback)
        case .typed:
            typedFallback(trimmed, feedback: feedback)
        }
    }

    private func typedFallback(_ text: String, feedback: FeedbackChannel) {
        // A bare confirmation word with nothing pending must never be sent.
        if SafetyGate.classifyConfirmation(text) != .unclear {
            feedback.commandFailed("No confirmation is pending.")
            feedback.respond("No confirmation is pending.")
            return
        }
        let agents = windowManager.visibleAgents()
        var target: String? = windowManager.lastFocused
        if let focused = target, !agents.contains(where: { $0.name == focused }) {
            target = nil
        }
        if target == nil, agents.count == 1 {
            target = agents[0].name
        }
        guard let target else {
            feedback.commandFailed("That did not match a command, and no agent is focused.")
            feedback.respond("That did not match a command, and no agent is focused.")
            return
        }
        sendWithGate(target: target, text: text, source: .typed, feedback: feedback)
    }

    /// Resolve a spoken/typed name to an open window (exact, then fuzzy). If
    /// nothing matches and exactly one agent is visible on this project page,
    /// assume that one. Named agents on other project pages still resolve
    /// through `resolveAgentName` and may switch the project on focus.
    private func resolve(_ name: String, allowSoleVisibleFallback: Bool = true) -> String? {
        if let match = windowManager.resolveAgentName(name) { return match }
        guard allowSoleVisibleFallback else { return nil }
        let agents = windowManager.visibleAgents()
        return agents.count == 1 ? agents[0].name : nil
    }

    /// Honest missing-target copy: pool names like Rocky are always parseable,
    /// but only open windows can receive tasks — say who is actually there.
    private func missingAgentMessage(_ name: String) -> String {
        let open = windowManager.agents().map(\.name)
        if open.isEmpty {
            return "\(name) is not open — no agents are running. Try: Open Codex as \(name)."
        }
        let list = open.joined(separator: ", ")
        return "\(name) is not open. Open agents: \(list)."
    }

    private func execute(_ intent: VoiceIntent, transcript: String, source: InputSource, feedback: FeedbackChannel) {
        switch intent {
        case .open(let providerID, let name):
            let provider = (providerID.flatMap { Provider.resolve(id: $0) }) ?? providers[0]
            // openWindow speaks "{name} gestartet" (duplicates get a suffix).
            let openedName = windowManager.openWindow(for: provider, requestedName: name)
            feedback.commandComplete("\(openedName) started", targetName: openedName)
            if source == .typed { feedback.respond("\(openedName) started") }

        case .openBrowser:
            windowManager.openBrowser()
            feedback.commandComplete("Browser opened")
            feedback.respond("Browser opened")

        case .showDesk(let page):
            onShowDesk?(page)
            let detail: String
            switch page {
            case .team: detail = "Mission Control opened"
            case .memory: detail = "Notes opened"
            case .progress: detail = "Checklist opened"
            case .note: detail = "Sticky note opened"
            }
            feedback.commandComplete(detail)
            feedback.respond(detail)

        case .remember(let text):
            do {
                let entry = try windowManager.saveUserMemoryNote(text)
                onShowDesk?(.memory)
                let title = WorkspaceDesk.displayTitle(forKey: entry.key)
                feedback.commandComplete("Saved note \(title)")
                feedback.respond("Saved note \(title)")
            } catch let error as PeerMessagingError {
                let message: String
                switch error {
                case .invalidArgs(let detail): message = detail
                case .persistence: message = "Memory is temporarily unavailable."
                default: message = "Note could not be saved."
                }
                feedback.commandFailed(message)
                feedback.respond(message)
            } catch {
                feedback.commandFailed("Note could not be saved.")
                feedback.respond("Note could not be saved.")
            }

        case .focus(let name):
            if isNegated(transcript) {
                feedback.commandCancelled("Focus unchanged")
                feedback.respond("Okay, I won’t do that.")
            } else if let target = resolve(name), windowManager.focus(name: target) {
                feedback.commandComplete("\(target) is the primary focus card", targetName: target)
                feedback.respond("\(target) is the primary focus card")
            } else {
                feedback.commandFailed(missingAgentMessage(name))
                feedback.respond(missingAgentMessage(name))
            }

        case .sendTask(let name, let text):
            if isNegated(transcript) {
                feedback.commandCancelled("Task not sent")
                feedback.respond("Okay, I won’t do that.")
            } else if let target = resolve(name) {
                sendWithGate(target: target, text: text, source: source, feedback: feedback)
            } else {
                feedback.commandFailed(missingAgentMessage(name))
                feedback.respond(missingAgentMessage(name))
            }

        case .sendTaskToFocused(let text):
            let agents = windowManager.visibleAgents()
            var target: String? = windowManager.lastFocused
            if let focused = target, !agents.contains(where: { $0.name == focused }) {
                target = nil
            }
            if target == nil, agents.count == 1 {
                target = agents[0].name
            }
            if isNegated(transcript) {
                feedback.commandCancelled("Task not sent")
                feedback.respond("Okay, I won’t do that.")
            } else if let target {
                sendWithGate(target: target, text: text, source: source, feedback: feedback)
            } else {
                feedback.commandFailed("Which agent should receive the task?")
                feedback.respond("Which agent should receive the task?")
            }

        case .close(let name):
            if isNegated(transcript) {
                feedback.commandCancelled("Agent not closed")
                feedback.respond("Okay, I won’t do that.")
            } else if let target = resolve(name, allowSoleVisibleFallback: false) {
                if config.bypassesConfirmations {
                    let closed = windowManager.closeAgent(named: target)
                    feedback.commandState(
                        closed ? .completed : .failed,
                        detail: closed ? "\(target) closed" : "\(target) could not be closed",
                        targetName: target
                    )
                    if source == .typed {
                        feedback.respond(closed ? "\(target) closed" : "\(target) could not be closed")
                    }
                } else {
                    guard let record = windowManager.agentRecord(idOrName: target) else {
                        feedback.commandFailed("The agent is no longer open.")
                        feedback.respond("The agent is no longer open.")
                        return
                    }
                    ask(PendingAction(kind: .close(id: record.id, name: record.name), source: source),
                        question: "Close \(target)? This will stop its process.",
                        feedback: feedback)
                }
            } else {
                feedback.commandFailed(missingAgentMessage(name))
                feedback.respond(missingAgentMessage(name))
            }

        case .status(let name):
            reportStatus(name: name, feedback: feedback)

        case .showAll:
            _ = windowManager.exitFocusMode()
            reportStatus(name: nil, feedback: feedback)

        case .setLead(let name):
            _ = name
            feedback.commandFailed(BoardCompatibility.leadVoiceRefusal)
            feedback.respond(BoardCompatibility.leadVoiceRefusal)

        case .boardCollect(let name):
            _ = name
            feedback.commandFailed(BoardCompatibility.collectVoiceRefusal)
            feedback.respond(BoardCompatibility.collectVoiceRefusal)

        case .boardStatus:
            feedback.commandFailed(BoardCompatibility.statusVoiceRefusal)
            feedback.respond(BoardCompatibility.statusVoiceRefusal)

        case .boardUserResult(let name, let status, let text):
            _ = (name, status, text)
            feedback.commandFailed(BoardCompatibility.resultVoiceRefusal)
            feedback.respond(BoardCompatibility.resultVoiceRefusal)
        }
    }

    // MARK: Safety gate

    /// Deliver an already-composed user task without re-parsing it. Sticky
    /// notes and other desk surfaces must use this so words like "to" in the
    /// note cannot be sliced by IntentParser.
    func sendUserTask(to name: String, text: String, source: InputSource, feedback: FeedbackChannel) {
        sendWithGate(target: name, text: text, source: source, feedback: feedback)
    }

    private func sendWithGate(target: String, text: String, source: InputSource, feedback: FeedbackChannel) {
        send(target: target, text: text, source: source, feedback: feedback)
    }

    private func send(
        target: String,
        text: String,
        source: InputSource,
        feedback: FeedbackChannel,
        conversationID: String? = nil,
        replyToID: String? = nil,
        preparedText: String? = nil,
        safetyAlreadyConfirmed: Bool = false
    ) {
        guard let targetRecord = windowManager.agentRecord(idOrName: target) else {
            feedback.commandFailed(missingAgentMessage(target))
            feedback.respond(missingAgentMessage(target))
            return
        }
        let targetID = targetRecord.id
        let targetName = targetRecord.name
        feedback.commandState(
            .delivering,
            detail: "Delivering peer message to \(targetName)",
            targetName: targetName
        )
        let reservesConfirmationSlot = !safetyAlreadyConfirmed
        let preparationHandle: ConfirmationCoordinator.Handle?
        if reservesConfirmationSlot {
            guard let handle = confirmationCoordinator.arm(
                owner: .fusion,
                onExpired: { [weak self] in self?.handleFusionConfirmationExpiry() }
            ) else {
                feedback.commandFailed("Another safety confirmation is already pending.", targetName: targetName)
                feedback.respond("Another safety confirmation is already pending.")
                return
            }
            preparationHandle = handle
            confirmationHandle = handle
            confirmationPreparationFeedback = feedback
        } else {
            preparationHandle = nil
        }
        let previous = sendChains[targetID]
        let task = Task { @MainActor in
            defer {
                if let preparationHandle,
                   self.confirmationHandle == preparationHandle,
                   self.pendingAction == nil {
                    _ = self.confirmationCoordinator.clear(preparationHandle)
                    self.confirmationHandle = nil
                    self.confirmationPreparationFeedback = nil
                }
            }
            _ = await previous?.value
            guard !Task.isCancelled else {
                feedback.commandCancelled("Delivery cancelled")
                return
            }
            guard !reservesConfirmationSlot
                || (preparationHandle != nil
                    && self.confirmationCoordinator.pending?.handle == preparationHandle) else {
                // An expired preparation already updated the original entry;
                // do not overwrite EXPIRED with a late cancellation.
                if self.confirmationPreparationFeedback != nil {
                    feedback.commandCancelled("Delivery cancelled")
                }
                return
            }
            // Rewrite only VOICE — typed text is deliberate prose; rewriting
            // "git push origin main" into German imperative would corrupt it.
            let finalText: String
            if let preparedText {
                finalText = preparedText
            } else if source == .voice {
                finalText = await TaskRewriter.rewrite(text, config: self.config)
            } else {
                finalText = text
            }

            // SafetyGate is intentionally applied to the exact post-rewrite
            // payload. A model rewrite is not a sanitizer: if it introduces a
            // dangerous operation, the user must confirm that final text.
            if !safetyAlreadyConfirmed,
               SafetyGate.requiresConfirmation(
                   originalText: text,
                   finalText: finalText,
                   confirmationMode: self.config.confirmMode,
                   bypassesConfirmations: self.config.bypassesConfirmations
               ) {
                let quoted = "«\(finalText)»"
                let wording = finalText == text
                    ? "This would send \(quoted) as a peer message to \(targetName)."
                    : "The final rewritten text is \(quoted) and would be sent as a peer message to \(targetName)."
                guard let preparationHandle,
                      self.confirmationCoordinator.activate(preparationHandle) else {
                    feedback.commandState(.expired, detail: "Confirmation expired", targetName: targetName)
                    feedback.respond("The confirmation expired. Nothing was executed.")
                    return
                }
                self.ask(
                    PendingAction(
                        kind: .sendPeer(
                            id: targetID,
                            name: targetName,
                            text: finalText,
                            conversationID: conversationID,
                            replyToID: replyToID,
                            alreadyRewritten: true
                        ),
                        source: source
                    ),
                    question: "\(wording) Should I send it?",
                    feedback: feedback,
                    reservedHandle: preparationHandle
                )
                return
            }

            if let message = self.windowManager.sendPeerMessageFromUser(
                toName: targetID,
                text: finalText,
                conversationID: conversationID,
                replyToID: replyToID
            ) {
                feedback.peerMessageCreated(message)
                feedback.respond("Peer message to \(targetName) queued")
            } else if let specific = self.windowManager.lastPeerMessageFailureMessage {
                feedback.commandFailed(specific, targetName: targetName)
                feedback.respond(specific)
            } else if self.windowManager.agentRecord(idOrName: targetID) != nil {
                feedback.commandFailed("Could not save peer message to \(targetName).", targetName: targetName)
                feedback.respond("Could not save peer message to \(targetName).")
            } else {
                feedback.commandFailed(self.missingAgentMessage(targetName), targetName: targetName)
                feedback.respond(self.missingAgentMessage(targetName))
            }
        }
        sendChains[targetID] = task
    }

    @discardableResult
    private func ask(
        _ action: PendingAction,
        question: String,
        feedback: FeedbackChannel,
        reservedHandle: ConfirmationCoordinator.Handle? = nil
    ) -> Bool {
        guard pendingAction == nil else {
            feedback.commandFailed("Another confirmation is already pending.")
            feedback.respond("Another confirmation is already pending.")
            return false
        }
        let handle: ConfirmationCoordinator.Handle
        if let reservedHandle {
            guard confirmationCoordinator.pending?.handle == reservedHandle else {
                feedback.commandState(.expired, detail: "Confirmation expired", targetName: nil)
                feedback.respond("The confirmation expired. Nothing was executed.")
                return false
            }
            handle = reservedHandle
        } else {
            guard let armed = confirmationCoordinator.arm(
                owner: .fusion,
                onExpired: { [weak self] in self?.handleFusionConfirmationExpiry() }
            ) else {
                feedback.commandFailed("Another confirmation is already pending.")
                feedback.respond("Another confirmation is already pending.")
                return false
            }
            handle = armed
        }
        guard confirmationCoordinator.activate(handle) else {
            feedback.commandState(.expired, detail: "Confirmation expired", targetName: nil)
            feedback.respond("The confirmation expired. Nothing was executed.")
            return false
        }
        confirmationHandle = handle
        confirmationPreparationFeedback = nil
        let boundAction = PendingAction(kind: action.kind, source: action.source, feedback: feedback)
        pendingAction = boundAction
        let targetName: String? = switch action.kind {
        case .sendPeer(_, let name, _, _, _, _): name
        case .boardAssign(_, let name, _): name
        case .close(_, let name): name
        }
        feedback.commandAwaitingConfirmation(question, targetName: targetName)
        feedback.respond(question)
        return true
    }

    private func clearPending() {
        if let confirmationHandle {
            _ = confirmationCoordinator.clear(confirmationHandle)
        }
        confirmationHandle = nil
        pendingAction = nil
        confirmationPreparationFeedback = nil
    }

    /// The coordinator clears its slot before calling this callback.  Keep the
    /// owner payload and its original feedback entry in sync with that global
    /// transition, including expiry during asynchronous voice preparation.
    private func handleFusionConfirmationExpiry() {
        let pending = pendingAction
        let feedback = pending?.feedback ?? confirmationPreparationFeedback
        pendingAction = nil
        confirmationHandle = nil
        confirmationPreparationFeedback = nil
        feedback?.commandState(.expired, detail: "Confirmation expired", targetName: nil)
        feedback?.respond("The confirmation expired. Nothing was executed.")
        PaintADELog.event("Voice", "pending confirmation expired")
    }

    private func perform(_ action: PendingAction, feedback: FeedbackChannel) {
        switch action.kind {
        case .sendPeer(let id, _, let text, let conversationID, let replyToID, let alreadyRewritten):
            send(
                target: id,
                text: text,
                source: action.source,
                feedback: feedback,
                conversationID: conversationID,
                replyToID: replyToID,
                preparedText: alreadyRewritten ? text : nil,
                safetyAlreadyConfirmed: true
            )
        case .boardAssign(let id, let name, let text):
            do {
                _ = try windowManager.assignBoardTask(
                    toNameOrID: id,
                    text: text,
                    assignedBy: "user",
                    authority: .user
                )
                feedback.commandComplete("Sent task to \(name)", targetName: name)
                feedback.respond("Sent task to \(name)")
            } catch {
                feedback.commandFailed("Could not deliver task to \(name).", targetName: name)
                feedback.respond("Could not deliver task to \(name).")
            }
        case .close(let id, let name):
            // closeAgent speaks "{name} closed" on success.
            let closed = windowManager.closeAgent(idOrName: id)
            feedback.commandState(
                closed ? .completed : .failed,
                detail: closed ? "\(name) closed" : "\(name) could not be closed",
                targetName: name
            )
        }
    }

    /// A negation BEFORE the task content cancels the action ("Beende nicht
    /// Chase"), while a negation after the connector stays task content
    /// ("Tell Chase not to push" keeps the negation in the task body).
    private func isNegated(_ transcript: String) -> Bool {
        let lower = transcript.lowercased()
        let negations = ["nicht", "kein", "keine", "keinen", "niemals", "never", "don't", "dont"]
        guard let negation = negations.compactMap({ lower.range(of: $0) })
            .min(by: { $0.lowerBound < $1.lowerBound }) else {
            return false
        }
        for connector in ["er soll", " soll ", " to ", "dass ", "daß "] {
            if let range = lower.range(of: connector), range.lowerBound < negation.lowerBound {
                return false
            }
        }
        return true
    }

    // MARK: Status + router

    private func reportStatus(name: String?, feedback: FeedbackChannel) {
        let agents = windowManager.visibleAgents()
        if let name {
            if let resolved = windowManager.resolveAgentName(name) {
                let info = windowManager.statusInfo(name: resolved)
                var suffix = ""
                if let projectName = info?.project {
                    let shown = projectName.count > 24 ? String(projectName.prefix(24)) + "…" : projectName
                    suffix = " in project \(shown)"
                }
                switch info?.activity {
                case .busy:
                    if let line = info?.lastLine, !line.isEmpty {
                        feedback.commandComplete("\(resolved) is still working\(suffix) — last: \(line)", targetName: resolved)
                        feedback.respond("\(resolved) is still working\(suffix) — last: \(line)")
                    } else {
                        feedback.commandComplete("\(resolved) is still working\(suffix).", targetName: resolved)
                        feedback.respond("\(resolved) is still working\(suffix).")
                    }
                case .waiting:
                    // Terminal silence + a prompt-like last line is not a
                    // peer-task completion. Only durable PeerMessage status
                    // proves "complete"; this path only reports readiness.
                    feedback.commandComplete("\(resolved) is waiting for input\(suffix).", targetName: resolved)
                    feedback.respond("\(resolved) is waiting for input\(suffix).")
                case .idle, nil:
                    feedback.commandComplete("\(resolved) is idle\(suffix).", targetName: resolved)
                    feedback.respond("\(resolved) is idle\(suffix).")
                }
            } else {
                feedback.commandFailed("No agent named \(name) found")
                feedback.respond("No agent named \(name) found")
            }
        } else if agents.isEmpty {
            feedback.commandComplete("No agents are open")
            feedback.respond("No agents are open")
        } else if agents.count <= 4 {
            let parts = agents.map { agent -> String in
                guard let info = windowManager.statusInfo(name: agent.name) else { return agent.name }
                switch info.activity {
                case .busy: return "\(agent.name) working"
                case .waiting: return "\(agent.name) waiting for input"
                case .idle: return "\(agent.name) idle"
                }
            }
            let message = "Active: " + parts.joined(separator: ", ") + "."
            feedback.commandComplete(message)
            feedback.respond(message)
        } else {
            let names = agents.map { $0.name }.joined(separator: ", ")
            let message = "Active: \(names)"
            feedback.commandComplete(message)
            feedback.respond(message)
        }
    }

    private func speakBack(_ transcript: String, feedback: FeedbackChannel) {
        let heard = transcript.count > 60
            ? String(transcript.prefix(60)) + " …"
            : transcript
        lastExchange = (transcript, "That did not match a command.")
        feedback.commandComplete("I heard '\(heard)'. That did not match a command.")
        feedback.respond("I heard '\(heard)'. That did not match a command.")
    }

    private func routeAsync(_ transcript: String, source: InputSource, feedback: FeedbackChannel) {
        let generation = routeGeneration
        let agents = windowManager.visibleAgents()
        let states: [AgentStateSnapshot] = agents.compactMap { agent in
            guard let info = windowManager.statusInfo(name: agent.name) else {
                return AgentStateSnapshot(name: agent.name, activity: "idle", project: nil)
            }
            let activity: String
            switch info.activity {
            case .busy: activity = "busy"
            case .waiting: activity = "waiting"
            case .idle: activity = "idle"
            }
            return AgentStateSnapshot(name: agent.name, activity: activity, project: info.project)
        }
        let context = IntentRouter.Context(
            agents: agents.map { $0.name },
            lastFocused: windowManager.lastFocused,
            lastIncomplete: lastIncomplete,
            lastExchange: lastExchange,
            agentOutputs: config.awarenessRouting ? windowManager.agentOutputSnippets() : [],
            agentStates: states,
            source: source
        )
        Task { @MainActor in
            let decision = await IntentRouter.route(transcript: transcript, context: context, config: self.config)
            guard generation == self.routeGeneration else {
                PaintADELog.event("Router", "dropping stale route decision")
                feedback.commandCancelled("Replaced by a newer command")
                return
            }
            PaintADELog.event("Fusion", "lane=\(decision.lane.rawValue) source=router")
            switch decision {
            case .intent(let intent):
                // Conversation tools (status/show_all) and commands share execute().
                self.lastIncomplete = nil
                self.lastExchange = (transcript, "Command executed")
                self.execute(intent, transcript: transcript, source: source, feedback: feedback)
            case .dictate(let target, let text):
                self.lastIncomplete = nil
                self.handleDictate(target: target, text: text, source: source, feedback: feedback)
            case .answer(let answer):
                self.lastIncomplete = nil
                self.lastExchange = (transcript, answer)
                feedback.commandComplete(answer)
                feedback.respond(answer)
            case .unknown:
                switch source {
                case .voice: self.speakBack(transcript, feedback: feedback)
                case .typed: self.typedFallback(transcript, feedback: feedback)
                }
            }
        }
    }

    /// Fusion dictate lane: type raw text into an agent terminal (still
    /// SafetyGate-protected). Voice dictation still gets optional rewrite;
    /// typed dictation is left intact.
    private func handleDictate(target: String?, text: String, source: InputSource, feedback: FeedbackChannel) {
        let agents = windowManager.visibleAgents()
        var resolved = target.flatMap { resolve($0) }
        if resolved == nil {
            var focus = windowManager.lastFocused
            if let f = focus, !agents.contains(where: { $0.name == f }) {
                focus = nil
            }
            if focus == nil, agents.count == 1 {
                focus = agents[0].name
            }
            resolved = focus
        }
        guard let resolved else {
            feedback.commandFailed("Which agent should receive the dictation? Name an agent.")
            feedback.respond("Which agent should receive the dictation? Name an agent.")
            return
        }
        lastExchange = (text, "Dictation to \(resolved)")
        sendWithGate(target: resolved, text: text, source: source, feedback: feedback)
    }
}
