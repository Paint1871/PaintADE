import AVFoundation

/// Keeps the native voice pleasant without introducing a cloud dependency.
/// The system may only have a basic German voice installed; in that case the
/// ranking deliberately falls back rather than failing to speak at all.
enum SystemSpeechProfile {
    static func preferredGermanVoice(language: String = "de-DE") -> AVSpeechSynthesisVoice? {
        let germanVoices = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.lowercased().hasPrefix("de") }
        guard !germanVoices.isEmpty else {
            return AVSpeechSynthesisVoice(language: language) ?? AVSpeechSynthesisVoice()
        }
        return germanVoices.max { lhs, rhs in
            rank(lhs, preferredLanguage: language) < rank(rhs, preferredLanguage: language)
        }
    }

    /// Speak initialisms as letters, while leaving agent and project names
    /// intact. This is intentionally small: aggressive text rewriting tends
    /// to make German confirmations sound less trustworthy.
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

/// Spoken feedback for agent actions. Uses Piper (natural, local) when configured,
/// otherwise the system text-to-speech voice. If Piper fails at runtime (missing
/// binary, bad model, playback error), the utterance falls back to the system
/// voice instead of being dropped silently.
/// Speech synthesis needs no special permissions (unlike speech recognition).
final class SpeechFeedback {
    private let synthesizer = AVSpeechSynthesizer()
    private let systemVoice: AVSpeechSynthesisVoice?
    private let piper: PiperSpeech?

    /// The last spoken text and when speaking started — used by the echo
    /// guard so the mic picking up the app's own voice cannot trigger commands.
    private(set) var lastUtterance: String?
    private(set) var lastSpokeAt: Date?

    init(config: AppConfig, language: String = "de-DE") {
        systemVoice = SystemSpeechProfile.preferredGermanVoice(language: language)
        if config.usesPiper, let binary = config.piperBinary, let model = config.piperModel {
            piper = PiperSpeech(binary: binary, model: model)
            print("[TTS] using Piper (\(model))")
        } else {
            piper = nil
            let selected = systemVoice.map { "\($0.name) [\($0.quality)]" } ?? "Systemstandard"
            print("[TTS] using system voice: \(selected)")
        }
    }

    func speak(_ text: String) {
        lastUtterance = text
        lastSpokeAt = Date()
        if let piper {
            piper.speak(text) { [weak self] in
                print("[TTS] Piper failed — falling back to system voice")
                self?.speakWithSystem(text)
            }
        } else {
            speakWithSystem(text)
        }
    }

    /// Barge-in: cut the current utterance short.
    func interrupt() {
        synthesizer.stopSpeaking(at: .immediate)
        piper?.stopPlayback()
    }

    /// True while an utterance is playing (or finished within `window`
    /// seconds — room echo lingers briefly after playback stops).
    func wasSpeakingRecently(within window: TimeInterval) -> Bool {
        if synthesizer.isSpeaking { return true }
        guard let lastSpokeAt else { return false }
        return Date().timeIntervalSince(lastSpokeAt) < window
    }

    private func speakWithSystem(_ text: String) {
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

/// The butler speaks for both modalities — typed commands get spoken
/// confirmations too (v1 identity; the FeedbackChannel seam makes a mute
/// knob or visual channel a small later change).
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
