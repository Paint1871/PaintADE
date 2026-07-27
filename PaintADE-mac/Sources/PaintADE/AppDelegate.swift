import AppKit
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var config = AppConfig.load()
    private lazy var windowManager = WindowManager(config: config)
    private let commandBar = CommandBarController()
    private lazy var popup = CommandCenterPopup()
    private lazy var activityOverview = ActivityOverviewPanel()
    private var hotKey: HotKeyController?
    private var voice: VoiceCoordinator?
    private var bridgeServer: BridgeServer?
    private let audit = AuditRecorder()
    private var backgroundWindow: DesktopBackgroundWindow?
    private var dictationItem: NSMenuItem?
    private var removeBackgroundItem: NSMenuItem?
    private var commandCenterItem: NSMenuItem?
    private var projektMenu: NSMenu?
    private var didCreateWorkspace = false
    /// Finder / shell URL events can arrive before the full-screen workspace
    /// exists. Keep them until WindowManager and VoiceCoordinator are ready.
    private var pendingDesktopURLs: [URL] = []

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
            self?.backgroundWindow?.screen ?? NSScreen.main
        }
        windowManager.screenProvider = workspaceScreen
        commandBar.screenProvider = workspaceScreen
        popup.screenProvider = workspaceScreen
        activityOverview.screenProvider = workspaceScreen
        windowManager.onCanvasViewportChanged = { [weak self] viewport in
            self?.backgroundView?.setCanvasViewport(viewport)
        }
        backgroundView?.onCanvasPan = { [weak self] delta in
            self?.windowManager.panCanvas(by: delta)
        }
        backgroundView?.onCanvasMagnify = { [weak self] magnification in
            self?.windowManager.magnifyCanvas(by: magnification)
        }
        backgroundView?.setCanvasViewport(windowManager.currentCanvasViewport)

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
        commandBar.onOpenCommandCenter = { [weak self] in
            self?.popup.toggle()
        }
        commandBar.onOpenActivityOverview = { [weak self] in
            self?.activityOverview.toggle()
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
        commandBar.setYoloMode(config.confirmMode == "yolo")
        commandBar.setAutoArrangeMode(windowManager.currentAutoArrangeMode)
        windowManager.onCloseRequest = { [weak self] name in
            self?.confirmCloseAgent(named: name)
        }
        windowManager.onActivityChanged = { [weak self] in
            self?.activityOverview.refreshIfVisible()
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
        activityOverview.auditProvider = { [weak self] in
            self?.audit.recent ?? []
        }
        activityOverview.onFocusAgent = { [weak self] name in
            _ = self?.windowManager.focus(name: name)
        }
        commandBar.onEmptyCommit = { [weak self] in
            self?.popup.toggle()
        }

        let hotKey = HotKeyController()
        hotKey.onFire = { [weak self] in
            self?.popup.toggle()
        }
        self.hotKey = hotKey
        updateCommandCenterMenuShortcut(hotKey.registeredCombo)

        // Enter full-screen; the workspace is created once we are on the full-screen Space.
        DispatchQueue.main.async { [weak self] in
            self?.backgroundWindow?.toggleFullScreen(nil)
        }

        // Safety net: if full-screen does not complete, still show a usable workspace.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.ensureWorkspace()
        }
    }

    // Keep the app alive (the dock persists) even when all agent windows are closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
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
        // Create (or re-show) the workspace now that we are on the full-screen Space,
        // so the windows are born on the same Space as the background.
        ensureWorkspace()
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
            commandBar.positionAtBottom()
            commandBar.panel.orderFront(nil)
            windowManager.bringAllToFront()
        }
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
        } else {
            sourceIdentity = nil
        }

        guard let command = BridgeProtocol.Command(rawValue: request.cmd) else {
            return bridgeResponse(request, ok: false, error: .unknownCommand, message: "Unbekannter Befehl.", data: nil)
        }

        switch command {
        case .agent:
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

            // Dangerous first tasks still go through the app's confirmation
            // gate — token or not, the user stays in charge of risky input.
            // The expected-output field is gate-checked WITH the task: it is
            // typed into the terminal too (worker briefing).
            if let task, taskRequiresGate(task, expect: expect) {
                guard voice?.hasPendingConfirmation != true else {
                    return bridgeResponse(request, ok: false, error: .conflict, message: "Eine andere Sicherheitsabfrage wartet noch — es wurde nichts gesendet. Bitte kurz erneut versuchen.", data: nil)
                }
                let result = windowManager.spawnAgent(provider: provider, requestedName: name)
                voice?.dispatchBridgedTask(targetName: result.name, text: task, sourceName: sourceIdentity?.name, sourceAgentID: sourceIdentity?.agentID, expectedOutput: expect)
                return bridgeResponse(request, message: "\(result.name) gestartet — für die Aufgabe wurde eine Sicherheitsabfrage gestellt; sie entsteht erst bei Bestätigung.", data: agentLaunchData(result))
            }
            let result = windowManager.spawnAgent(provider: provider, requestedName: name, task: task, sourceAgentID: sourceIdentity?.agentID, expectedOutput: expect)
            let message = result.taskID != nil
                ? "\(result.name) gestartet, Aufgabe übergeben."
                : "\(result.name) gestartet."
            return bridgeResponse(request, message: message, data: agentLaunchData(result))

        case .task:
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
            if taskRequiresGate(text, expect: expect) {
                guard voice?.hasPendingConfirmation != true else {
                    return bridgeResponse(request, ok: false, error: .conflict, message: "Eine andere Sicherheitsabfrage wartet noch — es wurde nichts gesendet. Bitte kurz erneut versuchen.", data: nil)
                }
                voice?.dispatchBridgedTask(targetName: target.name, text: text, sourceName: sourceIdentity?.name, sourceAgentID: sourceIdentity?.agentID, expectedOutput: expect)
                return bridgeResponse(request, message: "Sicherheitsabfrage für Aufgabe an \(target.name) gestellt — die Aufgabe entsteht erst bei Bestätigung.", data: nil)
            }
            guard let task = windowManager.deliverTask(
                toIDOrName: target.id,
                text: text,
                sourceName: sourceIdentity?.name,
                sourceAgentID: sourceIdentity?.agentID,
                expectedOutput: expect
            ) else {
                return bridgeResponse(request, ok: false, error: .unavailable, message: "Aufgabe konnte nicht übergeben werden (Agent geschlossen oder CLI fehlt).", data: nil)
            }
            return bridgeResponse(request, message: "Aufgabe an \(target.name) gesendet.", data: taskData(task, fullText: false))

        case .agents:
            let records = windowManager.agentRecords()
            let rows: [[String: Any]] = records.map { record in
                var row: [String: Any] = [
                    "id": record.id,
                    "name": record.name,
                    "provider": record.providerID,
                    "state": record.state.rawValue,
                    "orchestrator": record.isOrchestrator,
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
            guard let id = cleanArg(request.args["id"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Task-ID fehlt.", data: nil)
            }
            guard let existing = windowManager.task(id: id) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Keine Aufgabe mit dieser ID.", data: nil)
            }
            guard mayReportOn(existing, as: authority) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Ziel-Agent oder der Orchestrator darf diese Aufgabe bestätigen.", data: nil)
            }
            guard let task = windowManager.acknowledgeTask(id: existing.id, actorName: authority.auditName) else {
                return taskTransitionFailure(request, id: existing.id)
            }
            return bridgeResponse(request, message: "Aufgabe bestätigt.", data: taskData(task, fullText: false))

        case .report:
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
            guard let task = windowManager.reportTask(id: existing.id, outcome: outcome, result: result, nextStep: next, actorName: authority.auditName) else {
                return taskTransitionFailure(request, id: existing.id)
            }
            return bridgeResponse(request, message: outcome == .done ? "Aufgabe erledigt." : "Aufgabe als fehlgeschlagen gemeldet.", data: taskData(task, fullText: false))

        case .block:
            guard let id = cleanArg(request.args["id"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Task-ID fehlt.", data: nil)
            }
            guard let existing = windowManager.task(id: id) else {
                return bridgeResponse(request, ok: false, error: .notFound, message: "Keine Aufgabe mit dieser ID.", data: nil)
            }
            guard mayReportOn(existing, as: authority) else {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Ziel-Agent oder der Orchestrator darf diese Aufgabe blockieren.", data: nil)
            }
            let rawReason = request.args["reason"]
            let reason = cleanArg(rawReason, max: 12_000)
            guard let reason else {
                let message = rawReason != nil ? "Grund zu lang (max. 12000 Zeichen)." : "Grund fehlt."
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: message, data: nil)
            }
            guard let task = windowManager.blockTask(id: existing.id, reason: reason, nextStep: cleanArg(request.args["next"], max: 2_000), actorName: authority.auditName) else {
                return taskTransitionFailure(request, id: existing.id)
            }
            return bridgeResponse(request, message: "Aufgabe als blockiert gemeldet.", data: taskData(task, fullText: false))

        case .retry:
            guard let id = cleanArg(request.args["id"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Task-ID fehlt.", data: nil)
            }
            if let existing = windowManager.task(id: id), !mayReportOn(existing, as: authority) {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Ziel-Agent oder der Orchestrator darf diese Aufgabe erneut senden.", data: nil)
            }
            guard let task = windowManager.retryTask(id: id, actorName: authority.auditName) else {
                if windowManager.task(id: id) == nil {
                    return bridgeResponse(request, ok: false, error: .notFound, message: "Keine Aufgabe mit dieser ID.", data: nil)
                }
                return bridgeResponse(request, ok: false, error: .conflict, message: "Aufgabe kann nicht erneut gesendet werden (falscher Status oder Agent geschlossen).", data: nil)
            }
            return bridgeResponse(request, message: "Aufgabe erneut an \(task.targetName) gesendet (Retry \(task.retryCount)).", data: taskData(task, fullText: false))

        case .cancel:
            guard let id = cleanArg(request.args["id"], max: 80) else {
                return bridgeResponse(request, ok: false, error: .invalidArgs, message: "Task-ID fehlt.", data: nil)
            }
            if let existing = windowManager.task(id: id), !mayReportOn(existing, as: authority) {
                return bridgeResponse(request, ok: false, error: .unauthorized, message: "Nur der Ziel-Agent oder der Orchestrator darf diese Aufgabe abbrechen.", data: nil)
            }
            guard let task = windowManager.cancelTask(id: id, actorName: authority.auditName) else {
                return taskTransitionFailure(request, id: id)
            }
            return bridgeResponse(request, message: "Aufgabe abgebrochen.", data: taskData(task, fullText: false))

        case .browser:
            guard didCreateWorkspace else { return workspaceStarting(request) }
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
            guard let researchID = windowManager.openBrowser(url: target, sourceName: sourceIdentity?.name) else {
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
            return bridgeResponse(request, message: "\(resolved) im Fokus.", data: nil)
        }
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
        if let taskID = result.taskID { data["taskID"] = taskID }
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
        // Re-anchor on every resize/display move, not only in ensureWorkspace.
        commandBar.positionAtBottom()
    }

    @objc private func toggleFullScreen(_ sender: Any?) {
        backgroundWindow?.toggleFullScreen(nil)
    }

    @objc private func toggleDictation(_ sender: Any?) {
        voice?.toggleDictation()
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

    @objc private func resetCanvas(_ sender: Any?) {
        windowManager.resetCanvas()
    }

    @objc private func toggleFocusedOrchestrator(_ sender: Any?) {
        guard let name = windowManager.lastFocused else {
            windowManager.speech.respond("Wähle zuerst einen Agenten aus.")
            return
        }
        if windowManager.toggleOrchestrator(named: name) == nil {
            windowManager.speech.respond("Ein normales Terminal kann kein Orchestrator sein.")
        }
    }

    private func updateCommandCenterMenuShortcut(_ registeredCombo: String) {
        guard let commandCenterItem else { return }
        commandCenterItem.title = "Spotlight-Suche (\(registeredCombo))"
        // Carbon owns this global shortcut. Registering the same equivalent in
        // the local menu delivered a second toggle while PaintADE was active.
        commandCenterItem.keyEquivalent = ""
        commandCenterItem.keyEquivalentModifierMask = []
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
        let orchestratorItem = NSMenuItem(
            title: "Aktuellen Agenten als Orchestrator umschalten",
            action: #selector(toggleFocusedOrchestrator(_:)),
            keyEquivalent: ""
        )
        orchestratorItem.target = self
        windowMenu.addItem(orchestratorItem)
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
