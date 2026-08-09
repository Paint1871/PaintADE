import AppKit
import Foundation

/// Result of the first workspace restore pass. Keeping this separate from
/// the UI lets startup distinguish a genuinely empty session from a
/// persistence failure without silently creating cards.
enum WorkspaceRestoreResult: Equatable {
    case restored
    case empty
    case unavailable
}

enum OnboardingStep: String, Codable, CaseIterable {
    case welcome
    case provider
    case workspace
    case permissions
    case voice
    case firstTask
    case finish

    var number: Int {
        switch self {
        case .welcome: return 1
        case .provider: return 2
        case .workspace: return 3
        case .permissions: return 4
        case .voice: return 5
        case .firstTask: return 6
        case .finish: return 7
        }
    }

    static let totalSteps = 7

    var title: String {
        switch self {
        case .welcome: return "Orientation"
        case .provider: return "Provider"
        case .workspace: return "Workspace"
        case .permissions: return "Permissions"
        case .voice: return "Optional voice"
        case .firstTask: return "First task"
        case .finish: return "Ready"
        }
    }
}

enum OnboardingVoiceChoice: String, Codable, Equatable {
    case undecided
    case connect
    case later
}

enum OnboardingStatus: String, Codable {
    case unseen
    case inProgress
    case completed
    case skipped
}

/// Only navigation metadata is persisted. Task text, command history and
/// terminal content deliberately remain outside this store.
struct OnboardingState: Codable, Equatable {
    static let currentVersion = 2

    var version: Int = Self.currentVersion
    var status: OnboardingStatus = .unseen
    var step: OnboardingStep = .welcome
    var selectedProviderID: String?
    var selectedPermissionMode: String = AgentPermissionMode.defaultMode.rawValue
    var voiceChoice: OnboardingVoiceChoice = .undecided
    var agentID: String?
    var sampleMessageID: String?
    var updatedAt = Date()

    private enum CodingKeys: String, CodingKey {
        case version, status, step, selectedProviderID, selectedPermissionMode
        case voiceChoice, agentID, sampleMessageID, updatedAt
    }

    init() {}

    /// Older installs only persisted navigation fields. Missing setup choices
    /// must decode to the safe defaults instead of resetting the whole flow.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        status = try values.decodeIfPresent(OnboardingStatus.self, forKey: .status) ?? .unseen
        step = try values.decodeIfPresent(OnboardingStep.self, forKey: .step) ?? .welcome
        selectedProviderID = try values.decodeIfPresent(String.self, forKey: .selectedProviderID)
        selectedPermissionMode = try values.decodeIfPresent(String.self, forKey: .selectedPermissionMode)
            ?? AgentPermissionMode.defaultMode.rawValue
        voiceChoice = try values.decodeIfPresent(OnboardingVoiceChoice.self, forKey: .voiceChoice) ?? .undecided
        agentID = try values.decodeIfPresent(String.self, forKey: .agentID)
        sampleMessageID = try values.decodeIfPresent(String.self, forKey: .sampleMessageID)
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

final class OnboardingStore {
    private static let defaultsKey = "paintade.onboarding.state"
    private let defaults: UserDefaults
    private(set) var state: OnboardingState

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(OnboardingState.self, from: data),
           decoded.version <= OnboardingState.currentVersion {
            state = decoded
        } else {
            state = OnboardingState()
        }
    }

    func begin() {
        state.status = .inProgress
        state.updatedAt = Date()
        save()
    }

    func update(step: OnboardingStep) {
        state.step = step
        state.updatedAt = Date()
        save()
    }

    func selectProvider(_ providerID: String) {
        state.selectedProviderID = providerID
        state.updatedAt = Date()
        save()
    }

    func selectPermissionMode(_ mode: AgentPermissionMode) {
        state.selectedPermissionMode = mode.rawValue
        state.updatedAt = Date()
        save()
    }

    func selectVoice(_ choice: OnboardingVoiceChoice) {
        state.voiceChoice = choice
        state.updatedAt = Date()
        save()
    }

    func setAgent(id: String) {
        state.agentID = id
        state.sampleMessageID = nil
        state.updatedAt = Date()
        save()
    }

    func setSampleMessage(id: String) {
        state.sampleMessageID = id
        state.updatedAt = Date()
        save()
    }

    func markCompleted() {
        state.status = .completed
        state.step = .finish
        state.updatedAt = Date()
        save()
    }

    func markSkipped() {
        state.status = .skipped
        state.updatedAt = Date()
        save()
    }

    /// Existing users already have a workspace contract. They should not be
    /// interrupted by a new first-run surface after upgrading the app.
    func migrateExistingWorkspace() {
        guard state.status == .unseen || state.status == .inProgress else { return }
        markSkipped()
    }

