import Foundation

/// A deliberately small, durable audit trail for work handed to an agent.
///
/// Simple core (what a worker actually needs):
/// 1. `next_task` — pull oldest assignment (claim + receipt in one step)
/// 2. do the work
/// 3. `report` / `block` — terminal outcome with a real result or reason
///
/// `ack` remains as an optional CLI/MCP alias for already-pulled work; it is
/// not required after a successful `next_task`. Retry and cancel stay real
/// transitions. This is still not a project-management product: PaintADE
/// records the hand-off, its origin, and a clear terminal state so the
/// Canvas remains understandable after a relaunch.
enum TaskActivityState: String, CaseIterable, Equatable {
    /// In the MCP inbox; the worker has not pulled it yet. May still fail if
    /// the provider never confirms receipt within the deadline.
    case assigned
    /// Worker pulled the task via `next_task` (or an explicit optional `ack`).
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
        case .assigned: return "In Zustellung"
        case .acknowledged: return "Bestätigt"
        case .done: return "Erledigt"
        case .blocked: return "Blockiert"
        case .failed: return "Fehler"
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

/// Where the text in `TaskActivity.result` came from. State alone is not
/// enough: a worker response and an app-side delivery failure can both be
/// `.failed`. Persisting the origin keeps the native result UI honest across
/// relaunches instead of inferring provenance from wording.
enum TaskResultOrigin: String, Equatable {
    case targetAgentReport
    case targetAgentFailure
    case targetAgentBlock
    case orchestratorReport
    case orchestratorFailure
    case orchestratorBlock
    case userReport
    case userFailure
    case userBlock
    case appDeliveryFailure
    case userCancellation
    case appCancellation

    var isAgentResponse: Bool {
        switch self {
        case .targetAgentReport, .targetAgentFailure, .targetAgentBlock,
             .orchestratorReport, .orchestratorFailure, .orchestratorBlock: return true
        case .userReport, .userFailure, .userBlock, .appDeliveryFailure, .userCancellation, .appCancellation: return false
        }
    }

    static func reported(by actor: RunActor, outcome: TaskActivityState) -> TaskResultOrigin {
        switch (actor, outcome) {
        case (.agent, .done): return .targetAgentReport
        case (.agent, .failed): return .targetAgentFailure
        case (.agent, .blocked): return .targetAgentBlock
        case (.user, .done): return .userReport
        case (.user, .failed): return .userFailure
        case (.user, .blocked): return .userBlock
        // App code never synthesizes a report. This defensive value prevents
        // a future app-side caller from acquiring a worker-report label.
        case (.app, _): return .appDeliveryFailure
        default: return .appDeliveryFailure
        }
    }

