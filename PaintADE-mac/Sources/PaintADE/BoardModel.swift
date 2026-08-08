import Foundation

// MARK: - Board enums

enum BoardError: Error, Equatable {
    case notFound
    case unauthorized
    case conflictIdle
    case conflictAssignment
    case closed
    case invalidArgs
    case undelivered
    /// Provider CLI missing on an open card (loud, specific — not generic undelivered).
    case cliMissing(providerLabel: String)
    case gatePending
    case noSession
    /// Agent lead tried to supersede while worker still working.
    case workingMustCancel

    /// Human-readable product messages for the compatibility board path.
    var message: String {
        switch self {
        case .notFound: return "Worker is not on the board."
        case .unauthorized: return "Permission denied."
        case .conflictIdle: return "No open board task — nothing to report."
        case .conflictAssignment: return "Assignment is stale or unknown — check `paintade board`."
        case .closed: return "Card is closed — result can no longer be accepted."
        case .invalidArgs: return "Invalid arguments."
        case .undelivered: return "Task could not be delivered."
        case .cliMissing(let label):
            return "The \(label) CLI is missing. Task not sent."
        case .gatePending: return "Security confirmation is still pending."
        case .noSession: return "No active board — spawn a worker or choose a lead first."
        case .workingMustCancel:
            return "Worker is still working — collect first, then assign, or use assign --cancel."
        }
    }
}

enum BoardResultStatus: String, Codable, Equatable {
    case done
    case blocked
    case failed
}

enum BoardResultOrigin: String, Codable, Equatable {
    case worker
    case user
    case app
}

enum BoardWorkerState: String, Codable, Equatable {
    case idle
    case working
}

enum BoardLeadWakeState: String, Codable, Equatable {
    case none
    case queued
    case written
    case failed
}

/// Board is retained as a compatibility surface, not as the peer product
/// path. Keeping the copy and wake budget here gives CLI, Voice and tests one
/// unambiguous description of that boundary.
enum BoardCompatibility {
    static let leadWakeAttemptCap = 3

    static let leadVoiceRefusal =
        "Peer mode has no lead. Board is compatibility-only; send a direct peer message instead."
    static let collectVoiceRefusal =
        "Board collect is compatibility-only. Use the peer inbox for current messages."
    static let statusVoiceRefusal =
        "Board status is compatibility-only. Use direct peer messages for the current workspace."
    static let resultVoiceRefusal =
        "Board results are compatibility-only. Use a direct peer message for the current workflow."
}

enum BoardLeadWakePolicy {
    static let maxAttempts = BoardCompatibility.leadWakeAttemptCap

    static func canAttempt(meta: BoardMeta?) -> Bool {
        guard let meta, !meta.archived else { return false }
        guard meta.leadWakeState != .written, meta.leadWakeState != .queued else { return false }
        return meta.leadWakeAttempts < maxAttempts
    }

    static func isCapped(meta: BoardMeta?) -> Bool {
        guard let meta, !meta.archived else { return false }
        return meta.leadWakeAttempts >= maxAttempts
    }
}

// MARK: - Board records

struct BoardDeliveryMeta: Codable, Equatable {
    var ok: Bool
    /// `pty` | `pty-queued` only.
    var channel: String
    var at: Date

    static func pty(at date: Date = Date()) -> BoardDeliveryMeta {
        BoardDeliveryMeta(ok: true, channel: "pty", at: date)
    }

    static func ptyQueued(at date: Date = Date()) -> BoardDeliveryMeta {
        BoardDeliveryMeta(ok: true, channel: "pty-queued", at: date)
    }
}

struct BoardAssignment: Codable, Equatable {
    let id: String
    var text: String
    var assignedAt: Date
    var assignedBy: String
    var stale: Bool
    var delivery: BoardDeliveryMeta
}

struct BoardResult: Codable, Equatable {
    let assignmentId: String
    var status: BoardResultStatus
    var text: String
    var at: Date
    var origin: BoardResultOrigin
    /// Lead called collect after this result (or user marked seen).
    var seenByLead: Bool

    init(
        assignmentId: String,
        status: BoardResultStatus,
        text: String,
        at: Date,
        origin: BoardResultOrigin,
        seenByLead: Bool = false
    ) {
        self.assignmentId = assignmentId
        self.status = status
        self.text = text
        self.at = at
        self.origin = origin
        self.seenByLead = seenByLead
    }

