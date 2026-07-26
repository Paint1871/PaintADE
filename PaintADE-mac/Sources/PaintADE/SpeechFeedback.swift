import AVFoundation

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
        systemVoice = AVSpeechSynthesisVoice(language: language) ?? AVSpeechSynthesisVoice()
        if config.usesPiper, let binary = config.piperBinary, let model = config.piperModel {
            piper = PiperSpeech(binary: binary, model: model)
            print("[TTS] using Piper (\(model))")
        } else {
            piper = nil
            print("[TTS] using system voice")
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
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = systemVoice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.pitchMultiplier = 1.0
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
