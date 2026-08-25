import AppKit
import Foundation

/// Where an utterance/command came from. Voice goes through STT-specific
/// pre-processing (echo guard, fragment memory, task rewrite); typed input
/// is deliberate prose and skips those.
enum InputSource: Equatable {
    case voice
    case typed
}

/// The modality seam for replies. Production speaks (the butler identity
/// applies to typed commands too); tests can inject a silent channel.
protocol FeedbackChannel: AnyObject {
    func respond(_ text: String)

    /// Peer-first equivalent for normal user-to-agent messages.
    func peerMessageCreated(_ message: PeerMessage)

    /// Explicit, session-only lifecycle feedback. Speech-only channels use
    /// the default no-op implementation; the command dock consumes it.
    func commandState(
        _ state: CommandFeedbackState,
        detail: String,
        targetName: String?
    )

    /// Extra session-only hint that peer-status updates must not overwrite.
    func annotate(_ text: String)
}

extension FeedbackChannel {
    func peerMessageCreated(_ message: PeerMessage) {}
    func commandState(
        _ state: CommandFeedbackState,
        detail: String,
        targetName: String? = nil
    ) {}
    func annotate(_ text: String) {}

    func commandRouting(_ detail: String = "Processing") {
        commandState(.routing, detail: detail, targetName: nil)
    }

    func commandAwaitingConfirmation(_ detail: String, targetName: String? = nil) {
        commandState(.awaitingConfirmation, detail: detail, targetName: targetName)
    }

    func commandComplete(_ detail: String, targetName: String? = nil) {
        commandState(.completed, detail: detail, targetName: targetName)
    }

    func commandFailed(_ detail: String, targetName: String? = nil) {
        commandState(.failed, detail: detail, targetName: targetName)
    }

    func commandCancelled(_ detail: String) {
        commandState(.cancelled, detail: detail, targetName: nil)
    }
}

// MARK: - Session-only command feedback

enum CommandFeedbackState: String, Equatable {
    case routing
    case awaitingConfirmation
    case queued
    case delivering
    case delivered
    case working
    case completed
    case failed
    case cancelled
    case expired

    var label: String {
        switch self {
        case .routing: return "CHECKING"
        case .awaitingConfirmation: return "CONFIRMATION"
        case .queued: return "QUEUED"
        case .delivering: return "DELIVERING"
        case .delivered: return "DELIVERED"
        case .working: return "WORKING"
        case .completed: return "COMPLETE"
        case .failed: return "FAILED"
        case .cancelled: return "CANCELLED"
        case .expired: return "EXPIRED"
        }
    }
}

struct CommandFeedbackEntry: Equatable, Identifiable {
    let id: String
    let input: String
    let source: InputSource
    var sourceLabel: String?
    var targetName: String?
    var state: CommandFeedbackState
    var detail: String
    var createdAt: Date
    var peerMessageID: String?
    var annotation: String?
}

/// Ephemeral UI state only. Command text is never persisted or audited here.
final class CommandFeedbackCenter {
    private(set) var entries: [CommandFeedbackEntry] = []
    var onChanged: (([CommandFeedbackEntry]) -> Void)?

    @discardableResult
    func begin(
        input: String,
        source: InputSource,
        displaySource: String? = nil
    ) -> CommandFeedbackChannel {
        let entry = CommandFeedbackEntry(
            id: UUID().uuidString,
            input: input.trimmingCharacters(in: .whitespacesAndNewlines),
            source: source,
            sourceLabel: displaySource,
            targetName: nil,
            state: .routing,
            detail: "Processing",
            createdAt: Date(),
            peerMessageID: nil,
            annotation: nil
        )
        entries.insert(entry, at: 0)
        notify()
        return CommandFeedbackChannel(center: self, entryID: entry.id)
    }

    func update(_ message: PeerMessage) {
        guard let index = entries.firstIndex(where: { $0.peerMessageID == message.id }) else { return }
        entries[index].targetName = message.targetName
        entries[index].state = Self.state(for: message.status)
        entries[index].detail = Self.detail(for: message)
        notify()
    }

