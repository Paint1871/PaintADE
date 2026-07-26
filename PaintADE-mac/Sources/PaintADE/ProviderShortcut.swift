import Foundation

/// Typed-only provider shortcuts: bare input like "codex", "agy" or
/// "terminal" opens the corresponding CLI window. Deliberately EXACT
/// matching — typed input has no STT drift, and fuzzy matching on 3-letter
/// commands ("agy") would be reckless. Voice never gets this path (it can't
/// reliably hear "agy"; bare spoken "codex" keeps its router path).
enum ProviderShortcut {
    private static let terminalAliases: Set<String> = [
        "terminal", "shell", "konsole", "term", "zsh", "bash",
    ]

    static func resolve(_ text: String) -> Provider? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return nil }
        if terminalAliases.contains(t) {
            return Provider.plainTerminal
        }
        return providers.first { p in
            p.id == t || p.label.lowercased() == t || p.command == t
        }
    }
}
