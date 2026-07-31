import Foundation

/// The run model owner: holds runs, the append-only event trail and
/// decisions, persists through SessionStore, mirrors content-free audit
/// events and recomputes derived status from stored facts. Lives on the
/// main queue (same single-writer invariant as WindowManager's tasks —
/// BridgeServer hops handlers to main; no locks, no io-queue writes).
///
/// Status is APP-DERIVED: an orchestrator reports reasons, never asserts a
/// status; its terminal output alone changes nothing. `completed` is
/// written exclusively by completeRun after the completion gate passes.
final class RunCenter {
    static let maxActiveRuns = 1          // hard constant in v1
    static let eventCap = 1000            // runaway detector — fails, never deletes
    static let eventRetentionDays = 30    // finished-run pruning age
    static let maxGoalLength = 4000

    /// What the orchestrator's terminal looks like right now — injected by
    /// WindowManager (TerminalRecorder), pure data.
    struct OrchestratorProbe: Equatable {
        let activity: AgentActivity
        let silence: TimeInterval?
        let lastLine: String?
        let agentID: String
    }

    private let store: SessionStore
    private let audit: (AuditEvent) -> Void
    private let now: () -> Date
    /// The live task list (owned by WindowManager — single source of truth).
    private let tasksProvider: () -> [TaskActivity]
    /// Stale-task failures must flow through the transitionTask choke point.
    let failStaleTask: (String, String) -> Void

    /// Reactivity wiring (set by WindowManager): the nudge pump is the ONLY
    /// uninvited typing, behind the pure NudgeGate.
    var orchestratorProbe: (() -> OrchestratorProbe?)?
    /// Returns true only when the nudge was physically accepted by a live
    /// PTY permit. Queued text is not a sent event and must not advance the
    /// run cursor.
    var typeToOrchestrator: ((String) -> Bool)?
    var speakLine: ((String) -> Void)?
    var pendingConfirmationActive: (() -> Bool)?

    private(set) var runs: [Run] = []
    private var nudgeGate = NudgeGate()
    private var unresponsiveAnnounced = false
    var onChanged: (() -> Void)?

    init(
        store: SessionStore,
        audit: @escaping (AuditEvent) -> Void,
        now: @escaping () -> Date = { Date() },
        tasksProvider: @escaping () -> [TaskActivity],
        failStaleTask: @escaping (String, String) -> Void
    ) {
        self.store = store
        self.audit = audit
        self.now = now
        self.tasksProvider = tasksProvider
        self.failStaleTask = failStaleTask
        self.runs = store.loadRuns()
    }

    // MARK: Queries

    func run(id: String) -> Run? {
        runs.first { $0.id == id }
    }

    /// Prefix addressing mirroring the task rule (unique ≥8 chars).
    func resolveRun(idOrPrefix: String) -> Run? {
        if let exact = run(id: idOrPrefix) { return exact }
        guard idOrPrefix.count >= 8 else { return nil }
        let matches = runs.filter { $0.id.lowercased().hasPrefix(idOrPrefix.lowercased()) }
        return matches.count == 1 ? matches[0] : nil
    }

    func activeRun() -> Run? {
        runs.first { $0.status.isActive }
    }

    func runTasks(_ runID: String) -> [TaskActivity] {
        tasksProvider().filter { $0.runID == runID }
    }

    func openDecisions(_ runID: String) -> [RunDecision] {
        store.loadDecisions(runID: runID).filter { $0.state == .open }
    }

    /// All decisions of a run (answers included) — read-scoped by the caller
    /// (user + own orchestrator only; the answer text is sensitive).
    func store_decisions(runID: String) -> [RunDecision] {
        store.loadDecisions(runID: runID)
    }

    func decision(id: String) -> RunDecision? {
        for run in runs {
            if let match = store.loadDecisions(runID: run.id).first(where: { $0.id == id }) {
                return match
            }
        }
        return nil
    }

    func events(runID: String, since: Int64, limit: Int, kinds: [RunEventKind]?) -> [RunEvent] {
        store.loadRunEvents(runID: runID, since: since, limit: limit, kinds: kinds)
    }

    func maxSeq(runID: String) -> Int64 {
        store.maxRunEventSeq(runID: runID)
    }

