import Foundation

// MARK: - Run status & transitions

/// A run's status is APP-DERIVED from stored facts — recomputed after every
/// task transition and decision change. An orchestrator can report reasons,
/// never assert a status; its terminal output alone changes nothing.
enum RunStatus: String, CaseIterable, Equatable {
    case planning, running, waiting, blocked, paused, suspended // active
    case completed, failed, cancelled                            // terminal

    var isActive: Bool {
        switch self {
        case .planning, .running, .waiting, .blocked, .paused, .suspended: return true
        case .completed, .failed, .cancelled: return false
        }
    }

    var isTerminal: Bool { !isActive }

    var title: String {
        switch self {
        case .planning: return "plant"
        case .running: return "läuft"
        case .waiting: return "wartet auf Entscheidung"
        case .blocked: return "blockiert"
        case .paused: return "pausiert"
        case .suspended: return "unterbrochen (Neustart)"
        case .completed: return "abgeschlossen"
        case .failed: return "fehlgeschlagen"
        case .cancelled: return "abgebrochen"
        }
    }
}

/// Pure transition table, mirroring TaskTransitions. Pinned by an exhaustive
/// matrix test. `paused`/`suspended` are full statuses (not an orthogonal
/// flag): resume RECOMPUTES the true status from facts via pausedFrom.
enum RunTransitions {
    static func allows(from: RunStatus, to: RunStatus) -> Bool {
        if from == to { return false }
        switch from {
        case .planning:
            switch to {
            case .running, .paused, .failed, .cancelled, .suspended: return true
            case .waiting, .blocked, .planning, .completed: return false
            }
        case .running:
            switch to {
            case .waiting, .blocked, .paused, .completed, .failed, .cancelled, .suspended: return true
            case .planning, .running: return false
            }
        case .waiting:
            switch to {
            case .running, .blocked, .paused, .failed, .cancelled, .suspended: return true
            case .planning, .waiting, .completed: return false
            }
        case .blocked:
            switch to {
            case .running, .waiting, .paused, .failed, .cancelled, .suspended: return true
            case .planning, .blocked, .completed: return false
            }
        case .paused:
            // Resume targets are recomputed (running/waiting/blocked); cancel
            // and fail stay reachable while paused.
            switch to {
            case .running, .waiting, .blocked, .cancelled, .failed: return true
            case .planning, .paused, .suspended, .completed: return false
            }
        case .suspended:
            switch to {
            case .running, .waiting, .blocked, .paused, .cancelled, .failed: return true
            case .planning, .suspended, .completed: return false
            }
        case .completed, .failed, .cancelled:
            return false // terminal — a new goal means a new run
        }
    }
}

// MARK: - Run facts

struct RunPlanEntry: Codable, Equatable {
    var id: String          // "p1"…"pN", run-unique, orchestrator-chosen
    var title: String       // ≤120
    var dependsOn: [String] // entry ids; must exist; cycles rejected
    var taskID: String?     // advisory link to task_activity.id
}

struct RunLimits: Equatable, Codable {
    var maxWorkers = 6
    var maxParallel = 3
    var maxTasks = 24
    var maxRetriesPerTask = 2
    var maxTotalRetries = 8
    var maxRuntimeMinutes = 90
    var maxDepth = 2
    var stallMinutes = 20

    /// Hard ceilings the user config can lower but NEVER raise.
    static let hardMax = RunLimits(
        maxWorkers: 12, maxParallel: 8, maxTasks: 100,
        maxRetriesPerTask: 5, maxTotalRetries: 30,
        maxRuntimeMinutes: 1440, maxDepth: 3, stallMinutes: 120
    )

    static let defaults = RunLimits()

    /// Clamp every field into [1, hardMax] — config edits lower limits,
    /// never raise them above the hard ceiling.
    static func clamped(_ proposed: RunLimits) -> RunLimits {
        func clamp(_ value: Int, _ ceiling: Int) -> Int { max(1, min(value, ceiling)) }
        return RunLimits(
            maxWorkers: clamp(proposed.maxWorkers, hardMax.maxWorkers),
            maxParallel: clamp(proposed.maxParallel, hardMax.maxParallel),
            maxTasks: clamp(proposed.maxTasks, hardMax.maxTasks),
            maxRetriesPerTask: clamp(proposed.maxRetriesPerTask, hardMax.maxRetriesPerTask),
            maxTotalRetries: clamp(proposed.maxTotalRetries, hardMax.maxTotalRetries),
            maxRuntimeMinutes: clamp(proposed.maxRuntimeMinutes, hardMax.maxRuntimeMinutes),
            maxDepth: clamp(proposed.maxDepth, hardMax.maxDepth),
            stallMinutes: clamp(proposed.stallMinutes, hardMax.stallMinutes)
        )
    }
}

