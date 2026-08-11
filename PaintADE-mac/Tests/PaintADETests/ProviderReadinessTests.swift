import XCTest
@testable import PaintADE

final class ProviderReadinessTests: XCTestCase {
    func testCodexChromeUnlocksAfterAnsiIsStripped() {
        let output = """
        \u{001B}[2J\u{001B}[H╭─ OpenAI Codex ─╮
        >_ OpenAI Codex
        Tip: use /fast for faster answers and /skills for more tools.
        gpt-5.6 high · ~/Documents/PaintADE
        """

        XCTAssertTrue(ProviderLaunchReadiness.hasInteractivePrompt(output))
    }

    func testClaudePermissionChromeIsInteractivePrompt() {
        let output = """
        Claude Code
        Shift+Tab to cycle permission modes
        """

        XCTAssertTrue(ProviderLaunchReadiness.hasInteractivePrompt(output))
    }

    func testGrokStableBuildFooterUnlocksBorderedComposer() {
        let output = """
        New worktree
        Coming from Codex? Resume your session
        Grok Build 1.0.0 [stable]
        """

        XCTAssertTrue(ProviderLaunchReadiness.hasInteractivePrompt(output))
        XCTAssertFalse(ProviderLaunchReadiness.hasInteractivePrompt("The Grok build is stable in this example."))
    }

    func testMissingProviderOutputRecognizesZshAndShForms() {
        XCTAssertTrue(
            ProviderLaunchReadiness.isMissingProviderCommandOutput(
                "zsh: command not found: agy",
                command: "agy"
            )
        )
        XCTAssertTrue(
            ProviderLaunchReadiness.isMissingProviderCommandOutput(
                "sh: exec: agy: not found",
                command: "agy"
            )
        )
        XCTAssertFalse(
            ProviderLaunchReadiness.isMissingProviderCommandOutput(
                "The provider explains that agy was not found in the workspace.",
                command: "agy"
            )
        )
    }

    func testOpenCodeRequiresBothInputChromePieces() {
        XCTAssertFalse(ProviderLaunchReadiness.hasInteractivePrompt("The guide says to ask anything…"))
        XCTAssertFalse(ProviderLaunchReadiness.hasInteractivePrompt("> ask anything..."))
        XCTAssertFalse(ProviderLaunchReadiness.hasInteractivePrompt("ask anything..."))
        XCTAssertTrue(ProviderLaunchReadiness.hasInteractivePrompt("ask anything...\nTab agents · Ctrl+P commands"))
    }

    func testOpenCodeCursorAddressedChromeUnlocksPrompt() {
        let output = """
        \u{001B}[13;7HAsk anything... \"Fix a TODO in the codebase\"
        \u{001B}[17;4Htab \u{001B}[17;8Hagents\u{001B}[17;16Hctrl+p \u{001B}[17;23Hcommands
        """

        XCTAssertTrue(ProviderLaunchReadiness.hasInteractivePrompt(output))
    }

    func testQwenComposerChromeUnlocksPrompt() {
        let output = """
        \u{001B}[2J│ >_ Qwen Code (v0.21.4) │
        *   Type your message or @path/to/file
        """

        XCTAssertTrue(ProviderLaunchReadiness.hasInteractivePrompt(output))
    }

    func testAntigravityGeminiComposerChromeUnlocksPrompt() {
        let output = """
        Antigravity CLI 1.1.12
        stierlennox@gmail.com (Antigravity Starter Quota)
        Gemini 3.6 Flash (High)
        >
        """

        XCTAssertTrue(ProviderLaunchReadiness.hasInteractivePrompt(output))
    }

    func testPromptEvidenceCombinesChunksAndPermitIsConsumable() {
        var evidence = ProviderPromptEvidence()
        XCTAssertFalse(evidence.observe("ask anything..."))
        XCTAssertTrue(evidence.observe("\nTab agents · Ctrl+P commands"))

        var permit = ProviderInputPermit()
        XCTAssertTrue(permit.observePrompt())
        XCTAssertFalse(permit.observePrompt())
        XCTAssertTrue(permit.consume())
        XCTAssertFalse(permit.consume())
    }

    func testProviderLaunchWaitsForProviderPromptAfterCommandEcho() {
        var readiness = ProviderLaunchReadiness()
        readiness.configure(command: "codex")
        XCTAssertEqual(readiness.receivedOutput(), .sendProviderCommand)

        readiness.providerCommandDidSend()
        XCTAssertEqual(readiness.receivedOutput("codex\r\nprovider booting\r\n"), .none)
        XCTAssertEqual(
            readiness.receivedOutput("Tip: use /skills for more tools.\r\ngpt-5.6 high · ~/Documents/PaintADE"),
            .ready
        )
    }

    func testProviderHandoffReplacesBootstrapShellWithExec() {
        XCTAssertEqual(
            ProviderDelivery.commandForPTY("codex --help"),
            "exec codex --help"
        )
        XCTAssertNil(ProviderDelivery.commandForPTY(nil))
        XCTAssertEqual(ProviderDelivery.commandForPTY("  "), "  ")
    }

    func testCapabilityGuidanceNamesOpenCodeStructuredServerRequirement() {
        XCTAssertNil(ProviderDelivery.capabilityGuidance(providerID: "codex", capability: .nativeMCP))
        XCTAssertTrue(
            ProviderDelivery.capabilityGuidance(providerID: "opencode", capability: .cliFallback)?.contains("structured PaintADE MCP server") == true
        )
        XCTAssertTrue(
            ProviderDelivery.capabilityGuidance(providerID: "grok", capability: .unavailable)?.contains("provider CLI") == true
        )
    }
}