    func releases(runID: String) -> [ResearchReleaseRecord] {
        store.loadResearchReleases(runID: runID)
    }

    // MARK: Event choke point

    /// The ONLY append path. Persists the event, mirrors a CONTENT-FREE
    /// audit line (ids/counts/codes only — never goal/text/results),
    /// checkpoints runtime, and notifies observers.
    @discardableResult
    func recordEvent(
        _ kind: RunEventKind,
        runID: String,
        actor: RunActor,
        taskID: String? = nil,
        agentID: String? = nil,
        researchID: String? = nil,
        decisionID: String? = nil,
        outcome: String,
        detail: String = "",
        sourceTitle: String? = nil,
        sourceURL: String? = nil
    ) -> Int64? {
        // Enforce the payload rule at the door: detail is bounded,
        // newline/control-free, and source metadata exists only for
        // research-released events.
        let stripped = String(detail.unicodeScalars.filter {
            !CharacterSet.newlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        })
        let safeDetail = String(stripped.prefix(64))
        let seq = store.appendRunEvent(
            runID: runID, kind: kind, actor: actor,
            taskID: taskID, agentID: agentID, researchID: researchID, decisionID: decisionID,
            outcome: outcome, detail: safeDetail,
            sourceTitle: kind == .researchReleased ? sourceTitle : nil,
            sourceURL: kind == .researchReleased ? sourceURL : nil,
            createdAt: now()
        )
        audit(AuditEvent(
            action: "run." + kind.rawValue,
            source: actor.rawValue,
            target: runID,
            outcome: outcome,
            detail: safeDetail
        ))
        checkpointRuntime(runID: runID)
        onChanged?()
        return seq
    }

    private func checkpointRuntime(runID: String) {
        // Suspended runs are treated exactly like paused: the clock is dead
        // (PTY gone, resume user-driven). Without this exclusion, the
        // run-suspended event itself would re-arm the checkpoint and the
        // watchdog would bill suspension time as runtime.
        guard var run = run(id: runID), run.status.isActive,
              run.status != .paused, run.status != .suspended else { return }
        if let checkpoint = run.runtimeCheckpoint {
            run.accumulatedRuntime += now().timeIntervalSince(checkpoint)
        }
        run.runtimeCheckpoint = now()
        run.updatedAt = now()
        replace(run)
    }

    // MARK: Relaunch

    /// Runs survive relaunch, PTYs do not. Active runs (except paused)
    /// become `suspended` — resume is USER-DRIVEN only, and the recovery
    /// briefing (phase 7) lists interrupted tasks so nothing is claimed as
    /// done. Paused stays paused: explicit user intent survives a crash.
    func applyRelaunch() {
        for run in runs where run.status.isActive && run.status != .paused {
            var suspended = run
            suspended.status = .suspended
            suspended.runtimeCheckpoint = nil
            suspended.updatedAt = now()
            replace(suspended)
            recordEvent(.runSuspended, runID: run.id, actor: .app, outcome: "suspended", detail: "relaunch")
        }
    }

    // MARK: Lifecycle

    func startRun(
        goal: String,
        orchestratorAgentID: String,
        orchestratorName: String,
        limits: RunLimits,
        security: RunSecuritySnapshot
    ) -> Run {
        let run = Run(
            id: UUID().uuidString,
            displayIndex: store.nextRunDisplayIndex(),
            goal: goal,
            plan: [],
            status: .planning,
            pausedFrom: nil,
            orchestratorAgentID: orchestratorAgentID,
            orchestratorName: orchestratorName,
            createdAt: now(),
            startedAt: nil,
            endedAt: nil,
            updatedAt: now(),
            accumulatedRuntime: 0,
            runtimeCheckpoint: now(),
            lastNotifiedSeq: 0,
            synthesis: nil,
            failureReason: nil,
            limits: limits,
            security: security
        )
        runs.append(run)
        store.saveRun(run)
        recordEvent(.runStarted, runID: run.id, actor: .user, outcome: "planning",
                    detail: "limits:w\(limits.maxWorkers)/p\(limits.maxParallel)")
        return run
    }

