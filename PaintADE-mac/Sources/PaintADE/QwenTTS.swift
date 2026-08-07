import AVFoundation
import Foundation

/// Cloud TTS via Alibaba Model Studio / Qwen.
///
/// Supports two billing channels:
///
/// 1. **Token Plan** (`sk-sp-…` keys, International):
///    `POST https://token-plan.ap-southeast-1.maas.aliyuncs.com/api/v1/services/audio/tts/SpeechSynthesizer`
///    Model: `qwen-audio-3.0-tts-plus` · voices e.g. `longanlingxin`
///
/// 2. **Pay-as-you-go DashScope** (`sk-…` keys):
///    `POST …/services/aigc/multimodal-generation/generation`
///    Model: `qwen3-tts-flash` · voices e.g. `Cherry`
///
/// Failures surface through `onFailure` so the caller can fall back to Piper /
/// system voice without dropping the utterance.
final class QwenTTS: NSObject, AVAudioPlayerDelegate {
    enum Channel: String {
        /// Token Plan / Coding Plan subscription (`sk-sp-`).
        case tokenPlan
        /// Pay-as-you-go DashScope Singapore.
        case intl
        /// Pay-as-you-go DashScope Beijing.
        case cn
    }

    private let apiKey: String
    private let model: String
    private let voice: String
    private let languageType: String
    /// Style instruction for clearer German (Token Plan Instruct voices).
    private let instruction: String?
    private let channel: Channel
    private let baseURL: String
    private var player: AVAudioPlayer?
    private var tempFiles: [URL] = []
    /// Bumped on every speak/stop so a late network response never plays
    /// after the user barged in or a newer utterance started.
    private var generation = 0
    private let session: URLSession

    /// Optional Instruct text. Token Plan rejects many free-form instructions
    /// (`Instruction is invalid!`) — default is **off** so speech never falls
    /// back to Mac TTS. Set `qwenTtsInstruction` only after verifying the
    /// string against the API.
    static let defaultGermanInstruction: String? = nil

