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
    Gib NUR den umgeformten Befehl in einer einzigen Zeile aus — keine Einleitung, \
    keine Anführungszeichen, keine Erklärungen, kein Markdown.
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
                // Qwen3 models think by default and stream the reasoning into
                // the answer (observed: 1500+ chars of reasoning, no rewrite).
                // The Groq model card documents reasoning_effort=none as the
                // off switch (the /no_think prompt convention does not apply).
                let extra: [String: Any] = model.hasPrefix("qwen")
                    ? ["reasoning_effort": "none"]
                    : [:]
                let raw = try await GroqChat.complete(
                    model: model,
                    systemPrompt: systemPrompt,
                    userMessage: trimmed,
                    apiKey: key,
                    maxTokens: 400,
                    jsonMode: false,
                    extraFields: extra
                )
                // Defensive extraction: strip any leftover thinking blocks,
                // keep the first non-empty line, drop surrounding quotes.
                let withoutThinking = raw
                    .replacingOccurrences(of: "(?s)\\<think\\>.*?\\</think\\>\\s*", with: "", options: .regularExpression)
                let firstLine = withoutThinking
                    .split(whereSeparator: { $0.isNewline })
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty } ?? ""
                let result = firstLine.trimmingCharacters(in: CharacterSet(charactersIn: " \"'`*"))
                if result.isEmpty {
                    PaintADELog.event("Rewrite", "empty result", fields: [
                        "model": model,
                        "inputLength": String(trimmed.count),
                    ])
                    return task
                }
                if result.count > 250 {
                    PaintADELog.event("Rewrite", "oversized result", fields: [
                        "model": model,
                        "inputLength": String(trimmed.count),
                        "outputLength": String(result.count),
                    ])
                    return task
                }
                PaintADELog.sensitive("Rewrite", "rewrite completed", value: result, fields: [
                    "model": model,
                    "inputLength": String(trimmed.count),
                ])
                return result
            } catch let error as GroqChat.ChatError {
                switch error {
                case .httpStatus(let code) where code == 404 || code == 429:
                    PaintADELog.event("Rewrite", "model unavailable", fields: [
                        "model": model,
                        "status": String(code),
                        "fallback": "true",
                    ])
                    continue
                default:
                    PaintADELog.failure("Rewrite", "rewrite failed", error: error, fields: ["model": model])
                    return task
                }
            } catch {
                PaintADELog.failure("Rewrite", "rewrite failed", error: error, fields: ["model": model])
                return task
            }
        }
        return task
    }
}
