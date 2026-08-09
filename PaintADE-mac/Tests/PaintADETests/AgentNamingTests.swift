import XCTest
@testable import PaintADE

final class AgentNamingTests: XCTestCase {
    func testPaintADEPoolIsUniqueAndIncludedInVoiceVocabulary() {
        let normalized = namePool.map { $0.lowercased() }
        XCTAssertEqual(Set(normalized).count, namePool.count)
        XCTAssertGreaterThanOrEqual(namePool.count, 24)
        XCTAssertEqual(Set(SpeechVocabulary.agentNames), Set(namePool))
    }

    func testAutomaticNamesSkipOccupiedBaseNames() {
        let allocation = AgentNaming.nextAvailable(
            pool: ["Piko", "Keno", "Tavi"],
            takenNames: ["Keno"],
            startingAt: 1
        )

        XCTAssertEqual(allocation.name, "Tavi")
        XCTAssertEqual(allocation.nextIndex, 3)
    }

    func testAutomaticNamesFallBackToBaseOnlyAfterPoolIsFull() {
        let allocation = AgentNaming.nextAvailable(
            pool: ["Piko", "Keno"],
            takenNames: ["Piko", "Keno"],
            startingAt: 1
        )

        XCTAssertEqual(allocation.name, "Keno")
        XCTAssertEqual(allocation.nextIndex, 2)
    }
}
