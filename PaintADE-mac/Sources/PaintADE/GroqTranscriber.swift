import Foundation

/// Transcribes an audio file using Groq's OpenAI-compatible Whisper endpoint.
/// Fast, accurate, supports German. Requires an API key (see AppConfig).
enum GroqTranscriber {
    enum TranscriptionError: Error, LocalizedError {
        case httpStatus(Int, String)
        case noText

        var errorDescription: String? {
            switch self {
            case .httpStatus(let code, let body): return "Groq HTTP \(code): \(body)"
            case .noText: return "Keine Transkription erhalten"
            }
        }
    }

    static func transcribe(
        fileURL: URL,
        apiKey: String,
        model: String = "whisper-large-v3-turbo",
        language: String = "de",
        prompt: String? = nil,
        temperature: Double = 0
    ) async throws -> String {
        guard let url = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions") else {
            throw TranscriptionError.noText
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let boundary = "Boundary-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let audioData = try Data(contentsOf: fileURL)
        var body = Data()
        body.appendField(boundary: boundary, name: "file", filename: "speech.wav", contentType: "audio/wav", data: audioData)
        body.appendField(boundary: boundary, name: "model", value: model)
        body.appendField(boundary: boundary, name: "language", value: language)
        body.appendField(boundary: boundary, name: "response_format", value: "json")
        // Deterministic first pass; Whisper auto-escalates (0.2 → 1.0) only when
        // a segment fails its quality checks — the rescue ladder we want.
        body.appendField(boundary: boundary, name: "temperature", value: String(temperature))
        // Prompt conditioning biases recognition toward our agent names and
        // command vocabulary (proper nouns are Whisper's weakest spot).
        if let prompt {
            body.appendField(boundary: boundary, name: "prompt", value: prompt)
        }
        body.append("--\(boundary)--\r\n")
        request.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let message = String(data: data, encoding: .utf8) ?? ""
            throw TranscriptionError.httpStatus(http.statusCode, message)
        }

        if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let text = json["text"] as? String {
            return text
        }
        throw TranscriptionError.noText
    }
}

private extension Data {
    mutating func appendField(boundary: String, name: String, value: String) {
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
        append("\(value)\r\n")
    }

    mutating func appendField(boundary: String, name: String, filename: String, contentType: String, data: Data) {
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n")
        append("Content-Type: \(contentType)\r\n\r\n")
        append(data)
        append("\r\n")
    }

    mutating func append(_ string: String) {
        if let data = string.data(using: .utf8) {
            append(data)
        }
    }
}
