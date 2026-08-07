import Foundation

/// Lifecycle of an agent card as observed by the app. Best-effort terminal
/// observations, not process-level guarantees:
/// - `created` — the card exists and its PTY is booting.
/// - `ready` — the shell accepted the provider launch command (plain shells
///   become ready on their first prompt), so queued input can flow.
/// - `failed` — the provider CLI is missing, its startup handshake timed out,
///   or its workspace could not be opened; queued input is dropped and the
///   card cannot receive peer messages.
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
    var failureKind: AgentFailureKind?
    var failureReason: String?
    var capability: ProviderDelivery.Capability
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
    let capability: ProviderDelivery.Capability
}

/// Result of a spawn that also requested a first peer message. A failed
/// initial persistence path is explicit; callers must never treat the card as
/// fully initialized just because the PTY opened.
struct AgentPeerSpawnOutcome {
    let launch: AgentLaunchResult
    let message: PeerMessage?
    let initialMessageError: PeerMessagingError?
    let rolledBack: Bool

    var succeeded: Bool { message != nil || initialMessageError == nil }
}
