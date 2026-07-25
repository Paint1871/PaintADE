import Foundation

/// A structured command parsed from a voice (or text) instruction.
enum VoiceIntent: Equatable {
    case open(providerID: String?, name: String?)
    case focus(name: String)
    case sendTask(name: String, text: String)
    case close(name: String)
    case status(name: String?)
    case showAll
}

/// A lightweight keyword-based parser for German and English agent commands.
/// It is intentionally heuristic: it covers the common phrasings from the spec
/// rather than attempting full natural-language understanding.
enum IntentParser {
    static func parse(_ rawText: String) -> VoiceIntent? {
        let original = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = original.lowercased()
        let words = text
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        guard !words.isEmpty else { return nil }

        if let intent = parseSendTask(original, text: text, words: words) { return intent }
        if let intent = parseOpen(text: text, words: words) { return intent }
        if let intent = parseClose(words: words) { return intent }
        if let intent = parseShowAll(text: text) { return intent }
        if let intent = parseFocus(words: words) { return intent }
        if let intent = parseStatus(text: text, words: words) { return intent }
        return nil
    }

    // MARK: - Intents

    private static func parseSendTask(_ original: String, text: String, words: [String]) -> VoiceIntent? {
        let triggers = ["sag", "sage", "tell", "schick", "schicke", "gib", "gebe"]
        guard let triggerIndex = words.firstIndex(where: { triggers.contains($0) }) else { return nil }
        let nameIndex = triggerIndex + 1
        guard nameIndex < words.count else { return nil }
        let name = capitalize(words[nameIndex])

        // Preserve the task's original wording: take everything after a connector
        // ("er soll", "to", "dass"), or after the name if there is none.
        var task = ""
        for connector in ["er soll", " soll ", " to ", "dass "] {
            if let range = original.range(of: connector, options: .caseInsensitive) {
                task = String(original[range.upperBound...])
                break
            }
        }
        if task.isEmpty, let nameRange = original.range(of: words[nameIndex], options: .caseInsensitive) {
            task = String(original[nameRange.upperBound...])
        }
        task = task.trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?-–\"'"))
        guard !task.isEmpty else { return nil }
        return .sendTask(name: name, text: task)
    }

    private static func parseOpen(text: String, words: [String]) -> VoiceIntent? {
        let triggers = ["öffne", "offne", "open", "starte", "start", "erstelle", "create", "neuer", "neue", "new"]
        guard words.contains(where: { triggers.contains($0) }) else { return nil }

        let providerID = providers.first { p in
            text.contains(p.id) || text.contains(p.label.lowercased())
        }?.id

        var name: String?
        let nameKeys = ["namens", "named", "genannt", "called"]
        if let keyIndex = words.firstIndex(where: { nameKeys.contains($0) }), keyIndex + 1 < words.count {
            name = capitalize(words[keyIndex + 1])
        } else if let asIndex = words.firstIndex(where: { $0 == "als" || $0 == "as" }), asIndex + 1 < words.count {
            name = capitalize(words[asIndex + 1])
        }
        return .open(providerID: providerID, name: name)
    }

    private static func parseClose(words: [String]) -> VoiceIntent? {
        let triggers = ["schließe", "schliesse", "close", "beende", "beenden", "stoppe", "stop", "kill"]
        guard words.contains(where: { triggers.contains($0) }) else { return nil }
        guard let name = findName(in: words) else { return nil }
        return .close(name: name)
    }

    private static func parseShowAll(text: String) -> VoiceIntent? {
        let phrases = ["alle agenten", "all agents", "wer läuft", "wer laeuft", "who is running", "show all", "zeig alle", "alle laufenden"]
        guard phrases.contains(where: { text.contains($0) }) else { return nil }
        return .showAll
    }

    private static func parseFocus(words: [String]) -> VoiceIntent? {
        let triggers = ["fokussiere", "fokus", "focus", "vorne", "front", "bring", "bringe", "wechsle", "switch", "zeig", "show"]
        guard words.contains(where: { triggers.contains($0) }) else { return nil }
        guard let name = findName(in: words) else { return nil }
        return .focus(name: name)
    }

    private static func parseStatus(text: String, words: [String]) -> VoiceIntent? {
        let triggers = ["status", "macht", "doing", "fertig", "finished", "wie ist"]
        let matches = words.contains(where: { triggers.contains($0) }) || text.contains("was macht")
        guard matches else { return nil }
        return .status(name: findName(in: words))
    }

    // MARK: - Helpers

    /// Command/filler words that must never be mistaken for an agent name.
    private static let stopWords: Set<String> = [
        "fokussiere", "fokus", "focus", "bring", "bringe", "vorne", "front", "wechsle", "switch",
        "schließe", "schliesse", "close", "beende", "beenden", "stoppe", "stop", "kill",
        "öffne", "offne", "open", "starte", "start", "erstelle", "create", "neuer", "neue", "new",
        "sag", "sage", "tell", "schick", "schicke", "gib", "gebe", "send",
        "zeig", "show", "alle", "all", "agenten", "agents", "status", "macht", "doing", "fertig",
        "was", "wer", "ist", "wie", "soll", "er", "to", "dass", "nach", "in", "on", "von", "of",
        "den", "die", "das", "the", "ein", "einen", "eine", "a", "an", "namens", "named", "genannt",
        "called", "als", "as", "bitte", "please", "running", "läuft", "laeuft",
    ]

    /// Find the first word that fuzzy-matches a known agent name. Agents are always
    /// named from `namePool`; speech recognition frequently drops or alters letters
    /// (e.g. "Sky" for "Skye"), so we match exactly first, then by edit distance.
    private static func findName(in words: [String]) -> String? {
        for word in words {
            guard !stopWords.contains(word) else { continue }
            if let match = fuzzyMatchName(word) {
                return match
            }
        }
        return nil
    }

    private static func fuzzyMatchName(_ word: String) -> String? {
        let w = word.lowercased()
        guard w.count >= 2 else { return nil }
        if let exact = namePool.first(where: { $0.lowercased() == w }) {
            return exact
        }
        var best: (name: String, distance: Int)?
        for name in namePool {
            let distance = levenshtein(w, name.lowercased())
            let threshold = name.count >= 6 ? 2 : 1
            if distance <= threshold, distance < (best?.distance ?? Int.max) {
                best = (name, distance)
            }
        }
        return best?.name
    }

    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        let m = a.count, n = b.count
        if m == 0 { return n }
        if n == 0 { return m }
        var previous = Array(0...n)
        var current = Array(repeating: 0, count: n + 1)
        for i in 1...m {
            current[0] = i
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(current[j - 1] + 1, previous[j] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[n]
    }

    private static func capitalize(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }
}