    enum CodingKeys: String, CodingKey {
        case assignmentId, status, text, at, origin, seenByLead
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        assignmentId = try c.decode(String.self, forKey: .assignmentId)
        status = try c.decode(BoardResultStatus.self, forKey: .status)
        text = try c.decode(String.self, forKey: .text)
        at = try c.decode(Date.self, forKey: .at)
        origin = try c.decode(BoardResultOrigin.self, forKey: .origin)
        seenByLead = try c.decodeIfPresent(Bool.self, forKey: .seenByLead) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(assignmentId, forKey: .assignmentId)
        try c.encode(status, forKey: .status)
        try c.encode(text, forKey: .text)
        try c.encode(at, forKey: .at)
        try c.encode(origin, forKey: .origin)
        try c.encode(seenByLead, forKey: .seenByLead)
    }
}

struct BoardWorker: Codable, Equatable {
    var name: String
    var agentID: String
    var providerID: String
    var state: BoardWorkerState
    var assignment: BoardAssignment?
    var lastResult: BoardResult?
    var closed: Bool
    var updatedAt: Date

    /// Top-level convenience for collect/board JSON.
    var isStale: Bool { assignment?.stale == true }
    var hasUnreadResult: Bool {
        guard let r = lastResult, state == .idle else { return false }
        return !r.seenByLead
    }
}

struct BoardMeta: Codable, Equatable {
    var sessionID: String
    var createdAt: Date
    var leadAgentID: String?
    var leadName: String?
    var revision: Int
    var archived: Bool
    var leadWakeState: BoardLeadWakeState
    var leadWokenAt: Date?
    /// F9: lead-wake delivery attempts this session (cap 3).
    var leadWakeAttempts: Int

    static func fresh(sessionID: String = UUID().uuidString, at date: Date = Date()) -> BoardMeta {
        BoardMeta(
            sessionID: sessionID,
            createdAt: date,
            leadAgentID: nil,
            leadName: nil,
            revision: 0,
            archived: false,
            leadWakeState: .none,
            leadWokenAt: nil,
            leadWakeAttempts: 0
        )
    }

    /// Backward-compatible decode when older meta.json lacks leadWakeAttempts.
    enum CodingKeys: String, CodingKey {
        case sessionID, createdAt, leadAgentID, leadName, revision, archived
        case leadWakeState, leadWokenAt, leadWakeAttempts
    }

    init(
        sessionID: String,
        createdAt: Date,
        leadAgentID: String?,
        leadName: String?,
        revision: Int,
        archived: Bool,
        leadWakeState: BoardLeadWakeState,
        leadWokenAt: Date?,
        leadWakeAttempts: Int = 0
    ) {
        self.sessionID = sessionID
        self.createdAt = createdAt
        self.leadAgentID = leadAgentID
        self.leadName = leadName
        self.revision = revision
        self.archived = archived
        self.leadWakeState = leadWakeState
        self.leadWokenAt = leadWokenAt
        self.leadWakeAttempts = leadWakeAttempts
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        leadAgentID = try c.decodeIfPresent(String.self, forKey: .leadAgentID)
        leadName = try c.decodeIfPresent(String.self, forKey: .leadName)
        revision = try c.decode(Int.self, forKey: .revision)
        archived = try c.decode(Bool.self, forKey: .archived)
        leadWakeState = try c.decodeIfPresent(BoardLeadWakeState.self, forKey: .leadWakeState) ?? .none
        leadWokenAt = try c.decodeIfPresent(Date.self, forKey: .leadWokenAt)
        leadWakeAttempts = try c.decodeIfPresent(Int.self, forKey: .leadWakeAttempts) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(leadAgentID, forKey: .leadAgentID)
        try c.encodeIfPresent(leadName, forKey: .leadName)
        try c.encode(revision, forKey: .revision)
        try c.encode(archived, forKey: .archived)
        try c.encode(leadWakeState, forKey: .leadWakeState)
        try c.encodeIfPresent(leadWokenAt, forKey: .leadWokenAt)
        try c.encode(leadWakeAttempts, forKey: .leadWakeAttempts)
    }
}

struct BoardSnapshot: Equatable {
    var sessionID: String
    var leadName: String?
    var leadAgentID: String?
    var revision: Int
    var leadWakeState: BoardLeadWakeState
    var workers: [BoardWorker]
}

// MARK: - Providers

enum BoardProviders {
    /// Separate from the peer MCP provider matrix; Board remains an explicit
    /// compatibility surface for assignment/result workflows.
    static let boardSpawnProviderIDs: [String] =
        ["claude", "codex", "gemini", "opencode", "qwen", "grok"]

    static func isBoardCapable(_ providerID: String) -> Bool {
        boardSpawnProviderIDs.contains(providerID)
    }
}

// MARK: - Envelope / markdown helpers (pure)

enum BoardFormatting {
    static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Sanitize display name for worker JSON filenames.
    static func sanitizedFileName(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let raw = String(mapped)
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return trimmed.isEmpty ? "worker" : String(trimmed.prefix(64))
    }

