import Foundation

/// Deterministic safety layer implementing the spec's Sicherheitsmodell: voice
/// must never do dangerous things unasked. Classifies the text that is about
/// to be typed into a live PTY (and actions that kill processes) so the
/// coordinator can ask for a spoken confirmation first.
enum SafetyGate {
    enum Danger: Equatable {
        case dangerousTask(match: String)
        case killProcess
    }

    private static let patterns: [(regex: NSRegularExpression, label: String)] = {
        let sources: [(String, String)] = [
            (#"\brm\b"#, "rm"),
            (#"\brmdir\b"#, "rmdir"),
            (#"\bmkfs\b"#, "mkfs"),
            (#"\bdd if="#, "dd"),
            (#"\bsudo\b"#, "sudo"),
            (#"\bchmod\b"#, "chmod"),
            (#"\bchown\b"#, "chown"),
            (#"\bgit push\b"#, "git push"),
            (#"\b--force\b"#, "--force"),
            (#"\bforce push\b"#, "force push"),
            (#"\bnpm (i|install)\b"#, "npm install"),
            (#"\bpip3? install\b"#, "pip install"),
            (#"\bbrew install\b"#, "brew install"),
            (#"\bcargo install\b"#, "cargo install"),
            (#"\blöschen\b"#, "löschen"),
            (#"\blösch\b"#, "löschen"),
            (#"\bdelete\b"#, "delete"),
            (#"\bformat\b"#, "format"),
            (#"\bdrop database\b"#, "drop database"),
            (#"\bshutdown\b"#, "shutdown"),
            (#"\breboot\b"#, "reboot"),
        ]
        return sources.compactMap { pattern, label in
            (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])).map { ($0, label) }
        }
    }()

    /// Inspect task text before it is typed into a terminal.
    /// False positives on mere mentions ("recherchiere über das Löschen von
    /// Dateien") are the spec's explicit trade — one spoken question is
    /// infinitely cheaper than an unasked `rm`.
    static func classify(taskText: String) -> Danger? {
        let range = NSRange(taskText.startIndex..., in: taskText)
        for (regex, label) in patterns where regex.firstMatch(in: taskText, range: range) != nil {
            return .dangerousTask(match: label)
        }
        return nil
    }

    /// The expected-output field is typed into the worker's terminal too
    /// (worker briefing), so it is classified TOGETHER with the task text.
    /// The single classifier both gate sites call — they cannot drift.
    static func classify(taskText: String, expectedOutput: String?) -> Danger? {
        classify(taskText: [taskText, expectedOutput ?? ""].joined(separator: " "))
    }

    /// The rewrite is part of the command path, not a trusted sanitizer. The
    /// caller must classify the exact text that would be sent after rewriting.
    /// Keeping this decision here makes the typed, Fusion and Realtime paths
    /// share one rule and prevents a harmless source fragment from bypassing a
    /// dangerous model rewrite.
    static func requiresConfirmation(
        originalText: String,
        finalText: String,
        confirmationMode: String,
        bypassesConfirmations: Bool
    ) -> Bool {
        guard !bypassesConfirmations else { return false }
        return confirmationMode == "always"
            || classify(taskText: originalText) != nil
            || classify(taskText: finalText) != nil
    }

    /// Shared entry point for user/voice mutations that do not rewrite their
    /// text.  Keeping this as a thin wrapper over the rewrite-aware API makes
    /// the Grok Realtime and bridge paths use exactly the Fusion rule,
    /// including the explicit App-YOLO bypass.
    static func requiresConfirmationForUserMutation(
        text: String,
        confirmationMode: String,
        bypassesConfirmations: Bool
    ) -> Bool {
        requiresConfirmation(
            originalText: text,
            finalText: text,
            confirmationMode: confirmationMode,
            bypassesConfirmations: bypassesConfirmations
        )
    }

    // MARK: Confirmation answers

    enum Confirmation { case yes, no, unclear }

    private static let yesWords: Set<String> = [
        "ja", "jawohl", "jawoll", "klar", "genau", "los", "weiter", "ok", "okay",
        "sicher", "einverstanden", "gerne", "gern", "bestätigen", "bestätige",
        "mach", "mache", "machen", "tu", "tue", "yes", "yeah", "yep", "sure", "confirm",
    ]
    private static let yesPhrases = [
        "ja mach", "mach es", "mach ihn", "mach sie", "tu es", "ja bitte", "ja gerne",
        "go ahead", "do it",
    ]

    private static let noWords: Set<String> = [
        "nein", "nö", "noe", "nicht", "nie", "niemals", "abbrechen", "abbruch",
        "stopp", "stop", "lass", "lasst", "never", "no", "nope", "cancel", "abort", "dont",
    ]
    private static let noPhrases = [
        "lass es", "bloß nicht", "bloss nicht", "lieber nicht", "auf keinen fall",
        "halt stopp", "don't do it", "don't",
        "nein bitte", "nein bitte nicht", "nein, bitte", "nein, bitte nicht",
        // Typed users type full negations far more than speakers say them —
        // checked BEFORE yesPhrases, so "ja, mach es nicht" classifies .no
        // instead of hitting the "mach es" yes-phrase.
        "mach es nicht", "mach nicht", "mach ihn nicht", "mach sie nicht",
        "tu es nicht", "tue es nicht",
    ]

    /// Short politeness left around an otherwise complete yes/no phrase.
    /// Extra content such as "I will do it tomorrow" must stay unclear.
    private static let confirmationFillers: Set<String> = [
        "please", "just", "really", "then",
    ]

    /// Whole-utterance matching only — "James Bond suchen" must never confirm
    /// a pending destructive action. Phrase hits are also whole-utterance:
    /// leftover words may only be yes/no words or a short filler.
    static func classifyConfirmation(_ rawText: String) -> Confirmation {
        let trimmed = rawText
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?-–\"'"))
        if matchesConfirmationPhrase(trimmed, phrases: noPhrases, allowedExtra: noWords) {
            return .no
        }
        if matchesConfirmationPhrase(trimmed, phrases: yesPhrases, allowedExtra: yesWords) {
            return .yes
        }
        let words = wordsOf(trimmed)
        guard !words.isEmpty, words.count <= 3 else { return .unclear }
        if words.allSatisfy({ yesWords.contains($0) }) { return .yes }
        if words.allSatisfy({ noWords.contains($0) }) { return .no }
        return .unclear
    }

    private static func wordsOf(_ text: String) -> [String] {
        text
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    private static func matchesConfirmationPhrase(
        _ text: String,
        phrases: [String],
        allowedExtra: Set<String>
    ) -> Bool {
        for phrase in phrases {
            guard let range = phraseRange(of: phrase, in: text) else { continue }
            var remainder = text
            remainder.removeSubrange(range)
            let leftover = wordsOf(remainder)
            let permitted = allowedExtra.union(confirmationFillers)
            if leftover.allSatisfy({ permitted.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func phraseRange(of phrase: String, in text: String) -> Range<String.Index>? {
        let escaped = NSRegularExpression.escapedPattern(for: phrase)
        let pattern = "(?<![a-z0-9])\(escaped)(?![a-z0-9])"
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive])
    }
}
