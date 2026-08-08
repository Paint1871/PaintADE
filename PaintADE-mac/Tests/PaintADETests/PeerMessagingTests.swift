import XCTest
@testable import PaintADE

final class PeerMessagingTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-peer-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func message(
        id: String,
        status: PeerMessageStatus = .queued,
        body: String = "Inspect the project"
    ) -> PeerMessage {
        let date = Date(timeIntervalSince1970: 1_000 + Double(id.count))
        return PeerMessage(
            id: id,
            senderAgentID: "sender",
            senderName: "Sender",
            targetAgentID: "target",
            targetName: "Target",
            body: body,
            conversationID: "thread-1",
            replyToID: nil,
            status: status,
            createdAt: date,
            deliveredAt: nil,
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )
    }

    func testLateWakeFailureCannotRegressReadOrTerminalMessages() {
        for status in [PeerMessageStatus.delivered, .processing, .complete, .failed] {
            var current = message(id: status.rawValue, status: status)
            current.inboxReadAt = Date()
            XCTAssertFalse(PeerMessageStatusMachine.canApplyWakeFailure(to: current), status.rawValue)
        }

        let queued = message(id: "queued")
        XCTAssertTrue(PeerMessageStatusMachine.canApplyWakeFailure(to: queued))
    }

    func testPullInboxMarksOnlyItsBatchAndUsesCAS() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(databaseURL: root.appendingPathComponent("sessions.db"))
        XCTAssertTrue(store.isOperational)
        for id in ["one", "two", "three"] {
            XCTAssertTrue(store.savePeerMessage(message(id: id)))
        }

        let pulled = try store.pullPeerInbox(targetAgentID: "target", limit: 2)
        XCTAssertEqual(pulled.map(\.id), ["one", "two"])
        XCTAssertTrue(pulled.allSatisfy { $0.status == .delivered && $0.inboxReadAt != nil })
        XCTAssertEqual(store.loadPeerMessages(targetAgentID: "target", unreadOnly: true, nonTerminalOnly: true).map(\.id), ["three"])
        XCTAssertEqual(store.loadPeerMessage(id: "three")?.status, .queued)

        XCTAssertFalse(store.updatePeerMessage(
            id: "one",
            status: .queued,
            error: PeerMessageStatusMachine.wakeFailureMessage,
            expectedStatus: .queued,
            requireUnread: true
        ))
        XCTAssertEqual(store.loadPeerMessage(id: "one")?.status, .delivered)
        XCTAssertTrue(store.updatePeerMessage(
            id: "one",
            status: .processing,
            expectedStatus: .delivered
        ))
        XCTAssertEqual(store.loadPeerMessage(id: "one")?.status, .processing)
    }

    func testSavePeerMessageIsIdempotentOnlyForTheSameDurableFact() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(databaseURL: root.appendingPathComponent("sessions.db"))
        let original = message(id: "same")
        XCTAssertTrue(store.savePeerMessage(original))
        XCTAssertTrue(store.savePeerMessage(original))
        XCTAssertFalse(store.savePeerMessage(message(id: "same", body: "different body")))
        XCTAssertEqual(store.loadPeerMessage(id: "same"), original)
    }

    func testPureInboxPullPreservesProcessingAndRejectsTerminalRows() {
        let date = Date(timeIntervalSince1970: 2_000)
        let queued = message(id: "queued")
        let delivered = message(id: "delivered", status: .processing)
        let complete = message(id: "complete", status: .complete)

        guard let queuedResult = PeerMessageStatusMachine.afterInboxPull(queued, at: date) else {
            XCTFail("queued message should be pulled")
            return
        }
        XCTAssertEqual(queuedResult.status, .delivered)
        XCTAssertEqual(queuedResult.inboxReadAt, date)
        guard let processingResult = PeerMessageStatusMachine.afterInboxPull(delivered, at: date) else {
            XCTFail("processing message should be marked read")
            return
        }
        XCTAssertEqual(processingResult.status, .processing)
        XCTAssertNil(PeerMessageStatusMachine.afterInboxPull(complete, at: date))
    }
}
