import AVFoundation

/// Keeps the native voice pleasant without introducing a cloud dependency.
/// The system may only have a basic English voice installed; in that case the
/// ranking deliberately falls back rather than failing to speak at all.
enum SystemSpeechProfile {
    static func preferredVoice(language: String = AppLanguage.localeIdentifier) -> AVSpeechSynthesisVoice? {
        let matchingVoices = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.caseInsensitiveCompare(language) == .orderedSame || $0.language.lowercased().hasPrefix("en") }
        guard !matchingVoices.isEmpty else {
            return AVSpeechSynthesisVoice(language: language) ?? AVSpeechSynthesisVoice()
        }
        return matchingVoices.max { lhs, rhs in
            rank(lhs, preferredLanguage: language) < rank(rhs, preferredLanguage: language)
        }
    }

    /// Speak initialisms as letters, while leaving agent and project names
    /// intact. This is intentionally small: aggressive text rewriting tends
    /// to make confirmations sound less trustworthy.
    static func speakable(_ text: String) -> String {
        text
            .replacingOccurrences(of: "CLI", with: "C L I")
            .replacingOccurrences(of: "URL", with: "U R L")
    }

    private static func rank(_ voice: AVSpeechSynthesisVoice, preferredLanguage: String) -> Int {
        let languageBonus = voice.language.caseInsensitiveCompare(preferredLanguage) == .orderedSame ? 10 : 0
        let quality: Int
        switch voice.quality {
        case .premium: quality = 3
        case .enhanced: quality = 2
        case .default: quality = 1
        @unknown default: quality = 0
        }
        return languageBonus + quality
    }
}

/// Spoken feedback for agent actions.
///
/// Engine preference (Fusion voice out):
/// 1. **Grok TTS** (xAI OAuth) — the same voice id as Realtime Voice
/// 2. **Qwen TTS** (DashScope cloud) — natural English voice
/// 3. **Piper** (local) — offline natural voice when configured
/// 4. **System AVSpeech** — always-available last resort
///
/// On failure the next engine in the chain is tried so a network blip never
/// silences a safety confirmation.
final class SpeechFeedback {
    private let synthesizer = AVSpeechSynthesizer()
    private let systemVoice: AVSpeechSynthesisVoice?
    private var grok: GrokTTS?
    private var qwen: QwenTTS?
    private var piper: PiperSpeech?
    private var primaryEngine: String
    private(set) var isSuppressed = false

    /// The last spoken text and when speaking started — used by the echo
    /// guard so the mic picking up the app's own voice cannot trigger commands.
    private(set) var lastUtterance: String?
    private(set) var lastSpokeAt: Date?
    /// Cloud TTS has no `isSpeaking` hook. Estimate playback so the echo
    /// guard covers Grok/Qwen/Piper instead of only the first second.
    private var estimatedSpeechEnd: Date?

    init(config: AppConfig, language: String = AppLanguage.localeIdentifier) {
        systemVoice = SystemSpeechProfile.preferredVoice(language: language)
        primaryEngine = config.ttsEngine
        applyEngines(from: config)
    }

    /// Hot-reload after Settings save (keys / TTS engine) without restarting the app.
    func reconfigure(with config: AppConfig) {
        interrupt()
        primaryEngine = config.ttsEngine
        applyEngines(from: config)
    }

    /// Grok Realtime owns the microphone/output conversation while active.
    /// Suppress every normal PaintADE acknowledgement so two voices cannot
    /// speak over the same interaction.
    func setSuppressed(_ suppressed: Bool) {
        guard isSuppressed != suppressed else { return }
        isSuppressed = suppressed
        if suppressed {
            interrupt()
        }
    }

    private func applyEngines(from config: AppConfig) {
        grok = GrokTTS(voice: config.grokRealtimeVoice)

        if config.usesDashScope, let key = config.dashscopeApiKey {
            qwen = QwenTTS(
                apiKey: key,
                model: config.qwenTtsModel,
                voice: config.qwenTtsVoice,
                languageType: config.qwenTtsLanguage,
                region: config.qwenTtsRegion,
                instruction: config.qwenTtsInstruction
            )
            let instrNote: String = {
                if let i = config.qwenTtsInstruction, !i.isEmpty { return "custom-instr" }
                return "no-instr"
            }()
            print("[TTS] Qwen channel=\(QwenTTS.resolveChannel(apiKey: key, region: config.qwenTtsRegion).rawValue) model=\(config.qwenTtsModel) voice=\(config.qwenTtsVoice) \(instrNote)")
        } else {
            qwen = nil
        }

        if config.piperConfigured, let binary = config.piperBinary, let model = config.piperModel {
            piper = PiperSpeech(binary: binary, model: model)
        } else {
            piper = nil
        }

        switch config.ttsEngine {
        case "off":
            print("[TTS] primary=off (visual feedback only)")
        case "grok":
            print("[TTS] primary=Grok TTS (OAuth / voice \(config.grokRealtimeVoice))")
        case "qwen" where qwen != nil:
            print("[TTS] primary=Qwen (\(config.qwenTtsModel) / \(config.qwenTtsVoice) / \(config.qwenTtsRegion))")
        case "piper" where piper != nil:
            print("[TTS] primary=Piper (\(config.piperModel ?? "?"))")
        default:
            let selected = systemVoice.map { "\($0.name) [\($0.quality)]" } ?? "System default"
            print("[TTS] primary=system voice: \(selected)")
        }
        if config.ttsEngine != "grok" {
            print("[TTS] Grok TTS available as selectable engine (OAuth / voice \(config.grokRealtimeVoice))")
        }
        if qwen != nil && config.ttsEngine != "qwen" {
            print("[TTS] Qwen available as fallback")
        }
        if piper != nil && config.ttsEngine != "piper" {
            print("[TTS] Piper available as fallback")
        }
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard primaryEngine != "off" else {
            // Text-only is a deliberate modality, not a failed fallback.
            return
        }
        guard !isSuppressed else {
            print("[TTS] suppressed while Grok Realtime Voice is active")
            return
        }
        lastUtterance = trimmed
        lastSpokeAt = Date()
        estimatedSpeechEnd = Date().addingTimeInterval(Self.estimatedDuration(for: trimmed))

        // Prefer the configured primary engine, then cascade.
        switch primaryEngine {
        case "grok":
            speakWithGrok(trimmed, then: { [weak self] in
                self?.speakWithQwen(trimmed, then: { [weak self] in
                    self?.speakWithPiper(trimmed, then: { [weak self] in
                        self?.speakWithSystem(trimmed)
                    })
                })
            })
        case "qwen":
            speakWithQwen(trimmed, then: { [weak self] in
                self?.speakWithPiper(trimmed, then: { [weak self] in
                    self?.speakWithSystem(trimmed)
                })
            })
        case "piper":
            speakWithPiper(trimmed, then: { [weak self] in
                self?.speakWithQwen(trimmed, then: { [weak self] in
                    self?.speakWithSystem(trimmed)
                })
            })
        default:
            // system primary: still try Qwen if the key is there and user
            // might have forgotten ttsEngine — no: stick to system for
            // predictable offline behaviour when engine is "system".
            speakWithSystem(trimmed)
        }
    }

