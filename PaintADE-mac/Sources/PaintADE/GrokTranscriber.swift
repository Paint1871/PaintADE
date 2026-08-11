import Foundation

/// Transcribes a short PaintADE recording through xAI's Speech-to-Text API.
///
/// The bearer comes from the existing Grok CLI OAuth session. The endpoint is
/// deliberately kept separate from GroqTranscriber so users can choose Grok,
/// Groq Whisper, or the local macOS recognizer without changing the other
/// voice paths.
enum GrokTranscriber {
    enum TranscriptionError: Error, LocalizedError {
        case httpStatus(Int)
        case noText

        var errorDescription: String? {
            switch self {
            case .httpStatus(let code): return "Grok STT HTTP \(code)"
            case .noText: return "No Grok transcription received"
            }
        }
    }

    static func transcribe(
        fileURL: URL,
        language: String = AppLanguage.speechLanguageCode,
        keyTerms: [String] = []
    ) async throws -> String {
        guard let endpoint = URL(string: "https://api.x.ai/v1/stt") else {
            throw TranscriptionError.noText
        }

        let bearer = try await GrokOAuthStore.shared.bearerToken()
        let audioData = try Data(contentsOf: fileURL)
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()

        // xAI requires the file to be the last multipart field.
        body.appendMultipartField(boundary: boundary, name: "format", value: "true")
        body.appendMultipartField(boundary: boundary, name: "language", value: language)
        for term in keyTerms
            .map(Self.sanitizedKeyTerm)
            .compactMap({ $0 })
            .prefix(SpeechVocabulary.grokSTTKeytermLimit) {
            body.appendMultipartField(boundary: boundary, name: "keyterm", value: term)
        }
        body.appendMultipartFile(
            boundary: boundary,
            name: "file",
            filename: "speech.wav",
            contentType: "audio/wav",
            data: audioData
        )
        body.appendUTF8("--\(boundary)--\r\n")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            _ = data
            throw TranscriptionError.httpStatus(status)
        }

        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let text = json["text"] as? String else {
            throw TranscriptionError.noText
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranscriptionError.noText }
        return trimmed
    }

    private static func sanitizedKeyTerm(_ raw: String) -> String? {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return nil }
        return String(term.prefix(50))
    }
}

private extension Data {
    mutating func appendMultipartField(boundary: String, name: String, value: String) {
        appendUTF8("--\(boundary)\r\n")
        appendUTF8("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
        appendUTF8("\(value)\r\n")
    }

    mutating func appendMultipartFile(
        boundary: String,
        name: String,
        filename: String,
        contentType: String,
        data: Data
    ) {
        appendUTF8("--\(boundary)\r\n")
        appendUTF8("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n")
        appendUTF8("Content-Type: \(contentType)\r\n\r\n")
        append(data)
        appendUTF8("\r\n")
    }

    mutating func appendUTF8(_ string: String) {
        if let data = string.data(using: .utf8) {
            append(data)
        }
    }
}
