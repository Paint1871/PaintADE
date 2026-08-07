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

    /// Synthesize and play `text`. Calls `onFailure` on the main thread if
    /// synthesis or playback fails, so the caller can fall back to another
    /// voice instead of dropping the confirmation silently.
    func speak(_ text: String, onFailure: (() -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard let url = self.synthesize(text) else {
                DispatchQueue.main.async { onFailure?() }
                return
            }
            DispatchQueue.main.async { self.play(url, onFailure: onFailure) }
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
            PaintADELog.failure("Piper", "process failed", error: error)
            return nil
        }

        guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: outURL.path) else {
            PaintADELog.event("Piper", "synthesis failed", fields: ["status": String(process.terminationStatus)])
            return nil
        }
        return outURL
    }

    private func play(_ url: URL, onFailure: (() -> Void)? = nil) {
        do {
            player?.stop()
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            player = p
            tempFiles.append(url)
            p.play()
        } catch {
            PaintADELog.failure("Piper", "playback failed", error: error)
            try? FileManager.default.removeItem(at: url)
            onFailure?()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        for url in tempFiles {
            try? FileManager.default.removeItem(at: url)
        }
        tempFiles.removeAll()
    }

    /// Barge-in: stop playback immediately (manual stop does not fire
    /// audioPlayerDidFinishPlaying, so clean up the temp files here).
    func stopPlayback() {
        player?.stop()
        player = nil
        for url in tempFiles {
            try? FileManager.default.removeItem(at: url)
        }
        tempFiles.removeAll()
    }
}