    init(
        apiKey: String,
        model: String? = nil,
        voice: String? = nil,
        languageType: String = "German",
        region: String = "token-plan",
        instruction: String? = nil
    ) {
        self.apiKey = apiKey
        self.languageType = languageType
        self.channel = Self.resolveChannel(apiKey: apiKey, region: region)
        // nil or empty → no instruction field (safe default).
        if let instruction, !instruction.isEmpty {
            self.instruction = instruction
        } else {
            self.instruction = nil
        }
        switch self.channel {
        case .tokenPlan:
            self.baseURL = "https://token-plan.ap-southeast-1.maas.aliyuncs.com/api/v1"
            self.model = (model?.isEmpty == false ? model! : "qwen-audio-3.0-tts-plus")
            self.voice = (voice?.isEmpty == false ? voice! : "longanlingxin")
        case .intl:
            self.baseURL = "https://dashscope-intl.aliyuncs.com/api/v1"
            self.model = (model?.isEmpty == false ? model! : "qwen3-tts-flash")
            // Lenn is documented as the German-leaning voice on qwen3-tts-flash.
            self.voice = (voice?.isEmpty == false ? voice! : "Lenn")
        case .cn:
            self.baseURL = "https://dashscope.aliyuncs.com/api/v1"
            self.model = (model?.isEmpty == false ? model! : "qwen3-tts-flash")
            self.voice = (voice?.isEmpty == false ? voice! : "Lenn")
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 40
        self.session = URLSession(configuration: config)
        super.init()
    }

    /// Prefer Token Plan for `sk-sp-` keys; region overrides when explicit.
    static func resolveChannel(apiKey: String, region: String) -> Channel {
        let r = region.lowercased()
        if r == "token-plan" || r == "token" || r == "tokenplan" { return .tokenPlan }
        if r == "cn" || r == "beijing" { return .cn }
        if r == "intl" || r == "singapore" { return .intl }
        // Auto: subscription keys → Token Plan international host.
        if apiKey.hasPrefix("sk-sp-") || apiKey.hasPrefix("sk-tok-") {
            return .tokenPlan
        }
        return .intl
    }

    /// Synthesize and play `text`. Calls `onFailure` on the main thread if
    /// synthesis, download, or playback fails.
    ///
    /// If a custom `instruction` is rejected by the API, retries once without
    /// it so a bad Instruct string never permanently silences Qwen TTS.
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
                try await self.synthesizeAndPlay(
                    trimmed, generation: gen, allowInstruction: self.instruction != nil, onFailure: onFailure
                )
            } catch {
                // Retry without instruction when Instruct is the failure mode.
                let looksLikeBadInstruction = self.instruction != nil
                    && (error as? TTSError)?.isInstructionRelated == true
                if looksLikeBadInstruction {
                    PaintADELog.event("QwenTTS", "instruction rejected; retrying without instruction")
                    do {
                        try await self.synthesizeAndPlay(
                            trimmed, generation: gen, allowInstruction: false, onFailure: onFailure
                        )
                        return
                    } catch {
                        PaintADELog.failure("QwenTTS", "fallback synthesis failed", error: error)
                    }
                } else {
                    PaintADELog.failure("QwenTTS", "synthesis failed", error: error)
                }
                await MainActor.run {
                    guard gen == self.generation else { return }
                    onFailure?()
                }
            }
        }
    }

    private func synthesizeAndPlay(
        _ text: String,
        generation gen: Int,
        allowInstruction: Bool,
        onFailure: (() -> Void)?
    ) async throws {
        let url = try await synthesizeURL(for: text, includeInstruction: allowInstruction)
        guard gen == generation else { return }
        let local = try await download(url)
        guard gen == generation else {
            try? FileManager.default.removeItem(at: local)
            return
        }
        await MainActor.run {
            guard gen == self.generation else {
                try? FileManager.default.removeItem(at: local)
                return
            }
            self.play(local, onFailure: onFailure)
        }
    }

    func stopPlayback() {
        generation += 1
        player?.stop()
        player = nil
        cleanupTempFiles()
    }

    // MARK: - Network

    private enum TTSError: Error, LocalizedError {
        case badURL
        case httpStatus(Int, instructionRelated: Bool = false)
        case noAudioURL
        case downloadFailed

        var isInstructionRelated: Bool {
            if case .httpStatus(_, let instructionRelated) = self { return instructionRelated }
            return false
        }

        var errorDescription: String? {
            switch self {
            case .badURL: return "invalid DashScope URL"
            case .httpStatus(let code, _): return "Qwen TTS HTTP \(code)"
            case .noAudioURL: return "Qwen TTS response had no audio URL"
            case .downloadFailed: return "Qwen TTS audio download failed"
            }
        }
    }

    private func synthesizeURL(for text: String, includeInstruction: Bool = true) async throws -> URL {
        let path: String
        let payload: [String: Any]
        // Cap length — butler lines are short; long dumps get truncated.
        let capped = text.count > 500 ? String(text.prefix(500)) : text

        switch channel {
        case .tokenPlan:
            // CosyVoice / Qwen-Audio-TTS SpeechSynthesizer API.
            path = "/services/audio/tts/SpeechSynthesizer"
            var input: [String: Any] = [
                "text": capped,
                "voice": voice,
                "format": "wav",
                "sample_rate": 24000,
            ]
            // language_hints improves German numbers/abbreviations when set.
            let hint = languageHintCode(languageType)
            if let hint {
                input["language_hints"] = [hint]
            }
            // Only send instruction when explicitly configured AND allowed —
            // Token Plan often returns "Instruction is invalid!" for free-form text.
            if includeInstruction, let instruction, !instruction.isEmpty {
                input["instruction"] = instruction
            }
            payload = [
                "model": model,
                "input": input,
            ]
        case .intl, .cn:
            // Multimodal generation API (qwen3-tts-flash family).
            path = "/services/aigc/multimodal-generation/generation"
            var input: [String: Any] = [
                "text": capped,
                "voice": voice,
                "language_type": languageType,
            ]
            if includeInstruction, let instruction, !instruction.isEmpty {
                input["instructions"] = instruction
            }
            payload = [
                "model": model,
                "input": input,
            ]
        }

        guard let endpoint = URL(string: "\(baseURL)\(path)") else {
            throw TTSError.badURL
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let body = String(data: data, encoding: .utf8)?.lowercased() ?? ""
            throw TTSError.httpStatus(
                http.statusCode,
                instructionRelated: body.contains("instruction") || body.contains("invalidparameter")
            )
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TTSError.noAudioURL
        }
        if let code = json["code"] as? String, !code.isEmpty {
            let message = (json["message"] as? String) ?? code
            throw TTSError.httpStatus(
                400,
                instructionRelated: (code + " " + message).lowercased().contains("instruction")
                    || (code + " " + message).lowercased().contains("invalidparameter")
            )
        }
        let audioURLString: String? = {
            if let output = json["output"] as? [String: Any],
               let audio = output["audio"] as? [String: Any],
               let url = audio["url"] as? String, !url.isEmpty {
                return url
            }
            if let output = json["output"] as? [String: Any],
               let url = output["audio_url"] as? String, !url.isEmpty {
                return url
            }
            return nil
        }()
        guard let audioURLString else {
            throw TTSError.noAudioURL
        }
        // DashScope often returns http:// OSS URLs. App Transport Security
        // blocks cleartext loads in the .app bundle → silent fallback to
        // Mac TTS. Prefer HTTPS (same object, verified working).
        let secure = audioURLString.hasPrefix("http://")
            ? "https://" + audioURLString.dropFirst("http://".count)
            : audioURLString
        guard let audioURL = URL(string: secure) else {
            throw TTSError.noAudioURL
        }
        PaintADELog.event("QwenTTS", "audio ready", fields: [
            "channel": channel.rawValue,
            "model": model,
            "voice": voice,
        ])
        return audioURL
    }

    private func languageHintCode(_ languageType: String) -> String? {
        switch languageType.lowercased() {
        case "german", "de", "de-de": return "de"
        case "english", "en", "en-us", "en-gb": return "en"
        case "chinese", "zh", "zh-cn": return "zh"
        case "french", "fr": return "fr"
        case "auto", "": return nil
        default: return nil
        }
    }

    private func download(_ remote: URL) async throws -> URL {
        let (tempURL, response) = try await session.download(from: remote)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw TTSError.downloadFailed
        }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-qwen-tts-\(UUID().uuidString).wav")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }

    // MARK: - Playback

    private func play(_ url: URL, onFailure: (() -> Void)?) {
        do {
            player?.stop()
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            player = p
            tempFiles.append(url)
            guard p.play() else {
                cleanupTempFiles()
                onFailure?()
                return
            }
        } catch {
            PaintADELog.failure("QwenTTS", "playback failed", error: error)
            try? FileManager.default.removeItem(at: url)
            onFailure?()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        cleanupTempFiles()
    }

    private func cleanupTempFiles() {
        for url in tempFiles {
            try? FileManager.default.removeItem(at: url)
        }
        tempFiles.removeAll()
    }
}
