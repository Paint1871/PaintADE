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

    func testHoldToTalkStaysOffUntilVoiceIsExplicitlyEnabled() {
        let controller = SpeechController(config: AppConfig.load())
        XCTAssertFalse(controller.voiceInputEnabled)
        controller.voiceInputEnabled = true
        XCTAssertTrue(controller.voiceInputEnabled)
        controller.voiceInputEnabled = false
        controller.toggle()
        XCTAssertFalse(controller.voiceInputEnabled)
    }

    func testDispatchTrailDoesNotRequireTheBuddyToBeVisible() {
        XCTAssertFalse(UserDispatchPresentation.revealBuddy(voiceEnabled: true, buddyEnabled: false))
        XCTAssertFalse(UserDispatchPresentation.revealBuddy(voiceEnabled: false, buddyEnabled: false))
        XCTAssertTrue(UserDispatchPresentation.revealBuddy(voiceEnabled: true, buddyEnabled: true))
    }

    func testVoiceOpenStaysIdleUnlessUserAssignedWork() {
        let instructions = GrokRealtimeVoiceController.sessionInstructions
        XCTAssertTrue(instructions.contains("idle card"))
        XCTAssertTrue(instructions.contains("Omit task"))
        XCTAssertTrue(instructions.contains("Do not call tools at session start"))
        XCTAssertFalse(instructions.contains("start it with a peer message"))
        XCTAssertTrue(GrokRealtimeVoiceController.spawnAgentToolDescription.contains("Omit task"))
        XCTAssertTrue(GrokRealtimeVoiceController.spawnAgentToolDescription.contains("idle"))
    }

    func testInventedBootstrapTextIsNotAFirstTask() {
        XCTAssertTrue(PeerMessaging.shouldDropInventedStartupTask(PeerMessaging.inboxWakeup))
        XCTAssertTrue(
            PeerMessaging.shouldDropInventedStartupTask(
                "PaintADE peer workspace. Use paintade_inbox or paintade peer_inbox."
            )
        )
        XCTAssertFalse(
            PeerMessaging.shouldDropInventedStartupTask(
                "Review the README and summarize the setup steps."
            )
        )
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
