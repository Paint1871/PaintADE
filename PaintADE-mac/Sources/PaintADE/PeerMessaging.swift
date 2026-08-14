import Foundation

/// Durable peer-to-peer communication primitives.
///
/// This is deliberately independent from the legacy board. A message is an
/// addressable conversation fact, not a task assignment that needs a lead to
/// collect it. The app remains the control plane; every authenticated agent
/// gets the same message and memory surface.
enum PeerMessageStatus: String, CaseIterable, Equatable {
    case queued
    case delivered
    case processing
    case complete
    case failed

    var isTerminal: Bool {
        self == .complete || self == .failed
    }

    /// Peer messages are durable facts. Once a receiver has completed or
    /// failed one, a later retry must create a new message instead of
    /// reopening the old fact. Repeating the current state stays idempotent.
    static func allowsTransition(from: Self, to: Self) -> Bool {
        PeerMessageStatusMachine.allowsTransition(from: from, to: to)
    }
}

/// Pure status rules shared by SQLite CAS updates and the AppKit delivery
/// callbacks. Keeping the wake/inbox ordering here makes late-callback
/// regressions testable without constructing a WindowManager.
enum PeerMessageStatusMachine {
    static let wakeFailureMessage = "Peer wake-up could not be delivered."

    static func allowsTransition(from: PeerMessageStatus, to: PeerMessageStatus) -> Bool {
        guard from != to else { return true }
        switch from {
        case .queued:
            // Inbox reads own the queued → delivered transition.
            return false
        case .delivered:
            return to == .processing || to == .complete || to == .failed
        case .processing:
            return to == .complete || to == .failed
        case .complete, .failed:
            return false
        }
    }

    /// A failed PTY write may only annotate a still-queued, still-unread
    /// message. Once the inbox cursor moved, the callback is stale.
    static func canApplyWakeFailure(to message: PeerMessage) -> Bool {
        message.status == .queued && message.inboxReadAt == nil
    }

    /// User/Voice typed the task into the terminal. That write is delivery;
    /// mark the row read so the agent is not asked to pull the same text.
    static func afterUserDirectDelivery(_ message: PeerMessage, at date: Date) -> PeerMessage? {
        guard message.senderAgentID == nil,
              message.status == .queued,
              message.inboxReadAt == nil else { return nil }
        var updated = message
        updated.status = .delivered
        updated.deliveredAt = date
        updated.inboxReadAt = date
        updated.error = nil
        return updated
    }

    /// Computes the durable result of an inbox pull. A legacy/in-flight
    /// message that is already processing is marked read without regressing it
    /// to delivered; a queued message advances exactly once.
    static func afterInboxPull(_ message: PeerMessage, at date: Date) -> PeerMessage? {
        guard !message.status.isTerminal, message.inboxReadAt == nil else { return nil }
        var updated = message
        updated.inboxReadAt = date
        updated.error = nil
        if updated.status == .queued {
            updated.status = .delivered
            updated.deliveredAt = updated.deliveredAt ?? date
        }
        return updated
    }
}

struct PeerMessage: Equatable {
    let id: String
    let senderAgentID: String?
    let senderName: String
    let targetAgentID: String
    let targetName: String
    let body: String
    let conversationID: String?
    let replyToID: String?
    var status: PeerMessageStatus
    let createdAt: Date
    var deliveredAt: Date?
    var inboxReadAt: Date?
    var completedAt: Date?
    var error: String?
}

enum PeerMemoryScope: String, CaseIterable, Equatable {
    case shared
    case thread
    case agent
}

struct PeerMemoryEntry: Equatable {
    let id: String
    let scope: PeerMemoryScope
    let scopeID: String
    let key: String
    let value: String
    let authorAgentID: String?
    let authorName: String
    let createdAt: Date
    let updatedAt: Date
}

enum PeerMessagingError: Error, Equatable {
    case unauthorized
    case invalidArgs(String)
    case notFound
    case conflict(String)
    case persistence
}

/// Maps store outcomes onto the peer API surface. Callers share this so a
/// transient SQLite failure cannot be reported as a missing message, and a
/// concurrent CAS miss cannot be reported as persistence loss.
enum PeerMessagingStoreOutcome {
    /// `loadPeerMessage` returned nil: distinguish absence from a failed query.
    static func loadMiss(storeOperational: Bool) -> PeerMessagingError {
        storeOperational ? .notFound : .persistence
    }

    /// `updatePeerMessage` returned false after a CAS or write attempt.
    /// When the row still exists at the requested status the complete is
    /// treated as idempotent; a different status is a conflict; a vanished
    /// or broken store is persistence/notFound.
    static func updateMiss(
        storeOperational: Bool,
        current: PeerMessage?,
        requestedStatus: PeerMessageStatus
    ) -> Result<PeerMessage, PeerMessagingError> {
        guard storeOperational else { return .failure(.persistence) }
        guard let current else { return .failure(.notFound) }
        if current.status == requestedStatus {
            return .success(current)
        }
        return .failure(.conflict(
            "Peer message status changed concurrently (now \(current.status.rawValue); wanted \(requestedStatus.rawValue))."
        ))
    }
}

/// Pure policy for peer wake force-send. The permit path is always preferred;
/// force only runs when the provider looks idle at a prompt, never during a
/// silent thinking stretch that merely aged past the busy window.
enum PeerWakeForcePolicy {
    static func shouldForceWake(
        hasProviderLaunched: Bool,
        isReadyForInput: Bool,
        activity: AgentActivity
    ) -> Bool {
        guard hasProviderLaunched, activity != .busy else { return false }
        // Ready flag = launch path already saw a prompt. Waiting = recorder
        // still sees a prompt-like last line. Idle silence alone is not enough
        // (long model thinking often looks idle after 5s without output).
        return isReadyForInput || activity == .waiting
    }