/// The security levels active at run start — a run must never RAISE either
/// level; the panel compares live config against this snapshot (drift flag).
struct RunSecuritySnapshot: Codable, Equatable {
    var confirmMode: String
    var agentPermissionMode: String
    var capturedAt: Date
}

/// Written ONLY by the completion gate, verbatim as submitted. `forced` is
/// true only via an audited user --force override.
struct RunSynthesis: Codable, Equatable {
    var facts: String
    var assumptions: String
    var openPoints: String
    var sourceIDs: [String]        // ∈ this run's release ids ∪ done task ids
    var submittedByAgentID: String? // nil = user; injected by the app
    var submittedAt: Date
    var forced: Bool
}

struct Run: Equatable {
    let id: String
    let displayIndex: Int                 // 1-based, persisted → "R3"
    let goal: String                      // ≤4000
    var plan: [RunPlanEntry]              // advisory UI structure; the gate ignores it
    var status: RunStatus
    var pausedFrom: RunStatus?            // status before pause/suspend (resume recompute)
    /// Mutable ONLY through RunCenter.rebindOrchestrator (user re-election
    /// after the coordinator card was lost) — never from the wire.
    var orchestratorAgentID: String
    var orchestratorName: String
    var createdAt: Date
    var startedAt: Date?
    var endedAt: Date?
    var updatedAt: Date
    var accumulatedRuntime: TimeInterval  // unpaused seconds only
    var runtimeCheckpoint: Date?          // persisted on every event append
    var lastNotifiedSeq: Int64            // pull cursor, advanced only by the nudge pump
    var synthesis: RunSynthesis?
    var failureReason: String?
    let limits: RunLimits                 // snapshot at start — config never moves a live run
    let security: RunSecuritySnapshot

    var displayLabel: String { "R\(displayIndex)" }
}

// MARK: - Decisions

enum DecisionState: String, Codable, Equatable {
    case open, answered, withdrawn
}

struct RunDecision: Equatable {
    let id: String
    let runID: String
    let question: String                  // ≤2000
    var options: String?                  // "A | B" ≤400
    var state: DecisionState
    var answer: String?                   // ≤4000
    let askedByAgentID: String            // resolved server-side, never client-claimed
    var askedAt: Date
    var answeredAt: Date?
}

// MARK: - Event trail

/// Who caused an event — a 3-value code, content-free.
enum RunActor: String, Codable, Equatable {
    case user, agent, app
}

enum RunEventKind: String, CaseIterable, Equatable {
    case runStarted = "run-started"
    case planPublished = "plan-published"
    case taskCreated = "task-created"
    case taskClaimed = "task-claimed"
    case taskAck = "task-ack"
    case taskDone = "task-done"
    case taskBlocked = "task-blocked"
    case taskFailed = "task-failed"
    case taskRetry = "task-retry"
    case taskCancelled = "task-cancelled"
    case taskInterrupted = "task-interrupted"
    case taskStale = "task-stale"
    case retriesExhausted = "retries-exhausted"
    case researchReleased = "research-released"
    case decisionAsked = "decision-asked"
    case decisionAnswered = "decision-answered"
    case decisionWithdrawn = "decision-withdrawn"
    case limitHit = "limit-hit"
    case nudgeSent = "nudge-sent"
    case nudgeUndelivered = "nudge-undelivered"
    case orchestratorUnresponsive = "orchestrator-unresponsive"
    case runPaused = "run-paused"
    case runResumed = "run-resumed"
    case runSuspended = "run-suspended"
    case runRunning = "run-running"
    case runWaiting = "run-waiting"
    case runBlocked = "run-blocked"
    case synthesisReady = "synthesis-ready"
    case runCompleted = "run-completed"
    case runFailed = "run-failed"
    case runCancelled = "run-cancelled"
}

