import Foundation

/// Lifecycle of an agent card as observed by the app. Best-effort terminal
/// observations, not process-level guarantees:
/// - `created` — the card exists and its PTY is booting.
/// - `ready` — the shell accepted the provider launch command (plain shells
///   become ready on their first prompt), so queued input can flow.
/// - `failed` — the provider CLI is missing (`command not found`); queued
///   input is dropped and waiting tasks are marked failed.
enum AgentLaunchState: String, CaseIterable, Equatable {
    case created
    case ready
    case failed

    var title: String {
        switch self {
        case .created: return "Erstellt"
        case .ready: return "Bereit"
        case .failed: return "Fehlgeschlagen"
        }
    }
}

/// Session registry entry for one agent card. The `id` is a stable UUID that
/// also persists with the window layout, so agent-to-agent addressing can use
/// exact IDs instead of fuzzy name resolution. The registry itself is
/// session-scoped: closed agents disappear from it.
struct AgentRecord: Equatable {
    let id: String
    var name: String
    let providerID: String
    var state: AgentLaunchState
    var failureReason: String?
    var isOrchestrator: Bool
    var workspace: String?
    let createdAt: Date
    var readyAt: Date?
    /// Delegation depth, computed SERVER-SIDE at spawn (spawner depth + 1;
    /// user/plain = 0). No request field may set it — anti-depth-laundering.
    var depth: Int = 0

    var isPlainShell: Bool { providerID == Provider.plainTerminal.id }
}

/// What the bridge returns when an agent is spawned: the REAL id, the REAL
/// (possibly de-duplicated) visible name, and the launch state. Callers must
/// never have to guess any of these.
struct AgentLaunchResult: Equatable {
    let agentID: String
    let name: String
    let providerID: String
    let state: AgentLaunchState
    /// Present when the spawn included a first task.
    let taskID: String?
}

/// User focus is intent, not merely a visual decoration. When a mission is
/// started right after the user opened or focused a card, that card must be
/// the candidate lead even while its provider is still booting. Falling back
/// to an unrelated older `ready` card makes a mission run in the wrong CLI.
/// The normal run-wakeup receipt still fails closed if the chosen card never
/// actually becomes MCP-responsive.
enum AutomaticLeadSelection {
    struct Candidate: Equatable {
        let agentID: String
        let isFocused: Bool
        let isUsable: Bool
        let state: AgentLaunchState
    }

    static func preferredAgentID(in candidates: [Candidate]) -> String? {
        if let focused = candidates.first(where: { $0.isFocused && $0.isUsable }) {
            return focused.agentID
        }
        if let ready = candidates.first(where: { $0.isUsable && $0.state == .ready }) {
            return ready.agentID
        }
        return candidates.first(where: { $0.isUsable })?.agentID
    }
}