    func reset() {
        state = OnboardingState()
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

enum OnboardingStartupDecision: Equatable {
    case present
    case restore
    case unavailable
}

enum OnboardingStartupPolicy {
    static func decide(
        state: OnboardingState,
        workspace: WorkspaceRestoreResult
    ) -> OnboardingStartupDecision {
        switch workspace {
        case .unavailable:
            return .unavailable
        case .restored:
            return .restore
        case .empty:
            switch state.status {
            case .unseen: return .present
            // An interrupted first session must not surprise the user again
            // on the next launch. The menu remains an explicit reopen path.
            case .inProgress, .completed, .skipped: return .restore
            }
        }
    }
}

enum OnboardingProviderAvailability: Equatable {
    case installed(path: String)
    case missing

    var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .installed: return "CLI found"
        case .missing: return "CLI not on PATH"
        }
    }
}

/// A direct PATH lookup keeps provider setup read-only and avoids invoking a
/// shell while the onboarding is only checking local prerequisites.
enum OnboardingProviderProbe {
    /// Finder-launched apps often receive a minimal PATH. This is the same
    /// macOS fallback used by the PTY environment, so a Homebrew-installed
    /// provider is not reported missing merely because PaintADE was opened
    /// from Finder instead of a shell.
    static let standardMacOSPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    static func availability(
        provider: Provider,
        path: String? = ProcessInfo.processInfo.environment["PATH"],
        fileManager: FileManager = .default
    ) -> OnboardingProviderAvailability {
        guard let command = provider.command,
              let executable = executablePath(command: command, path: path, fileManager: fileManager) else {
            return .missing
        }
        return .installed(path: executable)
    }

    static func executablePath(
        command: String,
        path: String?,
        fileManager: FileManager = .default
    ) -> String? {
        guard !command.isEmpty,
              !command.contains("/"),
              !command.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        let searchPath = [path, standardMacOSPath]
            .compactMap { $0 }
            .joined(separator: ":")
        for rawDirectory in searchPath.split(separator: ":", omittingEmptySubsequences: false) {
            let directory = rawDirectory.isEmpty ? "." : String(rawDirectory)
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent(command)
            guard fileManager.isExecutableFile(atPath: candidate.path) else { continue }
            return candidate.standardizedFileURL.path
        }
        return nil
    }
}

struct OnboardingProviderOption {
    let provider: Provider
    let availability: OnboardingProviderAvailability
    let capability: ProviderDelivery.Capability

    var isInstalled: Bool { availability.isInstalled }

    var capabilityLabel: String {
        switch capability {
        case .nativeMCP: return "MCP + CLI"
        case .cliFallback: return "CLI fallback"
        case .unavailable: return "No peer channel"
        }
    }
}

struct OnboardingAgentSnapshot {
    let name: String
    let state: AgentLaunchState
    let readiness: String
    let failureReason: String?
}

struct OnboardingVoiceSnapshot: Equatable {
    let choice: OnboardingVoiceChoice
    let connection: GrokOAuthStore.ConnectionState
    let buddyEnabled: Bool

    var isConnected: Bool {
        switch connection {
        case .connected: return true
        case .missing, .expired, .invalid: return false
        }
    }

    var connectionLabel: String { connection.label }
}

struct OnboardingPanelModel {
    let step: OnboardingStep
    let providers: [OnboardingProviderOption]
    let selectedProviderID: String?
    let permissionMode: AgentPermissionMode
    let projectName: String
    let projectPath: String?
    let persistenceAvailable: Bool
    let agent: OnboardingAgentSnapshot?
    let voice: OnboardingVoiceSnapshot
    let sampleMessage: PeerMessage?
    let transientError: String?

    var selectedProviderIsAvailable: Bool {
        guard let selectedProviderID,
              let option = providers.first(where: { $0.provider.id == selectedProviderID }) else { return false }
        return option.isInstalled
    }
}

/// Coordinates the small first-session flow while leaving agent launch and
/// peer delivery in WindowManager's existing contracts.
final class OnboardingCoordinator {
    static let sampleTask = "Inspect the current PaintADE workspace and name three important files."

    private let windowManager: WindowManager
    private let panel: OnboardingPanelController
    private let store: OnboardingStore
    private var transientError: String?

    var onSendExample: ((String) -> PeerMessage?)?
    var onSelectPermissionMode: ((AgentPermissionMode) -> Bool)?
    var onEnableVoiceBuddy: ((Bool) -> Void)?
    var onConnectVoice: (() -> Void)?
    var onNewProject: (() -> Void)?
    var onOpenProject: (() -> Void)?

