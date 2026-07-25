import AVFoundation

/// Spoken feedback for agent actions. Uses Piper (natural, local) when configured,
/// otherwise falls back to the system text-to-speech voice.
/// Speech synthesis needs no special permissions (unlike speech recognition).
final class SpeechFeedback {
    private let synthesizer = AVSpeechSynthesizer()
    private let systemVoice: AVSpeechSynthesisVoice?
    private let piper: PiperSpeech?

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
        if let piper {
            piper.speak(text)
        } else {
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = systemVoice
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate
            utterance.pitchMultiplier = 1.0
            synthesizer.speak(utterance)
        }
    }
}