    /// The bridge resolves identity before reaching this point. A target agent
    /// and the elected orchestrator have different meanings even though both
    /// pass the task ACL; preserve that distinction in the durable result.
    static func reported(by authority: CallerAuthority, on task: TaskActivity, outcome: TaskActivityState) -> TaskResultOrigin {
        switch authority {
        case .agent(let identity):
            if identity.agentID == task.targetAgentID {
                switch outcome {
                case .done: return .targetAgentReport
                case .failed: return .targetAgentFailure
                case .blocked: return .targetAgentBlock
                default: return .appDeliveryFailure
                }
            }
            if identity.isOrchestrator {
                switch outcome {
                case .done: return .orchestratorReport
                case .failed: return .orchestratorFailure
                case .blocked: return .orchestratorBlock
                default: return .appDeliveryFailure
                }
            }
            return .appDeliveryFailure
        case .user:
            return reported(by: .user, outcome: outcome)
        case .none:
            return .appDeliveryFailure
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
    /// Legacy rows remain nil and are never upgraded into a worker report
    /// merely because they carry old result text.
    var resultOrigin: TaskResultOrigin? = nil
    var nextStep: String? = nil
    var retryCount: Int = 0
    /// Durable proof that the target worker actively pulled this assignment
    /// from its own MCP inbox. A task is never considered received without it.
    var claimedByAgentID: String? = nil
    var claimedAt: Date? = nil

    // Run membership (additive, defaulted — non-run tasks stay runID nil,
    // depth 0, required true; every existing call site compiles unchanged).
    var runID: String? = nil
    var depth: Int = 0
    var required: Bool = true
    var planEntryID: String? = nil
}

/// Pure inbox selection for `next_task` (claim + receipt). WindowManager
/// mutates state after this decision; SelfTest pins selection without AppKit.
enum TaskInboxPull {
    enum Outcome: Equatable {
        /// Already open work for this worker (acknowledged + verified claim).
        case reentry(taskID: String)
        /// Oldest unclaimed `assigned` row — claim then auto-ack.
        case claim(taskID: String)
        /// Claim fields present but state still `assigned` (mid-crash recovery).
        case finishReceipt(taskID: String)
        case empty
    }

    static func select(forAgentID agentID: String, tasks: [TaskActivity]) -> Outcome {
        let open = tasks
            .filter {
                $0.targetAgentID == agentID
                    && $0.state == .acknowledged
                    && $0.isVerifiedInboxClaim(by: agentID)
            }
            .sorted(by: Self.taskOrder)
        if let first = open.first {
            return .reentry(taskID: first.id)
        }

        let assigned = tasks
            .filter { $0.targetAgentID == agentID && $0.state == .assigned }
            .sorted(by: Self.taskOrder)
        guard let next = assigned.first else { return .empty }
        if next.isVerifiedInboxClaim(by: agentID) {
            return .finishReceipt(taskID: next.id)
        }
        if next.claimedByAgentID == nil {
            return .claim(taskID: next.id)
        }
        // Claimed by a non-matching identity (should not happen for the
        // target) — fail closed rather than invent a second owner.
        return .empty
    }

    private static func taskOrder(_ lhs: TaskActivity, _ rhs: TaskActivity) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id < rhs.id
    }
}

extension TaskActivity {
    /// The only durable worker-side evidence that may promote a card from
    /// `created` to MCP-ready.  A task merely addressed to an agent, an
    /// arbitrary bridge request, or a claim without its timestamp is not
    /// enough — the calling card must have claimed this exact inbox row.
    ///
    /// Keep this fact model-level so the bridge and UI cannot gradually grow
    /// separate definitions of "worker is ready".
    func isVerifiedInboxClaim(by agentID: String) -> Bool {
        targetAgentID == agentID && claimedByAgentID == agentID && claimedAt != nil
    }

    /// A native run row should surface a concrete non-success reason rather
    /// than force the user back into a terminal just to learn why work
    /// stopped. Successful work stays in the separate agent-message lane.
    var hasStatusDetail: Bool {
        guard let result, !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch state {
        case .blocked, .failed, .cancelled, .interrupted: return true
        case .assigned, .acknowledged, .done: return false
        }
    }

    var statusDetail: String? { hasStatusDetail ? result : nil }

    /// A worker may propose what would unblock or validate its result. Keep
    /// this separate from the status reason: the native overview can make a
    /// useful next action visible without turning a suggestion into an
    /// automatic retry or pretending the app has already acted on it.
    var recommendedNextStep: String? {
        guard statusDetail != nil,
              let next = nextStep?.trimmingCharacters(in: .whitespacesAndNewlines),
              !next.isEmpty else { return nil }
        return next
    }

    /// The only rows allowed into the human-facing report surface. Transport
    /// failures, cancellations and unknown legacy provenance remain visible
    /// as task state but never masquerade as worker content.
    static func recentAgentResponses(from tasks: [TaskActivity], limit: Int = 3) -> [TaskActivity] {
        guard limit > 0 else { return [] }
        return tasks
            .filter { task in
                guard let result = task.result,
                      !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let origin = task.resultOrigin else { return false }
                return origin.isAgentResponse
            }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id > rhs.id
            }
            .prefix(limit)
            .map { $0 }
    }

    /// The run overview is an orientation surface, not a history dump:
    /// actionable problems lead, then live work, then settled work. Within a
    /// band the newest transition wins, so a fresh blocker cannot hide behind
    /// an older assignment just because of persistence order.
    static func runOverviewRows(from tasks: [TaskActivity], limit: Int = 8) -> [TaskActivity] {
        guard limit > 0 else { return [] }
        func priority(_ state: TaskActivityState) -> Int {
            switch state {
            case .blocked, .failed, .interrupted: return 0
            case .assigned, .acknowledged: return 1
            case .cancelled, .done: return 2
            }
        }
        return tasks.sorted { lhs, rhs in
            let left = priority(lhs.state), right = priority(rhs.state)
            if left != right { return left < right }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id > rhs.id
        }
        .prefix(limit)
        .map { $0 }
    }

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