    /// Filename includes agentID prefix so "Rocky 2" and "Rocky_2" cannot collide.
    static func workerFileName(name: String, agentID: String) -> String {
        let base = sanitizedFileName(name)
        let hex = agentID.replacingOccurrences(of: "-", with: "").lowercased()
        let suffix = String(hex.prefix(8))
        return "\(base)_\(suffix).json"
    }

    static func mintAssignmentID(existing: Set<String> = []) -> String {
        var id: String
        repeat {
            let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            id = "t_" + String(hex.prefix(12))
        } while existing.contains(id)
        return id
    }

    /// Product labels for board result status (voice / UI speech).
    static func statusLabel(_ status: BoardResultStatus) -> String {
        switch status {
        case .done: return "complete"
        case .blocked: return "blocked"
        case .failed: return "failed"
        }
    }

    /// Compact envelope for interactive TUIs (Codex/Claude): one submit with
    /// `\r`. Multi-paragraph paste often sits unsent in the composer.
    /// User override paths stay first-class for non-MCP workers (Happy Path P0.1).
    static func assignmentEnvelope(assignmentId: String, taskText: String) -> String {
        let task = taskText
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        [PaintADE \(assignmentId)] TASK: \(task) — REPORT exactly: paintade result done \(assignmentId) "<summary>" (or blocked/failed). Card: Done / Voice "Name is done: …". Free text without a result command is invisible to collect.
        """
    }

    /// Reminder-only envelope (re-ping while still working).
    static func resultReminderEnvelope(assignmentId: String) -> String {
        """
        [PaintADE reminder \(assignmentId)]
        Still open — report with:
          paintade result done \(assignmentId) "<summary>"
        """
    }

    /// Short Board-lead contract for interactive TUIs (one submit). Long
    /// manuals clutter the composer and are not part of Peer messaging.
    static let leadWakePrompt =
        "[PaintADE Board compatibility lead] Use only real worker results — never invent them. " +
        "Loop: paintade spawn <provider> <name> → paintade assign <name> \"<task>\" → " +
        "paintade collect <name> (before assigning again) → paintade board. " +
        "Cancel: paintade assign <name> --cancel. " +
        "Worker: paintade result done|blocked|failed <assignmentId> \"<text>\". " +
        "Providers: claude, codex, gemini, opencode, qwen, grok."

    static func renderBoardMarkdown(meta: BoardMeta, workers: [BoardWorker]) -> String {
        let lead = meta.leadName ?? "—"
        var lines: [String] = [
            "# Board compatibility  (session \(meta.sessionID.prefix(8))… · lead \(lead))",
            "",
            "| Worker | Provider | State | Assignment | Last result |",
            "| --- | --- | --- | --- | --- |",
        ]
        for w in workers.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
            let assign: String
            if let a = w.assignment {
                let clip = a.text.count > 40 ? String(a.text.prefix(40)) + "…" : a.text
                assign = clip.replacingOccurrences(of: "|", with: "/")
            } else {
                assign = "—"
            }
            let result: String
            if let r = w.lastResult {
                let clip = r.text.count > 40 ? String(r.text.prefix(40)) + "…" : r.text
                result = "\(r.status.rawValue): \(clip)".replacingOccurrences(of: "|", with: "/")
            } else {
                result = "—"
            }
            let state = w.closed ? "closed/\(w.state.rawValue)" : w.state.rawValue
            lines.append("| \(w.name) | \(w.providerID) | \(state) | \(assign) | \(result) |")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Collect/board worker JSON object (design schema).
    static func workerDataDict(_ w: BoardWorker) -> [String: Any] {
        var d: [String: Any] = [
            "name": w.name,
            "agentID": w.agentID,
            "providerID": w.providerID,
            "state": w.state.rawValue,
            "closed": w.closed,
            "stale": w.isStale,
        ]
        d["hasUnreadResult"] = w.hasUnreadResult
        if let a = w.assignment {
            d["assignment"] = [
                "id": a.id,
                "text": a.text,
                "assignedAt": isoFormatter.string(from: a.assignedAt),
                "assignedBy": a.assignedBy,
                "stale": a.stale,
                "delivery": [
                    "ok": a.delivery.ok,
                    "channel": a.delivery.channel,
                    "at": isoFormatter.string(from: a.delivery.at),
                ],
            ] as [String: Any]
        } else {
            d["assignment"] = NSNull()
        }
        if let r = w.lastResult {
            d["lastResult"] = [
                "assignmentId": r.assignmentId,
                "status": r.status.rawValue,
                "text": r.text,
                "at": isoFormatter.string(from: r.at),
                "origin": r.origin.rawValue,
                "seenByLead": r.seenByLead,
            ] as [String: Any]
        } else {
            d["lastResult"] = NSNull()
        }
        return d
    }
}
