import XCTest
@testable import PaintADE

final class BoardCompatibilityTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-board-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeCenter(root: URL) -> BoardCenter {
        let center = BoardCenter(boardsRoot: root)
        center.ensureSession(registering: [
            (name: "Skye", agentID: "agent-skye", providerID: "codex"),
        ])
        return center
    }

    private func assign(_ center: BoardCenter, text: String = "Inspect the project") throws -> BoardAssignment {
        try center.commitAssignment(
            agentID: "agent-skye",
            text: text,
            assignedBy: "user",
            delivery: .pty()
        )
    }

    func testResultCommitUsesAssignmentCASAndDoesNotAcceptStaleResult() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let center = makeCenter(root: root)
        let assignment = try assign(center)

        XCTAssertThrowsError(try center.commitResult(
            agentID: "agent-skye",
            assignmentId: "t_stale-assignment",
            status: .done,
            text: "stale",
            origin: .worker
        )) { error in
            XCTAssertEqual(error as? BoardError, .conflictAssignment)
        }
        XCTAssertEqual(center.worker(agentID: "agent-skye")?.assignment?.id, assignment.id)
        XCTAssertEqual(center.worker(agentID: "agent-skye")?.state, .working)

        _ = try center.commitResult(
            agentID: "agent-skye",
            assignmentId: assignment.id,
            status: .done,
            text: "complete",
            origin: .worker
        )
        XCTAssertEqual(center.worker(agentID: "agent-skye")?.state, .idle)
        XCTAssertEqual(center.worker(agentID: "agent-skye")?.lastResult?.text, "complete")
        XCTAssertThrowsError(try center.commitResult(
            agentID: "agent-skye",
            assignmentId: assignment.id,
            status: .done,
            text: "duplicate",
            origin: .worker
        )) { error in
            XCTAssertEqual(error as? BoardError, .conflictIdle)
        }
    }

    func testDeliveryFailureAndCloseLeaveExplicitFailedAssignmentResult() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let center = makeCenter(root: root)
        let first = try assign(center, text: "First task")

        try center.failDelivery(assignmentId: first.id, reason: "Provider did not accept input.")
        let failed = try XCTUnwrap(center.worker(agentID: "agent-skye"))
        XCTAssertEqual(failed.state, .idle)
        XCTAssertNil(failed.assignment)
        XCTAssertEqual(failed.lastResult?.status, .failed)
        XCTAssertEqual(failed.lastResult?.text, "Provider did not accept input.")

        let second = try assign(center, text: "Second task")
        center.markClosed(agentID: "agent-skye")
        let closed = try XCTUnwrap(center.worker(agentID: "agent-skye"))
        XCTAssertTrue(closed.closed)
        XCTAssertEqual(closed.state, .idle)
        XCTAssertNil(closed.assignment)
        XCTAssertEqual(closed.lastResult?.assignmentId, second.id)
        XCTAssertEqual(closed.lastResult?.text, BoardCenter.closedFailText)
    }

    func testLeadWakeBudgetIsCappedAndReElectionResetsIt() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let center = makeCenter(root: root)
        center.setLead(agentID: "agent-skye", name: "Skye")

        XCTAssertTrue(BoardLeadWakePolicy.canAttempt(meta: center.meta))
        for _ in 0..<(BoardLeadWakePolicy.maxAttempts + 2) {
            center.incrementLeadWakeAttempts()
        }
        XCTAssertEqual(center.meta?.leadWakeAttempts, BoardLeadWakePolicy.maxAttempts)
        XCTAssertTrue(BoardLeadWakePolicy.isCapped(meta: center.meta))
        XCTAssertFalse(BoardLeadWakePolicy.canAttempt(meta: center.meta))

        center.setLead(agentID: "agent-skye", name: "Skye")
        XCTAssertEqual(center.meta?.leadWakeAttempts, 0)
        XCTAssertTrue(BoardLeadWakePolicy.canAttempt(meta: center.meta))
    }

    func testBoardCopyNamesCompatibilityAndPeerProductPath() {
        XCTAssertTrue(BoardFormatting.leadWakePrompt.contains("Board compatibility"))
        XCTAssertTrue(BoardCompatibility.collectVoiceRefusal.contains("compatibility-only"))
    }
}