    init(windowManager: WindowManager, panel: OnboardingPanelController, store: OnboardingStore) {
        self.windowManager = windowManager
        self.panel = panel
        self.store = store

        panel.onPrimary = { [weak self] in self?.primaryAction() }
        panel.onBack = { [weak self] in self?.backAction() }
        panel.onSkip = { [weak self] in self?.skip() }
        panel.onProviderSelected = { [weak self] id in self?.selectProvider(id) }
        panel.onRefreshProviders = { [weak self] in self?.refreshProviders() }
        panel.onPermissionSelected = { [weak self] mode in self?.selectPermissionMode(mode) }
        panel.onVoiceSelected = { [weak self] choice in self?.selectVoice(choice) }
        panel.onConnectVoice = { [weak self] in self?.onConnectVoice?() }
        panel.onNewProject = { [weak self] in self?.onNewProject?() }
        panel.onOpenProject = { [weak self] in self?.onOpenProject?() }
    }

    var isVisible: Bool { panel.isVisible }

    func showIfNeeded(workspace: WorkspaceRestoreResult) {
        switch OnboardingStartupPolicy.decide(state: store.state, workspace: workspace) {
        case .present:
            show()
        case .restore:
            if workspace == .restored { store.migrateExistingWorkspace() }
            else if store.state.status == .inProgress { store.markSkipped() }
        case .unavailable:
            hide()
        }
    }

    func show(force: Bool = false) {
        if force { store.reset() }
        guard force || store.state.status == .unseen || store.state.status == .inProgress else { return }
        normalizeState()
        store.begin()
        transientError = nil
        panel.update(makeModel())
        panel.show()
    }

    func hide() {
        panel.hide()
    }

    func skip() {
        store.markSkipped()
        transientError = nil
        panel.hide()
    }

    func complete() {
        store.markCompleted()
        transientError = nil
        panel.hide()
    }

    func refresh() {
        guard panel.isVisible else { return }
        normalizeState()
        panel.update(makeModel())
    }

    func agentRecordChanged(_ record: AgentRecord) {
        guard record.id == store.state.agentID else { return }
        refresh()
    }

    func peerMessageChanged(_ message: PeerMessage) {
        guard message.id == store.state.sampleMessageID else { return }
        refresh()
    }

    private func primaryAction() {
        switch store.state.step {
        case .welcome:
            store.update(step: .provider)
            refresh()
        case .provider:
            guard selectedOption()?.isInstalled == true else {
                transientError = "Install a provider CLI first, or skip onboarding and open a terminal later."
                refresh()
                return
            }
            store.update(step: .workspace)
            refresh()
        case .workspace:
            store.update(step: .permissions)
            refresh()
        case .permissions:
            store.update(step: .voice)
            refresh()
        case .voice:
            guard store.state.voiceChoice != .undecided else {
                transientError = "Choose Voice or Text only before starting the agent."
                refresh()
                return
            }
            startSelectedAgent()
        case .firstTask:
            if store.state.sampleMessageID != nil {
                store.update(step: .finish)
                refresh()
            } else if let record = selectedAgentRecord(), record.state == .failed {
                startSelectedAgent()
            } else {
                sendExampleTask()
            }
        case .finish:
            complete()
        }
    }

    private func backAction() {
        let previous: OnboardingStep?
        switch store.state.step {
        case .welcome: previous = nil
        case .provider: previous = .welcome
        case .workspace: previous = .provider
        case .permissions: previous = .workspace
        case .voice: previous = .permissions
        case .firstTask: previous = .voice
        case .finish: previous = .firstTask
        }
        guard let previous else { return }
        store.update(step: previous)
        transientError = nil
        refresh()
    }

    private func selectProvider(_ id: String) {
        guard providers.contains(where: { $0.id == id }) else { return }
        store.selectProvider(id)
        transientError = nil
        refresh()
    }

    private func refreshProviders() {
        transientError = nil
        refresh()
    }

    private func selectPermissionMode(_ mode: AgentPermissionMode) {
        guard onSelectPermissionMode?(mode) ?? true else {
            transientError = "Permission mode was not changed."
            refresh()
            return
        }
        store.selectPermissionMode(mode)
        transientError = nil
        refresh()
    }

    private func selectVoice(_ choice: OnboardingVoiceChoice) {
        store.selectVoice(choice)
        transientError = nil
        if choice == .connect {
            // Enabling Voice also enables the local Fusion controls. Grok
            // OAuth is an optional second capability, so a missing session
            // must not make the whole Voice choice look inactive.
            onEnableVoiceBuddy?(true)
            switch GrokOAuthStore.shared.state() {
            case .connected:
                break
            case .missing, .expired, .invalid:
                onConnectVoice?()
            }
        } else {
            onEnableVoiceBuddy?(false)
        }
        refresh()
    }

