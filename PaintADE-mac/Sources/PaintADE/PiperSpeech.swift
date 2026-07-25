import AVFoundation
import Foundation

/// Text-to-speech via the Piper CLI (https://github.com/rhasspy/piper).
/// Synthesizes text to a WAV file on a background thread, then plays it.
/// Piper must be installed and a voice model downloaded (see config.json).
final class PiperSpeech: NSObject, AVAudioPlayerDelegate {
    private let binary: String
    private let model: String
    private var player: AVAudioPlayer?
    private var tempFiles: [URL] = []

    init(binary: String, model: String) {
        self.binary = binary
        self.model = model
        super.init()
    }

    func speak(_ text: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, let url = self.synthesize(text) else { return }
            DispatchQueue.main.async { self.play(url) }
        }
    }

    private func synthesize(_ text: String) -> URL? {
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-tts-\(UUID().uuidString).wav")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["--model", model, "--output_file", outURL.path]
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = Pipe()
        process.standardError = Pipe()

        do {
            try process.run()
            input.fileHandleForWriting.write(Data(text.utf8))
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        } catch {
            print("[Piper] run error: \(error)")
            return nil
        }

        guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: outURL.path) else {
            print("[Piper] synthesis failed (status \(process.terminationStatus))")
            return nil
        }
        return outURL
    }

    private func play(_ url: URL) {
        do {
            player?.stop()
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            player = p
            tempFiles.append(url)
            p.play()
        } catch {
            print("[Piper] playback error: \(error)")
            try? FileManager.default.removeItem(at: url)
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        for url in tempFiles {
            try? FileManager.default.removeItem(at: url)
        }
        tempFiles.removeAll()
    }
}
