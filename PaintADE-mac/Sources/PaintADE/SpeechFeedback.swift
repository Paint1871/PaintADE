import AVFoundation

/// Spoken feedback for agent actions, using the system text-to-speech engine.
/// Speech synthesis needs no special permissions (unlike speech recognition).
final class SpeechFeedback {
    private let synthesizer = AVSpeechSynthesizer()
    private let voice: AVSpeechSynthesisVoice?

    init(language: String = "de-DE") {
        voice = AVSpeechSynthesisVoice(language: language) ?? AVSpeechSynthesisVoice()
    }

    func speak(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.pitchMultiplier = 1.0
        synthesizer.speak(utterance)
    }
}
