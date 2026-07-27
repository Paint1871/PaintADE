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
    /// A shell normally echoes `agy`, `codex`, … back through the PTY before
    /// the provider has accepted input. That echo is NOT provider readiness.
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

            // The first post-launch bytes are often only zsh's local echo of
            // the command we just typed. Buffer until that echo is complete,
            // then require subsequent provider output before releasing a
            // queued task. If echo and provider banner arrive in one slice,
            // the non-empty tail immediately proves readiness.
            if !observedCommandEcho, !providerCommand.isEmpty {
                postCommandBuffer = String((postCommandBuffer + output).suffix(4_096))
                guard let commandRange = postCommandBuffer.range(of: providerCommand, options: .caseInsensitive) else {
                    // A normal interactive shell echoes our command. If it
                    // did not after a generous amount of provider output,
                    // fall back to accepting that output rather than deadlock
                    // shells configured with echo disabled.
                    if postCommandBuffer.count < max(512, providerCommand.count * 3) {
                        return .none
                    }
                    state = .ready
                    return .ready
                }
                observedCommandEcho = true
                let tail = String(postCommandBuffer[commandRange.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !tail.isEmpty else { return .none }
                state = .ready
                return .ready
            }
            state = .ready
            return .ready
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
            of: "\u{001B}\\[[0-?]*[ -/]*[@-~]",
            with: "",
            options: .regularExpression
        )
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
