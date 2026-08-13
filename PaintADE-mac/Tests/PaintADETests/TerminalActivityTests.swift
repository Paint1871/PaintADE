import XCTest
@testable import PaintADE

final class TerminalActivityTests: XCTestCase {
    func testWaitingRequiresPromptLikeLastLineNotJustSilence() {
        let recorder = TerminalRecorder()
        let now = Date(timeIntervalSince1970: 10_000)
        recorder.setLastOutputForTesting(now.addingTimeInterval(-10))
        // No buffer content → idle, never "complete".
        XCTAssertEqual(recorder.activity(now: now), .idle)

        recorder.append(ArraySlice(Array("Working on it…\n".utf8)))
        recorder.setLastOutputForTesting(now.addingTimeInterval(-10))
        XCTAssertEqual(recorder.activity(now: now), .idle)

        recorder.append(ArraySlice(Array("ready >\n".utf8)))
        recorder.setLastOutputForTesting(now.addingTimeInterval(-10))
        XCTAssertEqual(recorder.activity(now: now), .waiting)
    }

    func testBusyWindowStillBlocksForceWakePolicy() {
        XCTAssertFalse(PeerWakeForcePolicy.shouldForceWake(
            hasProviderLaunched: true,
            isReadyForInput: true,
            activity: .busy
        ))
    }
}
