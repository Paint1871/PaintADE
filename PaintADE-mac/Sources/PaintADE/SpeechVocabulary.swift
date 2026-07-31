import Foundation

/// Whisper conditioning glossary + post-transcript repairs for PaintADE.
/// Proper nouns (agent names, provider CLIs) are Whisper's weakest spot in
/// German — especially "Qwen" which is routinely heard as Quen/Kwen/Gwen/Quinn.
enum SpeechVocabulary {
    /// Stable provider labels Whisper should prefer (canonical spelling).
    static let providerLabels: [String] = providers.map(\.label)

    /// Agent display names used in the conditioning prompt.
    static let agentNames: [String] = namePool

    /// Extra product / brand words.
    static let brands: [String] = ["PaintADE", "YOLO", "CLI"]

    /// Whisper prompt: glossary + short declarative examples (never imperative
    /// command verbs first — echoed imperatives would execute).
    static func recognitionPrompt(openAgentNames: [String] = []) -> String {
        var names = agentNames + providerLabels + brands
        for n in openAgentNames where !names.contains(n) {
            names.append(n)
        }
        let glossary = names.joined(separator: ", ")
        // Phonetic coaching for Qwen — Whisper often Germanizes it.
        return """
        \(glossary). \
        Qwen wird Qwen geschrieben und klingt wie Kwen. \
        Codex, Claude, Gemini, Grok und OpenCode sind Agenten-CLIs. \
        Lead und Orchestrator sind Rollen (nicht Lied). \
        Chase plant die Architektur. Marshall recherchiert. Skye wartet. \
        Mach Chase zum Lead. Rocky ist Orchestrator. \
        Ein neuer Qwen-Agent startet. Codex und Claude sind geöffnet.
        """
    }

    /// Contextual strings for on-device SFSpeechRecognizer.
    static func contextualStrings(openAgentNames: [String] = []) -> [String] {
        var set = Set(agentNames + providerLabels + brands + openAgentNames)
        // Common mishears as context helps the local model self-correct too.
        set.formUnion([
            "Qwen", "Kwen", "Quen", "Codex", "Claude", "Gemini", "Grok", "OpenCode", "PaintADE",
            "Lead", "Orchestrator", "Board", "Assign", "Collect", "Spawn",
        ])
        return Array(set)
    }

    /// Whole-word replacements after STT. Keys are lowercase.
    /// Values keep the canonical casing we want downstream parsers to see.
    static let transcriptAliases: [String: String] = [
        // Qwen (Chinese /kwɛn/ — Whisper invents many German spellings)
        "quen": "Qwen",
        "kwen": "Qwen",
        "gwen": "Qwen",
        "quinn": "Qwen",
        "chwen": "Qwen",
        "kven": "Qwen",
        "qwen": "Qwen",
        "cuen": "Qwen",
        "qvan": "Qwen",
        "kwenn": "Qwen",
        "quenn": "Qwen",
        // Providers
        "kodex": "Codex",
        "code x": "Codex", // multi-token handled separately if needed
        "claud": "Claude",
        "cloud": "Claude", // careful — only when next to open/start context; still common STT fail for Claude
        "gemeni": "Gemini",
        "jemini": "Gemini",
        "groc": "Grok",
        "groke": "Grok",
        "opencode": "OpenCode",
        "open code": "OpenCode",
        "paintade": "PaintADE",
        "paint ade": "PaintADE",
        // Agent names that STT Germanizes
        "marshal": "Marshall",
        "marschall": "Marshall",
        "ski": "Skye",
        "sky": "Skye",
        "skai": "Skye",
        // "Lead" (role) is routinely heard as German "Lied"
        "lied": "Lead",
        "leid": "Lead",
        "leet": "Lead",
        "leed": "Lead",
        "led": "Lead",
        "leader": "Lead",
        "leiter": "Lead", // "Mach Chase zum Leiter"
        "anführer": "Lead",
        "anfuehrer": "Lead",
        "orchestrator": "Orchestrator",
        "orchesterator": "Orchestrator",
        "orchester": "Orchestrator",
    ]

    /// Aliases that only apply when the utterance is about opening/focusing a
    /// provider (avoids rewriting "cloud" in normal German).
    private static let providerContextHints: Set<String> = [
        "öffne", "oeffne", "open", "starte", "start", "neues", "neuen", "neuer",
        "agent", "agenten", "cli", "fenster", "window", "fokus", "fokussiere",
        "focus", "mach", "mache",
    ]

    /// Repair a raw transcript for PaintADE command vocabulary.
    static func normalizeTranscript(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }

        // Tokenize while keeping separators so "Qwen," stays punctuated.
        var result = ""
        var word = ""
        func flushWord() {
            guard !word.isEmpty else { return }
            let lower = word.lowercased()
            if let fixed = transcriptAliases[lower] {
                // "cloud" → Claude only in provider-ish utterances
                if lower == "cloud" {
                    let soFar = result.lowercased()
                    let hasHint = providerContextHints.contains { soFar.contains($0) }
                    result += hasHint ? fixed : word
                } else {
                    // Preserve leading capital style of original if it was all caps
                    if word == word.uppercased(), word.count > 1 {
                        result += fixed.uppercased()
                    } else {
                        result += fixed
                    }
                }
            } else {
                result += word
            }
            word = ""
        }

        for ch in trimmed {
            if ch.isLetter || ch == "'" {
                word.append(ch)
            } else {
                flushWord()
                result.append(ch)
            }
        }
        flushWord()

        // Multi-word phrases
        var text = result
        let phrases: [(String, String)] = [
            ("open code", "OpenCode"),
            ("open-code", "OpenCode"),
            ("paint ade", "PaintADE"),
            ("code x", "Codex"),
            // Whisper often turns "den"/"mal" before "die Aufgabe" into "Dean"
            (" dean die aufgabe", " die Aufgabe"),
            (" Dean die Aufgabe", " die Aufgabe"),
            (" dean die Aufgabe", " die Aufgabe"),
            // Role elect mishears
            ("zum lied", "zum Lead"),
            ("als lied", "als Lead"),
            ("zum leiter", "zum Lead"),
            ("zum anführer", "zum Lead"),
            ("zum anfuehrer", "zum Lead"),
            ("ist lied", "ist Lead"),
        ]
        for (from, to) in phrases {
            text = text.replacingOccurrences(of: from, with: to, options: .caseInsensitive)
        }
        return text
    }

    /// Provider id aliases for the keyword parser (whole words, lowercase).
    static let providerWordAliases: [String: String] = [
        "quen": "qwen",
        "kwen": "qwen",
        "gwen": "qwen",
        "quinn": "qwen",
        "chwen": "qwen",
        "kodex": "codex",
        "claud": "claude",
        "gemeni": "gemini",
        "jemini": "gemini",
        "groc": "grok",
        "groke": "grok",
    ]
}
