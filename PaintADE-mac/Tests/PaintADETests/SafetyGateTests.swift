import XCTest
@testable import PaintADE

final class SafetyGateTests: XCTestCase {
    func testRewriteEscalationRequiresConfirmation() {
        XCTAssertFalse(
            SafetyGate.requiresConfirmation(
                originalText: "Prüfe die Dateien",
                finalText: "Prüfe die Dateien",
                confirmationMode: "dangerous",
                bypassesConfirmations: false
            )
        )
        XCTAssertTrue(
            SafetyGate.requiresConfirmation(
                originalText: "Prüfe die Dateien",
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
                finalText: "Führe git push --force origin main aus",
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

    func testConfirmationMatchingRejectsAmbiguousText() {
        XCTAssertEqual(SafetyGate.classifyConfirmation("ja, mach es"), .yes)
        XCTAssertEqual(SafetyGate.classifyConfirmation("nein, bitte nicht"), .no)
        XCTAssertEqual(SafetyGate.classifyConfirmation("James Bond suchen"), .unclear)
    }
}
