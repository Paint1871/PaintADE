import AppKit
import AVFoundation
import Speech

/// Push-to-talk speech capture. Press the hotkey to start recording (a beep
/// confirms), speak, press the hotkey again to stop. The recording is then
/// transcribed — via Groq's Whisper API when an API key is configured, otherwise
/// via the on-device SFSpeechRecognizer.
///
/// Run the bundle binary from a terminal to see the `[Speech]` diagnostic logs.
final class SpeechController {
    private let config: AppConfig
    private let audioEngine = AVAudioEngine()
    private let localRecognizer: SFSpeechRecognizer?
    private var audioFile: AVAudioFile?
    private var recordURL: URL?
    private var isListening = false

    /// Called with the recognized text (empty string signals failure / nothing heard).
    var onTranscript: ((String) -> Void)?
    /// Called when the listening state changes.
    var onStateChange: ((Bool) -> Void)?

    init(config: AppConfig, locale: String = "de-DE") {
        self.config = config
        self.localRecognizer = SFSpeechRecognizer(locale: Locale(identifier: locale))
        print("[Speech] init — Groq configured: \(config.usesGroq), local recognizer available: \(localRecognizer?.isAvailable ?? false)")
    }

    var available: Bool {
        config.usesGroq || (localRecognizer?.isAvailable ?? false)
    }

    func toggle() {
        print("[Speech] toggle — isListening: \(isListening)")
        isListening ? stop() : start()
    }

    func start() {
        guard !isListening else { return }
        requestMicPermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                print("[Speech] microphone not authorized")
                self.onTranscript?("")
                return
            }
            self.beginRecording()
        }
    }

    func stop() {
        guard isListening else { return }
        isListening = false
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        audioFile = nil
        onStateChange?(false)
        guard let url = recordURL else { return }
        recordURL = nil
        transcribe(url)
    }

    // MARK: - Recording

    private func beginRecording() {
        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            print("[Speech] invalid input format — microphone not ready?")
            onTranscript?("")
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
            isListening = true
            onStateChange?(true)
            NSSound.beep()
            print("[Speech] listening started")
        } catch {
            print("[Speech] recording failed: \(error)")
            onTranscript?("")
        }
    }

    // MARK: - Transcription

    private func transcribe(_ url: URL) {
        if config.usesGroq {
            transcribeWithGroq(url)
        } else {
            transcribeLocally(url)
        }
    }

    private func transcribeWithGroq(_ url: URL) {
        guard let key = config.groqApiKey else {
            onTranscript?("")
            return
        }
        Task { @MainActor in
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                let text = try await GroqTranscriber.transcribe(fileURL: url, apiKey: key)
                print("[Speech] Groq transcript: '\(text)'")
                onTranscript?(text)
            } catch {
                print("[Speech] Groq error: \(error.localizedDescription)")
                onTranscript?("")
            }
        }
    }

    private func transcribeLocally(_ url: URL) {
        guard let recognizer = localRecognizer, recognizer.isAvailable else {
            print("[Speech] local recognizer unavailable")
            onTranscript?("")
            return
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            guard let self else { return }
            guard status == .authorized else {
                print("[Speech] speech recognition not authorized")
                DispatchQueue.main.async { self.onTranscript?("") }
                return
            }
            let request = SFSpeechURLRecognitionRequest(url: url)
            request.shouldReportPartialResults = false
            recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    let text = result.bestTranscription.formattedString
                    print("[Speech] local transcript: '\(text)'")
                    try? FileManager.default.removeItem(at: url)
                    DispatchQueue.main.async { self.onTranscript?(text) }
                }
                if error != nil {
                    print("[Speech] local recognition error: \(error!.localizedDescription)")
                    try? FileManager.default.removeItem(at: url)
                    DispatchQueue.main.async { self.onTranscript?("") }
                }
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
