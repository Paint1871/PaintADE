import AppKit
import AVFoundation
import Speech

/// Push-to-talk speech recognition using the system Speech framework.
///
/// Press the hotkey to start listening (a beep confirms), speak, then press the
/// hotkey again to stop — the latest transcription is processed. The recognizer
/// also auto-finalizes when it detects a pause. Requires microphone + speech
/// recognition permission, which only work in the bundled app (see build_app.sh).
///
/// Run the bundle binary from a terminal to see the `[Speech]` diagnostic logs.
final class SpeechController {
    private let recognizer: SFSpeechRecognizer?
    private let audioEngine = AVAudioEngine()
    private var recognitionTask: SFSpeechRecognitionTask?
    private var isListening = false
    private var isFinalizing = false
    private var latestTranscript = ""

    /// Called with the recognized text (empty string signals a failure/permission issue).
    var onTranscript: ((String) -> Void)?
    /// Called when the listening state changes.
    var onStateChange: ((Bool) -> Void)?

    init(locale: String = "de-DE") {
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale))
        print("[Speech] init — recognizer available: \(recognizer?.isAvailable ?? false)")
    }

    var available: Bool {
        recognizer?.isAvailable ?? false
    }

    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            print("[Speech] authorization status: \(status.rawValue) (3 == authorized)")
            DispatchQueue.main.async { completion(status == .authorized) }
        }
    }

    func toggle() {
        print("[Speech] toggle — isListening: \(isListening)")
        isListening ? stop() : start()
    }

    func start() {
        guard !isListening, !isFinalizing else { return }
        guard let recognizer else {
            print("[Speech] no recognizer")
            onTranscript?("")
            return
        }
        guard recognizer.isAvailable else {
            print("[Speech] recognizer not available")
            onTranscript?("")
            return
        }
        requestAuthorization { [weak self] authorized in
            guard let self else { return }
            guard authorized else {
                print("[Speech] speech recognition not authorized")
                self.onTranscript?("")
                return
            }
            self.requestMicPermission { granted in
                guard granted else {
                    print("[Speech] microphone not authorized")
                    self.onTranscript?("")
                    return
                }
                self.beginRecording(with: recognizer)
            }
        }
    }

    func stop() {
        finalize()
    }

    /// Stop recording and deliver whatever was transcribed so far. Guarded so the
    /// auto-finalize (end of speech) and the manual stop don't double-deliver.
    private func finalize() {
        guard !isFinalizing else { return }
        isFinalizing = true
        defer { isFinalizing = false }

        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionTask?.cancel()
        recognitionTask = nil

        let wasListening = isListening
        isListening = false
        if wasListening {
            onStateChange?(false)
        }

        let text = latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        latestTranscript = ""
        print("[Speech] finalize — transcript: '\(text)'")
        if !text.isEmpty {
            onTranscript?(text)
        }
    }

    private func beginRecording(with recognizer: SFSpeechRecognizer) {
        latestTranscript = ""
        isFinalizing = false

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        print("[Speech] input format: \(format.sampleRate) Hz, \(format.channelCount) channel(s)")
        guard format.sampleRate > 0 else {
            print("[Speech] invalid input format — microphone not ready?")
            onTranscript?("")
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            print("[Speech] audioEngine.start failed: \(error)")
            onTranscript?("")
            return
        }

        isListening = true
        onStateChange?(true)
        NSSound.beep()
        print("[Speech] listening started")

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                self.latestTranscript = text
                print("[Speech] result (final: \(result.isFinal)): '\(text)'")
                if result.isFinal {
                    DispatchQueue.main.async { self.finalize() }
                }
            }
            if let error {
                print("[Speech] recognition error: \(error)")
                DispatchQueue.main.async { self.finalize() }
            }
        }
    }

    private func requestMicPermission(completion: @escaping (Bool) -> Void) {
        if #available(macOS 14.0, *) {
            AVAudioApplication.requestRecordPermission { granted in
                print("[Speech] microphone permission: \(granted)")
                DispatchQueue.main.async { completion(granted) }
            }
        } else {
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                print("[Speech] microphone permission: \(granted)")
                DispatchQueue.main.async { completion(granted) }
            }
        }
    }
}