    /// Derives the true status from stored facts: an open decision means
    /// waiting; no in-flight work with exhausted blocked/failed means
    /// blocked; first task or plan promotes planning → running. NEVER
    /// touches paused/suspended — those are explicit user-intent states
    /// that only resume may leave (a recompute would silently unpause).
    func recomputeDerivedStatus(runID: String) {
        guard var run = run(id: runID), run.status.isActive,
              run.status != .paused, run.status != .suspended else { return }
        let tasks = runTasks(runID)
        let decisions = openDecisions(runID)
        let derived: RunStatus
        if !decisions.isEmpty {
            derived = .waiting
        } else if run.status == .planning, !tasks.isEmpty || !run.plan.isEmpty {
            derived = .running
        } else if isExhaustedBlocked(tasks: tasks, run: run) {
            derived = .blocked
        } else if run.status == .blocked {
            // Resolve only on TRAIL EVIDENCE newer than the last block:
            // a new/retried/acked task or an answered decision since the
            // most recent run-blocked event. In-flight tasks present at the
            // assertion time do NOT unblock (that would clobber an explicit
            // `run blocked`).
            let lastBlockedSeq = store.loadRunEvents(runID: run.id, since: 0, limit: 200, kinds: [.runBlocked]).last?.seq ?? 0
            let resolution = store.loadRunEvents(
                runID: run.id, since: lastBlockedSeq, limit: 200,
                kinds: [.taskCreated, .taskRetry, .taskAck, .decisionAnswered]
            )
            derived = resolution.isEmpty ? .blocked : .running
        } else {
            derived = run.status == .planning ? .planning : .running
        }
        guard derived != run.status else { return }
        // Derived writes respect the same table explicit transitions use —
        // e.g. planning can never jump to waiting just because a decision
        // exists; it must pass through running first.
        guard RunTransitions.allows(from: run.status, to: derived) else { return }
        let kind: RunEventKind
        switch derived {
        case .running: kind = .runRunning
        case .waiting: kind = .runWaiting
        case .blocked: kind = .runBlocked
        default: return
        }
        run.status = derived
        run.startedAt = run.startedAt ?? now()
        run.updatedAt = now()
        replace(run)
        recordEvent(kind, runID: runID, actor: .app, outcome: derived.rawValue)
    }

    /// B1: zero in-flight tasks AND ≥1 blocked/failed AND every one of them
    /// has exhausted its retry budget.
    private func isExhaustedBlocked(tasks: [TaskActivity], run: Run) -> Bool {
        let inFlight = tasks.contains { $0.state == .assigned || $0.state == .acknowledged }
        guard !inFlight else { return false }
        let troubled = tasks.filter { $0.state == .blocked || $0.state == .failed }
        guard !troubled.isEmpty else { return false }
        let totalRetries = store.loadRunEvents(runID: run.id, since: 0, limit: 200, kinds: [.taskRetry]).count
        return troubled.allSatisfy { $0.retryCount >= run.limits.maxRetriesPerTask } ||
            totalRetries >= run.limits.maxTotalRetries
    }

    func pauseRun(_ runID: String) -> Run? {
        guard var run = run(id: runID),
              RunTransitions.allows(from: run.status, to: .paused) else { return nil }
        // Stop the clock: pause is user-only precisely so an LLM cannot
        // stall its own runtime budget.
        if let checkpoint = run.runtimeCheckpoint {
            run.accumulatedRuntime += now().timeIntervalSince(checkpoint)
        }
        run.runtimeCheckpoint = nil
        run.pausedFrom = run.status
        run.status = .paused
        run.updatedAt = now()
        replace(run)
        recordEvent(.runPaused, runID: runID, actor: .user, outcome: "paused")
        return run
    }

    /// Resume recomputes the TRUE status from facts via pausedFrom.
    func resumeRun(_ runID: String) -> Run? {
        guard var current = run(id: runID),
              current.status == .paused || current.status == .suspended else { return nil }
        current.runtimeCheckpoint = now()
        current.status = .running // provisional; recompute corrects to waiting/blocked
        current.pausedFrom = nil
        current.updatedAt = now()
        replace(current)
        recordEvent(.runResumed, runID: runID, actor: .user, outcome: "resumed")
        recomputeDerivedStatus(runID: runID)
        return run(id: runID)
    }

