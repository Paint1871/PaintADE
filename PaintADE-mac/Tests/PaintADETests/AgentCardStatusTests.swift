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
            body: "Prüfe den Workspace",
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
            error: "Peer-Wakeup konnte nicht zugestellt werden."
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

        XCTAssertEqual(status.primary.title, "AUFTRAG · FEHLER")
        XCTAssertEqual(status.primary.tone, .failed)
        XCTAssertTrue(status.primary.detail.contains("Peer-Wakeup"))
    }

    func testCLIFailureOutranksTaskAndCapabilityStates() {
        let status = AgentCardStatus(
            launchState: .failed,
            launchFailureKind: .cliMissing,
            launchFailureReason: "Codex-CLI fehlt",
            capability: .unavailable,
            capabilityFailureReason: "Peer-Kanal nicht verfügbar",
            task: AgentTaskStatus(message: message(status: .queued)),
            queuedTaskCount: 1
        )

        XCTAssertEqual(status.primary.title, "AGENT · FEHLER")
        XCTAssertEqual(status.primary.detail, "Codex-CLI fehlt")
        XCTAssertEqual(status.primary.tone, .failed)
    }
}
