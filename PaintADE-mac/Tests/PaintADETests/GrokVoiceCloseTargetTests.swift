import XCTest
@testable import PaintADE

final class GrokVoiceCloseTargetTests: XCTestCase {
    func testExplicitNameWinsOverFocusAndContextualFallback() {
        let open = ["Rumi", "Keno"]
        XCTAssertEqual(
            GrokVoiceCloseTarget.resolve(
                requestedName: "Keno",
                focusedName: "Rumi",
                openNames: open
            ),
            "Keno"
        )
        XCTAssertEqual(
            GrokVoiceCloseTarget.resolve(
                requestedName: "that one",
                focusedName: "Rumi",
                openNames: open
            ),
            "Rumi"
        )
        XCTAssertNil(
            GrokVoiceCloseTarget.resolve(
                requestedName: "it",
                focusedName: nil,
                openNames: open
            )
        )
        XCTAssertEqual(
            GrokVoiceCloseTarget.resolve(
                requestedName: nil,
                focusedName: nil,
                openNames: ["Solo"]
            ),
            "Solo"
        )
    }

    func testCustomNameThatLooksLikeAPronounStillMatchesExactly() {
        // A user-chosen agent name such as "it" must not collapse to the
        // contextual fallback path when an exact open card matches.
        XCTAssertEqual(
            GrokVoiceCloseTarget.resolve(
                requestedName: "it",
                focusedName: "Rumi",
                openNames: ["it", "Rumi"]
            ),
            "it"
        )
        XCTAssertTrue(GrokVoiceCloseTarget.isContextualReference("this one"))
        XCTAssertTrue(GrokVoiceCloseTarget.isContextualReference(nil))
        XCTAssertFalse(GrokVoiceCloseTarget.isContextualReference("Rumi"))
    }

    func testBrowserCloseResolvesIDTitleFocusAndSoleOpen() {
        let open = [
            GrokVoiceBrowserCloseTarget.Candidate(id: "b-docs", title: "Docs"),
            GrokVoiceBrowserCloseTarget.Candidate(id: "b-api", title: "API Reference"),
        ]

        XCTAssertEqual(
            GrokVoiceBrowserCloseTarget.resolve(
                requestedReference: "b-api",
                focusedID: "b-docs",
                open: open
            ),
            "b-api"
        )
        XCTAssertEqual(
            GrokVoiceBrowserCloseTarget.resolve(
                requestedReference: "Docs",
                focusedID: nil,
                open: open
            ),
            "b-docs"
        )
        XCTAssertEqual(
            GrokVoiceBrowserCloseTarget.resolve(
                requestedReference: "this one",
                focusedID: "b-api",
                open: open
            ),
            "b-api"
        )
        XCTAssertNil(
            GrokVoiceBrowserCloseTarget.resolve(
                requestedReference: "missing page",
                focusedID: nil,
                open: open
            )
        )
        XCTAssertEqual(
            GrokVoiceBrowserCloseTarget.resolve(
                requestedReference: nil,
                focusedID: nil,
                open: [GrokVoiceBrowserCloseTarget.Candidate(id: "only", title: "Only")]
            ),
            "only"
        )
        XCTAssertTrue(GrokVoiceBrowserCloseTarget.isContextualReference("browser"))
        XCTAssertTrue(GrokVoiceBrowserCloseTarget.isContextualReference("this one"))
        XCTAssertFalse(GrokVoiceBrowserCloseTarget.isContextualReference("Docs"))
    }
}