    func cancelRun(_ runID: String, reason: String?, actor: RunActor) -> Run? {
        guard var run = run(id: runID), run.status.isActive else { return nil }
        run.status = .cancelled
        run.failureReason = reason
        run.endedAt = now()
        run.updatedAt = now()
        if let checkpoint = run.runtimeCheckpoint {
            run.accumulatedRuntime += now().timeIntervalSince(checkpoint)
            run.runtimeCheckpoint = nil
        }
        replace(run)
        recordEvent(.runCancelled, runID: runID, actor: actor, outcome: "cancelled")
        return run
    }

    /// B2: the orchestrator (or user) declares the run blocked with a
    /// mandatory stored reason. The reason stays in failureReason ONLY —
    /// the event detail must stay content-free (audit trail).
    func blockRun(_ runID: String, reason: String, actor: RunActor) -> Run? {
        guard var run = run(id: runID), run.status.isActive,
              RunTransitions.allows(from: run.status, to: .blocked) else { return nil }
        run.status = .blocked
        run.failureReason = reason
        run.updatedAt = now()
        replace(run)
        recordEvent(.runBlocked, runID: runID, actor: actor, outcome: "blocked", detail: "chars:\(reason.count)")
        return run
    }

    func failRun(_ runID: String, reason: String, actor: RunActor) -> Run? {
        guard var run = run(id: runID), run.status.isActive else { return nil }
        run.status = .failed
        run.failureReason = reason
        run.endedAt = now()
        run.updatedAt = now()
        if let checkpoint = run.runtimeCheckpoint {
            run.accumulatedRuntime += now().timeIntervalSince(checkpoint)
            run.runtimeCheckpoint = nil
        }
        replace(run)
        recordEvent(.runFailed, runID: runID, actor: actor, outcome: "failed", detail: "chars:\(reason.count)")
        return run
    }

    /// The ONLY writer of status completed. Evaluates the gate against
    /// stored facts; on pass stores the synthesis VERBATIM and completes.
    enum CompletionResult: Equatable {
        case completed(Run)
        case refused([RunCompletionFailure])
    }

    func completeRun(
        _ runID: String,
        submission: RunSynthesisSubmission,
        forced: Bool,
        submittedByAgentID: String?
    ) -> CompletionResult {
        guard let run = run(id: runID), run.status.isActive else {
            return .refused([.outsideLimits("Status")])
        }
        let tasks = runTasks(runID)
        var verdict = RunCompletionGate.evaluate(
            run: run,
            tasks: tasks,
            openDecisionIDs: openDecisions(runID).map { $0.id },
            releaseIDs: store.loadResearchReleases(runID: runID).map { $0.id },
            eventCount: store.runEventCount(runID: runID),
            eventCap: Self.eventCap
        )
        verdict.failures += RunCompletionGate.evaluateSubmission(
            submission,
            releaseIDs: store.loadResearchReleases(runID: runID).map { $0.id },
            doneTaskIDs: tasks.filter { $0.state == .done }.map { $0.id }
        )
        guard verdict.isReady || forced else {
            return .refused(verdict.failures)
        }
        var completed = run
        completed.synthesis = RunSynthesis(
            facts: submission.facts,
            assumptions: submission.assumptions,
            openPoints: submission.openPoints,
            sourceIDs: submission.sourceIDs,
            submittedByAgentID: submittedByAgentID,
            submittedAt: now(),
            forced: forced
        )
        completed.status = .completed
        completed.endedAt = now()
        completed.updatedAt = now()
        if let checkpoint = completed.runtimeCheckpoint {
            completed.accumulatedRuntime += now().timeIntervalSince(checkpoint)
            completed.runtimeCheckpoint = nil
        }
        replace(completed)
        recordEvent(.synthesisReady, runID: runID, actor: submittedByAgentID == nil ? .user : .agent,
                    agentID: submittedByAgentID, outcome: "ok",
                    detail: "sources:\(submission.sourceIDs.count)")
        recordEvent(.runCompleted, runID: runID, actor: .app, outcome: "completed",
                    detail: forced ? "forced" : "verified")
        return .completed(completed)
    }

    // MARK: Plan + decisions (persistence; wire verbs land in phase 5)

