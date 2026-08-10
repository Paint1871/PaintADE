import AppKit
import Foundation

/// WindowManager surface for lightweight board orchestration (design PR2).
extension WindowManager {
    /// Board session store. Created at init; mutations main-thread only.
    var board: BoardCenter {
        boardCenter
    }

    /// Ensure a board session exists and register all open board-capable cards.
    func ensureBoardSession() {
        boardCenter.ensureSession(registering: boardLiveCapableCards())
    }

    /// Live board-capable cards for session ensure / rebind.
    func boardLiveCapableCards() -> [(name: String, agentID: String, providerID: String)] {
        agentRecords().compactMap { record -> (name: String, agentID: String, providerID: String)? in
            guard BoardProviders.isBoardCapable(record.providerID) else { return nil }
            return (record.name, record.id, record.providerID)
        }
    }

    /// Resolve an open card by agent id or display name (board path).
    func boardController(agentIDOrName: String) -> AgentWindowController? {
        let needle = agentIDOrName.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return nil }
        if let byID = agentRecords().first(where: { $0.id == needle }) {
            return boardControllerByAgentID(byID.id)
        }
        if let byName = agentRecords().first(where: {
            $0.name.caseInsensitiveCompare(needle) == .orderedSame
        }) {
            return boardControllerByAgentID(byName.id)
        }
        return boardControllerByAgentID(needle)
    }

    /// Spawn without MCP first-task gate. Optional task → assign after show.
    @discardableResult
    func spawnBoardAgent(
        provider: Provider,
        name: String?,
        task: String?,
        assignedBy: String,
        authority: CallerAuthority
    ) throws -> (name: String, agentID: String, assignmentId: String?) {
        guard BoardProviders.isBoardCapable(provider.id) else {
            throw BoardError.invalidArgs
        }
        ensureBoardSession()
        // Never pass initial task into spawnAgent — that path MCP-gates Qwen.
        guard let launched = spawnAgent(
            provider: provider,
            requestedName: name,
            sourceAgentID: authority.agentID,
            spawnDepth: authority.agentID == nil ? 0 : authority.agentDepth(windowManager: self) + 1
        ) else {
            throw BoardError.undelivered
        }
        try boardCenter.registerWorker(
            name: launched.name,
            agentID: launched.agentID,
            providerID: provider.id
        )
        var assignmentId: String?
        if let task, !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let result = try assignBoardTask(
                toNameOrID: launched.agentID,
                text: task,
                assignedBy: assignedBy,
                authority: authority
            )
            assignmentId = result.assignmentId
        }
        return (launched.name, launched.agentID, assignmentId)
    }

    struct BoardAssignOutcome {
        var name: String
        var agentID: String
        var assignmentId: String
        var channel: String
        /// True when previous idle result was not yet collected by lead.
        var unreadResultWarning: Bool
    }

    /// Deliver-then-commit assign with board-tagged PTY envelope.
    func assignBoardTask(
        toNameOrID: String,
        text: String,
        assignedBy: String,
        authority: CallerAuthority
    ) throws -> BoardAssignOutcome {
        ensureBoardSession()
        // ACL: user or lead only
        switch authority {
        case .user: break
        case .agent(let id) where id.isOrchestrator: break
        default: throw BoardError.unauthorized
        }

        guard let controller = boardController(agentIDOrName: toNameOrID) else {
            throw BoardError.notFound
        }
        let agentID = controller.agentID
        // Auto-register if card exists but not on board yet
        if boardCenter.worker(agentID: agentID) == nil {
            try boardCenter.registerWorker(
                name: controller.name,
                agentID: controller.agentID,
                providerID: controller.provider.id
            )
        }
        if boardCenter.worker(agentID: agentID)?.closed == true {
            throw BoardError.closed
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BoardError.invalidArgs }

        // Agent lead cannot supersede while still working — forces collect/cancel
        // discipline and avoids CAS chaos from chained assigns (product readiness).
        if case .agent = authority,
           boardCenter.worker(agentID: agentID)?.state == .working {
            throw BoardError.workingMustCancel
        }

        // Superseding assign (user only while working): drop prior board-tagged pending.
        if let old = boardCenter.worker(agentID: agentID)?.assignment {
            controller.dropPendingBoardAssignment(old.id)
            cancelBoardResultReminder(assignmentId: old.id)
        }

        let unreadWarning = boardCenter.hasUnreadResult(agentID: agentID)

        // F11: mint against live assignment ids so envelope matches commit.
        let provisionalId = BoardFormatting.mintAssignmentID(existing: boardCenter.allAssignmentIDsPublic())
        let envelope = BoardFormatting.assignmentEnvelope(assignmentId: provisionalId, taskText: trimmed)
        if controller.isProviderMissing {
            throw BoardError.cliMissing(providerLabel: controller.provider.label)
        }
        let deliveryResult = controller.sendBoardInput(
            TerminalInput.submitting(envelope),
            boardAssignmentId: provisionalId,
            boardLeadWake: false
        )
        guard deliveryResult != .rejected else {
            throw BoardError.undelivered
        }
        let written = deliveryResult == .written
        let channel = written ? "pty" : "pty-queued"
        let delivery = BoardDeliveryMeta(ok: true, channel: channel, at: Date())
        let assignment = try boardCenter.commitAssignment(
            agentID: agentID,
            text: trimmed,
            assignedBy: assignedBy,
            delivery: delivery,
            preferredId: provisionalId
        )
        // Preferred must stick — otherwise PTY text and SoT diverge.
        if assignment.id != provisionalId {
            controller.dropPendingBoardAssignment(provisionalId)
            try? boardCenter.failDelivery(assignmentId: assignment.id, reason: "Assignment ID collision — assign again.")
            throw BoardError.undelivered
        }
        auditBoard(action: "board.assign", target: controller.name, outcome: channel, detail: assignment.id)
        refreshBoardChrome(for: controller)
        onActivityChanged?()
        scheduleBoardResultReminder(agentID: agentID, assignmentId: assignment.id)
        // Loud honesty: strip shows work, but CLI may still be waiting for a
        // recognized idle prompt before the envelope is typed.
        if !written {
            speech.respond(
                "Task for \(controller.name) is waiting for the CLI (no free input field yet). Once \(controller.provider.label) is ready, I will type it — or click the card and press Enter."
            )
        }
        return BoardAssignOutcome(
            name: controller.name,
            agentID: agentID,
            assignmentId: assignment.id,
            channel: channel,
            unreadResultWarning: unreadWarning
        )
    }

    func cancelBoardAssignment(nameOrID: String, authority: CallerAuthority) throws {
        ensureBoardSession()
        switch authority {
        case .user: break
        case .agent(let id) where id.isOrchestrator: break
        default: throw BoardError.unauthorized
        }
        guard let agentID = boardCenter.resolveAgentID(nameOrID: nameOrID)
                ?? boardController(agentIDOrName: nameOrID)?.agentID else {
            throw BoardError.notFound
        }
        if let a = boardCenter.worker(agentID: agentID)?.assignment {
            boardControllerByAgentID(agentID)?.dropPendingBoardAssignment(a.id)
        }
        let origin: BoardResultOrigin
        switch authority {
        case .user: origin = .user
        default: origin = .app
        }
        try boardCenter.cancelAssignment(agentID: agentID, origin: origin)
        auditBoard(action: "board.cancel", target: agentID, outcome: "idle", detail: nil)
        if let c = boardControllerByAgentID(agentID) {
            c.setBoardAssignmentChrome(assignmentId: nil, shortLabel: nil)
        }
        onActivityChanged?()
    }

    func deliverBoardLeadWake(to controller: AgentWindowController) {
        ensureBoardSession()
        if boardCenter.meta?.leadWakeState == .written { return }
        if boardCenter.meta?.leadWakeState == .queued { return }
        // F9: cap attempts per session (re-elect resets via setLead).
        if BoardLeadWakePolicy.isCapped(meta: boardCenter.meta) {
            boardCenter.setLeadWakeState(.failed)
            auditBoard(
                action: "board.lead-wake",
                target: controller.name,
                outcome: "capped",
                detail: "attempts=\(BoardLeadWakePolicy.maxAttempts)"
            )
            speech.respond("Board compatibility briefing: \(BoardLeadWakePolicy.maxAttempts) attempts used — toggle the crown again.")
            return
        }
        boardCenter.incrementLeadWakeAttempts()
        let deliveryResult = controller.sendBoardInput(
            TerminalInput.submitting(BoardFormatting.leadWakePrompt),
            boardAssignmentId: nil,
            boardLeadWake: true
        )
        switch deliveryResult {
        case .written:
            boardCenter.setLeadWakeState(.written, wokenAt: Date())
            auditBoard(action: "board.lead-wake", target: controller.name, outcome: "written", detail: nil)
            speech.respond("Board compatibility briefing delivered to \(controller.name).")
        case .queued:
            boardCenter.setLeadWakeState(.queued)
            auditBoard(action: "board.lead-wake", target: controller.name, outcome: "queued", detail: nil)
            speech.respond("Board compatibility briefing is still queued.")
        case .rejected:
            boardCenter.setLeadWakeState(.failed)
            auditBoard(action: "board.lead-wake", target: controller.name, outcome: "rejected", detail: "input-limit")
            speech.respond("Board compatibility briefing could not be sent — try again when the card is ready.")
        }
    }

    /// First explicit Board spawn/assign by an elected lead re-arms wake when
    /// not yet written (after failed/none). Does not soft-elect a lead.
    func maybeDeliverBoardLeadWake(for authority: CallerAuthority) {
        ensureBoardSession()
        let state = boardCenter.meta?.leadWakeState ?? .none
        guard state == .none || state == .failed else { return }
        let leadAgentID: String?
        switch authority {
        case .agent(let id) where id.isOrchestrator:
            leadAgentID = id.agentID
        case .user:
            leadAgentID = boardCenter.meta?.leadAgentID
        default:
            return
        }
        guard let leadAgentID,
              let lead = boardControllerByAgentID(leadAgentID) else { return }
        deliverBoardLeadWake(to: lead)
    }

    func handleBoardAssignmentTimeouts(controller: AgentWindowController, assignmentIDs: [String]) {
        var failedNames: [String] = []
        for id in assignmentIDs {
            cancelBoardResultReminder(assignmentId: id)
            let nameBefore = boardCenter.worker(agentID: controller.agentID)?.name ?? controller.name
            // Only speak when failDelivery actually moved a row (not after Fertig/result already cleared it).
            if (try? boardCenter.failDelivery(assignmentId: id)) != nil {
                failedNames.append(nameBefore)
                auditBoard(action: "board.delivery-timeout", target: controller.name, outcome: "failed", detail: id)
            } else {
                auditBoard(action: "board.delivery-timeout", target: controller.name, outcome: "noop", detail: id)
            }
        }
        if !failedNames.isEmpty {
            refreshBoardChrome(for: controller)
            onActivityChanged?()
            let who = Array(Set(failedNames)).joined(separator: ", ")
            speech.respond("Board delivery to \(who) failed — task is idle. Try assign again or check the card.")
        } else if !assignmentIDs.isEmpty {
            // Pending lines dropped but board already idle (e.g. user hit Fertig) — chrome only.
            refreshBoardChrome(for: controller)
            onActivityChanged?()
        }
    }

    func handleBoardLeadWakeTimeout(controller: AgentWindowController) {
        boardCenter.setLeadWakeState(.failed)
        auditBoard(action: "board.lead-wake", target: controller.name, outcome: "failed", detail: "timeout")
        speech.respond("Board compatibility briefing failed — toggle the crown again.")
    }

    /// Flush success: upgrade pty-queued → pty / lead wake → written.
    func handleBoardDeliveryFlushed(controller: AgentWindowController, assignmentId: String?, leadWake: Bool) {
        if let assignmentId {
            boardCenter.markDeliveryFlushed(assignmentId: assignmentId)
            auditBoard(action: "board.delivery-flushed", target: controller.name, outcome: "pty", detail: assignmentId)
        }
        if leadWake {
            boardCenter.setLeadWakeState(.written, wokenAt: Date())
            auditBoard(action: "board.lead-wake", target: controller.name, outcome: "written", detail: "flush")
            speech.respond("Board compatibility briefing delivered to \(controller.name).")
        }
    }

    /// After N minutes working without result, re-type only the result command (cap 1).
    /// Immediate write only — never queue (queued untagged reminders can be
    /// silent-dropped at 30s; board-tagging them would false-failDelivery).
    private func scheduleBoardResultReminder(agentID: String, assignmentId: String) {
        cancelBoardResultReminder(assignmentId: assignmentId)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.boardReminderWorkItems[assignmentId] = nil
            guard let worker = self.boardCenter.worker(agentID: agentID),
                  worker.state == .working,
                  worker.assignment?.id == assignmentId,
                  let controller = self.boardControllerByAgentID(agentID),
                  !controller.isProviderMissing else { return }
            let text = TerminalInput.submitting(BoardFormatting.resultReminderEnvelope(assignmentId: assignmentId))
            if controller.trySendImmediate(text) {
                self.auditBoard(action: "board.reminder", target: worker.name, outcome: "ping", detail: assignmentId)
            } else {
                self.auditBoard(action: "board.reminder", target: worker.name, outcome: "skipped-busy", detail: assignmentId)
            }
        }
        boardReminderWorkItems[assignmentId] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.boardReminderDelay, execute: work)
    }

    func cancelBoardResultReminder(assignmentId: String) {
        boardReminderWorkItems[assignmentId]?.cancel()
        boardReminderWorkItems[assignmentId] = nil
    }

    private func auditBoard(action: String, target: String, outcome: String, detail: String?) {
        auditEvent?(AuditEvent(action: action, source: "board", target: target, outcome: outcome, detail: detail ?? ""))
    }

    /// UI/voice open of a board-capable card after a session exists.
    func autoRegisterBoardWorkerIfNeeded(_ controller: AgentWindowController) {
        guard boardCenter.hasActiveSession else { return }
        guard BoardProviders.isBoardCapable(controller.provider.id) else { return }
        try? boardCenter.registerWorker(
            name: controller.name,
            agentID: controller.agentID,
            providerID: controller.provider.id
        )
        onActivityChanged?()
    }

    /// Bridge result path (and other AppDelegate board writes) refresh overview.
    func notifyBoardActivityChanged() {
        refreshAllBoardChrome()
        onActivityChanged?()
    }

    func refreshBoardChrome(for controller: AgentWindowController) {
        guard let w = boardCenter.worker(agentID: controller.agentID),
              w.state == .working,
              let a = w.assignment else {
            controller.setBoardAssignmentChrome(assignmentId: nil, shortLabel: nil)
            return
        }
        controller.setBoardAssignmentChrome(assignmentId: a.id, shortLabel: a.text)
    }

    func refreshAllBoardChrome() {
        for record in agentRecords() {
            if let c = boardControllerByAgentID(record.id) {
                refreshBoardChrome(for: c)
            }
        }
    }

    /// Card strip: prompt for short summary, commit user-origin result.
    func promptUserBoardResult(controller: AgentWindowController, status: BoardResultStatus) {
        ensureBoardSession()
        guard let worker = boardCenter.worker(agentID: controller.agentID),
              let assignmentId = worker.assignment?.id else {
            speech.respond("No open Board task.")
            controller.setBoardAssignmentChrome(assignmentId: nil, shortLabel: nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Board result: \(BoardFormatting.statusLabel(status))"
        alert.informativeText = "Short summary for \(controller.name) (the user override is visible to collect)."
        alert.alertStyle = .informational
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = status == .done
            ? "Marked complete manually."
            : (status == .blocked ? "Marked blocked manually." : "Marked failed manually.")
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            speech.respond("Text is missing.")
            return
        }
        do {
            let origin = try boardCenter.authorizeResult(authority: .user, workerAgentID: controller.agentID)
            _ = try boardCenter.commitResult(
                agentID: controller.agentID,
                assignmentId: assignmentId,
                status: status,
                text: text,
                origin: origin
            )
            // Drop any still-queued PTY envelope so a late flush cannot type work after Fertig.
            controller.dropPendingBoardAssignment(assignmentId)
            cancelBoardResultReminder(assignmentId: assignmentId)
            controller.setBoardAssignmentChrome(assignmentId: nil, shortLabel: nil)
            auditBoard(action: "board.result", target: controller.name, outcome: status.rawValue, detail: "user-ui")
            notifyBoardActivityChanged()
            speech.respond("Marked \(controller.name) as \(BoardFormatting.statusLabel(status)).")
        } catch let error as BoardError {
            speech.respond(error.message)
        } catch {
            speech.respond("Result could not be stored.")
        }
    }

    /// Voice: collect + speak lastResult honestly (never invent).
    func speakBoardCollect(nameOrID: String, feedback: FeedbackChannel) {
        ensureBoardSession()
        do {
            let w = try boardCenter.collect(agentIDOrName: nameOrID)
            if let r = w.lastResult {
                let who = r.origin == .user ? "user" : (r.origin == .worker ? "worker" : "app")
                let statusLabel = BoardFormatting.statusLabel(r.status)
                let message = "\(w.name): \(statusLabel) (\(who)) — \(String(r.text.prefix(180)))"
                feedback.commandComplete(message, targetName: w.name)
                feedback.respond(message)
            } else if w.state == .working {
                let message = "\(w.name) is still working — no result on the Board. Card: Done, or Voice: \"\(w.name) is done: …\"."
                feedback.commandComplete(message, targetName: w.name)
                feedback.respond(message)
            } else {
                let message = "\(w.name) is ready; no result on the Board."
                feedback.commandComplete(message, targetName: w.name)
                feedback.respond(message)
            }
        } catch {
            feedback.commandFailed("Collect failed — worker is not on the Board.")
            feedback.respond("Collect failed — worker is not on the Board.")
        }
    }

    /// Voice: short board snapshot.
    func speakBoardStatus(feedback: FeedbackChannel) {
        ensureBoardSession()
        guard let snap = try? boardCenter.snapshot(for: .user) else {
            feedback.commandFailed("No active Board.")
            feedback.respond("No active Board.")
            return
        }
        let working = snap.workers.filter { $0.state == .working && !$0.closed }
        let stale = working.filter(\.isStale)
        let idle = snap.workers.filter { $0.state == .idle && !$0.closed }
        let lead = snap.leadName ?? "none"
        var parts = ["Lead \(lead), \(working.count) working, \(idle.count) ready"]
        if !stale.isEmpty {
            parts.append("\(stale.count) stalled")
        }
        if working.isEmpty && idle.isEmpty {
            let message = "Board empty — lead \(lead)."
            feedback.commandComplete(message)
            feedback.respond(message)
        } else {
            let message = parts.joined(separator: ", ") + "."
            feedback.commandComplete(message)
            feedback.respond(message)
        }
    }

    /// User-origin board result (voice/UI override for non-MCP workers).
    func commitUserBoardResult(
        nameOrID: String,
        status: BoardResultStatus,
        text: String,
        feedback: FeedbackChannel
    ) {
        ensureBoardSession()
        guard let agentID = boardCenter.resolveAgentID(nameOrID: nameOrID)
                ?? boardController(agentIDOrName: nameOrID)?.agentID else {
            feedback.commandFailed("Worker is not on the Board.")
            feedback.respond("Worker is not on the Board.")
            return
        }
        guard let worker = boardCenter.worker(agentID: agentID),
              let assignmentId = worker.assignment?.id else {
            feedback.commandFailed("No open Board task — nothing to report.", targetName: nameOrID)
            feedback.respond("No open Board task — nothing to report.")
            return
        }
        do {
            let origin = try boardCenter.authorizeResult(authority: .user, workerAgentID: agentID)
            _ = try boardCenter.commitResult(
                agentID: agentID,
                assignmentId: assignmentId,
                status: status,
                text: text,
                origin: origin
            )
            cancelBoardResultReminder(assignmentId: assignmentId)
            if let c = boardControllerByAgentID(agentID) {
                c.dropPendingBoardAssignment(assignmentId)
                c.setBoardAssignmentChrome(assignmentId: nil, shortLabel: nil)
            }
            auditBoard(action: "board.result", target: worker.name, outcome: status.rawValue, detail: "user")
            notifyBoardActivityChanged()
            let message = "Marked \(worker.name) as \(BoardFormatting.statusLabel(status)) (user override)."
            feedback.commandComplete(message, targetName: worker.name)
            feedback.respond(message)
        } catch let error as BoardError {
            feedback.commandFailed(error.message)
            feedback.respond(error.message)
        } catch {
            feedback.commandFailed("Result could not be written.")
            feedback.respond("Result could not be written.")
        }
    }
}
