import XCTest
@testable import PaintADE

final class ConfirmationCoordinatorTests: XCTestCase {
    func testFusionAndGrokShareOnePendingSlot() {
        let coordinator = ConfirmationCoordinator(ttl: 20)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let fusion = coordinator.arm(owner: .fusion, now: now)
        XCTAssertNotNil(fusion)
        XCTAssertTrue(coordinator.hasPending)
        XCTAssertFalse(coordinator.canArmConfirmation())
        XCTAssertNil(coordinator.arm(owner: .grok, now: now))

        XCTAssertTrue(coordinator.clear(fusion))
        XCTAssertTrue(coordinator.canArmConfirmation())
        XCTAssertNotNil(coordinator.arm(owner: .grok, now: now))
    }

    func testExpiryClearsTheSlotAndNotifiesTheOwner() {
        let coordinator = ConfirmationCoordinator(ttl: 20)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var expired = false

        XCTAssertNotNil(coordinator.arm(owner: .grok, now: now, onExpired: { expired = true }))
        XCTAssertFalse(coordinator.expire(at: now.addingTimeInterval(19.9)))
        XCTAssertTrue(coordinator.expire(at: now.addingTimeInterval(20)))
        XCTAssertTrue(expired)
        XCTAssertFalse(coordinator.hasPending)
        XCTAssertTrue(coordinator.canArmConfirmation())
    }
}