    func setPlan(_ runID: String, entries: [RunPlanEntry]) -> Run? {
        guard var current = run(id: runID), current.status.isActive else { return nil }
        current.plan = entries
        current.updatedAt = now()
        replace(current)
        recordEvent(.planPublished, runID: runID, actor: .agent, outcome: "ok", detail: "entries:\(entries.count)")
        recomputeDerivedStatus(runID: runID)
        return run(id: runID)
    }

    func saveDecision(_ decision: RunDecision, actor: RunActor) {
        store.saveDecision(decision)
        let kind: RunEventKind
        switch decision.state {
        case .open: kind = .decisionAsked
        case .answered: kind = .decisionAnswered
        case .withdrawn: kind = .decisionWithdrawn
        }
        // Actor comes from the resolved principal, not the decision state —
        // users can ask/withdraw too, and the answerer is always the user.
        recordEvent(kind, runID: decision.runID, actor: actor,
                    agentID: decision.askedByAgentID, decisionID: decision.id,
                    outcome: decision.state.rawValue)
        if decision.state == .answered {
            // The answer should reach the orchestrator promptly: arm one
            // priority nudge (still idle-gated, skips the cooldown once,
            // pierces exhaustion once, then silence until a reaction).
            nudgeGate.priorityArmed = true
        }
        recomputeDerivedStatus(runID: decision.runID)
    }

    /// Advances the --new pull cursor (orchestrator consumed its news).
    func advanceNotified(runID: String, toSeq seq: Int64) {
        guard var run = run(id: runID), seq > run.lastNotifiedSeq else { return }
        run.lastNotifiedSeq = seq
        replace(run)
    }

    /// Any bridge request from the orchestrator identity counts as a
    /// reaction — the nudge epoch resets (escalation stands down).
    func orchestratorReacted() {
        nudgeGate.reactionSeen(now: now())
        unresponsiveAnnounced = false
    }

    /// Rebinds a run whose orchestrator card was lost to a user re-elected
    /// coordinator (role rebinding, never creation). Status is left to the
    /// next resume/recompute.
    func rebindOrchestrator(runID: String, agentID: String, name: String) {
        guard var run = run(id: runID) else { return }
        run.orchestratorAgentID = agentID
        run.orchestratorName = name
        run.updatedAt = now()
        replace(run)
        recordEvent(.runRunning, runID: runID, actor: .app, outcome: "rebound", detail: "coordinator:\(name)")
    }

    // MARK: Research releases

    @discardableResult
    func recordRelease(
        researchID: String,
        runID: String?,
        taskID: String?,
        targetAgentID: String?,
        pageTitle: String,
        pageURL: String
    ) -> ResearchReleaseRecord {
        let release = ResearchReleaseRecord(
            id: UUID().uuidString,
            researchID: researchID,
            runID: runID,
            taskID: taskID,
            targetAgentID: targetAgentID,
            pageTitle: pageTitle,
            pageURL: pageURL,
            releasedAt: now()
        )
        store.recordResearchRelease(release)
        if let runID {
            // The ONE content-bearing event, by design: user-consented
            // title/URL metadata only.
            recordEvent(.researchReleased, runID: runID, actor: .user,
                        taskID: taskID, researchID: researchID,
                        outcome: "released",
                        sourceTitle: pageTitle, sourceURL: pageURL)
        }
        return release
    }

    // MARK: Tick (runtime + stall + caps; no typing in this phase)

    func tick() {
        let moment = now()
        // Suspended runs are excluded like paused: the PTY is dead, resume is
        // user-driven — no runtime accrual, no watchdog, no stale-failing.
        for run in runs where run.status.isActive && run.status != .paused && run.status != .suspended {
            var current = run
            if let checkpoint = current.runtimeCheckpoint {
                current.accumulatedRuntime += moment.timeIntervalSince(checkpoint)
                current.runtimeCheckpoint = moment
                replace(current)
            }
            // Runtime budget exhausted → honest terminal failure.
            if current.accumulatedRuntime > TimeInterval(current.limits.maxRuntimeMinutes) * 60 {
                _ = failRun(current.id, reason: "Laufzeitlimit", actor: .app)
                continue
            }
            // Event overflow → runaway detector.
            if store.runEventCount(runID: current.id) >= Self.eventCap {
                _ = failRun(current.id, reason: "Ereignis-Overflow", actor: .app)
                continue
            }
            // Stale tasks: no report within the window. A verified inbox pull
            // (claim + auto-ack) bumps updatedAt and counts as a life sign;
            // optional bare ack is not the receipt.
            let stall = TimeInterval(current.limits.stallMinutes) * 60
            for task in runTasks(current.id) where task.state == .assigned || task.state == .acknowledged {
                if moment.timeIntervalSince(task.updatedAt) > stall {
                    failStaleTask(task.id, "Kein Bericht innerhalb des Zeitfensters")
                    recordEvent(.taskStale, runID: current.id, actor: .app, taskID: task.id, outcome: "failed")
                }
            }
        }
        nudgePump()
    }

