import Foundation

/// A deliberately small, durable audit trail for work handed to an agent,
/// extended into the orchestration protocol: stable IDs, a report format
/// (done | blocked | failed with result + next step), ACK, retry and cancel
/// as real state transitions. It is still not a project-management product:
/// PaintADE records the hand-off, its origin, and a clear terminal state so
/// the Canvas remains understandable after a relaunch.
enum TaskActivityState: String, CaseIterable, Equatable {
    /// Delivered into the agent's terminal.
    case assigned
    /// The agent confirmed receipt via `paintade ack`.
    case acknowledged
    /// Reported done with a result.
    case done
    /// Reported blocked with a reason.
    case blocked
    /// Reported failed, or the provider CLI was unavailable.
    case failed
    /// Cancelled by the user or orchestrator before completion.
    case cancelled
    /// The agent window closed while the task was open.
    case interrupted

    /// Pre-protocol databases stored "completed"; it maps onto `done` on load
    /// and is rewritten on the next save.
    init?(stored: String) {
        if stored == "completed" {
            self = .done
            return
        }
        self.init(rawValue: stored)
    }

    var title: String {
        switch self {
        case .assigned: return "Gesendet"
        case .acknowledged: return "Bestätigt"
        case .done: return "Erledigt"
        case .blocked: return "Blockiert"
        case .failed: return "Fehler"
        case .cancelled: return "Abgebrochen"
        case .interrupted: return "Unterbrochen"
        }
    }

    /// Plain-language wording for the workspace UI. `title` remains the
    /// compact protocol vocabulary used in diagnostics and persisted views.
    var productTitle: String {
        switch self {
        case .assigned: return "Wird zugestellt"
        case .acknowledged: return "In Arbeit"
        case .done: return "Ergebnis bereit"
        case .blocked: return "Braucht Hilfe"
        case .failed: return "Nicht zugestellt"
        case .cancelled: return "Abgebrochen"
        case .interrupted: return "Unterbrochen"
        }
    }

    var isTerminal: Bool {
        switch self {
        case .done, .cancelled, .interrupted: return true
        case .assigned, .acknowledged, .blocked, .failed: return false
        }
    }
}

/// The only legal transitions. `done`, `cancelled` and `interrupted` are
/// terminal; `blocked` and `failed` can be revived through a retry, which
/// re-delivers the assignment and bumps `retryCount`.
enum TaskTransitions {
    static func allows(from: TaskActivityState, to: TaskActivityState) -> Bool {
        if from == to { return false }
        switch from {
        case .assigned:
            switch to {
            case .acknowledged, .done, .blocked, .failed, .cancelled, .interrupted: return true
            case .assigned: return false
            }
        case .acknowledged:
            switch to {
            case .done, .blocked, .failed, .cancelled, .interrupted: return true
            case .assigned, .acknowledged: return false
            }
        case .blocked, .failed:
            switch to {
            case .assigned, .cancelled, .interrupted: return true // retry or give up
            case .acknowledged, .done, .blocked, .failed: return false
            }
        case .interrupted:
            // An interrupted task lost its terminal to an app restart or a
            // closed window — retrying re-delivers it to the (possibly new)
            // card. done/cancelled stay terminal.
            switch to {
            case .assigned, .cancelled: return true
            case .acknowledged, .done, .blocked, .failed, .interrupted: return false
            }
        case .done, .cancelled:
            return false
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

    // Orchestration protocol: exact-ID addressing and the report format.
    // All optional so voice/URL hand-offs (names only) stay valid.
    var targetAgentID: String? = nil
    var sourceAgentID: String? = nil
    /// What the requester expects back — part of the worker briefing.
    var expectedOutput: String? = nil
    /// The reported result (done) or blocking reason (blocked).
    var result: String? = nil
    var nextStep: String? = nil
    var retryCount: Int = 0

    // Run membership (additive, defaulted — non-run tasks stay runID nil,
    // depth 0, required true; every existing call site compiles unchanged).
    var runID: String? = nil
    var depth: Int = 0
    var required: Bool = true
    var planEntryID: String? = nil
}

extension TaskActivity {
    /// Bounded retention with RUN-AWARE protection: rows of non-terminal
    /// runs are NEVER dropped (the completion gate's evidence must survive
    /// the UI compactor); everything else prunes terminal-before-active,
    /// then newest-first. Pure + pinned by self-test.
    static func pruned(_ tasks: [TaskActivity], cap: Int, activeRunIDs: Set<String>) -> [TaskActivity] {
        guard tasks.count > cap else { return tasks }
        func isProtected(_ task: TaskActivity) -> Bool {
            task.runID.map { activeRunIDs.contains($0) } ?? false
        }
        let protected = tasks.filter { isProtected($0) }
        let rest = tasks
            .filter { !isProtected($0) }
            .sorted { lhs, rhs in
                if lhs.state.isTerminal != rhs.state.isTerminal {
                    return !lhs.state.isTerminal
                }
                return lhs.updatedAt > rhs.updatedAt
            }
        return Array((protected + rest).prefix(cap))
    }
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
        let launchState: AgentLaunchState
        let presentation: AgentPresentationState
    }

    struct Browser {
        let id: String
        let title: String
        let url: URL
        let sourceName: String?
        /// User-controlled content releases to agents (0 = nothing left the card).
        let releasedCount: Int
    }

    let agents: [Agent]
    let tasks: [TaskActivity]
    let browsers: [Browser]
}
