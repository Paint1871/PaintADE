import Foundation

/// Minimal Groq chat-completions client (mirrors GroqTranscriber's style).
/// Always requests JSON-only responses; schema enforcement happens in
/// IntentRouter (Llama guarantees parseable JSON via `json_object`, but not
/// schema conformance — the normalize pass repairs or rejects).
enum GroqChat {
    enum ChatError: Error, LocalizedError {
        case httpStatus(Int, String)
        case noContent

        var errorDescription: String? {
            switch self {
            case .httpStatus(let code, let body): return "Groq chat HTTP \(code): \(body)"
            case .noContent: return "no content from chat completion"
            }
        }
    }

    static func complete(
        model: String,
        systemPrompt: String,
        userMessage: String,
        apiKey: String,
        maxTokens: Int = 300,
        timeout: TimeInterval = 5,
        jsonMode: Bool = true,
        extraFields: [String: Any] = [:]
    ) async throws -> String {
        guard let url = URL(string: "https://api.groq.com/openai/v1/chat/completions") else {
            throw ChatError.noContent
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var payload: [String: Any] = [
            "model": model,
            "temperature": 0,
            "max_tokens": maxTokens,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userMessage],
            ],
        ]
        if jsonMode {
            payload["response_format"] = ["type": "json_object"]
        }
        for (key, value) in extraFields {
            payload[key] = value
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let message = String(data: data, encoding: .utf8) ?? ""
            throw ChatError.httpStatus(http.statusCode, message)
        }

        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String,
              !content.isEmpty else {
            throw ChatError.noContent
        }
        return content
    }
}
