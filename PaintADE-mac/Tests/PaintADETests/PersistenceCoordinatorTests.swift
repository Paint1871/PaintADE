import XCTest
@testable import PaintADE

final class PersistenceCoordinatorTests: XCTestCase {
    func testReschedulingRunsOnlyTheLatestSave() {
        let queue = DispatchQueue(label: "paintade.persistence-test")
        let coordinator = PersistenceCoordinator(delay: 0.01, queue: queue)
        let expectation = expectation(description: "latest save runs")
        var saves: [String] = []
        let lock = NSLock()

        coordinator.schedule {
            lock.lock()
            saves.append("old")
            lock.unlock()
        }
        coordinator.schedule {
            lock.lock()
            saves.append("latest")
            lock.unlock()
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 1)
        lock.lock()
        let result = saves
        lock.unlock()
        XCTAssertEqual(result, ["latest"])
    }

    func testCancelPreventsPendingSave() {
        let queue = DispatchQueue(label: "paintade.persistence-cancel-test")
        let coordinator = PersistenceCoordinator(delay: 0.05, queue: queue)
        let expectation = expectation(description: "cancelled save does not run")
        expectation.isInverted = true

        coordinator.schedule { expectation.fulfill() }
        coordinator.cancel()

        wait(for: [expectation], timeout: 0.15)
    }
}