/// Append-only run event. PAYLOAD RULE (enforced by RunCenter.recordEvent):
/// fields admit ONLY ids, the actor code, enum/state strings, integer counts
/// and codes — NEVER goal, plan, task text, results, reasons or synthesis.
/// The ONE designed exception: research-released carries user-consented
/// source title/URL (goal E metadata).
struct RunEvent: Equatable {
    let seq: Int64                        // AUTOINCREMENT = the --since cursor
    let runID: String
    let kind: RunEventKind
    let actor: RunActor
    let taskID: String?
    let agentID: String?
    let researchID: String?
    let decisionID: String?
    let outcome: String                   // state name / ok / limit key / refusal code
    let detail: String                    // ≤64, no newlines, ids+counts+codes only
    let sourceTitle: String?              // research-released only
    let sourceURL: String?                // research-released only
    let createdAt: Date
}

// MARK: - Nudge gate (pure)

/// The ONLY uninvited typing into the orchestrator's terminal, behind a
/// pure idle gate: news since the last nudge, the terminal provably quiet
/// (busy < 5 s never qualifies; a waiting prompt needs 6 s silence; idle
/// needs 20 s), a 90 s per-run interval, 3 nudges per reaction epoch, 12
/// per hour global. An EXHAUSTED epoch stops typing entirely until any
/// bridge request from the orchestrator identity resets it (reactionSeen) —
/// escalation to the human, never typing forever.
///
/// ABSOLUTE VETO: a Y/n-shaped last line ("(Y/n)" / "(y/n)") is never
/// nudged — a nudge + '\r' into a provider permission prompt would
/// auto-approve. This wins over every silence calculation.
struct NudgeGate: Equatable {
    var lastNudgeAt: Date?
    var lastNudgedSeq: Int64 = 0
    var nudgesSinceReaction: Int = 0
    var exhausted: Bool = false
    var recentNudgeTimes: [Date] = []
    /// Set when a decision was answered: the next idle-gated nudge skips
    /// the 90 s cooldown ONCE, so the orchestrator sees the answer promptly.
    var priorityArmed: Bool = false

    static let promptSilence: TimeInterval = 6   // strictly > the 5 s busy window
    static let idleSilence: TimeInterval = 20
    static let minInterval: TimeInterval = 90
    static let maxPerEpoch = 3
    static let maxPerHourGlobal = 12

    mutating func mayNudge(
        newsSeq: Int64,
        activity: AgentActivity,
        silence: TimeInterval?,
        lastLine: String?,
        pendingConfirmation: Bool,
        now: Date
    ) -> Bool {
        guard !pendingConfirmation else { return false }
        // Exhaustion stops typing — except ONE armed priority nudge (decision
        // answered) may pierce it; the arm is consumed on use, and the epoch
        // stays spent until a reaction resets it ("never type forever" holds).
        if exhausted && !priorityArmed { return false }
        guard newsSeq > lastNudgedSeq else { return false }
        guard let silence else { return false } // no output yet → nothing to nudge
        // Absolute veto: never type near a binary confirmation prompt — a
        // nudge + '\r' would auto-approve. Broader than one spelling: every
        // common yes/no marker variant.
        if let lastLine, Self.looksLikeConfirmationPrompt(lastLine) {
            return false
        }
        let required: TimeInterval
        switch activity {
        case .busy:
            return false
        case .waiting:
            required = Self.promptSilence
        case .idle:
            required = Self.idleSilence
        }
        guard silence >= required else { return false }
        // Priority nudge (decision answered) skips the cooldown once.
        if !priorityArmed {
            if let lastNudgeAt, now.timeIntervalSince(lastNudgeAt) < Self.minInterval {
                return false
            }
        }
        recentNudgeTimes.removeAll { now.timeIntervalSince($0) > 3600 }
        guard recentNudgeTimes.count < Self.maxPerHourGlobal else {
            exhausted = true
            return false
        }
        guard priorityArmed || nudgesSinceReaction < Self.maxPerEpoch else {
            exhausted = true
            return false
        }
        lastNudgeAt = now
        lastNudgedSeq = newsSeq
        nudgesSinceReaction += 1
        recentNudgeTimes.append(now)
        priorityArmed = false
        return true
    }

    /// Binary confirmation prompt shapes — typing here would answer the
    /// question. Deliberately broader than one spelling, narrower than
    /// "any prompt" (a normal CLI prompt is exactly where tasks belong).
    static func looksLikeConfirmationPrompt(_ line: String) -> Bool {
        let lowered = line.lowercased()
        let markers = ["(y/n)", "(n/y)", "[y/n]", "[n/y]", "(j/n)", "(n/j)", "[j/n]", "yes/no", "ja/nein", "j/n)?"]
        return markers.contains(where: { lowered.contains($0) })
    }