    /// Barge-in: cut the current utterance short.
    func interrupt() {
        synthesizer.stopSpeaking(at: .immediate)
        grok?.stopPlayback()
        qwen?.stopPlayback()
        piper?.stopPlayback()
        estimatedSpeechEnd = Date()
    }

    /// True while an utterance is playing (or finished within `window`
    /// seconds — room echo lingers briefly after playback stops).
    func wasSpeakingRecently(within window: TimeInterval) -> Bool {
        if synthesizer.isSpeaking { return true }
        let now = Date()
        if let estimatedSpeechEnd, now < estimatedSpeechEnd.addingTimeInterval(window) {
            return true
        }
        guard let lastSpokeAt else { return false }
        return now.timeIntervalSince(lastSpokeAt) < window
    }

    private static func estimatedDuration(for text: String) -> TimeInterval {
        let characters = Double(max(1, text.count))
        return min(15, max(1.2, characters / 14.0))
    }

    // MARK: - Engines

    private func speakWithGrok(_ text: String, then onFailure: @escaping () -> Void) {
        guard let grok else {
            print("[TTS] Grok TTS unavailable — cascading")
            onFailure()
            return
        }
        print("[TTS] speaking via Grok TTS…")
        grok.speak(text) {
            print("[TTS] Grok TTS failed — cascading fallback")
            onFailure()
        }
    }

    private func speakWithQwen(_ text: String, then onFailure: @escaping () -> Void) {
        guard let qwen else {
            print("[TTS] Qwen not configured (missing dashscopeApiKey?) — cascading")
            onFailure()
            return
        }
        print("[TTS] speaking via Qwen…")
        qwen.speak(text) {
            print("[TTS] Qwen failed — cascading fallback (you will hear Mac/Piper)")
            onFailure()
        }
    }

    private func speakWithPiper(_ text: String, then onFailure: @escaping () -> Void) {
        guard let piper else {
            onFailure()
            return
        }
        print("[TTS] speaking via Piper…")
        piper.speak(text) {
            print("[TTS] Piper failed — cascading fallback")
            onFailure()
        }
    }

    private func speakWithSystem(_ text: String) {
        print("[TTS] speaking via system AVSpeech")
        let utterance = AVSpeechUtterance(string: SystemSpeechProfile.speakable(text))
        utterance.voice = systemVoice
        // Slightly calmer than the system default; brief phrase spacing makes
        // acknowledgements sound deliberate without becoming sluggish.
        utterance.rate = 0.47
        utterance.pitchMultiplier = 0.96
        utterance.volume = 0.94
        utterance.preUtteranceDelay = 0.02
        utterance.postUtteranceDelay = 0.10
        synthesizer.speak(utterance)
    }
}

/// The same feedback channel serves typed and spoken commands. Speech output
/// can be explicitly disabled, in which case the visual command feedback
/// remains the source of truth.
extension SpeechFeedback: FeedbackChannel {
    func respond(_ text: String) {
        speak(text)
    }
}

/// Detects mic pickup of the app's own voice: a transcript that is mostly a
/// verbatim copy of what the app just said is dropped as an echo.
enum EchoGuard {
    /// Token overlap of `transcript` against `spoken`, ≥ threshold with at
    /// least `minWords` tokens. Short commands ("Ja, mach.") never qualify.
    static func isEcho(transcript: String, spoken: String, threshold: Double = 0.8, minWords: Int = 4) -> Bool {
        func tokens(_ s: String) -> Set<String> {
            Set(s.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init))
        }
        let t = tokens(transcript)
        let sp = tokens(spoken)
        guard t.count >= minWords, !sp.isEmpty else { return false }
        let overlap = Double(t.intersection(sp).count) / Double(t.count)
        return overlap >= threshold
    }
}
