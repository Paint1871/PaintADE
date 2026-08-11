import XCTest
@testable import PaintADE

final class VoiceConfigurationTests: XCTestCase {
    func testSpeechInputOffersGrokWithoutRemovingExistingPaths() {
        XCTAssertEqual(
            AppConfig.sttEngines,
            Set(["auto", "grok", "groq", "local"])
        )
        XCTAssertEqual(SpeechInputEngine.grok.title, "Grok STT")
        XCTAssertEqual(SpeechInputEngine.groq.title, "Groq Whisper")
        XCTAssertEqual(SpeechInputEngine.onDevice.title, "On-device")
    }

    func testUnknownSpeechInputConfigResolvesToSafeAutomaticMode() {
        XCTAssertEqual(
            SpeechInputEngine(rawValue: "future-provider") ?? .automatic,
            .automatic
        )
    }

    func testGrokSTTKeytermsStayWithinBudget() {
        XCTAssertLessThanOrEqual(
            SpeechVocabulary.grokSTTKeyTerms.count,
            SpeechVocabulary.grokSTTKeytermLimit
        )
        XCTAssertEqual(
            SpeechVocabulary.grokSTTKeyTerms,
            Array((namePool + providers.map(\.label)).prefix(SpeechVocabulary.grokSTTKeytermLimit))
        )
    }
}