    /// Any bridge request from the orchestrator identity counts as a
    /// reaction: the epoch resets and typing may resume.
    mutating func reactionSeen(now: Date) {
        nudgesSinceReaction = 0
        exhausted = false
    }
}

// MARK: - Completion gate (pure)

/// A synthesis as submitted through `paintade run complete` — verified
/// structurally (sections present, sources real) and stored VERBATIM. The
/// app verifies PROVENANCE, not truth: states, ids, non-empty sections.
struct RunSynthesisSubmission: Equatable {
    var facts: String
    var assumptions: String
    var openPoints: String
    var sourceIDs: [String]
}

enum RunCompletionFailure: Equatable {
    case noTasks
    case unresolvedTasks([String])   // "id(state)" entries
    case noDoneTask
    case reasonlessDrops([String])
    case synthesisMissing
    case synthesisWeak(field: String)
    case badSources([String])
    case openDecisions([String])
    case outsideLimits(String)
}

struct RunCompletionVerdict: Equatable {
    var failures: [RunCompletionFailure]
    var isReady: Bool { failures.isEmpty }
}

/// THE JUDGE — the only thing that can make a run "completed" (via
/// RunCenter.completeRun). Computes exclusively from the app's own records;
/// parses no prose truth, invents nothing; enumerates EVERY failed gate so
/// the orchestrator learns exactly what to fix.
enum RunCompletionGate {
    /// The explicit "none" marker — an empty section is legal ONLY when the
    /// orchestrator visibly claims "none", never by omission.
    static let emptyMarkers: Set<String> = ["keine", "-"]

    static func evaluate(
        run: Run,
        tasks: [TaskActivity],
        openDecisionIDs: [String],
        releaseIDs: [String],
        eventCount: Int,
        eventCap: Int
    ) -> RunCompletionVerdict {
        var failures: [RunCompletionFailure] = []

        // G1 — work exists
        if tasks.isEmpty {
            failures.append(.noTasks)
        }

        // G2 — all resolved (interrupted REQUIRED tasks count as unresolved:
        // a relaunch cannot launder success)
        var unresolved: [String] = []
        for task in tasks {
            let terminalOK = task.state == .done || task.state == .cancelled
            if !terminalOK {
                unresolved.append("\(task.id)(\(task.state.rawValue))")
            } else if task.state == .cancelled && !task.required {
                // optional cancelled tasks are fine without a reason
            }
        }
        if !unresolved.isEmpty {
            failures.append(.unresolvedTasks(unresolved))
        }

        // G3 — positive work: cancelling everything is not success
        if !tasks.contains(where: { $0.state == .done }) {
            failures.append(.noDoneTask)
        }

        // G4 — honest drops: every cancelled task carries a reason
        let reasonless = tasks
            .filter { $0.state == .cancelled && ($0.result ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { $0.id }
        if !reasonless.isEmpty {
            failures.append(.reasonlessDrops(reasonless))
        }

        // G5/G6 — synthesis structure + real sources (only checkable when a
        // submission exists; the caller refuses complete-without-submission
        // as a usage error before the gate runs)

        // G7 — no open decisions
        if !openDecisionIDs.isEmpty {
            failures.append(.openDecisions(openDecisionIDs))
        }

        // G8 — within limits AND a status the transition table allows
        // completing from (blocked/paused/suspended/terminals cannot
        // complete; the table is the single authority, same as every
        // explicit transition).
        if run.accumulatedRuntime > TimeInterval(run.limits.maxRuntimeMinutes) * 60 {
            failures.append(.outsideLimits("Laufzeit"))
        }
        if !RunTransitions.allows(from: run.status, to: .completed) {
            failures.append(.outsideLimits("Status:\(run.status.rawValue)"))
        }
        if eventCount >= eventCap {
            failures.append(.outsideLimits("Ereignisse"))
        }

        return RunCompletionVerdict(failures: failures)
    }

    /// Verifies a submission against G5 (structure) and G6 (sources real).
    static func evaluateSubmission(
        _ submission: RunSynthesisSubmission,
        releaseIDs: [String],
        doneTaskIDs: [String]
    ) -> [RunCompletionFailure] {
        var failures: [RunCompletionFailure] = []
        let facts = submission.facts.trimmingCharacters(in: .whitespacesAndNewlines)
        if facts.isEmpty {
            failures.append(.synthesisWeak(field: "facts"))
        }
        for (field, value) in [("assumptions", submission.assumptions), ("open", submission.openPoints)] {
            // Missing/empty is illegal; the explicit marker ("keine"/"-") is
            // non-empty content and counts as visibly claiming "none".
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                failures.append(.synthesisWeak(field: field))
            }
        }
        if submission.sourceIDs.isEmpty {
            failures.append(.synthesisMissing)
        }
        let allowed = Set(releaseIDs).union(doneTaskIDs)
        let bad = submission.sourceIDs.filter { !allowed.contains($0) }
        if !bad.isEmpty {
            failures.append(.badSources(bad))
        }
        return failures
    }
}

// MARK: - Run overview (panel snapshot)

/// Pure snapshot the run panel renders — assembled by WindowManager, capped
/// for compactness. Read-only orientation, not a ticketing surface.
struct RunOverview: Equatable {
    enum ControlAction: Hashable {
        case pause, resume, cancel
        /// Clustering is always available (explicit layout action, not a
        /// run-state control) — the panel shows it regardless of `controls`.
        case cluster
    }

