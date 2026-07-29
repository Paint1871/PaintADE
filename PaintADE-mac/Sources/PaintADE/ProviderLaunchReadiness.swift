import Foundation

/// Pure launch gate for a PTY-backed provider. A shell prompt only proves the
/// shell is alive; queued work may flow only after the provider itself has
/// produced output. This prevents a slow (or missing) CLI from receiving a
/// task in the raw shell instead of its own prompt.
struct ProviderLaunchReadiness: Equatable {
    enum Event: Equatable {
        case none
        case sendProviderCommand
        case ready
    }

    private enum State: Equatable {
        case unconfigured
        case waitingForShell
        case waitingToSendProvider
        case waitingForProviderOutput
        case ready
    }

    private var state: State = .unconfigured
    private var needsProvider = false
    /// zsh echoes `agy`, `codex`, … before the provider accepts a message.
    /// That echo is never evidence that a queued assignment is deliverable.
    private var providerCommand = ""
    private var postCommandBuffer = ""
    private var observedCommandEcho = false

    mutating func configure(command: String?) {
        needsProvider = command?.isEmpty == false
        providerCommand = Self.visibleText(command ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        postCommandBuffer = ""
        observedCommandEcho = false
        state = .waitingForShell
    }

    mutating func receivedOutput(_ rawOutput: String = "") -> Event {
        switch state {
        case .waitingForShell:
            if needsProvider {
                state = .waitingToSendProvider
                return .sendProviderCommand
            }
            state = .ready
            return .ready
        case .waitingForProviderOutput:
            let output = Self.visibleText(rawOutput)
            guard !output.isEmpty else { return .none }

            // A normal shell sends the command text back through the PTY.
            // Neither that echo nor a provider banner proves an input field
            // exists. Release queued work only on an actual interactive
            // provider prompt; otherwise the task stays safely queued and
            // eventually fails visibly rather than being pasted into a TUI
            // banner, login question, or raw shell.
            postCommandBuffer = String((postCommandBuffer + output).suffix(4_096))
            if !observedCommandEcho, !providerCommand.isEmpty,
               let range = postCommandBuffer.range(of: providerCommand, options: .caseInsensitive) {
                observedCommandEcho = true
                postCommandBuffer = String(postCommandBuffer[range.upperBound...])
            }
            if Self.hasInteractivePrompt(postCommandBuffer) {
                state = .ready
                return .ready
            }
            return .none
        case .unconfigured, .waitingToSendProvider, .ready:
            return .none
        }
    }

    mutating func providerCommandDidSend() {
        guard state == .waitingToSendProvider else { return }
        state = .waitingForProviderOutput
        postCommandBuffer = ""
        observedCommandEcho = false
    }

    private static func visibleText(_ raw: String) -> String {
        raw.replacingOccurrences(
            of: "\\u{001B}\\[[0-?]*[ -/]*[@-~]",
            with: "",
            options: .regularExpression
        )
    }

    /// Deliberately conservative prompt detector shared by launch and later
    /// task delivery.  A provider is allowed exactly one automatic input per
    /// observed prompt; arbitrary banner/prose output must never unlock it.
    static func hasInteractivePrompt(_ output: String) -> Bool {
        let lower = output.lowercased()
        // Prompt/footer forms emitted by the supported interactive CLIs. A
        // bare `>` must be at the end of a line so prose/Markdown cannot
        // unlock queued work accidentally.
        if lower.contains("? for shortcuts") || lower.contains("ctrl+x:shortcuts") || lower.contains("shift+tab:mode") {
            return true
        }
        return lower.range(
            of: "(?m)(^|[\\r\\n])\\s*(?:>|›|❯)\\s*$",
            options: .regularExpression
        ) != nil
    }
}

/// One explicit, consumable permit for programmatic terminal input.  It
/// keeps the UI callback order irrelevant: a prompt may notify readiness more
/// than once, but only one queued message can consume that prompt.
struct ProviderInputPermit: Equatable {
    private(set) var isAvailable = false

    mutating func observePrompt() -> Bool {
        guard !isAvailable else { return false }
        isAvailable = true
        return true
    }

    mutating func observeOutput() -> Bool {
        guard isAvailable else { return false }
        isAvailable = false
        return true
    }

    mutating func consume() -> Bool {
        guard isAvailable else { return false }
        isAvailable = false
        return true
    }
}

/// PRECISE provider state for the UI — a PARALLEL field beside
/// AgentLaunchState (whose allCases stays EXACTLY [.created, .ready,
/// .failed] and still gates the one-time pendingInputs flush).
enum ProviderReadinessDetail: String, Equatable, CaseIterable {
    case starting        // PTY booting, provider not confirmed yet
    case cliMissing      // "command not found"
    case loginNeeded     // output asks for auth/login
    case awaitingInput   // the CLI sits at its prompt — ready for tasks
    case ready           // running/idle without a prompt in sight

    var label: String {
        switch self {
        case .starting: return "startet"
        case .cliMissing: return "CLI fehlt"
        case .loginNeeded: return "Login nötig"
        case .awaitingInput: return "wartet auf Eingabe"
        case .ready: return "bereit"
        }
    }
}

/// Pure classifier — no I/O, testable headlessly. Conservative login
/// markers: substrings only, lowercased; a false "login nötig" is cheaper
/// than a missed one, and the label is advisory display, never a gate.
enum ProviderReadiness {
    static let loginMarkers = [
        "not logged in", "please log in", "please login", "login required",
        "log in to", "authenticate", "authentication required",
        "run `codex login", "run `claude", "codex login", "claude login",
        "gemini auth", "nicht angemeldet", "bitte anmelden", "anmelden, um",
    ]

    static func classify(
        launchState: AgentLaunchState,
        activity: AgentActivity,
        lastLine: String?
    ) -> ProviderReadinessDetail {
        switch launchState {
        case .failed:
            return .cliMissing
        case .created:
            return .starting
        case .ready:
            break
        }
        let line = (lastLine ?? "").lowercased()
        if loginMarkers.contains(where: { line.contains($0) }) {
            return .loginNeeded
        }
        if activity == .waiting {
            // The CLI sits at its prompt — exactly the state where a task
            // can be typed in safely.
            return .awaitingInput
        }
        return .ready
    }
}
