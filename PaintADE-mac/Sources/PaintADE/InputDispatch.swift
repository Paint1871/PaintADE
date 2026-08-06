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
}

extension FeedbackChannel {
    func peerMessageCreated(_ message: PeerMessage) {}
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

    var label: String {
        switch self {
        case .routing: return "PRÜFE"
        case .awaitingConfirmation: return "BESTÄTIGUNG"
        case .queued: return "EINGEREIHT"
        case .delivering: return "ZUSTELLUNG"
        case .delivered: return "ANGEKOMMEN"
        case .working: return "ARBEITET"
        case .completed: return "FERTIG"
        case .failed: return "FEHLER"
        }
    }
}

struct CommandFeedbackEntry: Equatable, Identifiable {
    let id: String
    let input: String
    let source: InputSource
    var targetName: String?
    var state: CommandFeedbackState
    var detail: String
    var createdAt: Date
    var peerMessageID: String?
}

/// Ephemeral UI state only. Command text is never persisted or audited here.
final class CommandFeedbackCenter {
    private(set) var entries: [CommandFeedbackEntry] = []
    var onChanged: (([CommandFeedbackEntry]) -> Void)?

    @discardableResult
    func begin(input: String, source: InputSource) -> CommandFeedbackChannel {
        let entry = CommandFeedbackEntry(
            id: UUID().uuidString,
            input: input.trimmingCharacters(in: .whitespacesAndNewlines),
            source: source,
            targetName: nil,
            state: .routing,
            detail: "Wird verarbeitet",
            createdAt: Date(),
            peerMessageID: nil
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
        if entries[index].peerMessageID == nil {
            let lower = response.lowercased()
            if response.contains("?") || lower.contains("soll ich") || lower.contains("wirklich") || lower.contains("bestät") {
                entries[index].state = .awaitingConfirmation
            } else if lower.contains("fehl") || lower.contains("konnte nicht") || lower.contains("fehler") {
                entries[index].state = .failed
            } else {
                entries[index].state = .completed
            }
        }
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
        case .queued: return "Nachricht liegt im Peer-Posteingang"
        case .delivered: return "Agent hat die Nachricht abgeholt"
        case .processing: return "Agent verarbeitet die Nachricht"
        case .complete: return "Agent hat die Nachricht abgeschlossen"
        case .failed: return message.error ?? "Agent konnte die Nachricht nicht abschließen"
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

    func respond(_ text: String) { center?.respond(text, for: entryID) }
    func peerMessageCreated(_ message: PeerMessage) { center?.peerMessageCreated(message, for: entryID) }
}