    struct PlanRow: Equatable {
        let id: String
        let title: String
        let dependsOn: [String]
        let state: String
    }

    struct ReportRow: Equatable {
        let taskID: String
        let target: String
        let state: String
        /// The requested shape of the outcome gives the native report view
        /// useful context without making a terminal transcript the UI.
        let expectedOutput: String?
        /// Full, confirmed worker result. The compact run overview keeps its
        /// excerpt, while a deliberate click can render this in a document.
        let result: String
        let excerpt: String
    }

    struct LimitsProgress: Equatable {
        let workers: Int
        let maxWorkers: Int
        let parallel: Int
        let maxParallel: Int
        let retries: Int
        let maxRetries: Int
        let minutes: Int
        let maxMinutes: Int
    }

    let run: Run
    let planRows: [PlanRow]
    let taskRows: [TaskActivity]
    let reports: [ReportRow]
    let openDecisions: [RunDecision]
    let releases: [ResearchReleaseRecord]
    let controls: Set<ControlAction>
    let securityDrifted: Bool
    let readiness: [String: String]
    let progress: LimitsProgress
}

// MARK: - Research release metadata

/// A user-consented research release, recorded by the app when the release
/// dialog confirms. METADATA ONLY — title/URL/time/target; the summary
/// itself travels through the existing task delivery and is never persisted
/// here (goal E: no cookies, no DOM, no page-content store). The completion
/// gate verifies cited source ids against these rows.
struct ResearchReleaseRecord: Equatable {
    let id: String
    let researchID: String
    var runID: String?
    var taskID: String?
    var targetAgentID: String?
    let pageTitle: String
    let pageURL: String
    let releasedAt: Date
}

// MARK: - Plan validation (pure)

enum RunPlanValidation: Equatable {
    case ok([RunPlanEntry])
    case tooManyEntries
    case duplicateID(String)
    case titleTooLong(String)
    case unknownDependency(String)
    case cycle
}

enum RunPlanValidator {
    static let maxEntries = 25
    static let maxTitleLength = 120

    static func validate(_ entries: [RunPlanEntry]) -> RunPlanValidation {
        if entries.count > maxEntries { return .tooManyEntries }
        var seen = Set<String>()
        for entry in entries {
            if entry.id.isEmpty { return .duplicateID(entry.id) }
            if !seen.insert(entry.id).inserted { return .duplicateID(entry.id) }
            if entry.title.count > maxTitleLength { return .titleTooLong(entry.id) }
        }
        for entry in entries {
            for dependency in entry.dependsOn where !seen.contains(dependency) {
                return .unknownDependency(dependency)
            }
        }
        if hasCycle(entries) { return .cycle }
        return .ok(entries)
    }

    private static func hasCycle(_ entries: [RunPlanEntry]) -> Bool {
        let adjacency = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.dependsOn) })
        var visiting = Set<String>()
        var done = Set<String>()
        func visit(_ id: String) -> Bool {
            if done.contains(id) { return false }
            if !visiting.insert(id).inserted { return true } // back edge
            for dependency in adjacency[id] ?? [] where visit(dependency) {
                return true
            }
            visiting.remove(id)
            done.insert(id)
            return false
        }
        return entries.contains { visit($0.id) }
    }
}
