import Foundation

/// Failure categories that can be explained directly on an agent card.
/// These are UI-facing facts; the durable peer protocol keeps its own status
/// machine and never uses these values as an authorization decision.
enum AgentFailureKind: String, CaseIterable, Equatable {
    case cliMissing = "cli-missing"
    case workspaceUnavailable = "workspace-unavailable"
    case launchTimeout = "launch-timeout"
    case processExited = "process-exited"
    case peerChannelUnavailable = "peer-channel-unavailable"
    case persistence = "persistence"
    case unknown = "unknown"

    var shortLabel: String {
        switch self {
        case .cliMissing: return "CLI missing"
        case .workspaceUnavailable: return "Workspace unavailable"
        case .launchTimeout: return "Provider startup not confirmed"
        case .processExited: return "Provider exited"
        case .peerChannelUnavailable: return "Peer channel unavailable"
        case .persistence: return "Persistence error"
        case .unknown: return "Unknown error"
        }
    }

    var defaultReason: String {
        switch self {
        case .cliMissing:
            return "The provider CLI is not installed or is not on PATH."
        case .workspaceUnavailable:
            return "The associated workspace is unavailable."
        case .launchTimeout:
            return "The provider did not confirm an interactive startup."
        case .processExited:
            return "The provider process exited unexpectedly."
        case .peerChannelUnavailable:
            return "Peer tasks cannot be delivered through this agent."
        case .persistence:
            return "The state could not be stored safely."
        case .unknown:
            return "The agent could not be started safely."
        }
    }
}

/// User-facing projection of the durable peer message status. The protocol
/// calls the first state `queued`; cards call it `CREATED`, because the user
/// needs to understand that the task exists but is not at the provider yet.
enum AgentTaskState: String, CaseIterable, Equatable {
    case created
    case delivered
    case processing
    case complete
    case failed

    init(_ status: PeerMessageStatus) {
        switch status {
        case .queued: self = .created
        case .delivered: self = .delivered
        case .processing: self = .processing
        case .complete: self = .complete
        case .failed: self = .failed
        }
    }

    var label: String {
        switch self {
        case .created: return "CREATED"
        case .delivered: return "DELIVERED"
        case .processing: return "IN PROGRESS"
        case .complete: return "COMPLETE"
        case .failed: return "FAILED"
        }
    }
}

struct AgentTaskStatus: Equatable {
    let messageID: String
    let state: AgentTaskState
    let preview: String?
    let error: String?
    let updatedAt: Date

    init(message: PeerMessage) {
        messageID = message.id
        state = AgentTaskState(message.status)
        preview = Self.preview(message.body)
        error = message.error
        updatedAt = message.completedAt ?? message.inboxReadAt ?? message.deliveredAt ?? message.createdAt
    }

    var detail: String {
        let base: String
        switch state {
        case .created:
            base = error ?? "Waiting for delivery"
        case .delivered:
            base = "Agent picked up the task"
        case .processing:
            base = "Agent is processing the task"
        case .complete:
            base = "Agent completed the task"
        case .failed:
            base = error ?? "Agent could not complete the task"
        }
        guard let preview, !preview.isEmpty, state != .failed else { return base }
        return "\(base) · \(preview)"
    }

    private static func preview(_ body: String) -> String? {
        let singleLine = body
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return nil }
        return singleLine.count > 72 ? String(singleLine.prefix(71)) + "…" : singleLine
    }
}

enum AgentCardStatusTone: Equatable {
    case starting
    case ready
    case queued
    case delivered
    case processing
    case complete
    case warning
    case failed
}

struct AgentCardStatusLine: Equatable {
    let title: String
    let detail: String
    let symbol: String
    let tone: AgentCardStatusTone
}

/// One immutable snapshot consumed by cards, the activity overview and the
/// focus rail. It keeps runtime readiness and peer-work state visible without
/// pretending that terminal output is a delivery receipt.
struct AgentCardStatus: Equatable {
    let launchState: AgentLaunchState
    let launchFailureKind: AgentFailureKind?
    let launchFailureReason: String?
    let capability: ProviderDelivery.Capability
    let capabilityFailureReason: String?
    let task: AgentTaskStatus?
    let queuedTaskCount: Int

    var primary: AgentCardStatusLine {
        if let launchFailureKind, launchState == .failed {
            return AgentCardStatusLine(
                title: "AGENT · ERROR",
                detail: launchFailureReason ?? launchFailureKind.defaultReason,
                symbol: "exclamationmark.triangle.fill",
                tone: .failed
            )
        }
        if launchState == .failed {
            return AgentCardStatusLine(
                title: "AGENT · ERROR",
                detail: launchFailureReason ?? AgentFailureKind.unknown.defaultReason,
                symbol: "exclamationmark.triangle.fill",
                tone: .failed
            )
        }
        if capability == .unavailable {
            return AgentCardStatusLine(
                title: "PEER CHANNEL · ERROR",
                detail: capabilityFailureReason ?? AgentFailureKind.peerChannelUnavailable.defaultReason,
                symbol: "exclamationmark.triangle.fill",
                tone: .failed
            )
        }
        if let task {
            let hasDeliveryError = task.error != nil && task.state == .created
            let tone: AgentCardStatusTone
            if hasDeliveryError {
                tone = .failed
            } else {
                tone = switch task.state {
                case .created: .queued
                case .delivered: .delivered
                case .processing: .processing
                case .complete: .complete
                case .failed: .failed
                }
            }
            let queueSuffix = queuedTaskCount > 1 ? " · +\(queuedTaskCount - 1) more" : ""
            return AgentCardStatusLine(
                title: hasDeliveryError ? "TASK · ERROR" : "TASK · \(task.state.label)",
                detail: task.detail + queueSuffix,
                symbol: hasDeliveryError ? "exclamationmark.triangle.fill" : Self.symbol(for: task.state),
                tone: tone
            )
        }
        switch launchState {
        case .created:
            return AgentCardStatusLine(
                title: "AGENT · STARTING",
                detail: "Preparing provider",
                symbol: "arrow.clockwise",
                tone: .starting
            )
        case .ready:
            return AgentCardStatusLine(
                title: "AGENT · READY",
                detail: "Waiting for a task",
                symbol: "checkmark.circle",
                tone: .ready
            )
        case .failed:
            return AgentCardStatusLine(
                title: "AGENT · ERROR",
                detail: AgentFailureKind.unknown.defaultReason,
                symbol: "exclamationmark.triangle.fill",
                tone: .failed
            )
        }
    }

    private static func symbol(for state: AgentTaskState) -> String {
        switch state {
        case .created: return "plus.circle"
        case .delivered: return "checkmark.circle"
        case .processing: return "gearshape.2"
        case .complete: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }
}