    fileprivate func respond(_ text: String, for entryID: String) {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else { return }
        let response = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !response.isEmpty else { return }
        entries[index].detail = response
        notify()
    }

    fileprivate func commandState(
        _ state: CommandFeedbackState,
        detail: String,
        targetName: String?,
        for entryID: String
    ) {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else { return }
        entries[index].state = state
        entries[index].detail = detail
        if let targetName { entries[index].targetName = targetName }
        notify()
    }

    fileprivate func annotate(_ text: String, for entryID: String) {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else { return }
        let clipped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clipped.isEmpty else { return }
        entries[index].annotation = clipped
        notify()
    }

    fileprivate func peerMessageCreated(_ message: PeerMessage, for entryID: String) {
        guard let index = entries.firstIndex(where: { $0.id == entryID }) else { return }
        entries[index].peerMessageID = message.id
        entries[index].targetName = message.targetName
        entries[index].state = Self.state(for: message.status)
        entries[index].detail = Self.detail(for: message)
        notify()
    }

    private func notify() {
        if entries.count > 40 { entries.removeLast(entries.count - 40) }
        let snapshot = entries
        if Thread.isMainThread {
            onChanged?(snapshot)
        } else {
            DispatchQueue.main.async { [weak self] in self?.onChanged?(snapshot) }
        }
    }

    private static func state(for status: PeerMessageStatus) -> CommandFeedbackState {
        switch status {
        case .queued: return .queued
        case .delivered: return .delivered
        case .processing: return .working
        case .complete: return .completed
        case .failed: return .failed
        }
    }

    private static func detail(for message: PeerMessage) -> String {
        switch message.status {
        case .queued: return "Message is queued in the peer inbox"
        case .delivered: return "Agent picked up the message"
        case .processing: return "Agent is processing the message"
        case .complete: return "Agent completed the message"
        case .failed: return message.error ?? "Agent could not complete the message"
        }
    }
}

final class CommandFeedbackChannel: FeedbackChannel {
    private weak var center: CommandFeedbackCenter?
    private let entryID: String

    fileprivate init(center: CommandFeedbackCenter, entryID: String) {
        self.center = center
        self.entryID = entryID
    }

    var executionID: String { entryID }

    func respond(_ text: String) { center?.respond(text, for: entryID) }
    func peerMessageCreated(_ message: PeerMessage) { center?.peerMessageCreated(message, for: entryID) }
    func annotate(_ text: String) { center?.annotate(text, for: entryID) }
    func commandState(
        _ state: CommandFeedbackState,
        detail: String,
        targetName: String? = nil
    ) {
        center?.commandState(state, detail: detail, targetName: targetName, for: entryID)
    }
}

/// Fans feedback out to the visible dock and, for Fusion Voice, the spoken
/// channel. It deliberately has no persistence of its own.
final class CompositeFeedbackChannel: FeedbackChannel {
    private let channels: [FeedbackChannel]

    init(_ channels: [FeedbackChannel]) {
        self.channels = channels
    }

    func respond(_ text: String) {
        channels.forEach { $0.respond(text) }
    }

    func peerMessageCreated(_ message: PeerMessage) {
        channels.forEach { $0.peerMessageCreated(message) }
    }

    func annotate(_ text: String) {
        channels.forEach { $0.annotate(text) }
    }

    func commandState(
        _ state: CommandFeedbackState,
        detail: String,
        targetName: String? = nil
    ) {
        channels.forEach { $0.commandState(state, detail: detail, targetName: targetName) }
    }
}

/// Used for a confirmation answer that belongs to an existing command entry.
/// It prevents a second visual history row from being created for “Ja” or
/// “Nein”, while the original entry receives the terminal state.
final class SilentFeedbackChannel: FeedbackChannel {
    func respond(_ text: String) {}
    func peerMessageCreated(_ message: PeerMessage) {}
    func commandState(
        _ state: CommandFeedbackState,
        detail: String,
        targetName: String? = nil
    ) {}
}
