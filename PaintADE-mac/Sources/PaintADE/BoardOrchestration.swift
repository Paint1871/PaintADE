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
            task: nil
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

        // Superseding assign: drop prior board-tagged pending so stale envelopes
        // cannot flush after SoT moved to a new assignment id (review B2).
        if let old = boardCenter.worker(agentID: agentID)?.assignment {
            controller.dropPendingBoardAssignment(old.id)
        }

        // Mint id first so the PTY envelope embeds the final assignment id.
        let provisionalId = BoardFormatting.mintAssignmentID()
        let envelope = BoardFormatting.assignmentEnvelope(assignmentId: provisionalId, taskText: trimmed)
        if controller.isProviderMissing {
            throw BoardError.undelivered
        }
        let written = controller.sendBoardInput(
            TerminalInput.submitting(envelope),
            boardAssignmentId: provisionalId,
            boardLeadWake: false
        )
        let channel = written ? "pty" : "pty-queued"
        let delivery = BoardDeliveryMeta(ok: true, channel: channel, at: Date())
        let assignment = try boardCenter.commitAssignment(
            agentID: agentID,
            text: trimmed,
            assignedBy: assignedBy,
            delivery: delivery,
            preferredId: provisionalId
        )
        onActivityChanged?()
        return BoardAssignOutcome(
            name: controller.name,
            agentID: agentID,
            assignmentId: assignment.id,
            channel: channel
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
        onActivityChanged?()
    }

    func deliverBoardLeadWake(to controller: AgentWindowController) {
        ensureBoardSession()
        if boardCenter.meta?.leadWakeState == .written { return }
        if boardCenter.meta?.leadWakeState == .queued { return }
        let written = controller.sendBoardInput(
            TerminalInput.submitting(BoardFormatting.leadWakePrompt),
            boardAssignmentId: nil,
            boardLeadWake: true
        )
        if written {
            boardCenter.setLeadWakeState(.written, wokenAt: Date())
        } else {
            boardCenter.setLeadWakeState(.queued)
        }
    }

    /// Design B3: first spawn/assign by an elected lead re-arms wake when not
    /// yet written (after failed/none). Does not soft-elect a lead.
    func maybeDeliverBoardLeadWake(for authority: CallerAuthority) {
        guard !heavyRunsEnabled else { return }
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
        for id in assignmentIDs {
            try? boardCenter.failDelivery(assignmentId: id)
        }
        if !assignmentIDs.isEmpty { onActivityChanged?() }
    }

    func handleBoardLeadWakeTimeout(controller: AgentWindowController) {
        boardCenter.setLeadWakeState(.failed)
    }

    /// Flush success: upgrade pty-queued → pty / lead wake → written.
    func handleBoardDeliveryFlushed(controller: AgentWindowController, assignmentId: String?, leadWake: Bool) {
        if let assignmentId {
            boardCenter.markDeliveryFlushed(assignmentId: assignmentId)
        }
        if leadWake {
            boardCenter.setLeadWakeState(.written, wokenAt: Date())
        }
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
        onActivityChanged?()
    }
}
