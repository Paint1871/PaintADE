import Foundation

/// File-backed lightweight board: workers, assignments, results.
///
/// **Main-thread only** in production (same as bridge handlers / WindowManager).
/// Pure logic is unit-tested without AppKit.
///
/// Disk layout under `boardsRoot` (default `PaintADEPaths.boardsDirectory`):
/// `boards/<session>/meta.json`, `workers/<name>.json`, `BOARD.md`.
final class BoardCenter {
    private let boardsRoot: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private(set) var meta: BoardMeta?
    /// SoT keyed by agentID.
    private var workersByAgentID: [String: BoardWorker] = [:]
    /// Case-insensitive name → agentID.
    private var nameIndex: [String: String] = [:]
    /// F14: last on-disk worker filename per agent (avoid full dir scan).
    private var workerFileByAgentID: [String: String] = [:]

    var sessionID: String? { meta?.sessionID }
    var revision: Int { meta?.revision ?? 0 }
    var hasActiveSession: Bool { meta != nil && meta?.archived != true }

    /// Fixed app text for delivery timeout / abandon (non-empty).
    static let deliveryFailText = "Input was not delivered in time."
    static let cancelText = "Cancelled."
    static let closedFailText = "Card closed — open task ended."
    static let maxResultTextLength = 12_000
    static let defaultStaleAfter: TimeInterval = 15 * 60

