import XCTest
@testable import PaintADE

final class GrokConfirmationGateTests: XCTestCase {
    func testModelCannotApproveItsOwnConfirmation() {
        XCTAssertEqual(GrokConfirmationGate.decisionFromTool(approved: true), .ignore)
        XCTAssertEqual(GrokConfirmationGate.decisionFromTool(approved: false), .decline)
    }

    func testSpokenUtteranceApprovesOrDeclinesWithoutTreatingConversationAsNo() {
        XCTAssertEqual(GrokConfirmationGate.decisionFromSpokenUtterance("yes"), .approve)
        XCTAssertEqual(GrokConfirmationGate.decisionFromSpokenUtterance("no"), .decline)
        XCTAssertEqual(
            GrokConfirmationGate.decisionFromSpokenUtterance("what is Keno doing"),
            .ignore
        )
    }

    func testTypedDockUnclearDeclinesThePendingGrokAction() {
        XCTAssertEqual(GrokConfirmationGate.decisionFromTypedUtterance("yes, do it"), .approve)
        XCTAssertEqual(
            GrokConfirmationGate.decisionFromTypedUtterance("look at the README"),
            .decline
        )
    }
}
