import AppKit
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var config = AppConfig.load()
    private lazy var windowManager = WindowManager(config: config)
    private let commandBar = CommandBarController()
    private let commandFeedback = CommandFeedbackCenter()
    private lazy var commandFeedbackPanel = CommandFeedbackPanelController(center: commandFeedback)
    private lazy var popup = CommandCenterPopup()
    private lazy var activityOverview = ActivityOverviewPanel()
    private lazy var stickyNote = StickyNotePanel()
    private lazy var settingsPanel = SettingsPanel()
    private let onboardingStore = OnboardingStore()
    private lazy var onboardingPanel = OnboardingPanelController()
    private var onboardingCoordinator: OnboardingCoordinator?
    private var hotKey: HotKeyController?
    private var voice: VoiceCoordinator?
    private var grokRealtimeVoice: GrokRealtimeVoiceController?
    private var grokRealtimePanel: GrokRealtimeVoicePanel?
    private var grokRealtimeError: String?
    private let imageArtifacts = PaintADEImageArtifactStore()
    private let confirmationCoordinator = ConfirmationCoordinator()
    private enum GrokPendingConfirmation {
        case peerSend(toID: String, toName: String, text: String, conversationID: String?, replyToID: String?, imageID: String?, feedback: FeedbackChannel)
        case spawn(providerID: String, name: String?, task: String, conversationID: String?, feedback: FeedbackChannel)
        case closeAgent(id: String, name: String, feedback: FeedbackChannel)
        case closeBrowser(id: String, feedback: FeedbackChannel)
    }
    private var pendingGrokConfirmation: GrokPendingConfirmation?
    private var grokConfirmationHandle: ConfirmationCoordinator.Handle?
    private var grokOAuthLogin: Process?
    private var grokOAuthLoginTimeout: DispatchWorkItem?
    private var grokOAuthLoginTimedOut = false
    private var bridgeServer: BridgeServer?
    private var bridgeStartFailureReason: String?
    private var boardTickTimer: Timer?
    private var retentionTickTimer: Timer?
    private let audit = AuditRecorder()
    private var backgroundWindow: DesktopBackgroundWindow?
    private var dictationItem: NSMenuItem?
    private var grokRealtimeItem: NSMenuItem?
    private var voiceMenuItem: NSMenuItem?
    private var removeBackgroundItem: NSMenuItem?
    private var commandCenterItem: NSMenuItem?
    private var projektMenu: NSMenu?
    private var didCreateWorkspace = false
    private var startupFullscreenAttempts = 0
    private var startupFullscreenRequested = false
    private var startupFullscreenWatchdog: DispatchWorkItem?
    private var fullscreenTransitionWatchdog: DispatchWorkItem?
    private var fullscreenGate = FullscreenTransitionGate()
    private var windowedBackgroundFrame: NSRect?
    private let fullscreenTransitionTimeout: TimeInterval = 3.5
    /// Finder / shell URL events can arrive before the full-screen workspace
    /// exists. Keep them until WindowManager and VoiceCoordinator are ready.
    private var pendingDesktopURLs: [URL] = []
    private var pendingWorkspaceRestoreResult: WorkspaceRestoreResult?
    private var deferredOverlayReanchor: DispatchWorkItem?

    private var backgroundView: DesktopBackgroundView? {
        backgroundWindow?.contentView as? DesktopBackgroundView
    }

    /// Acquire the bridge ownership before any lazy Workspace/SQLite object is
    /// touched. A second app instance must stop before it can restore or save
    /// the first instance's session database.
    private func startBridgeBeforeWorkspace() -> Bool {
        let server = BridgeServer(
            resolveAuthority: { [weak self] token in
                self?.windowManager.bridgeAuthority(forToken: token) ?? .none
            }
        ) { [weak self] request, authority in
            guard let self else {
                return BridgeProtocol.Response(
                    requestID: request.id, ok: false, errorCode: .unavailable,
                    message: "The app is shutting down.", dataJSON: nil
                )
            }
            let response = self.handleBridgeRequest(request, authority: authority)
            // Every action is audited with the RESOLVED principal — never
            // the client-claimed agentID. The target is audit-shaped
            // (bounded, control-stripped) so no caller can inject content or
            // volume into the trail.
            self.audit.record(AuditEvent(
                action: "bridge." + request.cmd,
                source: authority.auditName,
                target: BridgeProtocol.auditShape(request.args["to"] ?? request.args["name"] ?? request.args["id"]),
                outcome: response.ok ? "ok" : "error:" + (response.errorCode?.rawValue ?? "unknown")
            ))
            return response
        }
        server.onRejected = { [weak self] request, errorCode in
            self?.audit.record(AuditEvent(
                action: "bridge.rejected",
                source: "extern",
                target: BridgeProtocol.auditShape(request.args["to"] ?? request.args["name"] ?? request.args["id"]),
                outcome: "error:" + errorCode.rawValue,
                detail: request.cmd
            ))
        }
        server.onPermissionsFailure = { [weak self] reason in
            self?.audit.record(AuditEvent(
                action: "security.permissions",
                source: "app",
                target: "",
                outcome: "error:chmod",
                detail: "filesystem-permissions"
            ))
        }
        server.onStartFailure = { [weak self] reason in
            self?.bridgeStartFailureReason = reason
            self?.audit.record(AuditEvent(
                action: "bridge.start",
                source: "app",
                target: "",
                outcome: "error:single-instance",
                detail: "single-instance-lock"
            ))
        }
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil {
            NSLog("[Bridge] SECURITY: running sandboxed — the paintade CLI bridge will not work")
            audit.record(AuditEvent(
                action: "security.permissions",
                source: "app", target: "",
                outcome: "error:sandbox",
                detail: "App Sandbox is incompatible with the CLI bridge"
            ))
        }
        bridgeStartFailureReason = nil
        guard server.start() else { return false }
        bridgeServer = server
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard startBridgeBeforeWorkspace() else {
            DispatchQueue.main.async {
                let reason = self.bridgeStartFailureReason
                    ?? "The bridge could not be started safely."
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = reason.contains("already running")
                    ? "PaintADE is already running"
                    : "PaintADE bridge could not start"
                alert.informativeText = reason
                alert.addButton(withTitle: "OK")
                alert.runModal()
                NSApp.terminate(nil)
            }
            return
        }
        installMenu()
        setupBackground()

        // Keep every floating surface on the workspace display. This avoids
        // opening a launcher or bar on the primary monitor when the full-
        // screen PaintADE workspace lives on another display.
        let workspaceScreen: () -> NSScreen? = { [weak self] in
            guard let background = self?.backgroundWindow else { return nil }
            if let screen = background.screen { return screen }
            // On a full-screen Space AppKit can occasionally leave
            // `NSWindow.screen` nil after the transition. The background
            // frame still belongs to one concrete display, which is a safe
            // anchor; a non-overlapping frame remains nil rather than
            // defaulting to the user's primary monitor.
            let displays = NSScreen.screens
            guard let frame = WorkspaceScreenGeometry.displayFrame(
                containing: background.frame,
                displays: displays.map(\.frame)
            ) else { return nil }
            return displays.first { $0.frame == frame }
        }
        windowManager.screenProvider = workspaceScreen
        windowManager.workspaceWindowProvider = { [weak self] in self?.backgroundWindow }
        commandBar.screenProvider = workspaceScreen
        commandFeedbackPanel.screenProvider = workspaceScreen
        commandBar.attach(to: backgroundWindow)
        commandBar.setVoiceControlsVisible(config.voiceInterfaceEnabled)
        commandFeedbackPanel.attach(to: backgroundWindow)
        popup.screenProvider = workspaceScreen
        popup.workspaceWindowProvider = { [weak self] in self?.backgroundWindow }
        popup.attach(to: commandBar.panel)
        activityOverview.screenProvider = workspaceScreen
        activityOverview.attach(to: backgroundWindow)
        stickyNote.screenProvider = workspaceScreen
        stickyNote.attach(to: backgroundWindow)
        settingsPanel.screenProvider = workspaceScreen
        settingsPanel.attach(to: backgroundWindow)
        onboardingPanel.screenProvider = workspaceScreen
        onboardingPanel.workspaceWindowProvider = { [weak self] in self?.backgroundWindow }
        onboardingPanel.attach(to: backgroundWindow)
        let onboarding = OnboardingCoordinator(
            windowManager: windowManager,
            panel: onboardingPanel,
            store: onboardingStore
        )
        onboarding.onSendExample = { [weak self] agentName in
            guard let self else { return nil }
            let input = "Tell \(agentName): \(OnboardingCoordinator.sampleTask)"
            let feedback = self.commandFeedback.begin(input: input, source: .typed, displaySource: "Onboarding")
            self.commandFeedbackPanel.show()
            guard let message = self.windowManager.sendPeerMessageFromUser(
                toName: agentName,
                text: OnboardingCoordinator.sampleTask
            ) else {
                let detail = self.windowManager.lastPeerMessageFailureMessage ?? "Peer message could not be sent."
                feedback.commandFailed(detail, targetName: agentName)
                feedback.respond(detail)
                return nil
            }
            feedback.peerMessageCreated(message)
            return message
        }
        onboarding.onSelectPermissionMode = { [weak self] mode in
            self?.selectAgentPermissionMode(mode) ?? false
        }
        onboarding.onEnableVoiceBuddy = { [weak self] enabled in
            self?.selectOnboardingVoiceMode(enabled)
            self?.onboardingCoordinator?.refresh()
        }
        onboarding.onConnectVoice = { [weak self] in
            self?.startGrokOAuthLogin()
            self?.onboardingCoordinator?.refresh()
        }
        onboarding.onNewProject = { [weak self] in self?.showNewProjectDialog() }
        onboarding.onOpenProject = { [weak self] in self?.windowManager.presentOpenProjectPanel() }
        onboardingCoordinator = onboarding
        windowManager.onCanvasViewportChanged = { [weak self] viewport in
            self?.backgroundView?.setCanvasViewport(viewport)
        }
        backgroundView?.onCanvasPan = { [weak self] delta in
            self?.windowManager.panCanvas(by: delta)
        }
        backgroundView?.onCanvasMagnify = { [weak self] magnification in
            self?.windowManager.magnifyCanvas(by: magnification)
        }
        backgroundView?.onImageDrop = { [weak self] url in
            self?.ingestImageArtifact(url) ?? false
        }
        backgroundView?.setCanvasViewport(windowManager.currentCanvasViewport)
        imageArtifacts.onChanged = { [weak self] artifacts in
            self?.grokRealtimePanel?.updateImageArtifacts(artifacts)
        }

        let voice = VoiceCoordinator(
            windowManager: windowManager,
            config: config,
            confirmationCoordinator: confirmationCoordinator
        )
        voice.onListeningChanged = { [weak self] listening in
            self?.updateDictationItem(listening: listening)
            self?.commandBar.setListening(listening)
        }
        voice.onVoiceTranscript = { [weak self] transcript in
            self?.commandBar.setLastTranscript(transcript)
        }
        voice.onVoiceCommand = { [weak self] transcript in
            self?.submitCommand(transcript, source: .voice)
        }
        voice.onExternalConfirmationAnswer = { [weak self] decision in
            self?.resolveGrokConfirmation(decision) ?? false
        }
        voice.onShowDesk = { [weak self] page in
            self?.openDesk(page)
        }
        self.voice = voice

        windowManager.auditEvent = { [weak self] event in
            self?.audit.record(event)
        }
        windowManager.onUserPeerMessageDispatched = { [weak self] message in
            guard let self else { return }
            // The shooting star is the hand-off for every user/voice send.
            // It must not depend on the Buddy being visible: text-only and
            // "hide Buddy" still dispatch from the command dock.
            self.ensureGrokRealtimePanel()
            let targetFrame = self.windowManager.agentFrame(idOrName: message.targetAgentID)
            self.grokRealtimePanel?.showDispatch(
                to: message.targetName,
                taskText: message.body,
                targetFrame: targetFrame,
                fallbackSource: NSPoint(
                    x: self.commandBar.panel.frame.midX,
                    y: self.commandBar.panel.frame.maxY
                ),
                revealBuddy: UserDispatchPresentation.revealBuddy(
                    voiceEnabled: self.config.voiceInterfaceEnabled,
                    buddyEnabled: self.config.grokRealtimeBuddyEnabled
                )
            )
        }
        windowManager.onUserPeerMessageDeliveryChanged = { [weak self] message, delivered in
            guard let self else { return }
            if delivered {
                self.grokRealtimePanel?.showDispatchDelivered(to: message.targetName)
            } else {
                self.grokRealtimePanel?.showDispatchFailed(to: message.targetName)
            }
        }
        windowManager.onPeerMessageChanged = { [weak self] message in
            self?.commandFeedback.update(message)
            self?.onboardingCoordinator?.peerMessageChanged(message)
        }
        windowManager.onAgentRecordChanged = { [weak self] record in
            self?.onboardingCoordinator?.agentRecordChanged(record)
        }
        windowManager.onImageDropped = { [weak self] controller, url in
            self?.stageImageArtifact(url, to: controller) ?? false
        }
        // Board compatibility housekeeping remains explicit and independent
        // from the removed Heavy Run stack.
        boardTickTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let staleAfter = self.config.boardStaleAfterSec
            if self.windowManager.boardCenter.refreshStale(staleAfter: staleAfter) {
                self.windowManager.notifyBoardActivityChanged()
            }
        }
        // SessionStore also prunes during schema migration. Keep the same
        // centralized policy alive during long-running sessions without
        // surfacing a notification for ordinary cleanup.
        _ = windowManager.runStorageRetentionTick()
        retentionTickTimer = Timer.scheduledTimer(
            withTimeInterval: PaintADEStorageRetention.periodicTickInterval,
            repeats: true
        ) { [weak self] _ in
            _ = self?.windowManager.runStorageRetentionTick()
        }

        // Command bar wiring (replaces the icon dock + listening pill).
        commandBar.onOpenProvider = { [weak self] provider in
            self?.windowManager.openWindow(for: provider)
        }
        commandBar.onOpenBrowser = { [weak self] in
            self?.windowManager.openBrowser()
        }
        commandBar.onTypedCommand = { [weak self] text in
            guard let self else { return false }
            if self.popup.commitFromCommandBar(text) { return true }
            self.submitCommand(text, source: .typed)
            return false
        }
        commandBar.onCommandCommit = { [weak self] text in
            self?.popup.hide()
            self?.submitCommand(text, source: .typed)
        }
        commandBar.onCommandTextChanged = { [weak self] text in
            guard let self else { return }
            self.popup.updateQuery(text)
            self.commandBar.ensureCommandFieldFocus()
        }
        commandBar.onCommandFocusChanged = { [weak self] focused in
            if focused {
                self?.popup.show()
            } else {
                self?.popup.hide()
            }
        }
        commandBar.onCommandEscape = { [weak self] in
            self?.popup.hide()
        }
        commandBar.onCommandNavigate = { [weak self] delta in
            self?.popup.navigate(delta) ?? false
        }
        commandBar.onCommandTab = { [weak self] in
            self?.popup.autocomplete() ?? false
        }
        commandBar.onMicClick = { [weak self] in
            guard let self, self.config.voiceInterfaceEnabled else { return }
            self.voice?.toggleDictation()
        }
        commandBar.onGrokVoiceClick = { [weak self] in
            self?.toggleGrokRealtimeVoice()
        }
        commandBar.onOpenCommandCenter = { [weak self] in
            self?.popup.toggle()
        }
        commandBar.onOpenActivityOverview = { [weak self] in
            self?.openDesk(.team)
        }
        commandBar.onOpenSettings = { [weak self] in
            self?.settingsPanel.toggle()
        }
        commandBar.onArrangeWindows = { [weak self] in
            self?.windowManager.arrangeWindowsNow()
        }
        commandBar.onRequestKeyReturn = { [weak self] in
            guard let self, NSApp.isActive else { return }
            _ = self.windowManager.activateLastFocusedAgent()
        }
        commandBar.onNewProject = { [weak self] in self?.showNewProjectDialog() }
        commandBar.onOpenProject = { [weak self] in self?.windowManager.presentOpenProjectPanel() }
        commandBar.onSwitchProject = { [weak self] id in self?.windowManager.switchProject(to: id) }
        commandBar.projectMenuModel = { [weak self] in
            guard let self else { return [.new, .open] }
            var items: [ProjectItem] = self.windowManager.projects.map { p in
                .project(id: p.id, name: p.name, isCurrent: p.id == self.windowManager.currentProject?.id)
            }
            items.append(.separator)
            items.append(.new)
            items.append(.open)
            return items
        }
        commandBar.setProjectLabel(windowManager.currentProject?.name ?? "(Standard)")
        commandBar.confirmationModeProvider = { [weak self] in self?.config.confirmMode ?? "dangerous" }
        commandBar.onSelectConfirmationMode = { [weak self] mode in
            self?.selectConfirmationMode(mode)
        }
        commandBar.autoArrangeModeProvider = { [weak self] in
            self?.windowManager.currentAutoArrangeMode ?? .defaultMode
        }
        commandBar.onSelectAutoArrangeMode = { [weak self] mode in
            self?.selectAutoArrangeMode(mode)
        }
        commandBar.agentPermissionModeProvider = { [weak self] in
            self?.windowManager.currentAgentPermissionMode ?? .defaultMode
        }
        commandBar.onSelectAgentPermissionMode = { [weak self] mode in
            self?.selectAgentPermissionMode(mode)
        }
        commandBar.backgroundScrimProvider = { [weak self] in self?.config.backgroundScrim ?? 0.14 }
        commandBar.onSelectBackgroundScrim = { [weak self] value in
            guard let self else { return }
            self.backgroundView?.setBackgroundScrim(value)
            self.config = AppConfig.load()
        }
        settingsPanel.configProvider = { [weak self] in
            self?.config ?? AppConfig.load()
        }
        settingsPanel.onSaveAPIKeys = { [weak self] groq, dashscope in
            self?.saveAPIKeys(groq: groq, dashscope: dashscope)
        }
        settingsPanel.onSelectSTTEngine = { [weak self] engine in
            self?.selectSTTEngine(engine)
        }
        settingsPanel.onSelectTTSEngine = { [weak self] engine in
            self?.selectTTSEngine(engine)
        }
        settingsPanel.voiceInterfaceEnabledProvider = { [weak self] in
            self?.config.voiceInterfaceEnabled ?? false
        }
        settingsPanel.onSelectVoiceInterfaceEnabled = { [weak self] enabled in
            self?.selectVoiceInterfaceEnabled(enabled)
        }
        settingsPanel.onTestVoice = { [weak self] in
            self?.windowManager.speech.speak("PaintADE. The voice is ready.")
        }
        settingsPanel.grokOAuthStatusProvider = {
            GrokOAuthStore.shared.statusLabel()
        }
        settingsPanel.grokRealtimeStatusProvider = { [weak self] in
            if self?.grokRealtimeVoice?.isRunning == true { return "Running · native macOS Voice" }
            if self?.grokRealtimeVoice?.isActive == true { return "Starting · native macOS Voice" }
            switch GrokOAuthStore.shared.state() {
            case .connected:
                return "Available · Grok OAuth"
            case .missing:
                return "Unavailable · connect Grok OAuth"
            case .expired:
                return "Refresh needed · Grok OAuth"
            case .invalid:
                return "Unavailable · Grok OAuth unreadable"
            }
        }
        settingsPanel.grokRealtimeRunningProvider = { [weak self] in
            self?.grokRealtimeVoice?.isRunning == true || self?.grokRealtimeVoice?.isActive == true
        }
        settingsPanel.grokVoiceProvider = { [weak self] in
            self?.config.grokRealtimeVoice ?? "eve"
        }
        settingsPanel.grokBuddyEnabledProvider = { [weak self] in
            self?.config.grokRealtimeBuddyEnabled ?? false
        }
        settingsPanel.onConnectGrokOAuth = { [weak self] in
            self?.startGrokOAuthLogin()
        }
        settingsPanel.onStartGrokRealtime = { [weak self] in
            self?.startGrokRealtimeVoice()
        }
        settingsPanel.onStopGrokRealtime = { [weak self] in
            self?.stopGrokRealtimeVoice()
        }
        settingsPanel.onSelectGrokVoice = { [weak self] voice in
            self?.selectGrokRealtimeVoice(voice)
        }
        settingsPanel.onSelectGrokBuddyEnabled = { [weak self] enabled in
            self?.selectGrokRealtimeBuddyEnabled(enabled)
        }
        settingsPanel.confirmationModeProvider = commandBar.confirmationModeProvider
        settingsPanel.onSelectConfirmationMode = { [weak self] mode in
            self?.commandBar.onSelectConfirmationMode?(mode)
        }
        settingsPanel.agentPermissionModeProvider = commandBar.agentPermissionModeProvider
        settingsPanel.onSelectAgentPermissionMode = { [weak self] mode in
            self?.commandBar.onSelectAgentPermissionMode?(mode)
        }
        settingsPanel.backgroundScrimProvider = commandBar.backgroundScrimProvider
        settingsPanel.onSelectBackgroundScrim = { [weak self] value in
            self?.commandBar.onSelectBackgroundScrim?(value)
        }
        settingsPanel.wallpaperProvider = { AppConfig.load().backgroundImage }
        settingsPanel.onSelectWallpaper = { [weak self] filename in
            self?.applyBundledWallpaper(filename: filename)
            self?.settingsPanel.refreshIfVisible()
        }
        settingsPanel.onChooseCustomWallpaper = { [weak self] in
            self?.settingsPanel.hide()
            self?.chooseBackground(nil)
        }
        settingsPanel.onRemoveWallpaper = { [weak self] in
            self?.backgroundView?.removeBackground()
            self?.settingsPanel.refreshIfVisible()
        }
        settingsPanel.autoArrangeModeProvider = commandBar.autoArrangeModeProvider
        settingsPanel.onSelectAutoArrangeMode = { [weak self] mode in
            self?.commandBar.onSelectAutoArrangeMode?(mode)
        }
        settingsPanel.activityOverviewProvider = { [weak self] in
            self?.windowManager.activityOverview()
                ?? WorkspaceActivityOverview(agents: [], messages: [], browsers: [])
        }
        settingsPanel.onOpenActivityOverview = { [weak self] in
            // This row is an explicit "Open" action. It must be idempotent
            // even if a previous workspace-screen transition left the panel's
            // presentation request pending.
            self?.openDesk(.team)
        }
        commandBar.setYoloMode(config.confirmMode == "yolo")
        commandBar.setAutoArrangeMode(windowManager.currentAutoArrangeMode)
        windowManager.onCloseRequest = { [weak self] name in
            self?.confirmCloseAgent(named: name)
        }
        windowManager.onActivityChanged = { [weak self] in
            self?.activityOverview.refreshIfVisible()
            self?.stickyNote.reloadIfVisible(force: false)
            self?.onboardingCoordinator?.refresh()
        }
        windowManager.onProjectsChanged = { [weak self] in
            guard let self else { return }
            self.rebuildProjektMenu()
            self.commandBar.setProjectLabel(self.windowManager.currentProject?.name ?? "(Standard)")
            self.activityOverview.refreshIfVisible()
            self.stickyNote.reloadIfVisible(force: true)
            self.onboardingCoordinator?.refresh()
        }
        rebuildProjektMenu()

        // Spotlight-style launcher + global hotkey (⌥Space).
        popup.agentsProvider = { [weak self] in self?.windowManager.visibleAgents() ?? [] }
        popup.onFocusAgent = { [weak self] name in
            guard let self else { return }
            self.completeCommandAction("Focus \(name)") { feedback in
                if self.windowManager.focus(name: name) {
                    feedback.commandComplete("\(name) is in focus", targetName: name)
                } else {
                    feedback.commandFailed("\(name) could not be focused", targetName: name)
                }
            }
        }
        popup.onOpenProvider = { [weak self] provider in
            guard let self else { return }
            self.completeCommandAction("Open \(provider.label)") { feedback in
                let name = self.windowManager.openWindow(for: provider)
                feedback.commandComplete("\(name) started", targetName: name)
            }
        }
        popup.onOpenBrowser = { [weak self] in
            guard let self else { return }
            self.completeCommandAction("Open browser") { feedback in
                _ = self.windowManager.openBrowser()
                feedback.commandComplete("Browser opened")
            }
        }
        popup.onDispatchTyped = { [weak self] text in
            self?.submitCommand(text, source: .typed)
        }
        popup.onNewProject = { [weak self] in
            guard let self else { return }
            self.completeCommandAction("New project") { feedback in
                self.showNewProjectDialog()
                feedback.commandComplete("New project dialog opened")
            }
        }
        popup.onOpenProject = { [weak self] in
            guard let self else { return }
            self.completeCommandAction("Open project") { feedback in
                self.windowManager.presentOpenProjectPanel()
                feedback.commandComplete("Project picker opened")
            }
        }
        popup.onOpenSettings = { [weak self] in
            guard let self else { return }
            self.completeCommandAction("Open settings") { feedback in
                self.settingsPanel.show()
                feedback.commandComplete("Settings opened")
            }
        }
        popup.onOpenDesk = { [weak self] page in
            guard let self else { return }
            let title: String
            switch page {
            case .team: title = "Mission Control"
            case .memory: title = "Memory"
            case .progress: title = "Progress"
            case .note: title = "Sticky note"
            }
            self.completeCommandAction(title) { feedback in
                self.openDesk(page)
                feedback.commandComplete("\(title) opened")
            }
        }
        popup.onSwitchProject = { [weak self] id in
            guard let self else { return }
            let project = self.windowManager.projects.first(where: { $0.id == id })
            self.completeCommandAction("Switch project") { feedback in
                guard let project else {
                    feedback.commandFailed("Project is no longer available")
                    return
                }
                if project.id == self.windowManager.currentProject?.id {
                    feedback.commandComplete("Already in \(project.name)")
                } else {
                    self.windowManager.switchProject(to: project.id)
                    feedback.commandComplete("Switched to \(project.name)")
                }
            }
        }
        popup.projectsProvider = { [weak self] in
            guard let self else { return [] }
            return self.windowManager.projects.map { p in
                (id: p.id, name: p.name, isCurrent: p.id == self.windowManager.currentProject?.id)
            }
        }
        popup.commandTextProvider = { [weak self] in self?.commandBar.commandText ?? "" }
        popup.onRequestCommandFocus = { [weak self] in self?.commandBar.focusCommandField() }
        popup.onReplaceCommandText = { [weak self] text in self?.commandBar.setCommandText(text) }
        popup.onCommandSelection = { [weak self] in
            self?.commandBar.clearCommandField()
            self?.commandBar.blurFieldOnly()
        }
        activityOverview.overviewProvider = { [weak self] in
            self?.windowManager.activityOverview() ?? WorkspaceActivityOverview(agents: [], messages: [], browsers: [])
        }
        activityOverview.deskProvider = { [weak self] in
            self?.windowManager.workspaceDeskSnapshot() ?? .empty
        }
        activityOverview.onDeskAction = { [weak self] action in
            self?.handleDeskAction(action)
        }
        activityOverview.boardSnapshotProvider = { [weak self] in
            guard let self else { return nil }
            guard self.windowManager.boardCenter.hasActiveSession else { return nil }
            return try? self.windowManager.boardCenter.snapshot(for: .user)
        }
        activityOverview.auditProvider = { [weak self] in
            self?.audit.recent ?? []
        }
        activityOverview.onFocusAgent = { [weak self] name in
            _ = self?.windowManager.focus(name: name)
        }
        stickyNote.textProvider = { [weak self] in
            self?.windowManager.loadStickyText() ?? ""
        }
        stickyNote.projectNameProvider = { [weak self] in
            self?.windowManager.currentProject?.name ?? "Default page"
        }
        stickyNote.focusedAgentProvider = { [weak self] in
            self?.windowManager.focusedVisibleAgentName()
        }
        stickyNote.pageIDProvider = { [weak self] in
            self?.windowManager.deskPageID() ?? WorkspaceDesk.defaultPageID
        }
        stickyNote.onSave = { [weak self] text, pageID in
            self?.windowManager.saveStickyText(text, pageID: pageID) ?? false
        }
        stickyNote.onSend = { [weak self] in
            self?.sendStickyNoteThroughUserPath() ?? (false, nil, "Sticky note could not be sent.")
        }

        commandBar.onEmptyCommit = { [weak self] in self?.popup.show() }

        let hotKey = HotKeyController()
        hotKey.onFire = { [weak self] in
            self?.popup.toggle()
        }
        hotKey.onVoiceFire = { [weak self] in
            self?.toggleGrokRealtimeVoice()
        }
        self.hotKey = hotKey
        updateCommandCenterMenuShortcut(hotKey.registeredCombo)
        updateGrokRealtimeMenuItem()

        // Enter PaintADE's dedicated full-screen Space. The in-app command
        // dock remains part of that workspace; the separate Spotlight palette
        // is hidden until its hotkey is used. Workspace creation waits for the
        // Space transition so restored cards cannot be born on the old Space.
        DispatchQueue.main.async { [weak self] in
            self?.requestStartupFullscreen()
        }
    }

    // Keep the app alive (the dock persists) even when all agent windows are closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Single ingress for the typed dock, Command-Center and Fusion Voice.
    /// The command entry is visual for both modalities; Fusion Voice also
    /// receives the same response through the configured speech channel.
    private func submitCommand(_ text: String, source: InputSource) {
        guard let voice else { return }

        // “Ja”/“Nein” belongs to the already visible command. Do not create a
        // second history row for the confirmation answer itself.
        if voice.isAwaitingConfirmation {
            commandFeedbackPanel.show()
            let answerFeedback: FeedbackChannel = source == .voice
                ? windowManager.speech
                : SilentFeedbackChannel()
            voice.dispatch(text, source: source, feedback: answerFeedback)
            return
        }

        let visual = commandFeedback.begin(
            input: text,
            source: source,
            displaySource: source == .voice ? "FUSION VOICE" : "TEXT"
        )
        commandFeedbackPanel.show()
        let feedback: FeedbackChannel = source == .voice
            ? CompositeFeedbackChannel([visual, windowManager.speech])
            : visual
        voice.dispatch(text, source: source, feedback: feedback)
    }

    /// Result selections from the integrated command surface use the same
    /// ephemeral visual feedback as free-form typed commands. The action is
    /// deliberately supplied by the caller because not every palette action
    /// is a VoiceIntent (for example, opening the settings panel).
    private func completeCommandAction(
        _ input: String,
        perform: (CommandFeedbackChannel) -> Void
    ) {
        let feedback = commandFeedback.begin(
            input: input,
            source: .typed,
            displaySource: "COMMAND SEARCH"
        )
        commandFeedbackPanel.show()
        perform(feedback)
    }

    // PaintADE owns workspace persistence through SessionStore/WindowManager.
    // Letting AppKit restore its own window archive as well can resurrect an
    // unidentified pre-fullscreen window during launch and split the cards
    // across Spaces. Native state restoration is therefore deliberately off;
    // the saved Canvas is the single source of truth.
    @objc(applicationShouldRestoreState:)
    func applicationShouldRestoreState(_ app: NSApplication) -> Bool {
        false
    }

    @objc(applicationShouldSaveState:)
    private func applicationShouldSaveState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Explicitly end provider PTYs before AppKit tears down the process.
        // This avoids leaving independent CLI/MCP children alive after the
        // canvas application has exited.
        boardTickTimer?.invalidate()
        boardTickTimer = nil
        retentionTickTimer?.invalidate()
        retentionTickTimer = nil
        grokRealtimeVoice?.stop()
        grokRealtimeVoice = nil
        grokRealtimePanel?.hide()
        grokRealtimePanel = nil
        grokOAuthLogin?.terminate()
        grokOAuthLogin = nil
        grokOAuthLoginTimeout?.cancel()
        grokOAuthLoginTimeout = nil
        bridgeServer?.stop()
        bridgeServer = nil
        windowManager.shutdownForAppTermination()
    }

    /// Local agent CLIs can ask the already-running desktop to create cards or
    /// deliver a task via `open 'paintade://…'`. This is intentionally a
    /// scheme handler rather than a network API: nothing listens on a port and
    /// the app's normal validation / confirmation flow remains in charge.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard didCreateWorkspace else {
            pendingDesktopURLs.append(contentsOf: urls)
            // Bounded: a long pre-workspace window must not grow the queue
            // without limit (oldest dropped — each URL is only refused).
            // The trim itself leaves ONE coalesced, content-free audit event
            // (a count, never URL data) so "every attempt is audited" holds
            // in aggregate without rewarding a spray with event volume.
            if pendingDesktopURLs.count > 20 {
                let dropped = pendingDesktopURLs.count - 20
                pendingDesktopURLs.removeFirst(dropped)
                audit.record(AuditEvent(
                    action: "url.rejected",
                    source: "url",
                    target: "queue",
                    outcome: "dropped",
                    detail: "count:\(dropped)"
                ))
            }
            return
        }
        urls.forEach(handleDesktopURL)
    }

    // MARK: NSWindowDelegate

    func windowWillEnterFullScreen(_ notification: Notification) {
        guard let backgroundWindow,
              (notification.object as AnyObject?) === backgroundWindow else { return }
        _ = beginFullscreenTransition(to: .fullscreen)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        guard let backgroundWindow,
              (notification.object as AnyObject?) === backgroundWindow else { return }
        _ = beginFullscreenTransition(to: .windowed)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let backgroundWindow,
              (notification.object as AnyObject?) === backgroundWindow else { return }
        startupFullscreenAttempts = 0
        startupFullscreenRequested = false
        startupFullscreenWatchdog?.cancel()
        startupFullscreenWatchdog = nil
        // Create (or re-show) the workspace now that we are on the full-screen
        // Space, so the windows are born on the same Space as the background.
        // The transition gate is still active here: ensureWorkspace records
        // state and launches/restores cards, but does not run a second canvas
        // projection before the single settled completion pass below.
        ensureWorkspace(presentOverlays: false)
        completeFullscreenTransition(actual: .fullscreen)
        presentWorkspaceOverlays()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let backgroundWindow,
              (notification.object as AnyObject?) === backgroundWindow else { return }
        // Restore the validated normal frame before re-projecting cards. The
        // parent frame is the physical canvas in windowed mode too.
        restoreWindowedBackgroundFrame()
        completeFullscreenTransition(actual: .windowed)
    }

    private func beginFullscreenTransition(to target: WorkspaceFullscreenMode) -> UInt64? {
        guard let backgroundWindow else { return nil }
        let actual = WorkspaceFullscreenMode(
            fullscreen: backgroundWindow.styleMask.contains(.fullScreen)
        )
        if actual == .windowed, target == .fullscreen {
            windowedBackgroundFrame = backgroundWindow.frame
        }

        let generation = fullscreenGate.begin(target: target)
        windowManager.beginWorkspaceTransition()
        fullscreenTransitionWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            self?.handleFullscreenTransitionTimeout(generation: generation, target: target)
        }
        fullscreenTransitionWatchdog = watchdog
        DispatchQueue.main.asyncAfter(
            deadline: .now() + fullscreenTransitionTimeout,
            execute: watchdog
        )
        return generation
    }

    private func completeFullscreenTransition(actual: WorkspaceFullscreenMode) {
        fullscreenTransitionWatchdog?.cancel()
        fullscreenTransitionWatchdog = nil
        let followUp = fullscreenGate.complete(actual: actual)
        windowManager.completeWorkspaceTransition()
        // completeWorkspaceTransition performs the one card/browser/proxy
        // projection for this physical transition. Overlay anchoring must not
        // call back into WindowManager and project the canvas a second time.
        reanchorWorkspaceOverlays(projectWorkspace: false)
        // AppKit can deliver the completion notification just before the new
        // Space has finished publishing overlay metadata. A deferred pass
        // therefore settles child-window ownership and overlays only.
        scheduleWorkspaceOverlayReanchor(projectWorkspace: false)

        guard let followUp else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.startFullscreenTransition(to: followUp)
        }
    }

    private func handleFullscreenTransitionTimeout(
        generation: UInt64,
        target: WorkspaceFullscreenMode
    ) {
        guard fullscreenGate.generation == generation,
              fullscreenGate.isTransitioning,
              let backgroundWindow else { return }

        let actual = WorkspaceFullscreenMode(
            fullscreen: backgroundWindow.styleMask.contains(.fullScreen)
        )
        let followUp = fullscreenGate.recover(actual: actual)
        fullscreenTransitionWatchdog = nil
        windowManager.completeWorkspaceTransition()

        if actual == .fullscreen {
            startupFullscreenAttempts = 0
            startupFullscreenRequested = false
            ensureWorkspace()
        } else if target == .fullscreen,
                  startupFullscreenRequested,
                  startupFullscreenAttempts < 2 {
            requestStartupFullscreen()
        } else {
            startupFullscreenRequested = false
            ensureWorkspace()
        }

        if let followUp, followUp != actual {
            DispatchQueue.main.async { [weak self] in
                self?.startFullscreenTransition(to: followUp)
            }
        }
    }

    private func startFullscreenTransition(to target: WorkspaceFullscreenMode) {
        guard let backgroundWindow else { return }
        // A physical transition is already in flight. The gate retains the
        // final desired target; the completion callback will start any
        // required follow-up after AppKit reaches the current target.
        guard !fullscreenGate.isTransitioning else { return }
        let actual = WorkspaceFullscreenMode(
            fullscreen: backgroundWindow.styleMask.contains(.fullScreen)
        )
        guard actual != target else {
            let followUp = fullscreenGate.complete(actual: actual)
            windowManager.completeWorkspaceTransition()
            if let followUp, followUp != actual {
                startFullscreenTransition(to: followUp)
            }
            return
        }

        _ = beginFullscreenTransition(to: target)
        backgroundWindow.makeKeyAndOrderFront(nil)
        backgroundWindow.toggleFullScreen(nil)
    }

    private func restoreWindowedBackgroundFrame() {
        guard let backgroundWindow,
              let candidate = windowedBackgroundFrame else { return }
        let visibleFrame = backgroundWindow.screen?.visibleFrame
            ?? NSScreen.screens.first(where: { $0.frame.intersects(candidate) })?.visibleFrame
        guard let visibleFrame else { return }
        let frame = WorkspaceWindowGeometry.clampedWindowedFrame(candidate, within: visibleFrame)
        if backgroundWindow.frame != frame {
            backgroundWindow.setFrame(frame, display: true, animate: false)
        }
        windowedBackgroundFrame = frame
    }

    private func cancelStartupFullscreenRequest() {
        startupFullscreenRequested = false
        startupFullscreenWatchdog?.cancel()
        startupFullscreenWatchdog = nil
    }

    private func requestStartupFullscreen() {
        guard let backgroundWindow else { return }
        if fullscreenGate.mode == .fullscreen, !fullscreenGate.isTransitioning {
            ensureWorkspace()
            return
        }
        guard !fullscreenGate.isTransitioning else { return }
        guard startupFullscreenAttempts < 2 else {
            NSLog("[Workspace] fullscreen unavailable after startup retries; restoring cards in the current space")
            startupFullscreenRequested = false
            ensureWorkspace()
            return
        }

        startupFullscreenAttempts += 1
        startupFullscreenRequested = true
        windowedBackgroundFrame = backgroundWindow.frame
        _ = beginFullscreenTransition(to: .fullscreen)
        NSApp.activate(ignoringOtherApps: true)
        backgroundWindow.makeKeyAndOrderFront(nil)
        backgroundWindow.toggleFullScreen(nil)

        let generation = fullscreenGate.generation
        startupFullscreenWatchdog?.cancel()
        let retry = DispatchWorkItem { [weak self] in
            guard let self,
                  self.fullscreenGate.generation == generation,
                  self.startupFullscreenRequested else { return }
            self.startupFullscreenWatchdog = nil
            // The transition watchdog owns the bounded retry. This callback
            // only prevents a stale launch intent from surviving indefinitely.
        }
        startupFullscreenWatchdog = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: retry)
    }

    private func ensureWorkspace(presentOverlays: Bool = true) {
        let mayProjectWorkspace = !fullscreenGate.isTransitioning
        if !didCreateWorkspace {
            didCreateWorkspace = true
            let restoreResult = windowManager.restoreOrCreateDefaults(
                createDefaults: false,
                deferPresentation: fullscreenGate.isTransitioning
            )
            pendingWorkspaceRestoreResult = restoreResult
        }
        if presentOverlays && mayProjectWorkspace {
            presentWorkspaceOverlays()
        }
    }

    /// Present workspace-owned overlays only after a physical Space/fullscreen
    /// transition has settled. The card/browser projection is owned by the
    /// transition completion path; this method only attaches and orders the
    /// overlays, so opening onboarding cannot trigger a second canvas pass.
    private func presentWorkspaceOverlays() {
        guard didCreateWorkspace else { return }
        commandBar.show()
        ensureGrokRealtimePanel()
        if let restoreResult = pendingWorkspaceRestoreResult {
            pendingWorkspaceRestoreResult = nil
            onboardingCoordinator?.showIfNeeded(workspace: restoreResult)
        }
        let queued = pendingDesktopURLs
        pendingDesktopURLs.removeAll()
        queued.forEach(handleDesktopURL)
        reanchorWorkspaceOverlays(projectWorkspace: false)
        scheduleWorkspaceOverlayReanchor(projectWorkspace: false)
    }

    /// Throttle state for the spoken URL refusal (every attempt is audited;
    /// speech coalesces so a spraying process cannot drown the app's audio).
    private var lastURLRefusalSpokenAt: Date?

    private func handleDesktopURL(_ url: URL) {
        guard let command = DesktopCommand.parse(url) else {
            // Garbage / unknown hosts are audited distinctly (detail
            // "unparseable", target = host only — never the query string).
            audit.record(URLBridgePolicy.garbageRefusalEvent(url: url))
            speakURLRefusal("I could not execute this PaintADE command.")
            return
        }

        // SECURITY: the URL scheme is registered for compatibility (removing
        // the registration would let another app squat it and harvest what
        // users send), but it is unauthenticated — ANY local process can
        // `open paintade://…`. No stateful command (spawn, task, browser,
        // focus) is executed here; all control traffic goes through the
        // capability bridge. Never an NSAlert from URL input (web-triggerable
        // modals are a UI-abuse surface) — voice + audit is the whole
        // feedback channel, since `open` has no return path.
        switch URLBridgePolicy.disposition(for: command) {
        case .rejected:
            audit.record(URLBridgePolicy.refusalEvent(for: command))
            speakURLRefusal("URL commands are disabled — use the paintade command in Terminal.")
        }
    }

    private func speakURLRefusal(_ message: String) {
        let now = Date()
        guard URLBridgePolicy.shouldSpeak(now: now, lastSpoken: lastURLRefusalSpokenAt) else { return }
        lastURLRefusalSpokenAt = now
        windowManager.speech.respond(message)
    }

    // MARK: Bridge handler (token-protected CLI protocol)

    // MARK: Bridge commands

    /// Bounds agent-driven peer-spawn chains. User-created cards remain
    /// unrestricted; the server derives the depth from the live registry.
    static let globalSpawnCeiling = 12
    private static let peerSpawnDepthCeiling = 3

    private func handleBridgeRequest(_ request: BridgeProtocol.Request, authority: CallerAuthority) -> BridgeProtocol.Response {
        // The token resolver is the source of truth. A claimed agent id is
        // only useful for detecting a spoofing attempt and is never used for
        // authorization or attribution.
        if case .agent(let identity) = authority,
           let claimed = request.agentID,
           claimed != identity.agentID {
            audit.record(AuditEvent(
                action: "bridge.identity-mismatch",
                source: identity.name,
                target: identity.agentID,
                outcome: "spoof-attempt",
                detail: "claimed-agent-id-mismatch"
            ))
        }

        guard let command = BridgeProtocol.Command(rawValue: request.cmd) else {
            return bridgeResponse(request, ok: false, error: .unknownCommand, message: "Unknown command.", data: nil)
        }

        switch command {
        case .agents:
            let records = windowManager.agentRecords()
            return bridgeResponse(
                request,
                message: "\(records.count) agent(s) open.",
                data: records.map(agentRecordData)
            )

        case .preview:
            return handlePreviewRequest(request, authority: authority)

        case .browser:
            guard didCreateWorkspace else { return workspaceStarting(request) }
            let target: URL
            if let rawURL = cleanArg(request.args["url"], max: 12_000) {
                guard let parsed = URL(string: rawURL), BrowserNavigation.isWebURL(parsed) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Only http/https addresses are allowed.", data: nil)
                }
                target = parsed
            } else {
                target = URL(string: "https://www.google.com")!
            }
            let sourceName: String?
            if case .agent(let identity) = authority { sourceName = identity.name } else { sourceName = nil }
            guard let browserID = windowManager.openBrowser(url: target, sourceName: sourceName) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "The browser card could not be opened.", data: nil)
            }
            return bridgeResponse(request, message: "Browser card opened.", data: ["browserID": browserID, "url": target.absoluteString])

        case .focus:
            guard didCreateWorkspace else { return workspaceStarting(request) }
            guard let reference = cleanArg(request.args["name"], max: 80)
                    ?? cleanArg(request.args["id"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Name or ID is missing.", data: nil)
            }
            let resolved = windowManager.agentRecord(idOrName: reference)?.name ?? reference
            guard windowManager.focus(name: resolved) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "No agent named \(reference) was found.", data: nil)
            }
            return bridgeResponse(request, message: "\(resolved) is focused.", data: nil)

        case .spawn, .assign, .result, .collect, .board:
            return handleBoardRequest(request, authority: authority, command: command)

        case .peerSpawn, .peerSend, .peerInbox, .peerGet, .peerComplete,
             .memoryWrite, .memoryRead, .memorySearch:
            return handlePeerRequest(request, authority: authority, command: command)
        }
    }

    // MARK: Role-neutral peer bridge

    private func handlePeerRequest(
        _ request: BridgeProtocol.Request,
        authority: CallerAuthority,
        command: BridgeProtocol.Command
    ) -> BridgeProtocol.Response {
        guard didCreateWorkspace else { return workspaceStarting(request) }
        do {
            switch command {
            case .peerSpawn:
                guard let providerID = cleanArg(request.args["provider"], max: 40),
                      let provider = Provider.resolve(id: providerID),
                      !provider.isPlainShell else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Provider is missing or unknown.", data: nil)
                }
                if case .agent(let identity) = authority {
                    let spawned = windowManager.agentRecords().filter { $0.depth > 0 }.count
                    guard spawned < AppDelegate.globalSpawnCeiling else {
                        return bridgeResponse(request, ok: false, error: .conflict, message: "The global spawn limit has been reached.", data: nil)
                    }
                    let depth = (windowManager.agentRecord(idOrName: identity.agentID)?.depth ?? 0) + 1
                    guard depth <= AppDelegate.peerSpawnDepthCeiling else {
                        return bridgeResponse(request, ok: false, error: .conflict, message: "The peer spawn depth limit has been exceeded.", data: nil)
                    }
                }
                let spawnDepth = authority.agentID == nil
                    ? 0
                    : authority.agentDepth(windowManager: windowManager) + 1
                guard validOptionalArg(request.args, "task", max: PeerMessaging.maxMessageLength),
                      validOptionalArg(request.args, "name", max: 80),
                      validOptionalArg(request.args, "conversation_id", max: PeerMessaging.maxConversationIDLength) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Spawn optional arguments are invalid.", data: nil)
                }
                let task = cleanArg(request.args["task"], max: PeerMessaging.maxMessageLength)
                let conversationID = cleanArg(request.args["conversation_id"], max: PeerMessaging.maxConversationIDLength)
                guard !request.args.keys.contains("conversation_id") || conversationID != nil else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "conversation_id is invalid.", data: nil)
                }
                let requestedName = cleanArg(request.args["name"], max: 80)
                let userNeedsConfirmation: Bool
                if case .user = authority, let task {
                    userNeedsConfirmation = SafetyGate.requiresConfirmationForUserMutation(
                        text: task,
                        confirmationMode: config.confirmMode,
                        bypassesConfirmations: config.bypassesConfirmations
                    )
                } else {
                    userNeedsConfirmation = false
                }
                if userNeedsConfirmation {
                    guard !confirmationCoordinator.hasPending else {
                        return bridgeResponse(request, ok: false, error: .conflict, message: "Another safety confirmation is pending — nothing was spawned.", data: nil)
                    }
                }
                let outcome = windowManager.spawnAgentWithInitialPeerMessage(
                    provider: provider,
                    requestedName: requestedName,
                    sourceAgentID: authority.agentID,
                    spawnDepth: spawnDepth,
                    // A user-originated dangerous first task creates an idle
                    // peer first and is sent only after the shared gate is
                    // confirmed. Agent-to-agent peer spawns stay ungated.
                    task: userNeedsConfirmation ? nil : task,
                    conversationID: conversationID,
                    authority: authority
                )
                guard let outcome else {
                    return bridgeResponse(request, ok: false, error: .unavailable, message: "The agent could not be started.", data: nil)
                }
                var data = agentLaunchData(outcome.launch)
                if let error = outcome.initialMessageError {
                    data["partial"] = !outcome.rolledBack
                    data["rolledBack"] = outcome.rolledBack
                    data["initialMessageError"] = peerErrorCode(error)
                    if !outcome.rolledBack {
                        data["retryAgentID"] = outcome.launch.agentID
                    }
                    return bridgeResponse(
                        request,
                        ok: false,
                        error: error == .notFound ? .notFound : .unavailable,
                        message: outcome.rolledBack
                            ? "The spawn was rolled back because the initial peer message could not be stored."
                            : "The agent is partially set up; send the message to its agent ID instead of spawning again.",
                        data: data
                    )
                }
                if let message = outcome.message {
                    data["message"] = PeerMessaging.messageData(message)
                }
                if userNeedsConfirmation, let task {
                    guard voice?.dispatchBridgedPeerSend(
                        targetName: outcome.launch.agentID,
                        text: task,
                        conversationID: conversationID,
                        replyToID: nil
                    ) == true else {
                        data["state"] = "idle"
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .unavailable,
                            message: "\(outcome.launch.name) is starting, but the safety confirmation could not be requested; the initial task was not sent.",
                            data: data
                        )
                    }
                    return bridgeResponse(
                        request,
                        message: "\(outcome.launch.name) is starting — safety confirmation requested; the initial task is created only after approval.",
                        data: data
                    )
                }
                return bridgeResponse(request, message: "\(outcome.launch.name) is starting — peer delivery readiness is pending.", data: data)

            case .peerSend:
                guard validOptionalArg(request.args, "to", max: 80),
                      validOptionalArg(request.args, "target", max: 80),
                      validOptionalArg(request.args, "conversation_id", max: PeerMessaging.maxConversationIDLength),
                      validOptionalArg(request.args, "reply_to", max: 160) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Peer send optional arguments are invalid.", data: nil)
                }
                let directTarget = cleanArg(request.args["to"], max: 80)
                let aliasTarget = cleanArg(request.args["target"], max: 80)
                guard directTarget == nil || aliasTarget == nil || directTarget == aliasTarget else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "to and target cannot name different agents.", data: nil)
                }
                guard let target = directTarget ?? aliasTarget,
                      let text = cleanArg(request.args["text"], max: PeerMessaging.maxMessageLength) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Target and message are required.", data: nil)
                }
                let conversationID = cleanArg(request.args["conversation_id"], max: PeerMessaging.maxConversationIDLength)
                let replyToID = cleanArg(request.args["reply_to"], max: 160)
                guard !request.args.keys.contains("conversation_id") || conversationID != nil,
                      !request.args.keys.contains("reply_to") || replyToID != nil else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "conversation_id or reply_to is invalid.", data: nil)
                }
                if case .user = authority,
                   SafetyGate.requiresConfirmationForUserMutation(
                       text: text,
                       confirmationMode: config.confirmMode,
                       bypassesConfirmations: config.bypassesConfirmations
                   ) {
                    guard !confirmationCoordinator.hasPending else {
                        return bridgeResponse(request, ok: false, error: .conflict, message: "Another safety confirmation is pending — nothing was sent.", data: nil)
                    }
                    guard voice?.dispatchBridgedPeerSend(
                        targetName: target,
                        text: text,
                        conversationID: conversationID,
                        replyToID: replyToID
                    ) == true else {
                        return bridgeResponse(request, ok: false, error: .unavailable, message: "The safety confirmation could not be requested.", data: nil)
                    }
                    return bridgeResponse(
                        request,
                        message: "Safety confirmation requested — the peer message is created only after approval.",
                        data: nil
                    )
                }
                let message = try windowManager.sendPeerMessage(
                    toIDOrName: target,
                    body: text,
                    conversationID: conversationID,
                    replyToID: replyToID,
                    authority: authority
                )
                return bridgeResponse(request, message: "Message \(message.id) stored.", data: PeerMessaging.messageData(message))

            case .peerInbox:
                let limit = max(
                    1,
                    min(
                        Int(request.args["limit"] ?? "\(PeerMessaging.defaultInboxLimit)") ?? PeerMessaging.defaultInboxLimit,
                        PeerMessaging.maxInboxLimit
                    )
                )
                let messages = try windowManager.peerInbox(for: authority, limit: limit)
                return bridgeResponse(
                    request,
                    message: messages.isEmpty ? "Inbox is empty." : "\(messages.count) peer message(s).",
                    data: messages.map { PeerMessaging.messageData($0) }
                )

            case .peerGet:
                guard let id = cleanArg(request.args["id"], max: 160) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "message_id is missing.", data: nil)
                }
                let message = try windowManager.peerMessage(id: id, for: authority)
                return bridgeResponse(request, message: nil, data: PeerMessaging.messageData(message))

            case .peerComplete:
                guard let id = cleanArg(request.args["id"], max: 160),
                      let statusRaw = cleanArg(request.args["status"], max: 20),
                      let status = PeerMessageStatus(rawValue: statusRaw) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "message_id and status are required.", data: nil)
                }
                let message = try windowManager.completePeerMessage(
                    id: id,
                    status: status,
                    error: cleanArg(request.args["error"], max: 2_000),
                    authority: authority
                )
                return bridgeResponse(request, message: "Message is \(status.rawValue).", data: PeerMessaging.messageData(message))

            case .memoryWrite:
                guard validOptionalArg(request.args, "scope_id", max: 160),
                      validOptionalArg(request.args, "conversation_id", max: 160) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Memory scope ids are invalid.", data: nil)
                }
                let scopeID = cleanArg(request.args["scope_id"], max: 160)
                let conversationID = cleanArg(request.args["conversation_id"], max: 160)
                guard scopeID == nil || conversationID == nil || scopeID == conversationID else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "scope_id and conversation_id cannot differ.", data: nil)
                }
                guard let scopeRaw = cleanArg(request.args["scope"], max: 20),
                      let scope = PeerMemoryScope(rawValue: scopeRaw),
                      let key = cleanArg(request.args["key"], max: PeerMessaging.maxKeyLength),
                      let value = cleanArg(request.args["value"], max: PeerMessaging.maxMemoryValueLength) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "scope, key, and value are required.", data: nil)
                }
                let entry = try windowManager.writePeerMemory(
                    scope: scope,
                    scopeID: scopeID ?? conversationID,
                    key: key,
                    value: value,
                    authority: authority
                )
                return bridgeResponse(request, message: "Memory stored.", data: PeerMessaging.memoryData(entry))

            case .memoryRead, .memorySearch:
                guard validOptionalArg(request.args, "scope", max: 20),
                      validOptionalArg(request.args, "scope_id", max: 160),
                      validOptionalArg(request.args, "conversation_id", max: 160),
                      validOptionalArg(request.args, "key", max: PeerMessaging.maxKeyLength),
                      validOptionalArg(request.args, "query", max: 2_000) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Memory arguments are invalid.", data: nil)
                }
                let scopeID = cleanArg(request.args["scope_id"], max: 160)
                let conversationID = cleanArg(request.args["conversation_id"], max: 160)
                guard scopeID == nil || conversationID == nil || scopeID == conversationID else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "scope_id and conversation_id cannot differ.", data: nil)
                }
                let scopeRaw = cleanArg(request.args["scope"], max: 20)
                if let scopeRaw, PeerMemoryScope(rawValue: scopeRaw) == nil {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "scope must be shared, thread, or agent.", data: nil)
                }
                let scope = scopeRaw.flatMap(PeerMemoryScope.init(rawValue:))
                let entries = try windowManager.readPeerMemory(
                    scope: scope,
                    scopeID: scopeID ?? conversationID,
                    key: cleanArg(request.args["key"], max: PeerMessaging.maxKeyLength),
                    query: command == .memorySearch ? cleanArg(request.args["query"], max: 2_000) : nil,
                    limit: max(1, min(Int(request.args["limit"] ?? "50") ?? 50, 200)),
                    authority: authority
                )
                return bridgeResponse(request, message: nil, data: entries.map { PeerMessaging.memoryData($0) })

            default:
                return bridgeResponse(request, ok: false, error: .unknownCommand, message: "Unknown peer command.", data: nil)
            }
        } catch let error as PeerMessagingError {
            switch error {
            case .unauthorized:
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Permission denied.", data: nil)
            case .invalidArgs(let message):
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: message, data: nil)
            case .notFound:
                return bridgeResponse(request, ok: false, error: .notFound, message: "Agent or message not found.", data: nil)
            case .conflict(let message):
                return bridgeResponse(request, ok: false, error: .conflict, message: message, data: nil)
            case .persistence:
                return bridgeResponse(request, ok: false, error: .unavailable, message: "Peer state could not be stored.", data: nil)
            }
        } catch {
            return bridgeResponse(request, ok: false, error: .unavailable, message: "The peer request could not be processed.", data: nil)
        }
    }

    // MARK: Board bridge (lightweight orchestration)

    private func handleBoardRequest(
        _ request: BridgeProtocol.Request,
        authority: CallerAuthority,
        command: BridgeProtocol.Command
    ) -> BridgeProtocol.Response {
        guard didCreateWorkspace else { return workspaceStarting(request) }
        do {
            switch command {
            case .spawn:
                guard mayBoardLead(authority) else {
                    return bridgeResponse(request, ok: false, error: .unauthorized, message: BoardError.unauthorized.message, data: nil)
                }
                // Global spawn ceiling for agent-initiated board spawns (design B4).
                if case .agent = authority {
                    let agentSpawned = windowManager.agentRecords().filter { $0.depth > 0 }.count
                    if agentSpawned >= AppDelegate.globalSpawnCeiling {
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .conflict,
                            message: "The global spawn limit has been reached (\(AppDelegate.globalSpawnCeiling) active agent cards).",
                            data: nil
                        )
                    }
                }
                guard let providerID = cleanArg(request.args["provider"], max: 40),
                      let provider = Provider.resolve(id: providerID),
                      BoardProviders.isBoardCapable(provider.id) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Provider is missing or not Board-capable (claude, codex, gemini, opencode, qwen, grok).", data: nil)
                }
                let name = cleanArg(request.args["name"], max: 80)
                let task = cleanArg(request.args["task"], max: 12_000)
                let by = authority.auditName
                windowManager.maybeDeliverBoardLeadWake(for: authority)
                // SafetyGate on spawn --task: open idle card first, gate before assign.
                if let task, taskRequiresGate(task) {
                    let launched = try windowManager.spawnBoardAgent(
                        provider: provider,
                        name: name,
                        task: nil,
                        assignedBy: by,
                        authority: authority
                    )
                    if case .agent = authority {
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .conflict,
                            message: "\(launched.name) started (idle). Dangerous task — the lead needs App YOLO or a user assignment.",
                            data: [
                                "name": launched.name,
                                "agentID": launched.agentID,
                                "providerID": provider.id,
                                "state": "idle",
                            ]
                        )
                    }
                    guard voice?.hasPendingConfirmation != true else {
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .conflict,
                            message: "\(launched.name) started — another safety confirmation is pending; the task was not sent.",
                            data: [
                                "name": launched.name,
                                "agentID": launched.agentID,
                                "providerID": provider.id,
                                "state": "idle",
                            ]
                        )
                    }
                    guard voice?.dispatchBridgedBoardAssign(targetName: launched.name, text: task) == true else {
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .unavailable,
                            message: "\(launched.name) started, but the safety confirmation could not be requested; the task was not sent.",
                            data: [
                                "name": launched.name,
                                "agentID": launched.agentID,
                                "providerID": provider.id,
                                "state": "idle",
                            ]
                        )
                    }
                    return bridgeResponse(
                        request,
                        message: "\(launched.name) started — safety confirmation requested; the task is created only after approval.",
                        data: [
                            "name": launched.name,
                            "agentID": launched.agentID,
                            "providerID": provider.id,
                            "state": "idle",
                        ]
                    )
                }
                let launched = try windowManager.spawnBoardAgent(
                    provider: provider,
                    name: name,
                    task: task,
                    assignedBy: by,
                    authority: authority
                )
                var data: [String: Any] = [
                    "name": launched.name,
                    "agentID": launched.agentID,
                    "providerID": provider.id,
                ]
                if let aid = launched.assignmentId {
                    data["assignmentId"] = aid
                    data["state"] = "working"
                } else {
                    data["state"] = "idle"
                }
                return bridgeResponse(request, message: "\(launched.name) started.", data: data)

            case .assign:
                guard mayBoardLead(authority) else {
                    return bridgeResponse(request, ok: false, error: .unauthorized, message: BoardError.unauthorized.message, data: nil)
                }
                guard let target = cleanArg(request.args["to"], max: 80)
                        ?? cleanArg(request.args["name"], max: 80) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Target (to/name) is missing.", data: nil)
                }
                if request.args["cancel"] == "1" || request.args["cancel"] == "true" {
                    try windowManager.cancelBoardAssignment(nameOrID: target, authority: authority)
                    let agentID = windowManager.boardCenter.resolveAgentID(nameOrID: target) ?? target
                    let worker = windowManager.boardCenter.worker(agentID: agentID)
                    return bridgeResponse(
                        request,
                        message: "Board task cancelled — worker is idle.",
                        data: [
                            "name": worker?.name ?? target,
                            "agentID": worker?.agentID ?? agentID,
                            "state": "idle",
                        ] as [String: Any]
                    )
                }
                guard let text = cleanArg(request.args["text"], max: 12_000) ?? cleanArg(request.args["task"], max: 12_000) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Task text is missing.", data: nil)
                }
                windowManager.maybeDeliverBoardLeadWake(for: authority)
                // SafetyGate parity (design B1): no deliver/commit until confirm or YOLO.
                if taskRequiresGate(text) {
                    if case .agent = authority {
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .conflict,
                            message: "Dangerous task — the lead needs App YOLO or a user assignment.",
                            data: nil
                        )
                    }
                    guard voice?.hasPendingConfirmation != true else {
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .conflict,
                            message: "Another safety confirmation is pending — nothing was sent. Try again shortly.",
                            data: nil
                        )
                    }
                    guard voice?.dispatchBridgedBoardAssign(targetName: target, text: text) == true else {
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .unavailable,
                            message: "The safety confirmation could not be requested; the task was not sent.",
                            data: nil
                        )
                    }
                    return bridgeResponse(
                        request,
                        message: "Safety confirmation requested for the task to \(target) — the task is created only after approval.",
                        data: nil
                    )
                }
                let outcome = try windowManager.assignBoardTask(
                    toNameOrID: target,
                    text: text,
                    assignedBy: authority.auditName,
                    authority: authority
                )
                var message = "Task sent to \(outcome.name) (\(outcome.channel))."
                if outcome.unreadResultWarning {
                    message += " Note: the previous result was unread — collect is recommended."
                }
                return bridgeResponse(
                    request,
                    message: message,
                    data: [
                        "name": outcome.name,
                        "agentID": outcome.agentID,
                        "assignmentId": outcome.assignmentId,
                        "state": "working",
                        "delivery": ["ok": true, "channel": outcome.channel],
                        "unreadResultWarning": outcome.unreadResultWarning,
                    ] as [String: Any]
                )

            case .result:
                let statusRaw = cleanArg(request.args["status"], max: 20)
                let assignmentId = cleanArg(request.args["assignmentId"], max: 80)
                    ?? cleanArg(request.args["assignment_id"], max: 80)
                let text = cleanArg(request.args["text"], max: 12_000)
                    ?? cleanArg(request.args["result"], max: 12_000)
                guard let statusRaw,
                      let status = BoardResultStatus(rawValue: statusRaw),
                      let assignmentId,
                      let text else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Usage: result <done|blocked|failed> <assignmentId> \"<text>\"", data: nil)
                }
                guard let worker = windowManager.boardCenter.findWorker(assignmentId: assignmentId) else {
                    return bridgeResponse(request, ok: false, error: .conflict, message: BoardError.conflictAssignment.message, data: nil)
                }
                let origin = try windowManager.boardCenter.authorizeResult(
                    authority: authority,
                    workerAgentID: worker.agentID
                )
                _ = try windowManager.boardCenter.commitResult(
                    agentID: worker.agentID,
                    assignmentId: assignmentId,
                    status: status,
                    text: text,
                    origin: origin
                )
                windowManager.cancelBoardResultReminder(assignmentId: assignmentId)
                if let c = windowManager.boardControllerByAgentID(worker.agentID) {
                    // Clear queued envelope so a late flush cannot type after report.
                    c.dropPendingBoardAssignment(assignmentId)
                    c.setBoardAssignmentChrome(assignmentId: nil, shortLabel: nil)
                }
                windowManager.notifyBoardActivityChanged()
                let updated = windowManager.boardCenter.worker(agentID: worker.agentID) ?? worker
                return bridgeResponse(
                    request,
                    message: "Result reported (\(status.rawValue)).",
                    data: BoardFormatting.workerDataDict(updated)
                )

            case .collect:
                guard mayBoardLead(authority) || {
                    if case .agent = authority { return true }
                    return false
                }() else {
                    return bridgeResponse(request, ok: false, error: .unauthorized, message: BoardError.unauthorized.message, data: nil)
                }
                guard let target = cleanArg(request.args["name"], max: 80) ?? cleanArg(request.args["to"], max: 80) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Name is missing.", data: nil)
                }
                // Workers may only collect own row
                if case .agent(let id) = authority, !id.isOrchestrator {
                    guard let own = windowManager.boardCenter.resolveAgentID(nameOrID: target),
                          own == id.agentID else {
                        return bridgeResponse(request, ok: false, error: .unauthorized, message: BoardError.unauthorized.message, data: nil)
                    }
                }
                let w = try windowManager.boardCenter.collect(agentIDOrName: target)
                return bridgeResponse(request, message: nil, data: BoardFormatting.workerDataDict(w))

            case .board:
                let snap = try windowManager.boardCenter.snapshot(for: authority)
                let workers = snap.workers.map { BoardFormatting.workerDataDict($0) }
                var lead: [String: Any] = [:]
                if let n = snap.leadName { lead["name"] = n }
                if let a = snap.leadAgentID { lead["agentID"] = a }
                return bridgeResponse(
                    request,
                    message: windowManager.boardCenter.renderBoardMarkdown(),
                    data: [
                        "sessionID": snap.sessionID,
                        "lead": lead,
                        "revision": snap.revision,
                        "workers": workers,
                    ] as [String: Any]
                )

            default:
                return bridgeResponse(request, ok: false, error: .unknownCommand, message: "Unknown Board command.", data: nil)
            }
        } catch let error as BoardError {
            let code: BridgeProtocol.ErrorCode
            switch error {
            case .notFound: code = .notFound
            case .unauthorized: code = .unauthorized
            case .conflictIdle, .conflictAssignment, .closed, .gatePending, .workingMustCancel: code = .conflict
            case .invalidArgs, .noSession: code = .invalidArgs
            case .undelivered, .cliMissing: code = .unavailable
            }
            return bridgeResponse(request, ok: false, error: code, message: error.message, data: nil)
        } catch {
            return bridgeResponse(request, ok: false, error: .unavailable, message: "The Board request could not be processed.", data: nil)
        }
    }

    private func mayBoardLead(_ authority: CallerAuthority) -> Bool {
        switch authority {
        case .user: return true
        case .agent(let id): return id.isOrchestrator
        case .none: return false
        }
    }

    /// App confirmations (the PaintADE-side YOLO boundary) still apply to
    /// bridge-delivered work unless the user consciously enabled YOLO. The
    /// expected-output text joins the check because it lands in the worker's
    /// terminal as part of the briefing — via the SAME classifier the
    /// confirmation prompt uses, so the decision and the asking can never
    /// diverge.
    private func taskRequiresGate(_ text: String, expect: String? = nil) -> Bool {
        let finalText = [text, expect ?? ""].joined(separator: " ")
        return SafetyGate.requiresConfirmation(
            originalText: text,
            finalText: finalText,
            confirmationMode: config.confirmMode,
            bypassesConfirmations: config.bypassesConfirmations
        )
    }

    private func workspaceStarting(_ request: BridgeProtocol.Request) -> BridgeProtocol.Response {
        bridgeResponse(request, ok: false, error: .unavailable, message: "The workspace is starting — wait a moment and try again.", data: nil)
    }

    private func cleanArg(_ value: String?, max: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= max else { return nil }
        return trimmed
    }

    private func validOptionalArg(_ args: [String: String], _ key: String, max: Int) -> Bool {
        args[key] == nil || cleanArg(args[key], max: max) != nil
    }

    private struct PreviewLaunch {
        let researchID: String
        let kind: String
        let url: URL?
        let path: String?
    }

    private enum PreviewOutcome {
        case invalid(String)
        case unavailable(String)
        case opened(PreviewLaunch)
    }

    /// Peer-neutral presentation entry point. A URL preview is useful for a
    /// running local dev server; a relative path keeps the common static HTML
    /// case inside the caller's own workspace without exposing file:// as a
    /// general-purpose bridge command.
    private func handlePreviewRequest(_ request: BridgeProtocol.Request, authority: CallerAuthority) -> BridgeProtocol.Response {
        guard didCreateWorkspace else { return workspaceStarting(request) }
        guard validOptionalArg(request.args, "url", max: 12_000),
              validOptionalArg(request.args, "path", max: 1_000),
              validOptionalArg(request.args, "title", max: 160) else {
            return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Preview arguments are invalid.", data: nil)
        }

        let rawURL = cleanArg(request.args["url"], max: 12_000)
        let relativePath = cleanArg(request.args["path"], max: 1_000)
        let title = cleanArg(request.args["title"], max: 160) ?? "Preview"
        let sourceName: String?
        let sourceAgentID: String?
        switch authority {
        case .agent(let identity):
            sourceName = identity.name
            sourceAgentID = identity.agentID
        case .user:
            sourceName = nil
            sourceAgentID = nil
        case .none:
            sourceName = nil
            sourceAgentID = nil
        }

        switch launchPreview(
            rawURL: rawURL,
            relativePath: relativePath,
            title: title,
            sourceName: sourceName,
            sourceAgentID: sourceAgentID
        ) {
        case .invalid(let message):
            return bridgeResponse(request, ok: false, error: .invalidArgs, message: message, data: nil)
        case .unavailable(let message):
            return bridgeResponse(request, ok: false, error: .unavailable, message: message, data: nil)
        case .opened(let launch):
            var data: [String: Any] = ["researchID": launch.researchID, "kind": launch.kind]
            if let url = launch.url { data["url"] = url.absoluteString }
            if let path = launch.path { data["path"] = path }
            return bridgeResponse(request, message: "Preview opened.", data: data)
        }
    }

    private func launchPreview(
        rawURL: String?,
        relativePath: String?,
        title: String,
        sourceName: String?,
        sourceAgentID: String?
    ) -> PreviewOutcome {
        guard (rawURL != nil) != (relativePath != nil) else {
            return .invalid("Preview requires exactly one http/https URL or a relative HTML path.")
        }

        if let rawURL {
            guard let url = URL(string: rawURL), BrowserNavigation.isWebURL(url) else {
                return .invalid("Preview accepts only http/https addresses.")
            }
            guard let researchID = windowManager.openBrowser(url: url, title: title, sourceName: sourceName) else {
                return .unavailable("Preview could not be opened.")
            }
            return .opened(PreviewLaunch(researchID: researchID, kind: "url", url: url, path: nil))
        }

        let workspace: String?
        if let sourceAgentID {
            workspace = windowManager.agentRecord(idOrName: sourceAgentID)?.workspace
        } else {
            workspace = windowManager.currentProject?.path
        }
        guard let relativePath,
              let workspace,
              let local = BrowserNavigation.resolveLocalPreview(relativePath: relativePath, workspace: workspace) else {
            return .invalid("The HTML preview must point to an existing .html/.htm file in the workspace.")
        }
        guard let researchID = windowManager.openBrowser(
            url: local.fileURL,
            title: title,
            sourceName: sourceName,
            localReadAccessURL: local.readAccessURL
        ) else {
            return .unavailable("The HTML preview could not be opened.")
        }
        return .opened(PreviewLaunch(researchID: researchID, kind: "file", url: nil, path: relativePath))
    }

    private func peerErrorCode(_ error: PeerMessagingError) -> String {
        switch error {
        case .unauthorized: return "unauthorized"
        case .invalidArgs: return "invalid-args"
        case .notFound: return "not-found"
        case .conflict: return "conflict"
        case .persistence: return "persistence"
        }
    }

    private func bridgeResponse(_ request: BridgeProtocol.Request, ok: Bool = true, error: BridgeProtocol.ErrorCode? = nil, message: String?, data: Any?) -> BridgeProtocol.Response {
        if let data {
            guard let encoded = BridgeProtocol.boundedJSONData(data),
                  let dataJSON = String(data: encoded, encoding: .utf8) else {
                return BridgeProtocol.Response(
                    requestID: request.id,
                    ok: false,
                    errorCode: .unavailable,
                    message: "The response payload was invalid or exceeded the bridge size limit.",
                    dataJSON: nil
                )
            }
            return BridgeProtocol.Response(
                requestID: request.id,
                ok: ok,
                errorCode: error,
                message: message,
                dataJSON: dataJSON
            )
        }
        return BridgeProtocol.Response(requestID: request.id, ok: ok, errorCode: error, message: message, dataJSON: nil)
    }

    private func agentLaunchData(_ result: AgentLaunchResult) -> [String: Any] {
        let data: [String: Any] = [
            "agentID": result.agentID,
            "name": result.name,
            "provider": result.providerID,
            "state": result.state.rawValue,
            "capability": result.capability.rawValue,
        ]
        return data
    }

    private func agentRecordData(_ record: AgentRecord) -> [String: Any] {
        var data: [String: Any] = [
            "id": record.id,
            "name": record.name,
            "provider": record.providerID,
            "state": record.state.rawValue,
            "capability": record.capability.rawValue,
            "orchestrator": record.isOrchestrator,
        ]
        if let workspace = record.workspace { data["workspace"] = workspace }
        if let failureKind = record.failureKind { data["failureKind"] = failureKind.rawValue }
        if let reason = record.failureReason { data["failureReason"] = reason }
        return data
    }

    private func setupBackground() {
        // `NSScreen.main` is nil on a cold launch when AppKit has not created
        // a key window yet. Starting from Finder/open(1) can hit that path;
        // without a fallback PaintADE keeps running headless and never reaches
        // the workspace restore or provider launch.
        let screen = NSScreen.main
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.screens.first
        guard let screen else {
            NSLog("[Workspace] no display available; background window was not created")
            return
        }
        let windowedFrame = screen.visibleFrame
        let background = DesktopBackgroundWindow(
            contentRect: windowedFrame,
            styleMask: [.titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        background.titlebarAppearsTransparent = true
        background.titleVisibility = .hidden
        background.isOpaque = false
        background.backgroundColor = .clear
        background.hasShadow = false
        background.isReleasedWhenClosed = false
        background.isRestorable = false
        background.minSize = NSSize(width: 480, height: 320)
        background.collectionBehavior = [.fullScreenPrimary]
        background.delegate = self

        let view = DesktopBackgroundView(frame: NSRect(origin: .zero, size: windowedFrame.size))
        view.autoresizingMask = [.width, .height]
        background.contentView = view

        background.orderFront(nil)
        backgroundWindow = background
        windowedBackgroundFrame = background.frame

        // Wallpaper: load persisted image (decode is off-main, never blocks
        // the full-screen transition) and re-bake on resize/display changes.
        view.loadPersistedImage()
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification] {
            center.addObserver(self, selector: #selector(backgroundNeedsRebake), name: name, object: background)
        }
    }

    @objc private func backgroundNeedsRebake(_ notification: Notification) {
        backgroundView?.scheduleRebake()
        if let backgroundWindow,
           !fullscreenGate.isTransitioning,
           !backgroundWindow.styleMask.contains(.fullScreen) {
            windowedBackgroundFrame = backgroundWindow.frame
        }
        // Re-anchor every overlay on resize/display moves, not just the Dock.
        // A short defer covers AppKit's nil-screen interval while entering a
        // full-screen Space without ever using the primary display as a fall-
        // back.
        guard !fullscreenGate.isTransitioning else { return }
        reanchorWorkspaceOverlays()
        scheduleWorkspaceOverlayReanchor()
    }

    private func reanchorWorkspaceOverlays(projectWorkspace: Bool = true) {
        if projectWorkspace {
            windowManager.reanchorWorkspacePresentation()
        }
        commandBar.attach(to: backgroundWindow)
        _ = commandBar.reanchorWorkspace()
        commandFeedbackPanel.attach(to: backgroundWindow)
        commandFeedbackPanel.reanchorWorkspace()
        popup.attach(to: commandBar.panel)
        popup.reanchorWorkspace()
        activityOverview.attach(to: backgroundWindow)
        activityOverview.reanchorWorkspace()
        activityOverview.bringToFront()
        stickyNote.attach(to: backgroundWindow)
        stickyNote.reanchorWorkspace()
        settingsPanel.attach(to: backgroundWindow)
        settingsPanel.reanchorWorkspace()
        onboardingPanel.attach(to: backgroundWindow)
        onboardingPanel.reanchorWorkspace()
        grokRealtimePanel?.reanchorWorkspace()
        // Terminal cards are projected before overlays and can reorder the
        // shared child-window stack. Settings must remain the interactive
        // foreground surface whenever it is open; onboarding stays above it
        // when the two guided surfaces ever overlap.
        settingsPanel.bringToFront()
        onboardingPanel.bringToFront()
    }

    private func scheduleWorkspaceOverlayReanchor(projectWorkspace: Bool = true) {
        deferredOverlayReanchor?.cancel()
        let retry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reanchorWorkspaceOverlays(projectWorkspace: projectWorkspace)
            // AppKit can finish detaching/re-attaching auxiliary windows one
            // run-loop turn after the fullscreen notification. Repeat the
            // child-window ownership/order pass after that boundary too.
            if projectWorkspace {
                self.windowManager.bringAllToFront()
            }
            self.settingsPanel.bringToFront()
            self.onboardingPanel.bringToFront()
        }
        deferredOverlayReanchor = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: retry)
    }

    @objc private func toggleDictation(_ sender: Any?) {
        guard config.voiceInterfaceEnabled else { return }
        voice?.toggleDictation()
    }

    @objc private func toggleFullScreen(_ sender: Any?) {
        guard backgroundWindow != nil else { return }
        cancelStartupFullscreenRequest()
        let target = fullscreenGate.requestToggle()
        startFullscreenTransition(to: target)
    }

    // MARK: Wallpaper

    @objc private func chooseBackground(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.backgroundView?.applyBackground(sourceURL: url)
        }
    }

    @objc private func selectBundledWallpaper(_ sender: NSMenuItem) {
        guard let filename = sender.representedObject as? String else { return }
        applyBundledWallpaper(filename: filename)
    }

    private func applyBundledWallpaper(filename: String) {
        guard let wallpaper = PaintADEWallpaperCatalog.wallpaper(filename: filename),
              let url = PaintADEWallpaperCatalog.url(for: wallpaper) else { return }
        backgroundView?.applyBackground(sourceURL: url, persistName: wallpaper.persistedName)
    }

    @objc private func removeBackground(_ sender: Any?) {
        backgroundView?.removeBackground()
    }

    @objc private func openTerminal(_ sender: Any?) {
        windowManager.openWindow(for: Provider.plainTerminal)
    }

    @objc private func openBrowser(_ sender: Any?) {
        windowManager.openBrowser()
    }

    @objc private func openOnboarding(_ sender: Any?) {
        onboardingCoordinator?.show(force: true)
    }

    private func confirmCloseAgent(named name: String) {
        if config.bypassesConfirmations {
            _ = windowManager.closeAgent(named: name)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Close «\(name)»?"
        alert.informativeText = "This will stop the process."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            _ = windowManager.closeAgent(named: name)
        }
    }

    private func selectConfirmationMode(_ mode: String) {
        guard AppConfig.confirmationModes.contains(mode), mode != config.confirmMode else { return }
        if mode == "yolo" {
            let alert = NSAlert()
            alert.messageText = "Enable YOLO mode?"
            alert.informativeText = "PaintADE will automatically confirm tasks and agent closures. Use it only for trusted projects."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Enable YOLO")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        config.confirmMode = mode
        AppConfig.write { $0["confirmMode"] = mode }
        voice?.setConfirmationMode(mode)
        commandBar.setYoloMode(mode == "yolo")
        audit.record(AuditEvent(action: "yolo.app", source: "user", target: "", outcome: mode, detail: "App confirmations"))
        windowManager.speech.respond(mode == "yolo" ? "YOLO mode active." : "Safety mode updated.")
    }

    /// BYOK: `nil` = leave key unchanged, `""` = remove, non-empty = set.
    private func saveAPIKeys(groq: String?, dashscope: String?) {
        var setGroq = false
        var setDash = false
        var cleared = false
        AppConfig.write { json in
            if let groq {
                if groq.isEmpty {
                    json.removeValue(forKey: "groqApiKey")
                    cleared = true
                } else {
                    json["groqApiKey"] = groq
                    setGroq = true
                }
            }
            if let dashscope {
                if dashscope.isEmpty {
                    json.removeValue(forKey: "dashscopeApiKey")
                    cleared = true
                } else {
                    json["dashscopeApiKey"] = dashscope
                    setDash = true
                }
            }
        }
        reloadVoiceConfigFromDisk()
        audit.record(AuditEvent(
            action: "config.keys",
            source: "user",
            target: "",
            outcome: cleared && !setGroq && !setDash ? "cleared" : "saved",
            detail: [setGroq ? "groq" : nil, setDash ? "dashscope" : nil, cleared ? "cleared" : nil]
                .compactMap { $0 }.joined(separator: ",")
        ))
        if cleared && !setGroq && !setDash {
            windowManager.speech.respond("API keys cleared.")
        } else {
            windowManager.speech.respond("Keys saved. Optional cloud voice features are available in Settings.")
        }
        settingsPanel.refreshIfVisible()
    }

    // MARK: Grok Realtime Voice

    private func updateGrokRealtimeDockState(_ stateText: String? = nil) {
        if let stateText,
           stateText.localizedCaseInsensitiveContains("error") {
            grokRealtimeError = stateText
        }
        let state: GrokVoiceDockState
        if grokRealtimeVoice?.isRunning == true {
            state = .active
        } else if grokRealtimeVoice?.isActive == true {
            state = .starting
        } else if let error = grokRealtimeError, !error.isEmpty {
            state = .error(error)
        } else {
            state = .off
        }
        commandBar.setGrokVoiceState(state)
    }

    private func selectGrokRealtimeVoice(_ voice: String) {
        let normalized = voice.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard AppConfig.grokRealtimeVoices.contains(normalized) else { return }
        AppConfig.write { $0["grokRealtimeVoice"] = normalized }
        config = AppConfig.load()
        // The standalone TTS fallback shares this voice id with Realtime;
        // hot-reload both paths when the user changes it in Settings.
        windowManager.applySpeechConfig(config)
        settingsPanel.refreshIfVisible()
    }

    private func selectGrokRealtimeBuddyEnabled(_ enabled: Bool) {
        AppConfig.write {
            $0["grokRealtimeBuddyEnabled"] = enabled
            if enabled { $0["voiceInterfaceEnabled"] = true }
        }
        config = AppConfig.load()
        commandBar.setVoiceControlsVisible(config.voiceInterfaceEnabled)
        if enabled {
            ensureGrokRealtimePanel(forceShow: true)
            grokRealtimePanel?.showSpeechBubble()
        } else {
            // Hiding the Buddy is a presentation choice. Voice controls and
            // an already-running Realtime session remain independent, so a
            // user can keep working without a floating character.
            grokRealtimePanel?.hide()
        }
        updateVoiceInterfaceMenu()
        settingsPanel.refreshIfVisible()
    }

    /// Onboarding treats Voice as one deliberate opt-in choice. Enabling it
    /// exposes both Fusion and the Grok affordances; choosing Text only hides
    /// the Buddy and releases any active audio session.
    private func selectOnboardingVoiceMode(_ enabled: Bool) {
        if !enabled {
            stopGrokRealtimeVoice(showPanel: false)
            voice?.cancelVoiceInput()
        }
        AppConfig.write {
            $0["voiceInterfaceEnabled"] = enabled
            $0["grokRealtimeBuddyEnabled"] = enabled
            if !enabled { $0["ttsEngine"] = "off" }
        }
        reloadVoiceConfigFromDisk()
        commandBar.setVoiceControlsVisible(enabled)
        if enabled {
            ensureGrokRealtimePanel(forceShow: true)
        } else {
            grokRealtimePanel?.hide()
        }
        updateVoiceInterfaceMenu()
        settingsPanel.refreshIfVisible()
    }

    private func selectVoiceInterfaceEnabled(_ enabled: Bool) {
        if !enabled {
            stopGrokRealtimeVoice(showPanel: false)
            voice?.cancelVoiceInput()
        }
        AppConfig.write {
            $0["voiceInterfaceEnabled"] = enabled
            if !enabled { $0["grokRealtimeBuddyEnabled"] = false }
        }
        reloadVoiceConfigFromDisk()
        commandBar.setVoiceControlsVisible(enabled)
        if !enabled {
            grokRealtimePanel?.hide()
        } else if config.grokRealtimeBuddyEnabled {
            ensureGrokRealtimePanel(forceShow: true)
        }
        updateVoiceInterfaceMenu()
        settingsPanel.refreshIfVisible()
    }

    private func startGrokOAuthLogin() {
        if grokOAuthLogin?.isRunning == true { return }
        guard let executable = grokExecutableURL() else {
            showGrokAlert(
                title: "Grok CLI not found",
                message: "PaintADE expects the installed Grok build CLI at ~/.grok/bin/grok. Install or run the CLI once, then connect OAuth again."
            )
            return
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["login", "--oauth"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        grokOAuthLoginTimedOut = false
        process.terminationHandler = { [weak self] process in
            DispatchQueue.main.async {
                guard let self else { return }
                self.grokOAuthLoginTimeout?.cancel()
                self.grokOAuthLoginTimeout = nil
                self.grokOAuthLogin = nil
                self.settingsPanel.refreshIfVisible()
                self.onboardingCoordinator?.refresh()
                let state = GrokOAuthStore.shared.state()
                let message: String
                if self.grokOAuthLoginTimedOut {
                    message = "Grok OAuth login timed out. Nothing was changed."
                } else if process.terminationStatus == 0,
                          case .connected = state {
                    message = "Grok OAuth is connected."
                } else {
                    message = "Grok OAuth login did not complete. Check the Grok CLI and try again."
                }
                self.windowManager.speech.respond(message)
            }
        }
        do {
            try process.run()
            grokOAuthLogin = process
            let timeout = DispatchWorkItem { [weak self, weak process] in
                guard let self, let process, process.isRunning else { return }
                self.grokOAuthLoginTimedOut = true
                process.terminate()
            }
            grokOAuthLoginTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: timeout)
            windowManager.speech.respond("Grok OAuth login opened in the browser.")
        } catch {
            showGrokAlert(title: "Grok OAuth could not start", message: error.localizedDescription)
        }
    }

    private func resolveGrokConfirmTool(
        approved: Bool,
        expected: (GrokPendingConfirmation) -> Bool,
        missing: String
    ) -> [String: Any] {
        guard let pending = pendingGrokConfirmation, expected(pending) else {
            return ["ok": false, "error": missing]
        }
        switch GrokConfirmationGate.decisionFromTool(approved: approved) {
        case .ignore:
            return [
                "ok": false,
                "confirmationRequired": true,
                "error": "Wait for the user to say yes or no. Do not approve this yourself.",
            ]
        case .decline:
            _ = resolveGrokConfirmation(.decline)
            return ["ok": true, "cancelled": true, "message": "Action cancelled."]
        case .approve:
            return ["ok": false, "error": missing]
        }
    }

    @discardableResult
    private func resolveGrokConfirmation(_ decision: GrokConfirmationDecision) -> Bool {
        guard let pending = pendingGrokConfirmation else { return false }
        switch decision {
        case .ignore:
            return false
        case .decline:
            clearGrokConfirmation(
                state: .cancelled,
                detail: "Confirmation declined"
            )
            return true
        case .approve:
            return executeGrokConfirmation(pending)
        }
    }

    @discardableResult
    private func executeGrokConfirmation(_ pending: GrokPendingConfirmation) -> Bool {
        switch pending {
        case let .peerSend(toID, _, text, conversationID, replyToID, imageID, pendingFeedback):
            clearGrokConfirmation()
            _ = deliverGrokPeerMessage(
                to: toID,
                text: text,
                conversationID: conversationID,
                replyToID: replyToID,
                imageID: imageID,
                feedback: pendingFeedback
            )
            return true
        case let .spawn(providerID, name, task, conversationID, pendingFeedback):
            clearGrokConfirmation()
            guard let provider = Provider.resolve(id: providerID), !provider.isPlainShell else {
                pendingFeedback.commandFailed("The requested agent provider is no longer available.")
                return true
            }
            _ = spawnGrokAgent(
                provider: provider,
                name: name,
                task: task,
                conversationID: conversationID,
                feedback: pendingFeedback
            )
            return true
        case let .closeAgent(targetID, targetName, pendingFeedback):
            clearGrokConfirmation()
            let closed = windowManager.closeAgent(idOrName: targetID)
            if closed {
                pendingFeedback.commandComplete("\(targetName) was closed.", targetName: targetName)
            } else {
                pendingFeedback.commandFailed("\(targetName) could not be closed.", targetName: targetName)
            }
            return true
        case let .closeBrowser(targetID, pendingFeedback):
            clearGrokConfirmation()
            if let target = windowManager.browserCards().first(where: { $0.id == targetID }),
               windowManager.closeBrowser(id: target.id) {
                pendingFeedback.commandComplete("\(target.title) was closed.")
            } else {
                pendingFeedback.commandFailed("The requested browser card is no longer open.")
            }
            return true
        }
    }

    @discardableResult
    private func armGrokConfirmation(_ confirmation: GrokPendingConfirmation) -> Bool {
        guard let handle = confirmationCoordinator.arm(
            owner: .grok,
            onExpired: { [weak self] in self?.handleGrokConfirmationExpiry() }
        ) else {
            return false
        }
        pendingGrokConfirmation = confirmation
        grokConfirmationHandle = handle
        return true
    }

    private func handleGrokConfirmationExpiry() {
        guard let pending = pendingGrokConfirmation else {
            grokConfirmationHandle = nil
            return
        }
        pendingGrokConfirmation = nil
        grokConfirmationHandle = nil
        let feedback = grokFeedback(for: pending)
        feedback.commandState(.expired, detail: "Confirmation expired", targetName: nil)
        feedback.respond("The confirmation expired. Nothing was executed.")
        PaintADELog.event("GrokVoice", "confirmation expired")
    }

    private func grokFeedback(for pending: GrokPendingConfirmation) -> FeedbackChannel {
        switch pending {
        case .peerSend(_, _, _, _, _, _, let feedback): return feedback
        case .spawn(_, _, _, _, let feedback): return feedback
        case .closeAgent(_, _, let feedback): return feedback
        case .closeBrowser(_, let feedback): return feedback
        }
    }

    private func clearGrokConfirmation(
        state: CommandFeedbackState? = nil,
        detail: String? = nil
    ) {
        if let state, let pending = pendingGrokConfirmation {
            let feedback = grokFeedback(for: pending)
            feedback.commandState(state, detail: detail ?? state.label, targetName: nil)
            if let detail { feedback.respond(detail) }
        }
        if let grokConfirmationHandle {
            _ = confirmationCoordinator.clear(grokConfirmationHandle)
        }
        grokConfirmationHandle = nil
        pendingGrokConfirmation = nil
    }

    private func startGrokRealtimeVoice() {
        guard config.voiceInterfaceEnabled else {
            return
        }
        switch GrokOAuthStore.shared.state() {
        case .missing, .invalid:
            showGrokAlert(
                title: "Grok OAuth is missing",
                message: "Connect Grok OAuth first. PaintADE uses the existing Grok CLI session and stores no separate token."
            )
            return
        case .connected, .expired:
            break // An expired access token can still be refreshed via refresh_token.
        }

        ensureGrokRealtimePanel(forceShow: true)
        grokRealtimeError = nil
        grokRealtimeVoice?.stop()
        let controller = GrokRealtimeVoiceController(
            model: config.grokRealtimeModel,
            voice: config.grokRealtimeVoice,
            idleTimeout: config.grokRealtimeIdleTimeoutSec
        ) { [weak self] name, arguments, completion in
            guard let self else {
                completion(["ok": false, "error": "PaintADE is unavailable."])
                return
            }
            // The native WebSocket callback runs off the main queue;
            // WindowManager and AppKit state are main-thread-owned. Complete
            // the tool asynchronously on main so neither side can wait on the
            // other queue and form a cross-queue deadlock.
            let run = { [weak self] in
                guard let self else {
                    completion(["ok": false, "error": "PaintADE is unavailable."])
                    return
                }
                completion(self.handleGrokRealtimeTool(name: name, arguments: arguments))
            }
            if Thread.isMainThread {
                run()
            } else {
                DispatchQueue.main.async(execute: run)
            }
        }
        guard let panel = grokRealtimePanel else { return }
        controller.onStateChanged = { [weak self, weak panel, weak controller] state in
            guard let self, self.grokRealtimeVoice === controller else { return }
            panel?.updateState(state)
            self.updateGrokRealtimeDockState(state)
            self.updateGrokRealtimeMenuItem()
            self.settingsPanel.refreshIfVisible()
        }
        controller.onTranscript = { [weak self, weak panel, weak controller] transcript in
            guard let self, self.grokRealtimeVoice === controller else { return }
            panel?.updateTranscript(transcript)
        }
        controller.onUserTranscriptCompleted = { [weak self, weak controller] transcript in
            guard let self, self.grokRealtimeVoice === controller else { return }
            _ = self.resolveGrokConfirmation(
                GrokConfirmationGate.decisionFromSpokenUtterance(transcript)
            )
        }
        voice?.setVoiceCaptureEnabled(false)
        controller.onError = { [weak self, weak panel, weak controller] message in
            guard let self, self.grokRealtimeVoice === controller else { return }
            let hadPendingGrokConfirmation = self.pendingGrokConfirmation != nil
            self.clearGrokConfirmation(
                state: .failed,
                detail: "Grok Realtime connection failed: \(message)"
            )
            self.windowManager.speech.setSuppressed(false)
            panel?.updateError(message)
            self.grokRealtimeError = message
            if !hadPendingGrokConfirmation {
                let feedback = self.commandFeedback.begin(
                    input: "Grok Voice",
                    source: .voice,
                    displaySource: "GROK VOICE"
                )
                self.commandFeedbackPanel.show()
                feedback.commandFailed(message)
            }
            self.updateGrokRealtimeDockState(message)
            self.updateGrokRealtimeMenuItem()
        }
        controller.onStopped = { [weak self, weak controller] in
            guard let self, self.grokRealtimeVoice === controller else { return }
            // A transport failure is terminal for the current Realtime
            // session. Never leave a send/close confirmation armed for a
            // future session or accidentally apply it after reconnect.
            self.clearGrokConfirmation()
            self.windowManager.speech.setSuppressed(false)
            self.updateGrokRealtimeDockState()
            self.updateGrokRealtimeMenuItem()
        }
        controller.onSpeakingChanged = { [weak self, weak panel, weak controller] speaking in
            guard let self, self.grokRealtimeVoice === controller else { return }
            panel?.setSpeaking(speaking)
        }
        controller.onIdleTimeout = { [weak self, weak controller] in
            guard let self, self.grokRealtimeVoice === controller else { return }
            self.stopGrokRealtimeVoice()
        }
        grokRealtimeVoice = controller
        updateGrokRealtimeDockState()
        windowManager.speech.setSuppressed(true)
        panel.showSpeechBubble()
        panel.show()
        controller.start()
        settingsPanel.refreshIfVisible()
        audit.record(AuditEvent(action: "voice.grok.realtime", source: "user", target: "xai", outcome: "started", detail: config.grokRealtimeModel))
        updateGrokRealtimeMenuItem()
    }

    private func stopGrokRealtimeVoice(showPanel: Bool = true) {
        grokRealtimeError = nil
        grokRealtimeVoice?.stop()
        grokRealtimeVoice = nil
        voice?.setVoiceCaptureEnabled(config.voiceInterfaceEnabled)
        updateGrokRealtimeDockState()
        windowManager.speech.setSuppressed(false)
        clearGrokConfirmation(
            state: .cancelled,
            detail: "Grok Voice stopped; the pending confirmation was discarded."
        )
        grokRealtimePanel?.setSpeaking(false)
        grokRealtimePanel?.updateState("Ready")
        grokRealtimePanel?.updateTranscript("Click me or press \(hotKey?.registeredVoiceCombo ?? "⌥⌘V")")
        if showPanel {
            grokRealtimePanel?.show()
        }
        settingsPanel.refreshIfVisible()
        updateGrokRealtimeMenuItem()
        audit.record(AuditEvent(action: "voice.grok.realtime", source: "user", target: "xai", outcome: "stopped", detail: ""))
    }

    private func ensureGrokRealtimePanel(forceShow: Bool = false) {
        let shouldShow = config.voiceInterfaceEnabled
            && (forceShow || config.grokRealtimeBuddyEnabled)
        if let panel = grokRealtimePanel {
            panel.attach(to: backgroundWindow)
            panel.updateImageArtifacts(imageArtifacts.artifacts)
            if shouldShow {
                panel.show()
            }
            return
        }
        let panel = GrokRealtimeVoicePanel(
            model: config.grokRealtimeModel,
            voice: config.grokRealtimeVoice,
            screenProvider: windowManager.screenProvider
        )
        panel.attach(to: backgroundWindow)
        panel.onToggle = { [weak self] in
            self?.toggleGrokRealtimeVoice()
        }
        panel.onHide = { [weak self] in
            // Hiding the Buddy is a persistent presentation choice, while
            // keeping Voice controls available in the dock. Reuse the same
            // path as Settings so realtime audio and the panel cannot drift.
            self?.selectGrokRealtimeBuddyEnabled(false)
        }
        panel.onDeleteImageArtifact = { [weak self] artifact in
            self?.imageArtifacts.remove(artifact)
        }
        panel.updateImageArtifacts(imageArtifacts.artifacts)
        panel.updateState("Ready")
        panel.updateTranscript("Click me or press \(hotKey?.registeredVoiceCombo ?? "⌥⌘V")")
        grokRealtimePanel = panel
        if shouldShow {
            panel.show()
        }
    }

    @discardableResult
    private func ingestImageArtifact(_ url: URL) -> Bool {
        guard let artifact = imageArtifacts.ingest(sourceURL: url) else {
            return false
        }
        guard config.voiceInterfaceEnabled && config.grokRealtimeBuddyEnabled else { return true }
        ensureGrokRealtimePanel(forceShow: true)
        grokRealtimePanel?.showImageCaptured(name: artifact.displayName, count: imageArtifacts.artifacts.count)
        return true
    }

    @discardableResult
    private func stageImageArtifact(_ url: URL, to controller: AgentWindowController) -> Bool {
        let artifact = imageArtifacts.artifact(storedAt: url) ?? imageArtifacts.ingest(sourceURL: url)
        guard let artifact else { return false }

        do {
            let materializedURL = try imageArtifacts.materializedURL(for: artifact, workspace: controller.workspace)
            // A manual drop is only a non-submitting reference insertion. It
            // deliberately bypasses sendPeerMessageFromUser(), so no durable
            // PeerMessage, inbox wake-up, or automatic provider work is
            // created. The artifact remains in the Buddy inventory for later
            // reuse or an explicit Voice send.
            let reference = "Bildreferenz: \(PaintADEMCPSession.shellQuote(materializedURL.path)) "
            let inserted = controller.insertManualText(reference)
            if config.voiceInterfaceEnabled && config.grokRealtimeBuddyEnabled {
                ensureGrokRealtimePanel()
                grokRealtimePanel?.showImageStaged(
                    to: controller.name,
                    name: artifact.displayName,
                    path: materializedURL.path,
                    inserted: inserted
                )
            }
            // AppKit's drop callback must reflect the actual insertion. The
            // artifact remains safely stored when a busy or unavailable
            // terminal rejects the non-submitting reference.
            return Self.imageStageSucceeded(afterManualInsertion: inserted)
        } catch {
            return false
        }
    }

    static func imageStageSucceeded(afterManualInsertion inserted: Bool) -> Bool {
        inserted
    }

    private func toggleGrokRealtimeVoice() {
        guard config.voiceInterfaceEnabled else { return }
        if grokRealtimeVoice?.isActive == true {
            stopGrokRealtimeVoice()
        } else {
            startGrokRealtimeVoice()
        }
    }

    private func grokExecutableURL() -> URL? {
        let fm = FileManager.default
        var candidates = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".grok/bin/grok"),
            URL(fileURLWithPath: "/opt/homebrew/bin/grok"),
            URL(fileURLWithPath: "/usr/local/bin/grok"),
            URL(fileURLWithPath: "/usr/bin/grok"),
        ]
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        candidates.append(contentsOf: path.split(separator: ":").map { URL(fileURLWithPath: String($0)).appendingPathComponent("grok") })
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    private func showGrokAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func grokBrowserRows(_ cards: [WindowManager.BrowserInfo]) -> [[String: Any]] {
        cards.map { browser in
            var row: [String: Any] = [
                "id": browser.id,
                "title": browser.title,
                "url": browser.url.absoluteString,
                "state": "open",
                "localPreview": browser.isLocalPreview,
                "focused": browser.isFocused,
            ]
            if let source = browser.sourceName { row["source"] = source }
            return row
        }
    }

    private func resolveGrokBrowserID(reference: String?, cards: [WindowManager.BrowserInfo]) -> String? {
        GrokVoiceBrowserCloseTarget.resolve(
            requestedReference: reference,
            focusedID: windowManager.lastFocusedBrowserID,
            open: cards.map { .init(id: $0.id, title: $0.title) }
        )
    }

    private func handleGrokRealtimeTool(name: String, arguments: [String: Any]) -> [String: Any] {
        let feedback = beginGrokFeedback(for: name)
        let result = handleGrokRealtimeTool(name: name, arguments: arguments, feedback: feedback)
        finalizeGrokFeedback(feedback, result: result)
        return result
    }

    private func beginGrokFeedback(for toolName: String) -> FeedbackChannel {
        if let pending = pendingGrokConfirmation,
           let feedback = grokConfirmationFeedback(for: toolName, pending: pending) {
            return feedback
        }
        let feedback = commandFeedback.begin(
            input: "Grok: \(toolName)",
            source: .voice,
            displaySource: "GROK VOICE"
        )
        commandFeedbackPanel.show()
        return feedback
    }

    private func grokConfirmationFeedback(
        for toolName: String,
        pending: GrokPendingConfirmation
    ) -> FeedbackChannel? {
        switch toolName {
        case "paintade_confirm_send":
            if case let .peerSend(_, _, _, _, _, _, feedback) = pending { return feedback }
        case "paintade_confirm_spawn":
            if case let .spawn(_, _, _, _, feedback) = pending { return feedback }
        case "paintade_confirm_close":
            if case let .closeAgent(_, _, feedback) = pending { return feedback }
        case "paintade_confirm_close_browser":
            if case let .closeBrowser(_, feedback) = pending { return feedback }
        default:
            break
        }
        return nil
    }

    private func finalizeGrokFeedback(_ feedback: FeedbackChannel, result: [String: Any]) {
        if result["confirmationRequired"] as? Bool == true {
            let detail = (result["message"] as? String) ?? "Confirmation required."
            feedback.commandAwaitingConfirmation(detail)
            feedback.respond(detail)
            return
        }
        if result["cancelled"] as? Bool == true {
            let detail = (result["message"] as? String) ?? "Action cancelled."
            feedback.commandCancelled(detail)
            feedback.respond(detail)
            return
        }
        if result["peerMessage"] is [String: Any] {
            // The durable PeerMessage callback already set queued/delivered/
            // processing/complete on this same feedback entry.
            return
        }
        let ok = result["ok"] as? Bool == true
        let detail = (result[ok ? "message" : "error"] as? String)
            ?? (ok ? (result["summary"] as? String) ?? "Grok action complete." : "Grok action failed.")
        if ok {
            feedback.commandComplete(detail)
        } else {
            feedback.commandFailed(detail)
        }
        feedback.respond(detail)
    }

    private func handleGrokRealtimeTool(
        name: String,
        arguments: [String: Any],
        feedback: FeedbackChannel
    ) -> [String: Any] {
        switch name {
        case "paintade_list_agents":
            let records = Dictionary(uniqueKeysWithValues: windowManager.agentRecords().map { ($0.id, $0) })
            let focusedName = windowManager.lastFocused
            let rows = windowManager.agents().map { agent -> [String: Any] in
                let row: [String: Any] = [
                    "id": agent.id,
                    "name": agent.name,
                    "provider": agent.provider.id,
                    "isOrchestrator": agent.isOrchestrator,
                    "state": records[agent.id]?.state.rawValue ?? "unknown",
                    "capability": records[agent.id]?.capability.rawValue ?? agent.capability.rawValue,
                    "focused": agent.name.caseInsensitiveCompare(focusedName ?? "") == .orderedSame,
                ]
                return row
            }
            var result: [String: Any] = ["ok": true, "agents": rows]
            if let focusedName { result["focusedAgent"] = focusedName }
            return result

        case "paintade_list_images":
            let formatter = ISO8601DateFormatter()
            let images = imageArtifacts.artifacts.map { artifact in
                [
                    "id": artifact.id,
                    "name": artifact.displayName,
                    "createdAt": formatter.string(from: artifact.createdAt),
                ] as [String: Any]
            }
            return [
                "ok": true,
                "count": images.count,
                "images": images,
            ]

        case "paintade_preview":
            let rawURL = cleanGrokArgument(arguments["url"], max: 12_000)
            let relativePath = cleanGrokArgument(arguments["path"], max: 1_000)
            let title = cleanGrokArgument(arguments["title"], max: 160) ?? "Preview"
            switch launchPreview(
                rawURL: rawURL,
                relativePath: relativePath,
                title: title,
                sourceName: nil,
                sourceAgentID: nil
            ) {
            case .invalid(let message):
                return ["ok": false, "error": message]
            case .unavailable(let message):
                return ["ok": false, "error": message]
            case .opened(let launch):
                var result: [String: Any] = [
                    "ok": true,
                    "message": "Preview opened.",
                    "researchID": launch.researchID,
                    "kind": launch.kind,
                ]
                if let url = launch.url { result["url"] = url.absoluteString }
                if let path = launch.path { result["path"] = path }
                return result
            }

        case "paintade_list_browsers":
            let cards = windowManager.browserCards()
            var result: [String: Any] = [
                "ok": true,
                "browsers": grokBrowserRows(cards),
            ]
            if let focused = cards.first(where: { $0.isFocused }) {
                result["focusedBrowser"] = focused.id
            }
            return result

        case "paintade_focus_browser":
            let referenceProvided = arguments.keys.contains("reference")
            let rawReference = cleanGrokArgument(arguments["reference"], max: 240)
            guard !referenceProvided || rawReference != nil else {
                return ["ok": false, "error": "The browser reference is invalid."]
            }
            let cards = windowManager.browserCards()
            guard let targetID = resolveGrokBrowserID(reference: rawReference, cards: cards),
                  let target = cards.first(where: { $0.id == targetID }) else {
                let contextual = GrokVoiceBrowserCloseTarget.isContextualReference(rawReference)
                let referenceLabel = rawReference ?? "this title"
                let error = contextual
                    ? (cards.count > 1
                        ? "Which browser card should I focus?"
                        : "No open browser card is available to focus.")
                    : "No open browser card named \(referenceLabel) was found."
                return [
                    "ok": false,
                    "error": error,
                    "availableBrowsers": grokBrowserRows(cards),
                ]
            }
            guard windowManager.focusBrowser(id: target.id) else {
                return ["ok": false, "error": "\(target.title) could not be focused."]
            }
            return [
                "ok": true,
                "mode": "focus",
                "browser": [
                    "id": target.id,
                    "title": target.title,
                    "url": target.url.absoluteString,
                ],
                "message": "\(target.title) is the primary focus card.",
            ]

        case "paintade_close_browser":
            let referenceProvided = arguments.keys.contains("reference")
            let rawReference = cleanGrokArgument(arguments["reference"], max: 240)
            guard !referenceProvided || rawReference != nil else {
                return ["ok": false, "error": "The browser reference is invalid."]
            }
            let cards = windowManager.browserCards()
            guard let targetID = resolveGrokBrowserID(reference: rawReference, cards: cards),
                  let target = cards.first(where: { $0.id == targetID }) else {
                let contextual = GrokVoiceBrowserCloseTarget.isContextualReference(rawReference)
                let referenceLabel = rawReference ?? "this title"
                let error = contextual
                    ? (cards.count > 1
                        ? "Which browser card should I close?"
                        : "No unambiguous open browser card is available to close.")
                    : "No open browser card named \(referenceLabel) was found."
                return [
                    "ok": false,
                    "error": error,
                    "availableBrowsers": grokBrowserRows(cards),
                ]
            }
            if !config.bypassesConfirmations {
                guard armGrokConfirmation(.closeBrowser(id: target.id, feedback: feedback)) else {
                    return ["ok": false, "error": "Another safety confirmation is already pending."]
                }
                return [
                    "ok": false,
                    "confirmationRequired": true,
                    "action": "close_browser",
                    "browser": [
                        "id": target.id,
                        "title": target.title,
                        "url": target.url.absoluteString,
                    ],
                    "message": "Should I really close the browser card \(target.title)? Ask the user for yes or no.",
                ]
            }
            guard windowManager.closeBrowser(id: target.id) else {
                return ["ok": false, "error": "\(target.title) could not be closed."]
            }
            return [
                "ok": true,
                "message": "\(target.title) was closed.",
                "browserID": target.id,
            ]

        case "paintade_spawn_agent":
            guard let rawProvider = cleanGrokArgument(arguments["provider"], max: 40),
                  let provider = Provider.resolve(id: rawProvider.lowercased()),
                  !provider.isPlainShell else {
                return [
                    "ok": false,
                    "error": "Unknown or unsupported agent provider.",
                    "availableProviders": providers.map(\.id),
                ]
            }
            let name = cleanGrokArgument(arguments["name"], max: 80)
            let task = cleanGrokArgument(arguments["task"], max: 12_000)
            let conversationID = cleanGrokArgument(arguments["conversation_id"], max: PeerMessaging.maxConversationIDLength)
            guard !arguments.keys.contains("conversation_id") || conversationID != nil else {
                return ["ok": false, "error": "conversation_id is invalid."]
            }

            if let task,
               SafetyGate.requiresConfirmationForUserMutation(
                   text: task,
                   confirmationMode: config.confirmMode,
                   bypassesConfirmations: config.bypassesConfirmations
               ) {
                guard armGrokConfirmation(.spawn(
                    providerID: provider.id,
                    name: name,
                    task: task,
                    conversationID: conversationID,
                    feedback: feedback
                )) else {
                    return ["ok": false, "error": "Another safety confirmation is already pending."]
                }
                return [
                    "ok": false,
                    "confirmationRequired": true,
                    "action": "spawn_agent",
                    "message": "Opening a \(provider.label) peer with that initial task needs explicit confirmation. Ask the user for yes or no.",
                ]
            }
            return spawnGrokAgent(
                provider: provider,
                name: name,
                task: task,
                conversationID: conversationID,
                feedback: feedback
            )

        case "paintade_focus_agent":
            guard let rawName = cleanGrokArgument(arguments["name"], max: 120),
                  let target = windowManager.resolveAgentName(rawName) else {
                return [
                    "ok": false,
                    "error": "No open PaintADE agent named \(cleanGrokArgument(arguments["name"], max: 120) ?? "this name") was found.",
                    "availableAgents": windowManager.agents().map(\.name),
                ]
            }
            guard windowManager.focus(name: target) else {
                return ["ok": false, "error": "\(target) could not be focused."]
            }
            return [
                "ok": true,
                "mode": "focus",
                "agent": target,
                "message": "\(target) is the primary focus card; agents appear as rows on the right and browser cards below.",
            ]

        case "paintade_exit_focus":
            let restored = windowManager.exitFocusMode()
            return [
                "ok": true,
                "mode": "normal",
                "restored": restored,
                "message": restored
                    ? "The normal workspace layout was restored."
                    : "Focus mode was not active.",
            ]

        case "paintade_close_agent":
            let nameArgumentProvided = arguments.keys.contains("name")
            let rawName = cleanGrokArgument(arguments["name"], max: 120)
            guard !nameArgumentProvided || rawName != nil else {
                return [
                    "ok": false,
                    "error": "The optional agent name is invalid.",
                ]
            }
            let openNames = windowManager.agents().map(\.name)
            guard let target = GrokVoiceCloseTarget.resolve(
                requestedName: rawName,
                focusedName: windowManager.lastFocused,
                openNames: openNames
            ) else {
                let contextual = GrokVoiceCloseTarget.isContextualReference(rawName)
                let error: String
                if contextual {
                    error = openNames.count > 1
                        ? "Which agent should I close? Open agents: \(openNames.joined(separator: ", "))."
                        : "No unambiguous agent is open to close."
                } else {
                    error = "No open PaintADE agent named \(rawName ?? "this name") was found."
                }
                var result: [String: Any] = [
                    "ok": false,
                    "error": error,
                    "availableAgents": openNames,
                ]
                if let focusedName = windowManager.lastFocused { result["focusedAgent"] = focusedName }
                return result
            }
            if !config.bypassesConfirmations {
                guard let record = windowManager.agentRecord(idOrName: target) else {
                    return ["ok": false, "error": "The agent is no longer open."]
                }
                guard armGrokConfirmation(.closeAgent(id: record.id, name: record.name, feedback: feedback)) else {
                    return ["ok": false, "error": "Another safety confirmation is already pending."]
                }
                return [
                    "ok": false,
                    "confirmationRequired": true,
                    "action": "close_agent",
                    "agent": target,
                    "message": "Should I really close \(target)? Ask the user for yes or no.",
                ]
            }
            guard windowManager.closeAgent(named: target) else {
                return ["ok": false, "error": "\(target) could not be closed."]
            }
            return ["ok": true, "message": "\(target) was closed.", "agent": target]

        case "paintade_confirm_close":
            return resolveGrokConfirmTool(
                approved: arguments["approved"] as? Bool ?? false,
                expected: { if case .closeAgent = $0 { return true }; return false },
                missing: "No agent-close confirmation is pending."
            )

        case "paintade_confirm_close_browser":
            return resolveGrokConfirmTool(
                approved: arguments["approved"] as? Bool ?? false,
                expected: { if case .closeBrowser = $0 { return true }; return false },
                missing: "No browser-card close confirmation is pending."
            )

        case "paintade_confirm_spawn":
            return resolveGrokConfirmTool(
                approved: arguments["approved"] as? Bool ?? false,
                expected: { if case .spawn = $0 { return true }; return false },
                missing: "No agent-spawn confirmation is pending."
            )

        case "paintade_inbox":
            guard windowManager.isPersistenceOperational else {
                return [
                    "ok": false,
                    "error": "The peer inbox is temporarily unavailable because of a persistence error.",
                ]
            }
            let requestedLimit = (arguments["limit"] as? Int) ?? PeerMessaging.defaultInboxLimit
            let limit = max(1, min(requestedLimit, PeerMessaging.maxInboxLimit))
            let messages: [PeerMessage]
            do {
                messages = try windowManager.currentPeerInboxForVoice(limit: limit)
            } catch {
                return [
                    "ok": false,
                    "error": "The peer inbox could not be read safely because persistence is unavailable.",
                ]
            }
            let summary = messages.isEmpty
                ? "No new peer messages for currently open agents."
                : String(messages.map {
                    "New peer message to \($0.targetName) from \($0.senderName). Message ID: \($0.id)."
                }.joined(separator: "\n").prefix(8_000))

            return [
                "ok": true,
                "summary": summary,
                "messages": messages.map { PeerMessaging.voiceMessageMetadata($0) },
            ]

        case "paintade_memory_read":
            let query = cleanGrokArgument(arguments["query"], max: 500)
            let requestedLimit = (arguments["limit"] as? Int) ?? 8
            let limit = max(1, min(requestedLimit, 20))
            do {
                let entries = try windowManager.readPeerMemory(
                    scope: .shared,
                    scopeID: nil,
                    key: nil,
                    query: query,
                    limit: limit,
                    authority: .user
                )
                return ["ok": true, "memory": entries.map { PeerMessaging.memoryData($0) }]
            } catch {
                return ["ok": false, "error": "Shared Memory could not be read."]
            }

        case "paintade_memory_write":
            guard let key = cleanGrokArgument(arguments["key"], max: PeerMessaging.maxKeyLength),
                  let value = cleanGrokArgument(arguments["value"], max: PeerMessaging.maxMemoryValueLength) else {
                return ["ok": false, "error": "Memory key or value is missing or too long."]
            }
            do {
                let entry = try windowManager.writePeerMemory(
                    scope: .shared,
                    scopeID: nil,
                    key: key,
                    value: value,
                    authority: .user
                )
                return ["ok": true, "message": "Shared Memory stored.", "memory": PeerMessaging.memoryData(entry)]
            } catch {
                return ["ok": false, "error": "Shared Memory could not be stored."]
            }

        case "paintade_send":
            guard let to = cleanGrokArgument(arguments["to"], max: 120),
                  let text = cleanGrokArgument(arguments["text"], max: PeerMessaging.maxMessageLength) else {
                return ["ok": false, "error": "Target or message is missing or too long."]
            }
            let imageID = cleanGrokArgument(arguments["image_id"], max: 160)
            guard !arguments.keys.contains("image_id") || imageID != nil else {
                return ["ok": false, "error": "image_id is invalid."]
            }
            if let imageID, imageArtifacts.artifact(id: imageID) == nil {
                return ["ok": false, "error": "No saved image with this image_id was found."]
            }
            let conversationID = cleanGrokArgument(arguments["conversation_id"], max: PeerMessaging.maxConversationIDLength)
            let replyToID = cleanGrokArgument(arguments["reply_to"], max: 160)
            guard !arguments.keys.contains("conversation_id") || conversationID != nil,
                  !arguments.keys.contains("reply_to") || replyToID != nil else {
                return ["ok": false, "error": "conversation_id or reply_to is invalid."]
            }
            guard let targetRecord = windowManager.agentRecord(idOrName: to) else {
                return ["ok": false, "error": "No open PaintADE agent named \(to) was found.", "availableAgents": windowManager.agents().map(\.name)]
            }
            let needsConfirmation = imageID != nil
                || SafetyGate.requiresConfirmationForUserMutation(
                    text: text,
                    confirmationMode: config.confirmMode,
                    bypassesConfirmations: config.bypassesConfirmations
                )
            if needsConfirmation {
                guard armGrokConfirmation(.peerSend(
                    toID: targetRecord.id,
                    toName: targetRecord.name,
                    text: text,
                    conversationID: conversationID,
                    replyToID: replyToID,
                    imageID: imageID,
                    feedback: feedback
                )) else {
                    return ["ok": false, "error": "Another safety confirmation is already pending."]
                }
                return [
                    "ok": false,
                    "confirmationRequired": true,
                    "message": "The peer message to \(targetRecord.name) needs explicit confirmation. Ask the user for yes or no.",
                ]
            }
            return deliverGrokPeerMessage(
                to: targetRecord.id,
                text: text,
                conversationID: conversationID,
                replyToID: replyToID,
                imageID: imageID,
                feedback: feedback
            )

        case "paintade_confirm_send":
            return resolveGrokConfirmTool(
                approved: arguments["approved"] as? Bool ?? false,
                expected: { if case .peerSend = $0 { return true }; return false },
                missing: "No peer message is awaiting confirmation."
            )

        default:
            return ["ok": false, "error": "Unknown PaintADE tool."]
        }
    }

    private func spawnGrokAgent(
        provider: Provider,
        name: String?,
        task: String?,
        conversationID: String?,
        feedback: FeedbackChannel
    ) -> [String: Any] {
        // Match the current MCP peer_spawn contract while keeping the
        // optional first request rollback-safe. Explicit Board assignments
        // stay on their separate compatibility commands.
        guard let outcome = windowManager.spawnAgentWithInitialPeerMessage(
            provider: provider,
            requestedName: name,
            sourceAgentID: nil,
            spawnDepth: 0,
            task: task,
            conversationID: conversationID,
            authority: .user
        ) else {
            return [
                "ok": false,
                "error": "\(provider.label) could not be started. Check that the provider CLI is installed and logged in.",
            ]
        }
        let agent: [String: Any] = [
            "id": outcome.launch.agentID,
            "name": outcome.launch.name,
            "provider": outcome.launch.providerID,
            "state": outcome.launch.state.rawValue,
            "capability": outcome.launch.capability.rawValue,
            "isOrchestrator": false,
        ]
        if let error = outcome.initialMessageError {
            var failure: [String: Any] = [
                "ok": false,
                "error": peerErrorCode(error),
                "agent": agent,
                "partial": !outcome.rolledBack,
                "rolledBack": outcome.rolledBack,
            ]
            if !outcome.rolledBack { failure["retryAgentID"] = outcome.launch.agentID }
            failure["message"] = outcome.rolledBack
                ? "The spawn was rolled back because the initial peer message could not be stored."
                : "The agent is partially set up; send the message to its agent ID instead of spawning again."
            return failure
        }
        if let message = outcome.message {
            feedback.peerMessageCreated(message)
            return [
                "ok": true,
                "message": "\(outcome.launch.name) was opened; the initial task is in its inbox as a peer message.",
                "agent": agent,
                "peerMessage": PeerMessaging.voiceMessageMetadata(message),
            ]
        }
        return [
            "ok": true,
            "message": "\(outcome.launch.name) was opened.",
            "agent": agent,
        ]
    }

    private func deliverGrokPeerMessage(
        to: String,
        text: String,
        conversationID: String? = nil,
        replyToID: String? = nil,
        imageID: String? = nil,
        feedback: FeedbackChannel? = nil
    ) -> [String: Any] {
        guard let targetRecord = windowManager.agentRecord(idOrName: to) else {
            return ["ok": false, "error": "No open PaintADE agent named \(to) was found."]
        }
        let targetName = targetRecord.name
        var finalText = text
        var imageName: String?
        if let imageID {
            guard let artifact = imageArtifacts.artifact(id: imageID) else {
                return ["ok": false, "error": "The saved image is no longer available."]
            }
            guard let workspace = targetRecord.workspace,
                  !workspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return [
                    "ok": false,
                    "error": "Image references require the target agent to have a workspace.",
                ]
            }
            do {
                let materializedURL = try imageArtifacts.materializedURL(
                    for: artifact,
                    workspace: workspace
                )
                let workspaceURL = URL(fileURLWithPath: workspace, isDirectory: true)
                    .standardizedFileURL
                let workspacePrefix = workspaceURL.path.hasSuffix("/")
                    ? workspaceURL.path
                    : workspaceURL.path + "/"
                guard materializedURL.path.hasPrefix(workspacePrefix) else {
                    return ["ok": false, "error": "The image reference escaped the agent workspace."]
                }
                let relativePath = String(materializedURL.path.dropFirst(workspacePrefix.count))
                finalText += "\n\nImage reference from PaintADE:\nArtifact ID: \(artifact.id)\nRelative file: \(relativePath)\nDisplay name: \(artifact.displayName)\n\nUse this workspace-relative image file as a reference for the task."
                imageName = artifact.displayName
            } catch {
                return ["ok": false, "error": "The image reference could not be prepared in the agent workspace."]
            }
        }
        feedback?.commandState(
            .delivering,
            detail: "Delivering peer message to \(targetName)",
            targetName: targetName
        )
        guard let message = windowManager.sendPeerMessageFromUser(
            toName: to,
            text: finalText,
            conversationID: conversationID,
            replyToID: replyToID
        ) else {
            return ["ok": false, "error": windowManager.lastPeerMessageFailureMessage ?? "Peer message could not be sent."]
        }
        feedback?.peerMessageCreated(message)
        if let imageName, config.voiceInterfaceEnabled && config.grokRealtimeBuddyEnabled {
            ensureGrokRealtimePanel()
            grokRealtimePanel?.showImageReferenced(to: message.targetName, name: imageName)
        }
        return [
            "ok": true,
            "message": "Peer message to \(message.targetName) was placed in the inbox.",
            "peerMessage": PeerMessaging.voiceMessageMetadata(message),
        ]
    }

    private func cleanGrokArgument(_ value: Any?, max: Int) -> String? {
        guard let raw = value as? String else { return nil }
        return PeerMessaging.clean(raw, max: max)
    }

    private func selectTTSEngine(_ engine: String) {
        guard AppConfig.ttsEngines.contains(engine) else { return }
        AppConfig.write { $0["ttsEngine"] = engine }
        reloadVoiceConfigFromDisk()
        let label: String
        switch engine {
        case "off": label = "Off"
        case "grok": label = "Grok TTS"
        case "qwen": label = "Qwen"
        case "piper": label = "Piper"
        default: label = "System"
        }
        windowManager.speech.respond("Voice: \(label).")
        settingsPanel.refreshIfVisible()
    }

    private func selectSTTEngine(_ engine: String) {
        guard AppConfig.sttEngines.contains(engine) else { return }
        AppConfig.write { $0["sttEngine"] = engine }
        reloadVoiceConfigFromDisk()
        let label = SpeechInputEngine(rawValue: engine)?.title ?? SpeechInputEngine.automatic.title
        windowManager.speech.respond("Speech input: \(label).")
        settingsPanel.refreshIfVisible()
    }

    private func reloadVoiceConfigFromDisk() {
        config = AppConfig.load()
        voice?.applyConfig(config)
        voice?.setVoiceCaptureEnabled(
            config.voiceInterfaceEnabled && grokRealtimeVoice?.isActive != true
        )
        windowManager.applySpeechConfig(config)
    }

    private func selectAutoArrangeMode(_ mode: AutoArrangeMode) {
        guard mode != windowManager.currentAutoArrangeMode else { return }
        windowManager.setAutoArrangeMode(mode)
        commandBar.setAutoArrangeMode(mode)
    }

    @discardableResult
    private func selectAgentPermissionMode(_ mode: AgentPermissionMode) -> Bool {
        guard mode != windowManager.currentAgentPermissionMode else { return true }
        if mode == .yolo {
            let alert = NSAlert()
            alert.messageText = "Enable CLI YOLO for new windows?"
            alert.informativeText = "New agents will skip provider confirmations. Codex also starts without a sandbox. This mode applies only to new windows and does not change provider configuration."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Enable CLI YOLO")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
        }
        windowManager.setAgentPermissionMode(mode)
        config.agentPermissionMode = mode
        AppConfig.write { $0["agentPermissionMode"] = mode.rawValue }
        commandBar.refreshSettingsStatus()
        let response: String
        switch mode {
        case .normal: response = "New agents will ask for provider confirmations again."
        case .automatic: response = "New agents start in provider auto mode when available."
        case .yolo: response = "CLI YOLO applies to new agents."
        }
        windowManager.speech.respond(response)
        return true
    }

    @objc private func toggleCommandCenter(_ sender: Any?) {
        popup.toggle()
    }

    @objc private func openSettingsMenu(_ sender: Any?) {
        settingsPanel.show()
    }

    @objc private func openActivityOverviewMenu(_ sender: Any?) {
        openDesk(.team)
    }

    @objc private func openStickyNoteMenu(_ sender: Any?) {
        openDesk(.note)
    }

    /// Sticky send uses SafetyGate + the user terminal write. It must not go
    /// through IntentParser: words like "to" inside the note would be sliced.
    private func sendStickyNoteThroughUserPath() -> (ok: Bool, name: String?, message: String) {
        let text = windowManager.loadStickyText().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return (false, nil, "Sticky note is empty.")
        }
        guard let name = windowManager.focusedVisibleAgentName() else {
            return (false, nil, "Focus an agent first.")
        }
        guard let voice else {
            return (false, name, "Command ingress is not ready.")
        }
        let visual = commandFeedback.begin(
            input: text,
            source: .typed,
            displaySource: "STICKY NOTE"
        )
        commandFeedbackPanel.show()
        voice.sendUserTask(to: name, text: text, source: .typed, feedback: visual)
        return (true, name, "Sending to \(name)")
    }

    private func openDesk(_ page: WorkspaceDeskPage) {
        switch page {
        case .note:
            stickyNote.show()
        case .team, .memory, .progress:
            activityOverview.show(page: page)
        }
    }

    @discardableResult
    private func handleDeskAction(_ action: WorkspaceDeskAction) -> String? {
        switch action {
        case .openSticky:
            stickyNote.show()
            return nil
        case .sendSticky:
            let result = sendStickyNoteThroughUserPath()
            return result.message
        default:
            let message = windowManager.handleDeskAction(action)
            activityOverview.refreshIfVisible()
            return message
        }
    }

    @objc private func arrangeWindows(_ sender: Any?) {
        windowManager.arrangeWindowsNow()
    }

    @objc private func exitFocusMode(_ sender: Any?) {
        guard windowManager.exitFocusMode() else { return }
        windowManager.speech.respond("Focus mode ended.")
    }

    @objc private func resetCanvas(_ sender: Any?) {
        windowManager.resetCanvas()
    }

    private func updateCommandCenterMenuShortcut(_ registeredCombo: String) {
        guard let commandCenterItem else { return }
        commandCenterItem.title = "Command search (\(registeredCombo))"
        // Carbon owns this global shortcut. Registering the same equivalent in
        // the local menu delivered a second toggle while PaintADE was active.
        commandCenterItem.keyEquivalent = ""
        commandCenterItem.keyEquivalentModifierMask = []
    }

    private func updateGrokRealtimeMenuItem() {
        guard let grokRealtimeItem else { return }
        let action = grokRealtimeVoice?.isActive == true ? "stop" : "start"
        let combo = hotKey?.registeredVoiceCombo ?? "⌥⌘V"
        grokRealtimeItem.title = "Grok Voice \(action) (\(combo))"
        grokRealtimeItem.state = grokRealtimeVoice?.isActive == true ? .on : .off
    }

    private func updateVoiceInterfaceMenu() {
        let enabled = config.voiceInterfaceEnabled
        voiceMenuItem?.isHidden = !enabled
        dictationItem?.isHidden = !enabled
        grokRealtimeItem?.isHidden = !enabled
        if !enabled {
            dictationItem?.state = .off
            grokRealtimeItem?.state = .off
        }
    }

    @objc private func toggleGrokRealtimeVoiceMenu(_ sender: Any?) {
        toggleGrokRealtimeVoice()
    }

    // MARK: Projects

    private func rebuildProjektMenu() {
        guard let projektMenu else { return }
        projektMenu.removeAllItems()
        for project in windowManager.projects {
            let item = NSMenuItem(title: project.name, action: #selector(switchProjectPicked(_:)), keyEquivalent: "")
            item.target = self
            item.state = project.id == windowManager.currentProject?.id ? .on : .off
            item.representedObject = project.id
            projektMenu.addItem(item)
        }
        if !windowManager.projects.isEmpty {
            projektMenu.addItem(NSMenuItem.separator())
        }
        let newItem = NSMenuItem(title: "New project…", action: #selector(newProjectMenu(_:)), keyEquivalent: "")
        newItem.target = self
        projektMenu.addItem(newItem)
        let openItem = NSMenuItem(title: "Open project…", action: #selector(openProjectMenu(_:)), keyEquivalent: "")
        openItem.target = self
        projektMenu.addItem(openItem)
        if let current = windowManager.currentProject {
            projektMenu.addItem(NSMenuItem.separator())
            let forget = NSMenuItem(
                title: "Remove «\(current.name)» from list",
                action: #selector(forgetCurrentProject(_:)),
                keyEquivalent: ""
            )
            forget.target = self
            projektMenu.addItem(forget)
        }
    }

    private func showNewProjectDialog() {
        let alert = NSAlert()
        alert.messageText = "New project"
        alert.informativeText = "Project folder name (under ~/Documents/PaintADE-Projekte):"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.placeholderString = "e.g. Website Relaunch"
        alert.accessoryView = input
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = input
        if alert.runModal() == .alertFirstButtonReturn {
            let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            windowManager.createProject(name: name)
        }
    }

    @objc private func newProjectMenu(_ sender: Any?) {
        showNewProjectDialog()
    }

    @objc private func openProjectMenu(_ sender: Any?) {
        windowManager.presentOpenProjectPanel()
    }

    @objc private func switchProjectPicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        windowManager.switchProject(to: id)
    }

    @objc private func forgetCurrentProject(_ sender: Any?) {
        guard let id = windowManager.currentProject?.id else { return }
        windowManager.forgetProject(id: id)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem === removeBackgroundItem {
            return backgroundView?.hasWallpaper ?? false
        }
        return true
    }

    private func installMenu() {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(
            NSMenuItem(title: "Quit PaintADE", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        )
        let appMenuItem = NSMenuItem()
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let viewMenu = NSMenu(title: "View")
        let fullScreenItem = NSMenuItem(
            title: "Toggle Full Screen",
            action: #selector(toggleFullScreen(_:)),
            keyEquivalent: "f"
        )
        fullScreenItem.keyEquivalentModifierMask = [.control, .command]
        fullScreenItem.target = self
        viewMenu.addItem(fullScreenItem)
        let commandCenterItem = NSMenuItem(
            title: "Command search (⌥Space)",
            action: #selector(toggleCommandCenter(_:)),
            keyEquivalent: ""
        )
        commandCenterItem.target = self
        viewMenu.addItem(commandCenterItem)
        self.commandCenterItem = commandCenterItem
        let activityOverviewItem = NSMenuItem(
            title: "Mission Control…",
            action: #selector(openActivityOverviewMenu(_:)),
            keyEquivalent: "m"
        )
        activityOverviewItem.keyEquivalentModifierMask = [.command, .option]
        activityOverviewItem.target = self
        viewMenu.addItem(activityOverviewItem)
        let stickyNoteItem = NSMenuItem(
            title: "Sticky note…",
            action: #selector(openStickyNoteMenu(_:)),
            keyEquivalent: ""
        )
        stickyNoteItem.target = self
        viewMenu.addItem(stickyNoteItem)
        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(openSettingsMenu(_:)),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        viewMenu.addItem(settingsItem)
        let onboardingItem = NSMenuItem(
            title: "Open onboarding again…",
            action: #selector(openOnboarding(_:)),
            keyEquivalent: ""
        )
        onboardingItem.target = self
        viewMenu.addItem(onboardingItem)
        viewMenu.addItem(NSMenuItem.separator())

        let chooseBgItem = NSMenuItem(
            title: "Choose wallpaper…",
            action: #selector(chooseBackground(_:)),
            keyEquivalent: ""
        )
        chooseBgItem.target = self
        viewMenu.addItem(chooseBgItem)

        let removeBgItem = NSMenuItem(
            title: "Remove wallpaper",
            action: #selector(removeBackground(_:)),
            keyEquivalent: ""
        )
        removeBgItem.target = self
        viewMenu.addItem(removeBgItem)
        removeBackgroundItem = removeBgItem

        viewMenu.addItem(NSMenuItem.separator())
        let wallpaperMenu = NSMenu(title: "PaintADE Pixel-Wallpaper")
        for wallpaper in PaintADEWallpaperCatalog.all {
            let item = NSMenuItem(
                title: wallpaper.title,
                action: #selector(selectBundledWallpaper(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = wallpaper.filename
            wallpaperMenu.addItem(item)
        }
        let wallpaperMenuItem = NSMenuItem(title: "Pixel wallpaper", action: nil, keyEquivalent: "")
        wallpaperMenuItem.submenu = wallpaperMenu
        viewMenu.addItem(wallpaperMenuItem)

        let viewMenuItem = NSMenuItem()
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        let windowMenu = NSMenu(title: "Window")
        let newTerminalItem = NSMenuItem(
            title: "New terminal",
            action: #selector(openTerminal(_:)),
            keyEquivalent: "t"
        )
        newTerminalItem.target = self
        windowMenu.addItem(newTerminalItem)
        let newBrowserItem = NSMenuItem(
            title: "New browser",
            action: #selector(openBrowser(_:)),
            keyEquivalent: "b"
        )
        newBrowserItem.keyEquivalentModifierMask = [.command]
        newBrowserItem.target = self
        windowMenu.addItem(newBrowserItem)
        let exitFocusItem = NSMenuItem(
            title: "Exit focus mode",
            action: #selector(exitFocusMode(_:)),
            keyEquivalent: ""
        )
        exitFocusItem.target = self
        windowMenu.addItem(exitFocusItem)
        let arrangeItem = NSMenuItem(
            title: "Arrange windows automatically",
            action: #selector(arrangeWindows(_:)),
            keyEquivalent: ""
        )
        arrangeItem.target = self
        windowMenu.addItem(arrangeItem)
        let resetCanvasItem = NSMenuItem(
            title: "Center canvas",
            action: #selector(resetCanvas(_:)),
            keyEquivalent: "0"
        )
        resetCanvasItem.keyEquivalentModifierMask = [.command]
        resetCanvasItem.target = self
        windowMenu.addItem(resetCanvasItem)
        let windowMenuItem = NSMenuItem()
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        let projektMenu = NSMenu(title: "Project")
        self.projektMenu = projektMenu
        let projektMenuItem = NSMenuItem()
        projektMenuItem.submenu = projektMenu
        mainMenu.addItem(projektMenuItem)

        let voiceMenu = NSMenu(title: "Voice")
        let item = NSMenuItem(
            title: "Speak (hold Control)",
            action: #selector(toggleDictation(_:)),
            keyEquivalent: "v"
        )
        item.keyEquivalentModifierMask = [.control, .shift, .command]
        item.target = self
        voiceMenu.addItem(item)
        dictationItem = item

        let grokItem = NSMenuItem(
            title: "Start Grok Voice (⌥⌘V)",
            action: #selector(toggleGrokRealtimeVoiceMenu(_:)),
            keyEquivalent: ""
        )
        grokItem.target = self
        voiceMenu.addItem(grokItem)
        grokRealtimeItem = grokItem
        let voiceMenuItem = NSMenuItem()
        voiceMenuItem.submenu = voiceMenu
        mainMenu.addItem(voiceMenuItem)
        self.voiceMenuItem = voiceMenuItem

        NSApp.mainMenu = mainMenu
        updateVoiceInterfaceMenu()
    }

    /// Reflect the push-to-talk state in the Voice menu (the only app-level
    /// listening indicator right now).
    private func updateDictationItem(listening: Bool) {
        guard let dictationItem else { return }
        dictationItem.title = listening
            ? "Listening – release Control to send"
            : "Speak (hold Control)"
        dictationItem.state = listening ? .on : .off
    }
}