    init(boardsRoot: URL? = nil, fileManager: FileManager = .default) {
        self.boardsRoot = boardsRoot ?? PaintADEPaths.boardsDirectory
        self.fileManager = fileManager
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    // MARK: - Session lifecycle

    /// Archive any non-archived sessions under boards/ (v1: always on launch).
    func archiveActiveIfAny() {
        BridgeFilePermissions.ensureRestrictedDirectory(boardsRoot)
        let entries = (try? fileManager.contentsOfDirectory(
            at: boardsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        for dir in entries {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let metaURL = dir.appendingPathComponent("meta.json")
            guard let data = try? Data(contentsOf: metaURL),
                  var m = try? decoder.decode(BoardMeta.self, from: data),
                  !m.archived else { continue }
            m.archived = true
            m.revision += 1
            if let encoded = try? encoder.encode(m) {
                _ = BridgeFilePermissions.atomicWriteRestricted(encoded, to: metaURL)
            }
            // Optional rename for human browsing
            let stamp = Int(Date().timeIntervalSince1970)
            let archived = boardsRoot.appendingPathComponent("archived-\(m.sessionID)-\(stamp)", isDirectory: true)
            try? fileManager.moveItem(at: dir, to: archived)
        }
        // Clear in-memory if we archived the active session
        meta = nil
        workersByAgentID = [:]
        nameIndex = [:]
        workerFileByAgentID = [:]
    }

    /// Mint a new session and register live cards as idle workers.
    func ensureSession(registering live: [(name: String, agentID: String, providerID: String)]) {
        if hasActiveSession { return }
        BridgeFilePermissions.ensureRestrictedDirectory(boardsRoot)
        let sessionID = UUID().uuidString
        meta = BoardMeta.fresh(sessionID: sessionID)
        workersByAgentID = [:]
        nameIndex = [:]
        workerFileByAgentID = [:]
        ensureSessionDirs()
        persistMeta()
        writeCheatSheet()
        for card in live where BoardProviders.isBoardCapable(card.providerID) {
            try? registerWorker(name: card.name, agentID: card.agentID, providerID: card.providerID)
        }
        persistAll()
    }

    func setLead(agentID: String?, name: String?) {
        guard var m = meta, !m.archived else { return }
        m.leadAgentID = agentID
        m.leadName = name
        // Re-arm lead wake when electing (reset attempt budget).
        if agentID != nil {
            m.leadWakeState = .none
            m.leadWokenAt = nil
            m.leadWakeAttempts = 0
        }
        bump(&m)
        meta = m
        persistMeta()
        regenerateBoardMarkdown()
    }

    func setLeadWakeState(_ state: BoardLeadWakeState, wokenAt: Date? = nil) {
        guard var m = meta, !m.archived else { return }
        m.leadWakeState = state
        if state == .written {
            m.leadWokenAt = wokenAt ?? Date()
        } else if state == .none || state == .failed {
            m.leadWokenAt = nil
        }
        // queued: leave leadWokenAt nil
        bump(&m)
        meta = m
        persistMeta()
    }

    // MARK: - Workers

    func registerWorker(name: String, agentID: String, providerID: String) throws {
        guard hasActiveSession else { throw BoardError.noSession }
        guard BoardProviders.isBoardCapable(providerID) else { throw BoardError.invalidArgs }
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !agentID.isEmpty else {
            throw BoardError.invalidArgs
        }
        // Name collision against a *different* agent (insert or rename).
        if let existing = nameIndex[name.lowercased()], existing != agentID {
            throw BoardError.invalidArgs
        }
        if workersByAgentID[agentID] != nil {
            // Update name index if renamed
            var w = workersByAgentID[agentID]!
            let oldName = w.name
            w.name = name
            w.providerID = providerID
            w.closed = false
            w.updatedAt = Date()
            workersByAgentID[agentID] = w
            if oldName.lowercased() != name.lowercased() {
                nameIndex.removeValue(forKey: oldName.lowercased())
            }
            nameIndex[name.lowercased()] = agentID
            bumpRevision()
            persistWorker(w)
            regenerateBoardMarkdown()
            return
        }
        let worker = BoardWorker(
            name: name,
            agentID: agentID,
            providerID: providerID,
            state: .idle,
            assignment: nil,
            lastResult: nil,
            closed: false,
            updatedAt: Date()
        )
        workersByAgentID[agentID] = worker
        nameIndex[name.lowercased()] = agentID
        bumpRevision()
        persistWorker(worker)
        regenerateBoardMarkdown()
    }

    // MARK: - Assignment / result

    /// Commit assignment **after** delivery accepted or queued. Mints globally unique id
    /// unless `preferredId` is free (so the PTY envelope can embed the final id).
    @discardableResult
    func commitAssignment(
        agentID: String,
        text: String,
        assignedBy: String,
        delivery: BoardDeliveryMeta,
        preferredId: String? = nil
    ) throws -> BoardAssignment {
        guard hasActiveSession else { throw BoardError.noSession }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= BoardCenter.maxResultTextLength else {
            throw BoardError.invalidArgs
        }
        guard delivery.ok, delivery.channel == "pty" || delivery.channel == "pty-queued" else {
            throw BoardError.undelivered
        }
        guard var worker = workersByAgentID[agentID] else { throw BoardError.notFound }
        guard !worker.closed else { throw BoardError.closed }

        let existing = allAssignmentIDs()
        let id: String
        if let preferredId,
           preferredId.hasPrefix("t_"),
           preferredId.count >= 14,
           !existing.contains(preferredId) {
            id = preferredId
        } else {
            id = BoardFormatting.mintAssignmentID(existing: existing)
        }
        let assignment = BoardAssignment(
            id: id,
            text: trimmed,
            assignedAt: Date(),
            assignedBy: assignedBy,
            stale: false,
            delivery: delivery
        )
        // Reassign retains lastResult until a new result commits.
        worker.assignment = assignment
        worker.state = .working
        worker.updatedAt = Date()
        workersByAgentID[agentID] = worker
        bumpRevision()
        persistWorker(worker)
        regenerateBoardMarkdown()
        return assignment
    }

    func cancelAssignment(agentID: String, origin: BoardResultOrigin) throws {
        guard origin == .user || origin == .app else { throw BoardError.invalidArgs }
        guard hasActiveSession else { throw BoardError.noSession }
        guard var worker = workersByAgentID[agentID] else { throw BoardError.notFound }
        guard !worker.closed else { throw BoardError.closed }
        guard worker.state == .working, let old = worker.assignment else {
            throw BoardError.conflictIdle
        }
        worker.lastResult = BoardResult(
            assignmentId: old.id,
            status: .failed,
            text: BoardCenter.cancelText,
            at: Date(),
            origin: origin
        )
        worker.assignment = nil
        worker.state = .idle
        worker.updatedAt = Date()
        workersByAgentID[agentID] = worker
        bumpRevision()
        persistWorker(worker)
        regenerateBoardMarkdown()
    }

    /// Flush success: upgrade delivery channel from `pty-queued` → `pty`.
    func markDeliveryFlushed(assignmentId: String) {
        guard hasActiveSession else { return }
        guard var worker = findWorkerMutable(assignmentId: assignmentId),
              var assignment = worker.assignment,
              assignment.id == assignmentId else { return }
        guard assignment.delivery.channel == "pty-queued" else { return }
        assignment.delivery = BoardDeliveryMeta(ok: true, channel: "pty", at: Date())
        worker.assignment = assignment
        worker.updatedAt = Date()
        workersByAgentID[worker.agentID] = worker
        bumpRevision()
        persistWorker(worker)
        regenerateBoardMarkdown()
    }

    /// Timeout / abandon: fail assignment back to idle.
    func failDelivery(assignmentId: String, reason: String = BoardCenter.deliveryFailText) throws {
        guard hasActiveSession else { throw BoardError.noSession }
        guard var worker = findWorkerMutable(assignmentId: assignmentId) else {
            throw BoardError.conflictAssignment
        }
        guard worker.state == .working,
              let a = worker.assignment,
              a.id == assignmentId else {
            throw BoardError.conflictAssignment
        }
        let text = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? BoardCenter.deliveryFailText
            : reason
        worker.lastResult = BoardResult(
            assignmentId: assignmentId,
            status: .failed,
            text: String(text.prefix(BoardCenter.maxResultTextLength)),
            at: Date(),
            origin: .app
        )
        worker.assignment = nil
        worker.state = .idle
        worker.updatedAt = Date()
        workersByAgentID[worker.agentID] = worker
        bumpRevision()
        persistWorker(worker)
        regenerateBoardMarkdown()
    }

    @discardableResult
    func commitResult(
        agentID: String,
        assignmentId: String,
        status: BoardResultStatus,
        text: String,
        origin: BoardResultOrigin
    ) throws -> BoardResult {
        guard hasActiveSession else { throw BoardError.noSession }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= BoardCenter.maxResultTextLength else {
            throw BoardError.invalidArgs
        }
        // Lead cannot forge results (origin would be wrong path).
        if origin == .worker || origin == .user {
            // ok
        } else if origin == .app {
            // internal only — allowed
        }

        guard var worker = workersByAgentID[agentID] else { throw BoardError.notFound }
        guard !worker.closed else { throw BoardError.closed }
        guard worker.state == .working,
              let a = worker.assignment,
              a.id == assignmentId else {
            // Idle or wrong id
            if worker.state == .idle {
                throw BoardError.conflictIdle
            }
            throw BoardError.conflictAssignment
        }

        let result = BoardResult(
            assignmentId: assignmentId,
            status: status,
            text: trimmed,
            at: Date(),
            origin: origin
        )
        worker.lastResult = result
        worker.assignment = nil
        worker.state = .idle
        worker.updatedAt = Date()
        workersByAgentID[agentID] = worker
        bumpRevision()
        persistWorker(worker)
        regenerateBoardMarkdown()
        return result
    }

    // MARK: - Queries

    func findWorker(assignmentId: String) -> BoardWorker? {
        workersByAgentID.values.first { $0.assignment?.id == assignmentId }
    }

    func worker(agentID: String) -> BoardWorker? {
        workersByAgentID[agentID]
    }

    func resolveAgentID(nameOrID: String) -> String? {
        let key = nameOrID.trimmingCharacters(in: .whitespaces)
        if workersByAgentID[key] != nil { return key }
        if let id = nameIndex[key.lowercased()] { return id }
        // Unique prefix ≥ 8
        if key.count >= 8 {
            let matches = workersByAgentID.keys.filter { $0.lowercased().hasPrefix(key.lowercased()) }
            if matches.count == 1 { return matches[0] }
        }
        return nil
    }

    func collect(agentIDOrName: String) throws -> BoardWorker {
        guard hasActiveSession else { throw BoardError.noSession }
        guard let id = resolveAgentID(nameOrID: agentIDOrName),
              var w = workersByAgentID[id] else {
            throw BoardError.notFound
        }
        // Collect = lead (or self) has read lastResult — mark seen.
        if var r = w.lastResult, !r.seenByLead {
            r.seenByLead = true
            w.lastResult = r
            w.updatedAt = Date()
            workersByAgentID[id] = w
            bumpRevision()
            persistWorker(w)
            regenerateBoardMarkdown()
        }
        return workersByAgentID[id]!
    }

    /// Whether lead should prefer collect before a new assign (unread result).
    func hasUnreadResult(agentID: String) -> Bool {
        workersByAgentID[agentID]?.hasUnreadResult == true
    }

    /// Snapshot filtered by authority. Workers see only their own row.
    func snapshot(for authority: CallerAuthority) throws -> BoardSnapshot {
        guard let m = meta, !m.archived else { throw BoardError.noSession }
        let all = Array(workersByAgentID.values)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let filtered: [BoardWorker]
        switch authority {
        case .user:
            filtered = all
        case .agent(let identity):
            if identity.isOrchestrator {
                filtered = all
            } else {
                filtered = all.filter { $0.agentID == identity.agentID }
            }
        case .none:
            throw BoardError.unauthorized
        }
        return BoardSnapshot(
            sessionID: m.sessionID,
            leadName: m.leadName,
            leadAgentID: m.leadAgentID,
            revision: m.revision,
            leadWakeState: m.leadWakeState,
            workers: filtered
        )
    }

    func markClosed(agentID: String) {
        guard hasActiveSession, var worker = workersByAgentID[agentID] else { return }
        if worker.state == .working, let a = worker.assignment {
            worker.lastResult = BoardResult(
                assignmentId: a.id,
                status: .failed,
                text: BoardCenter.closedFailText,
                at: Date(),
                origin: .app
            )
            worker.assignment = nil
            worker.state = .idle
        }
        worker.closed = true
        worker.updatedAt = Date()
        workersByAgentID[agentID] = worker
        bumpRevision()
        persistWorker(worker)
        regenerateBoardMarkdown()
    }

    /// Marks assignments past `staleAfter` as stale. Returns whether any row changed (F6).
    @discardableResult
    func refreshStale(now: Date = Date(), staleAfter: TimeInterval = BoardCenter.defaultStaleAfter) -> Bool {
        guard hasActiveSession else { return false }
        var changed = false
        for (id, var w) in workersByAgentID {
            guard w.state == .working, var a = w.assignment, !a.stale else { continue }
            if now.timeIntervalSince(a.assignedAt) >= staleAfter {
                a.stale = true
                w.assignment = a
                w.updatedAt = now
                workersByAgentID[id] = w
                changed = true
                persistWorker(w)
            }
        }
        if changed {
            bumpRevision()
            regenerateBoardMarkdown()
        }
        return changed
    }

    func renderBoardMarkdown() -> String {
        guard let m = meta else { return "# Board\n\n(no session)\n" }
        return BoardFormatting.renderBoardMarkdown(
            meta: m,
            workers: Array(workersByAgentID.values)
        )
    }

    /// ACL: may this authority call result for this worker?
    func authorizeResult(
        authority: CallerAuthority,
        workerAgentID: String
    ) throws -> BoardResultOrigin {
        switch authority {
        case .none:
            throw BoardError.unauthorized
        case .user:
            return .user
        case .agent(let identity):
            if identity.isOrchestrator {
                throw BoardError.unauthorized
            }
            guard identity.agentID == workerAgentID else {
                throw BoardError.unauthorized
            }
            return .worker
        }
    }

    // MARK: - Private

    func allAssignmentIDsPublic() -> Set<String> { allAssignmentIDs() }

    private func allAssignmentIDs() -> Set<String> {
        var ids = Set<String>()
        for w in workersByAgentID.values {
            if let a = w.assignment { ids.insert(a.id) }
            if let r = w.lastResult { ids.insert(r.assignmentId) }
        }
        return ids
    }

    func incrementLeadWakeAttempts() {
        guard var m = meta, !m.archived else { return }
        m.leadWakeAttempts = min(m.leadWakeAttempts + 1, BoardLeadWakePolicy.maxAttempts)
        bump(&m)
        meta = m
        persistMeta()
    }

    /// Session cheat sheet for agents (`cat` after spawn).
    func writeCheatSheet() {
        guard let dir = sessionDir() else { return }
        let text = """
        # PaintADE Board compatibility — Cheat Sheet

        Board is compatibility-only. The current product path is direct peer
        messaging: paintade peer_spawn, peer_send, peer_inbox.

        Lead:
          paintade spawn <provider> <name>
          paintade assign <name> "<task>"
          paintade collect <name>
          paintade board
          paintade assign <name> --cancel

        Worker:
          paintade result done|blocked|failed <assignmentId> "<text>"

        Providers: claude, codex, gemini, opencode, qwen, grok
        """
        guard let data = text.data(using: .utf8) else { return }
        _ = BridgeFilePermissions.atomicWriteRestricted(data, to: dir.appendingPathComponent("CHEAT.md"))
    }

    private func findWorkerMutable(assignmentId: String) -> BoardWorker? {
        workersByAgentID.values.first { $0.assignment?.id == assignmentId }
    }

    private func bump(_ m: inout BoardMeta) {
        m.revision += 1
    }

    private func bumpRevision() {
        guard var m = meta else { return }
        m.revision += 1
        meta = m
        persistMeta()
    }

    private func sessionDir() -> URL? {
        guard let id = meta?.sessionID else { return nil }
        return boardsRoot.appendingPathComponent(id, isDirectory: true)
    }

    private func ensureSessionDirs() {
        guard let dir = sessionDir() else { return }
        BridgeFilePermissions.ensureRestrictedDirectory(boardsRoot)
        BridgeFilePermissions.ensureRestrictedDirectory(dir)
        BridgeFilePermissions.ensureRestrictedDirectory(dir.appendingPathComponent("workers", isDirectory: true))
    }

    private func persistMeta() {
        guard let m = meta, let dir = sessionDir() else { return }
        ensureSessionDirs()
        let url = dir.appendingPathComponent("meta.json")
        guard let data = try? encoder.encode(m) else { return }
        _ = BridgeFilePermissions.atomicWriteRestricted(data, to: url)
    }

    private func persistWorker(_ worker: BoardWorker) {
        guard let dir = sessionDir() else { return }
        ensureSessionDirs()
        let workersDir = dir.appendingPathComponent("workers", isDirectory: true)
        let file = BoardFormatting.workerFileName(name: worker.name, agentID: worker.agentID)
        let url = workersDir.appendingPathComponent(file)
        // F14: only remove previous file for this agentID (no full decode scan).
        if let oldName = workerFileByAgentID[worker.agentID], oldName != file {
            try? fileManager.removeItem(at: workersDir.appendingPathComponent(oldName))
        }
        workerFileByAgentID[worker.agentID] = file
        guard let data = try? encoder.encode(worker) else { return }
        _ = BridgeFilePermissions.atomicWriteRestricted(data, to: url)
    }

    private func regenerateBoardMarkdown() {
        guard let dir = sessionDir(), meta != nil else { return }
        let md = renderBoardMarkdown()
        guard let data = md.data(using: .utf8) else { return }
        let url = dir.appendingPathComponent("BOARD.md")
        _ = BridgeFilePermissions.atomicWriteRestricted(data, to: url)
    }

    private func persistAll() {
        persistMeta()
        for w in workersByAgentID.values {
            persistWorker(w)
        }
        regenerateBoardMarkdown()
    }
}
