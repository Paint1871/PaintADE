import Foundation
import XCTest
@testable import PaintADE

final class AgentCardStatusTests: XCTestCase {
    private func message(
        status: PeerMessageStatus,
        error: String? = nil
    ) -> PeerMessage {
        PeerMessage(
            id: "message-1",
            senderAgentID: nil,
            senderName: "user",
            targetAgentID: "agent-1",
            targetName: "Agent",
            body: "Check the workspace",
            conversationID: nil,
            replyToID: nil,
            status: status,
            createdAt: Date(timeIntervalSince1970: 100),
            deliveredAt: status == .queued ? nil : Date(timeIntervalSince1970: 110),
            inboxReadAt: status == .queued ? nil : Date(timeIntervalSince1970: 111),
            completedAt: status.isTerminal ? Date(timeIntervalSince1970: 120) : nil,
            error: error
        )
    }

    func testPeerStatusesMapToClearTaskLabels() {
        let expected: [(PeerMessageStatus, AgentTaskState)] = [
            (.queued, .created),
            (.delivered, .delivered),
            (.processing, .processing),
            (.complete, .complete),
            (.failed, .failed),
        ]

        for (status, taskState) in expected {
            XCTAssertEqual(AgentTaskStatus(message: message(status: status)).state, taskState)
        }
    }

    func testCardShowsDeliveryErrorEvenWhileDurableMessageRemainsQueued() {
        let task = AgentTaskStatus(message: message(
            status: .queued,
            error: "Peer wake-up could not be delivered."
        ))
        let status = AgentCardStatus(
            launchState: .ready,
            launchFailureKind: nil,
            launchFailureReason: nil,
            capability: .nativeMCP,
            capabilityFailureReason: nil,
            task: task,
            queuedTaskCount: 1
        )

        XCTAssertEqual(status.primary.title, "TASK · ERROR")
        XCTAssertEqual(status.primary.tone, .failed)
        XCTAssertTrue(status.primary.detail.contains("Peer wake-up"))
    }

    func testFailedPeerTaskUsesErrorLabelAcrossTheSharedProjection() {
        let status = AgentCardStatus(
            launchState: .ready,
            launchFailureKind: nil,
            launchFailureReason: nil,
            capability: .nativeMCP,
            capabilityFailureReason: nil,
            task: AgentTaskStatus(message: message(
                status: .failed,
                error: "The agent could not complete the task."
            )),
            queuedTaskCount: 1
        )

        XCTAssertEqual(status.primary.title, "TASK · ERROR")
        XCTAssertEqual(status.primary.detail, "The agent could not complete the task.")
        XCTAssertEqual(status.primary.tone, .failed)
    }

    func testCLIFailureOutranksTaskAndCapabilityStates() {
        let status = AgentCardStatus(
            launchState: .failed,
            launchFailureKind: .cliMissing,
            launchFailureReason: "The Codex CLI is missing",
            capability: .unavailable,
            capabilityFailureReason: "Peer channel unavailable",
            task: AgentTaskStatus(message: message(status: .queued)),
            queuedTaskCount: 1
        )

        XCTAssertEqual(status.primary.title, "AGENT · ERROR")
        XCTAssertEqual(status.primary.detail, "The Codex CLI is missing")
        XCTAssertEqual(status.primary.tone, .failed)
    }

    func testProviderExitRemainsVisibleAsRecoverableCardError() {
        let status = AgentCardStatus(
            launchState: .failed,
            launchFailureKind: .processExited,
            launchFailureReason: "The Codex provider exited unexpectedly (code 1).",
            capability: .unavailable,
            capabilityFailureReason: nil,
            task: nil,
            queuedTaskCount: 0
        )

        XCTAssertEqual(status.primary.title, "AGENT · ERROR")
        XCTAssertEqual(status.primary.detail, "The Codex provider exited unexpectedly (code 1).")
        XCTAssertTrue(status.primary.detail.contains("exited"))
    }
}
