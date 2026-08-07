import XCTest
@testable import PaintADE

final class OnboardingTests: XCTestCase {
    func testGuidedFlowIncludesSafetyVoiceAndFinishSteps() {
        XCTAssertEqual(OnboardingStep.totalSteps, 7)
        XCTAssertEqual(OnboardingStep.permissions.number, 4)
        XCTAssertEqual(OnboardingStep.voice.number, 5)
        XCTAssertEqual(OnboardingStep.firstTask.number, 6)
        XCTAssertEqual(OnboardingStep.finish.number, 7)
    }

    func testFreshWorkspacePresentsOnboardingWithoutExistingState() {
        let state = OnboardingState()
        XCTAssertEqual(
            OnboardingStartupPolicy.decide(state: state, workspace: .empty),
            .present
        )
    }

    func testExistingWorkspaceRestoresEvenWhenOnboardingWasNeverSeen() {
        XCTAssertEqual(
            OnboardingStartupPolicy.decide(state: OnboardingState(), workspace: .restored),
            .restore
        )
    }

    func testInterruptedOnboardingDoesNotAutoRepeatOnNextLaunch() {
        var state = OnboardingState()
        state.status = .inProgress
        XCTAssertEqual(
            OnboardingStartupPolicy.decide(state: state, workspace: .empty),
            .restore
        )
    }

    func testOnboardingStorePersistsNavigationMetadataOnly() {
        let suiteName = "PaintADETests.Onboarding.\(UUID().uuidString)"
        let defaults = try! XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = OnboardingStore(defaults: defaults)
        XCTAssertEqual(store.state.status, .unseen)
        store.begin()
        store.selectProvider("codex")
        store.update(step: .workspace)
        store.selectPermissionMode(.automatic)
        store.selectVoice(.connect)
        store.setAgent(id: "agent-id")

        let reloaded = OnboardingStore(defaults: defaults)
        XCTAssertEqual(reloaded.state.status, .inProgress)
        XCTAssertEqual(reloaded.state.step, .workspace)
        XCTAssertEqual(reloaded.state.selectedProviderID, "codex")
        XCTAssertEqual(reloaded.state.selectedPermissionMode, AgentPermissionMode.automatic.rawValue)
        XCTAssertEqual(reloaded.state.voiceChoice, .connect)
        XCTAssertEqual(reloaded.state.agentID, "agent-id")
        XCTAssertNil(reloaded.state.sampleMessageID)
    }

    func testOlderNavigationStateGetsSafeDefaultsForNewChoices() throws {
        let suiteName = "PaintADETests.OnboardingLegacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let oldState: [String: Any] = [
            "version": 1,
            "status": OnboardingStatus.inProgress.rawValue,
            "step": OnboardingStep.workspace.rawValue,
            "updatedAt": Date().timeIntervalSinceReferenceDate,
        ]
        let data = try JSONSerialization.data(withJSONObject: oldState)
        defaults.set(data, forKey: "paintade.onboarding.state")

        let store = OnboardingStore(defaults: defaults)
        XCTAssertEqual(store.state.status, .inProgress)
        XCTAssertEqual(store.state.step, .workspace)
        XCTAssertEqual(store.state.selectedPermissionMode, AgentPermissionMode.defaultMode.rawValue)
        XCTAssertEqual(store.state.voiceChoice, .undecided)
    }

    func testProviderProbeUsesDirectPathLookup() throws {
        let provider = Provider(
            id: "test",
            label: "Test",
            command: "sh",
            accent: .mint,
            symbol: "terminal"
        )
        let availability = OnboardingProviderProbe.availability(provider: provider, path: "/bin:/usr/bin")
        guard case .installed(let path) = availability else {
            return XCTFail("Expected sh to be found without a shell invocation")
        }
        XCTAssertTrue(path.hasSuffix("/sh"))
        XCTAssertNil(OnboardingProviderProbe.executablePath(command: "../sh", path: "/bin"))
        XCTAssertNil(OnboardingProviderProbe.executablePath(command: "sh\n", path: "/bin"))
    }
}
