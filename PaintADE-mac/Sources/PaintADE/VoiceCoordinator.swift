import AppKit

/// Wires speech recognition to the agent-control primitives:
/// transcript -> IntentParser -> (SafetyGate confirmation) -> WindowManager
/// action -> spoken confirmation.
final class VoiceCoordinator {
    private let windowManager: WindowManager
    private let speechController: SpeechController
    private let config: AppConfig

    /// Forwarded listening state (drives the menu checkmark and the on-screen
    /// listening indicator).
    var onListeningChanged: ((Bool) -> Void)?

    // MARK: Pending confirmation (spec Sicherheitsmodell)

    private struct PendingAction {
        enum Kind {
            case sendTask(name: String, text: String)
            case close(name: String)
        }
        let kind: Kind
    }

    private var pendingAction: PendingAction?
    private var pendingExpiry: DispatchWorkItem?
    /// A pending destructive action expires silently after this long.
    private let confirmationTTL: TimeInterval = 20

    // MARK: LLM routing (conversation layer)

    /// Bumped on every new transcript — an in-flight route decision from a
    /// superseded utterance is dropped instead of executing late.
    private var routeGeneration = 0
    /// The last cut-off utterance, offered to the router so the next sentence
    /// can complete it ("Kannst du einmal Chase die …" → "… Aufgabe geben").
    private var lastIncomplete: String?
    /// One-turn conversation memory for the router context.
    private var lastExchange: (user: String, app: String)?

