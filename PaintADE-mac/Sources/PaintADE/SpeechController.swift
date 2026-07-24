import AVFoundation
import Speech

/// Push-to-talk speech recognition using the system Speech framework.
///
/// Audio is streamed into an `SFSpeechAudioBufferRecognitionRequest`; the final
/// transcription is delivered via `onTranscript`. Requires microphone + speech
/// recognition permission, which only work in the bundled app (see build_app.sh).
final class SpeechController {
    private let recognizer: SFSpeechRecognizer?
    private let audioEngine = AVAudioEngine()
    private var recognitionTask: SFSpeechRecognitionTask?
    private var isListening = false

    /// Called with the final recognized text.
    var onTranscript: ((String) -> Void)?
    /// Called when the listening state changes.
    var onStateChange: ((Bool) -> Void)?

    init(locale: String = "de-DE") {
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale))
    }

    var available: Bool {
        recognizer?.isAvailable ?? false
    }

    /// Request speech-recognition authorization (shows the system prompt on first use).
    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async { completion(status == .authorized) }
        }
    }

    func toggle() {
        isListening ? stop() : start()
    }

    func start() {
        guard !isListening else { return }
        guard let recognizer, recognizer.isAvailable else {
            onTranscript?("")
            return
        }
        requestAuthorization { [weak self] authorized in
            guard authorized else {
                self?.onTranscript?("")
                return
            }
            self?.requestMicPermission { granted in
                guard granted else {
                    self?.onTranscript?("")
                    return
                }
                self?.beginRecording(with: recognizer)
            }
        }
    }

    func stop() {
        guard isListening else { return }
        isListening = false
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionTask?.finish()
        recognitionTask = nil
        onStateChange?(false)
    }

    private func beginRecording(with recognizer: SFSpeechRecognizer) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            onTranscript?("")
            return
        }

        isListening = true
        onStateChange?(true)

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result, result.isFinal {
                let text = result.bestTranscription.formattedString
                self.onTranscript?(text)
            }
            if error != nil || (result?.isFinal ?? false) {
                self.stop()
            }
        }
    }

    private func requestMicPermission(completion: @escaping (Bool) -> Void) {
        if #available(macOS 14.0, *) {
            AVAudioApplication.requestRecordPermission { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        } else {
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        }
    }
}