    /// Board envelopes are still more aggressive (compatibility strip), but
    /// never force into a card that is actively emitting output.
    static func shouldForceBoard(
        hasProviderLaunched: Bool,
        isReadyForInput: Bool,
        activity: AgentActivity
    ) -> Bool {
        guard activity != .busy else { return false }
        return isReadyForInput || hasProviderLaunched
    }
}

enum PeerMessaging {
    static let maxMessageLength = 12_000
    static let maxMemoryValueLength = 20_000
    static let maxKeyLength = 160
    static let maxConversationIDLength = 160
    /// Inbox reads are intentionally small and one-shot. History is addressed
    /// through `paintade_get_message`, not by replaying the whole mailbox.
    static let defaultInboxLimit = 20
    static let maxInboxLimit = 50

    /// Agent-to-agent only. User/Voice type the real task body into the PTY.
    static let inboxWakeup = "PaintADE: New peer message in the inbox. Use paintade_inbox or paintade peer_inbox and reply directly."

    enum TerminalDelivery: Equatable {
        case directBody
        case inboxWake
    }

    static func terminalDelivery(userOriginated: Bool) -> TerminalDelivery {
        userOriginated ? .directBody : .inboxWake
    }

    /// An agent may message another open peer. Sending to itself is not work
    /// and just burns a turn. User/Voice addressing an open card is never self-send.
    static func isSelfSend(
        senderAgentID: String?,
        senderName: String,
        targetID: String,
        targetName: String
    ) -> Bool {
        guard let senderAgentID, !senderAgentID.isEmpty else { return false }
        if senderAgentID.caseInsensitiveCompare(targetID) == .orderedSame { return true }
        return senderName.caseInsensitiveCompare(targetName) == .orderedSame
    }

    static func terminalText(for message: PeerMessage, delivery: TerminalDelivery) -> String {
        switch delivery {
        case .directBody: return message.body
        case .inboxWake: return inboxWakeup
        }
    }

    /// Select the non-consuming, user-facing Realtime snapshot. The voice
    /// surface is not an agent inbox and must not replay history or surface a
    /// message addressed to an agent card that no longer exists. Agent-side
    /// `paintade_inbox` keeps its own read cursor and uses the exact target
    /// identity; this helper applies the same current-peer boundary without
    /// marking anything read on the user's behalf.
    static func currentVoiceInbox(
        from messages: [PeerMessage],
        activeAgentIDs: Set<String>,
        limit: Int = defaultInboxLimit
    ) -> [PeerMessage] {
        guard limit > 0, !activeAgentIDs.isEmpty else { return [] }
        return messages
            .filter {
                activeAgentIDs.contains($0.targetAgentID)
                    && $0.inboxReadAt == nil
                    && !$0.status.isTerminal
            }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }
            .prefix(min(limit, maxInboxLimit))
            .map { $0 }
    }

    static func clean(_ value: String?, max: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= max else { return nil }
        return trimmed
    }

    static func messageData(
        _ message: PeerMessage,
        includeBody: Bool = true,
        fullBody: Bool = true
    ) -> [String: Any] {
        var data: [String: Any] = [
            "id": message.id,
            "sender": message.senderName,
            "target": message.targetName,
            "status": message.status.rawValue,
            "createdAt": message.createdAt.timeIntervalSince1970,
        ]
        if includeBody {
            data["body"] = fullBody || message.body.count <= 400
                ? message.body
                : String(message.body.prefix(400)) + " …"
        }
        if let senderAgentID = message.senderAgentID { data["senderAgentID"] = senderAgentID }
        data["targetAgentID"] = message.targetAgentID
        if let conversationID = message.conversationID { data["conversationID"] = conversationID }
        if let replyToID = message.replyToID { data["replyToID"] = replyToID }
        if let deliveredAt = message.deliveredAt { data["deliveredAt"] = deliveredAt.timeIntervalSince1970 }
        if let inboxReadAt = message.inboxReadAt { data["inboxReadAt"] = inboxReadAt.timeIntervalSince1970 }
        if let completedAt = message.completedAt { data["completedAt"] = completedAt.timeIntervalSince1970 }
        if let error = message.error { data["error"] = error }
        return data
    }

    /// Voice/Realtime must not receive the durable body. History stays behind
    /// an explicit `paintade_get_message` on the agent/MCP path.
    static func voiceMessageMetadata(_ message: PeerMessage) -> [String: Any] {
        messageData(message, includeBody: false)
    }

    /// Official PaintADE bootstrap text is not user work. If Voice or a
    /// provider echoes the wake-up / MCP initialize block as a first task,
    /// the new card must stay idle.
    static func shouldDropInventedStartupTask(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lowered = trimmed.lowercased()
        if lowered.contains(inboxWakeup.lowercased()) { return true }
        if lowered.contains("use paintade_inbox or paintade peer_inbox") { return true }
        if lowered.contains("paintade peer workspace") { return true }
        if lowered.contains("opening this card is not a task") { return true }
        return false
    }

    static func memoryData(_ entry: PeerMemoryEntry, fullValue: Bool = true) -> [String: Any] {
        var data: [String: Any] = [
            "id": entry.id,
            "scope": entry.scope.rawValue,
            "scopeID": entry.scopeID,
            "key": entry.key,
            "value": fullValue || entry.value.count <= 500
                ? entry.value
                : String(entry.value.prefix(500)) + " …",
            "author": entry.authorName,
            "createdAt": entry.createdAt.timeIntervalSince1970,
            "updatedAt": entry.updatedAt.timeIntervalSince1970,
        ]
        if let authorAgentID = entry.authorAgentID { data["authorAgentID"] = authorAgentID }
        return data
    }
}
