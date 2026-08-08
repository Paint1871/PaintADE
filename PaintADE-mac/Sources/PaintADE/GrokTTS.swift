import AVFoundation
import Foundation

/// Standalone xAI Text-to-Speech for short PaintADE confirmations.
///
/// Realtime Voice and standalone TTS share the same xAI voice id (for example
/// `eve`), but they are separate transports. This class uses the existing
/// Grok CLI OAuth session and never copies its token into PaintADE's config.
/// The response is raw audio, kept in memory and handed directly to
/// AVAudioPlayer; no generated speech file is persisted.
final class GrokTTS: NSObject, AVAudioPlayerDelegate {
    private let voice: String
    private let session: URLSession
    private var player: AVAudioPlayer?
    /// Bumped on every speak/stop so a late response cannot play after a
    /// newer utterance or a barge-in.
    private var generation = 0

    init(voice: String = "eve") {
        self.voice = voice
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 40
        self.session = URLSession(configuration: configuration)
        super.init()
    }

    /// Synthesize and play `text`. Failures are reported on the main thread
    /// so SpeechFeedback can continue its local fallback chain.
    func speak(_ text: String, onFailure: (() -> Void)? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DispatchQueue.main.async { onFailure?() }
            return
        }

        generation += 1
        let gen = generation
        Task { [weak self] in
            guard let self else { return }
            do {
                let audio = try await self.synthesize(trimmed)
                guard gen == self.generation else { return }
                await MainActor.run {
                    guard gen == self.generation else { return }
                    self.play(audio, onFailure: onFailure)
                }
            } catch {
                PaintADELog.failure("GrokTTS", "synthesis failed", error: error)
                await MainActor.run {
                    guard gen == self.generation else { return }
                    onFailure?()
                }
            }
        }
    }

    /// Barge-in: stop playback and invalidate an in-flight request.
    func stopPlayback() {
        generation += 1
        player?.stop()
        player = nil
    }

    // MARK: - Network

    private enum TTSError: Error, LocalizedError {
        case httpStatus(Int)
        case invalidAudio

        var errorDescription: String? {
            switch self {
            case .httpStatus(let code): return "Grok TTS HTTP \(code)"
            case .invalidAudio: return "Grok TTS returned no playable audio"
            }
        }
    }

    private func synthesize(_ text: String) async throws -> Data {
        guard let endpoint = URL(string: "https://api.x.ai/v1/tts") else {
            throw TTSError.invalidAudio
        }
        let bearer = try await GrokOAuthStore.shared.bearerToken()
        let capped = text.count > 1_000 ? String(text.prefix(1_000)) : text
        let payload: [String: Any] = [
            "text": capped,
            "voice_id": voice,
            "language": AppLanguage.speechLanguageCode,
            "output_format": [
                "codec": "mp3",
                "sample_rate": 24_000,
                "bit_rate": 128_000,
            ],
            "text_normalization": true,
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw TTSError.httpStatus(status)
        }
        guard data.count > 128,
              let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"),
              contentType.lowercased().contains("audio") else {
            throw TTSError.invalidAudio
        }
        return data
    }

    // MARK: - Playback

    private func play(_ data: Data, onFailure: (() -> Void)?) {
        do {
            player?.stop()
            let audio = try AVAudioPlayer(data: data)
            audio.delegate = self
            player = audio
            guard audio.play() else {
                player = nil
                onFailure?()
                return
            }
            PaintADELog.event("GrokTTS", "speaking", fields: ["voice": voice])
        } catch {
            PaintADELog.failure("GrokTTS", "playback failed", error: error)
            player = nil
            onFailure?()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if self.player === player {
            self.player = nil
        }
    }
}
