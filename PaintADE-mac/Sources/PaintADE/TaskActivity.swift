import Foundation

/// A deliberately small, durable audit trail for work handed to an agent.
/// It is not a second project-management product: PaintADE only records the
/// hand-off, its origin, and a clear terminal state so the Canvas remains
/// understandable after a relaunch.
enum TaskActivityState: String, CaseIterable, Equatable {
    case assigned
    case completed
    case interrupted
    case failed

    var title: String {
        switch self {
        case .assigned: return "Gesendet"
        case .completed: return "Erledigt"
        case .interrupted: return "Unterbrochen"
        case .failed: return "Fehler"
        }
    }
}

struct TaskActivity: Equatable {
    let id: String
    let targetName: String
    let sourceName: String?
    let text: String
    var state: TaskActivityState
    let createdAt: Date
    var updatedAt: Date
}

/// Compact cross-card representation rendered by the workspace overview.
/// Browser content itself never enters this model — only its public research
/// context (title, URL and optional originating agent) is retained.
struct WorkspaceActivityOverview {
    struct Agent {
        let name: String
        let provider: Provider
        let activity: AgentActivity
        let lastLine: String?
        let isOrchestrator: Bool
    }

    struct Browser {
        let title: String
        let url: URL
        let sourceName: String?
    }

    let agents: [Agent]
    let tasks: [TaskActivity]
    let browsers: [Browser]
}
