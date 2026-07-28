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
    private var decisionPending = false
    private var decisionDetectionTail: [UInt8] = []

    func append(_ slice: ArraySlice<UInt8>) {
        if !decisionPending {
            // PTY reads can split "Enter to confirm" across callbacks. Keep
            // only a tiny rolling tail, never the terminal history, so the
            // phrase becomes detectable without making old prompts sticky.
            decisionDetectionTail.append(contentsOf: slice)
            if decisionDetectionTail.count > 512 {
                decisionDetectionTail.removeFirst(decisionDetectionTail.count - 512)
            }
            let candidate = TerminalRecorder.stripANSI(String(decoding: decisionDetectionTail, as: UTF8.self))
            if Self.looksLikeDecision(candidate) {
                decisionPending = true
            }
        }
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
        let lines = nonEmptyLines
        guard let last = lines.last else { return nil }
        let words = last.split(separator: " ")
        let clipped = words.prefix(12).joined(separator: " ")
        return words.count > 12 ? clipped + " …" : clipped
    }

    private var nonEmptyLines: [String] {
        let text = TerminalRecorder.stripANSI(String(decoding: buffer, as: UTF8.self))
        // Note: "\r\n" is a single grapheme cluster in Swift — split on the
        // newline property, not on individual characters.
        let lines = text
            .split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines
    }

    func activity(now: Date) -> AgentActivity {
        guard let lastOutputAt else { return .idle }
        if now.timeIntervalSince(lastOutputAt) < 5 { return .busy }
        if TerminalRecorder.looksLikePrompt(lastLine) { return .waiting }
        return .idle
    }

    /// Provider CLIs sometimes stop on a trust, login or confirmation screen
    /// without ending on a conventional shell prompt. This is a product
    /// distinction from "waiting": the human must make a decision before
    /// work can continue.
    var requiresUserDecision: Bool {
        // Kept as a stream latch rather than inferred from the historical
        // terminal buffer: otherwise an old trust prompt could reappear as a
        // false blocker after the provider has already continued.
        decisionPending
    }

    /// A decision is only cleared by a real key submission from the person
    /// using the terminal. Provider screen redraws routinely repeat earlier
    /// "workspace" text and cannot safely prove that the prompt was answered.
    func userSubmittedDecision() {
        guard decisionPending else { return }
        decisionPending = false
        decisionDetectionTail.removeAll(keepingCapacity: true)
    }

    /// Terminal adapters may already have parsed screen-control sequences
    /// before the recorder sees a chunk. Keep a direct signal path for a
    /// confirmed raw PTY decision marker as a conservative second detector.
    func markUserDecisionRequired() {
        decisionPending = true
    }

    static func looksLikePrompt(_ line: String?) -> Bool {
        guard let line, !line.isEmpty, line.count < 80 else { return false }
        let suffixMarkers = ["❯", "›", ">", "?", "Y/n", "y/n", "─", "$", "#", ":"]
        return suffixMarkers.contains(where: { line.hasSuffix($0) })
            || line.contains("(Y/n)") || line.contains("(y/n)")
    }

    static func looksLikeDecision(_ line: String?) -> Bool {
        guard let line else { return false }
        let normalized = line.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let markers = [
            "enter to confirm", "esc to cancel", "trust this folder",
            "do you trust", "approve", "allow", "zulassen",
            "bestatigen", "bestaetigen", "freigeben",
        ]
        return markers.contains { normalized.contains($0) }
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
