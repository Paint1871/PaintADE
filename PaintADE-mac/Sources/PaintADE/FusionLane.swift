import Foundation

/// Logical voice path under the Fusion coordinator. The user usually does not
/// pick a lane; the parser / intent router classifies each utterance.
///
/// | Lane        | Role                                              |
/// |-------------|---------------------------------------------------|
/// | command     | Structured desktop control (focus, open, send…)   |
/// | dictate     | Raw text into an agent terminal                   |
/// | converse    | Questions / status / smalltalk with tool answers  |
/// | clarify     | Ambiguous — ask a short follow-up                 |
///
/// Realtime duplex (Qwen Omni Flash Realtime) is reserved for a future
/// converse-only path; it must never replace the deterministic command lane
/// or the SafetyGate.
enum FusionLane: String, Equatable {
    case command
    case dictate
    case converse
    case clarify

    /// Map router / parser outcomes to a lane for logging and future UI.
    static func from(action: String?) -> FusionLane {
        switch action?.lowercased() {
        case "send_task", "focus", "open", "close", "status", "show_all":
            return .command
        case "dictate":
            return .dictate
        case "smalltalk", "converse":
            return .converse
        case "none", "clarify":
            return .clarify
        default:
            return .converse
        }
    }
}

/// Lightweight agent state for the conversation lane. Activity only — never
/// full terminal buffers (those stay behind `awarenessRouting`).
struct AgentStateSnapshot: Equatable {
    var name: String
    var activity: String // "busy" | "waiting" | "idle"
    var project: String?
}
