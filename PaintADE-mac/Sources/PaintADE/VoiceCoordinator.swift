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

    // MARK: Pending confirmation (spec Sicherheitsmodell)

    private struct PendingAction {
        enum Kind {
            case sendPeer(id: String, name: String, text: String, alreadyRewritten: Bool)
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

    private var pendingAction: PendingAction?
    /// A dangerous send is undecided while its optional voice rewrite is still
    /// running. Reserve the singular confirmation slot during that gap so a
    /// second action cannot replace the question after the rewrite.
    private var confirmationPreparationInFlight = false
    private var confirmationPreparationToken = 0
    /// A confirmation is outstanding — the bridge refuses additional gated
    /// tasks while one dangles, because the confirmation slot is singular
    /// and a second dispatch would silently replace the first.
    var hasPendingConfirmation: Bool { pendingAction != nil || confirmationPreparationInFlight }
    var isAwaitingConfirmation: Bool { pendingAction != nil }
    private var pendingExpiry: DispatchWorkItem?
    private let confirmationTTL: TimeInterval = 20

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

    init(windowManager: WindowManager, config: AppConfig) {
        self.windowManager = windowManager
        self.config = config
        self.speechController = SpeechController(config: config)
        speechController.onTranscript = { [weak self] result in
            self?.handle(result)
        }
        speechController.onStateChange = { [weak self] listening in
            self?.onListeningChanged?(listening)
        }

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
    }

    /// Board-path SafetyGate for the explicit compatibility commands.
    /// Does not deliver until the user confirms (same singular confirmation slot).
    func dispatchBridgedBoardAssign(targetName: String, text: String) {
        let feedback = windowManager.speech
        guard !hasPendingConfirmation else {
            feedback.commandFailed("Es wird bereits eine sicherheitsrelevante Aktion verarbeitet oder bestätigt.")
            feedback.respond("Es wird bereits eine sicherheitsrelevante Aktion verarbeitet oder bestätigt.")
            return
        }
        guard let target = windowManager.agentRecord(idOrName: targetName) else {
            feedback.commandFailed("Der Ziel-Agent ist nicht mehr geöffnet.")
            feedback.respond("Der Ziel-Agent ist nicht mehr geöffnet.")
            return
        }
        guard !config.bypassesConfirmations else {
            do {
                _ = try windowManager.assignBoardTask(
                    toNameOrID: target.id,
                    text: text,
                    assignedBy: "user",
                    authority: .user
                )
                feedback.commandComplete("Aufgabe an \(target.name) gesendet", targetName: target.name)
                feedback.respond("Aufgabe an \(target.name) gesendet")
            } catch {
                feedback.commandFailed("Aufgabe an \(target.name) konnte nicht zugestellt werden.", targetName: target.name)
                feedback.respond("Aufgabe an \(target.name) konnte nicht zugestellt werden.")
            }
            return
        }
        let quoted = "«\(text)»"
        ask(
            PendingAction(kind: .boardAssign(id: target.id, name: target.name, text: text), source: .typed),
            question: "Das würde \(quoted) als Board-Aufgabe an \(target.name) senden. Soll ich das wirklich senden?",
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
            return "Das Mikrofon ist nicht freigegeben. Bitte in den Systemeinstellungen erlauben."
        case .speechAuthDenied:
            return "Die Spracherkennung ist nicht freigegeben. Bitte in den Systemeinstellungen erlauben."
        case .recognizerUnavailable:
            return "Die Spracherkennung ist gerade nicht verfügbar."
        case .noSpeech:
            return "Ich habe dich nicht verstanden. Bitte nochmal."
        case .network:
            return "Netzwerkfehler bei der Erkennung. Bitte nochmal."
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
                action?.feedback.commandCancelled("Bestätigung abgelehnt")
                action?.feedback.respond("Okay, mache ich nicht.")
                if let action, action.source != source { feedback.respond("Okay, mache ich nicht.") }
                return
            case .unclear:
                // Ambiguous is not consent: clear the gate, do NOT let the
                // ambiguous text fall through to the parser/router/typed
                // fallback (it could end up typed into a live PTY).
                let action = pendingAction
                clearPending()
                let message = "Das war kein klares Ja oder Nein — sicherheitshalber nicht ausgeführt. Sag einfach nochmal, was du willst."
                action?.feedback.commandCancelled("Keine eindeutige Bestätigung")
                action?.feedback.respond(message)
                if let action, action.source != source { feedback.respond(message) }
                return
            }
        }

        if confirmationPreparationInFlight {
            feedback.commandFailed("Eine sicherheitsrelevante Aktion wird noch vorbereitet.")
            feedback.respond("Eine sicherheitsrelevante Aktion wird noch vorbereitet. Bitte warte auf die Bestätigungsfrage.")
            return
        }

        // (2) Parser (shared) — Fusion command / smalltalk fast path.
        let knownNames = windowManager.agents().map { $0.name }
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
            feedback.commandComplete("\(name) gestartet", targetName: name)
            feedback.respond("\(name) gestartet")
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
            feedback.commandFailed("Es steht keine Bestätigung aus.")
            feedback.respond("Es steht keine Bestätigung aus.")
            return
        }
        let agents = windowManager.agents()
        var target: String? = windowManager.lastFocused
        if let focused = target, !agents.contains(where: { $0.name == focused }) {
            target = nil
        }
        if target == nil, agents.count == 1 {
            target = agents[0].name
        }
        guard let target else {
            feedback.commandFailed("Das passte zu keinem Befehl — und kein Agent hat den Fokus.")
            feedback.respond("Das passte zu keinem Befehl — und kein Agent hat den Fokus.")
            return
        }
        sendWithGate(target: target, text: text, source: .typed, feedback: feedback)
    }

    /// Resolve a spoken/typed name to an open window (exact, then fuzzy). If
    /// nothing matches and exactly one agent is open, assume that one.
    private func resolve(_ name: String) -> String? {
        if let match = windowManager.resolveAgentName(name) { return match }
        let agents = windowManager.agents()
        return agents.count == 1 ? agents[0].name : nil
    }

    /// Honest missing-target copy: pool names like Rocky are always parseable,
    /// but only open windows can receive tasks — say who is actually there.
    private func missingAgentMessage(_ name: String) -> String {
        let open = windowManager.agents().map(\.name)
        if open.isEmpty {
            return "\(name) ist nicht geöffnet — gerade läuft gar kein Agent. Sage zum Beispiel: Öffne Codex als \(name)."
        }
        let list = open.joined(separator: ", ")
        return "\(name) ist nicht geöffnet. Offen sind: \(list)."
    }

    private func execute(_ intent: VoiceIntent, transcript: String, source: InputSource, feedback: FeedbackChannel) {
        switch intent {
        case .open(let providerID, let name):
            let provider = (providerID.flatMap { Provider.resolve(id: $0) }) ?? providers[0]
            // openWindow speaks "{name} gestartet" (duplicates get a suffix).
            let openedName = windowManager.openWindow(for: provider, requestedName: name)
            feedback.commandComplete("\(openedName) gestartet", targetName: openedName)
            if source == .typed { feedback.respond("\(openedName) gestartet") }

        case .openBrowser:
            windowManager.openBrowser()
            feedback.commandComplete("Browser geöffnet")
            feedback.respond("Browser geöffnet")

        case .focus(let name):
            if isNegated(transcript) {
                feedback.commandCancelled("Fokus nicht geändert")
                feedback.respond("Okay, mache ich nicht.")
            } else if let target = resolve(name), windowManager.focus(name: target) {
                feedback.commandComplete("\(target) ist groß im Fokus", targetName: target)
                feedback.respond("\(target) ist groß im Fokus")
            } else {
                feedback.commandFailed(missingAgentMessage(name))
                feedback.respond(missingAgentMessage(name))
            }

        case .sendTask(let name, let text):
            if isNegated(transcript) {
                feedback.commandCancelled("Aufgabe nicht gesendet")
                feedback.respond("Okay, mache ich nicht.")
            } else if let target = resolve(name) {
                sendWithGate(target: target, text: text, source: source, feedback: feedback)
            } else {
                feedback.commandFailed(missingAgentMessage(name))
                feedback.respond(missingAgentMessage(name))
            }

        case .sendTaskToFocused(let text):
            let agents = windowManager.agents()
            var target: String? = windowManager.lastFocused
            if let focused = target, !agents.contains(where: { $0.name == focused }) {
                target = nil
            }
            if target == nil, agents.count == 1 {
                target = agents[0].name
            }
            if isNegated(transcript) {
                feedback.commandCancelled("Aufgabe nicht gesendet")
                feedback.respond("Okay, mache ich nicht.")
            } else if let target {
                sendWithGate(target: target, text: text, source: source, feedback: feedback)
            } else {
                feedback.commandFailed("Wem soll ich die Aufgabe geben?")
                feedback.respond("Wem soll ich die Aufgabe geben?")
            }

        case .close(let name):
            if isNegated(transcript) {
                feedback.commandCancelled("Agent nicht beendet")
                feedback.respond("Okay, mache ich nicht.")
            } else if let target = resolve(name) {
                if config.bypassesConfirmations {
                    let closed = windowManager.closeAgent(named: target)
                    feedback.commandState(
                        closed ? .completed : .failed,
                        detail: closed ? "\(target) beendet" : "\(target) konnte nicht beendet werden",
                        targetName: target
                    )
                    if source == .typed {
                        feedback.respond(closed ? "\(target) beendet" : "\(target) konnte nicht beendet werden")
                    }
                } else {
                    guard let record = windowManager.agentRecord(idOrName: target) else {
                        feedback.commandFailed("Der Agent ist nicht mehr geöffnet.")
                        feedback.respond("Der Agent ist nicht mehr geöffnet.")
                        return
                    }
                    ask(PendingAction(kind: .close(id: record.id, name: record.name), source: source),
                        question: "\(target) beenden? Damit stoppe ich den Prozess.",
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
            feedback.commandComplete("Peer-Modus: Agenten arbeiten gleichberechtigt; eine Lead-Auswahl ist deaktiviert.")
            feedback.respond("Peer-Modus: Agenten arbeiten gleichberechtigt; eine Lead-Auswahl ist deaktiviert.")

        case .boardCollect(let name):
            if let target = resolve(name) {
                windowManager.speakBoardCollect(nameOrID: target, feedback: feedback)
            } else {
                feedback.commandFailed(missingAgentMessage(name))
                feedback.respond(missingAgentMessage(name))
            }

        case .boardStatus:
            windowManager.speakBoardStatus(feedback: feedback)

        case .boardUserResult(let name, let status, let text):
            if let target = resolve(name) {
                windowManager.commitUserBoardResult(nameOrID: target, status: status, text: text, feedback: feedback)
            } else {
                feedback.commandFailed(missingAgentMessage(name))
                feedback.respond(missingAgentMessage(name))
            }
        }
    }

    // MARK: Safety gate

    private func sendWithGate(target: String, text: String, source: InputSource, feedback: FeedbackChannel) {
        send(target: target, text: text, source: source, feedback: feedback)
    }

    private func send(
        target: String,
        text: String,
        source: InputSource,
        feedback: FeedbackChannel,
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
            detail: "Peer-Nachricht wird an \(targetName) zugestellt",
            targetName: targetName
        )
        let reservesConfirmationSlot = !safetyAlreadyConfirmed
        if reservesConfirmationSlot {
            confirmationPreparationToken += 1
            confirmationPreparationInFlight = true
        }
        let preparationToken = confirmationPreparationToken
        let previous = sendChains[targetID]
        let task = Task { @MainActor in
            defer {
                if reservesConfirmationSlot, self.confirmationPreparationToken == preparationToken {
                    self.confirmationPreparationInFlight = false
                }
            }
            _ = await previous?.value
            guard !Task.isCancelled else {
                feedback.commandCancelled("Zustellung abgebrochen")
                return
            }
            guard !reservesConfirmationSlot || self.confirmationPreparationToken == preparationToken else {
                feedback.commandCancelled("Zustellung abgebrochen")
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
                    ? "Das würde \(quoted) als Peer-Nachricht an \(targetName) senden."
                    : "Der finale Text nach der Sprach-Umformung lautet \(quoted) und würde als Peer-Nachricht an \(targetName) gesendet."
                self.confirmationPreparationInFlight = false
                self.ask(
                    PendingAction(
                        kind: .sendPeer(id: targetID, name: targetName, text: finalText, alreadyRewritten: true),
                        source: source
                    ),
                    question: "\(wording) Soll ich das wirklich senden?",
                    feedback: feedback
                )
                return
            }

            if let message = self.windowManager.sendPeerMessageFromUser(toName: targetID, text: finalText) {
                feedback.peerMessageCreated(message)
                feedback.respond("Peer-Nachricht an \(targetName) eingereiht")
            } else if let specific = self.windowManager.lastPeerMessageFailureMessage {
                feedback.commandFailed(specific, targetName: targetName)
                feedback.respond(specific)
            } else if self.windowManager.agentRecord(idOrName: targetID) != nil {
                feedback.commandFailed("Peer-Nachricht an \(targetName) konnte nicht gespeichert werden.", targetName: targetName)
                feedback.respond("Peer-Nachricht an \(targetName) konnte nicht gespeichert werden.")
            } else {
                feedback.commandFailed(self.missingAgentMessage(targetName), targetName: targetName)
                feedback.respond(self.missingAgentMessage(targetName))
            }
        }
        sendChains[targetID] = task
    }

    private func ask(_ action: PendingAction, question: String, feedback: FeedbackChannel) {
        guard pendingAction == nil else {
            feedback.commandFailed("Es wartet bereits eine andere Bestätigung.")
            feedback.respond("Es wartet bereits eine andere Bestätigung.")
            return
        }
        pendingExpiry?.cancel()
        let boundAction = PendingAction(kind: action.kind, source: action.source, feedback: feedback)
        pendingAction = boundAction
        let expiry = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.pendingAction else { return }
            self.pendingAction = nil
            pending.feedback.commandState(.expired, detail: "Bestätigung abgelaufen", targetName: nil)
            pending.feedback.respond("Die Bestätigung ist abgelaufen. Ich habe nichts ausgeführt.")
            PaintADELog.event("Voice", "pending confirmation expired")
        }
        pendingExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + confirmationTTL, execute: expiry)
        let targetName: String? = switch action.kind {
        case .sendPeer(_, let name, _, _): name
        case .boardAssign(_, let name, _): name
        case .close(_, let name): name
        }
        feedback.commandAwaitingConfirmation(question, targetName: targetName)
        feedback.respond(question)
    }

    private func clearPending() {
        pendingExpiry?.cancel()
        pendingExpiry = nil
        pendingAction = nil
        confirmationPreparationToken += 1
        confirmationPreparationInFlight = false
    }

    private func perform(_ action: PendingAction, feedback: FeedbackChannel) {
        switch action.kind {
        case .sendPeer(let id, _, let text, let alreadyRewritten):
            send(
                target: id,
                text: text,
                source: action.source,
                feedback: feedback,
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
                feedback.commandComplete("Aufgabe an \(name) gesendet", targetName: name)
                feedback.respond("Aufgabe an \(name) gesendet")
            } catch {
                feedback.commandFailed("Aufgabe an \(name) konnte nicht zugestellt werden.", targetName: name)
                feedback.respond("Aufgabe an \(name) konnte nicht zugestellt werden.")
            }
        case .close(let id, let name):
            // closeAgent speaks "{name} beendet" on success.
            let closed = windowManager.closeAgent(idOrName: id)
            feedback.commandState(
                closed ? .completed : .failed,
                detail: closed ? "\(name) beendet" : "\(name) konnte nicht beendet werden",
                targetName: name
            )
        }
    }

    /// A negation BEFORE the task content cancels the action ("Beende nicht
    /// Chase"), while a negation after the connector stays task content
    /// ("Sag Chase, er soll nicht pushen" tells Chase not to push).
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
        let agents = windowManager.agents()
        if let name {
            if let resolved = windowManager.resolveAgentName(name) {
                let info = windowManager.statusInfo(name: resolved)
                var suffix = ""
                if let projectName = info?.project {
                    let shown = projectName.count > 24 ? String(projectName.prefix(24)) + "…" : projectName
                    suffix = " in Projekt \(shown)"
                }
                switch info?.activity {
                case .busy:
                    if let line = info?.lastLine, !line.isEmpty {
                        feedback.commandComplete("\(resolved) arbeitet noch\(suffix) — zuletzt: \(line)", targetName: resolved)
                        feedback.respond("\(resolved) arbeitet noch\(suffix) — zuletzt: \(line)")
                    } else {
                        feedback.commandComplete("\(resolved) arbeitet noch\(suffix).", targetName: resolved)
                        feedback.respond("\(resolved) arbeitet noch\(suffix).")
                    }
                case .waiting:
                    feedback.commandComplete("\(resolved) ist fertig und wartet auf deine Antwort\(suffix).", targetName: resolved)
                    feedback.respond("\(resolved) ist fertig und wartet auf deine Antwort\(suffix).")
                case .idle, nil:
                    feedback.commandComplete("\(resolved) ist aktiv\(suffix).", targetName: resolved)
                    feedback.respond("\(resolved) ist aktiv\(suffix).")
                }
            } else {
                feedback.commandFailed("Kein Agent namens \(name) gefunden")
                feedback.respond("Kein Agent namens \(name) gefunden")
            }
        } else if agents.isEmpty {
            feedback.commandComplete("Keine Agenten geöffnet")
            feedback.respond("Keine Agenten geöffnet")
        } else if agents.count <= 4 {
            let parts = agents.map { agent -> String in
                guard let info = windowManager.statusInfo(name: agent.name) else { return agent.name }
                switch info.activity {
                case .busy: return "\(agent.name) arbeitet"
                case .waiting: return "\(agent.name) wartet"
                case .idle: return "\(agent.name) aktiv"
                }
            }
            let message = "Aktiv sind: " + parts.joined(separator: ", ") + "."
            feedback.commandComplete(message)
            feedback.respond(message)
        } else {
            let names = agents.map { $0.name }.joined(separator: ", ")
            let message = "Aktiv sind: \(names)"
            feedback.commandComplete(message)
            feedback.respond(message)
        }
    }

    private func speakBack(_ transcript: String, feedback: FeedbackChannel) {
        let heard = transcript.count > 60
            ? String(transcript.prefix(60)) + " …"
            : transcript
        lastExchange = (transcript, "Das passte zu keinem Befehl.")
        feedback.commandComplete("Ich habe '\(heard)' gehört. Das passte zu keinem Befehl.")
        feedback.respond("Ich habe '\(heard)' gehört. Das passte zu keinem Befehl.")
    }

    private func routeAsync(_ transcript: String, source: InputSource, feedback: FeedbackChannel) {
        let generation = routeGeneration
        let agents = windowManager.agents()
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
                feedback.commandCancelled("Durch einen neueren Befehl ersetzt")
                return
            }
            PaintADELog.event("Fusion", "lane=\(decision.lane.rawValue) source=router")
            switch decision {
            case .intent(let intent):
                // Conversation tools (status/show_all) and commands share execute().
                self.lastIncomplete = nil
                self.lastExchange = (transcript, "Befehl ausgeführt")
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
        let agents = windowManager.agents()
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
            feedback.commandFailed("Wem soll ich das diktieren? Nenn einen Agenten.")
            feedback.respond("Wem soll ich das diktieren? Nenn einen Agenten.")
            return
        }
        lastExchange = (text, "Diktat an \(resolved)")
        sendWithGate(target: resolved, text: text, source: source, feedback: feedback)
    }
}
