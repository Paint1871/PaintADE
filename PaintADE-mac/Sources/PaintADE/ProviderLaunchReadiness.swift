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