    private var bargeInMonitor: Any?
    private var proactiveTimer: DispatchSourceTimer?
    /// Per-target send chains: tasks for the same agent stay in spoken order
    /// even while the rewrite round-trip is in flight.
    private var sendChains: [String: Task<Void, Never>] = [:]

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
                self.clearPending()
            }
            return event
        }

        if config.proactiveNotify {
            startProactiveWatcher()
        }
    }

    /// Menu fallback: start a dictation session, or send a running one.
    func toggleDictation() {
        speechController.toggle()
    }

    var isAvailable: Bool {
        speechController.available
    }

    private func handle(_ result: Result<String, SpeechController.SpeechFailure>) {
        let speech = windowManager.speech
        routeGeneration += 1 // any in-flight router verdict is now stale
        switch result {
        case .failure(let failure):
            print("[Voice] transcription failed: \(failure.localizedDescription)")
            speech.speak(message(for: failure))
        case .success(let transcript):
            print("[Voice] transcript: '\(transcript)'")

            // Self-hearing guard: if the app was speaking moments ago and the
            // transcript is largely a verbatim copy, the mic picked up the TTS.
            if speech.wasSpeakingRecently(within: 1.0),
               let lastUtterance = speech.lastUtterance,
               EchoGuard.isEcho(transcript: transcript, spoken: lastUtterance) {
                print("[Voice] dropping apparent TTS echo")
                return
            }

            // A confirmation answer binds to the pending action; anything
            // else lets it expire and routes normally.
            if pendingAction != nil {
                switch SafetyGate.classifyConfirmation(transcript) {
                case .yes:
                    let action = pendingAction
                    clearPending()
                    if let action { perform(action, speech: speech) }
                    return
                case .no:
                    clearPending()
                    speech.speak("Okay, mache ich nicht.")
                    return
                case .unclear:
                    clearPending()
                }
            }

            let knownNames = windowManager.agents().map { $0.name }
            switch IntentParser.parseResult(transcript, knownNames: knownNames) {
            case .intent(let intent):
                lastIncomplete = nil
                lastExchange = (transcript, "Befehl ausgeführt")
                execute(intent, transcript: transcript, speech: speech)
            case .smallTalk(let kind):
                let reply = CannedReplies.reply(for: kind)
                lastIncomplete = nil
                lastExchange = (transcript, reply)
                speech.speak(reply)
            case .incomplete:
                lastIncomplete = transcript
                speech.speak(CannedReplies.incompleteReply)
            case .none:
                // Parser miss: the LLM router handles novel phrasings and
                // conversation (when enabled); offline we speak back what
                // arrived so recognition problems stay debuggable.
                if config.llmRouting && config.usesGroq {
                    routeAsync(transcript, speech: speech)
                } else {
                    speakBack(transcript, speech: speech)
                }
            }
        }
    }

    private func speakBack(_ transcript: String, speech: SpeechFeedback) {
        let heard = transcript.count > 60
            ? String(transcript.prefix(60)) + " …"
            : transcript
        lastExchange = (transcript, "Das passte zu keinem Befehl.")
        speech.speak("Ich habe '\(heard)' gehört. Das passte zu keinem Befehl.")
    }

    private func routeAsync(_ transcript: String, speech: SpeechFeedback) {
        let generation = routeGeneration
        let context = IntentRouter.Context(
            agents: windowManager.agents().map { $0.name },
            lastFocused: windowManager.lastFocused,
            lastIncomplete: lastIncomplete,
            lastExchange: lastExchange,
            agentOutputs: config.awarenessRouting ? windowManager.agentOutputSnippets() : []
        )
        Task { @MainActor in
            let decision = await IntentRouter.route(transcript: transcript, context: context, config: self.config)
            guard generation == self.routeGeneration else {
                print("[Router] dropping stale route decision")
                return
            }
            switch decision {
            case .intent(let intent):
                self.lastIncomplete = nil
                self.lastExchange = (transcript, "Befehl ausgeführt")
                self.execute(intent, transcript: transcript, speech: speech)
            case .answer(let answer):
                self.lastIncomplete = nil
                self.lastExchange = (transcript, answer)
                speech.speak(answer)
            case .unknown:
                self.speakBack(transcript, speech: speech)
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

    /// Resolve a spoken name to an open window (exact, then fuzzy). If nothing
    /// matches and exactly one agent is open, assume that one was meant.
    private func resolve(_ name: String) -> String? {
        if let match = windowManager.resolveAgentName(name) { return match }
        let agents = windowManager.agents()
        return agents.count == 1 ? agents[0].name : nil
    }

    private func execute(_ intent: VoiceIntent, transcript: String, speech: SpeechFeedback) {
        switch intent {
        case .open(let providerID, let name):
            let provider = providers.first { $0.id == providerID } ?? providers[0]
            // openWindow speaks "{name} gestartet" (duplicates get a suffix).
            windowManager.openWindow(for: provider, requestedName: name)

        case .focus(let name):
            if let target = resolve(name), windowManager.focus(name: target) {
                speech.speak("\(target) im Fokus")
            } else {
                speech.speak("Kein Agent namens \(name) gefunden")
            }

        case .sendTask(let name, let text):
            if isNegated(transcript) {
                speech.speak("Okay, mache ich nicht.")
            } else if let target = resolve(name) {
                sendWithGate(target: target, text: text, speech: speech)
            } else {
                speech.speak("Kein Agent namens \(name) gefunden")
            }

        case .sendTaskToFocused(let text):
            // "Sag ihm …" — address the most recently focused/open agent.
            let agents = windowManager.agents()
            var target: String? = windowManager.lastFocused
            if let focused = target, !agents.contains(where: { $0.name == focused }) {
                target = nil // the last-focused window was closed
            }
            if target == nil, agents.count == 1 {
                target = agents[0].name
            }
            if isNegated(transcript) {
                speech.speak("Okay, mache ich nicht.")
            } else if let target {
                sendWithGate(target: target, text: text, speech: speech)
            } else {
                speech.speak("Wem soll ich die Aufgabe geben?")
            }

        case .close(let name):
            if isNegated(transcript) {
                speech.speak("Okay, mache ich nicht.")
            } else if let target = resolve(name) {
                if config.confirmMode == "never" {
                    _ = windowManager.closeAgent(named: target)
                } else {
                    // Closing kills a process — the spec always asks first.
                    ask(PendingAction(kind: .close(name: target)),
                        question: "\(target) beenden? Damit stoppe ich den Prozess.",
                        speech: speech)
                }
            } else {
                speech.speak("Kein Agent namens \(name) gefunden")
            }

        case .status(let name):
            reportStatus(name: name, speech: speech)

        case .showAll:
            reportStatus(name: nil, speech: speech)
        }
    }

    // MARK: Safety gate

    private func sendWithGate(target: String, text: String, speech: SpeechFeedback) {
        let mode = config.confirmMode
        guard mode != "never" else {
            send(target: target, text: text, speech: speech)
            return
        }
        if SafetyGate.classify(taskText: text) != nil || mode == "always" {
            ask(PendingAction(kind: .sendTask(name: target, text: text)),
                question: "Das würde «\(text)» in \(target)s Terminal tippen. Soll ich das wirklich senden?",
                speech: speech)
            return
        }
        send(target: target, text: text, speech: speech)
    }

    private func send(target: String, text: String, speech: SpeechFeedback) {
        // Reformulate the spoken fragment into a clean imperative on the fly
        // ("über Italien recherchieren" → "Recherchiere über Italien."), then
        // type it. Fidelity fallback: any rewrite failure sends the original.
        let previous = sendChains[target]
        sendChains[target] = Task { @MainActor in
            _ = await previous?.value
            let finalText = await TaskRewriter.rewrite(text, config: self.config)
            if self.windowManager.sendTask(toName: target, text: finalText) {
                speech.speak("Aufgabe an \(target) gesendet")
            } else {
                speech.speak("Kein Agent namens \(target) gefunden")
            }
        }
    }

    private func ask(_ action: PendingAction, question: String, speech: SpeechFeedback) {
        pendingExpiry?.cancel()
        pendingAction = action
        let expiry = DispatchWorkItem { [weak self] in
            guard let self, self.pendingAction != nil else { return }
            self.pendingAction = nil
            print("[Voice] pending confirmation expired")
        }
        pendingExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + confirmationTTL, execute: expiry)
        speech.speak(question)
    }

    private func clearPending() {
        pendingExpiry?.cancel()
        pendingExpiry = nil
        pendingAction = nil
    }

    private func perform(_ action: PendingAction, speech: SpeechFeedback) {
        switch action.kind {
        case .sendTask(let name, let text):
            send(target: name, text: text, speech: speech)
        case .close(let name):
            // closeAgent speaks "{name} beendet" on success.
            _ = windowManager.closeAgent(named: name)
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

    /// Once per completed task: when an agent with a voice-given task stops
    /// being busy, say so once ("Chase ist fertig mit der Aufgabe"). Opt-in
    /// via config; never repeats (the task marker is cleared after speaking).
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

    private func reportStatus(name: String?, speech: SpeechFeedback) {
        let agents = windowManager.agents()
        if let name {
            guard let resolved = windowManager.resolveAgentName(name) else {
                speech.speak("Kein Agent namens \(name) gefunden")
                return
            }
            guard let info = windowManager.statusInfo(name: resolved) else {
                speech.speak("\(resolved) ist aktiv")
                return
            }
            switch info.activity {
            case .busy:
                if let line = info.lastLine, !line.isEmpty {
                    speech.speak("\(resolved) arbeitet noch — zuletzt: \(line)")
                } else {
                    speech.speak("\(resolved) arbeitet noch.")
                }
            case .waiting:
                speech.speak("\(resolved) ist fertig und wartet auf deine Antwort")
            case .idle:
                speech.speak("\(resolved) ist aktiv")
            }
        } else if agents.isEmpty {
            speech.speak("Keine Agenten geöffnet")
        } else if agents.count <= 4 {
            let parts = agents.map { agent -> String in
                guard let info = windowManager.statusInfo(name: agent.name) else { return agent.name }
                switch info.activity {
                case .busy: return "\(agent.name) arbeitet"
                case .waiting: return "\(agent.name) wartet"
                case .idle: return "\(agent.name) aktiv"
                }
            }
            speech.speak("Aktiv sind: " + parts.joined(separator: ", ") + ".")
        } else {
            let names = agents.map { $0.name }.joined(separator: ", ")
            speech.speak("Aktiv sind: \(names)")
        }
    }
}
