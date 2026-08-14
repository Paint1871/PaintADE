import AppKit
import AVFoundation
import Speech

/// Push-to-talk speech capture.
///
/// **Hold the Control key to talk.** Recording starts *immediately* on key-down
/// (silently, so no syllable is lost — pre-roll); after a short arm delay a beep
/// confirms that the app is listening. Release Control to send. Pressing any
/// other key while Control is held cancels and lets the keystroke through, so
/// terminal shortcuts like Ctrl+C keep working; Esc cancels too (and is
/// swallowed, so it does not interrupt a running agent CLI). A quick tap
/// (< arm delay) is silently ignored, so ordinary Ctrl shortcuts never beep.
///
/// The Voice menu item (⌃⇧⌘V) toggles a hands-free dictation session as an
/// alternative — it is immune to modifier/key release, only the menu item
/// itself or Esc ends it.
///
/// Transcription follows the selected SpeechInputEngine. The historical Auto
/// mode uses Groq's Whisper API when an API key is configured and otherwise
/// uses the on-device SFSpeechRecognizer. Grok STT and Groq Whisper both fall
/// back to the next available path if their network request fails.
///
/// Hold-to-talk works while PaintADE is the frontmost app (the normal case on
/// the agent desktop); switching away cancels an in-progress hold session,
/// because key releases are not delivered to inactive apps.
///
/// Run the bundle binary from a terminal to see the `[Speech]` diagnostic logs.
final class SpeechController {
    /// Why a recording produced no transcript.
    enum SpeechFailure: LocalizedError, Equatable {
        case micDenied
        case speechAuthDenied
        case recognizerUnavailable
        case noSpeech
        case network(String)

        var errorDescription: String? {
            switch self {
            case .micDenied: return "microphone not authorized"
            case .speechAuthDenied: return "speech recognition not authorized"
            case .recognizerUnavailable: return "speech recognizer unavailable"
            case .noSpeech: return "no speech detected"
            case .network(let detail): return "network error: \(detail)"
            }
        }
    }

    private enum Session: String {
        case none       // idle
        case preRoll    // Control held, recording silently, not yet committed
        case listening  // hold-to-talk committed (beep fired); release sends
        case menu       // started via menu item; toggle or Esc ends it
    }

    private var config: AppConfig
    private let audioEngine = AVAudioEngine()
    private let localRecognizer: SFSpeechRecognizer?
    private var audioFile: AVAudioFile?
    private var recordURL: URL?

    private var session: Session = .none
    private var controlHeld = false
    private var armTimer: DispatchWorkItem?
    private var tailTimer: DispatchWorkItem?
    private var maxTimer: DispatchWorkItem?
    private var eventMonitors: [Any] = []
    private var resignObserver: NSObjectProtocol?

    /// Bumped whenever a session starts or ends; permission completions carry
    /// the generation of the session that requested them, so a stale completion
    /// (e.g. from a press/release before the user answered the system prompt)
    /// can never start a second recording on the same bus.
    private var sessionGeneration = 0
    /// Bumped on every send(); transcripts arriving from an older generation
    /// are dropped instead of executing stale commands.
    private var transcriptGeneration = 0

    /// Called with the recognized text, or a failure reason.
    var onTranscript: ((Result<String, SpeechFailure>) -> Void)?
    /// Called when the committed-listening state changes (drives the menu
    /// checkmark and the on-screen listening indicator).
    var onStateChange: ((Bool) -> Void)?

    /// Text-only and an active Grok Realtime session must not start Fusion
    /// capture. Hold-to-talk monitors stay installed so enabling Voice later
    /// does not need a restart; they no-op while this is false.
    var voiceInputEnabled = false

    /// How long Control must be held before the recording is committed (beep +
    /// indicator). Releases before that are silent no-ops — quick Ctrl+C-style
    /// taps never trigger the microphone visibly or audibly. Audio is captured
    /// from key-down regardless, so the first word is never clipped.
    private let armDelay: TimeInterval = 0.25
    /// After release, keep recording this long so the final syllable survives.
    private let tailDelay: TimeInterval = 0.3
    /// Safety cap: stop and transcribe even if the key is never released
    /// (also bounds the Groq upload size).
    private let maxRecordingDuration: TimeInterval = 60