    /// The ONLY uninvited typing: behind the pure NudgeGate (news since the
    /// last nudge, terminal provably quiet, interval/epoch/hour caps, Y/n
    /// veto). Carries only app-minted labels + integer counts — injection-
    /// proof and SafetyGate-irrelevant. Exhaustion escalates to the human
    /// ONCE, then typing stops until a reaction resets the epoch.
    private func nudgePump() {
        guard let run = activeRun(), run.status == .running || run.status == .waiting else { return }
        guard let probe = orchestratorProbe?(), probe.agentID == run.orchestratorAgentID else { return }
        let maxSeq = store.maxRunEventSeq(runID: run.id)
        guard maxSeq > nudgeGate.lastNudgedSeq else { return }
        let newCount = store.loadRunEvents(runID: run.id, since: nudgeGate.lastNudgedSeq, limit: 200, kinds: nil).count
        let gateBeforeAttempt = nudgeGate
        if nudgeGate.mayNudge(
            newsSeq: maxSeq,
            activity: probe.activity,
            silence: probe.silence,
            lastLine: probe.lastLine,
            pendingConfirmation: pendingConfirmationActive?() ?? false,
            now: now()
        ) {
            let typed = typeToOrchestrator?("[PaintADE · \(run.displayLabel)] \(newCount) neue Ereignisse seit deinem letzten Check. Prüfe `paintade run events \(run.id) --new` und reagiere genau einmal: nächste Teilaufgabe starten · Ergebnis integrieren · blockierten Worker befragen · Retry vorschlagen · oder `paintade run ask` (Nutzerentscheidung).") ?? false
            guard typed else {
                // `mayNudge` deliberately mutates cooldown/epoch state. A
                // rejected PTY write must roll that back, otherwise a queued
                // nudge is falsely recorded as delivered and its events are
                // never retried.
                nudgeGate = gateBeforeAttempt
                recordEvent(.nudgeUndelivered, runID: run.id, actor: .app, outcome: "not-written", detail: "new:\(newCount)")
                return
            }
            recordEvent(.nudgeSent, runID: run.id, actor: .app, outcome: "sent", detail: "new:\(newCount)")
            // The notification event is audit truth, not new work for the
            // lead. Advance only the app's nudge gate after writing it so
            // the next timer cannot wake the orchestrator merely because we
            // woke it before. `Run.lastNotifiedSeq` belongs exclusively to
            // the authenticated lead's `--new` pull cursor: advancing it
            // here would make the nudge hide the worker events it names.
            let consumedSeq = store.maxRunEventSeq(runID: run.id)
            nudgeGate.lastNudgedSeq = consumedSeq
        }
        if nudgeGate.exhausted, !unresponsiveAnnounced {
            unresponsiveAnnounced = true
            recordEvent(.orchestratorUnresponsive, runID: run.id, actor: .app, outcome: "exhausted")
            speakLine?("Der Orchestrator reagiert nicht auf neue Ereignisse — bitte prüfe \(run.displayLabel).")
        }
    }

    /// Retention: prune events of runs ended >30d ago (the ONLY deletion
    /// path — returns the count for the audited event).
    @discardableResult
    func pruneFinishedRunEvents() -> Int {
        let cutoff = now().addingTimeInterval(-TimeInterval(Self.eventRetentionDays) * 86_400)
        return store.pruneRunEvents(finishedBefore: cutoff)
    }

    // MARK: Internals

    private func replace(_ run: Run) {
        guard let index = runs.firstIndex(where: { $0.id == run.id }) else {
            runs.append(run)
            store.saveRun(run)
            return
        }
        runs[index] = run
        store.saveRun(run)
    }
}
