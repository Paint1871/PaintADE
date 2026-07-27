import AppKit

/// The small set of human-facing states PaintADE uses everywhere. Bridge,
/// PTY and provider details remain diagnostic facts; this is the product
/// language a person sees while following work on the canvas.
enum AgentPresentationState: Equatable {
    case starting
    case delivering
    case working
    case waiting
    case ready
    case resultReady
    case needsAttention
    case unavailable

    var title: String {
        switch self {
        case .starting: return "STARTET"
        case .delivering: return "ZUSTELLUNG"
        case .working: return "ARBEITET"
        case .waiting: return "WARTET"
        case .ready: return "BEREIT"
        case .resultReady: return "ERGEBNIS BEREIT"
        case .needsAttention: return "BRAUCHT HILFE"
        case .unavailable: return "CLI FEHLT"
        }
    }

    var accessibilityTitle: String { title.lowercased() }

    var color: NSColor {
        switch self {
        case .starting, .ready: return Theme.textDim
        case .delivering: return Accent.cyan.color
        case .working: return Accent.cyan.color
        case .waiting: return Accent.purple.color
        case .resultReady: return Accent.mint.color
        case .needsAttention: return Accent.amber.color
        case .unavailable: return Accent.red.color
        }
    }

    /// Deterministic priority: a delivery problem is never hidden behind
    /// a lively terminal; a real result is visible until new work arrives.
    static func resolve(
        launch: AgentLaunchState,
        latestTask: TaskActivityState?,
        terminal: AgentActivity,
        requiresUserDecision: Bool = false
    ) -> AgentPresentationState {
        switch launch {
        case .failed: return .unavailable
        case .created: return .starting
        case .ready: break
        }
        if requiresUserDecision { return .needsAttention }
        switch latestTask {
        case .blocked, .failed, .interrupted:
            return .needsAttention
        case .assigned:
            return .delivering
        case .acknowledged:
            return terminal == .waiting ? .waiting : .working
        case .done:
            return .resultReady
        case .cancelled, .none:
            break
        }
        switch terminal {
        case .busy: return .working
        case .waiting: return .waiting
        case .idle: return .ready
        }
    }
}
