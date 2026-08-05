import AppKit
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var config = AppConfig.load()
    private lazy var windowManager = WindowManager(config: config)
    private let commandBar = CommandBarController()
    private lazy var popup = CommandCenterPopup()
    private lazy var activityOverview = ActivityOverviewPanel()
    private lazy var runOverviewPanel = RunOverviewPanel()
    private lazy var settingsPanel = SettingsPanel()
    private var hotKey: HotKeyController?
    private var voice: VoiceCoordinator?
    private var grokRealtimeVoice: GrokRealtimeVoiceController?
    private var grokRealtimePanel: GrokRealtimeVoicePanel?
    private let imageArtifacts = PaintADEImageArtifactStore()
    private var pendingGrokPeerSend: (to: String, text: String)?
    private var pendingGrokCloseAgent: String?
    private var pendingGrokCloseBrowser: String?
    private var grokOAuthLogin: Process?
    private var bridgeServer: BridgeServer?
    private var runTickTimer: Timer?
    private let audit = AuditRecorder()
    private var backgroundWindow: DesktopBackgroundWindow?
    private var dictationItem: NSMenuItem?
    private var grokRealtimeItem: NSMenuItem?
    private var removeBackgroundItem: NSMenuItem?
    private var commandCenterItem: NSMenuItem?
    private var projektMenu: NSMenu?
    private var didCreateWorkspace = false
    private var startupFullscreenAttempts = 0
    private var fullscreenTransitionPending = false
    /// Finder / shell URL events can arrive before the full-screen workspace
    /// exists. Keep them until WindowManager and VoiceCoordinator are ready.
    private var pendingDesktopURLs: [URL] = []
    private var deferredOverlayReanchor: DispatchWorkItem?

    private var backgroundView: DesktopBackgroundView? {
        backgroundWindow?.contentView as? DesktopBackgroundView
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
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
        popup.screenProvider = workspaceScreen
        popup.attach(to: backgroundWindow)
        activityOverview.screenProvider = workspaceScreen
        settingsPanel.screenProvider = workspaceScreen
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

        let voice = VoiceCoordinator(windowManager: windowManager, config: config)
        voice.onListeningChanged = { [weak self] listening in
            self?.updateDictationItem(listening: listening)
            self?.commandBar.setListening(listening)
        }
        voice.onVoiceTranscript = { [weak self] transcript in
            self?.commandBar.setLastTranscript(transcript)
        }
        self.voice = voice

        // The token-protected request/response bridge for the `paintade`
        // CLI. Starts immediately so agent cards can call back even before
        // the full-screen workspace exists; mutating commands wait for it.
        // Identity is resolved server-side from the presented secret — the
        // handler only ever sees the authority the token actually proves.
        let server = BridgeServer(
            resolveAuthority: { [weak self] token in
                self?.windowManager.bridgeAuthority(forToken: token) ?? .none
            }
        ) { [weak self] request, authority in
            guard let self else {
                return BridgeProtocol.Response(
                    requestID: request.id, ok: false, errorCode: .unavailable,
                    message: "Die App beendet sich gerade.", dataJSON: nil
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
        // Filesystem security failures become audit events — "logged loudly"
        // means visible in the activity overview, not only NSLog.
        server.onPermissionsFailure = { [weak self] reason in
            self?.audit.record(AuditEvent(
                action: "security.permissions",
                source: "app",
                target: "",
                outcome: "error:chmod",
                detail: reason
            ))
        }
        // The bridge requires the literal ~/Library/Application Support path.
        // App-sandboxing would containerize it and silently break the CLI —
        // make that a visible failure, not a mystery.
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil {
            NSLog("[Bridge] SECURITY: running sandboxed — the paintade CLI bridge will not work")
            audit.record(AuditEvent(
                action: "security.permissions",
                source: "app", target: "",
                outcome: "error:sandbox",
                detail: "App-Sandbox inkompatibel mit der CLI-Bridge"
            ))
        }
        server.start()
        bridgeServer = server
        windowManager.auditEvent = { [weak self] event in
            self?.audit.record(event)
        }
        windowManager.onUserTaskDispatched = { [weak self] task in
            guard let self else { return }
            guard self.config.grokRealtimeBuddyEnabled else { return }
            self.ensureGrokRealtimePanel()
            let targetFrame = self.windowManager.agentFrame(idOrName: task.targetAgentID ?? task.targetName)
            self.grokRealtimePanel?.showDispatch(
                to: task.targetName,
                taskText: task.text,
                targetFrame: targetFrame
            )
        }
        windowManager.onUserTaskDeliveryChanged = { [weak self] task, delivered in
            guard let self else { return }
            if delivered {
                self.grokRealtimePanel?.showDispatchDelivered(to: task.targetName)
            } else if task.sourceName == "Grok Voice" {
                self.grokRealtimePanel?.showDispatchFailed(to: task.targetName)
            }
        }
        windowManager.onImageDropped = { [weak self] controller, url in
            self?.deliverImageArtifact(url, to: controller) ?? false
        }
        // Confirmed run start through the singular pending slot.
        voice.onConfirmedRunStart = { [weak self] goal in
            _ = self?.executeRunStart(goal: goal)
        }
        windowManager.voicePendingConfirmation = { [weak self] in
            self?.voice?.hasPendingConfirmation ?? false
        }
        // Run bookkeeping tick: runtime checkpointing, stall detection and
        // the runtime/overflow caps. Timers coalesce, so every run verb
        // also checks lazily (defense in depth per design).
        runTickTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            // Heavy stack parked when heavyRunsEnabled is false (board is product path).
            if self.config.heavyRunsEnabled {
                self.windowManager.runCenter.tick()
            } else {
                let staleAfter = self.config.boardStaleAfterSec
                if self.windowManager.boardCenter.refreshStale(staleAfter: staleAfter) {
                    self.windowManager.notifyBoardActivityChanged()
                }
            }
        }

        // Command bar wiring (replaces the icon dock + listening pill).
        commandBar.onOpenProvider = { [weak self] provider in
            self?.windowManager.openWindow(for: provider)
        }
        commandBar.onOpenBrowser = { [weak self] in
            self?.windowManager.openBrowser()
        }
        commandBar.onTypedCommand = { [weak self] text in
            guard let self else { return }
            self.voice?.dispatch(text, source: .typed, feedback: self.windowManager.speech)
        }
        commandBar.onMicClick = { [weak self] in
            self?.voice?.toggleDictation()
        }
        commandBar.onGrokVoiceClick = { [weak self] in
            self?.toggleGrokRealtimeVoice()
        }
        commandBar.onOpenCommandCenter = { [weak self] in
            self?.popup.toggle()
        }
        commandBar.onOpenActivityOverview = { [weak self] in
            self?.activityOverview.toggle()
        }
        commandBar.onOpenRunOverview = { [weak self] in
            guard let self, self.config.heavyRunsEnabled else { return }
            self.runOverviewPanel.toggle()
        }
        commandBar.onOpenSettings = { [weak self] in
            self?.settingsPanel.toggle()
        }
        commandBar.onArrangeWindows = { [weak self] in
            self?.windowManager.arrangeWindowsNow()
        }
        commandBar.onRequestKeyReturn = { [weak self] in
            guard let self, NSApp.isActive, let name = self.windowManager.lastFocused else { return }
            _ = self.windowManager.focus(name: name)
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
        settingsPanel.onSelectTTSEngine = { [weak self] engine in
            self?.selectTTSEngine(engine)
        }
        settingsPanel.onTestVoice = { [weak self] in
            self?.windowManager.speech.speak("PaintADE. Die Stimme ist bereit.")
        }
        settingsPanel.grokOAuthStatusProvider = {
            GrokOAuthStore.shared.statusLabel()
        }
        settingsPanel.grokRealtimeStatusProvider = { [weak self] in
            if self?.grokRealtimeVoice?.isRunning == true { return "Läuft · native macOS Voice" }
            if self?.grokRealtimeVoice?.isActive == true { return "Startet · native macOS Voice" }
            return "Bereit"
        }
        settingsPanel.grokVoiceProvider = { [weak self] in
            self?.config.grokRealtimeVoice ?? "eve"
        }
        settingsPanel.grokBuddyEnabledProvider = { [weak self] in
            self?.config.grokRealtimeBuddyEnabled ?? true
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
        settingsPanel.onOpenActivityOverview = { [weak self] in
            self?.activityOverview.toggle()
        }
        settingsPanel.onOpenRunOverview = { [weak self] in
            guard let self, self.config.heavyRunsEnabled else { return }
            self.runOverviewPanel.toggle()
        }
        settingsPanel.heavyRunsEnabledProvider = { [weak self] in
            self?.config.heavyRunsEnabled ?? false
        }
        commandBar.setYoloMode(config.confirmMode == "yolo")
        commandBar.setAutoArrangeMode(windowManager.currentAutoArrangeMode)
        windowManager.onCloseRequest = { [weak self] name in
            self?.confirmCloseAgent(named: name)
        }
        windowManager.onActivityChanged = { [weak self] in
            self?.activityOverview.refreshIfVisible()
            if self?.config.heavyRunsEnabled == true {
                self?.runOverviewPanel.refreshIfVisible()
            }
            self?.windowManager.refreshRunVisuals()
        }
        windowManager.onProjectsChanged = { [weak self] in
            guard let self else { return }
            self.rebuildProjektMenu()
            self.commandBar.setProjectLabel(self.windowManager.currentProject?.name ?? "(Standard)")
        }
        rebuildProjektMenu()

        // Spotlight-style launcher + global hotkey (⌥Space).
        popup.agentsProvider = { [weak self] in self?.windowManager.agents() ?? [] }
        popup.onFocusAgent = { [weak self] name in
            _ = self?.windowManager.focus(name: name)
        }
        popup.onOpenProvider = { [weak self] provider in
            self?.windowManager.openWindow(for: provider)
        }
        popup.onOpenBrowser = { [weak self] in
            self?.windowManager.openBrowser()
        }
        popup.onDispatchTyped = { [weak self] text in
            guard let self else { return }
            self.voice?.dispatch(text, source: .typed, feedback: self.windowManager.speech)
        }
        popup.onNewProject = { [weak self] in self?.showNewProjectDialog() }
        popup.onOpenProject = { [weak self] in self?.windowManager.presentOpenProjectPanel() }
        popup.onOpenSettings = { [weak self] in self?.settingsPanel.show() }
        popup.onSwitchProject = { [weak self] id in self?.windowManager.switchProject(to: id) }
        popup.projectsProvider = { [weak self] in
            guard let self else { return [] }
            return self.windowManager.projects.map { p in
                (id: p.id, name: p.name, isCurrent: p.id == self.windowManager.currentProject?.id)
            }
        }
        activityOverview.overviewProvider = { [weak self] in
            self?.windowManager.activityOverview() ?? WorkspaceActivityOverview(agents: [], tasks: [], browsers: [])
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

        // Run/team panel (top-left) + canvas edges + badges.
        runOverviewPanel.screenProvider = workspaceScreen
        runOverviewPanel.overviewProvider = { [weak self] in
            self?.windowManager.runOverview()
        }
        runOverviewPanel.onFocusAgent = { [weak self] name in
            _ = self?.windowManager.focus(name: name)
        }
        runOverviewPanel.onPause = { [weak self] in
            guard let self, let run = self.windowManager.runCenter.activeRun() else { return }
            _ = self.windowManager.pauseRun(run.id)
        }
        runOverviewPanel.onResume = { [weak self] in
            guard let self, let run = self.windowManager.runCenter.activeRun() else { return }
            _ = self.windowManager.resumeRun(run.id)
        }
        runOverviewPanel.onCancel = { [weak self] in
            guard let self, let run = self.windowManager.runCenter.activeRun() else { return }
            let alert = NSAlert()
            alert.messageText = "Run \(run.displayLabel) abbrechen?"
            alert.informativeText = "Offene Aufgaben werden mit Grund storniert. Das kann nicht rückgängig gemacht werden."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Run abbrechen")
            alert.addButton(withTitle: "Weiterlaufen lassen")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            _ = self.windowManager.cancelRun(run.id, reason: "Über die Run-Übersicht abgebrochen", actor: .user, actorName: "user")
        }
        runOverviewPanel.onCluster = { [weak self] in
            self?.windowManager.clusterActiveRun()
        }
        windowManager.runEdgesSink = { [weak self] edges in
            self?.backgroundView?.setRunEdges(edges)
        }
        windowManager.liveSecurityLevels = { [weak self] in
            guard let self else { return ("dangerous", "normal") }
            return (self.config.confirmMode, self.config.agentPermissionMode.rawValue)
        }
        commandBar.onEmptyCommit = { [weak self] in
            self?.popup.toggle()
        }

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
        runTickTimer?.invalidate()
        runTickTimer = nil
        grokRealtimeVoice?.stop()
        grokRealtimeVoice = nil
        grokRealtimePanel?.hide()
        grokRealtimePanel = nil
        grokOAuthLogin?.terminate()
        grokOAuthLogin = nil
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

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let backgroundWindow,
              (notification.object as AnyObject?) === backgroundWindow else { return }
        fullscreenTransitionPending = false
        startupFullscreenAttempts = 0
        // Create (or re-show) the workspace now that we are on the full-screen Space,
        // so the windows are born on the same Space as the background.
        popup.attach(to: self.backgroundWindow)
        ensureWorkspace()
        // AppKit can deliver the notification just before the new Space is
        // active. One deferred pass makes the auxiliary cards follow the
        // background even on slower Space transitions.
        DispatchQueue.main.async { [weak self] in
            self?.windowManager.bringAllToFront()
            self?.reanchorWorkspaceOverlays()
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let backgroundWindow,
              (notification.object as AnyObject?) === backgroundWindow else { return }
        // Keep the normal-window escape hatch usable too; cards must never
        // remain stranded in the former full-screen Space.
        windowManager.bringAllToFront()
        reanchorWorkspaceOverlays()
    }

    private func requestStartupFullscreen() {
        guard let backgroundWindow else { return }
        if backgroundWindow.styleMask.contains(.fullScreen) {
            ensureWorkspace()
            return
        }
        guard !fullscreenTransitionPending else { return }

        // A launch can briefly race AppKit's activation. Retry once after the
        // transition window instead of constructing cards on the wrong Space.
        guard startupFullscreenAttempts < 2 else {
            NSLog("[Workspace] fullscreen unavailable after startup retries; restoring cards in the current space")
            ensureWorkspace()
            windowManager.bringAllToFront()
            return
        }

        startupFullscreenAttempts += 1
        fullscreenTransitionPending = true
        NSApp.activate(ignoringOtherApps: true)
        backgroundWindow.makeKeyAndOrderFront(nil)
        backgroundWindow.toggleFullScreen(nil)

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            self.fullscreenTransitionPending = false
            if self.backgroundWindow?.styleMask.contains(.fullScreen) == true {
                self.ensureWorkspace()
            } else {
                self.requestStartupFullscreen()
            }
        }
    }

    private func ensureWorkspace() {
        if !didCreateWorkspace {
            didCreateWorkspace = true
            commandBar.show()
            windowManager.restoreOrCreateDefaults()
            let queued = pendingDesktopURLs
            pendingDesktopURLs.removeAll()
            queued.forEach(handleDesktopURL)
        } else {
            // Re-anchor against the (possibly full-screen) visibleFrame —
            // fixes the race where full-screen completes after the safety net.
            reanchorWorkspaceOverlays()
            windowManager.bringAllToFront()
        }
        scheduleWorkspaceOverlayReanchor()
        ensureGrokRealtimePanel()
    }

    /// Throttle state for the spoken URL refusal (every attempt is audited;
    /// speech coalesces so a spraying process cannot drown the app's audio).
    private var lastURLRefusalSpokenAt: Date?

    private func handleDesktopURL(_ url: URL) {
        guard let command = DesktopCommand.parse(url) else {
            // Garbage / unknown hosts are audited distinctly (detail
            // "unparseable", target = host only — never the query string).
            audit.record(URLBridgePolicy.garbageRefusalEvent(url: url))
            speakURLRefusal("Diesen PaintADE-Befehl konnte ich nicht ausführen.")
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
            speakURLRefusal("URL-Befehle sind deaktiviert — bitte nutze den paintade-Befehl im Terminal.")
        }
    }

    private func speakURLRefusal(_ message: String) {
        let now = Date()
        guard URLBridgePolicy.shouldSpeak(now: now, lastSpoken: lastURLRefusalSpokenAt) else { return }
        lastURLRefusalSpokenAt = now
        windowManager.speech.respond(message)
    }

    // MARK: Bridge handler (token-protected CLI protocol)

    private func handleBridgeRequest(_ request: BridgeProtocol.Request, authority: CallerAuthority) -> BridgeProtocol.Response {
        // IDENTITY IS SERVER-DERIVED: the caller is whatever the presented
        // token proves (resolved by BridgeServer before this runs). The
        // request's agentID field is an untrusted advisory label — used only
        // for spoof DETECTION, never for authorization or attribution.
        let sourceIdentity: AgentIdentity?
        if case .agent(let identity) = authority {
            sourceIdentity = identity
            if let claimed = request.agentID, claimed != identity.agentID {
                audit.record(AuditEvent(
                    action: "bridge.identity-mismatch",
                    source: identity.name,
                    target: identity.agentID,
                    outcome: "spoof-attempt",
                    detail: "claimed:" + claimed
                ))
            }
            // Any request from the active run's orchestrator counts as a
            // reaction — the nudge epoch resets (escalation stands down).
            if let active = windowManager.runCenter.activeRun(),
               active.orchestratorAgentID == identity.agentID {
                windowManager.runCenter.orchestratorReacted()
            }
        } else {
            sourceIdentity = nil
        }

        guard let command = BridgeProtocol.Command(rawValue: request.cmd) else {
            return bridgeResponse(request, ok: false, error: .unknownCommand, message: "Unbekannter Befehl.", data: nil)
        }

        switch command {
        case .agent:
            // Board product path: agent → spawn (no MCP preflight).
            if !config.heavyRunsEnabled {
                return handleBoardRequest(request, authority: authority, command: .spawn)
            }
            guard didCreateWorkspace else { return workspaceStarting(request) }
            guard let providerID = cleanArg(request.args["provider"], max: 40),
                  let provider = Provider.resolve(id: providerID) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Provider fehlt oder ist unbekannt (verfügbar: codex, claude, gemini, grok, qwen, opencode, terminal).", data: nil)
            }
            let name = cleanArg(request.args["name"], max: 80)
            let task = cleanArg(request.args["task"], max: 12_000)
            let rawExpect = request.args["expect"]
            let expect = cleanArg(rawExpect, max: 2_000)
            // Over-long values are an error, never a silent drop (the CLI
            // would exit 0 claiming success with a discarded expectation).
            if rawExpect != nil, expect == nil {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Erwartetes Ergebnis zu lang (max. 2000 Zeichen).", data: nil)
            }
            // One matrix for every provider. Preflight = inject-ready only
            // (may lay an inbox row). Worker MCP is proven later by next_task.
            // Gemini still gets a second hard gate on the card (workspace lease).
            if task != nil, !ProviderDelivery.canCreateTaskPreflight(providerID: provider.id) {
                return bridgeResponse(
                    request,
                    ok: false,
                    error: .unavailable,
                    message: ProviderDelivery.refuseInboxMessage(providerLabel: provider.label, providerID: provider.id),
                    data: nil
                )
            }

            // Run context: explicit --run or auto-attach (the active run's
            // orchestrator identity). Enforces the run limits + the binary
            // depth rule + --expect obligation BEFORE anything is spawned.
            var runID: String?
            var taskRequired = true
            switch resolveRunSpawnContext(request, authority: authority, targetAgentID: nil) {
            case .refused(let response):
                return response
            case .context(let run, let required):
                runID = run.id
                taskRequired = required
            case .noRunContext:
                break
            }
            // Global spawn ceiling for AGENT callers (independent of runs,
            // so an uncontrolled loop is bounded even with no run; user
            // spawns stay omnipotent).
            if case .agent = authority {
                let agentSpawned = windowManager.agentRecords().filter { $0.depth > 0 }.count
                if agentSpawned >= AppDelegate.globalSpawnCeiling {
                    return bridgeResponse(request, ok: false, error: .conflict, message: "Globales Spawn-Limit erreicht (\(AppDelegate.globalSpawnCeiling) aktive Agent-Karten).", data: nil)
                }
            }
            let spawnDepth: Int
            if case .agent(let identity) = authority {
                spawnDepth = (windowManager.agentRecord(idOrName: identity.agentID)?.depth ?? 0) + 1
                // Numeric depth ceiling (server-computed; client claims are
                // ignored): the run's snapshot when in a run, else the global
                // hard max. Caps task-less spawn chains too.
                let depthCeiling = runID.flatMap { windowManager.runCenter.run(id: $0)?.limits.maxDepth }
                    ?? RunLimits.hardMax.maxDepth
                if spawnDepth > depthCeiling {
                    if let runID {
                        windowManager.runCenter.recordEvent(.limitHit, runID: runID, actor: authority.runActor, outcome: "refused", detail: "depth=\(spawnDepth)")
                    }
                    return bridgeResponse(request, ok: false, error: .conflict, message: "Delegations-Tiefe überschritten (\(spawnDepth) > \(depthCeiling)).", data: nil)
                }
            } else {
                spawnDepth = 0
            }

            // Dangerous first tasks still go through the app's confirmation
            // gate — token or not, the user stays in charge of risky input.
            // The expected-output field is gate-checked WITH the task: it is
            // typed into the terminal too (worker briefing).
            if let task, taskRequiresGate(task, expect: expect) {
                guard voice?.hasPendingConfirmation != true else {
                    return bridgeResponse(request, ok: false, error: .conflict, message: "Eine andere Sicherheitsabfrage wartet noch — es wurde nichts gesendet. Bitte kurz erneut versuchen.", data: nil)
                }
                guard let result = windowManager.spawnAgent(provider: provider, requestedName: name, sourceAgentID: sourceIdentity?.agentID, spawnDepth: spawnDepth) else {
                    return bridgeResponse(request, ok: false, error: .unavailable, message: "Worker konnte nicht gestartet werden.", data: nil)
                }
                voice?.dispatchBridgedTask(targetName: result.name, text: task, sourceName: sourceIdentity?.name, sourceAgentID: sourceIdentity?.agentID, expectedOutput: expect, runID: runID, required: taskRequired)
                return bridgeResponse(request, message: "\(result.name) gestartet — für die Aufgabe wurde eine Sicherheitsabfrage gestellt; sie entsteht erst bei Bestätigung.", data: agentLaunchData(result))
            }
            guard let result = windowManager.spawnAgent(provider: provider, requestedName: name, task: task, sourceAgentID: sourceIdentity?.agentID, expectedOutput: expect, spawnDepth: spawnDepth, runID: runID, required: taskRequired, actor: authority.runActor) else {
                // Prefer channel-honesty refuse when inject preflight is false;
                // otherwise a generic spawn failure (run membership, etc.).
                let message: String
                if task != nil, !ProviderDelivery.canCreateTaskPreflight(providerID: provider.id) {
                    message = ProviderDelivery.refuseInboxMessage(providerLabel: provider.label, providerID: provider.id)
                } else if task != nil {
                    message = "\(provider.label) konnte den Worker mit Aufgabe nicht starten (MCP-Kanal, Run-Zugehörigkeit oder Vorbereitung fehlgeschlagen)."
                } else {
                    message = "Worker konnte nicht gestartet werden."
                }
                return bridgeResponse(request, ok: false, error: .unavailable, message: message, data: nil)
            }
            let message = result.taskID != nil
                ? ProviderDelivery.spawnWithInboxMessage(agentName: result.name)
                : "\(result.name) gestartet."
            return bridgeResponse(request, message: message, data: agentLaunchData(result))

        case .task:
            // Board product path: task → assign (PTY envelope + board receipt).
            if !config.heavyRunsEnabled {
                return handleBoardRequest(request, authority: authority, command: .assign)
            }
            guard didCreateWorkspace else { return workspaceStarting(request) }
            guard let to = cleanArg(request.args["to"], max: 80),
                  let text = cleanArg(request.args["text"], max: 12_000) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Ziel (to) und Text fehlen.", data: nil)
            }
            guard let target = windowManager.agentRecord(idOrName: to) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Agent \(to) gefunden.", data: nil)
            }
            let rawExpect = request.args["expect"]
            let expect = cleanArg(rawExpect, max: 2_000)
            if rawExpect != nil, expect == nil {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Erwartetes Ergebnis zu lang (max. 2000 Zeichen).", data: nil)
            }
            // Run context + limits (explicit --run or orchestrator auto-attach).
            var runID: String?
            var taskRequired = true
            switch resolveRunSpawnContext(request, authority: authority, targetAgentID: target.id) {
            case .refused(let response):
                return response
            case .context(let run, let required):
                runID = run.id
                taskRequired = required
            case .noRunContext:
                break
            }
            if taskRequiresGate(text, expect: expect) {
                guard voice?.hasPendingConfirmation != true else {
                    return bridgeResponse(request, ok: false, error: .conflict, message: "Eine andere Sicherheitsabfrage wartet noch — es wurde nichts gesendet. Bitte kurz erneut versuchen.", data: nil)
                }
                voice?.dispatchBridgedTask(targetName: target.name, text: text, sourceName: sourceIdentity?.name, sourceAgentID: sourceIdentity?.agentID, expectedOutput: expect, runID: runID, required: taskRequired)
                return bridgeResponse(request, message: "Sicherheitsabfrage für Aufgabe an \(target.name) gestellt — die Aufgabe entsteht erst bei Bestätigung.", data: nil)
            }
            let delivery = windowManager.deliverTaskResult(
                toIDOrName: target.id,
                text: text,
                sourceName: sourceIdentity?.name,
                sourceAgentID: sourceIdentity?.agentID,
                expectedOutput: expect,
                runID: runID,
                required: taskRequired,
                actor: authority.runActor
            )
            guard let task = delivery.task else {
                let message: String
                switch delivery.failure {
                case .mcpUnavailable:
                    // Card-level channel failure — never inject_ready shortReason
                    // (Gemini preflight is inject-ready even when lease fails).
                    message = ProviderDelivery.assignChannelRefuseMessage(agentName: target.name, providerID: target.providerID)
                case .providerMissing:
                    message = "Aufgabe konnte nicht übergeben werden (\(target.name): CLI fehlt)."
                case .runIneligible:
                    message = "Aufgabe konnte dem Run nicht zugeordnet werden (Run pausiert, beendet oder Limits)."
                case .targetGone, .none:
                    message = "Aufgabe konnte nicht übergeben werden (Agent geschlossen)."
                }
                return bridgeResponse(request, ok: false, error: .unavailable, message: message, data: nil)
            }
            var data = taskData(task, fullText: false)
            data["deliveryProof"] = ProviderDelivery.deliveryProof(for: task)
            return bridgeResponse(request, message: ProviderDelivery.assignInboxMessage(agentName: target.name), data: data)

        case .agents:
            let records = windowManager.agentRecords()
            let rows: [[String: Any]] = records.map { record in
                var row: [String: Any] = [
                    "id": record.id,
                    "name": record.name,
                    "provider": record.providerID,
                    "state": record.state.rawValue,
                ]
                if let workspace = record.workspace { row["workspace"] = workspace }
                if let reason = record.failureReason { row["failureReason"] = reason }
                return row
            }
            return bridgeResponse(request, message: "\(records.count) Agenten offen.", data: rows)

        case .tasks:
            var tasks = windowManager.tasks()
            if let agentFilter = cleanArg(request.args["agent"], max: 80) {
                // An unknown filter must not silently turn into "all tasks" —
                // the orchestrator would read someone else's workload as its own.
                guard let record = windowManager.agentRecord(idOrName: agentFilter) else {
                    return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Agent \(agentFilter) gefunden.", data: nil)
                }
                tasks = tasks.filter { $0.targetAgentID == record.id || $0.targetName == record.name }
            }
            if let stateFilter = cleanArg(request.args["state"], max: 20) {
                guard let state = TaskActivityState(rawValue: stateFilter) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Unbekannter Status (assigned|acknowledged|done|blocked|failed|cancelled|interrupted).", data: nil)
                }
                tasks = tasks.filter { $0.state == state }
            }
            // Read ACL mirrors the write ACL: a worker sees only its own
            // tasks, the orchestrator sees the team, users see everything.
            tasks = tasks.filter { BridgeACL.mayRead($0, as: authority) }
            let rows = tasks.map { taskData($0, fullText: false) }
            return bridgeResponse(request, message: "\(tasks.count) Aufgaben.", data: rows)

        case .nextTask:
            if !config.heavyRunsEnabled {
                return bridgeResponse(
                    request,
                    ok: false,
                    error: .unavailable,
                    message: "Schwere Inbox ist geparkt. Worker: paintade result done|blocked|failed <assignmentId> \"…\".",
                    data: nil
                )
            }
            // Inbox pull is the delivery receipt: claim + acknowledge in one
            // step. Task payload stays private to this capability-scoped card.
            // Trail (audit + run-event) follows TaskClaimTrail only — never
            // freelanced from didClaim booleans.
            guard case .agent(let identity) = authority else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Die MCP-Inbox ist nur für einen PaintADE-Worker verfügbar.", data: nil)
            }
            guard let claim = windowManager.claimNextAssignedTask(forAgentID: identity.agentID) else {
                return bridgeResponse(request, message: "Keine offene Aufgabe in deiner MCP-Inbox.", data: ["task": NSNull()])
            }
            let task = claim.task
            if let effects = TaskClaimTrail.sideEffects(
                action: claim.action,
                task: task,
                agentID: identity.agentID,
                agentName: identity.name
            ) {
                if effects.shouldRecordAudit {
                    audit.record(AuditEvent(
                        action: effects.auditAction,
                        source: effects.agentName,
                        target: effects.taskID,
                        outcome: effects.auditOutcome,
                        detail: effects.auditDetail
                    ))
                }
                if effects.shouldRecordRunEvent, let runID = effects.runID {
                    // Kind is fixed by TaskClaimTrail (task-claimed); pin via raw.
                    precondition(effects.runEventKindRaw == RunEventKind.taskClaimed.rawValue)
                    windowManager.runCenter.recordEvent(
                        .taskClaimed,
                        runID: runID,
                        actor: authority.runActor,
                        taskID: effects.taskID,
                        agentID: effects.agentID,
                        outcome: effects.runEventOutcome,
                        detail: effects.auditDetail
                    )
                }
                // Mark only after emit succeeds so a crash before this leaves
                // mark nil and reentry can heal trail once.
                windowManager.markClaimTrailRecorded(taskID: effects.taskID)
            }
            let message = claim.action == .recordFirstPull
                ? "Aufgabe aus MCP-Inbox übernommen — bitte erledigen und mit report/block melden."
                : "Offene Aufgabe (bereits übernommen) — bitte erledigen und mit report/block melden."
            var data = taskData(task, fullText: true)
            data["deliveryProof"] = ProviderDelivery.proofWorkerClaimed
            data["claimTrail"] = claim.action == .recordFirstPull ? "recordFirstPull" : "none"
            return bridgeResponse(request, message: message, data: data)

        case .status:
            guard let reference = cleanArg(request.args["id"], max: 80) ?? cleanArg(request.args["ref"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "ID fehlt.", data: nil)
            }
            if let task = windowManager.task(id: reference) {
                // Foreign tasks answer "not found" — same shape as a truly
                // unknown id, so existence is not leaked across the ACL.
                guard BridgeACL.mayRead(task, as: authority) else {
                    return bridgeResponse(request, ok: false, error: .notFound, message: "Weder Aufgabe, Agent noch Research-Karte mit dieser ID gefunden.", data: nil)
                }
                var data = taskData(task, fullText: true)
                data["kind"] = "task"
                return bridgeResponse(request, message: "Aufgabe \(task.state.title).", data: data)
            }
            if let record = windowManager.agentRecord(idOrName: reference) {
                var data = agentRecordData(record)
                data["kind"] = "agent"
                return bridgeResponse(request, message: "\(record.name): \(record.state.title).", data: data)
            }
            if let browser = windowManager.researchCard(id: reference) {
                var data: [String: Any] = [
                    "kind": "research",
                    "id": browser.id,
                    "title": browser.pageTitle,
                    "url": browser.currentURL.absoluteString,
                    "releasedCount": browser.releasedCount,
                ]
                if let source = browser.sourceName { data["source"] = source }
                let state = browser.releasedCount > 0 ? "freigegeben (\(browser.releasedCount)×)" : "offen"
                return bridgeResponse(request, message: "Research-Karte: \(state).", data: data)
            }
            return bridgeResponse(request, ok: false, error: .notFound, message: "Weder Aufgabe, Agent noch Research-Karte mit dieser ID gefunden.", data: nil)

        case .ack:
            if !config.heavyRunsEnabled {
                return bridgeResponse(
                    request,
                    ok: false,
                    error: .unavailable,
                    message: "Schwere Ack ist geparkt. Nutze paintade result … <assignmentId> …",
                    data: nil
                )
            }
            // Optional alias after a real pull only. Never create
            // acknowledged-without-claim zombies (user/orch intervention
            // uses report/block/cancel, not bare ack on unclaimed rows).
            guard let id = cleanArg(request.args["id"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Task-ID fehlt.", data: nil)
            }
            guard let existing = windowManager.task(id: id) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Keine Aufgabe mit dieser ID.", data: nil)
            }
            guard mayReportOn(existing, as: authority) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Ziel-Agent oder der Orchestrator darf diese Aufgabe bestätigen.", data: nil)
            }
            guard TaskClaimPolicy.mayOptionalAck(existing, as: authority) else {
                return bridgeResponse(request, ok: false, error: .conflict, message: TaskClaimPolicy.optionalAckConflictMessage(as: authority), data: nil)
            }
            if existing.state == .acknowledged {
                return bridgeResponse(request, message: TaskClaimPolicy.optionalAckAlreadyMessage(as: authority), data: taskData(existing, fullText: false))
            }
            guard let task = windowManager.acknowledgeTask(id: existing.id, actorName: authority.auditName) else {
                return taskTransitionFailure(request, id: existing.id)
            }
            return bridgeResponse(request, message: "Aufgabe bestätigt.", data: taskData(task, fullText: false))

        case .report:
            if !config.heavyRunsEnabled {
                return bridgeResponse(
                    request,
                    ok: false,
                    error: .unavailable,
                    message: "Schwere report ist geparkt. Nutze paintade result done|blocked|failed <assignmentId> \"…\".",
                    data: nil
                )
            }
            guard let id = cleanArg(request.args["id"], max: 80),
                  let outcomeRaw = cleanArg(request.args["outcome"], max: 10) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Task-ID und Ergebnis (done|failed) fehlen.", data: nil)
            }
            guard let outcome = TaskActivityState(rawValue: outcomeRaw), outcome == .done || outcome == .failed else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Ergebnis muss done oder failed sein.", data: nil)
            }
            guard let existing = windowManager.task(id: id) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Keine Aufgabe mit dieser ID.", data: nil)
            }
            guard mayReportOn(existing, as: authority) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Ziel-Agent oder der Orchestrator darf diese Aufgabe melden.", data: nil)
            }
            guard mayAdvanceClaimedTask(existing, as: authority) else {
                return bridgeResponse(request, ok: false, error: .conflict, message: TaskClaimPolicy.advanceConflictMessage(as: authority), data: nil)
            }
            // Over-long values are an error, never a silent drop: a failed
            // report that loses its reason would read as success.
            let rawResult = request.args["result"]
            let result = cleanArg(rawResult, max: 12_000)
            if rawResult != nil, result == nil {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Ergebnis zu lang (max. 12000 Zeichen).", data: nil)
            }
            let rawNext = request.args["next"]
            let next = cleanArg(rawNext, max: 2_000)
            if rawNext != nil, next == nil {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Next-Step zu lang (max. 2000 Zeichen).", data: nil)
            }
            if outcome == .done, result == nil {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Ein Done-Bericht braucht ein Ergebnis (result) — Erfolg wird nicht erfunden.", data: nil)
            }
            guard let task = windowManager.reportTask(id: existing.id, outcome: outcome, result: result, nextStep: next, actorName: authority.auditName, actor: authority.runActor, resultOrigin: TaskResultOrigin.reported(by: authority, on: existing, outcome: outcome)) else {
                return taskTransitionFailure(request, id: existing.id)
            }
            return bridgeResponse(request, message: outcome == .done ? "Aufgabe erledigt." : "Aufgabe als fehlgeschlagen gemeldet.", data: taskData(task, fullText: false))

        case .block:
            if !config.heavyRunsEnabled {
                return bridgeResponse(
                    request,
                    ok: false,
                    error: .unavailable,
                    message: "Schwere block ist geparkt. Nutze paintade result blocked <assignmentId> \"…\".",
                    data: nil
                )
            }
            guard let id = cleanArg(request.args["id"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Task-ID fehlt.", data: nil)
            }
            guard let existing = windowManager.task(id: id) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Keine Aufgabe mit dieser ID.", data: nil)
            }
            guard mayReportOn(existing, as: authority) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Ziel-Agent oder der Orchestrator darf diese Aufgabe blockieren.", data: nil)
            }
            guard mayAdvanceClaimedTask(existing, as: authority) else {
                return bridgeResponse(request, ok: false, error: .conflict, message: TaskClaimPolicy.advanceConflictMessage(as: authority), data: nil)
            }
            let rawReason = request.args["reason"]
            let reason = cleanArg(rawReason, max: 12_000)
            guard let reason else {
                let message = rawReason != nil ? "Grund zu lang (max. 12000 Zeichen)." : "Grund fehlt."
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: message, data: nil)
            }
            guard let task = windowManager.blockTask(id: existing.id, reason: reason, nextStep: cleanArg(request.args["next"], max: 2_000), actorName: authority.auditName, actor: authority.runActor, resultOrigin: TaskResultOrigin.reported(by: authority, on: existing, outcome: .blocked)) else {
                return taskTransitionFailure(request, id: existing.id)
            }
            return bridgeResponse(request, message: "Aufgabe als blockiert gemeldet.", data: taskData(task, fullText: false))

        case .retry:
            if !config.heavyRunsEnabled {
                return bridgeResponse(
                    request,
                    ok: false,
                    error: .unavailable,
                    message: "Schwere retry ist geparkt. Nutze paintade assign erneut oder board.",
                    data: nil
                )
            }
            guard let id = cleanArg(request.args["id"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Task-ID fehlt.", data: nil)
            }
            if let existing = windowManager.task(id: id), !mayReportOn(existing, as: authority) {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Ziel-Agent oder der Orchestrator darf diese Aufgabe erneut senden.", data: nil)
            }
            // Retry budgets bind AGENT callers (LLM-driven loops); the user
            // keeps manual control but every retry stays audited.
            if case .agent = authority,
               let existing = windowManager.task(id: id),
               let runID = existing.runID,
               let run = windowManager.runCenter.run(id: runID) {
                if existing.retryCount >= run.limits.maxRetriesPerTask {
                    windowManager.runCenter.recordEvent(.retriesExhausted, runID: runID, actor: authority.runActor, taskID: existing.id, outcome: "refused", detail: "perTask=\(existing.retryCount)")
                    return bridgeResponse(request, ok: false, error: .conflict, message: "Retry-Limit pro Aufgabe erreicht (\(existing.retryCount)/\(run.limits.maxRetriesPerTask)).", data: nil)
                }
                let totalRetries = windowManager.runCenter.events(runID: runID, since: 0, limit: 200, kinds: [.taskRetry]).count
                if totalRetries >= run.limits.maxTotalRetries {
                    windowManager.runCenter.recordEvent(.retriesExhausted, runID: runID, actor: authority.runActor, taskID: existing.id, outcome: "refused", detail: "total=\(totalRetries)")
                    return bridgeResponse(request, ok: false, error: .conflict, message: "Gesamt-Retry-Limit des Runs erreicht (\(totalRetries)/\(run.limits.maxTotalRetries)).", data: nil)
                }
            }
            guard let task = windowManager.retryTask(id: id, actorName: authority.auditName, actor: authority.runActor) else {
                if windowManager.task(id: id) == nil {
                    return bridgeResponse(request, ok: false, error: .notFound, message: "Keine Aufgabe mit dieser ID.", data: nil)
                }
                // Distinguish MCP-channel loss from a pure transition refusal so
                // the orchestrator can fix the workspace instead of retrying forever.
                // Only report MCP when the target card is still open but its
                // delivery channel is gone — a closed card is a different error.
                if let existing = windowManager.task(id: id),
                   windowManager.agentRecord(idOrName: existing.targetAgentID ?? existing.targetName) != nil,
                   !windowManager.agentCanReceiveMCPTask(idOrName: existing.targetAgentID ?? existing.targetName) {
                    let providerID = windowManager.agentRecord(idOrName: existing.targetAgentID ?? existing.targetName)?.providerID ?? "unknown"
                    return bridgeResponse(request, ok: false, error: .unavailable, message: ProviderDelivery.retryChannelRefuseMessage(agentName: existing.targetName, providerID: providerID), data: nil)
                }
                return bridgeResponse(request, ok: false, error: .conflict, message: "Aufgabe kann nicht erneut gesendet werden (falscher Status, Agent geschlossen oder CLI fehlt).", data: nil)
            }
            var retryData = taskData(task, fullText: false)
            retryData["deliveryProof"] = ProviderDelivery.proofInboxPendingPull
            return bridgeResponse(request, message: ProviderDelivery.assignInboxMessage(agentName: task.targetName) + " (Retry \(task.retryCount)).", data: retryData)

        case .cancel:
            if !config.heavyRunsEnabled {
                return bridgeResponse(
                    request,
                    ok: false,
                    error: .unavailable,
                    message: "Schwere cancel ist geparkt. Nutze paintade assign <name> --cancel.",
                    data: nil
                )
            }
            guard let id = cleanArg(request.args["id"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Task-ID fehlt.", data: nil)
            }
            if let existing = windowManager.task(id: id), !mayReportOn(existing, as: authority) {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Ziel-Agent oder der Orchestrator darf diese Aufgabe abbrechen.", data: nil)
            }
            // G4: run-task drops must carry an honest reason — enforced at
            // the verb, re-verified by the completion gate.
            let reason = cleanArg(request.args["reason"], max: 2000)
            if let existing = windowManager.task(id: id), existing.runID != nil, reason == nil {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Run-Aufgaben brauchen einen Abbruchgrund.", data: nil)
            }
            guard let task = windowManager.cancelTask(id: id, actorName: authority.auditName, actor: authority.runActor, reason: reason) else {
                return taskTransitionFailure(request, id: id)
            }
            return bridgeResponse(request, message: "Aufgabe abgebrochen.", data: taskData(task, fullText: false))

        case .preview:
            return handlePreviewRequest(request, authority: authority)

        case .browser:
            guard didCreateWorkspace else { return workspaceStarting(request) }
            guard let taskReference = cleanArg(request.args["task_id"], max: 80),
                  let task = windowManager.task(id: taskReference) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Browser-Karten aus Agenten brauchen eine gültige Task-ID.", data: nil)
            }
            guard BridgeACL.mayRead(task, as: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Keine lesbare Aufgabe mit dieser ID.", data: nil)
            }
            let target: URL
            if let rawURL = cleanArg(request.args["url"], max: 12_000) {
                guard let parsed = URL(string: rawURL),
                      let scheme = parsed.scheme?.lowercased(),
                      scheme == "https" || scheme == "http" else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Nur http/https-Adressen sind erlaubt.", data: nil)
                }
                target = parsed
            } else {
                target = URL(string: "https://www.google.com")!
            }
            guard let researchID = windowManager.openBrowser(
                url: target,
                sourceName: sourceIdentity?.name,
                taskID: task.id,
                runID: task.runID
            ) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Browser-Karte konnte nicht geöffnet werden.", data: nil)
            }
            return bridgeResponse(request, message: "Research-Karte geöffnet.", data: ["researchID": researchID, "url": target.absoluteString])

        case .focus:
            guard didCreateWorkspace else { return workspaceStarting(request) }
            guard let reference = cleanArg(request.args["name"], max: 80) ?? cleanArg(request.args["id"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Name oder ID fehlt.", data: nil)
            }
            // ID-first resolution happens inside focus via the registry.
            let resolved = windowManager.agentRecord(idOrName: reference)?.name ?? reference
            guard windowManager.focus(name: resolved) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Agent \(reference) gefunden.", data: nil)
            }
            return bridgeResponse(request, message: "\(resolved) ist groß im Fokus; Agenten stehen rechts als Zeilen, Browserkarten darunter.", data: nil)

        case .spawn, .assign, .result, .collect, .board:
            return handleBoardRequest(request, authority: authority, command: command)

        case .peerSpawn, .peerSend, .peerInbox, .peerGet, .peerComplete,
             .memoryWrite, .memoryRead, .memorySearch:
            return handlePeerRequest(request, authority: authority, command: command)

        case .run:
            if !config.heavyRunsEnabled {
                return bridgeResponse(
                    request,
                    ok: false,
                    error: .unavailable,
                    message: "Schwere Runs sind geparkt (heavyRunsEnabled=false). Nutze paintade spawn/assign/collect/board.",
                    data: nil
                )
            }
            return handleRunRequest(request, authority: authority)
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
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Provider fehlt oder ist unbekannt.", data: nil)
                }
                if case .agent(let identity) = authority {
                    let spawned = windowManager.agentRecords().filter { $0.depth > 0 }.count
                    guard spawned < AppDelegate.globalSpawnCeiling else {
                        return bridgeResponse(request, ok: false, error: .conflict, message: "Globales Spawn-Limit erreicht.", data: nil)
                    }
                    let depth = (windowManager.agentRecord(idOrName: identity.agentID)?.depth ?? 0) + 1
                    guard depth <= RunLimits.hardMax.maxDepth else {
                        return bridgeResponse(request, ok: false, error: .conflict, message: "Peer-Spawn-Tiefe überschritten.", data: nil)
                    }
                }
                let result = windowManager.spawnAgent(
                    provider: provider,
                    requestedName: cleanArg(request.args["name"], max: 80),
                    task: nil,
                    sourceAgentID: authority.agentID,
                    spawnDepth: authority.agentDepth(windowManager: windowManager),
                    actor: authority.runActor
                )
                guard let result else {
                    return bridgeResponse(request, ok: false, error: .unavailable, message: "Agent konnte nicht gestartet werden.", data: nil)
                }
                var data = agentLaunchData(result)
                if let task = cleanArg(request.args["task"], max: PeerMessaging.maxMessageLength) {
                    do {
                        let message = try windowManager.sendPeerMessage(
                            toIDOrName: result.agentID,
                            body: task,
                            conversationID: cleanArg(request.args["conversation_id"], max: PeerMessaging.maxConversationIDLength),
                            replyToID: nil,
                            authority: authority
                        )
                        data["message"] = PeerMessaging.messageData(message)
                    } catch let error as PeerMessagingError {
                        data["initialMessageError"] = String(describing: error)
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: error == .notFound ? .notFound : .unavailable,
                            message: "\(result.name) wurde gestartet, aber die initiale Peer-Nachricht konnte nicht gespeichert werden.",
                            data: data
                        )
                    } catch {
                        data["initialMessageError"] = error.localizedDescription
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .unavailable,
                            message: "\(result.name) wurde gestartet, aber die initiale Peer-Nachricht konnte nicht gespeichert werden.",
                            data: data
                        )
                    }
                }
                return bridgeResponse(request, message: "\(result.name) gestartet — Peer-Nachrichten sind bereit.", data: data)

            case .peerSend:
                guard let target = cleanArg(request.args["to"], max: 80)
                        ?? cleanArg(request.args["target"], max: 80),
                      let text = cleanArg(request.args["text"], max: PeerMessaging.maxMessageLength) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Ziel und Nachricht fehlen.", data: nil)
                }
                let message = try windowManager.sendPeerMessage(
                    toIDOrName: target,
                    body: text,
                    conversationID: cleanArg(request.args["conversation_id"], max: PeerMessaging.maxConversationIDLength),
                    replyToID: cleanArg(request.args["reply_to"], max: 160),
                    authority: authority
                )
                return bridgeResponse(request, message: "Nachricht \(message.id) gespeichert.", data: PeerMessaging.messageData(message))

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
                    message: messages.isEmpty ? "Posteingang ist leer." : "\(messages.count) Peer-Nachricht(en).",
                    data: messages.map { PeerMessaging.messageData($0) }
                )

            case .peerGet:
                guard let id = cleanArg(request.args["id"], max: 160) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "message_id fehlt.", data: nil)
                }
                let message = try windowManager.peerMessage(id: id, for: authority)
                return bridgeResponse(request, message: nil, data: PeerMessaging.messageData(message))

            case .peerComplete:
                guard let id = cleanArg(request.args["id"], max: 160),
                      let statusRaw = cleanArg(request.args["status"], max: 20),
                      let status = PeerMessageStatus(rawValue: statusRaw) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "message_id und status fehlen.", data: nil)
                }
                let message = try windowManager.completePeerMessage(
                    id: id,
                    status: status,
                    error: cleanArg(request.args["error"], max: 2_000),
                    authority: authority
                )
                return bridgeResponse(request, message: "Nachricht \(status.rawValue).", data: PeerMessaging.messageData(message))

            case .memoryWrite:
                guard let scopeRaw = cleanArg(request.args["scope"], max: 20),
                      let scope = PeerMemoryScope(rawValue: scopeRaw),
                      let key = cleanArg(request.args["key"], max: PeerMessaging.maxKeyLength),
                      let value = cleanArg(request.args["value"], max: PeerMessaging.maxMemoryValueLength) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "scope, key und value sind erforderlich.", data: nil)
                }
                let entry = try windowManager.writePeerMemory(
                    scope: scope,
                    scopeID: cleanArg(request.args["scope_id"] ?? request.args["conversation_id"], max: 160),
                    key: key,
                    value: value,
                    authority: authority
                )
                return bridgeResponse(request, message: "Memory gespeichert.", data: PeerMessaging.memoryData(entry))

            case .memoryRead, .memorySearch:
                let scope = cleanArg(request.args["scope"], max: 20).flatMap(PeerMemoryScope.init(rawValue:))
                let entries = try windowManager.readPeerMemory(
                    scope: scope,
                    scopeID: cleanArg(request.args["scope_id"] ?? request.args["conversation_id"], max: 160),
                    key: cleanArg(request.args["key"], max: PeerMessaging.maxKeyLength),
                    query: command == .memorySearch ? cleanArg(request.args["query"], max: 2_000) : nil,
                    limit: max(1, min(Int(request.args["limit"] ?? "50") ?? 50, 200)),
                    authority: authority
                )
                return bridgeResponse(request, message: nil, data: entries.map { PeerMessaging.memoryData($0) })

            default:
                return bridgeResponse(request, ok: false, error: .unknownCommand, message: "Unbekannter Peer-Befehl.", data: nil)
            }
        } catch let error as PeerMessagingError {
            switch error {
            case .unauthorized:
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Keine Berechtigung.", data: nil)
            case .invalidArgs(let message):
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: message, data: nil)
            case .notFound:
                return bridgeResponse(request, ok: false, error: .notFound, message: "Agent oder Nachricht nicht gefunden.", data: nil)
            case .conflict(let message):
                return bridgeResponse(request, ok: false, error: .conflict, message: message, data: nil)
            case .persistence:
                return bridgeResponse(request, ok: false, error: .unavailable, message: "Peer-Zustand konnte nicht gespeichert werden.", data: nil)
            }
        } catch {
            return bridgeResponse(request, ok: false, error: .unavailable, message: error.localizedDescription, data: nil)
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
                    return bridgeResponse(request, ok: false, error: .unauthorized, message: BoardError.unauthorized.germanMessage, data: nil)
                }
                // Global spawn ceiling for agent-initiated board spawns (design B4).
                if case .agent = authority {
                    let agentSpawned = windowManager.agentRecords().filter { $0.depth > 0 }.count
                    if agentSpawned >= AppDelegate.globalSpawnCeiling {
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .conflict,
                            message: "Globales Spawn-Limit erreicht (\(AppDelegate.globalSpawnCeiling) aktive Agent-Karten).",
                            data: nil
                        )
                    }
                }
                guard let providerID = cleanArg(request.args["provider"], max: 40),
                      let provider = Provider.resolve(id: providerID),
                      BoardProviders.isBoardCapable(provider.id) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Provider fehlt oder nicht board-fähig (claude, codex, gemini, opencode, qwen, grok).", data: nil)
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
                            message: "\(launched.name) gestartet (idle). Gefährliche Aufgabe — Lead braucht App-YOLO oder User-Assign.",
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
                            message: "\(launched.name) gestartet — eine andere Sicherheitsabfrage wartet noch; Aufgabe nicht gesendet.",
                            data: [
                                "name": launched.name,
                                "agentID": launched.agentID,
                                "providerID": provider.id,
                                "state": "idle",
                            ]
                        )
                    }
                    voice?.dispatchBridgedBoardAssign(targetName: launched.name, text: task)
                    return bridgeResponse(
                        request,
                        message: "\(launched.name) gestartet — Sicherheitsabfrage für die Aufgabe gestellt; sie entsteht erst bei Bestätigung.",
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
                return bridgeResponse(request, message: "\(launched.name) gestartet.", data: data)

            case .assign:
                guard mayBoardLead(authority) else {
                    return bridgeResponse(request, ok: false, error: .unauthorized, message: BoardError.unauthorized.germanMessage, data: nil)
                }
                guard let target = cleanArg(request.args["to"], max: 80)
                        ?? cleanArg(request.args["name"], max: 80) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Ziel (to/name) fehlt.", data: nil)
                }
                if request.args["cancel"] == "1" || request.args["cancel"] == "true" {
                    try windowManager.cancelBoardAssignment(nameOrID: target, authority: authority)
                    let agentID = windowManager.boardCenter.resolveAgentID(nameOrID: target) ?? target
                    let worker = windowManager.boardCenter.worker(agentID: agentID)
                    return bridgeResponse(
                        request,
                        message: "Board-Aufgabe abgebrochen — Worker ist idle.",
                        data: [
                            "name": worker?.name ?? target,
                            "agentID": worker?.agentID ?? agentID,
                            "state": "idle",
                        ] as [String: Any]
                    )
                }
                guard let text = cleanArg(request.args["text"], max: 12_000) ?? cleanArg(request.args["task"], max: 12_000) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Aufgabentext fehlt.", data: nil)
                }
                windowManager.maybeDeliverBoardLeadWake(for: authority)
                // SafetyGate parity (design B1): no deliver/commit until confirm or YOLO.
                if taskRequiresGate(text) {
                    if case .agent = authority {
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .conflict,
                            message: "Gefährliche Aufgabe — Lead braucht App-YOLO oder User-Assign.",
                            data: nil
                        )
                    }
                    guard voice?.hasPendingConfirmation != true else {
                        return bridgeResponse(
                            request,
                            ok: false,
                            error: .conflict,
                            message: "Eine andere Sicherheitsabfrage wartet noch — es wurde nichts gesendet. Bitte kurz erneut versuchen.",
                            data: nil
                        )
                    }
                    voice?.dispatchBridgedBoardAssign(targetName: target, text: text)
                    return bridgeResponse(
                        request,
                        message: "Sicherheitsabfrage für Aufgabe an \(target) gestellt — die Aufgabe entsteht erst bei Bestätigung.",
                        data: nil
                    )
                }
                let outcome = try windowManager.assignBoardTask(
                    toNameOrID: target,
                    text: text,
                    assignedBy: authority.auditName,
                    authority: authority
                )
                var message = "Aufgabe an \(outcome.name) gesendet (\(outcome.channel))."
                if outcome.unreadResultWarning {
                    message += " Hinweis: vorheriges Ergebnis war ungelesen — collect empfohlen."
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
                    return bridgeResponse(request, ok: false, error: .conflict, message: BoardError.conflictAssignment.germanMessage, data: nil)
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
                    message: "Ergebnis gemeldet (\(status.rawValue)).",
                    data: BoardFormatting.workerDataDict(updated)
                )

            case .collect:
                guard mayBoardLead(authority) || {
                    if case .agent = authority { return true }
                    return false
                }() else {
                    return bridgeResponse(request, ok: false, error: .unauthorized, message: BoardError.unauthorized.germanMessage, data: nil)
                }
                guard let target = cleanArg(request.args["name"], max: 80) ?? cleanArg(request.args["to"], max: 80) else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Name fehlt.", data: nil)
                }
                // Workers may only collect own row
                if case .agent(let id) = authority, !id.isOrchestrator {
                    guard let own = windowManager.boardCenter.resolveAgentID(nameOrID: target),
                          own == id.agentID else {
                        return bridgeResponse(request, ok: false, error: .unauthorized, message: BoardError.unauthorized.germanMessage, data: nil)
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
                return bridgeResponse(request, ok: false, error: .unknownCommand, message: "Unbekannter Board-Befehl.", data: nil)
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
            return bridgeResponse(request, ok: false, error: code, message: error.germanMessage, data: nil)
        } catch {
            return bridgeResponse(request, ok: false, error: .unavailable, message: error.localizedDescription, data: nil)
        }
    }

    private func mayBoardLead(_ authority: CallerAuthority) -> Bool {
        switch authority {
        case .user: return true
        case .agent(let id): return id.isOrchestrator
        case .none: return false
        }
    }

    // MARK: Run bridge

    /// Global ceiling on concurrently open agent-spawned cards — bounds
    /// uncontrolled loops even with no run. User (UI) spawns are exempt.
    static let globalSpawnCeiling = 12

    private enum RunSpawnContextResult {
        case noRunContext
        case context(run: Run, required: Bool)
        case refused(BridgeProtocol.Response)
    }

    /// Determines run membership + enforces the run limits for a delegation
    /// BEFORE any spawn/delivery: explicit --run or orchestrator auto-attach,
    /// paused refusal, binary depth (only the orchestrator delegates inside
    /// a run), task/parallel/worker caps, --expect obligation, --after
    /// dependency check, --optional flag. Every refusal leaves exactly one
    /// content-free limit-hit event.
    private func resolveRunSpawnContext(_ request: BridgeProtocol.Request, authority: CallerAuthority, targetAgentID: String?) -> RunSpawnContextResult {
        let runCenter = windowManager.runCenter!
        var run: Run?
        if let explicit = cleanArg(request.args["run"], max: 80) {
            guard let resolved = runCenter.resolveRun(idOrPrefix: explicit) else {
                return .refused(bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run mit dieser ID.", data: nil))
            }
            guard RunACL.mayControlRun(authority, run: resolved) else {
                return .refused(bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Orchestrator dieses Runs delegiert darin.", data: nil))
            }
            run = resolved
        } else if case .agent(let identity) = authority,
                  let active = runCenter.activeRun(),
                  active.orchestratorAgentID == identity.agentID {
            // Auto-attach closes the out-of-run bypass: the orchestrator's
            // bare `paintade agent` joins the run whether or not --run given.
            run = active
        }
        guard let run else { return .noRunContext }
        guard run.status.isActive else {
            return .refused(bridgeResponse(request, ok: false, error: .conflict, message: "Run ist nicht aktiv (\(run.status.title)) — keine neuen Aufgaben.", data: nil))
        }
        // Paused AND suspended refuse new work (resume is user-driven; a
        // suspended run's PTYs are dead). Worker reports reach existing
        // tasks through the task verbs, not here.
        if run.status == .paused || run.status == .suspended {
            return .refused(bridgeResponse(request, ok: false, error: .conflict, message: "Run \(run.status.title) — keine neuen Aufgaben (Worker-Reports laufen weiter).", data: nil))
        }
        // Binary in-run depth: only the run's orchestrator creates run tasks.
        if case .agent(let identity) = authority, identity.agentID != run.orchestratorAgentID {
            runCenter.recordEvent(.limitHit, runID: run.id, actor: authority.runActor, outcome: "refused", detail: "depth")
            return .refused(bridgeResponse(request, ok: false, error: .conflict, message: "Nur der Orchestrator delegiert innerhalb eines Runs.", data: nil))
        }
        let tasks = runCenter.runTasks(run.id)
        if tasks.count >= run.limits.maxTasks {
            runCenter.recordEvent(.limitHit, runID: run.id, actor: authority.runActor, outcome: "refused", detail: "maxTasks=\(tasks.count)")
            return .refused(bridgeResponse(request, ok: false, error: .conflict, message: "Run umfasst bereits \(tasks.count) Aufgaben (Limit \(run.limits.maxTasks)).", data: nil))
        }
        let inFlight = tasks.filter { $0.state == .assigned || $0.state == .acknowledged || $0.state == .blocked }.count
        if inFlight >= run.limits.maxParallel {
            runCenter.recordEvent(.limitHit, runID: run.id, actor: authority.runActor, outcome: "refused", detail: "maxParallel=\(inFlight)")
            return .refused(bridgeResponse(request, ok: false, error: .conflict, message: "Parallel-Limit erreicht (\(inFlight)/\(run.limits.maxParallel)).", data: nil))
        }
        let workers = Set(tasks.compactMap { task -> String? in
            guard let agentID = task.targetAgentID, agentID != run.orchestratorAgentID else { return nil }
            return agentID
        })
        let isNewWorker = targetAgentID.map { $0 != run.orchestratorAgentID && !workers.contains($0) } ?? true
        if isNewWorker, workers.count >= run.limits.maxWorkers {
            runCenter.recordEvent(.limitHit, runID: run.id, actor: authority.runActor, outcome: "refused", detail: "maxWorkers=\(workers.count)")
            return .refused(bridgeResponse(request, ok: false, error: .conflict, message: "Worker-Limit erreicht (\(workers.count)/\(run.limits.maxWorkers)).", data: nil))
        }
        // --expect is mandatory for delegations inside a run.
        if cleanArg(request.args["expect"], max: 2_000) == nil {
            return .refused(bridgeResponse(request, ok: false, error: .invalidArgs, message: "Innerhalb eines Runs ist --expect Pflicht.", data: nil))
        }
        // --after: every referenced task must exist in this run and be done.
        if let afterRaw = cleanArg(request.args["after"], max: 400) {
            let ids = afterRaw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var offending: [String] = []
            for dependencyID in ids {
                guard let dependency = windowManager.task(id: dependencyID), dependency.runID == run.id, dependency.state == .done else {
                    offending.append(dependencyID)
                    continue
                }
            }
            if !offending.isEmpty {
                return .refused(bridgeResponse(request, ok: false, error: .conflict, message: "Abhängigkeiten nicht erledigt: \(offending.map { BridgeProtocol.auditShape($0) }.joined(separator: ", "))", data: nil))
            }
        }
        let required = request.args["optional"] != "1"
        return .context(run: run, required: required)
    }

    /// Resolves the run a verb addresses: explicit id/prefix, else the
    /// caller's own run (orchestrator: the active run; worker: the run it
    /// holds tasks in; user: active run, newest otherwise).
    private func resolveRunArg(_ request: BridgeProtocol.Request, authority: CallerAuthority) -> Run? {
        let runCenter = windowManager.runCenter!
        if let reference = cleanArg(request.args["run"], max: 80) {
            return runCenter.resolveRun(idOrPrefix: reference)
        }
        if case .agent(let identity) = authority {
            if let active = runCenter.activeRun(), active.orchestratorAgentID == identity.agentID {
                return active
            }
            return runCenter.runs.first { run in
                run.status.isActive && runCenter.runTasks(run.id).contains { $0.targetAgentID == identity.agentID }
            }
        }
        return runCenter.activeRun() ?? runCenter.runs.last
    }

    private func runReadable(_ run: Run, authority: CallerAuthority) -> Bool {
        var memberAgentIDs = Set<String>()
        if case .agent(let identity) = authority {
            let own = windowManager.runCenter.runTasks(run.id).contains { $0.targetAgentID == identity.agentID }
            if own { memberAgentIDs.insert(identity.agentID) }
        }
        return RunACL.mayReadRun(authority, run: run, workerTaskAgentIDs: memberAgentIDs)
    }

    private func executeRunStart(goal: String) -> Run? {
        let security = RunSecuritySnapshot(
            confirmMode: config.confirmMode,
            agentPermissionMode: windowManager.currentAgentPermissionMode.rawValue,
            capturedAt: Date()
        )
        guard let run = windowManager.startRun(goal: goal, security: security) else { return nil }
        windowManager.speech.respond("Run \(run.displayLabel) gestartet.")
        return run
    }

    private func handleRunRequest(_ request: BridgeProtocol.Request, authority: CallerAuthority) -> BridgeProtocol.Response {
        guard didCreateWorkspace else { return workspaceStarting(request) }
        let runCenter = windowManager.runCenter!
        let verb = cleanArg(request.args["verb"], max: 40) ?? ""

        switch verb {
        case "start":
            guard RunACL.mayStartPauseResume(authority) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Benutzer darf Runs starten.", data: nil)
            }
            guard let goal = cleanArg(request.args["goal"], max: RunCenter.maxGoalLength) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Ziel fehlt oder ist zu lang (max. 4000 Zeichen).", data: nil)
            }
            guard runCenter.activeRun() == nil else {
                return bridgeResponse(request, ok: false, error: .conflict, message: "Es läuft bereits ein Run.", data: nil)
            }
            // `WindowManager.startRun` elects a usable live provider when
            // no role has been selected yet.  Duplicating an "already an
            // orchestrator" guard here made that product path unreachable
            // for the bridge/voice/command-bar flow and forced a manual UI
            // toggle before every first mission.
            // A dangerous goal goes through the SAME single confirmation slot
            // as tasks — the run only exists after the user confirms.
            if taskRequiresGate(goal) {
                guard voice?.hasPendingConfirmation != true else {
                    return bridgeResponse(request, ok: false, error: .conflict, message: "Eine andere Sicherheitsabfrage wartet noch — es wurde nichts gestartet.", data: nil)
                }
                voice?.confirmRunStart(goal: goal, feedback: windowManager.speech)
                return bridgeResponse(request, message: "Sicherheitsabfrage für den Run-Start gestellt — ohne Bestätigung entsteht kein Run.", data: ["status": "pending-confirmation"])
            }
            guard let run = executeRunStart(goal: goal) else {
                return bridgeResponse(request, ok: false, error: .unavailable, message: "Run konnte nicht gestartet werden (kein Orchestrator).", data: nil)
            }
            return bridgeResponse(request, message: "Run \(run.displayLabel) gestartet (planning).", data: runData(run))

        case "list":
            let rows = runCenter.runs.filter { run in
                switch authority {
                case .user: return true
                case .agent(let identity):
                    return identity.agentID == run.orchestratorAgentID ||
                        runCenter.runTasks(run.id).contains { $0.targetAgentID == identity.agentID }
                case .none: return false
                }
            }.map { runListRow($0) }
            return bridgeResponse(request, message: "\(rows.count) Runs.", data: rows)

        case "status":
            guard let run = resolveRunArg(request, authority: authority), runReadable(run, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden — Run-ID angeben.", data: nil)
            }
            runCenter.recomputeDerivedStatus(runID: run.id)
            let fresh = runCenter.run(id: run.id) ?? run
            // A compact terminal wake-up is delivered only when the elected
            // lead authenticates and actually reads its run through MCP.
            // User or worker status calls remain read-only and cannot forge
            // this receipt.
            if case .agent(let identity) = authority,
               identity.agentID == fresh.orchestratorAgentID {
                windowManager.settleRunWakeup(runID: fresh.id, agentID: identity.agentID)
                // The lead has just authenticated and read its own live run
                // state via the dedicated MCP tool. This is the analogous
                // readiness proof to a worker's successful `next_task`;
                // generic bridge calls never promote launch readiness.
                windowManager.markAgentReadyFromMCP(agentID: identity.agentID)
            }
            return bridgeResponse(request, message: "Run \(fresh.displayLabel): \(fresh.status.title).", data: runData(fresh))

        case "events":
            guard let run = resolveRunArg(request, authority: authority), runReadable(run, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            let since: Int64
            if request.args["new"] == "1" {
                since = run.lastNotifiedSeq
            } else if let sinceArg = request.args["since"] {
                guard let parsed = Int64(sinceArg), parsed >= 0 else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "since muss eine Zahl ≥ 0 sein.", data: nil)
                }
                since = parsed
            } else {
                since = 0
            }
            var limit = 200
            if let limitArg = request.args["limit"] {
                guard let parsed = Int(limitArg), parsed >= 1, parsed <= 200 else {
                    return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Limit muss zwischen 1 und 200 liegen.", data: nil)
                }
                limit = parsed
            }
            var kinds: [RunEventKind]?
            if let kindsArg = cleanArg(request.args["kinds"], max: 400) {
                kinds = kindsArg.split(separator: ",").compactMap { RunEventKind(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
            }
            var events = runCenter.events(runID: run.id, since: since, limit: limit, kinds: kinds)
            // Worker scope: only events on that agent's own tasks (events
            // without a task are app/run-level and stay hidden from workers).
            if case .agent(let identity) = authority, identity.agentID != run.orchestratorAgentID {
                let ownTaskIDs = Set(runCenter.runTasks(run.id).filter { $0.targetAgentID == identity.agentID }.map { $0.id })
                events = events.filter { event in event.taskID.map { ownTaskIDs.contains($0) } ?? false }
            }
            let maxSeq = runCenter.maxSeq(runID: run.id)
            let hasMore = events.count == limit && (events.last?.seq ?? since) < maxSeq
            // --new is a CONSUMING cursor for the run's orchestrator — the
            // pull contract promises incremental polls. User reads never
            // consume the orchestrator's news.
            if request.args["new"] == "1",
               case .agent(let identity) = authority,
               identity.agentID == run.orchestratorAgentID,
               let lastSeq = events.last?.seq {
                runCenter.advanceNotified(runID: run.id, toSeq: lastSeq)
            }
            let rows = events.map { eventRow($0) }
            return bridgeResponse(request, message: "\(rows.count) Ereignisse.", data: ["runID": run.id, "maxSeq": maxSeq, "hasMore": hasMore, "events": rows])

        case "plan":
            guard let run = resolveRunArg(request, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            guard RunACL.mayControlRun(authority, run: run) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Orchestrator dieses Runs darf den Plan setzen.", data: nil)
            }
            guard let planJSON = request.args["plan"], planJSON.count <= 20_000 else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Plan fehlt oder ist zu lang (max. 20000 Zeichen).", data: nil)
            }
            guard let data = planJSON.data(using: .utf8),
                  let entries = try? JSONDecoder().decode([RunPlanEntry].self, from: data) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Plan ist kein gültiges JSON-Array aus {id,title,dependsOn,taskID}.", data: nil)
            }
            switch RunPlanValidator.validate(entries) {
            case .ok:
                break
            case .tooManyEntries:
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Zu viele Plan-Einträge (max. \(RunPlanValidator.maxEntries)).", data: nil)
            case .duplicateID(let id):
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Doppelte oder leere Plan-ID: \(BridgeProtocol.auditShape(id))", data: nil)
            case .titleTooLong(let id):
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Plan-Titel zu lang bei \(BridgeProtocol.auditShape(id)) (max. \(RunPlanValidator.maxTitleLength)).", data: nil)
            case .unknownDependency(let dependency):
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Unbekannte Abhängigkeit: \(BridgeProtocol.auditShape(dependency))", data: nil)
            case .cycle:
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Der Plan enthält einen Zyklus.", data: nil)
            }
            _ = runCenter.setPlan(run.id, entries: entries)
            return bridgeResponse(request, message: "Plan mit \(entries.count) Einträgen veröffentlicht.", data: nil)

        case "ask":
            guard let run = resolveRunArg(request, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            guard RunACL.mayAskDecision(authority, run: run) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Orchestrator dieses Runs darf Entscheidungen anfordern.", data: nil)
            }
            guard let question = cleanArg(request.args["question"], max: 2000) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Frage fehlt oder ist zu lang (max. 2000 Zeichen).", data: nil)
            }
            guard runCenter.openDecisions(run.id).isEmpty else {
                return bridgeResponse(request, ok: false, error: .conflict, message: "Eine Entscheidung wartet bereits — erst beantworten oder zurückziehen.", data: nil)
            }
            let askedBy: String
            if case .agent(let identity) = authority { askedBy = identity.agentID } else { askedBy = "user" }
            let decision = RunDecision(
                id: UUID().uuidString,
                runID: run.id,
                question: question,
                options: cleanArg(request.args["options"], max: 400),
                state: .open,
                answer: nil,
                askedByAgentID: askedBy,
                askedAt: Date(),
                answeredAt: nil
            )
            runCenter.saveDecision(decision, actor: authority.runActor)
            return bridgeResponse(request, message: "Entscheidung angefordert — der Run wartet auf den Benutzer.", data: ["decisionID": decision.id, "runID": run.id])

        case "ask-cancel":
            guard let decisionID = cleanArg(request.args["decision"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Entscheidungs-ID fehlt.", data: nil)
            }
            guard let decision = runCenter.decision(id: decisionID), decision.state == .open else {
                return bridgeResponse(request, ok: false, error: .conflict, message: "Keine offene Entscheidung mit dieser ID.", data: nil)
            }
            guard let run = runCenter.run(id: decision.runID), RunACL.mayControlRun(authority, run: run) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Orchestrator dieses Runs darf zurückziehen.", data: nil)
            }
            var withdrawn = decision
            withdrawn.state = .withdrawn
            runCenter.saveDecision(withdrawn, actor: authority.runActor)
            return bridgeResponse(request, message: "Entscheidung zurückgezogen.", data: nil)

        case "decide":
            // Anti-self-approval: NO agent authority may answer — a worker
            // (or compromised orchestrator PTY) cannot approve its own ask.
            guard RunACL.mayAnswerDecision(authority) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Der Orchestrator darf sich nicht selbst antworten — Entscheidungen beantwortet der Benutzer.", data: nil)
            }
            guard let decisionID = cleanArg(request.args["decision"], max: 80),
                  let answer = cleanArg(request.args["answer"], max: 4000) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Entscheidungs-ID und Antwort fehlen.", data: nil)
            }
            guard let decision = runCenter.decision(id: decisionID) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Keine Entscheidung mit dieser ID.", data: nil)
            }
            guard decision.state == .open else {
                return bridgeResponse(request, ok: false, error: .conflict, message: "Entscheidung ist bereits beantwortet oder zurückgezogen.", data: nil)
            }
            var answered = decision
            answered.state = .answered
            answered.answer = answer
            answered.answeredAt = Date()
            // The answerer is always the user (ACL enforced above).
            runCenter.saveDecision(answered, actor: .user)
            return bridgeResponse(request, message: "Entscheidung übermittelt — der Run läuft weiter.", data: ["decisionID": decision.id])

        case "complete":
            guard let run = resolveRunArg(request, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            guard RunACL.mayControlRun(authority, run: run) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Orchestrator dieses Runs oder der Benutzer darf abschließen.", data: nil)
            }
            guard let facts = cleanArg(request.args["facts"], max: 12_000),
                  let assumptions = cleanArg(request.args["assumptions"], max: 12_000),
                  let openPoints = cleanArg(request.args["open"], max: 12_000),
                  let sourcesRaw = cleanArg(request.args["sources"], max: 2_000) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Synthese braucht facts, assumptions, open und sources (kommagetrennte IDs) — alle vier, sichtbar behauptet.", data: nil)
            }
            let force = request.args["force"] == "1"
            if force, !RunACL.mayStartPauseResume(authority) {
                audit.record(AuditEvent(action: "run.override-force-refused", source: authority.auditName, target: run.id, outcome: "refused"))
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "--force ist dem Benutzer vorbehalten.", data: nil)
            }
            let sourceIDs = sourcesRaw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let submission = RunSynthesisSubmission(facts: facts, assumptions: assumptions, openPoints: openPoints, sourceIDs: sourceIDs)
            let submitterAgentID: String? = {
                if case .agent(let identity) = authority { return identity.agentID }
                return nil
            }()
            switch runCenter.completeRun(run.id, submission: submission, forced: force, submittedByAgentID: submitterAgentID) {
            case .completed(let completed):
                return bridgeResponse(request, message: "Run \(completed.displayLabel) abgeschlossen (Synthese geprüft).", data: ["status": "completed", "synthesisAccepted": true, "forced": force, "maxSeq": runCenter.maxSeq(runID: run.id)])
            case .refused(let failures):
                return bridgeResponse(request, ok: false, error: .conflict, message: "Run nicht abgeschlossen — \(runFailureSummary(failures))", data: ["failures": failures.map { runFailureCode($0) }])
            }

        case "failed":
            guard let run = resolveRunArg(request, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            guard RunACL.mayControlRun(authority, run: run) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Orchestrator dieses Runs oder der Benutzer darf ihn beenden.", data: nil)
            }
            guard let reason = cleanArg(request.args["reason"], max: 2000) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Grund fehlt (max. 2000 Zeichen).", data: nil)
            }
            guard runCenter.failRun(run.id, reason: reason, actor: authority.runActor) != nil else {
                return bridgeResponse(request, ok: false, error: .conflict, message: "Run ist nicht aktiv.", data: nil)
            }
            return bridgeResponse(request, message: "Run als fehlgeschlagen markiert.", data: nil)

        case "blocked":
            guard let run = resolveRunArg(request, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            guard RunACL.mayControlRun(authority, run: run) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Orchestrator dieses Runs oder der Benutzer darf ihn blockieren.", data: nil)
            }
            guard let reason = cleanArg(request.args["reason"], max: 2000) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Grund fehlt (max. 2000 Zeichen).", data: nil)
            }
            guard runCenter.blockRun(run.id, reason: reason, actor: authority.runActor) != nil else {
                return bridgeResponse(request, ok: false, error: .conflict, message: "Run ist nicht aktiv.", data: nil)
            }
            return bridgeResponse(request, message: "Run als blockiert markiert.", data: nil)

        case "pause":
            guard RunACL.mayStartPauseResume(authority) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Benutzer darf Runs pausieren.", data: nil)
            }
            guard let run = resolveRunArg(request, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            guard windowManager.pauseRun(run.id) != nil else {
                return bridgeResponse(request, ok: false, error: .conflict, message: "Run kann nicht pausiert werden (nicht aktiv).", data: nil)
            }
            return bridgeResponse(request, message: "Run pausiert — laufende Worker arbeiten bis zu ihrem Report weiter.", data: nil)

        case "resume":
            guard RunACL.mayStartPauseResume(authority) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Benutzer darf Runs fortsetzen.", data: nil)
            }
            guard let run = resolveRunArg(request, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            if run.status == .suspended,
               !windowManager.agentRecords().contains(where: { $0.isOrchestrator && $0.state != .failed }) {
                return bridgeResponse(request, ok: false, error: .unavailable, message: "Kein Orchestrator offen — Run kann nicht fortgesetzt werden.", data: nil)
            }
            // Façade types the recovery notice (interrupted tasks listed).
            guard windowManager.resumeRun(run.id) != nil else {
                return bridgeResponse(request, ok: false, error: .conflict, message: "Run kann nicht fortgesetzt werden (nicht pausiert/unterbrochen).", data: nil)
            }
            return bridgeResponse(request, message: "Run fortgesetzt.", data: nil)

        case "cancel":
            guard let run = resolveRunArg(request, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            guard RunACL.mayControlRun(authority, run: run) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Orchestrator dieses Runs oder der Benutzer darf abbrechen.", data: nil)
            }
            let reason = cleanArg(request.args["reason"], max: 2000)
            if case .agent = authority, reason == nil {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Der Orchestrator braucht einen Abbruchgrund.", data: nil)
            }
            guard windowManager.cancelRun(run.id, reason: reason, actor: authority.runActor, actorName: authority.auditName) != nil else {
                return bridgeResponse(request, ok: false, error: .conflict, message: "Run ist nicht aktiv.", data: nil)
            }
            return bridgeResponse(request, message: "Run abgebrochen — offene Aufgaben wurden mit Grund storniert.", data: nil)

        case "release-list":
            guard let run = resolveRunArg(request, authority: authority), runReadable(run, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            var releases = runCenter.releases(runID: run.id)
            // Worker scope mirrors the events verb: only releases that target
            // this worker or one of its tasks (page titles/URLs are content-
            // adjacent and stay scoped like events).
            if case .agent(let identity) = authority, identity.agentID != run.orchestratorAgentID {
                let ownTaskIDs = Set(runCenter.runTasks(run.id).filter { $0.targetAgentID == identity.agentID }.map { $0.id })
                releases = releases.filter { release in
                    release.targetAgentID == identity.agentID ||
                        (release.taskID.map { ownTaskIDs.contains($0) } ?? false)
                }
            }
            let rows: [[String: Any]] = releases.map { release in
                var row: [String: Any] = [
                    "releaseID": release.id,
                    "researchID": release.researchID,
                    "pageTitle": release.pageTitle,
                    "url": release.pageURL,
                    "releasedAt": release.releasedAt.timeIntervalSince1970,
                ]
                if let target = release.targetAgentID { row["targetAgent"] = target }
                if let taskID = release.taskID { row["taskID"] = taskID }
                return row
            }
            return bridgeResponse(request, message: "\(rows.count) Freigaben.", data: rows)

        case "decisions":
            // The ONLY read path that returns decision ANSWER text — the
            // orchestrator needs the user's answer to react. Scoped to user
            // + that run's orchestrator; workers get nothing (decisions are
            // not per-task).
            guard let run = resolveRunArg(request, authority: authority) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            let mayReadDecisions: Bool
            switch authority {
            case .user:
                mayReadDecisions = true
            case .agent(let identity):
                mayReadDecisions = identity.agentID == run.orchestratorAgentID
            case .none:
                mayReadDecisions = false
            }
            guard mayReadDecisions else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Kein Run gefunden.", data: nil)
            }
            var decisions = runCenter.store_decisions(runID: run.id)
            if let stateFilter = request.args["state"], let filter = DecisionState(rawValue: stateFilter) {
                decisions = decisions.filter { $0.state == filter }
            }
            let rows: [[String: Any]] = decisions.map { decision in
                var row: [String: Any] = [
                    "id": decision.id,
                    "question": decision.question,
                    "state": decision.state.rawValue,
                    "askedAt": decision.askedAt.timeIntervalSince1970,
                ]
                if let options = decision.options { row["options"] = options }
                if let answer = decision.answer { row["answer"] = answer }
                if let answeredAt = decision.answeredAt { row["answeredAt"] = answeredAt.timeIntervalSince1970 }
                return row
            }
            return bridgeResponse(request, message: "\(rows.count) Entscheidungen.", data: rows)

        default:
            return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Unbekannter Run-Befehl: \(BridgeProtocol.auditShape(verb))", data: nil)
        }
    }

    // Run data assembly — content lives in task/synthesis tables; rows carry
    // pointers and counts (goal preview bounded).
    private func runListRow(_ run: Run) -> [String: Any] {
        let tasks = windowManager.runCenter.runTasks(run.id)
        return [
            "id": run.id,
            "displayIndex": run.displayIndex,
            "goalPreview": String(run.goal.prefix(120)),
            "status": run.status.rawValue,
            "orchestrator": run.orchestratorName,
            "startedAt": run.startedAt?.timeIntervalSince1970 ?? 0,
            "taskCounts": [
                "total": tasks.count,
                "done": tasks.filter { $0.state == .done }.count,
                "open": tasks.filter { $0.state == .assigned || $0.state == .acknowledged }.count,
                "blocked": tasks.filter { $0.state == .blocked || $0.state == .failed }.count,
            ],
            "maxSeq": windowManager.runCenter.maxSeq(runID: run.id),
        ]
    }

    private func runData(_ run: Run) -> [String: Any] {
        let tasks = windowManager.runCenter.runTasks(run.id)
        let openDecision = windowManager.runCenter.openDecisions(run.id).first
        var data: [String: Any] = [
            "id": run.id,
            "displayIndex": run.displayIndex,
            "goal": run.goal,
            "status": run.status.rawValue,
            "orchestrator": run.orchestratorName,
            "createdAt": run.createdAt.timeIntervalSince1970,
            "accumulatedRuntime": run.accumulatedRuntime,
            "limits": [
                "maxWorkers": run.limits.maxWorkers,
                "maxParallel": run.limits.maxParallel,
                "maxTasks": run.limits.maxTasks,
                "maxRetriesPerTask": run.limits.maxRetriesPerTask,
                "maxTotalRetries": run.limits.maxTotalRetries,
                "maxRuntimeMinutes": run.limits.maxRuntimeMinutes,
                "stallMinutes": run.limits.stallMinutes,
            ],
            "security": [
                "confirmMode": run.security.confirmMode,
                "agentPermissionMode": run.security.agentPermissionMode,
                "drifted": run.security.confirmMode != config.confirmMode ||
                    run.security.agentPermissionMode != windowManager.currentAgentPermissionMode.rawValue,
            ],
            "taskCounts": [
                "total": tasks.count,
                "done": tasks.filter { $0.state == .done }.count,
                "open": tasks.filter { $0.state == .assigned || $0.state == .acknowledged }.count,
                "blocked": tasks.filter { $0.state == .blocked || $0.state == .failed }.count,
            ],
            "readiness": windowManager.agentReadinessLabels(),
            "plan": run.plan.map { entry -> [String: Any] in
                var row: [String: Any] = ["id": entry.id, "title": entry.title, "dependsOn": entry.dependsOn]
                if let taskID = entry.taskID { row["taskID"] = taskID }
                return row
            },
            "maxSeq": windowManager.runCenter.maxSeq(runID: run.id),
        ]
        if let startedAt = run.startedAt { data["startedAt"] = startedAt.timeIntervalSince1970 }
        if let endedAt = run.endedAt { data["endedAt"] = endedAt.timeIntervalSince1970 }
        if let failureReason = run.failureReason { data["failureReason"] = failureReason }
        if let openDecision {
            var decision: [String: Any] = ["id": openDecision.id, "question": openDecision.question, "state": openDecision.state.rawValue]
            if let options = openDecision.options { decision["options"] = options }
            data["openDecision"] = decision
        }
        if let synthesis = run.synthesis {
            data["synthesis"] = [
                "facts": synthesis.facts,
                "assumptions": synthesis.assumptions,
                "openPoints": synthesis.openPoints,
                "sourceIDs": synthesis.sourceIDs,
                "forced": synthesis.forced,
                "submittedAt": synthesis.submittedAt.timeIntervalSince1970,
            ]
        }
        return data
    }

    private func eventRow(_ event: RunEvent) -> [String: Any] {
        var row: [String: Any] = [
            "seq": event.seq,
            "kind": event.kind.rawValue,
            "actor": event.actor.rawValue,
            "outcome": event.outcome,
            "at": event.createdAt.timeIntervalSince1970,
        ]
        if let taskID = event.taskID { row["taskID"] = taskID }
        if let agentID = event.agentID { row["agentID"] = agentID }
        if let researchID = event.researchID { row["researchID"] = researchID }
        if let decisionID = event.decisionID { row["decisionID"] = decisionID }
        if !event.detail.isEmpty { row["detail"] = event.detail }
        if let sourceTitle = event.sourceTitle { row["sourceTitle"] = sourceTitle }
        if let sourceURL = event.sourceURL { row["sourceURL"] = sourceURL }
        return row
    }

    /// Content-free failure codes for the completion gate refusal — ids and
    /// field names only, never the synthesis prose.
    private func runFailureCode(_ failure: RunCompletionFailure) -> [String: Any] {
        switch failure {
        case .noTasks: return ["code": "G1-noTasks"]
        case .unresolvedTasks(let ids): return ["code": "G2-unresolved", "ids": ids]
        case .noDoneTask: return ["code": "G3-noDoneTask"]
        case .reasonlessDrops(let ids): return ["code": "G4-reasonlessDrops", "ids": ids]
        case .synthesisMissing: return ["code": "G5-sourcesMissing"]
        case .synthesisWeak(let field): return ["code": "G5-weak", "field": field]
        case .badSources(let ids): return ["code": "G6-badSources", "ids": ids]
        case .openDecisions(let ids): return ["code": "G7-openDecisions", "ids": ids]
        case .outsideLimits(let key): return ["code": "G8-outsideLimits", "limit": key]
        }
    }

    private func runFailureSummary(_ failures: [RunCompletionFailure]) -> String {
        failures.map { failure -> String in
            switch failure {
            case .noTasks: return "keine Aufgaben"
            case .unresolvedTasks(let ids): return "offene Aufgaben (\(ids.count))"
            case .noDoneTask: return "keine erledigte Aufgabe"
            case .reasonlessDrops(let ids): return "Stornierungen ohne Grund (\(ids.count))"
            case .synthesisMissing: return "Quellen fehlen"
            case .synthesisWeak(let field): return "Synthese-Feld «\(field)» leer"
            case .badSources(let ids): return "unbekannte Quellen (\(ids.count))"
            case .openDecisions(let ids): return "offene Entscheidungen (\(ids.count))"
            case .outsideLimits(let key): return "außerhalb der Limits (\(key))"
            }
        }.joined(separator: ", ")
    }

    /// App confirmations (the PaintADE-side YOLO boundary) still apply to
    /// bridge-delivered work unless the user consciously enabled YOLO. The
    /// expected-output text joins the check because it lands in the worker's
    /// terminal as part of the briefing — via the SAME classifier the
    /// confirmation prompt uses, so the decision and the asking can never
    /// diverge.
    private func taskRequiresGate(_ text: String, expect: String? = nil) -> Bool {
        guard !config.bypassesConfirmations else { return false }
        return SafetyGate.classify(taskText: text, expectedOutput: expect) != nil || config.confirmMode == "always"
    }

    /// Task ACL on the resolved authority (pure core in BridgeACL).
    private func mayReportOn(_ task: TaskActivity, as authority: CallerAuthority) -> Bool {
        BridgeACL.mayReport(on: task, as: authority)
    }

    /// Claim receipt for workers; user/orchestrator keep documented intervention.
    /// Pure policy lives in `TaskClaimPolicy` so SelfTest pins the matrix.
    private func mayAdvanceClaimedTask(_ task: TaskActivity, as authority: CallerAuthority) -> Bool {
        TaskClaimPolicy.mayAdvance(task, as: authority)
    }

    private func workspaceStarting(_ request: BridgeProtocol.Request) -> BridgeProtocol.Response {
        bridgeResponse(request, ok: false, error: .unavailable, message: "Die Arbeitsfläche startet gerade — bitte kurz warten und erneut versuchen.", data: nil)
    }

    private func taskTransitionFailure(_ request: BridgeProtocol.Request, id: String) -> BridgeProtocol.Response {
        if let task = windowManager.task(id: id) {
            return bridgeResponse(request, ok: false, error: .conflict, message: "Im Status «\(task.state.title)» ist diese Aktion nicht erlaubt.", data: taskData(task, fullText: false))
        }
        return bridgeResponse(request, ok: false, error: .notFound, message: "Keine Aufgabe mit dieser ID.", data: nil)
    }

    private func cleanArg(_ value: String?, max: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= max else { return nil }
        return trimmed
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
            return bridgeResponse(request, message: "Preview geöffnet.", data: data)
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
            return .invalid("Preview braucht genau eine http/https-URL oder einen relativen HTML-Pfad.")
        }

        if let rawURL {
            guard let url = URL(string: rawURL), BrowserNavigation.isWebURL(url) else {
                return .invalid("Preview erlaubt nur http/https-Adressen.")
            }
            guard let researchID = windowManager.openBrowser(url: url, title: title, sourceName: sourceName) else {
                return .unavailable("Preview konnte nicht geöffnet werden.")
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
            return .invalid("HTML-Preview muss auf eine vorhandene .html/.htm-Datei im Workspace zeigen.")
        }
        guard let researchID = windowManager.openBrowser(
            url: local.fileURL,
            title: title,
            sourceName: sourceName,
            localReadAccessURL: local.readAccessURL
        ) else {
            return .unavailable("HTML-Preview konnte nicht geöffnet werden.")
        }
        return .opened(PreviewLaunch(researchID: researchID, kind: "file", url: nil, path: relativePath))
    }

    private func bridgeResponse(_ request: BridgeProtocol.Request, ok: Bool = true, error: BridgeProtocol.ErrorCode? = nil, message: String?, data: Any?) -> BridgeProtocol.Response {
        var dataJSON: String?
        if let data, let encoded = try? JSONSerialization.data(withJSONObject: data) {
            dataJSON = String(data: encoded, encoding: .utf8)
        }
        return BridgeProtocol.Response(requestID: request.id, ok: ok, errorCode: error, message: message, dataJSON: dataJSON)
    }

    private func agentLaunchData(_ result: AgentLaunchResult) -> [String: Any] {
        var data: [String: Any] = [
            "agentID": result.agentID,
            "name": result.name,
            "provider": result.providerID,
            "state": result.state.rawValue,
        ]
        if let taskID = result.taskID {
            data["taskID"] = taskID
            // Inbox laid only — never advertise worker MCP as proven here.
            data["deliveryProof"] = ProviderDelivery.proofInboxPendingPull
        }
        return data
    }

    private func agentRecordData(_ record: AgentRecord) -> [String: Any] {
        var data: [String: Any] = [
            "id": record.id,
            "name": record.name,
            "provider": record.providerID,
            "state": record.state.rawValue,
            "orchestrator": record.isOrchestrator,
        ]
        if let workspace = record.workspace { data["workspace"] = workspace }
        if let reason = record.failureReason { data["failureReason"] = reason }
        return data
    }

    private func taskData(_ task: TaskActivity, fullText: Bool) -> [String: Any] {
        let text = fullText || task.text.count <= 300 ? task.text : String(task.text.prefix(300)) + " …"
        var data: [String: Any] = [
            "id": task.id,
            "target": task.targetName,
            "state": task.state.rawValue,
            "text": text,
            "retryCount": task.retryCount,
            "updatedAt": task.updatedAt.timeIntervalSince1970,
        ]
        if let source = task.sourceName { data["source"] = source }
        if let targetAgentID = task.targetAgentID { data["targetAgentID"] = targetAgentID }
        if let sourceAgentID = task.sourceAgentID { data["sourceAgentID"] = sourceAgentID }
        if let expected = task.expectedOutput { data["expectedOutput"] = expected }
        if let result = task.result { data["result"] = fullText || result.count <= 300 ? result : String(result.prefix(300)) + " …" }
        if let nextStep = task.nextStep { data["nextStep"] = nextStep }
        if let runID = task.runID { data["runID"] = runID }
        if let planEntryID = task.planEntryID { data["planEntryID"] = planEntryID }
        if task.depth > 0 { data["depth"] = task.depth }
        data["required"] = task.required
        // Honesty ladder: pending pull vs worker claim — never inject-only.
        data["deliveryProof"] = ProviderDelivery.deliveryProof(for: task)
        return data
    }

    private func setupBackground() {
        guard let screen = NSScreen.main else { return }
        let background = DesktopBackgroundWindow(
            contentRect: screen.frame,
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
        background.collectionBehavior = [.fullScreenPrimary]
        background.delegate = self

        let view = DesktopBackgroundView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.autoresizingMask = [.width, .height]
        background.contentView = view

        background.orderFront(nil)
        backgroundWindow = background

        // Wallpaper: load persisted image (decode is off-main, never blocks
        // the full-screen transition) and re-bake on resize/display changes.
        view.loadPersistedImage()
        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification] {
            center.addObserver(self, selector: #selector(backgroundNeedsRebake), name: name, object: background)
        }
    }

    @objc private func backgroundNeedsRebake(_ notification: Notification) {
        backgroundView?.scheduleRebake()
        // Re-anchor every overlay on resize/display moves, not just the Dock.
        // A short defer covers AppKit's nil-screen interval while entering a
        // full-screen Space without ever using the primary display as a fall-
        // back.
        reanchorWorkspaceOverlays()
        scheduleWorkspaceOverlayReanchor()
    }

    private func reanchorWorkspaceOverlays() {
        windowManager.reanchorFocusPresentation()
        _ = commandBar.reanchorWorkspace()
        popup.attach(to: backgroundWindow)
        popup.reanchorWorkspace()
        activityOverview.reanchorWorkspace()
        runOverviewPanel.reanchorWorkspace()
        settingsPanel.reanchorWorkspace()
        grokRealtimePanel?.reanchorWorkspace()
    }

    private func scheduleWorkspaceOverlayReanchor() {
        deferredOverlayReanchor?.cancel()
        let retry = DispatchWorkItem { [weak self] in self?.reanchorWorkspaceOverlays() }
        deferredOverlayReanchor = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: retry)
    }

    @objc private func toggleDictation(_ sender: Any?) {
        voice?.toggleDictation()
    }

    @objc private func toggleFullScreen(_ sender: Any?) {
        backgroundWindow?.toggleFullScreen(nil)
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

    private func confirmCloseAgent(named name: String) {
        if config.bypassesConfirmations {
            _ = windowManager.closeAgent(named: name)
            return
        }
        let alert = NSAlert()
        alert.messageText = "«\(name)» beenden?"
        alert.informativeText = "Damit stoppe ich den Prozess."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Beenden")
        alert.addButton(withTitle: "Abbrechen")
        if alert.runModal() == .alertFirstButtonReturn {
            _ = windowManager.closeAgent(named: name)
        }
    }

    private func selectConfirmationMode(_ mode: String) {
        guard AppConfig.confirmationModes.contains(mode), mode != config.confirmMode else { return }
        if mode == "yolo" {
            let alert = NSAlert()
            alert.messageText = "YOLO-Modus aktivieren?"
            alert.informativeText = "PaintADE bestätigt Aufgaben und das Schließen von Agenten automatisch. Nutze ihn nur für vertrauenswürdige Projekte."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "YOLO aktivieren")
            alert.addButton(withTitle: "Abbrechen")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        config.confirmMode = mode
        AppConfig.write { $0["confirmMode"] = mode }
        voice?.setConfirmationMode(mode)
        commandBar.setYoloMode(mode == "yolo")
        audit.record(AuditEvent(action: "yolo.app", source: "user", target: "", outcome: mode, detail: "App-Bestätigungen"))
        windowManager.speech.respond(mode == "yolo" ? "YOLO-Modus aktiv." : "Sicherheitsmodus aktualisiert.")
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
                    // Prefer Qwen TTS once a DashScope key exists (unless user locked Piper).
                    let engine = (json["ttsEngine"] as? String) ?? "system"
                    if engine == "system" || engine.isEmpty {
                        json["ttsEngine"] = "qwen"
                    }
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
            windowManager.speech.respond("API-Keys gelöscht.")
        } else {
            windowManager.speech.respond("Keys gespeichert. Stimme und Erkennung nutzen die neuen Werte.")
        }
        settingsPanel.refreshIfVisible()
    }

    // MARK: Grok Realtime Voice

    private func updateGrokRealtimeDockState(_ stateText: String? = nil) {
        let state: GrokVoiceDockState
        if grokRealtimeVoice?.isRunning == true {
            state = .active
        } else if grokRealtimeVoice?.isActive == true {
            state = .starting
        } else if stateText?.localizedCaseInsensitiveContains("fehler") == true {
            state = .error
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
        AppConfig.write { $0["grokRealtimeBuddyEnabled"] = enabled }
        config = AppConfig.load()
        if enabled {
            ensureGrokRealtimePanel(forceShow: true)
            grokRealtimePanel?.showSpeechBubble()
        } else {
            if grokRealtimeVoice?.isActive == true {
                stopGrokRealtimeVoice(showPanel: false)
            }
            grokRealtimePanel?.hide()
        }
        settingsPanel.refreshIfVisible()
    }

    private func startGrokOAuthLogin() {
        if grokOAuthLogin?.isRunning == true { return }
        guard let executable = grokExecutableURL() else {
            showGrokAlert(
                title: "Grok CLI nicht gefunden",
                message: "PaintADE erwartet den installierten Grok-Build-CLI unter ~/.grok/bin/grok. Installiere oder starte den CLI einmal, dann verbinde OAuth erneut."
            )
            return
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["login", "--oauth"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.grokOAuthLogin = nil
                self?.settingsPanel.refreshIfVisible()
                self?.windowManager.speech.respond("Grok-OAuth wurde aktualisiert.")
            }
        }
        do {
            try process.run()
            grokOAuthLogin = process
            windowManager.speech.respond("Grok-OAuth-Anmeldung im Browser geöffnet.")
        } catch {
            showGrokAlert(title: "Grok-OAuth konnte nicht starten", message: error.localizedDescription)
        }
    }

    private func startGrokRealtimeVoice() {
        switch GrokOAuthStore.shared.state() {
        case .missing, .invalid:
            showGrokAlert(
                title: "Grok-OAuth fehlt",
                message: "Verbinde zuerst Grok-OAuth. PaintADE übernimmt dabei die bestehende Grok-CLI-Sitzung und speichert keinen eigenen Token."
            )
            return
        case .connected, .expired:
            break // An expired access token can still be refreshed via refresh_token.
        }

        ensureGrokRealtimePanel(forceShow: true)
        grokRealtimeVoice?.stop()
        let controller = GrokRealtimeVoiceController(
            model: config.grokRealtimeModel,
            voice: config.grokRealtimeVoice,
            idleTimeout: config.grokRealtimeIdleTimeoutSec
        ) { [weak self] name, arguments in
            guard let self else { return ["ok": false, "error": "PaintADE ist nicht verfügbar."] }
            // The native WebSocket callback runs off the main queue;
            // WindowManager and AppKit state are main-thread-owned. Keep the
            // bridge synchronous so each function call gets one result.
            if Thread.isMainThread {
                return self.handleGrokRealtimeTool(name: name, arguments: arguments)
            }
            return DispatchQueue.main.sync {
                self.handleGrokRealtimeTool(name: name, arguments: arguments)
            }
        }
        guard let panel = grokRealtimePanel else { return }
        controller.onStateChanged = { [weak self, weak panel] state in
            panel?.updateState(state)
            self?.updateGrokRealtimeDockState(state)
            self?.updateGrokRealtimeMenuItem()
            self?.settingsPanel.refreshIfVisible()
        }
        controller.onTranscript = { [weak panel] transcript in
            panel?.updateTranscript(transcript)
        }
        controller.onError = { [weak self, weak panel] message in
            self?.windowManager.speech.setSuppressed(false)
            panel?.updateError(message)
            self?.updateGrokRealtimeDockState("Fehler")
            self?.updateGrokRealtimeMenuItem()
        }
        controller.onStopped = { [weak self] in
            self?.windowManager.speech.setSuppressed(false)
            self?.updateGrokRealtimeDockState()
            self?.updateGrokRealtimeMenuItem()
        }
        controller.onSpeakingChanged = { [weak panel] speaking in
            panel?.setSpeaking(speaking)
        }
        controller.onIdleTimeout = { [weak self] in
            self?.stopGrokRealtimeVoice()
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
        grokRealtimeVoice?.stop()
        grokRealtimeVoice = nil
        updateGrokRealtimeDockState()
        windowManager.speech.setSuppressed(false)
        pendingGrokPeerSend = nil
        pendingGrokCloseAgent = nil
        pendingGrokCloseBrowser = nil
        grokRealtimePanel?.setSpeaking(false)
        grokRealtimePanel?.updateState("Bereit")
        grokRealtimePanel?.updateTranscript("Klick mich oder nutze \(hotKey?.registeredVoiceCombo ?? "⌥⌘V")")
        if showPanel {
            grokRealtimePanel?.show()
        }
        settingsPanel.refreshIfVisible()
        updateGrokRealtimeMenuItem()
        audit.record(AuditEvent(action: "voice.grok.realtime", source: "user", target: "xai", outcome: "stopped", detail: ""))
    }

    private func ensureGrokRealtimePanel(forceShow: Bool = false) {
        if let panel = grokRealtimePanel {
            panel.attach(to: backgroundWindow)
            panel.updateImageArtifacts(imageArtifacts.artifacts)
            if forceShow || config.grokRealtimeBuddyEnabled {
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
        panel.onDeleteImageArtifact = { [weak self] artifact in
            self?.imageArtifacts.remove(artifact)
        }
        panel.updateImageArtifacts(imageArtifacts.artifacts)
        panel.updateState("Bereit")
        panel.updateTranscript("Klick mich oder nutze \(hotKey?.registeredVoiceCombo ?? "⌥⌘V")")
        grokRealtimePanel = panel
        if forceShow || config.grokRealtimeBuddyEnabled {
            panel.show()
        }
    }

    @discardableResult
    private func ingestImageArtifact(_ url: URL) -> Bool {
        guard let artifact = imageArtifacts.ingest(sourceURL: url) else {
            return false
        }
        guard config.grokRealtimeBuddyEnabled else { return true }
        ensureGrokRealtimePanel(forceShow: true)
        grokRealtimePanel?.showImageCaptured(name: artifact.displayName, count: imageArtifacts.artifacts.count)
        return true
    }

    @discardableResult
    private func deliverImageArtifact(_ url: URL, to controller: AgentWindowController) -> Bool {
        let artifact = imageArtifacts.artifact(storedAt: url) ?? imageArtifacts.ingest(sourceURL: url)
        guard let artifact else { return false }

        do {
            let materializedURL = try imageArtifacts.materializedURL(for: artifact, workspace: controller.workspace)
            let task = """
            Bild-Artefakt aus PaintADE:
            Datei: \(materializedURL.path)
            Anzeigename: \(artifact.displayName)

            Bitte öffne und analysiere diese Bilddatei im Rahmen der aktuellen Aufgabe. Die Datei liegt im Workspace und kann von dir direkt gelesen werden.
            """
            let delivered = windowManager.sendTask(
                toName: controller.name,
                text: task,
                sourceName: "PaintADE Bild",
                sourceAgentID: nil,
                expectedOutput: "Bild analysiert",
                required: true
            )
            if delivered {
                imageArtifacts.remove(artifact)
                if config.grokRealtimeBuddyEnabled {
                    ensureGrokRealtimePanel()
                    grokRealtimePanel?.showImageDelivered(to: controller.name, name: artifact.displayName)
                }
            }
            return delivered
        } catch {
            return false
        }
    }

    private func toggleGrokRealtimeVoice() {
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
                "state": browser.releasedCount > 0 ? "released" : "open",
                "releasedCount": browser.releasedCount,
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
        switch name {
        case "paintade_list_agents":
            let records = Dictionary(uniqueKeysWithValues: windowManager.agentRecords().map { ($0.id, $0) })
            let focusedName = windowManager.lastFocused
            let rows = windowManager.agents().map { agent -> [String: Any] in
                var row: [String: Any] = [
                    "id": agent.id,
                    "name": agent.name,
                    "provider": agent.provider.id,
                    "isOrchestrator": agent.isOrchestrator,
                    "state": records[agent.id]?.state.rawValue ?? "unknown",
                    "focused": agent.name.caseInsensitiveCompare(focusedName ?? "") == .orderedSame,
                ]
                if let workspace = agent.workspace { row["workspace"] = workspace }
                return row
            }
            var result: [String: Any] = ["ok": true, "agents": rows]
            if let focusedName { result["focusedAgent"] = focusedName }
            return result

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
                    "message": "Preview geöffnet.",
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
                return ["ok": false, "error": "Die Browser-Referenz ist ungültig."]
            }
            let cards = windowManager.browserCards()
            guard let targetID = resolveGrokBrowserID(reference: rawReference, cards: cards),
                  let target = cards.first(where: { $0.id == targetID }) else {
                let contextual = GrokVoiceBrowserCloseTarget.isContextualReference(rawReference)
                let referenceLabel = rawReference ?? "diesem Titel"
                let error = contextual
                    ? (cards.count > 1
                        ? "Welche Browserkarte soll ich fokussieren?"
                        : "Keine geöffnete Browserkarte zum Fokussieren.")
                    : "Keine geöffnete Browserkarte namens \(referenceLabel) gefunden."
                return [
                    "ok": false,
                    "error": error,
                    "availableBrowsers": grokBrowserRows(cards),
                ]
            }
            guard windowManager.focusBrowser(id: target.id) else {
                return ["ok": false, "error": "\(target.title) konnte nicht fokussiert werden."]
            }
            return [
                "ok": true,
                "mode": "focus",
                "browser": [
                    "id": target.id,
                    "title": target.title,
                    "url": target.url.absoluteString,
                ],
                "message": "\(target.title) ist groß im Fokus.",
            ]

        case "paintade_close_browser":
            let referenceProvided = arguments.keys.contains("reference")
            let rawReference = cleanGrokArgument(arguments["reference"], max: 240)
            guard !referenceProvided || rawReference != nil else {
                return ["ok": false, "error": "Die Browser-Referenz ist ungültig."]
            }
            let cards = windowManager.browserCards()
            guard let targetID = resolveGrokBrowserID(reference: rawReference, cards: cards),
                  let target = cards.first(where: { $0.id == targetID }) else {
                let contextual = GrokVoiceBrowserCloseTarget.isContextualReference(rawReference)
                let referenceLabel = rawReference ?? "diesem Titel"
                let error = contextual
                    ? (cards.count > 1
                        ? "Welche Browserkarte soll ich schließen?"
                        : "Keine eindeutige Browserkarte zum Schließen ist geöffnet.")
                    : "Keine geöffnete Browserkarte namens \(referenceLabel) gefunden."
                return [
                    "ok": false,
                    "error": error,
                    "availableBrowsers": grokBrowserRows(cards),
                ]
            }
            guard pendingGrokCloseBrowser == nil else {
                return ["ok": false, "error": "Es wartet bereits eine Bestätigung zum Schließen einer Browserkarte."]
            }
            if !config.bypassesConfirmations {
                pendingGrokCloseBrowser = target.id
                return [
                    "ok": false,
                    "confirmationRequired": true,
                    "action": "close_browser",
                    "browser": [
                        "id": target.id,
                        "title": target.title,
                        "url": target.url.absoluteString,
                    ],
                    "message": "Soll ich die Browserkarte \(target.title) wirklich schließen? Frage den Nutzer nach Ja oder Nein.",
                ]
            }
            guard windowManager.closeBrowser(id: target.id) else {
                return ["ok": false, "error": "\(target.title) konnte nicht geschlossen werden."]
            }
            return [
                "ok": true,
                "message": "\(target.title) wurde geschlossen.",
                "browserID": target.id,
            ]

        case "paintade_spawn_agent":
            guard let rawProvider = cleanGrokArgument(arguments["provider"], max: 40),
                  let provider = Provider.resolve(id: rawProvider.lowercased()),
                  !provider.isPlainShell else {
                return [
                    "ok": false,
                    "error": "Unbekannter oder nicht unterstützter Agent-Provider.",
                    "availableProviders": providers.map(\.id),
                ]
            }
            let name = cleanGrokArgument(arguments["name"], max: 80)
            let task = cleanGrokArgument(arguments["task"], max: 12_000)

            // The lightweight board is the product delivery lane when heavy
            // runs are parked. It intentionally supports Grok/Qwen too; the
            // older direct spawn(task:) path correctly refuses those providers
            // because they do not expose the verified worker-MCP channel.
            if let task, !config.heavyRunsEnabled {
                do {
                    let launched = try windowManager.spawnBoardAgent(
                        provider: provider,
                        name: name,
                        task: task,
                        assignedBy: "user",
                        authority: .user
                    )
                    var agent: [String: Any] = [
                        "id": launched.agentID,
                        "name": launched.name,
                        "provider": provider.id,
                        "state": windowManager.agentRecord(idOrName: launched.agentID)?.state.rawValue ?? "created",
                        "isOrchestrator": false,
                    ]
                    if let assignmentId = launched.assignmentId { agent["assignmentId"] = assignmentId }
                    return [
                        "ok": true,
                        "message": "\(launched.name) wurde mit dem Auftrag gestartet.",
                        "agent": agent,
                    ]
                } catch {
                    return [
                        "ok": false,
                        "error": "\(provider.label) konnte mit dem Auftrag nicht gestartet werden.",
                    ]
                }
            }
            guard let result = windowManager.spawnAgent(
                provider: provider,
                requestedName: name,
                task: task,
                sourceAgentID: nil,
                actor: .user
            ) else {
                return [
                    "ok": false,
                    "error": "\(provider.label) konnte nicht gestartet werden. Prüfe, ob die Provider-CLI installiert und angemeldet ist.",
                ]
            }
            var agent: [String: Any] = [
                "id": result.agentID,
                "name": result.name,
                "provider": result.providerID,
                "state": result.state.rawValue,
                "isOrchestrator": false,
            ]
            if let taskID = result.taskID { agent["taskID"] = taskID }
            return [
                "ok": true,
                "message": task == nil
                    ? "\(result.name) wurde geöffnet."
                    : "\(result.name) wurde mit dem Auftrag gestartet.",
                "agent": agent,
            ]

        case "paintade_focus_agent":
            guard let rawName = cleanGrokArgument(arguments["name"], max: 120),
                  let target = windowManager.resolveAgentName(rawName) else {
                return [
                    "ok": false,
                    "error": "Kein geöffneter PaintADE-Agent namens \(cleanGrokArgument(arguments["name"], max: 120) ?? "diesem Namen").",
                    "availableAgents": windowManager.agents().map(\.name),
                ]
            }
            guard windowManager.focus(name: target) else {
                return ["ok": false, "error": "\(target) konnte nicht fokussiert werden."]
            }
            return [
                "ok": true,
                "mode": "focus",
                "agent": target,
                "message": "\(target) ist groß im Fokus; Agenten stehen rechts als Zeilen, Browserkarten darunter.",
            ]

        case "paintade_exit_focus":
            let restored = windowManager.exitFocusMode()
            return [
                "ok": true,
                "mode": "normal",
                "restored": restored,
                "message": restored
                    ? "Das normale Workspace-Layout ist wiederhergestellt."
                    : "Der Fokusmodus war nicht aktiv.",
            ]

        case "paintade_close_agent":
            let nameArgumentProvided = arguments.keys.contains("name")
            let rawName = cleanGrokArgument(arguments["name"], max: 120)
            guard !nameArgumentProvided || rawName != nil else {
                return [
                    "ok": false,
                    "error": "Der optionale Agentenname ist ungültig.",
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
                        ? "Welchen Agenten soll ich beenden? Offen sind: \(openNames.joined(separator: ", "))."
                        : "Kein eindeutiger Agent zum Beenden ist geöffnet."
                } else {
                    error = "Kein geöffneter PaintADE-Agent namens \(rawName ?? "diesem Namen")."
                }
                var result: [String: Any] = [
                    "ok": false,
                    "error": error,
                    "availableAgents": openNames,
                ]
                if let focusedName = windowManager.lastFocused { result["focusedAgent"] = focusedName }
                return result
            }
            guard pendingGrokCloseAgent == nil else {
                return ["ok": false, "error": "Es wartet bereits eine Bestätigung zum Beenden eines Agents."]
            }
            if !config.bypassesConfirmations {
                pendingGrokCloseAgent = target
                return [
                    "ok": false,
                    "confirmationRequired": true,
                    "action": "close_agent",
                    "agent": target,
                    "message": "Soll ich \(target) wirklich beenden? Frage den Nutzer nach Ja oder Nein.",
                ]
            }
            guard windowManager.closeAgent(named: target) else {
                return ["ok": false, "error": "\(target) konnte nicht beendet werden."]
            }
            return ["ok": true, "message": "\(target) wurde beendet.", "agent": target]

        case "paintade_confirm_close":
            guard let target = pendingGrokCloseAgent else {
                return ["ok": false, "error": "Es wartet keine Bestätigung zum Beenden eines Agents."]
            }
            pendingGrokCloseAgent = nil
            let approved = arguments["approved"] as? Bool ?? false
            guard approved else {
                return ["ok": true, "cancelled": true, "message": "Das Beenden von \(target) wurde verworfen."]
            }
            guard windowManager.closeAgent(named: target) else {
                return ["ok": false, "error": "\(target) konnte nicht beendet werden."]
            }
            return ["ok": true, "message": "\(target) wurde beendet.", "agent": target]

        case "paintade_confirm_close_browser":
            guard let targetID = pendingGrokCloseBrowser else {
                return ["ok": false, "error": "Es wartet keine Bestätigung zum Schließen einer Browserkarte."]
            }
            pendingGrokCloseBrowser = nil
            let approved = arguments["approved"] as? Bool ?? false
            guard approved else {
                return ["ok": true, "cancelled": true, "message": "Das Schließen der Browserkarte wurde verworfen."]
            }
            guard let target = windowManager.browserCards().first(where: { $0.id == targetID }) else {
                return ["ok": false, "error": "Die angefragte Browserkarte ist nicht mehr geöffnet."]
            }
            guard windowManager.closeBrowser(id: target.id) else {
                return ["ok": false, "error": "\(target.title) konnte nicht geschlossen werden."]
            }
            return [
                "ok": true,
                "message": "\(target.title) wurde geschlossen.",
                "browserID": target.id,
            ]

        case "paintade_inbox":
            let requestedLimit = (arguments["limit"] as? Int) ?? 8
            let limit = max(1, min(requestedLimit, 20))
            do {
                // The old tool exposed only the peer-message table. Normal
                // agent reports live in TaskActivity, so the voice agent saw
                // an empty inbox even though workers had finished tasks.
                let allMessages = try windowManager.peerInbox(for: .user, limit: PeerMessaging.maxInboxLimit)
                let messages = Array(allMessages.suffix(limit))
                let reports = TaskActivity.recentAgentResponses(from: windowManager.tasks(), limit: limit)
                let openTasks = windowManager.tasks()
                    .filter { $0.state == .assigned || $0.state == .acknowledged }
                    .sorted { lhs, rhs in
                        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                        return lhs.id > rhs.id
                    }
                    .prefix(limit)

                var summaryLines: [String] = []
                summaryLines.append(contentsOf: reports.map {
                    "\($0.targetName): \($0.state.title) — \($0.result ?? "ohne Bericht")"
                })
                summaryLines.append(contentsOf: messages.map {
                    "Nachricht von \($0.senderName): \($0.body)"
                })
                if summaryLines.isEmpty {
                    summaryLines.append(contentsOf: openTasks.map {
                        "\($0.targetName): \($0.state.title) — Aufgabe läuft: \($0.text)"
                    })
                }
                let summary = summaryLines.isEmpty
                    ? "Keine aktuellen Agent-Rückmeldungen oder offenen Aufgaben."
                    : String(summaryLines.joined(separator: "\n").prefix(8_000))

                return [
                    "ok": true,
                    "summary": summary,
                    "messages": messages.map { PeerMessaging.messageData($0, fullBody: false) },
                    "reports": reports.map { taskData($0, fullText: false) },
                    "openTasks": openTasks.map { taskData($0, fullText: false) },
                ]
            } catch {
                return ["ok": false, "error": "PaintADE-Inbox konnte nicht gelesen werden."]
            }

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
                return ["ok": false, "error": "Shared Memory konnte nicht gelesen werden."]
            }

        case "paintade_memory_write":
            guard let key = cleanGrokArgument(arguments["key"], max: PeerMessaging.maxKeyLength),
                  let value = cleanGrokArgument(arguments["value"], max: PeerMessaging.maxMemoryValueLength) else {
                return ["ok": false, "error": "Memory-Key oder Wert fehlt bzw. ist zu lang."]
            }
            do {
                let entry = try windowManager.writePeerMemory(
                    scope: .shared,
                    scopeID: nil,
                    key: key,
                    value: value,
                    authority: .user
                )
                return ["ok": true, "message": "Shared Memory gespeichert.", "memory": PeerMessaging.memoryData(entry)]
            } catch {
                return ["ok": false, "error": "Shared Memory konnte nicht gespeichert werden."]
            }

        case "paintade_send":
            guard let to = cleanGrokArgument(arguments["to"], max: 120),
                  let text = cleanGrokArgument(arguments["text"], max: PeerMessaging.maxMessageLength) else {
                return ["ok": false, "error": "Ziel oder Nachricht fehlt bzw. ist zu lang."]
            }
            guard windowManager.agentRecord(idOrName: to) != nil else {
                return ["ok": false, "error": "Kein geöffneter PaintADE-Agent namens \(to).", "availableAgents": windowManager.agents().map(\.name)]
            }
            let needsConfirmation = config.confirmMode == "always" || SafetyGate.classify(taskText: text) != nil
            if needsConfirmation && !config.bypassesConfirmations {
                pendingGrokPeerSend = (to: to, text: text)
                return [
                    "ok": false,
                    "confirmationRequired": true,
                    "message": "Die Aufgabe an \(to) braucht deine explizite Bestätigung. Frage den Nutzer nach Ja oder Nein.",
                ]
            }
            return deliverGrokPeerMessage(to: to, text: text)

        case "paintade_confirm_send":
            guard let pending = pendingGrokPeerSend else {
                return ["ok": false, "error": "Es wartet keine Agentenaufgabe auf Bestätigung."]
            }
            let approved = arguments["approved"] as? Bool ?? false
            pendingGrokPeerSend = nil
            guard approved else {
                return ["ok": true, "cancelled": true, "message": "Agentenaufgabe verworfen."]
            }
            return deliverGrokPeerMessage(to: pending.to, text: pending.text)

        default:
            return ["ok": false, "error": "Unbekanntes PaintADE-Tool."]
        }
    }

    private func deliverGrokPeerMessage(to: String, text: String) -> [String: Any] {
        guard let task = windowManager.dispatchTaskFromUser(toName: to, text: text, sourceName: "Grok Voice") else {
            return ["ok": false, "error": windowManager.lastTaskDispatchFailureMessage ?? "Aufgabe konnte nicht gesendet werden."]
        }
        return [
            "ok": true,
            "message": "Aufgabe an \(task.targetName) gesendet.",
            "task": taskData(task, fullText: false),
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
        case "grok": label = "Grok Voice"
        case "qwen": label = "Qwen"
        case "piper": label = "Piper"
        default: label = "System"
        }
        windowManager.speech.respond("Stimme: \(label).")
        settingsPanel.refreshIfVisible()
    }

    private func reloadVoiceConfigFromDisk() {
        config = AppConfig.load()
        voice?.applyConfig(config)
        windowManager.applySpeechConfig(config)
    }

    private func selectAutoArrangeMode(_ mode: AutoArrangeMode) {
        guard mode != windowManager.currentAutoArrangeMode else { return }
        windowManager.setAutoArrangeMode(mode)
        commandBar.setAutoArrangeMode(mode)
    }

    private func selectAgentPermissionMode(_ mode: AgentPermissionMode) {
        guard mode != windowManager.currentAgentPermissionMode else { return }
        if mode == .yolo {
            let alert = NSAlert()
            alert.messageText = "CLI-YOLO für neue Fenster aktivieren?"
            alert.informativeText = "Neue Agenten überspringen Anbieter-Rückfragen. Codex startet dabei zusätzlich ohne Sandbox. Dieser Modus gilt nur für neue Fenster und verändert keine Anbieter-Konfiguration."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "CLI-YOLO aktivieren")
            alert.addButton(withTitle: "Abbrechen")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        windowManager.setAgentPermissionMode(mode)
        config.agentPermissionMode = mode
        AppConfig.write { $0["agentPermissionMode"] = mode.rawValue }
        let response: String
        switch mode {
        case .normal: response = "Neue Agenten fragen wieder selbst nach."
        case .automatic: response = "Neue Agenten starten im Anbieter-Auto-Modus, falls verfügbar."
        case .yolo: response = "CLI-YOLO gilt für neue Agenten."
        }
        windowManager.speech.respond(response)
    }

    @objc private func toggleCommandCenter(_ sender: Any?) {
        popup.toggle()
    }

    @objc private func arrangeWindows(_ sender: Any?) {
        windowManager.arrangeWindowsNow()
    }

    @objc private func exitFocusMode(_ sender: Any?) {
        guard windowManager.exitFocusMode() else { return }
        windowManager.speech.respond("Fokusmodus beendet.")
    }

    @objc private func resetCanvas(_ sender: Any?) {
        windowManager.resetCanvas()
    }

    private func updateCommandCenterMenuShortcut(_ registeredCombo: String) {
        guard let commandCenterItem else { return }
        commandCenterItem.title = "Spotlight-Suche (\(registeredCombo))"
        // Carbon owns this global shortcut. Registering the same equivalent in
        // the local menu delivered a second toggle while PaintADE was active.
        commandCenterItem.keyEquivalent = ""
        commandCenterItem.keyEquivalentModifierMask = []
    }

    private func updateGrokRealtimeMenuItem() {
        guard let grokRealtimeItem else { return }
        let action = grokRealtimeVoice?.isActive == true ? "stoppen" : "starten"
        let combo = hotKey?.registeredVoiceCombo ?? "⌥⌘V"
        grokRealtimeItem.title = "Grok Voice \(action) (\(combo))"
        grokRealtimeItem.state = grokRealtimeVoice?.isActive == true ? .on : .off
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
        let newItem = NSMenuItem(title: "Neues Projekt…", action: #selector(newProjectMenu(_:)), keyEquivalent: "")
        newItem.target = self
        projektMenu.addItem(newItem)
        let openItem = NSMenuItem(title: "Projekt öffnen…", action: #selector(openProjectMenu(_:)), keyEquivalent: "")
        openItem.target = self
        projektMenu.addItem(openItem)
        if let current = windowManager.currentProject {
            projektMenu.addItem(NSMenuItem.separator())
            let forget = NSMenuItem(
                title: "«\(current.name)» aus Liste entfernen",
                action: #selector(forgetCurrentProject(_:)),
                keyEquivalent: ""
            )
            forget.target = self
            projektMenu.addItem(forget)
        }
    }

    private func showNewProjectDialog() {
        let alert = NSAlert()
        alert.messageText = "Neues Projekt"
        alert.informativeText = "Name des Projektordners (unter ~/Documents/PaintADE-Projekte):"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.placeholderString = "z. B. Website Relaunch"
        alert.accessoryView = input
        alert.addButton(withTitle: "Anlegen")
        alert.addButton(withTitle: "Abbrechen")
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
            title: "Spotlight-Suche (⌥Space)",
            action: #selector(toggleCommandCenter(_:)),
            keyEquivalent: ""
        )
        commandCenterItem.target = self
        viewMenu.addItem(commandCenterItem)
        self.commandCenterItem = commandCenterItem
        viewMenu.addItem(NSMenuItem.separator())

        let chooseBgItem = NSMenuItem(
            title: "Hintergrundbild wählen…",
            action: #selector(chooseBackground(_:)),
            keyEquivalent: ""
        )
        chooseBgItem.target = self
        viewMenu.addItem(chooseBgItem)

        let removeBgItem = NSMenuItem(
            title: "Hintergrundbild entfernen",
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
        let wallpaperMenuItem = NSMenuItem(title: "Pixel-Wallpaper", action: nil, keyEquivalent: "")
        wallpaperMenuItem.submenu = wallpaperMenu
        viewMenu.addItem(wallpaperMenuItem)

        let viewMenuItem = NSMenuItem()
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        let windowMenu = NSMenu(title: "Fenster")
        let newTerminalItem = NSMenuItem(
            title: "Neues Terminal",
            action: #selector(openTerminal(_:)),
            keyEquivalent: "t"
        )
        newTerminalItem.target = self
        windowMenu.addItem(newTerminalItem)
        let newBrowserItem = NSMenuItem(
            title: "Neuer Browser",
            action: #selector(openBrowser(_:)),
            keyEquivalent: "b"
        )
        newBrowserItem.keyEquivalentModifierMask = [.command]
        newBrowserItem.target = self
        windowMenu.addItem(newBrowserItem)
        let exitFocusItem = NSMenuItem(
            title: "Fokusmodus beenden",
            action: #selector(exitFocusMode(_:)),
            keyEquivalent: ""
        )
        exitFocusItem.target = self
        windowMenu.addItem(exitFocusItem)
        let arrangeItem = NSMenuItem(
            title: "Fenster automatisch anordnen",
            action: #selector(arrangeWindows(_:)),
            keyEquivalent: ""
        )
        arrangeItem.target = self
        windowMenu.addItem(arrangeItem)
        let resetCanvasItem = NSMenuItem(
            title: "Canvas zentrieren",
            action: #selector(resetCanvas(_:)),
            keyEquivalent: "0"
        )
        resetCanvasItem.keyEquivalentModifierMask = [.command]
        resetCanvasItem.target = self
        windowMenu.addItem(resetCanvasItem)
        let windowMenuItem = NSMenuItem()
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        let projektMenu = NSMenu(title: "Projekt")
        self.projektMenu = projektMenu
        let projektMenuItem = NSMenuItem()
        projektMenuItem.submenu = projektMenu
        mainMenu.addItem(projektMenuItem)

        let voiceMenu = NSMenu(title: "Voice")
        let item = NSMenuItem(
            title: "Sprechen (Control halten)",
            action: #selector(toggleDictation(_:)),
            keyEquivalent: "v"
        )
        item.keyEquivalentModifierMask = [.control, .shift, .command]
        item.target = self
        voiceMenu.addItem(item)
        dictationItem = item

        let grokItem = NSMenuItem(
            title: "Grok Voice starten (⌥⌘V)",
            action: #selector(toggleGrokRealtimeVoiceMenu(_:)),
            keyEquivalent: ""
        )
        grokItem.target = self
        voiceMenu.addItem(grokItem)
        grokRealtimeItem = grokItem
        let voiceMenuItem = NSMenuItem()
        voiceMenuItem.submenu = voiceMenu
        mainMenu.addItem(voiceMenuItem)

        NSApp.mainMenu = mainMenu
    }

    /// Reflect the push-to-talk state in the Voice menu (the only app-level
    /// listening indicator right now).
    private func updateDictationItem(listening: Bool) {
        guard let dictationItem else { return }
        dictationItem.title = listening
            ? "Hört zu – Control loslassen zum Senden"
            : "Sprechen (Control halten)"
        dictationItem.state = listening ? .on : .off
    }
}
