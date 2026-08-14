import XCTest
@testable import PaintADE

final class SafetyGateTests: XCTestCase {
    func testRewriteEscalationRequiresConfirmation() {
        XCTAssertFalse(
            SafetyGate.requiresConfirmation(
                originalText: "Check the files",
                finalText: "Check the files",
                confirmationMode: "dangerous",
                bypassesConfirmations: false
            )
        )
        XCTAssertTrue(
            SafetyGate.requiresConfirmation(
                originalText: "Check the files",
                finalText: "rm -rf build",
                confirmationMode: "dangerous",
                bypassesConfirmations: false
            )
        )
    }

    func testDangerousOriginalRemainsGatedAndBypassIsExplicit() {
        XCTAssertTrue(
            SafetyGate.requiresConfirmation(
                originalText: "git push --force origin main",
                finalText: "Run git push --force origin main",
                confirmationMode: "dangerous",
                bypassesConfirmations: false
            )
        )
        XCTAssertTrue(
            SafetyGate.requiresConfirmation(
                originalText: "rm -rf build",
                finalText: "rm -rf build",
                confirmationMode: "always",
                bypassesConfirmations: false
            )
        )
        XCTAssertFalse(
            SafetyGate.requiresConfirmation(
                originalText: "rm -rf build",
                finalText: "rm -rf build",
                confirmationMode: "always",
                bypassesConfirmations: true
            )
        )
    }

    func testRealtimeMutationUsesTheSameGateAsAnUnrewrittenFusionCommand() {
        let text = "rm -rf build"
        XCTAssertEqual(
            SafetyGate.requiresConfirmationForUserMutation(
                text: text,
                confirmationMode: "dangerous",
                bypassesConfirmations: false
            ),
            SafetyGate.requiresConfirmation(
                originalText: text,
                finalText: text,
                confirmationMode: "dangerous",
                bypassesConfirmations: false
            )
        )
        XCTAssertFalse(
            SafetyGate.requiresConfirmationForUserMutation(
                text: text,
                confirmationMode: "dangerous",
                bypassesConfirmations: true
            )
        )
        XCTAssertTrue(
            SafetyGate.requiresConfirmationForUserMutation(
                text: "Check the files",
                confirmationMode: "always",
                bypassesConfirmations: false
            )
        )
    }

    func testConfirmationMatchingRejectsAmbiguousText() {
        XCTAssertEqual(SafetyGate.classifyConfirmation("yes, do it"), .yes)
        XCTAssertEqual(SafetyGate.classifyConfirmation("no, please don't"), .no)
        XCTAssertEqual(SafetyGate.classifyConfirmation("search for James Bond"), .unclear)
    }

    func testConfirmationPhrasesRequireAWholeUtterance() {
        XCTAssertEqual(SafetyGate.classifyConfirmation("I will do it tomorrow"), .unclear)
        XCTAssertEqual(SafetyGate.classifyConfirmation("go ahead and list the files"), .unclear)
        XCTAssertEqual(SafetyGate.classifyConfirmation("please do it"), .yes)
        XCTAssertEqual(SafetyGate.classifyConfirmation("go ahead"), .yes)
    }
}