    init(config: AppConfig, locale: String = AppLanguage.speechRecognitionLocale) {
        self.config = config
        self.localRecognizer = SFSpeechRecognizer(locale: Locale(identifier: locale))
        installHoldToTalk()
        // Inactive apps receive no key events: a Control release over another
        // app would never arrive and a hold session would linger with a hot
        // mic, eventually transcribing ambient audio. Drop it on deactivation.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.session == .preRoll || self.session == .listening {
                PaintADELog.event("Speech", "app deactivated; cancelling hold session")
                self.disarm()
                self.discard()
            }
            self.controlHeld = false
        }
        PaintADELog.event("Speech", "initialized", fields: [
            "sttEngine": config.speechInputEngine.rawValue,
            "groqConfigured": String(config.usesGroq),
            "localRecognizerAvailable": String(localRecognizer?.isAvailable ?? false),
        ])
    }

    deinit {
        for monitor in eventMonitors {
            NSEvent.removeMonitor(monitor)
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }

    var available: Bool {
        switch config.speechInputEngine {
        case .grok:
            // OAuth validity is checked when the request starts. Keep the
            // control available so a missing/expired session is visible.
            return true
        case .groq:
            return config.usesGroq || (localRecognizer?.isAvailable ?? false)
        case .onDevice:
            return localRecognizer?.isAvailable ?? false
        case .automatic:
            return config.usesGroq || (localRecognizer?.isAvailable ?? false)
        }
    }

    /// Settings saved mid-session — the next transcription uses the new config.
    func applyConfig(_ config: AppConfig) {
        self.config = config
        PaintADELog.event("Speech", "configuration reloaded", fields: [
            "sttEngine": config.speechInputEngine.rawValue,
            "groqConfigured": String(config.usesGroq),
        ])
    }

    /// Voice menu: start a hands-free session, or send a running menu session.
    /// Ignored while a hold-to-talk session is active.
    func toggle() {
        guard voiceInputEnabled else { return }
        switch session {
        case .none:
            // The beep/indicator fire once the microphone is actually live
            // (in beginRecording), never before — on first launch the
            // permission sheet may delay that arbitrarily.
            startSession(.menu)
        case .menu:
            scheduleSend()
        case .preRoll, .listening:
            PaintADELog.event("Speech", "menu toggle ignored during hold-to-talk")
        }
    }

    /// Cancel any active or permission-pending recording when the user
    /// switches back to Text only. The generation bump also drops a stale
    /// permission callback or transcript from the old Voice session.
    func cancel() {
        controlHeld = false
        disarm()
        let url = teardown()
        if let url { try? FileManager.default.removeItem(at: url) }
        transcriptGeneration += 1
    }

    // MARK: - Hold to talk (Control key)

    private func installHoldToTalk() {
        let flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }
        let keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Swallow only the keys we consume (Esc), so a cancelled Esc never
            // reaches the focused terminal and interrupts a running agent CLI.
            let consumed = self?.handleKeyDown(event) ?? false
            return consumed ? nil : event
        }
        eventMonitors = [flagsMonitor, keyMonitor].compactMap { $0 }
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting(.capsLock)
        let controlDown = flags.contains(.control)
        let controlOnly = flags == .control

        if controlDown && !controlHeld {
            // Control pressed: start capturing immediately (pre-roll), then
            // commit after the arm delay — unless a session is already running
            // (e.g. a menu dictation) or other modifiers are already down
            // (that is a shortcut chord, not dictation).
            controlHeld = true
            guard voiceInputEnabled, session == .none, controlOnly else { return }
            startSession(.preRoll)
        } else if !controlDown && controlHeld {
            // Control released.
            controlHeld = false
            disarm()
            switch session {
            case .preRoll:
                discard()          // released before the beep: a quick Ctrl tap
            case .listening:
                scheduleSend()     // keep the tail, then transcribe
            case .menu, .none:
                break              // menu sessions end via menu/Esc, never via modifier release
            }
        } else if controlDown && !controlOnly && (session == .preRoll || session == .listening) {
            // Another modifier joined in (Ctrl+Shift, Ctrl+Cmd, …) — the user is
            // pressing a shortcut chord, not dictating.
            let committed = session == .listening
            disarm()
            discard()
            if committed { NSSound(named: "Tink")?.play() }
        }
    }

    /// Returns true if the event was consumed and must not reach the terminal.
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        if controlHeld, session == .preRoll || session == .listening {
            // A key pressed while Control is held is a terminal shortcut
            // (Ctrl+C, Ctrl+L, …) — abort dictation and let the keystroke through.
            let committed = session == .listening
            disarm()
            discard()
            if committed { NSSound(named: "Tink")?.play() }
            return false
        }
        if event.keyCode == 53, session == .listening || session == .menu {
            // Esc explicitly cancels a committed recording.
            disarm()
            discard()
            return true
        }
        return false
    }

    private func arm() {
        disarm()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.session == .preRoll else { return }
            self.session = .listening
            self.onStateChange?(true)
            NSSound.beep()
        }
        armTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + armDelay, execute: timer)
    }

    private func disarm() {
        armTimer?.cancel()
        armTimer = nil
    }

    /// Wait out the release tail, then stop and transcribe.
    private func scheduleSend() {
        tailTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.session == .listening || self.session == .menu else { return }
            self.send()
            // Control was re-pressed during the tail (rapid back-to-back
            // dictation): that press could not start a session while this one
            // was live, and no new flagsChanged arrives for an already-held
            // key — restart now or the held key is silently dead.
            guard self.controlHeld, self.session == .none else { return }
            let flags = NSEvent.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting(.capsLock)
            guard flags == .control else { return }
            self.startSession(.preRoll)
        }
        tailTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + tailDelay, execute: timer)
    }

    // MARK: - Session lifecycle

    private func startSession(_ kind: Session) {
        guard voiceInputEnabled, session == .none else { return }
        session = kind
        sessionGeneration += 1
        startRecording()
    }

    /// Stop and transcribe (release / menu-send / max-timer).
    private func send() {
        guard let url = teardown() else { return }
        transcriptGeneration += 1
        NSSound(named: "Tink")?.play()
        transcribe(url, generation: transcriptGeneration)
    }

    /// Stop and drop the recording without feedback (quick taps, chords, Esc).
    private func discard() {
        guard let url = teardown() else { return }
        try? FileManager.default.removeItem(at: url)
        PaintADELog.event("Speech", "recording discarded")
    }

    private func teardown() -> URL? {
        guard session != .none else { return nil }
        session = .none
        sessionGeneration += 1
        armTimer?.cancel(); armTimer = nil
        tailTimer?.cancel(); tailTimer = nil
        maxTimer?.cancel(); maxTimer = nil
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        audioFile = nil
        onStateChange?(false)
        let url = recordURL
        recordURL = nil
        return url
    }

    // MARK: - Recording

    private func startRecording() {
        if micPermissionKnownGranted {
            // Synchronous path: capture begins within milliseconds of the key
            // press — this is what makes the pre-roll real.
            beginRecording()
        } else {
            let gen = sessionGeneration
            requestMicPermission { [weak self] granted in
                guard let self, gen == self.sessionGeneration else { return }
                guard granted else {
                    PaintADELog.event("Speech", "microphone not authorized")
                    self.session = .none
                    self.sessionGeneration += 1
                    self.onStateChange?(false)
                    self.onTranscript?(.failure(.micDenied))
                    return
                }
                self.beginRecording()
            }
        }
    }

    private var micPermissionKnownGranted: Bool {
        if #available(macOS 14.0, *) {
            return AVAudioApplication.shared.recordPermission == .granted
        } else {
            return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }
    }

    private func beginRecording() {
        // The user may have released Control / cancelled while the permission
        // sheet was open — do not start an orphaned recording. The audioFile
        // guard is a backstop against double completions on the same session.
        guard session != .none, audioFile == nil else {
            PaintADELog.event("Speech", "session ended during startup")
            return
        }

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            PaintADELog.event("Speech", "invalid input format")
            session = .none
            sessionGeneration += 1
            onStateChange?(false)
            onTranscript?(.failure(.recognizerUnavailable))
            return
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-\(UUID().uuidString).wav")
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                try? file.write(from: buffer)
            }
            audioEngine.prepare()
            try audioEngine.start()
            audioFile = file
            recordURL = url

            let max = DispatchWorkItem { [weak self] in
                guard let self, self.session == .listening || self.session == .menu else { return }
                PaintADELog.event("Speech", "maximum recording duration reached; auto-stopping")
                self.send()
            }
            maxTimer = max
            DispatchQueue.main.asyncAfter(deadline: .now() + maxRecordingDuration, execute: max)

            // Commit only now that the tap is installed and the engine runs:
            // on first launch the permission sheet can delay this arbitrarily,
            // and beeping earlier would promise listening we cannot keep.
            switch session {
            case .preRoll:
                arm()
            case .menu:
                onStateChange?(true)
                NSSound.beep()
            default:
                break
            }

            PaintADELog.event("Speech", "recording started", fields: ["session": session.rawValue])
        } catch {
            PaintADELog.failure("Speech", "recording failed", error: error)
            // Full cleanup — a leaked tap would crash the next installTap.
            audioEngine.stop()
            inputNode.removeTap(onBus: 0)
            try? FileManager.default.removeItem(at: url)
            session = .none
            sessionGeneration += 1
            onStateChange?(false)
            onTranscript?(.failure(.recognizerUnavailable))
        }
    }

    // MARK: - Transcription

    private func transcribe(_ url: URL, generation: Int) {
        switch config.speechInputEngine {
        case .grok:
            transcribeWithGrok(url, generation: generation)
        case .groq:
            if config.usesGroq {
                transcribeWithGroq(url, generation: generation)
            } else {
                transcribeLocally(url, generation: generation)
            }
        case .onDevice:
            transcribeLocally(url, generation: generation)
        case .automatic:
            if config.usesGroq {
                transcribeWithGroq(url, generation: generation)
            } else {
                transcribeLocally(url, generation: generation)
            }
        }
    }

    /// xAI's STT endpoint accepts repeated keyterm fields. Keep this list
    /// bounded and use the same product vocabulary as the other recognizers.
    private var recognitionKeyTerms: [String] {
        SpeechVocabulary.grokSTTKeyTerms
    }

    private func transcribeWithGrok(_ url: URL, generation: Int) {
        Task { @MainActor in
            do {
                let text = try await GrokTranscriber.transcribe(
                    fileURL: url,
                    keyTerms: self.recognitionKeyTerms
                )
                try? FileManager.default.removeItem(at: url)
                guard generation == self.transcriptGeneration else {
                    PaintADELog.event("Speech", "dropping stale Grok transcript")
                    return
                }
                self.deliver(text, source: "Grok")
            } catch {
                PaintADELog.failure("Speech", "Grok transcription failed; falling back", error: error)
                if self.config.usesGroq {
                    // Groq remains an independent user-selectable provider and
                    // is also the next cloud fallback for a failed Grok call.
                    self.transcribeWithGroq(url, generation: generation)
                } else {
                    self.transcribeLocally(url, generation: generation)
                }
            }
        }
    }

    private func transcribeWithGroq(_ url: URL, generation: Int) {
        guard let key = config.groqApiKey else {
            try? FileManager.default.removeItem(at: url)
            guard generation == transcriptGeneration else { return }
            onTranscript?(.failure(.network("no API key configured")))
            return
        }
        Task { @MainActor in
            do {
                let text = try await GroqTranscriber.transcribe(
                    fileURL: url,
                    apiKey: key,
                    prompt: self.recognitionPrompt
                )
                try? FileManager.default.removeItem(at: url)
                guard generation == self.transcriptGeneration else {
                PaintADELog.event("Speech", "dropping stale Groq transcript")
                    return
                }
                self.deliver(text, source: "Groq")
            } catch {
                PaintADELog.failure("Speech", "Groq transcription failed; falling back", error: error)
                if self.localRecognizer?.isAvailable == true {
                    // The local path takes over ownership (and cleanup) of the file.
                    self.transcribeLocally(url, generation: generation)
                } else {
                    try? FileManager.default.removeItem(at: url)
                    guard generation == self.transcriptGeneration else { return }
                    self.onTranscript?(.failure(.network("request failed")))
                }
            }
        }
    }

    /// Whisper prompt conditioning: glossary + declarative examples, with
    /// explicit Qwen/provider phonetics. Never lead with command verbs —
    /// Whisper sometimes echoes the prompt on noise, and an echoed
    /// imperative would execute.
    private var recognitionPrompt: String {
        SpeechVocabulary.recognitionPrompt()
    }

    private func transcribeLocally(_ url: URL, generation: Int) {
        guard let recognizer = localRecognizer, recognizer.isAvailable else {
            PaintADELog.event("Speech", "local recognizer unavailable")
            try? FileManager.default.removeItem(at: url)
            guard generation == transcriptGeneration else { return }
            onTranscript?(.failure(.recognizerUnavailable))
            return
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            guard let self else { return }
            guard status == .authorized else {
                PaintADELog.event("Speech", "speech recognition not authorized")
                try? FileManager.default.removeItem(at: url)
                DispatchQueue.main.async {
                    guard generation == self.transcriptGeneration else { return }
                    self.onTranscript?(.failure(.speechAuthDenied))
                }
                return
            }
            let request = SFSpeechURLRecognitionRequest(url: url)
            request.shouldReportPartialResults = false
            request.taskHint = .confirmation
            request.contextualStrings = SpeechVocabulary.contextualStrings()
            if #available(macOS 13.0, *) {
                request.addsPunctuation = false
            }
            var settled = false
            recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal, !settled {
                    settled = true
                    let text = result.bestTranscription.formattedString
                    try? FileManager.default.removeItem(at: url)
                    DispatchQueue.main.async {
                        guard generation == self.transcriptGeneration else { return }
                        self.deliver(text, source: "local")
                    }
                }
                if let error, !settled {
                    settled = true
                    let ns = error as NSError
                    let noSpeech = ns.domain == "kAFAssistantErrorDomain" && ns.code == 1110
                    PaintADELog.failure("Speech", "local recognition failed", error: error)
                    try? FileManager.default.removeItem(at: url)
                    DispatchQueue.main.async {
                        guard generation == self.transcriptGeneration else { return }
                        self.onTranscript?(.failure(noSpeech ? .noSpeech : .recognizerUnavailable))
                    }
                }
            }
        }
    }

    private func deliver(_ text: String, source: String) {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fixed = SpeechVocabulary.normalizeTranscript(raw)
        if fixed != raw {
            PaintADELog.sensitive("Speech", "transcript normalized", value: fixed, fields: [
                "source": source,
                "inputLength": String(raw.count),
            ])
        } else {
            PaintADELog.sensitive("Speech", "transcript received", value: fixed, fields: ["source": source])
        }
        if fixed.isEmpty || SpeechController.isPromptEcho(fixed, prompt: recognitionPrompt) {
            onTranscript?(.failure(.noSpeech))
        } else {
            onTranscript?(.success(fixed))
        }
    }

    /// Whisper is known to echo its conditioning prompt verbatim on silent or
    /// noisy audio. Treat transcripts containing a 5-word run of the prompt as
    /// silence rather than an executable command.
    static func isPromptEcho(_ text: String, prompt: String) -> Bool {
        func words(_ s: String) -> [String] {
            s.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
        }
        let t = words(text)
        let p = words(prompt)
        let window = 5
        guard t.count >= window, p.count >= window else { return false }
        for i in 0...(p.count - window) {
            let slice = p[i..<(i + window)]
            if t.indices.contains(where: { j in
                j + window <= t.count && t[j..<(j + window)].elementsEqual(slice)
            }) {
                return true
            }
        }
        return false
    }

    private func requestMicPermission(completion: @escaping (Bool) -> Void) {
        if #available(macOS 14.0, *) {
            AVAudioApplication.requestRecordPermission { granted in
                PaintADELog.event("Speech", "microphone permission result", fields: ["granted": String(granted)])
                DispatchQueue.main.async { completion(granted) }
            }
        } else {
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                PaintADELog.event("Speech", "microphone permission result", fields: ["granted": String(granted)])
                DispatchQueue.main.async { completion(granted) }
            }
        }
    }
}
