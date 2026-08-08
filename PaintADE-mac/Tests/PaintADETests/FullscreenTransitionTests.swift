import AppKit
import XCTest
@testable import PaintADE

final class FullscreenTransitionTests: XCTestCase {
    func testRapidToggleQueuesOneDeterministicFollowUp() {
        var gate = FullscreenTransitionGate()

        XCTAssertEqual(gate.requestToggle(), .fullscreen)
        _ = gate.begin(target: .fullscreen)
        XCTAssertTrue(gate.isTransitioning)

        // The user changes their mind while AppKit is still creating the
        // Space. No second physical toggle is issued yet.
        XCTAssertEqual(gate.requestToggle(), .windowed)
        XCTAssertTrue(gate.isTransitioning)
        XCTAssertEqual(gate.complete(actual: .fullscreen), .windowed)
        XCTAssertFalse(gate.isTransitioning)

        _ = gate.begin(target: .windowed)
        XCTAssertNil(gate.complete(actual: .windowed))
        XCTAssertEqual(gate.mode, .windowed)
    }

    func testTwoQueuedTogglesCancelBackToTheCurrentMode() {
        var gate = FullscreenTransitionGate()
        XCTAssertEqual(gate.requestToggle(), .fullscreen)
        _ = gate.begin(target: .fullscreen)

        XCTAssertEqual(gate.requestToggle(), .windowed)
        XCTAssertEqual(gate.requestToggle(), .fullscreen)
        XCTAssertNil(gate.complete(actual: .fullscreen))
        XCTAssertEqual(gate.mode, .fullscreen)
    }

    func testNewPhysicalAppKitTargetUpdatesTheQueuedMode() {
        var gate = FullscreenTransitionGate()
        _ = gate.begin(target: .fullscreen)

        // Native command-key toggles can produce a second will-transition
        // callback without going through AppDelegate's menu action.
        _ = gate.begin(target: .windowed)
        XCTAssertTrue(gate.isTransitioning)
        XCTAssertNil(gate.complete(actual: .windowed))
        XCTAssertEqual(gate.mode, .windowed)
    }

    func testRecoveryUsesObservedAppKitModeAndClearsStaleRequest() {
        var gate = FullscreenTransitionGate()
        _ = gate.begin(target: .fullscreen)

        XCTAssertEqual(gate.recover(actual: .windowed), .fullscreen)
        XCTAssertFalse(gate.isTransitioning)
        XCTAssertEqual(gate.mode, .windowed)

        _ = gate.begin(target: .fullscreen)
        XCTAssertNil(gate.complete(actual: .fullscreen))
        XCTAssertEqual(gate.mode, .fullscreen)
    }

    func testWindowedFrameIsClampedWithoutChangingItsCenterWhenPossible() {
        let visible = NSRect(x: 100, y: 80, width: 1200, height: 800)
        let candidate = NSRect(x: 420, y: 260, width: 640, height: 420)

        XCTAssertEqual(
            WorkspaceWindowGeometry.clampedWindowedFrame(candidate, within: visible),
            candidate.integral
        )
    }

    func testWindowedFrameMovesBackInsideAChangedDisplay() {
        let visible = NSRect(x: 0, y: 0, width: 800, height: 600)
        let candidate = NSRect(x: 1300, y: -200, width: 640, height: 420)
        let clamped = WorkspaceWindowGeometry.clampedWindowedFrame(candidate, within: visible)

        XCTAssertTrue(visible.contains(clamped))
        XCTAssertGreaterThanOrEqual(clamped.width, 480)
        XCTAssertGreaterThanOrEqual(clamped.height, 320)
    }
}
