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

    mutating func configure(command: String?) {
        needsProvider = command?.isEmpty == false
        state = .waitingForShell
    }

    mutating func receivedOutput() -> Event {
        switch state {
        case .waitingForShell:
            if needsProvider {
                state = .waitingToSendProvider
                return .sendProviderCommand
            }
            state = .ready
            return .ready
        case .waitingForProviderOutput:
            state = .ready
            return .ready
        case .unconfigured, .waitingToSendProvider, .ready:
            return .none
        }
    }

    mutating func providerCommandDidSend() {
        guard state == .waitingToSendProvider else { return }
        state = .waitingForProviderOutput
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
