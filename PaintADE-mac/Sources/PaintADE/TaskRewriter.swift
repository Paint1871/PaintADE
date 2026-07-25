import Foundation

/// Reformulates extracted task fragments into clean imperative sentences
/// before they are typed into an agent's terminal — "über Italien
/// recherchieren" becomes "Recherchiere über Italien." The agent CLIs behave
/// noticeably better with a real instruction than with a spoken fragment.
///
/// Fidelity rule: on ANY failure (network, model gone, empty output) the
/// ORIGINAL text is sent — a task is never blocked or silently dropped.
enum TaskRewriter {
    private static let systemPrompt = """
    Du formst sprachgesteuerte Aufgaben für KI-Coding-Agenten um.
    Mache aus dem Stichpunkt einen klaren deutschen Imperativ (1–2 Sätze).
    Strikte Regeln: inhaltlich NICHTS hinzufügen, weglassen oder umdeuten. \
    Fachbegriffe, Namen und Code-Begriffe exakt übernehmen. \
    Gib NUR den umgeformten Befehl aus — keine Anführungszeichen, keine Erklärungen, kein Markdown.
    """

    static func rewrite(_ task: String, config: AppConfig) async -> String {
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard config.taskRewrite, let key = config.groqApiKey, !key.isEmpty, !trimmed.isEmpty else {
            return task
        }
        let models = config.rewriteModel == config.rewriteModelFallback
            ? [config.rewriteModel]
            : [config.rewriteModel, config.rewriteModelFallback]
        for model in models {
            do {
                // Qwen3 models think before answering; /no_think switches that
                // off so the token budget goes to the rewrite, not a reasoning
                // chain (which also used to leak into/empty the answer).
                let prompt = model.hasPrefix("qwen") ? systemPrompt + "\n/no_think" : systemPrompt
                let raw = try await GroqChat.complete(
                    model: model,
                    systemPrompt: prompt,
                    userMessage: trimmed,
                    apiKey: key,
                    maxTokens: 400,
                    jsonMode: false
                )
                // Strip any leftover thinking blocks, then quotes/whitespace.
                let result = raw
                    .replacingOccurrences(of: "(?s)\\<think\\>.*?\\</think\\>\\s*", with: "", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'\n\r\t`"))
                if result.isEmpty {
                    print("[Rewrite] \(model): empty result — keeping original")
                    return task
                }
                if result.count > 300 {
                    print("[Rewrite] \(model): oversized result (\(result.count) chars) — keeping original")
                    return task
                }
                print("[Rewrite] \(model): '\(trimmed)' -> '\(result)'")
                return result
            } catch let error as GroqChat.ChatError {
                switch error {
                case .httpStatus(let code, _) where code == 404 || code == 429:
                    print("[Rewrite] \(model) unavailable (HTTP \(code)) — trying fallback model")
                    continue
                default:
                    print("[Rewrite] error: \(error.localizedDescription) — keeping original")
                    return task
                }
            } catch {
                print("[Rewrite] error: \(error.localizedDescription) — keeping original")
                return task
            }
        }
        return task
    }
}
