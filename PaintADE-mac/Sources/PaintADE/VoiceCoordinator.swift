import AppKit

/// Fusion voice coordinator for voice AND typed input.
///
/// Pipeline:
///   utterance → pending-gate → IntentParser (command fast path)
///            → Fusion LLM router (command | dictate | converse | clarify)
///            → SafetyGate → WindowManager tools → SpeechFeedback (Qwen TTS)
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
    /// Confirmed run start (dangerous goal through the SINGLE pending slot).
    var onConfirmedRunStart: ((String) -> Void)?
    /// Bar placeholder feed — fired AFTER the echo guard, so a dropped TTS
    /// echo never becomes the visible transcript.
    var onVoiceTranscript: ((String) -> Void)?

    // MARK: Pending confirmation (spec Sicherheitsmodell)

    private struct PendingAction {
        enum Kind {
            case sendTask(name: String, text: String, sourceName: String?, sourceAgentID: String? = nil, expectedOutput: String? = nil, runID: String? = nil, required: Bool = true)
            /// Board assign after SafetyGate (heavy runs parked product path).
            case boardAssign(name: String, text: String)
            case close(name: String)
            case startRun(goal: String)
        }
        let kind: Kind
        /// The rewrite decision belongs to the TEXT's origin, not the
        /// confirmation's — a typed task confirmed by spoken "ja" still
        /// skips the rewrite.
        let source: InputSource
    }

    private var pendingAction: PendingAction?
    /// A confirmation is outstanding — the bridge refuses additional gated
    /// tasks while one dangles, because the confirmation slot is singular
    /// and a second dispatch would silently replace the first.
    var hasPendingConfirmation: Bool { pendingAction != nil }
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
    private var proactiveTimer: DispatchSourceTimer?

    deinit {
        if let bargeInMonitor { NSEvent.removeMonitor(bargeInMonitor) }
        proactiveTimer?.cancel()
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

        if config.proactiveNotify {
            startProactiveWatcher()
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

    /// Raises the run-start confirmation through the SAME single pending
    /// slot as task/close confirmations — a parallel queue would let two
    /// dangerous actions race the one "ja" answer.
    func confirmRunStart(goal: String, feedback: FeedbackChannel) {
        ask(PendingAction(kind: .startRun(goal: goal), source: .typed),
            question: "Das würde einen Orchestrator-Run mit dem Ziel «\(goal)» starten. Soll ich das wirklich senden?",
            feedback: feedback)
    }

    /// The token-authenticated file bridge delivers by exact agent id and
    /// carries the protocol fields (source id, expected output). Same gate,
    /// same send ordering — only the addressing is exact.
    func dispatchBridgedTask(targetName: String, text: String, sourceName: String?, sourceAgentID: String?, expectedOutput: String?, runID: String? = nil, required: Bool = true) {
        sendWithGate(
            target: targetName,
            text: text,
            source: .typed,
            sourceName: sourceName,
            sourceAgentID: sourceAgentID,
            expectedOutput: expectedOutput,
            runID: runID,
            required: required,
            feedback: windowManager.speech
        )
    }

    /// Board-path SafetyGate for CLI `assign` / `spawn --task` when heavy is parked.
    /// Does not deliver until the user confirms (same singular confirmation slot).
    func dispatchBridgedBoardAssign(targetName: String, text: String) {
        let feedback = windowManager.speech
        guard !config.bypassesConfirmations else {
            do {
                _ = try windowManager.assignBoardTask(
                    toNameOrID: targetName,
                    text: text,
                    assignedBy: "user",
                    authority: .user
                )
                feedback.respond("Aufgabe an \(targetName) gesendet")
            } catch {
                feedback.respond("Aufgabe an \(targetName) konnte nicht zugestellt werden.")
            }
            return
        }
        let quoted = "«\(text)»"
        ask(
            PendingAction(kind: .boardAssign(name: targetName, text: text), source: .typed),
            question: "Das würde \(quoted) als Board-Aufgabe an \(targetName) senden. Soll ich das wirklich senden?",
            feedback: feedback
        )
    }

    // MARK: Voice entry (pre-processing only)

    private func handle(_ result: Result<String, SpeechController.SpeechFailure>) {
        let speech = windowManager.speech
        switch result {
        case .failure(let failure):
            print("[Voice] transcription failed: \(failure.localizedDescription)")
            speech.speak(message(for: failure))
        case .success(let transcript):
            print("[Voice] transcript: '\(transcript)'")
            // Echo guard stays VOICE-ONLY — applying it to typed input would
            // silently drop a user typing back "Chase ist fertig".
            if speech.wasSpeakingRecently(within: 1.0),
               let lastUtterance = speech.lastUtterance,
               EchoGuard.isEcho(transcript: transcript, spoken: lastUtterance) {
                print("[Voice] dropping apparent TTS echo")
                return
            }
            onVoiceTranscript?(transcript)
            dispatch(transcript, source: .voice, feedback: speech)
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
                if let action { perform(action, feedback: feedback) }
                return
            case .no:
                clearPending()
                feedback.respond("Okay, mache ich nicht.")
                return
            case .unclear:
                // Ambiguous is not consent: clear the gate, do NOT let the
                // ambiguous text fall through to the parser/router/typed
                // fallback (it could end up typed into a live PTY).
                clearPending()
                feedback.respond("Das war kein klares Ja oder Nein — sicherheitshalber nicht ausgeführt. Sag einfach nochmal, was du willst.")
                return
            }
        }

        // (2) Parser (shared) — Fusion command / smalltalk fast path.
        let knownNames = windowManager.agents().map { $0.name }
        switch IntentParser.parseResult(trimmed, knownNames: knownNames) {
        case .intent(let intent):
            lastIncomplete = nil
            print("[Fusion] lane=command source=parser")
            execute(intent, transcript: trimmed, source: source, feedback: feedback)
            return
        case .smallTalk(let kind):
            lastIncomplete = nil
            lastExchange = (trimmed, "smalltalk")
            print("[Fusion] lane=converse source=parser-canned")
            feedback.respond(CannedReplies.reply(for: kind))
            return
        case .incomplete:
            // Fragment memory drives SPOKEN completion only.
            if source == .voice { lastIncomplete = trimmed }
            print("[Fusion] lane=clarify source=parser-incomplete")
            feedback.respond(CannedReplies.incompleteReply)
            return
        case .none:
            break
        }

        // (3) TYPED-ONLY provider shortcut — positioned after the parser so
        // "sag chase codex" (parses as sendTask) can never open a window;
        // the shortcut only sees bare tokens the parser rejected.
        if source == .typed, let provider = ProviderShortcut.resolve(trimmed) {
            windowManager.openWindow(for: provider)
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
            windowManager.openWindow(for: provider, requestedName: name)

        case .openBrowser:
            windowManager.openBrowser()
            feedback.respond("Browser geöffnet")

        case .focus(let name):
            if isNegated(transcript) {
                feedback.respond("Okay, mache ich nicht.")
            } else if let target = resolve(name), windowManager.focus(name: target) {
                feedback.respond("\(target) im Fokus")
            } else {
                feedback.respond(missingAgentMessage(name))
            }

        case .sendTask(let name, let text):
            if isNegated(transcript) {
                feedback.respond("Okay, mache ich nicht.")
            } else if let target = resolve(name) {
                sendWithGate(target: target, text: text, source: source, feedback: feedback)
            } else {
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
                feedback.respond("Okay, mache ich nicht.")
            } else if let target {
                sendWithGate(target: target, text: text, source: source, feedback: feedback)
            } else {
                feedback.respond("Wem soll ich die Aufgabe geben?")
            }

        case .close(let name):
            if isNegated(transcript) {
                feedback.respond("Okay, mache ich nicht.")
            } else if let target = resolve(name) {
                if config.bypassesConfirmations {
                    _ = windowManager.closeAgent(named: target)
                } else {
                    ask(PendingAction(kind: .close(name: target), source: source),
                        question: "\(target) beenden? Damit stoppe ich den Prozess.",
                        feedback: feedback)
                }
            } else {
                feedback.respond(missingAgentMessage(name))
            }

        case .status(let name):
            reportStatus(name: name, feedback: feedback)

        case .showAll:
            reportStatus(name: nil, feedback: feedback)

        case .setLead(let name):
            if isNegated(transcript) {
                feedback.respond("Okay, mache ich nicht.")
            } else if let target = resolve(name) {
                // Ensure ON: if already orchestrator, leave on; else toggle once.
                if windowManager.agents().first(where: { $0.name == target })?.isOrchestrator == true {
                    // Re-arm wake via off→on.
                    _ = windowManager.toggleOrchestrator(named: target)
                    _ = windowManager.toggleOrchestrator(named: target)
                    feedback.respond("\(target) bleibt Lead — Briefing erneut.")
                } else if windowManager.toggleOrchestrator(named: target) == true {
                    feedback.respond("\(target) ist jetzt Lead.")
                } else {
                    feedback.respond(missingAgentMessage(name))
                }
            } else {
                feedback.respond(missingAgentMessage(name))
            }

        case .boardCollect(let name):
            if let target = resolve(name) {
                windowManager.speakBoardCollect(nameOrID: target, feedback: feedback)
            } else {
                feedback.respond(missingAgentMessage(name))
            }

        case .boardStatus:
            windowManager.speakBoardStatus(feedback: feedback)

        case .boardUserResult(let name, let status, let text):
            if let target = resolve(name) {
                windowManager.commitUserBoardResult(nameOrID: target, status: status, text: text, feedback: feedback)
            } else {
                feedback.respond(missingAgentMessage(name))
            }
        }
    }

    // MARK: Safety gate

    private func sendWithGate(target: String, text: String, source: InputSource, sourceName: String? = nil, sourceAgentID: String? = nil, expectedOutput: String? = nil, runID: String? = nil, required: Bool = true, feedback: FeedbackChannel) {
        let mode = config.confirmMode
        guard !config.bypassesConfirmations else {
            send(target: target, text: text, source: source, sourceName: sourceName, sourceAgentID: sourceAgentID, expectedOutput: expectedOutput, runID: runID, required: required, feedback: feedback)
            return
        }
        // The SAME classifier the bridge routing uses: task AND expected
        // output are classified together, because the briefing types both
        // into the target terminal. The question quotes everything that will
        // actually be typed, so consent is never taken on a partial quote.
        if SafetyGate.classify(taskText: text, expectedOutput: expectedOutput) != nil || mode == "always" {
            var quoted = "«\(text)»"
            if let expectedOutput, !expectedOutput.isEmpty {
                quoted += " (erwartet: «\(expectedOutput)»)"
            }
            ask(PendingAction(kind: .sendTask(name: target, text: text, sourceName: sourceName, sourceAgentID: sourceAgentID, expectedOutput: expectedOutput, runID: runID, required: required), source: source),
                question: "Das würde \(quoted) in \(target)s Terminal tippen. Soll ich das wirklich senden?",
                feedback: feedback)
            return
        }
        send(target: target, text: text, source: source, sourceName: sourceName, sourceAgentID: sourceAgentID, expectedOutput: expectedOutput, runID: runID, required: required, feedback: feedback)
    }

    private func send(target: String, text: String, source: InputSource, sourceName: String? = nil, sourceAgentID: String? = nil, expectedOutput: String? = nil, runID: String? = nil, required: Bool = true, feedback: FeedbackChannel) {
        let previous = sendChains[target]
        sendChains[target] = Task { @MainActor in
            _ = await previous?.value
            // Rewrite only VOICE — typed text is deliberate prose; rewriting
            // "git push origin main" into German imperative would corrupt it.
            let finalText: String
            if source == .voice {
                finalText = await TaskRewriter.rewrite(text, config: self.config)
            } else {
                finalText = text
            }
            if self.windowManager.sendTask(toName: target, text: finalText, sourceName: sourceName, sourceAgentID: sourceAgentID, expectedOutput: expectedOutput, runID: runID, required: required) {
                feedback.respond("Aufgabe an \(target) gesendet")
            } else if let specific = self.windowManager.lastSendTaskFailureMessage {
                // Single speaker: sendTask sets the message, does not speak.
                feedback.respond(specific)
            } else if self.windowManager.resolveAgentName(target) != nil {
                feedback.respond("\(target) ist da, aber die Aufgabe konnte ich gerade nicht zustellen. Prüfe, ob die CLI läuft.")
            } else {
                feedback.respond(self.missingAgentMessage(target))
            }
        }
    }

    private func ask(_ action: PendingAction, question: String, feedback: FeedbackChannel) {
        pendingExpiry?.cancel()
        pendingAction = action
        let expiry = DispatchWorkItem { [weak self] in
            guard let self, self.pendingAction != nil else { return }
            self.pendingAction = nil
            print("[Voice] pending confirmation expired")
        }
        pendingExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + confirmationTTL, execute: expiry)
        feedback.respond(question)
    }

    private func clearPending() {
        pendingExpiry?.cancel()
        pendingExpiry = nil
        pendingAction = nil
    }

    private func perform(_ action: PendingAction, feedback: FeedbackChannel) {
        switch action.kind {
        case .sendTask(let name, let text, let sourceName, let sourceAgentID, let expectedOutput, let runID, let required):
            send(target: name, text: text, source: action.source, sourceName: sourceName, sourceAgentID: sourceAgentID, expectedOutput: expectedOutput, runID: runID, required: required, feedback: feedback)
        case .boardAssign(let name, let text):
            do {
                _ = try windowManager.assignBoardTask(
                    toNameOrID: name,
                    text: text,
                    assignedBy: "user",
                    authority: .user
                )
                feedback.respond("Aufgabe an \(name) gesendet")
            } catch {
                feedback.respond("Aufgabe an \(name) konnte nicht zugestellt werden.")
            }
        case .close(let name):
            // closeAgent speaks "{name} beendet" on success.
            _ = windowManager.closeAgent(named: name)
        case .startRun(let goal):
            onConfirmedRunStart?(goal)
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

    // MARK: Proactive completion watcher (opt-in)

    private func startProactiveWatcher() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            self?.checkCompletions()
        }
        timer.resume()
        proactiveTimer = timer
    }

    private func checkCompletions() {
        for agent in windowManager.agents() {
            guard windowManager.hasPendingTask(name: agent.name),
                  let info = windowManager.statusInfo(name: agent.name),
                  info.activity != .busy else { continue }
            windowManager.clearPendingTask(name: agent.name)
            windowManager.speech.speak("\(agent.name) ist fertig mit der Aufgabe.")
        }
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
                        feedback.respond("\(resolved) arbeitet noch\(suffix) — zuletzt: \(line)")
                    } else {
                        feedback.respond("\(resolved) arbeitet noch\(suffix).")
                    }
                case .waiting:
                    feedback.respond("\(resolved) ist fertig und wartet auf deine Antwort\(suffix).")
                case .idle, nil:
                    feedback.respond("\(resolved) ist aktiv\(suffix).")
                }
            } else {
                feedback.respond("Kein Agent namens \(name) gefunden")
            }
        } else if agents.isEmpty {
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
            feedback.respond("Aktiv sind: " + parts.joined(separator: ", ") + ".")
        } else {
            let names = agents.map { $0.name }.joined(separator: ", ")
            feedback.respond("Aktiv sind: \(names)")
        }
    }

    private func speakBack(_ transcript: String, feedback: FeedbackChannel) {
        let heard = transcript.count > 60
            ? String(transcript.prefix(60)) + " …"
            : transcript
        lastExchange = (transcript, "Das passte zu keinem Befehl.")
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
                print("[Router] dropping stale route decision")
                return
            }
            print("[Fusion] lane=\(decision.lane.rawValue) source=router")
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
            feedback.respond("Wem soll ich das diktieren? Nenn einen Agenten.")
            return
        }
        lastExchange = (text, "Diktat an \(resolved)")
        sendWithGate(target: resolved, text: text, source: source, feedback: feedback)
    }
}
