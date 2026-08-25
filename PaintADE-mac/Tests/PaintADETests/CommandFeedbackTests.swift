import XCTest
@testable import PaintADE

final class CommandFeedbackTests: XCTestCase {
    func testConfirmationAndCancellationStayOnTheOriginalEntry() {
        let center = CommandFeedbackCenter()
        let channel = center.begin(
            input: "Send to Worker",
            source: .voice,
            displaySource: "FUSION VOICE"
        )

        channel.commandRouting("Looking for Worker")
        channel.respond("Routing")
        XCTAssertEqual(center.entries.first?.state, .routing)

        channel.commandAwaitingConfirmation("Should I send it?", targetName: "Worker")
        channel.respond("Should I send it?")
        XCTAssertEqual(center.entries.first?.state, .awaitingConfirmation)
        XCTAssertEqual(center.entries.first?.targetName, "Worker")

        channel.commandCancelled("Confirmation rejected")
        channel.respond("Okay, I will not do that.")
        XCTAssertEqual(center.entries.count, 1)
        XCTAssertEqual(center.entries.first?.state, .cancelled)
        XCTAssertEqual(center.entries.first?.sourceLabel, "FUSION VOICE")
    }

    func testPeerLifecycleTracksDurableStatusOnTheSameEntry() {
        let center = CommandFeedbackCenter()
        let channel = center.begin(input: "Please check", source: .typed)
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let base = PeerMessage(
            id: "feedback-test-peer",
            senderAgentID: nil,
            senderName: "Du",
            targetAgentID: "worker-id",
            targetName: "Worker",
            body: "Please check",
            conversationID: nil,
            replyToID: nil,
            status: .queued,
            createdAt: created,
            deliveredAt: nil,
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )

        channel.peerMessageCreated(base)
        XCTAssertEqual(center.entries.first?.state, .queued)

        var delivered = base
        delivered.status = .delivered
        delivered.deliveredAt = created.addingTimeInterval(1)
        center.update(delivered)
        XCTAssertEqual(center.entries.first?.state, .delivered)

        var working = delivered
        working.status = .processing
        center.update(working)
        XCTAssertEqual(center.entries.first?.state, .working)

        var complete = working
        complete.status = .complete
        complete.completedAt = created.addingTimeInterval(3)
        center.update(complete)
        XCTAssertEqual(center.entries.first?.state, .completed)
        XCTAssertEqual(center.entries.first?.peerMessageID, base.id)
    }

    func testRelatedMemoryAnnotationSurvivesPeerStatusUpdates() {
        let center = CommandFeedbackCenter()
        let channel = center.begin(input: "Research Marshall", source: .typed)
        channel.annotate("Related notes: Marshall Deutschland Quellen")
        let created = Date(timeIntervalSince1970: 1_700_000_100)
        var message = PeerMessage(
            id: "feedback-related-peer",
            senderAgentID: nil,
            senderName: "Du",
            targetAgentID: "worker-id",
            targetName: "Worker",
            body: "Research Marshall",
            conversationID: nil,
            replyToID: nil,
            status: .queued,
            createdAt: created,
            deliveredAt: nil,
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )
        channel.peerMessageCreated(message)
        message.status = .delivered
        message.deliveredAt = created.addingTimeInterval(1)
        center.update(message)
        XCTAssertEqual(center.entries.first?.state, .delivered)
        XCTAssertEqual(center.entries.first?.annotation, "Related notes: Marshall Deutschland Quellen")
    }

    func testCompositeFeedbackForwardsTheSameLifecycleToBothChannels() {
        let first = FeedbackSpy()
        let second = FeedbackSpy()
        let composite = CompositeFeedbackChannel([first, second])

        composite.commandState(.delivering, detail: "Delivering", targetName: "Worker")

        XCTAssertEqual(first.states, [FeedbackEvent(.delivering, "Delivering", "Worker")])
        XCTAssertEqual(second.states, [FeedbackEvent(.delivering, "Delivering", "Worker")])
    }
}

private final class FeedbackSpy: FeedbackChannel {
    var states: [FeedbackEvent] = []

    func respond(_ text: String) {}
    func commandState(_ state: CommandFeedbackState, detail: String, targetName: String?) {
        states.append(FeedbackEvent(state, detail, targetName))
    }
}

private struct FeedbackEvent: Equatable {
    let state: CommandFeedbackState
    let detail: String
    let targetName: String?

    init(_ state: CommandFeedbackState, _ detail: String, _ targetName: String?) {
        self.state = state
        self.detail = detail
        self.targetName = targetName
    }
}
