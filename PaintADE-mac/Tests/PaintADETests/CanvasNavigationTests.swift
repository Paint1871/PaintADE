import AppKit
import XCTest
@testable import PaintADE

final class CanvasNavigationTests: XCTestCase {
    func testProjectAndUnprojectRoundTripWorldFrame() {
        let viewport = CanvasViewport(offset: NSPoint(x: 37, y: -19), zoom: 1.35)
        let transform = CanvasTransform(
            viewport: viewport,
            center: NSPoint(x: 640, y: 420)
        )
        let world = NSRect(x: 80, y: 120, width: 560, height: 360)

        XCTAssertEqual(transform.unproject(transform.project(world)), world)
    }

    func testResetIsIdentityForTheFeatureFlagOffCamera() {
        XCTAssertEqual(CanvasViewport.defaultZoom, 1)
        var viewport = CanvasViewport(offset: NSPoint(x: 40, y: -12), zoom: 1.5)
        viewport.reset()
        XCTAssertEqual(viewport, CanvasViewport())
    }
}
