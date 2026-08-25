import XCTest
@testable import PaintADE

final class IntentParserTests: XCTestCase {
    private let names = ["Skye", "Marshall"]

    func testEnglishFocusSendCloseAndSmallTalk() {
        XCTAssertEqual(
            IntentParser.parse("Focus Skye", knownNames: names),
            .focus(name: "Skye")
        )
        XCTAssertEqual(
            IntentParser.parse("Tell Skye to summarize the README", knownNames: names),
            .sendTask(name: "Skye", text: "summarize the README")
        )
        XCTAssertEqual(
            IntentParser.parse("Close Skye", knownNames: names),
            .close(name: "Skye")
        )
        XCTAssertEqual(IntentParser.parseResult("hello there"), .smallTalk(.greeting))
        XCTAssertEqual(IntentParser.parseResult("thanks"), .smallTalk(.thanks(nil)))
        XCTAssertEqual(IntentParser.parseResult("what can you do"), .smallTalk(.help))
    }

    func testIncompleteCommandIsNotSent() {
        XCTAssertEqual(
            IntentParser.parseResult("Tell Skye the", knownNames: names),
            .incomplete
        )
    }

    func testFuzzyAndPhoneticNameResolution() {
        XCTAssertEqual(IntentParser.fuzzyMatch("Marshll", in: names), "Marshall")
        XCTAssertEqual(Phonetics.resolve("Ski", in: ["Skye"]), "Skye")
        XCTAssertEqual(IntentParser.parse("focus Marshll", knownNames: names), .focus(name: "Marshall"))
    }

    func testBoardLegacyIntentsRemainExplicitSoCoordinatorCanRefuseThem() {
        XCTAssertEqual(IntentParser.parse("Setze Skye als lead", knownNames: names), .setLead(name: "Skye"))
        XCTAssertEqual(IntentParser.parse("board status", knownNames: names), .boardStatus)
        XCTAssertEqual(IntentParser.parse("collect Skye", knownNames: names), .boardCollect(name: "Skye"))
        XCTAssertEqual(
            IntentParser.parse("Skye done: shipped the fix", knownNames: names),
            .boardUserResult(name: "Skye", status: .done, text: "shipped the fix")
        )
        XCTAssertTrue(BoardCompatibility.leadVoiceRefusal.contains("Peer mode"))
        XCTAssertTrue(BoardCompatibility.statusVoiceRefusal.contains("compatibility-only"))
    }

    func testRouterRefusesMissingOrUnknownProviderInsteadOfChoosingFirst() {
        let missing = IntentRouter.normalize(
            #"{"action":"open","target":"Piko","provider":null}"#,
            openNames: [],
            lastFocused: nil
        )
        let unknown = IntentRouter.normalize(
            #"{"action":"open","target":"Piko","provider":"imaginary"}"#,
            openNames: [],
            lastFocused: nil
        )
        let clarification = "Which provider should I open? Choose Codex, Claude, Gemini, Grok, Qwen, OpenCode, or Terminal."
        XCTAssertEqual(missing, .answer(clarification))
        XCTAssertEqual(unknown, .answer(clarification))
    }

    func testDeskCommandsOpenSurfacesWithoutBecomingTasks() {
        XCTAssertEqual(IntentParser.parse("Open Mission Control"), .showDesk(.team))
        XCTAssertEqual(IntentParser.parse("Show memory"), .showDesk(.memory))
        XCTAssertEqual(IntentParser.parse("Show progress"), .showDesk(.progress))
        XCTAssertEqual(IntentParser.parse("Open sticky note"), .showDesk(.note))
        XCTAssertEqual(
            IntentParser.parse("Tell Skye to remember the memory leak", knownNames: names),
            .sendTask(name: "Skye", text: "remember the memory leak")
        )
        XCTAssertEqual(
            IntentParser.parse("Remember: onboarding stays in the foreground"),
            .remember(text: "onboarding stays in the foreground")
        )
        XCTAssertEqual(
            IntentParser.parse("Merk dir dass Preview nur HTML nimmt"),
            .remember(text: "Preview nur HTML nimmt")
        )
    }

    func testTellWrapperSlicesWordsLikeToSoStickySendMustNotUseIt() {
        XCTAssertEqual(
            IntentParser.parse("Tell Skye: Remember to check the README", knownNames: names),
            .sendTask(name: "Skye", text: "check the README")
        )
    }

    func testRouterNormalizesKnownProviderWithoutChangingTarget() {
        XCTAssertEqual(
            IntentRouter.normalize(
                #"{"action":"open","target":"Piko","provider":" CODEX "}"#,
                openNames: [],
                lastFocused: nil
            ),
            .intent(.open(providerID: "codex", name: "Piko"))
        )
    }
}