    private func startSelectedAgent() {
        guard windowManager.isPersistenceOperational else {
            transientError = "Local persistence is unavailable; the agent was not started."
            refresh()
            return
        }
        guard let option = selectedOption(), option.isInstalled else {
            transientError = "The selected CLI was not found."
            refresh()
            return
        }
        if let existing = selectedAgentRecord() {
            if existing.state != .failed {
                store.update(step: .firstTask)
                transientError = nil
                refresh()
                return
            }
        }
        guard let launch = windowManager.spawnAgent(
            provider: option.provider,
            requestedName: nil,
            sourceAgentID: nil,
            spawnDepth: 0
        ) else {
            transientError = "The agent could not be started safely."
            refresh()
            return
        }
        store.setAgent(id: launch.agentID)
        store.update(step: .firstTask)
        transientError = nil
        refresh()
    }

    private func sendExampleTask() {
        guard let record = selectedAgentRecord() else {
            transientError = "The agent is no longer open."
            refresh()
            return
        }
        guard record.state == .ready else {
            transientError = "The provider is still starting. Wait until the agent is ready."
            refresh()
            return
        }
        guard let message = onSendExample?(record.name) else {
            transientError = "The example message could not be added to the peer inbox."
            refresh()
            return
        }
        store.setSampleMessage(id: message.id)
        transientError = nil
        refresh()
    }

    private func normalizeState() {
        guard store.state.agentID != nil else { return }
        guard selectedAgentRecord() == nil else { return }
        store.stateForCoordinatorResetAgent()
    }

    private func selectedAgentRecord() -> AgentRecord? {
        guard let agentID = store.state.agentID else { return nil }
        return windowManager.agentRecord(idOrName: agentID)
    }

    private func selectedOption() -> OnboardingProviderOption? {
        makeProviderOptions().first(where: { $0.provider.id == store.state.selectedProviderID })
            ?? makeProviderOptions().first(where: \.isInstalled)
            ?? makeProviderOptions().first
    }

    private func makeProviderOptions() -> [OnboardingProviderOption] {
        let workspace = windowManager.currentProject?.path
        return providers.map { provider in
            OnboardingProviderOption(
                provider: provider,
                availability: OnboardingProviderProbe.availability(provider: provider),
                capability: ProviderDelivery.capability(providerID: provider.id, workspace: workspace)
            )
        }
    }

    private func makeModel() -> OnboardingPanelModel {
        let options = makeProviderOptions()
        let availableSelection = options.first(where: { $0.provider.id == store.state.selectedProviderID })
            ?? options.first(where: \.isInstalled)
            ?? options.first
        if let availableSelection,
           store.state.selectedProviderID != availableSelection.provider.id {
            store.selectProvider(availableSelection.provider.id)
        }

        let permissionMode = AgentPermissionMode.resolve(store.state.selectedPermissionMode)
        if permissionMode.rawValue != store.state.selectedPermissionMode {
            store.selectPermissionMode(permissionMode)
        }

        let agent: OnboardingAgentSnapshot?
        if let record = selectedAgentRecord() {
            let readiness = windowManager.agentReadinessLabels()[record.name] ?? record.state.title
            agent = OnboardingAgentSnapshot(
                name: record.name,
                state: record.state,
                readiness: readiness,
                failureReason: record.failureReason
            )
        } else {
            agent = nil
        }

        let voice = OnboardingVoiceSnapshot(
            choice: store.state.voiceChoice,
            connection: GrokOAuthStore.shared.state(),
            buddyEnabled: AppConfig.load().grokRealtimeBuddyEnabled
        )

        let sample: PeerMessage?
        if let id = store.state.sampleMessageID {
            sample = try? windowManager.peerMessage(id: id, for: .user)
        } else {
            sample = nil
        }

        return OnboardingPanelModel(
            step: store.state.step,
            providers: options,
            selectedProviderID: store.state.selectedProviderID,
            permissionMode: permissionMode,
            projectName: windowManager.currentProject?.name ?? "(Default)",
            projectPath: windowManager.currentProject?.path,
            persistenceAvailable: windowManager.isPersistenceOperational,
            agent: agent,
            voice: voice,
            sampleMessage: sample,
            transientError: transientError
        )
    }
}

private extension OnboardingStore {
    /// Session identity is intentionally not restored across app launches;
    /// a persisted agent UUID is only useful while its card is alive.
    func stateForCoordinatorResetAgent() {
        state.agentID = nil
        state.sampleMessageID = nil
        if state.step == .firstTask || state.step == .finish {
            state.step = .workspace
        }
        state.updatedAt = Date()
        save()
    }
}
