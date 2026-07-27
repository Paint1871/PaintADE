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
    Bei einer mehrstufigen Aufgabe musst du JEDEN Schritt, jede Bedingung und
    jedes Ziel erhalten; formuliere niemals nur den letzten Satz um. \
    Gib NUR den umgeformten Befehl in einer einzigen Zeile aus — keine Einleitung, \
    keine Anführungszeichen, keine Erklärungen, kein Markdown.
    """

    static func rewrite(_ task: String, config: AppConfig) async -> String {
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard config.taskRewrite, let key = config.groqApiKey, !key.isEmpty, !trimmed.isEmpty else {
            return task
        }
        // Speech often contains a complete briefing with several clauses. A
        // rewrite is cosmetic in that case, so preserving the user's wording
        // is safer than asking an LLM to compress it.
        guard !TaskRewriteFidelity.requiresVerbatimPreservation(trimmed) else {
            print("[Rewrite] complex multi-step task (\(trimmed.count) chars) — keeping original")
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
                    print("[Rewrite] \(model): empty result (raw head: \(raw.prefix(160))) — keeping original")
                    return task
                }
                if result.count > 250 {
                    print("[Rewrite] \(model): oversized result (\(result.count) chars, raw head: \(raw.prefix(160))) — keeping original")
                    return task
                }
                guard TaskRewriteFidelity.accepts(original: trimmed, rewritten: result) else {
                    print("[Rewrite] \(model): fidelity check rejected rewrite — trying fallback model")
                    continue
                }
                print("[Rewrite] \(model): accepted rewrite (\(trimmed.count) → \(result.count) chars)")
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

/// A small, deliberately conservative guard around the optional LLM rewrite.
/// It cannot prove semantic equivalence, but it catches the dangerous class of
/// failure where a multi-part spoken instruction is reduced to only its final
/// clause. On doubt the caller sends the original task unchanged.
enum TaskRewriteFidelity {
    private static let ignoredWords: Set<String> = [
        "aber", "alle", "als", "auf", "auch", "aus", "bei", "damit", "dann", "das", "dass", "dem", "den", "der", "des", "die", "ein", "eine", "einen", "einer", "eines", "er", "es", "für", "hat", "ich", "ihm", "im", "in", "ist", "jede", "jeden", "jeder", "jetzt", "kann", "mit", "nach", "nicht", "nur", "oder", "sich", "sie", "so", "soll", "sollen", "sollte", "über", "und", "vom", "von", "wenn", "wie", "will", "wir", "zu",
    ]

    /// Multi-sentence or long requests are already clear enough for an agent.
    /// Keeping them verbatim prevents an LLM from accidentally dropping a
    /// dependent action such as opening a browser after research is complete.
    static func requiresVerbatimPreservation(_ task: String) -> Bool {
        if task.count > 180 { return true }
        let sentences = task.split(whereSeparator: { ".!?".contains($0) })
        return sentences.count > 1
    }

    /// The rewrite must retain a strong majority of the source's meaningful
    /// terms. Word stems make ordinary German inflection ("recherchieren" →
    /// "recherchiere", "Agenten" → "Agent") acceptable.
    static func accepts(original: String, rewritten: String) -> Bool {
        let source = meaningfulTerms(in: original)
        guard !source.isEmpty else { return !rewritten.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let result = meaningfulTerms(in: rewritten)
        let retained = source.filter { term in result.contains(where: { matches(term, $0) }) }.count
        return Double(retained) / Double(source.count) >= 0.65
    }

    private static func meaningfulTerms(in text: String) -> [String] {
        Array(Set(text
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 4 && !ignoredWords.contains($0) }
            .map(stem)))
    }

    private static func stem(_ term: String) -> String {
        if term.hasSuffix("ern") && term.count > 6 { return String(term.dropLast(3)) }
        if term.hasSuffix("en") && term.count > 6 { return String(term.dropLast(2)) }
        if term.hasSuffix("es") && term.count > 5 { return String(term.dropLast(2)) }
        if term.hasSuffix("e") && term.count > 5 { return String(term.dropLast()) }
        if term.hasSuffix("s") && term.count > 5 { return String(term.dropLast()) }
        return term
    }

    private static func matches(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs || (lhs.count >= 5 && rhs.count >= 5 && (lhs.hasPrefix(rhs) || rhs.hasPrefix(lhs)))
    }
}
