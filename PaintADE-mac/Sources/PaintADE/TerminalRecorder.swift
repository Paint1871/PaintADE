import Foundation

/// What an agent is currently doing, derived from its terminal output.
enum AgentActivity: Equatable {
    case busy      // output within the last few seconds
    case waiting   // silent, but the last line looks like a prompt/question
    case idle      // silent, no prompt in sight
}

/// Captures a rolling tail of an agent's terminal output for status answers
/// (spec §7 "Agent Awareness Light"). Fed from AgentTerminalView.dataReceived
/// — the bytes the PTY already delivers; no screen scraping.
final class TerminalRecorder {
    private var buffer: [UInt8] = []
    private let capacity = 4096
    private(set) var lastOutputAt: Date?

    func append(_ slice: ArraySlice<UInt8>) {
        buffer.append(contentsOf: slice)
        if buffer.count > capacity {
            buffer.removeFirst(buffer.count - capacity)
        }
        lastOutputAt = Date()
    }

    /// Test hook: pretend the last output arrived at another time.
    func setLastOutputForTesting(_ date: Date) {
        lastOutputAt = date
    }

    /// The last non-empty output line, ANSI-stripped and clipped to ~12 words.
    var lastLine: String? {
        let text = TerminalRecorder.stripANSI(String(decoding: buffer, as: UTF8.self))
        // Note: "\r\n" is a single grapheme cluster in Swift — split on the
        // newline property, not on individual characters.
        let lines = text
            .split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return nil }
        let words = last.split(separator: " ")
        let clipped = words.prefix(12).joined(separator: " ")
        return words.count > 12 ? clipped + " …" : clipped
    }

    func activity(now: Date) -> AgentActivity {
        guard let lastOutputAt else { return .idle }
        if now.timeIntervalSince(lastOutputAt) < 5 { return .busy }
        if TerminalRecorder.looksLikePrompt(lastLine) { return .waiting }
        return .idle
    }

    /// Conservative prompt detection for activity / peer-wake policy.
    /// Bare `:` and box-drawing footers alone are not treated as prompts —
    /// they fire on banners, errors and status chrome and made agents look
    /// "ready" while still thinking.
    static func looksLikePrompt(_ line: String?) -> Bool {
        guard let line, !line.isEmpty, line.count < 80 else { return false }
        if line.contains("(Y/n)") || line.contains("(y/n)") { return true }
        let suffixMarkers = ["❯", "›", ">", "?", "Y/n", "y/n", "$", "#"]
        return suffixMarkers.contains(where: { line.hasSuffix($0) })
    }

    /// Strip ANSI escape sequences (CSI, OSC, keypad modes) so status answers
    /// don't recite control codes.
    static func stripANSI(_ s: String) -> String {
        var result = s
        let patterns = [
            "\u{1B}\\[[0-9;?]*[ -/]*[@-~]",                 // CSI sequences
            "\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)",  // OSC sequences
            "\u{1B}[=>]",                                    // keypad modes
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: NSRange(result.startIndex..., in: result),
                    withTemplate: ""
                )
            }
        }
        return result
    }
}
