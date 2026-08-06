import AppKit

/// Small, human-readable hand-off envelope for user-originated delegation.
/// It deliberately carries only the source, a short correlation id and the
/// user's task — never an MCP manual or a second orchestration prompt.
enum DirectTaskEnvelope {
    static func make(source: String, taskID: String, text: String) -> String {
        let shortID = String(taskID.prefix(8))
        return "PaintADE-Aufgabe von \(source) [\(shortID)]:\n\(text)\nWenn nötig, delegiere selbst an weitere Agenten und melde danach das Ergebnis."
    }
}

/// Presentation policy for cards created by an already-running agent. A
/// background delegation must be visible in its own workspace without
/// stealing the user's active application/Space.
enum CanvasPresentation {
    static func shouldActivate(sourceAgentID: String?) -> Bool {
        sourceAgentID == nil
    }

    static func shouldActivate(sourceName: String?) -> Bool {
        sourceName == nil
    }

    static func shouldReplaceFocus(sourceAgentID: String?) -> Bool {
        shouldActivate(sourceAgentID: sourceAgentID)
    }
}

/// A delegated worker continues in the delegating agent's project. The
/// currently selected project is only a fallback for user-originated cards;
/// using it for a live agent creates cross-project writes after a switch.
enum SpawnWorkspace {
    static func resolve(sourceWorkspace: String?, currentProjectWorkspace: String?) -> String? {
        sourceWorkspace ?? currentProjectWorkspace
    }
}

/// Keeps the live-card collection shared so provider processes and peer
/// identities survive a project switch, while deciding which cards belong on
/// the currently selected project page. A nil workspace belongs only to the
/// no-project page; it must not leak into a selected project's page.
enum ProjectWindowScope {
    static func isVisible(workspace: String?, currentProjectPath: String?) -> Bool {
        guard let currentProjectPath else { return true }
        guard let workspace else { return false }
        return normalize(workspace).caseInsensitiveCompare(normalize(currentProjectPath)) == .orderedSame
    }

    private static func normalize(_ path: String) -> String {
        URL(fileURLWithPath: path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
            .precomposedStringWithCanonicalMapping
    }
}

/// Pure termination fan-out. Keeping the snapshot behavior outside AppKit
/// makes it regression-testable: card close callbacks are allowed to mutate
/// the live window collection while an app shutdown is in progress.
enum AppTerminationCleanup {
    static func closeAll<T>(_ items: [T], close: (T) -> Void) {
        for item in items { close(item) }
    }

    /// A stopped app cannot receive another worker report.  Preserve already
    /// terminal facts, but mark every still-open delivery as recoverable.
    static func recoveredTaskState(for state: TaskActivityState) -> TaskActivityState {
        state.isTerminal ? state : .interrupted
    }
}

/// Keeps the last real PaintADE workspace frame through the short interval in
/// which AppKit reports no screen while a full-screen Space changes. There is
/// deliberately no `NSScreen.main` fallback: that fallback sends a late card
/// to the wrong display.
struct WorkspaceFrameResolver {
    private(set) var lastKnown: NSRect?

    mutating func resolve(_ current: NSRect?) -> NSRect? {
        guard let current, current.width > 0, current.height > 0 else { return lastKnown }
        lastKnown = current
        return current
    }
}

/// Resolves a workspace display from its actual background-window frame when
/// AppKit temporarily (or, on some full-screen Spaces, persistently) reports
/// `window.screen == nil`. It deliberately returns nil for a frame that does
/// not overlap any connected display — guessing `NSScreen.main` would move
/// controls to the wrong workspace.
enum WorkspaceScreenGeometry {
    static func displayFrame(containing windowFrame: NSRect?, displays: [NSRect]) -> NSRect? {
        guard let windowFrame, windowFrame.width > 0, windowFrame.height > 0 else { return nil }
        let overlaps = displays
            .map { frame in (frame, frame.intersection(windowFrame)) }
            .map { ($0.0, $0.1.width * $0.1.height) }
            .filter { $0.1 > 0 }
        guard let best = overlaps.max(by: { $0.1 < $1.1 }) else { return nil }
        // A frame split evenly over two displays is not a trustworthy
        // workspace anchor. Avoid an accidental dependency on NSScreen's
        // enumeration order (which may put the primary display first).
        let equallyBest = overlaps.filter { abs($0.1 - best.1) < 0.5 }
        guard equallyBest.count == 1 else { return nil }
        return best.0
    }
}

/// Pure, deterministic window geometry. Keeping this separate from AppKit
/// window ownership makes every arrangement testable without launching UI.
enum WindowLayout {
    /// Shared layout entry point for the two kinds of cards that live on the
    /// PaintADE canvas. Keeping the combined count here prevents callers from
    /// accidentally laying out agents while leaving browser cards behind.
    static func frames(agentCount: Int, browserCount: Int, canvas: NSRect, gap: CGFloat = 20) -> [NSRect] {
        frames(count: max(0, agentCount) + max(0, browserCount), canvas: canvas, gap: gap)
    }

    /// Fleet-style tiles: leave wallpaper breathing room instead of stretching
    /// two full-height slabs across the workspace.
    static func frames(count: Int, canvas: NSRect, gap: CGFloat = 20) -> [NSRect] {
        guard count > 0 else { return [] }
        let halfWidth = (canvas.width - gap) / 2
        func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSRect {
            NSRect(x: x, y: y, width: width, height: height).integral
        }
        func centeredPair(tileW: CGFloat, tileH: CGFloat) -> [NSRect] {
            let totalW = tileW * 2 + gap
            let originX = canvas.minX + max(0, (canvas.width - totalW) / 2)
            let originY = canvas.minY + max(0, (canvas.height - tileH) / 2)
            return [
                rect(originX, originY, tileW, tileH),
                rect(originX + tileW + gap, originY, tileW, tileH),
            ]
        }

        switch count {
        case 1:
            let width = min(canvas.width, max(minWindowSize.width, canvas.width * 0.56))
            let height = min(canvas.height, max(minWindowSize.height, canvas.height * 0.62))
            return [rect(canvas.midX - width / 2, canvas.midY - height / 2, width, height)]
        case 2:
            let tileW = min(halfWidth * 0.94, max(minWindowSize.width, canvas.width * 0.42))
            let tileH = min(max(minWindowSize.height, canvas.height * 0.64), canvas.height * 0.72)
            return centeredPair(tileW: tileW, tileH: tileH)
        case 3:
            // One primary + two stacked side tiles, all inset from canvas edges.
            let inset: CGFloat = max(8, gap * 0.5)
            let usable = canvas.insetBy(dx: inset, dy: inset)
            let primaryWidth = (usable.width - gap) * 0.54
            let sideWidth = usable.width - primaryWidth - gap
            let sideHeight = (usable.height - gap) / 2
            return [
                rect(usable.minX, usable.minY, primaryWidth, usable.height),
                rect(usable.minX + primaryWidth + gap, usable.minY + sideHeight + gap, sideWidth, sideHeight),
                rect(usable.minX + primaryWidth + gap, usable.minY, sideWidth, sideHeight),
            ]
        case 4:
            let inset: CGFloat = max(8, gap * 0.5)
            let usable = canvas.insetBy(dx: inset, dy: inset)
            let cellW = (usable.width - gap) / 2
            let cellH = (usable.height - gap) / 2
            return [
                rect(usable.minX, usable.minY + cellH + gap, cellW, cellH),
                rect(usable.minX + cellW + gap, usable.minY + cellH + gap, cellW, cellH),
                rect(usable.minX, usable.minY, cellW, cellH),
                rect(usable.minX + cellW + gap, usable.minY, cellW, cellH),
            ]
        default:
            let columns = Int(ceil(sqrt(Double(count))))
            let rows = Int(ceil(Double(count) / Double(columns)))
            let inset: CGFloat = max(6, gap * 0.4)
            let usable = canvas.insetBy(dx: inset, dy: inset)
            let width = (usable.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
            let height = (usable.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
            return (0..<count).map { index in
                let row = index / columns
                let column = index % columns
                return rect(
                    usable.minX + CGFloat(column) * (width + gap),
                    usable.maxY - CGFloat(row + 1) * height - CGFloat(row) * gap,
                    width,
                    height
                )
            }
        }
    }
}

/// A temporary presentation layout for voice- or launcher-driven focus.
///
/// The first frame belongs to the selected live card. The right side is a
/// deliberately narrow navigation rail; it contains names and status only,
/// never terminal pixels. The rail width is capped so it cannot grow into a
/// second wall of miniature cards on wide displays.
enum FocusLayout {
    struct Metrics {
        let primary: NSRect
        let rail: NSRect
    }

    static func metrics(count: Int, canvas: NSRect, gap: CGFloat = 18) -> Metrics? {
        guard count > 0 else { return nil }

        let usable = canvas.insetBy(dx: 22, dy: 22)
        func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSRect {
            NSRect(x: x, y: y, width: max(1, width), height: max(1, height)).integral
        }

        if count == 1 {
            let width = min(usable.width, max(minWindowSize.width, usable.width * 0.76))
            let height = min(usable.height, max(minWindowSize.height, usable.height * 0.88))
            return Metrics(
                primary: rect(usable.midX - width / 2, usable.midY - height / 2, width, height),
                rail: .zero
            )
        }

        // The rail is intentionally capped. At a normal 16:9 workspace this
        // is roughly 250–300pt: enough for names and provider labels, never
        // enough room for a distracting second terminal wall.
        let maximumRailWidth = max(1, usable.width - gap - 160)
        let railWidth = min(maximumRailWidth, min(320, max(236, usable.width * 0.22)))
        let primaryWidth = max(1, usable.width - railWidth - gap)
        let primary = rect(usable.minX, usable.minY, primaryWidth, usable.height)
        let rail = rect(primary.maxX + gap, usable.minY, railWidth, usable.height)
        return Metrics(primary: primary, rail: rail)
    }

    /// Returns deterministic row-sized frames for geometry tests and callers
    /// that still need one rectangle per agent. The actual focus UI uses only
    /// `metrics`; `FocusAgentRail` owns the scrollable row content.
    static func frames(count: Int, canvas: NSRect, gap: CGFloat = 18) -> [NSRect] {
        guard let metrics = metrics(count: count, canvas: canvas, gap: gap) else { return [] }
        guard count > 1 else { return [metrics.primary] }

        let peerCount = count - 1
        let rowGap = min(8, max(2, gap * 0.35))
        let rowHeight = max(1, (metrics.rail.height - CGFloat(peerCount - 1) * rowGap) / CGFloat(peerCount))
        var result = [metrics.primary]
        result.reserveCapacity(count)
        for index in 0..<peerCount {
            let y = metrics.rail.maxY - CGFloat(index + 1) * rowHeight - CGFloat(index) * rowGap
            result.append(NSRect(
                x: metrics.rail.minX,
                y: y,
                width: metrics.rail.width,
                height: rowHeight
            ).integral)
        }
        return result
    }
}

final class WindowManager {
    private var windows: [AgentWindowController] = []
    private var browserWindows: [BrowserWindowController] = []
    private var nameIndex = 0
    /// Every assigned task needs an explicit worker acknowledgement. Timers
    /// live at the manager level because subsequent tasks (not just the
    /// launch task) use the same MCP inbox contract.
    private var taskReceiptTimeouts: [String: DispatchWorkItem] = [:]
    private let taskReceiptTimeoutInterval: TimeInterval = 90
    private let store = SessionStore()
    let speech: SpeechFeedback

    /// Hot-reload TTS engines after Settings key/engine changes.
    func applySpeechConfig(_ config: AppConfig) {
        speech.reconfigure(with: config)
    }
    private var saveWorkItem: DispatchWorkItem?
    /// Feature flag: when false (default) the shared canvas camera is pinned
    /// to identity — pan/pinch gestures become no-ops and world frames project
    /// 1:1 to screen space, so the desktop behaves as a plain arrangement
    /// surface. The full CanvasViewport/CanvasTransform machinery is kept for
    /// a future re-enable; only the live navigation is disabled.
    private let canvasNavigationEnabled: Bool
    private var canvasViewport: CanvasViewport
    private var orchestratorName: String?
    private var autoArrangeMode: AutoArrangeMode
    private var agentPermissionMode: AgentPermissionMode
    private var taskActivities: [TaskActivity] = []
    /// Session registry: stable id → live agent facts. Closed agents leave
    /// the registry; their persisted window id survives for restore.
    private var agentRegistry: [String: AgentRecord] = [:]
    /// Capability registry: per-card agent tokens (SHA256-keyed, in-memory,
    /// per-launch). Provider cards only — plain terminals stay user-equal.
    let agentCapabilities = BridgeAgentRegistry()
    /// The run model owner (runs, event trail, decisions, derived status).
    /// IUO: constructed at the end of init; always present by the time any
    /// handler touches it (bind with `!` at the use site, never `let x =`).
    private(set) var runCenter: RunCenter!
    /// Run limits snapshot source (clamped at config load; a started run
    /// snapshots these into its own row — mid-run edits never move it).
    private let runLimits: RunLimits
    /// Canonical geometry. Native window frames are projections through the
    /// active camera, never the long-term source of Canvas truth.
    private var agentWorldFrames: [ObjectIdentifier: NSRect] = [:]
    private var browserWorldFrames: [ObjectIdentifier: NSRect] = [:]
    /// Scaled overview representations. Their source NSWindows stay alive
    /// but hidden, so PTYs/WebViews never receive a geometry resize merely
    /// because the user navigated the canvas.
    private var agentOverviewProxies: [ObjectIdentifier: CanvasOverviewProxy] = [:]
    private var browserOverviewProxies: [ObjectIdentifier: CanvasOverviewProxy] = [:]
    /// Coalesce high-frequency terminal chunks / browser navigation into one
    /// overview refresh. A miniature is allowed to be visually delayed, but
    /// never indefinitely frozen while its real card keeps working.
    private var agentOverviewRefreshes: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var browserOverviewRefreshes: [ObjectIdentifier: DispatchWorkItem] = [:]
    /// Focus mode uses one compact navigation surface instead of one proxy
    /// window per peer. The timer only refreshes tiny status dots while the
    /// rail is visible; it never snapshots terminal content.
    private var focusAgentRail: FocusAgentRail?
    private var focusRailRefreshTimer: Timer?
    private var isApplyingCanvasProjection = false
    /// Temporary presentation state. The canonical world frames remain
    /// untouched while focus mode is active so leaving it restores the exact
    /// user layout instead of persisting a transient spotlight arrangement.
    private var focusedTarget: FocusRailTarget?
    private var isApplyingTransientPresentation = false

    var isFocusModeActive: Bool { focusedTarget != nil }

    private let layoutMargin: CGFloat = 32
    private let layoutGap: CGFloat = 22
    /// Leaves visual breathing room above the compact command bar.
    private let layoutBottomInset: CGFloat = 72

    /// Lightweight board orchestration (product path when heavy runs parked).
    private(set) var boardCenter = BoardCenter()
    /// When false, RunCenter.tick/nudge stay dormant (design: heavyRunsEnabled).
    private(set) var heavyRunsEnabled: Bool = false
    /// Result-command re-ping timers keyed by assignmentId (one per open assign).
    var boardReminderWorkItems: [String: DispatchWorkItem] = [:]
    static let boardReminderDelay: TimeInterval = 8 * 60

    init(config: AppConfig) {
        speech = SpeechFeedback(config: config)
        canvasNavigationEnabled = config.canvasNavigationEnabled
        heavyRunsEnabled = config.heavyRunsEnabled
        // v1: archive any prior board so agent tokens never mismatch restored rows.
        boardCenter.archiveActiveIfAny()
        // When canvas navigation is frozen, force an identity camera (offset
        // zero, zoom 1×) regardless of any persisted pan/zoom, so native
        // windows map 1:1 to screen space. Re-enabling the flag restores the
        // saved navigation state on the next launch.
        canvasViewport = canvasNavigationEnabled
            ? CanvasViewport(
                offset: NSPoint(x: config.canvasOffsetX, y: config.canvasOffsetY),
                zoom: CGFloat(config.canvasZoom)
            )
            : CanvasViewport()
        orchestratorName = config.orchestratorName
        autoArrangeMode = config.autoArrangeMode
        agentPermissionMode = config.agentPermissionMode
        runLimits = config.runLimits
        loadProjectsState()
        taskActivities = store.loadTaskActivities()
        // A restart kills every PTY: tasks still awaiting a report will never
        // receive one. Mark them interrupted (retry stays possible) instead
        // of carrying zombie "assigned" rows into the new session. This runs
        // BEFORE the run center loads, so suspended runs see honest facts.
        let now = Date()
        var revived = false
        for index in taskActivities.indices where taskActivities[index].state == .assigned
            || taskActivities[index].state == .acknowledged {
            taskActivities[index].state = .interrupted
            taskActivities[index].updatedAt = now
            revived = true
        }
        if revived { store.saveTaskActivities(taskActivities) }

        runCenter = RunCenter(
            store: store,
            audit: { [weak self] event in self?.auditEvent?(event) },
            tasksProvider: { [weak self] in self?.taskActivities ?? [] },
            failStaleTask: { [weak self] taskID, reason in
                self?.transitionTask(id: taskID, to: .failed, actor: .app) { task in
                    task.result = reason
                    task.resultOrigin = .appDeliveryFailure
                }
            }
        )
        runCenter.onChanged = { [weak self] in self?.onActivityChanged?() }
        runCenter.orchestratorProbe = { [weak self] in
            guard let self, let orchestrator = self.windows.first(where: { $0.isOrchestrator }) else { return nil }
            let moment = Date()
            return RunCenter.OrchestratorProbe(
                activity: orchestrator.recorder.activity(now: moment),
                silence: orchestrator.recorder.lastOutputAt.map { moment.timeIntervalSince($0) },
                lastLine: orchestrator.recorder.lastLine,
                agentID: orchestrator.agentID
            )
        }
        runCenter.typeToOrchestrator = { [weak self] text in
            guard let orchestrator = self?.windows.first(where: { $0.isOrchestrator }) else { return false }
            return orchestrator.sendInput(TerminalInput.submitting(text))
        }
        runCenter.speakLine = { [weak self] line in self?.speech.respond(line) }
        runCenter.pendingConfirmationActive = { [weak self] in self?.voicePendingConfirmation?() ?? false }
        runCenter.applyRelaunch()
        _ = runCenter.pruneFinishedRunEvents()
    }

    /// Wired by the app shell: whether a confirmation is pending (the nudge
    /// pump must not talk over an open question).
    var voicePendingConfirmation: (() -> Bool)?
    /// Live (confirmMode, agentPermissionMode) for the run security-drift
    /// flag — the run snapshots at start; live values come from the shell.
    var liveSecurityLevels: (() -> (String, String))?

    /// Project list / current project changed — refresh menus + bar label.
    var onProjectsChanged: (() -> Void)?
    /// The app shell owns the confirmation UI for a user clicking a window's X.
    var onCloseRequest: ((String) -> Void)?
    /// Drives the matching background grid as the native terminal windows
    /// move through the shared canvas coordinate space.
    var onCanvasViewportChanged: ((CanvasViewport) -> Void)?
    /// All floating UI follows the desktop/full-screen display rather than
    /// accidentally jumping to `NSScreen.main` on a multi-display setup.
    var screenProvider: (() -> NSScreen?)?
    /// Physical window anchor for agent cards. Unlike an active-Space move,
    /// parent-child ownership keeps background delegations in PaintADE's own
    /// full-screen Space when the user is currently on another monitor.
    var workspaceWindowProvider: (() -> NSWindow?)?
    /// A spawn may arrive while the full-screen window is between Spaces and
    /// AppKit momentarily reports no screen. Keep the actual workspace frame
    /// rather than silently moving the card to the primary display.
    private var workspaceFrameResolver = WorkspaceFrameResolver()
    /// Lets the lightweight activity overview refresh while it is visible.
    var onActivityChanged: (() -> Void)?
    /// User-facing delegations are surfaced separately from agent-to-agent
    /// inbox traffic so the Buddy can animate the actual dispatch.
    var onUserTaskDispatched: ((TaskActivity) -> Void)?
    /// Fired once a direct task envelope has physically reached the provider
    /// composer and the task can move from assigned to acknowledged.
    var onUserTaskDeliveryChanged: ((TaskActivity, Bool) -> Void)?
    /// Called when an image is dropped into an agent terminal. The app shell
    /// owns artifact storage and task delivery; WindowManager only routes the
    /// event from the correct card.
    var onImageDropped: ((AgentWindowController, URL) -> Bool)?
    /// Compact, content-free audit trail (wired to the app's AuditRecorder).
    var auditEvent: ((AuditEvent) -> Void)?

    private(set) var projects: [Project] = []
    private(set) var currentProject: Project?
    /// New windows open inside the current project's folder.
    private var effectiveWorkspace: String? { currentProject?.path }

    /// All controllers stay alive across project switches. Only cards whose
    /// launch workspace belongs to the selected project participate in the
    /// current page's canvas, layout and normal presentation.
    private var currentProjectWindows: [AgentWindowController] {
        windows.filter { controller in
            ProjectWindowScope.isVisible(
                workspace: controller.workspace,
                currentProjectPath: currentProject?.path
            )
        }
    }

    private func isInCurrentProject(_ controller: AgentWindowController) -> Bool {
        ProjectWindowScope.isVisible(
            workspace: controller.workspace,
            currentProjectPath: currentProject?.path
        )
    }

    /// The most recently opened or focused window — the target for pronoun
    /// commands like "sag ihm, er soll …".
    private(set) var lastFocused: String?
    /// Browser-specific focus memory for Realtime Voice references such as
    /// "schließ den Browser". Kept separate so agent target semantics stay
    /// unchanged.
    private(set) var lastFocusedBrowserID: String?
    var currentAutoArrangeMode: AutoArrangeMode { autoArrangeMode }
    var currentAgentPermissionMode: AgentPermissionMode { agentPermissionMode }

    /// Existing sessions retain their own launch behavior. This is a default
    /// only for cards opened after the setting is changed.
    func setAgentPermissionMode(_ mode: AgentPermissionMode) {
        agentPermissionMode = mode
        auditEvent?(AuditEvent(action: "yolo.provider", source: "user", target: "", outcome: mode.rawValue, detail: "CLI-Berechtigungen neue Fenster"))
    }

    /// Restore the persisted desktop layout, or open two default agents on first launch.
    func restoreOrCreateDefaults() {
        let stored = store.loadWindows()
        if stored.isEmpty {
            openWindow(for: providers[0]) // Codex / Chase
            openWindow(for: providers[1]) // Claude / Marshall
            // First launch gets a helpful team layout once. After that, the
            // canvas camera is never changed implicitly by open/close events.
            arrangeWindows()
            restoreBrowsers()
            saveNow()
            return
        }
        for sw in stored {
            // Provider.resolve so persisted 'terminal' rows restore as plain
            // shells, not silently as the first provider.
            guard let provider = Provider.resolve(id: sw.providerID) ?? providers.first else {
                continue
            }
            // Legacy rows without a stored id get a fresh one; the next save
            // persists it so the id is stable from then on.
            let agentID = sw.id ?? UUID().uuidString
            // Restore with the STORED workspace — after a mid-session project
            // switch + relaunch every window returns to the folder it ran in.
            let controller = makeController(provider: provider, name: sw.name, agentID: agentID, workspace: sw.workspace)
            registerAgent(controller, state: .created)
            windows.append(controller)
            // Clamp to the minimum size so a stale or hand-edited frame can
            // never restore an unusably small window.
            let legacyFrame = NSRect(
                x: sw.x,
                y: sw.y,
                width: max(minWindowSize.width, sw.width),
                height: max(minWindowSize.height, sw.height)
            )
            let world = worldFrame(from: sw, legacyFrame: legacyFrame)
            agentWorldFrames[ObjectIdentifier(controller)] = world
            let belongsToCurrentProject = isInCurrentProject(controller)
            controller.show(
                frame: displayFrame(for: world),
                activate: belongsToCurrentProject
            )
            if !belongsToCurrentProject {
                controller.window.orderOut(nil)
            }
        }
        nameIndex = windows.count
        if let orchestratorName,
           !windows.contains(where: { $0.name.caseInsensitiveCompare(orchestratorName) == .orderedSame }) {
            self.orchestratorName = nil
            persistOrchestratorName()
        }
        // F3: restored crown badge must rebind board lead + wake (session was archived).
        rebindBoardLeadAfterRestore()
        restoreBrowsers()
        // A session can contain cards from several projects. Restore their
        // PTYs all at once, but only present the selected project's cards.
        applyWorldFrames()
        // The last-restored window is the key window — a sensible default
        // target for pronoun commands ("sag ihm …") right after launch.
        lastFocused = currentProjectWindows.last?.name
    }

    /// After layout restore: if a card is orchestrator, start a board session,
    /// set lead on meta, and deliver BoardLeadWake (badge alone is not enough).
    private func rebindBoardLeadAfterRestore() {
        guard !heavyRunsEnabled else { return }
        guard let lead = windows.first(where: { $0.isOrchestrator }),
              BoardProviders.isBoardCapable(lead.provider.id) else { return }
        ensureBoardSession()
        boardCenter.setLead(agentID: lead.agentID, name: lead.name)
        deliverBoardLeadWake(to: lead)
        speech.respond("\(lead.name) ist Lead — Board-Briefing wird zugestellt.")
    }

    @discardableResult
    func openWindow(for provider: Provider, requestedName: String? = nil) -> String {
        // UI opens have no first task and therefore cannot fail the MCP
        // preflight. Keep a stable fallback for defensive completeness.
        spawnAgent(provider: provider, requestedName: requestedName)?.name
            ?? requestedName
            ?? provider.label
    }

    /// The protocol-level spawn used by the bridge: returns the REAL id, the
    /// REAL (possibly de-duplicated) name, the launch state, and — when a
    /// first task was included — its task id. Voice/UI callers keep using
    /// `openWindow`, which delegates here.
    @discardableResult
    func spawnAgent(
        provider: Provider,
        requestedName: String?,
        task: String? = nil,
        sourceAgentID: String? = nil,
        expectedOutput: String? = nil,
        spawnDepth: Int = 0,
        runID: String? = nil,
        required: Bool = true,
        planEntryID: String? = nil,
        actor: RunActor = .user
    ) -> AgentLaunchResult? {
        let base: String
        if let requestedName, !requestedName.trimmingCharacters(in: .whitespaces).isEmpty {
            base = requestedName.trimmingCharacters(in: .whitespaces)
        } else if provider.isPlainShell {
            // Plain shells don't draw from the agent callsign pool — names
            // double as STT vocabulary and shouldn't label dumb terminals.
            base = "Terminal"
        } else {
            base = namePool[nameIndex % namePool.count]
            nameIndex += 1
        }
        let name = uniqueName(base)

        let sourceWorkspace = sourceAgentID.flatMap { agentRegistry[$0]?.workspace }
        let workspace = SpawnWorkspace.resolve(
            sourceWorkspace: sourceWorkspace,
            currentProjectWorkspace: effectiveWorkspace
        )
        let controller = makeController(provider: provider, name: name, agentID: UUID().uuidString, workspace: workspace)
        let hasInitialTask = task?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        // First delivery must meet the same verified-capability requirement
        // as later assignments.  In particular, Gemini's workspace lease is
        // acquired here, before a card, task row, or task ID exists.
        guard !hasInitialTask || controller.canReceiveMCPTaskDelivery() else {
            discardUnshownController(controller)
            return nil
        }
        // A spawn that explicitly carries work is one operation from the
        // caller's perspective. Construct the durable task fact before the
        // card enters any registries or can become visible; if the run became
        // ineligible in the meantime, fail the whole spawn rather than
        // creating a task-less worker that the lead could mistake for a
        // successful delegation.
        let initialTask: TaskActivity?
        if let task, !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let assigned = makeAssignedTask(
                for: controller,
                text: task,
                sourceName: sourceAgentID.flatMap { agentRegistry[$0]?.name },
                sourceAgentID: sourceAgentID,
                expectedOutput: expectedOutput,
                runID: runID,
                depth: spawnDepth,
                required: required,
                planEntryID: planEntryID
            ) else {
                discardUnshownController(controller)
                return nil
            }
            initialTask = assigned
        } else {
            initialTask = nil
        }
        registerAgent(controller, state: .created, depth: spawnDepth)
        windows.append(controller)
        // After a board session exists, voice/UI opens auto-register idle workers.
        autoRegisterBoardWorkerIfNeeded(controller)

        let currentCardCount = currentCanvasCards.count
        let initialFrame: NSRect
        switch autoArrangeMode {
        case .manual, .automatic:
            initialFrame = spawnCanvasFrame(size: controller.window.frame.size, index: max(0, currentCardCount - 1))
        case .newCards:
            initialFrame = arrangedWorldFrames(count: currentCardCount).last.map { displayFrame(for: $0) }
                ?? spawnCanvasFrame(size: controller.window.frame.size, index: max(0, currentCardCount - 1))
        }
        let world = worldFrame(for: initialFrame)
        agentWorldFrames[ObjectIdentifier(controller)] = world

        // Queue the task-free wake-up only after the card's place on the
        // canvas is determined, but always persist its task/audit/run fact
        // before `show()` can start a provider process.
        if let initialTask {
            controller.queueInitialTaskWakeup(taskID: initialTask.id)
            recordAssignedTask(initialTask, to: controller, actor: actor)
        }
        let belongsToCurrentProject = isInCurrentProject(controller)
        let shouldActivate = belongsToCurrentProject
            && CanvasPresentation.shouldActivate(sourceAgentID: sourceAgentID)
        controller.show(frame: displayFrame(for: world), activate: shouldActivate)
        if !belongsToCurrentProject {
            // A delegated agent may be created in a background project's page.
            // Its PTY starts and keeps running, but the card stays off the
            // current page until that project is selected.
            controller.window.orderOut(nil)
        }
        if isFocusModeActive {
            applyFocusPresentation(animated: true)
        } else {
            if usesCanvasOverview { applyWorldFrames() }
            if autoArrangeMode == .automatic { arrangeWindows() }
        }
        saveNow()
        // Background delegation must not rewrite the target behind pronouns
        // such as "sag ihm …" or influence automatic lead selection.
        if CanvasPresentation.shouldReplaceFocus(sourceAgentID: sourceAgentID) { lastFocused = name }
        onActivityChanged?()
        speech.speak("\(name) gestartet")

        let taskID = initialTask?.id
        let result = AgentLaunchResult(
            agentID: controller.agentID,
            name: name,
            providerID: provider.id,
            state: agentRegistry[controller.agentID]?.state ?? .created,
            taskID: taskID
        )
        auditEvent?(AuditEvent(
            action: "agent.spawned",
            source: sourceAgentID.flatMap { agentRegistry[$0]?.name } ?? "user",
            target: name,
            outcome: "created",
            detail: provider.id
        ))
        return result
    }

    private func registerAgent(_ controller: AgentWindowController, state: AgentLaunchState, depth: Int = 0) {
        agentRegistry[controller.agentID] = AgentRecord(
            id: controller.agentID,
            name: controller.name,
            providerID: controller.provider.id,
            state: state,
            failureReason: nil,
            isOrchestrator: controller.isOrchestrator,
            workspace: controller.workspace,
            createdAt: Date(),
            readyAt: nil,
            depth: depth
        )
    }

    /// Suffix duplicate names ("Chase" -> "Chase 2") so every open window can
    /// be addressed unambiguously by voice.
    private func uniqueName(_ name: String) -> String {
        let taken = Set(windows.map { $0.name.lowercased() })
        guard taken.contains(name.lowercased()) else { return name }
        var suffix = 2
        while taken.contains("\(name.lowercased()) \(suffix)") { suffix += 1 }
        return "\(name) \(suffix)"
    }

    private func makeController(provider: Provider, name: String, agentID: String, workspace: String?) -> AgentWindowController {
        let controller = AgentWindowController(
            provider: provider,
            name: name,
            agentID: agentID,
            workspace: workspace,
            permissionMode: agentPermissionMode
        )
        controller.attachToWorkspaceAnchor(workspaceWindowProvider?())
        controller.setCanvasZoom(canvasViewport.zoom)
        controller.onClose = { [weak self] c in self?.remove(c) }
        controller.onCloseRequest = { [weak self] c in self?.requestClose(c) }
        controller.onImageDrop = { [weak self] controller, url in
            self?.onImageDropped?(controller, url) ?? false
        }
        controller.onFrameChanged = { [weak self] changed in
            guard let self else { return }
            if !self.isApplyingCanvasProjection,
               !self.isApplyingTransientPresentation,
               !self.isFocusModeActive {
                self.agentWorldFrames[ObjectIdentifier(changed)] = self.worldFrame(for: changed.window)
            }
            self.scheduleSave()
        }
        controller.onVisualContentChanged = { [weak self] changed in
            self?.scheduleOverviewRefresh(for: changed)
        }
        controller.onDidBecomeKey = { [weak self] c in
            self?.lastFocused = c.name
        }
        controller.onLaunchStateChanged = { [weak self] state in
            self?.agentBecame(controller, state: state)
        }
        controller.onProviderUnavailable = { [weak self] c in
            self?.failOpenTasks(of: c, reason: "CLI fehlt")
            self?.speech.respond("\(c.name): Die \(c.provider.label)-CLI fehlt. Wartende Aufgaben wurden nicht gesendet.")
        }
        controller.onPendingInputTimedOut = { [weak self] controller, taskIDs in
            for taskID in taskIDs {
                controller.settleInitialTaskReceipt(taskID: taskID)
            }
            self?.failQueuedTasks(taskIDs, reason: "CLI wurde nicht rechtzeitig eingabebereit; Aufgabe nicht zugestellt.")
        }
        controller.onBoardAssignmentTimedOut = { [weak self] controller, assignmentIDs in
            self?.handleBoardAssignmentTimeouts(controller: controller, assignmentIDs: assignmentIDs)
        }
        controller.onBoardLeadWakeTimedOut = { [weak self] controller in
            self?.handleBoardLeadWakeTimeout(controller: controller)
        }
        controller.onBoardDeliveryFlushed = { [weak self] controller, assignmentId, leadWake in
            self?.handleBoardDeliveryFlushed(controller: controller, assignmentId: assignmentId, leadWake: leadWake)
        }
        controller.onPeerDeliveryFlushed = { [weak self] _, messageID, delivered in
            DispatchQueue.main.async {
                self?.handlePeerDeliveryReceipt(messageID: messageID, delivered: delivered)
            }
        }
        controller.onDirectTaskInputFlushed = { [weak self] controller, taskID in
            DispatchQueue.main.async {
                self?.handleDirectTaskInputFlushed(controller: controller, taskID: taskID)
            }
        }
        controller.onBoardUserResultRequest = { [weak self] controller, status in
            self?.promptUserBoardResult(controller: controller, status: status)
        }
        controller.onRunWakeupTimedOut = { [weak self] controller, runID in
            guard let self else { return }
            let reason = "Orchestrator \(controller.name) wurde nicht eingabebereit; MCP-Run-Wakeup nicht zugestellt."
            guard self.runCenter.run(id: runID)?.orchestratorAgentID == controller.agentID else { return }
            controller.settleRunWakeupReceipt(runID: runID)
            guard self.runCenter.failRun(runID, reason: reason, actor: .app) != nil else { return }
            self.speech.respond("\(controller.name): Der Run wurde nicht zugestellt und beendet.")
        }
        controller.onRunWakeupControlFailed = { [weak self] controller, runID in
            guard let self,
                  self.runCenter.run(id: runID)?.orchestratorAgentID == controller.agentID else { return }
            let reason = "OpenCode-Steuerkanal für Orchestrator \(controller.name) nicht erreichbar; MCP-Run-Wakeup nicht zugestellt."
            guard self.runCenter.failRun(runID, reason: reason, actor: .app) != nil else { return }
            self.speech.respond("\(controller.name): Der lokale OpenCode-Steuerkanal war nicht erreichbar; Run beendet.")
        }
        controller.onRunWakeupReceiptTimedOut = { [weak self] controller, runID in
            guard let self,
                  self.runCenter.run(id: runID)?.orchestratorAgentID == controller.agentID else { return }
            let reason = "Orchestrator \(controller.name) hat den MCP-Run-Wakeup nicht bestätigt; Run nicht gestartet."
            guard self.runCenter.failRun(runID, reason: reason, actor: .app) != nil else { return }
            self.speech.respond("\(controller.name): Der Run wurde nicht per MCP bestätigt und beendet.")
        }
        controller.onInitialTaskReceiptTimedOut = { [weak self] _, taskID in
            self?.failInitialTaskWithoutReceipt(taskID)
        }
        controller.onWorkspaceMCPUnavailable = { [weak self] controller, taskID in
            self?.failInitialTaskWithoutReceipt(
                taskID,
                reason: "PaintADE MCP ist im Workspace nicht verfügbar; Aufgabe wurde nicht an \(controller.name) übergeben."
            )
            self?.speech.respond("\(controller.name): PaintADE MCP ist im Workspace nicht verfügbar. Die Aufgabe wurde nicht gesendet.")
        }
        // Provider cards authenticate with their own per-card capability —
        // never with the user token, never self-asserted. Plain shells get
        // no identity vars and act as the user via session.json.
        if !provider.isPlainShell {
            let isOrchestratorCard = orchestratorName.map { $0.caseInsensitiveCompare(name) == .orderedSame } ?? false
            controller.agentToken = agentCapabilities.register(agentID: agentID, name: name, isOrchestrator: isOrchestratorCard)
        }
        if let orchestratorName,
           orchestratorName.caseInsensitiveCompare(name) == .orderedSame {
            controller.setOrchestrator(true)
        }
        return controller
    }

    /// `makeController` mints a per-card capability before a controller is
    /// registered. Any pre-show refusal must revoke it immediately: no PTY
    /// received the token, so keeping it would only leave an unreachable
    /// authority entry behind for the rest of the app session.
    private func discardUnshownController(_ controller: AgentWindowController) {
        controller.discardBeforeShowing()
        agentCapabilities.revoke(agentID: controller.agentID)
    }

    private func agentBecame(_ controller: AgentWindowController, state: AgentLaunchState) {
        guard var record = agentRegistry[controller.agentID] else { return }
        // Terminal observations are best effort; a terminal state is final
        // for the session.
        guard record.state != .failed else { return }
        record.state = state
        if state == .ready { record.readyAt = Date() }
        if state == .failed { record.failureReason = "\(controller.provider.label)-CLI fehlt" }
        agentRegistry[controller.agentID] = record
        if state == .failed {
            auditEvent?(AuditEvent(action: "agent.failed", source: controller.name, target: controller.name, outcome: "failed", detail: controller.provider.id))
        }
        onActivityChanged?()
    }

    /// A capability-authenticated MCP call from a card is stronger evidence
    /// of readiness than terminal chrome: the bundled helper could only have
    /// been discovered and executed by that live provider process. This
    /// closes the window where a worker has already claimed/reported work but
    /// still appears as `created` merely because its TUI has not repainted a
    /// prompt yet. A terminal-reported failure remains terminal.
    func markAgentReadyFromMCP(agentID: String) {
        guard var record = agentRegistry[agentID], record.state != .failed else { return }
        guard record.state != .ready else { return }
        record.state = .ready
        record.readyAt = record.readyAt ?? Date()
        agentRegistry[agentID] = record
        auditEvent?(AuditEvent(
            action: "agent.ready",
            source: record.name,
            target: agentID,
            outcome: "mcp",
            detail: "tool-confirmed"
        ))
        onActivityChanged?()
    }

    private func remove(_ controller: AgentWindowController) {
        let name = controller.name
        let wasFocused = focusedTarget == .agent(controller.agentID)
        // Board: keep the row for collect, fail open assignment, revoke token separately.
        if boardCenter.hasActiveSession {
            boardCenter.markClosed(agentID: controller.agentID)
        }
        windows.removeAll { $0 === controller }
        agentOverviewRefreshes.removeValue(forKey: ObjectIdentifier(controller))?.cancel()
        agentWorldFrames.removeValue(forKey: ObjectIdentifier(controller))
        agentOverviewProxies.removeValue(forKey: ObjectIdentifier(controller))?.hide()
        agentRegistry.removeValue(forKey: controller.agentID)
        // The card's capability dies with the card: a surviving PTY (if any)
        // can no longer authenticate as this agent.
        agentCapabilities.revoke(agentID: controller.agentID)
        if orchestratorName?.caseInsensitiveCompare(name) == .orderedSame {
            orchestratorName = nil
            persistOrchestratorName()
        }
        // B3: losing the orchestrator mid-run blocks the run — nothing may
        // silently continue on a revoked identity; nudges/timers stop.
        if let active = runCenter.activeRun(), active.orchestratorAgentID == controller.agentID {
            let reason = "Orchestrator-Karte geschlossen"
            let ended: Run?
            if active.status == .planning {
                ended = runCenter.failRun(active.id, reason: reason, actor: .app)
            } else {
                ended = runCenter.blockRun(active.id, reason: reason, actor: .app)
            }
            if ended != nil {
                auditEvent?(AuditEvent(action: "run.coordinator-lost", source: "app", target: active.id, outcome: active.status == .planning ? "failed" : "blocked"))
            }
        }
        if wasFocused {
            focusedTarget = firstFocusTarget()
            lastFocused = windows.first?.name
        }
        if isFocusModeActive {
            applyFocusPresentation(animated: true)
        } else if wasFocused {
            // The last focused card was closed. Restore the normal canvas and
            // any browser cards that were temporarily hidden by focus mode.
            focusRailRefreshTimer?.invalidate()
            focusRailRefreshTimer = nil
            focusAgentRail?.hide()
            applyWorldFrames(animated: true)
        } else if autoArrangeMode == .automatic {
            arrangeWindows()
        }
        interruptOpenTasks(of: controller)
        saveNow()
        onActivityChanged?()
        auditEvent?(AuditEvent(action: "agent.closed", source: "user", target: name, outcome: "ok"))
        speech.speak("\(name) beendet")
    }

    /// NSApplication termination must tear down child processes without
    /// applying the *user closed a card* semantics. In particular, do not
    /// remove persisted cards, clear the orchestrator, block a run or speak a
    /// misleading "ended" notification. A normal app quit is recoverable on
    /// next launch; force quit remains inherently best-effort.
    func shutdownForAppTermination() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        focusRailRefreshTimer?.invalidate()
        focusRailRefreshTimer = nil
        focusAgentRail?.hide()
        // Save the current projection before closing auxiliary NSWindows. The
        // controller collection intentionally remains intact until process
        // exit, so this persists the real Canvas rather than an empty one.
        saveNow()
        let snapshot = windows
        AppTerminationCleanup.closeAll(snapshot) { controller in
            agentCapabilities.revoke(agentID: controller.agentID)
            interruptOpenTasks(of: controller, recomputeRunStatus: false)
            controller.terminateForAppShutdown()
        }
        // A quit is not a user-close event, but it is still a useful,
        // content-free support trail. "requested" is deliberate: SIGTERM is
        // asynchronous and the OS may still need to reap the provider tree.
        auditEvent?(AuditEvent(action: "app.shutdown.cleanup", source: "app", target: "cards:\(snapshot.count)", outcome: "requested"))
    }

    func bringAllToFront() {
        if isFocusModeActive {
            applyFocusPresentation()
            return
        }
        if usesCanvasOverview {
            for controller in currentProjectWindows {
                agentOverviewProxies[ObjectIdentifier(controller)]?.orderFront()
            }
            for proxy in browserOverviewProxies.values { proxy.orderFront() }
            return
        }
        for controller in currentProjectWindows { controller.bringToCurrentWorkspace() }
        for browser in browserWindows { browser.bringToCurrentWorkspace() }
    }

    var currentCanvasViewport: CanvasViewport { canvasViewport }

    private func workspaceVisibleFrame() -> NSRect? {
        workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame)
    }

    private var canvasTransform: CanvasTransform? {
        guard let visible = workspaceVisibleFrame() else { return nil }
        return CanvasTransform(viewport: canvasViewport, center: NSPoint(x: visible.midX, y: visible.midY))
    }

    /// Below this point a live NSWindow would become too small and force its
    /// terminal/WebView to relayout. The overview instead shows a scaled
    /// snapshot and restores the untouched live card on focus.
    private var usesCanvasOverview: Bool { canvasViewport.zoom < CanvasViewport.overviewTransitionZoom }

    private func worldFrame(for window: NSWindow) -> NSRect {
        canvasTransform?.unproject(window.frame) ?? window.frame
    }

    private func worldFrame(for screenFrame: NSRect) -> NSRect {
        canvasTransform?.unproject(screenFrame) ?? screenFrame
    }

    private func displayFrame(for worldFrame: NSRect) -> NSRect {
        let projected = canvasTransform?.project(worldFrame) ?? worldFrame
        return NSRect(x: projected.minX, y: projected.minY,
                      width: max(canvasMinimumWindowSize.width, projected.width),
                      height: max(canvasMinimumWindowSize.height, projected.height))
    }

    private func displayOverviewFrame(for worldFrame: NSRect) -> NSRect {
        canvasTransform?.projectOverview(worldFrame) ?? worldFrame
    }

    private func overviewProxy(for controller: AgentWindowController) -> CanvasOverviewProxy {
        let key = ObjectIdentifier(controller)
        if let existing = agentOverviewProxies[key] { return existing }
        let proxy = CanvasOverviewProxy { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.focusOverviewCard(controller)
        }
        agentOverviewProxies[key] = proxy
        return proxy
    }

    private func overviewProxy(for browser: BrowserWindowController) -> CanvasOverviewProxy {
        let key = ObjectIdentifier(browser)
        if let existing = browserOverviewProxies[key] { return existing }
        let proxy = CanvasOverviewProxy { [weak self, weak browser] in
            guard let self, let browser else { return }
            self.focusOverviewCard(browser)
        }
        browserOverviewProxies[key] = proxy
        return proxy
    }

    private func focusOverviewCard(_ controller: AgentWindowController) {
        if !isFocusModeActive {
            focusCanvasDetail(worldFrame: agentWorldFrames[ObjectIdentifier(controller)])
        }
        _ = focus(name: controller.name)
    }

    private func focusOverviewCard(_ browser: BrowserWindowController) {
        if !isFocusModeActive {
            focusCanvasDetail(worldFrame: browserWorldFrames[ObjectIdentifier(browser)])
        }
        _ = focus(browserID: browser.id)
    }

    /// Clicking a miniature is an intentional transition back into a real
    /// interactive card. Centre that card at 1× before giving it key focus;
    /// no text is ever typed as part of this navigation transition.
    private func focusCanvasDetail(worldFrame: NSRect?) {
        guard let worldFrame, let visible = workspaceVisibleFrame() else { return }
        canvasViewport.zoom = CanvasViewport.defaultZoom
        canvasViewport.offset = NSPoint(
            x: visible.midX - worldFrame.midX,
            y: visible.midY - worldFrame.midY
        )
        applyWorldFrames(animated: true)
        saveCanvasViewport()
        saveNow()
        onCanvasViewportChanged?(canvasViewport)
    }

    /// Capture only after a short quiet period. Terminal output often arrives
    /// in tiny ANSI chunks; rendering each one would waste compositor work
    /// and make a thumbnail visibly flicker.
    private func scheduleOverviewRefresh(for controller: AgentWindowController) {
        let key = ObjectIdentifier(controller)
        agentOverviewRefreshes.removeValue(forKey: key)?.cancel()
        let work = DispatchWorkItem { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.agentOverviewRefreshes.removeValue(forKey: key)
            guard (self.usesCanvasOverview || self.isFocusModeActive),
                  self.agentOverviewProxies[key]?.isVisible == true else { return }
            _ = self.agentOverviewProxies[key]?.refresh(snapshotFrom: controller.window)
        }
        agentOverviewRefreshes[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func scheduleOverviewRefresh(for browser: BrowserWindowController) {
        let key = ObjectIdentifier(browser)
        browserOverviewRefreshes.removeValue(forKey: key)?.cancel()
        let work = DispatchWorkItem { [weak self, weak browser] in
            guard let self, let browser else { return }
            self.browserOverviewRefreshes.removeValue(forKey: key)
            guard (self.usesCanvasOverview || self.isFocusModeActive),
                  self.browserOverviewProxies[key]?.isVisible == true else { return }
            _ = self.browserOverviewProxies[key]?.refresh(snapshotFrom: browser.window)
        }
        browserOverviewRefreshes[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func worldFrame(from stored: StoredWindow, legacyFrame: NSRect) -> NSRect {
        if let x = stored.worldX, let y = stored.worldY,
           let width = stored.worldWidth, let height = stored.worldHeight,
           width > 0, height > 0 {
            return NSRect(x: x, y: y, width: width, height: height)
        }
        return worldFrame(for: legacyFrame)
    }

    private func worldFrame(from stored: StoredBrowser, legacyFrame: NSRect) -> NSRect {
        if let x = stored.worldX, let y = stored.worldY,
           let width = stored.worldWidth, let height = stored.worldHeight,
           width > 0, height > 0 {
            return NSRect(x: x, y: y, width: width, height: height)
        }
        return worldFrame(for: legacyFrame)
    }

    private func applyWorldFrames(animated: Bool = false) {
        // Focus mode owns the visible presentation until it is explicitly
        // exited. Canvas camera changes and persistence continue to operate on
        // the canonical world frames, but must not pull the live cards back
        // over the temporary spotlight layout.
        guard !isFocusModeActive else { return }
        focusAgentRail?.hide()
        isApplyingCanvasProjection = true
        defer { isApplyingCanvasProjection = false }
        for controller in windows {
            guard isInCurrentProject(controller) else {
                agentOverviewProxies[ObjectIdentifier(controller)]?.hide()
                controller.window.orderOut(nil)
                continue
            }
            controller.setCanvasZoom(canvasViewport.zoom)
            if let world = agentWorldFrames[ObjectIdentifier(controller)] {
                if usesCanvasOverview {
                    let proxy = overviewProxy(for: controller)
                    let frame = displayOverviewFrame(for: world)
                    if proxy.isVisible { proxy.update(frame: frame) }
                    else {
                        if proxy.show(snapshotFrom: controller.window, frame: frame) {
                            controller.window.orderOut(nil)
                        }
                    }
                } else {
                    agentOverviewProxies[ObjectIdentifier(controller)]?.hide()
                    controller.window.setFrame(displayFrame(for: world), display: true, animate: animated)
                    controller.window.orderFront(nil)
                }
            }
        }
        for browser in browserWindows {
            if let world = browserWorldFrames[ObjectIdentifier(browser)] {
                if usesCanvasOverview {
                    let proxy = overviewProxy(for: browser)
                    let frame = displayOverviewFrame(for: world)
                    if proxy.isVisible { proxy.update(frame: frame) }
                    else {
                        if proxy.show(snapshotFrom: browser.window, frame: frame) {
                            browser.window.orderOut(nil)
                        }
                    }
                } else {
                    browserOverviewProxies[ObjectIdentifier(browser)]?.hide()
                    browser.window.setFrame(displayFrame(for: world), display: true, animate: animated)
                    browser.window.orderFront(nil)
                }
            }
        }
    }

    /// Opens a research card. Web cards are persisted; local HTML previews are
    /// intentionally session-scoped because their workspace path may move or
    /// disappear after the agent finishes.
    /// Returns the stable research-card id (for the bridge), nil when the URL
    /// was rejected.
    @discardableResult
    func openBrowser(
        url: URL = URL(string: "https://www.google.com")!,
        id: String = UUID().uuidString,
        title: String = "Research",
        sourceName: String? = nil,
        taskID: String? = nil,
        runID: String? = nil,
        frame: NSRect? = nil,
        localReadAccessURL: URL? = nil,
        automaticallyArrange: Bool = true
    ) -> String? {
        guard BrowserNavigation.isWebURL(url)
                || (url.isFileURL && localReadAccessURL.map { BrowserNavigation.isAllowedLocalPreviewURL(url, within: $0) } ?? false) else {
            return nil
        }
        let controller = BrowserWindowController(
            id: id,
            url: url,
            title: title,
            sourceName: sourceName,
            taskID: taskID,
            runID: runID,
            localReadAccessURL: localReadAccessURL
        )
        // Browser cards are canvas peers of terminal cards. Attach them to
        // the full-screen PaintADE background before showing them so AppKit
        // cannot place a newly opened card on the primary monitor.
        controller.attachToWorkspaceAnchor(workspaceWindowProvider?())
        controller.onClose = { [weak self] browser in
            guard let self else { return }
            let wasFocused = self.focusedTarget == .browser(browser.id)
            self.browserWindows.removeAll { $0 === browser }
            self.browserOverviewRefreshes.removeValue(forKey: ObjectIdentifier(browser))?.cancel()
            self.browserWorldFrames.removeValue(forKey: ObjectIdentifier(browser))
            self.browserOverviewProxies.removeValue(forKey: ObjectIdentifier(browser))?.hide()
            if self.lastFocusedBrowserID == browser.id {
                self.lastFocusedBrowserID = nil
            }
            if wasFocused {
                self.focusedTarget = self.firstFocusTarget()
                self.lastFocused = self.windows.first?.name
            }
            if self.isFocusModeActive {
                self.applyFocusPresentation(animated: true)
            } else if wasFocused {
                self.focusRailRefreshTimer?.invalidate()
                self.focusRailRefreshTimer = nil
                self.focusAgentRail?.hide()
                self.applyWorldFrames(animated: true)
            } else if self.autoArrangeMode == .automatic {
                self.arrangeWindows()
            }
            self.saveNow()
            self.onActivityChanged?()
        }
        controller.onFrameChanged = { [weak self] changed in
            guard let self else { return }
            if !self.isApplyingCanvasProjection,
               !self.isApplyingTransientPresentation,
               !self.isFocusModeActive {
                self.browserWorldFrames[ObjectIdentifier(changed)] = self.worldFrame(for: changed.window)
            }
            self.scheduleSave()
        }
        controller.onNavigationChanged = { [weak self] browser in
            self?.scheduleSave()
            self?.scheduleOverviewRefresh(for: browser)
        }
        controller.onDidBecomeKey = { [weak self] browser in
            self?.lastFocusedBrowserID = browser.id
        }
        controller.onReleaseRequested = { [weak self] browser in
            self?.presentResearchRelease(for: browser)
        }
        browserWindows.append(controller)
        let initialFrame: NSRect
        if let frame {
            initialFrame = frame
        } else {
            switch autoArrangeMode {
            case .manual, .automatic:
                initialFrame = spawnCanvasFrame(
                    size: controller.window.frame.size,
                    index: max(0, currentCanvasCards.count - 1)
                )
            case .newCards:
                initialFrame = arrangedWorldFrames(count: currentCanvasCards.count).last.map { displayFrame(for: $0) }
                    ?? spawnCanvasFrame(size: controller.window.frame.size, index: max(0, currentCanvasCards.count - 1))
            }
        }
        browserWorldFrames[ObjectIdentifier(controller)] = worldFrame(for: initialFrame)
        if isFocusModeActive {
            controller.window.orderOut(nil)
            applyFocusPresentation(animated: true)
        } else {
            controller.show(frame: displayFrame(for: worldFrame(for: initialFrame)), activate: CanvasPresentation.shouldActivate(sourceName: sourceName))
            if usesCanvasOverview { applyWorldFrames() }
            if automaticallyArrange && autoArrangeMode == .automatic { arrangeWindows() }
        }
        if sourceName == nil {
            lastFocusedBrowserID = controller.id
        }
        saveNow()
        onActivityChanged?()
        return id
    }

    /// Research cards by stable id (bridge `status`, release flow).
    func researchCard(id: String) -> BrowserWindowController? {
        browserWindows.first { $0.id == id }
    }

    struct BrowserInfo {
        let id: String
        let title: String
        let url: URL
        let sourceName: String?
        let releasedCount: Int
        let isLocalPreview: Bool
        let isFocused: Bool
    }

    /// Metadata-only browser snapshot for Voice. The page body and WebKit
    /// state deliberately stay outside this contract.
    func browserCards() -> [BrowserInfo] {
        browserWindows.map { browser in
            BrowserInfo(
                id: browser.id,
                title: browser.pageTitle,
                url: browser.currentURL,
                sourceName: browser.sourceName,
                releasedCount: browser.releasedCount,
                isLocalPreview: browser.isLocalPreview,
                isFocused: lastFocusedBrowserID == browser.id || focusedTarget == .browser(browser.id)
            )
        }
    }

    @discardableResult
    func closeBrowser(id: String) -> Bool {
        guard let browser = browserWindows.first(where: { $0.id == id }) else { return false }
        browser.close()
        return true
    }

    // MARK: Controlled research release

    private var releasePanel: ResearchReleasePanel?

    private func presentResearchRelease(for browser: BrowserWindowController) {
        let panel = ResearchReleasePanel(
            researchID: browser.id,
            pageTitle: browser.pageTitle,
            url: browser.currentURL,
            agents: windows.map { (id: $0.agentID, name: $0.name, isOrchestrator: $0.isOrchestrator) },
            boundTaskID: browser.taskID
        )
        panel.onRelease = { [weak self, weak panel, weak browser] release in
            panel?.orderOut(nil)
            self?.releasePanel = nil
            guard let browser else { return }
            self?.releaseResearch(from: browser, summary: release.summary, targetAgentID: release.targetAgentID, taskID: release.taskID)
        }
        panel.onCancel = { [weak panel, weak self] in
            panel?.orderOut(nil)
            self?.releasePanel = nil
        }
        releasePanel = panel
        // Center on the research card itself — the release belongs to it.
        let cardFrame = browser.window.frame
        let origin = NSPoint(
            x: cardFrame.midX - panel.frame.width / 2,
            y: cardFrame.midY - panel.frame.height / 2
        )
        panel.setFrameOrigin(origin)
        panel.makeKeyAndOrderFront(nil)
    }

    /// Delivers a user-written summary to one agent as a clearly labeled
    /// research release. `summary` is what the user typed — page content is
    /// never read out by the app itself. An explicit target wins; otherwise
    /// the release goes to the agent owning the referenced task.
    private func releaseResearch(from browser: BrowserWindowController, summary: String, targetAgentID: String?, taskID: String?) {
        // A card opened by an agent belongs to its originating task. The
        // release dialog displays that id read-only; enforce it here too so a
        // future UI change cannot silently detach the artifact from its run.
        if let boundTaskID = browser.taskID, taskID != boundTaskID {
            speech.respond("Diese Research-Karte ist fest an Aufgabe \(boundTaskID.prefix(8)) gebunden.")
            return
        }
        // A dangling task reference would mislead the orchestrator, so it is
        // validated before anything is delivered.
        var referencedTask: TaskActivity?
        if let taskID {
            guard let task = task(id: taskID) else {
                speech.respond("Diese Task-ID kenne ich nicht — Freigabe abgebrochen.")
                return
            }
            referencedTask = task
        }
        if let boundRunID = browser.runID,
           let taskRunID = referencedTask?.runID,
           taskRunID != boundRunID {
            speech.respond("Diese Research-Karte gehört zu einem anderen Run — Freigabe abgebrochen.")
            return
        }
        let target = targetAgentID.flatMap { id in windows.first { $0.agentID == id } }
            ?? referencedTask.flatMap { controllerForTask($0) }
        guard let target else {
            speech.respond("Kein Zielagent für die Freigabe gefunden.")
            return
        }
        let payload = ResearchRelease.payload(
            researchID: browser.id,
            pageTitle: browser.pageTitle,
            url: browser.currentURL,
            summary: summary,
            taskID: referencedTask?.id
        )
        let releaseRunID = ResearchRelease.deliveryRunID(
            browserRunID: browser.runID,
            referencedTaskRunID: referencedTask?.runID,
            activeRunID: runCenter.activeRun()?.id
        )
        guard let delivered = deliverTask(
            to: target,
            text: payload,
            sourceName: "Research",
            runID: releaseRunID
        ) else {
            speech.respond("Freigabe fehlgeschlagen.")
            return
        }
        // Run association DERIVES from the referenced task (no new bridge
        // verb, nothing fabricated); without a task reference the release
        // joins the active run so its synthesis can cite it. It lands as a
        // run event carrying the user-consented title/URL metadata — the
        // completion gate verifies cited source ids against exactly these
        // rows. Content itself travels only in the user's summary text.
        runCenter.recordRelease(
            researchID: browser.id,
            runID: releaseRunID,
            taskID: referencedTask?.id ?? delivered.id,
            targetAgentID: target.agentID,
            pageTitle: browser.pageTitle,
            pageURL: browser.currentURL.absoluteString
        )
        browser.markReleased()
        onActivityChanged?()
        auditEvent?(AuditEvent(action: "research.released", source: "user", target: browser.id, outcome: "ok", detail: target.name))
        speech.respond("Research an \(target.name) freigegeben.")
    }

    private func restoreBrowsers() {
        for browser in store.loadBrowsers() {
            guard let url = URL(string: browser.url), BrowserNavigation.isWebURL(url) else { continue }
            let legacyFrame = NSRect(
                x: browser.x,
                y: browser.y,
                width: max(canvasMinimumWindowSize.width, browser.width),
                height: max(canvasMinimumWindowSize.height, browser.height)
            )
            let world = worldFrame(from: browser, legacyFrame: legacyFrame)
            openBrowser(url: url, id: browser.id, title: browser.title, sourceName: browser.sourceName, taskID: browser.taskID, runID: browser.runID, frame: displayFrame(for: world), automaticallyArrange: false)
            if let restored = browserWindows.last {
                browserWorldFrames[ObjectIdentifier(restored)] = world
                restored.window.setFrame(displayFrame(for: world), display: true)
            }
        }
        // Automatic mode is also a persisted workspace policy: after all
        // saved cards are back, give browsers the same shared layout pass as
        // agents instead of leaving an old browser frame on top of the team.
        if autoArrangeMode == .automatic { arrangeWindows() }
    }

    private enum CanvasCard {
        case agent(AgentWindowController)
        case browser(BrowserWindowController)
    }

    private var currentCanvasCards: [CanvasCard] {
        currentProjectWindows.map { .agent($0) } + browserWindows.map { .browser($0) }
    }

    /// Scroll on empty desktop space translates all canvas cards together.
    func panCanvas(by delta: NSPoint) {
        guard canvasNavigationEnabled, delta != .zero else { return }
        canvasViewport.pan(by: delta)
        applyWorldFrames()
        saveCanvasViewport()
        saveNow()
        refreshRunVisuals()
        onCanvasViewportChanged?(canvasViewport)
    }

    /// Pinch on empty desktop space navigates the team atlas around the
    /// visible workspace center. Detail cards retain their native size and
    /// typography; only their spatial projection changes.
    func magnifyCanvas(by magnification: CGFloat) {
        guard canvasNavigationEnabled else { return }
        let factor = canvasViewport.magnify(by: magnification)
        guard factor != 1 else { return }
        applyWorldFrames()
        saveCanvasViewport()
        saveNow()
        refreshRunVisuals()
        onCanvasViewportChanged?(canvasViewport)
    }

    /// The escape hatch for a workspace panned away from the screen: restore
    /// default navigation and apply the deterministic team layout.
    func resetCanvas() {
        exitFocusMode()
        canvasViewport.reset()
        arrangeWindows()
        applyWorldFrames(animated: true)
        saveCanvasViewport()
        saveNow()
        onCanvasViewportChanged?(canvasViewport)
    }

    /// Explicit user-facing reflow. Open/close events deliberately do not call
    /// this: a Canvas camera must stay where the user left it.
    func arrangeWindowsNow() {
        exitFocusMode()
        arrangeWindows()
        saveNow()
    }

    private func focusCanvas(for visible: NSRect) -> NSRect {
        NSRect(
            x: visible.minX + layoutMargin,
            y: visible.minY + layoutBottomInset,
            width: max(minWindowSize.width, visible.width - layoutMargin * 2),
            height: max(minWindowSize.height, visible.height - layoutBottomInset - layoutMargin)
        )
    }

    private func focusAgentEntries(excluding focusedAgentID: String?) -> [FocusAgentRail.Entry] {
        let moment = Date()
        return currentProjectWindows
            .filter { $0.agentID != focusedAgentID }
            .map { controller in
                FocusAgentRail.Entry(
                    target: .agent(controller.agentID),
                    title: controller.name,
                    detail: controller.provider.label,
                    accentColor: controller.provider.accent.color,
                    kind: .agent,
                    activity: controller.recorder.activity(now: moment),
                    launchState: agentRegistry[controller.agentID]?.state ?? .created
                )
            }
    }

    private func focusBrowserEntries(excluding focusedBrowserID: String?) -> [FocusAgentRail.Entry] {
        browserWindows
            .filter { $0.id != focusedBrowserID }
            .map { browser in
                let title = browser.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = browser.currentURL.host?.uppercased()
                    ?? (browser.isLocalPreview ? "LOCAL" : "BROWSER")
                return FocusAgentRail.Entry(
                    target: .browser(browser.id),
                    title: title.isEmpty ? "Browser" : title,
                    detail: detail,
                    accentColor: Accent.cyan.color,
                    kind: .browser,
                    activity: nil,
                    launchState: nil
                )
            }
    }

    private func showFocusRail(
        frame: NSRect,
        agentEntries: [FocusAgentRail.Entry],
        browserEntries: [FocusAgentRail.Entry]
    ) {
        guard !agentEntries.isEmpty || !browserEntries.isEmpty else {
            focusAgentRail?.hide()
            focusRailRefreshTimer?.invalidate()
            focusRailRefreshTimer = nil
            return
        }

        let rail: FocusAgentRail
        if let existing = focusAgentRail {
            rail = existing
        } else {
            let created = FocusAgentRail()
            created.onSelect = { [weak self] target in
                guard let self else { return }
                switch target {
                case .agent(let agentID):
                    guard let controller = self.windows.first(where: { $0.agentID == agentID }) else { return }
                    _ = self.focus(name: controller.name)
                case .browser(let browserID):
                    _ = self.focus(browserID: browserID)
                }
            }
            focusAgentRail = created
            rail = created
        }
        rail.attach(to: workspaceWindowProvider?())
        rail.update(frame: frame, agentEntries: agentEntries, browserEntries: browserEntries)
        rail.orderFront()

        if focusRailRefreshTimer == nil {
            focusRailRefreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.refreshFocusRail()
            }
        }
    }

    private func refreshFocusRail() {
        guard let target = focusedTarget,
              let visible = workspaceVisibleFrame(),
              let metrics = FocusLayout.metrics(
                  count: currentProjectWindows.count + browserWindows.count,
                  canvas: focusCanvas(for: visible),
                  gap: layoutGap
              ) else {
            return
        }
        let focusedAgentID: String?
        let focusedBrowserID: String?
        switch target {
        case .agent(let id):
            guard currentProjectWindows.contains(where: { $0.agentID == id }) else { return }
            focusedAgentID = id
            focusedBrowserID = nil
        case .browser(let id):
            guard browserWindows.contains(where: { $0.id == id }) else { return }
            focusedAgentID = nil
            focusedBrowserID = id
        }
        showFocusRail(
            frame: metrics.rail,
            agentEntries: focusAgentEntries(excluding: focusedAgentID),
            browserEntries: focusBrowserEntries(excluding: focusedBrowserID)
        )
    }

    /// Rebuild the temporary spotlight presentation without touching the
    /// canonical world frames or the user's persisted layout. The selected
    /// terminal or browser remains a real interactive card; every peer is
    /// represented by one compact, labelled row in the right rail.
    private func applyFocusPresentation(animated: Bool = false) {
        guard let target = focusedTarget,
              let visible = workspaceVisibleFrame() else { return }

        let canvas = focusCanvas(for: visible)
        let totalCount = currentProjectWindows.count + browserWindows.count
        guard let metrics = FocusLayout.metrics(count: totalCount, canvas: canvas, gap: layoutGap) else { return }

        let focusedAgent: AgentWindowController?
        let focusedBrowser: BrowserWindowController?
        switch target {
        case .agent(let id):
            guard let controller = currentProjectWindows.first(where: { $0.agentID == id }) else { return }
            focusedAgent = controller
            focusedBrowser = nil
        case .browser(let id):
            guard let browser = browserWindows.first(where: { $0.id == id }) else { return }
            focusedAgent = nil
            focusedBrowser = browser
        }

        isApplyingTransientPresentation = true
        defer { isApplyingTransientPresentation = false }

        // Canvas overview proxies and research cards belong to the normal
        // workspace presentation. Hide them while the spotlight owns the
        // screen; applyWorldFrames restores them on exit. Peers are hidden as
        // live windows too: the rail is the only visible representation of
        // them, so no terminal pixels can overlap or compete with the focus.
        for proxy in agentOverviewProxies.values { proxy.hide() }
        for proxy in browserOverviewProxies.values { proxy.hide() }
        for controller in windows { controller.window.orderOut(nil) }
        for browser in browserWindows { browser.window.orderOut(nil) }

        if let focusedAgent {
            focusedAgent.window.setFrame(metrics.primary, display: true, animate: animated)
            focusedAgent.window.orderFront(nil)
        } else if let focusedBrowser {
            focusedBrowser.window.setFrame(metrics.primary, display: true, animate: animated)
            focusedBrowser.window.orderFront(nil)
        }
        showFocusRail(
            frame: metrics.rail,
            agentEntries: focusAgentEntries(excluding: focusedAgent?.agentID),
            browserEntries: focusBrowserEntries(excluding: focusedBrowser?.id)
        )
    }

    /// Leave the temporary spotlight presentation and restore the exact
    /// normal canvas projection. Returns false when there was no focus mode.
    @discardableResult
    func exitFocusMode() -> Bool {
        guard isFocusModeActive else { return false }
        focusedTarget = nil
        focusRailRefreshTimer?.invalidate()
        focusRailRefreshTimer = nil
        focusAgentRail?.hide()
        applyWorldFrames(animated: true)
        saveNow()
        return true
    }

    /// Re-anchor the temporary focus rail and primary card after the
    /// workspace background completes a fullscreen/display transition.
    func reanchorFocusPresentation() {
        guard isFocusModeActive else { return }
        applyFocusPresentation()
    }

    func setAutoArrangeMode(_ mode: AutoArrangeMode) {
        guard autoArrangeMode != mode else { return }
        autoArrangeMode = mode
        AppConfig.write { $0["autoArrangeMode"] = mode.rawValue }
        speech.respond("Automatische Anordnung: \(mode.title).")
    }

    /// A conscious workspace-card reflow into the CURRENT visible canvas. The
    /// camera stays exactly where it is; layout frames are converted back to
    /// world coordinates before storage so an overview zoom cannot make a
    /// reflow look like a no-op.
    private func arrangeWindows() {
        guard !isFocusModeActive else { return }
        let cards = currentCanvasCards
        let frames = arrangedWorldFrames(agentCount: currentProjectWindows.count, browserCount: browserWindows.count)
        for (card, frame) in zip(cards, frames) {
            switch card {
            case .agent(let controller):
                agentWorldFrames[ObjectIdentifier(controller)] = frame
            case .browser(let browser):
                browserWorldFrames[ObjectIdentifier(browser)] = frame
            }
        }
        applyWorldFrames(animated: true)
    }

    private func arrangedWorldFrames(count: Int) -> [NSRect] {
        arrangedWorldFrames(agentCount: count, browserCount: 0)
    }

    private func arrangedWorldFrames(agentCount: Int, browserCount: Int) -> [NSRect] {
        let totalCount = max(0, agentCount) + max(0, browserCount)
        guard totalCount > 0, let visible = workspaceVisibleFrame() else { return [] }
        let canvas = NSRect(
            x: visible.minX + layoutMargin,
            y: visible.minY + layoutBottomInset,
            width: max(minWindowSize.width, visible.width - layoutMargin * 2),
            height: max(minWindowSize.height, visible.height - layoutBottomInset - layoutMargin)
        )
        let visibleFrames = WindowLayout.frames(agentCount: agentCount, browserCount: browserCount, canvas: canvas, gap: layoutGap)
        guard let canvasTransform else { return visibleFrames }
        return visibleFrames.map { canvasTransform.unproject($0) }
    }

    /// New cards open close to the current visual center without inheriting a
    /// visual scale. This is intentionally separate from auto-layout: a new
    /// card must not reset the camera or distort its readable detail surface.
    private func spawnCanvasFrame(size: NSSize, index: Int) -> NSRect {
        guard let visible = workspaceVisibleFrame() else {
            return NSRect(origin: .zero, size: size)
        }
        let detailSize = NSSize(
            width: max(canvasMinimumWindowSize.width, size.width),
            height: max(canvasMinimumWindowSize.height, size.height)
        )
        let step = CGFloat(index % 5) * 18
        return NSRect(
            x: visible.midX - detailSize.width / 2 + step,
            y: visible.midY - detailSize.height / 2 - step,
            width: detailSize.width,
            height: detailSize.height
        )
    }

    // MARK: Agent control (used by the voice layer)

    struct AgentInfo {
        let id: String
        let name: String
        let provider: Provider
        let workspace: String?
        let isOrchestrator: Bool
    }

    func agents() -> [AgentInfo] {
        windows.map {
            AgentInfo(id: $0.agentID, name: $0.name, provider: $0.provider, workspace: $0.workspace, isOrchestrator: $0.isOrchestrator)
        }
    }

    /// Precise readiness per agent NAME (panel/briefing display; advisory,
    /// never a gate).
    func agentReadinessLabels() -> [String: String] {
        let moment = Date()
        var labels: [String: String] = [:]
        for agent in windows {
            labels[agent.name] = ProviderReadiness.classify(
                launchState: agentRegistry[agent.agentID]?.state ?? .created,
                activity: agent.recorder.activity(now: moment),
                lastLine: agent.recorder.lastLine
            ).label
        }
        return labels
    }

    /// Session registry snapshot for the bridge (`paintade agents`, status).
    func agentRecords() -> [AgentRecord] {
        windows.compactMap { agentRegistry[$0.agentID] }
    }

    func agentRecord(idOrName: String) -> AgentRecord? {
        let needle = idOrName.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return nil }
        if let record = agentRegistry[needle] { return record }
        return controller(named: needle).flatMap { agentRegistry[$0.agentID] }
    }

    /// Exact-id registry check for attributing bridge requests: only ids of
    /// cards open in THIS session are accepted.
    func hasAgent(id: String) -> Bool {
        agentRegistry[id] != nil
    }

    /// Board path: resolve open card controller by agent id (internal to WM).
    func boardControllerByAgentID(_ agentID: String) -> AgentWindowController? {
        windows.first { $0.agentID == agentID }
    }

    /// Assign exactly one non-terminal agent as coordinator. The selected card
    /// receives the visible briefing; all providers inherit `paintade` in PATH.
    @discardableResult
    func toggleOrchestrator(named name: String) -> Bool? {
        guard let target = controller(named: name), !target.provider.isPlainShell else { return nil }
        let enabling = !target.isOrchestrator
        // Pass 1: both registries first — session records (bridge agents/
        // status, team lists) AND capability roles must be fresh before any
        // briefing is built from them.
        for controller in windows {
            let isTheOne = enabling && controller === target
            agentRegistry[controller.agentID]?.isOrchestrator = isTheOne
            // The role a capability token confers mirrors the user-driven
            // toggle — it is never controllable from the wire.
            agentCapabilities.setOrchestrator(agentID: controller.agentID, isTheOne)
        }
        // Pass 2: role is App state only. Do not type an instructional prompt
        // into a provider merely because the user toggled a title-bar badge.
        for controller in windows {
            controller.setOrchestrator(enabling && controller === target)
        }
        orchestratorName = enabling ? target.name : nil
        persistOrchestratorName()
        // Board path: elect lead + paste five-verb contract (badge alone is not enough).
        if !heavyRunsEnabled {
            ensureBoardSession()
            if enabling {
                boardCenter.setLead(agentID: target.agentID, name: target.name)
                deliverBoardLeadWake(to: target)
            } else {
                boardCenter.setLead(agentID: nil, name: nil)
            }
        }
        // Re-election while an active run's orchestrator binding no longer
        // matches the live role (card closed mid-run → B3 blocked, or the
        // user simply moved the role): rebind so the run can resume under
        // the new coordinator. Role rebinding, never creation.
        if enabling, let active = runCenter.activeRun(),
           active.orchestratorAgentID != target.agentID {
            runCenter.rebindOrchestrator(runID: active.id, agentID: target.agentID, name: target.name)
        }
        onActivityChanged?()
        speech.respond(enabling ? "\(target.name) ist jetzt Orchestrator." : "Orchestrator deaktiviert.")
        return enabling
    }

    /// The bridge's authority decision, injected into BridgeServer: identity
    /// is resolved server-side from the presented secret.
    func bridgeAuthority(forToken token: String) -> CallerAuthority {
        BridgeAuthorityResolver.resolve(token: token, userToken: BridgeSession.userToken, registry: agentCapabilities)
    }

    // MARK: Run overview, edges, badges, clustering

    /// Pure snapshot the run panel consumes — assembled here (single source
    /// of truth), capped for compactness.
    func runOverview() -> RunOverview? {
        guard var run = runCenter.activeRun() ?? runs.last(where: { !$0.status.isTerminal }) else { return nil }
        runCenter.recomputeDerivedStatus(runID: run.id)
        if let fresh = runCenter.run(id: run.id) { run = fresh }
        let tasks = runCenter.runTasks(run.id)
        let planRows = run.plan.map { entry -> RunOverview.PlanRow in
            let state: String
            if let taskID = entry.taskID, let task = tasks.first(where: { $0.id == taskID }) {
                switch task.state {
                case .done: state = "erledigt"
                case .blocked: state = "blockiert"
                case .failed: state = "fehlgeschlagen"
                case .cancelled, .interrupted: state = "gestoppt"
                case .assigned, .acknowledged: state = "aktiv"
                }
            } else {
                state = "offen"
            }
            return RunOverview.PlanRow(id: entry.id, title: entry.title, dependsOn: entry.dependsOn, state: state)
        }
        let reports = TaskActivity.recentAgentResponses(from: tasks)
            .map { task in
                RunOverview.ReportRow(
                    taskID: task.id,
                    target: task.targetName,
                    state: task.state.rawValue,
                    expectedOutput: task.expectedOutput,
                    result: task.result ?? "",
                    excerpt: String((task.result ?? "").prefix(80))
                )
            }
        var controls = Set<RunOverview.ControlAction>()
        switch run.status {
        case .running, .waiting, .blocked: controls = [.pause, .cancel]
        case .paused, .suspended: controls = [.resume, .cancel]
        case .planning, .completed, .failed, .cancelled: controls = [.cancel]
        }
        if run.status.isTerminal { controls = [] }
        let workers = Set(tasks.compactMap { task -> String? in
            guard let agentID = task.targetAgentID, agentID != run.orchestratorAgentID else { return nil }
            return agentID
        })
        let parallel = tasks.filter { $0.state == .assigned || $0.state == .acknowledged || $0.state == .blocked }.count
        let totalRetries = runCenter.events(runID: run.id, since: 0, limit: 200, kinds: [.taskRetry]).count
        let liveLevels = liveSecurityLevels?() ?? (run.security.confirmMode, run.security.agentPermissionMode)
        return RunOverview(
            run: run,
            planRows: planRows,
            taskRows: TaskActivity.runOverviewRows(from: tasks),
            reports: Array(reports),
            openDecisions: runCenter.openDecisions(run.id),
            releases: Array(runCenter.releases(runID: run.id).suffix(3)),
            controls: controls,
            securityDrifted: run.security.confirmMode != liveLevels.0 ||
                run.security.agentPermissionMode != liveLevels.1,
            readiness: agentReadinessLabels(),
            progress: RunOverview.LimitsProgress(
                workers: workers.count, maxWorkers: run.limits.maxWorkers,
                parallel: parallel, maxParallel: run.limits.maxParallel,
                retries: totalRetries, maxRetries: run.limits.maxTotalRetries,
                minutes: Int(run.accumulatedRuntime / 60), maxMinutes: run.limits.maxRuntimeMinutes
            )
        )
    }

    /// Last finished run for the panel when nothing is active.
    private var runs: [Run] { runCenter.runs }

    /// Screen-space edges from the REAL window frames — the background view
    /// converts them into its own coordinates. Cap 24, newest tasks first.
    func canvasEdges() -> [CanvasEdge] {
        guard let run = runCenter.activeRun() ?? runs.last(where: { !$0.status.isTerminal }) else { return [] }
        guard let orchestratorWindow = windows.first(where: { $0.agentID == run.orchestratorAgentID })?.window else { return [] }
        var edges: [CanvasEdge] = []
        for task in runCenter.runTasks(run.id).prefix(24) {
            guard let agentID = task.targetAgentID, agentID != run.orchestratorAgentID,
                  let workerWindow = windows.first(where: { $0.agentID == agentID })?.window else { continue }
            let style: CanvasEdgeStyle
            switch task.state {
            case .assigned, .acknowledged: style = .active
            case .blocked, .failed: style = .blocked
            case .done: style = .done
            case .cancelled, .interrupted: continue
            }
            edges.append(CanvasEdge(from: orchestratorWindow.frame, to: workerWindow.frame, style: style))
        }
        for release in runCenter.releases(runID: run.id) {
            guard let browserWindow = browserWindows.first(where: { $0.id == release.researchID })?.window,
                  let targetAgentID = release.targetAgentID,
                  let targetWindow = windows.first(where: { $0.agentID == targetAgentID })?.window else { continue }
            edges.append(CanvasEdge(from: browserWindow.frame, to: targetWindow.frame, style: .research))
        }
        return edges
    }

    /// Pushes edges to the background and refreshes title badges — called on
    /// activity changes, window moves and pan/zoom.
    var runEdgesSink: (([CanvasEdge]) -> Void)?

    func refreshRunVisuals() {
        runEdgesSink?(canvasEdges())
        updateRunBadges()
    }

    private func updateRunBadges() {
        guard let run = runCenter.activeRun() ?? runs.last(where: { !$0.status.isTerminal }) else {
            for controller in windows { controller.setRunBadge(nil) }
            for browser in browserWindows { browser.setRunAffinity(nil) }
            return
        }
        let tasks = runCenter.runTasks(run.id)
        for controller in windows {
            let count = tasks.filter { $0.targetAgentID == controller.agentID && !$0.state.isTerminal }.count
            controller.setRunBadge(count > 0 ? "\(run.displayLabel)·\(count)" : nil)
        }
        let releases = runCenter.releases(runID: run.id)
        for browser in browserWindows {
            let affiliated = browser.runID == run.id || releases.contains { $0.researchID == browser.id }
            browser.setRunAffinity(affiliated ? run.displayLabel : nil)
        }
    }

    /// EXPLICIT clustering (menu + panel button); auto on run start only in
    /// .automatic mode. Research cards keep their world frames unless they
    /// are run-affiliated. Camera is never moved.
    func clusterActiveRun() {
        guard let run = runCenter.activeRun() ?? runs.last(where: { !$0.status.isTerminal }),
              let visible = workspaceVisibleFrame() else { return }
        let tasks = runCenter.runTasks(run.id)
        let workerIDs = tasks.compactMap { task -> String? in
            guard let agentID = task.targetAgentID, agentID != run.orchestratorAgentID else { return nil }
            return tasks.contains { $0.targetAgentID == agentID && !$0.state.isTerminal } ? agentID : nil
        }
        let uniqueWorkerIDs = Array(NSOrderedSet(array: workerIDs)) as? [String] ?? []
        let releases = runCenter.releases(runID: run.id)
        let orchestratorSize = windows.first { $0.agentID == run.orchestratorAgentID }?.window.frame.size ?? minWindowSize
        let frames = RunClusterLayout.frames(
            origin: NSPoint(x: visible.minX + layoutMargin, y: visible.minY + layoutBottomInset),
            area: NSSize(width: visible.width - layoutMargin * 2, height: visible.height - layoutBottomInset - layoutMargin),
            orchestratorSize: orchestratorSize,
            workerCount: uniqueWorkerIDs.count,
            researchCount: releases.count
        )
        // The layout is computed in SCREEN space (like arrangedWorldFrames);
        // moveCard expects WORLD frames — unproject through the same camera.
        func toWorld(_ rect: NSRect) -> NSRect {
            canvasTransform?.unproject(rect) ?? rect
        }
        if let orchestrator = windows.first(where: { $0.agentID == run.orchestratorAgentID }) {
            moveCard(orchestrator.window, toWorld: toWorld(frames.orchestrator))
        }
        for (agentID, frame) in zip(uniqueWorkerIDs, frames.workers) {
            if let worker = windows.first(where: { $0.agentID == agentID }) {
                moveCard(worker.window, toWorld: toWorld(frame))
            }
        }
        for (release, frame) in zip(releases, frames.research) {
            if let browser = browserWindows.first(where: { $0.id == release.researchID }) {
                moveCard(browser.window, toWorld: toWorld(frame))
            }
        }
        refreshRunVisuals()
        saveNow()
    }

    private func moveCard(_ window: NSWindow, toWorld world: NSRect) {
        if let owner = windows.first(where: { $0.window === window }) {
            agentWorldFrames[ObjectIdentifier(owner)] = world
        } else if let browser = browserWindows.first(where: { $0.window === window }) {
            browserWorldFrames[ObjectIdentifier(browser)] = world
        }
        window.setFrame(displayFrame(for: world), display: true, animate: true)
    }

    private func controller(named name: String) -> AgentWindowController? {
        let needle = name.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return nil }
        // Exact stable ids win over any name resolution — agent-to-agent
        // calls address each other by id, never by fuzzy name.
        if let byID = windows.first(where: { $0.agentID == needle }) {
            return byID
        }
        // An id prefix (≥ 8 chars) counts only when it is UNIQUE — prefix
        // comfort for orchestrators, never a guessing back door. Ambiguous
        // prefixes deliberately match nothing.
        if needle.count >= 8 {
            let prefixMatches = windows.filter { $0.agentID.lowercased().hasPrefix(needle.lowercased()) }
            if prefixMatches.count == 1 { return prefixMatches[0] }
            if prefixMatches.count > 1 { return nil }
        }
        let lower = needle.lowercased()
        if let exact = windows.first(where: { $0.name.lowercased() == lower }) {
            return exact
        }
        // Fuzzy rescue against the names of the actually open windows — covers
        // custom names ("Edtor" -> "Editor") and STT letter drift ("Sky" -> "Skye").
        if let match = IntentParser.fuzzyMatch(needle, in: windows.map(\.name)) {
            return windows.first { $0.name == match }
        }
        return nil
    }

    /// Resolve a spoken name to the actual name of an open window (exact match
    /// first, then fuzzy). Used by the voice layer for confirmations.
    func resolveAgentName(_ name: String) -> String? {
        controller(named: name)?.name
    }

    private func firstFocusTarget() -> FocusRailTarget? {
        if let controller = currentProjectWindows.first {
            return .agent(controller.agentID)
        }
        if let browser = browserWindows.first {
            return .browser(browser.id)
        }
        return nil
    }

    @discardableResult
    func focus(name: String) -> Bool {
        guard let controller = controller(named: name) else { return false }
        if !isInCurrentProject(controller),
           let workspace = controller.workspace,
           let project = projects.first(where: {
               ProjectWindowScope.isVisible(workspace: workspace, currentProjectPath: $0.path)
           }) {
            // Focusing an agent is also a valid way to enter its project page;
            // the live card itself is never pulled over from a different page.
            switchProject(to: project.id)
        }
        guard isInCurrentProject(controller) else { return false }
        if let _ = workspaceVisibleFrame() {
            focusedTarget = .agent(controller.agentID)
            applyFocusPresentation(animated: true)
        }
        controller.window.makeKeyAndOrderFront(nil)
        activateApp()
        lastFocused = controller.name
        return true
    }

    @discardableResult
    private func focus(browserID: String) -> Bool {
        guard let browser = browserWindows.first(where: { $0.id == browserID }) else { return false }
        lastFocusedBrowserID = browser.id
        if let _ = workspaceVisibleFrame() {
            focusedTarget = .browser(browser.id)
            applyFocusPresentation(animated: true)
        }
        browser.window.makeKeyAndOrderFront(nil)
        activateApp()
        return true
    }

    @discardableResult
    func focusBrowser(id: String) -> Bool {
        focus(browserID: id)
    }

    /// Legacy task send for typed/bridge compatibility paths. User voice uses
    /// `dispatchTaskFromUser` so it cannot fall back to lead-bound board or
    /// MCP inbox delivery.
    ///
    /// - **Orchestrable** providers (Claude, Codex, Gemini, OpenCode): structured
    ///   MCP inbox delivery only — same protocol as the bridge.
    /// - **Non-orchestrable** (Qwen, Grok, plain shell): type the task into the
    ///   PTY. These cards cannot receive MCP work; saying "agent not found"
    ///   when Rocky (Qwen) is sitting on the canvas was a false negative.
    ///
    /// Bridge/orchestrator code must keep calling `deliverTask` /
    /// `deliverTaskResult` directly so unsupported providers stay MCP-strict.
    ///
    /// Last failure copy for voice/bar (single speaker — avoid double TTS).
    /// Cleared on each `sendTask` entry; set only when returning false with a
    /// user-facing reason. Callers should prefer this over a generic message.
    private(set) var lastSendTaskFailureMessage: String?
    /// Legacy peer-bus failure copy, kept separate from the direct user-task
    /// failure copy so bridged/board requests remain honest.
    private(set) var lastPeerMessageFailureMessage: String?
    /// Failure copy for the direct user-to-agent dispatch path.
    private(set) var lastTaskDispatchFailureMessage: String?

    /// User/Voice dispatch path: persist a normal task activity, then place a
    /// short labeled envelope into the target provider's composer. This is not
    /// an MCP inbox pull; MCP remains available to the receiving agent for
    /// tools, spawning and reporting after the task is visible in its TUI.
    @discardableResult
    func dispatchTaskFromUser(
        toName: String,
        text: String,
        sourceName: String = "Grok Voice"
    ) -> TaskActivity? {
        lastTaskDispatchFailureMessage = nil
        guard let controller = controller(named: toName) else {
            lastTaskDispatchFailureMessage = "\(toName) ist nicht geöffnet oder kein gültiges Agentenziel."
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastTaskDispatchFailureMessage = "Die Aufgabe ist leer."
            return nil
        }
        guard !controller.isProviderMissing else {
            lastTaskDispatchFailureMessage = "\(controller.name): Die \(controller.provider.label)-CLI fehlt. Aufgabe nicht gesendet."
            return nil
        }
        let source = PeerMessaging.clean(sourceName, max: 80) ?? "PaintADE"
        guard let activity = makeAssignedTask(
            for: controller,
            text: trimmed,
            sourceName: source,
            sourceAgentID: nil,
            expectedOutput: nil,
            runID: nil,
            depth: 0,
            required: true,
            planEntryID: nil
        ) else {
            lastTaskDispatchFailureMessage = "\(controller.name) konnte die Aufgabe gerade nicht übernehmen."
            return nil
        }

        // The actual write is readiness-gated and can remain queued while the
        // provider is booting; a later timeout marks the same durable row as
        // failed. Persistence happens first so the UI and receipt handler have
        // a stable correlation id even when the provider is already ready.
        let envelope = DirectTaskEnvelope.make(
            source: source,
            taskID: activity.id,
            text: trimmed
        )
        recordAssignedTask(activity, to: controller, actor: .user)
        onUserTaskDispatched?(activity)
        _ = controller.sendDirectTaskInput(
            TerminalInput.submitting(envelope),
            taskID: activity.id
        )
        return activity
    }

    /// The agent-card frame is exposed read-only for workspace overlays such
    /// as the Buddy's dispatch packet animation.
    func agentFrame(idOrName: String) -> NSRect? {
        controller(named: idOrName)?.window.frame
    }

    private func handleDirectTaskInputFlushed(
        controller: AgentWindowController,
        taskID: String
    ) {
        guard let acknowledged = acknowledgeTask(id: taskID, actorName: controller.name) else { return }
        onUserTaskDeliveryChanged?(acknowledged, true)
    }

    /// Legacy user-originated peer messages enter the same durable peer bus
    /// that agents use. The body is persisted first; the provider only
    /// receives a short inbox wake-up and pulls the message itself.
    @discardableResult
    func sendPeerMessageFromUser(toName: String, text: String) -> PeerMessage? {
        lastPeerMessageFailureMessage = nil
        do {
            return try sendPeerMessage(
                toIDOrName: toName,
                body: text,
                conversationID: nil,
                replyToID: nil,
                authority: .user
            )
        } catch let error as PeerMessagingError {
            switch error {
            case .unauthorized:
                lastPeerMessageFailureMessage = "Keine Berechtigung für Peer-Nachrichten."
            case .invalidArgs(let message):
                lastPeerMessageFailureMessage = message
            case .notFound:
                lastPeerMessageFailureMessage = "\(toName) ist nicht geöffnet oder kein gültiges Peer-Ziel."
            case .conflict(let message):
                lastPeerMessageFailureMessage = message
            case .persistence:
                lastPeerMessageFailureMessage = "Peer-Nachricht konnte nicht dauerhaft gespeichert werden."
            }
            return nil
        } catch {
            lastPeerMessageFailureMessage = "Peer-Nachricht konnte nicht gesendet werden."
            return nil
        }
    }

    /// When heavy runs are parked and a board session/lead exists, this legacy
    /// typed path uses **board assign** so `paintade collect` can see results.
    @discardableResult
    func sendTask(toName name: String, text: String, sourceName: String? = nil, sourceAgentID: String? = nil, expectedOutput: String? = nil, runID: String? = nil, required: Bool = true) -> Bool {
        lastSendTaskFailureMessage = nil
        guard let controller = controller(named: name) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // Board product path (PR4): voice/typed → board assign only when a
        // lead is elected — no soft-elect. F4: never fall through to untagged
        // PTY/MCP (collect would stay empty while the TUI saw free text).
        if !heavyRunsEnabled, BoardProviders.isBoardCapable(controller.provider.id) {
            let leadElected = boardCenter.meta?.leadAgentID != nil
                || agentRecords().contains(where: { $0.isOrchestrator })
            if leadElected {
                do {
                    ensureBoardSession()
                    _ = try assignBoardTask(
                        toNameOrID: controller.agentID,
                        text: trimmed,
                        assignedBy: sourceName.flatMap { resolveAgentName($0) } ?? "user",
                        authority: .user
                    )
                    controller.lastTask = trimmed
                    // assignBoardTask already notifies activity
                    return true
                } catch let error as BoardError {
                    // Single speaker: VoiceCoordinator reads lastSendTaskFailureMessage.
                    lastSendTaskFailureMessage = "Board-Aufgabe an \(controller.name): \(error.germanMessage)"
                    return false
                } catch {
                    lastSendTaskFailureMessage = "Board-Aufgabe an \(controller.name) konnte nicht zugestellt werden."
                    return false
                }
            }
        }

        if controller.canReceiveMCPTaskDelivery() {
            // A source that does not resolve to a real open card is dropped —
            // activity attribution is trust-bound, never free text.
            let ok = deliverTask(
                to: controller,
                text: trimmed,
                sourceName: sourceName.flatMap { resolveAgentName($0) },
                sourceAgentID: sourceAgentID,
                expectedOutput: expectedOutput,
                runID: runID,
                required: required
            ) != nil
            if !ok {
                lastSendTaskFailureMessage = "\(controller.name) ist da, aber die Aufgabe konnte ich gerade nicht zustellen. Prüfe, ob die CLI läuft."
            }
            return ok
        }

        // PTY fallback for Qwen / Grok / terminal (no board session/lead).
        if controller.isProviderMissing {
            lastSendTaskFailureMessage = "\(controller.name): Die \(controller.provider.label)-CLI fehlt. Aufgabe nicht gesendet."
            return false
        }
        controller.lastTask = trimmed
        // Queue-or-send: false only means "not this instant" (busy TUI) — the
        // line sits in pendingInputs until the next provider prompt. Voice
        // still treats that as accepted so the user is not told Rocky vanished.
        _ = controller.sendInput(TerminalInput.submitting(trimmed))
        return true
    }

    /// Why a structured delivery could not be created. Surfaces MCP capability
    /// failures separately from missing CLI / closed cards so the bridge and
    /// orchestrator see an honest reason instead of a generic "CLI fehlt".
    enum TaskDeliveryFailure: Equatable {
        case targetGone
        case providerMissing
        case mcpUnavailable
        case runIneligible
    }

    /// Bridge delivery by exact id or (fallback) name.
    @discardableResult
    func deliverTask(toIDOrName target: String, text: String, sourceName: String?, sourceAgentID: String? = nil, expectedOutput: String? = nil, runID: String? = nil, depth: Int = 0, required: Bool = true, planEntryID: String? = nil, actor: RunActor = .user) -> TaskActivity? {
        deliverTaskResult(
            toIDOrName: target,
            text: text,
            sourceName: sourceName,
            sourceAgentID: sourceAgentID,
            expectedOutput: expectedOutput,
            runID: runID,
            depth: depth,
            required: required,
            planEntryID: planEntryID,
            actor: actor
        ).task
    }

    /// The shared delivery path for voice, URL and bridge hand-offs. Creates
    /// the task record (stable id, exact source/target agent ids when known)
    /// and persists it. The record stores the RAW assignment server-side. The
    /// target receives only a content-free MCP wake-up and pulls its own task
    /// with `next_task`.
    @discardableResult
    func deliverTask(
        to controller: AgentWindowController,
        text: String,
        sourceName: String?,
        sourceAgentID: String? = nil,
        expectedOutput: String? = nil,
        runID: String? = nil,
        depth: Int = 0,
        required: Bool = true,
        planEntryID: String? = nil,
        actor: RunActor = .user
    ) -> TaskActivity? {
        deliverTaskResult(
            to: controller,
            text: text,
            sourceName: sourceName,
            sourceAgentID: sourceAgentID,
            expectedOutput: expectedOutput,
            runID: runID,
            depth: depth,
            required: required,
            planEntryID: planEntryID,
            actor: actor
        ).task
    }

    func deliverTaskResult(
        toIDOrName target: String,
        text: String,
        sourceName: String?,
        sourceAgentID: String? = nil,
        expectedOutput: String? = nil,
        runID: String? = nil,
        depth: Int = 0,
        required: Bool = true,
        planEntryID: String? = nil,
        actor: RunActor = .user
    ) -> (task: TaskActivity?, failure: TaskDeliveryFailure?) {
        guard let controller = controller(named: target) else {
            return (nil, .targetGone)
        }
        return deliverTaskResult(
            to: controller,
            text: text,
            sourceName: sourceName,
            sourceAgentID: sourceAgentID,
            expectedOutput: expectedOutput,
            runID: runID,
            depth: depth,
            required: required,
            planEntryID: planEntryID,
            actor: actor
        )
    }

    func deliverTaskResult(
        to controller: AgentWindowController,
        text: String,
        sourceName: String?,
        sourceAgentID: String? = nil,
        expectedOutput: String? = nil,
        runID: String? = nil,
        depth: Int = 0,
        required: Bool = true,
        planEntryID: String? = nil,
        actor: RunActor = .user
    ) -> (task: TaskActivity?, failure: TaskDeliveryFailure?) {
        // Every task delivery is a structured MCP capability, never a
        // best-effort terminal paste. A user may still open an unsupported
        // provider card, but it cannot be handed work through this protocol.
        if !controller.canReceiveMCPTaskDelivery() {
            return (nil, .mcpUnavailable)
        }
        if controller.isProviderMissing {
            return (nil, .providerMissing)
        }
        guard let activity = makeAssignedTask(
            for: controller,
            text: text,
            sourceName: sourceName,
            sourceAgentID: sourceAgentID,
            expectedOutput: expectedOutput,
            runID: runID,
            depth: depth,
            required: required,
            planEntryID: planEntryID
        ) else {
            // makeAssignedTask refuses missing CLI and ineligible runs; CLI
            // was already checked above, so the remaining case is run membership.
            return (nil, .runIneligible)
        }
        controller.wakeForMCPTask(taskID: activity.id)
        recordAssignedTask(activity, to: controller, actor: actor)
        return (activity, nil)
    }

    /// Build an assignment before delivery. A first task needs a real stable
    /// ID before provider startup so its queued briefing can be acknowledged
    /// through the MCP receipt protocol after the provider becomes ready.
    private func makeAssignedTask(
        for controller: AgentWindowController,
        text: String,
        sourceName: String?,
        sourceAgentID: String? = nil,
        expectedOutput: String? = nil,
        runID: String? = nil,
        depth: Int = 0,
        required: Bool = true,
        planEntryID: String? = nil
    ) -> TaskActivity? {
        // A card whose provider CLI is missing will never execute work —
        // refuse the delivery instead of pretending it landed.
        guard !controller.isProviderMissing else { return nil }
        let now = Date()
        var activity = TaskActivity(
            id: UUID().uuidString,
            targetName: controller.name,
            sourceName: sourceName,
            text: text,
            state: .assigned,
            createdAt: now,
            updatedAt: now
        )
        activity.targetAgentID = controller.agentID
        activity.sourceAgentID = sourceAgentID
        activity.expectedOutput = expectedOutput
        activity.runID = runID
        activity.depth = depth
        activity.required = required
        activity.planEntryID = planEntryID
        // Revalidate run membership at the delivery choke point: a gated
        // delegation confirmed up to 20 s later must not land in a run that
        // was paused/cancelled/finished in the meantime.
        if let runID {
            guard let run = runCenter.run(id: runID), run.status.isActive,
                  run.status != .paused, run.status != .suspended else {
                return nil
            }
        }
        return activity
    }

    /// Persist only after a concrete delivery mechanism has been chosen:
    /// a readiness-gated terminal input or Gemini's launch-time message.
    private func recordAssignedTask(_ activity: TaskActivity, to controller: AgentWindowController, actor: RunActor) {
        controller.lastTask = activity.text
        taskActivities.insert(activity, at: 0)
        // Keep the overview compact and bounded while retaining a useful
        // restart-safe history. RUN-AWARE: rows of non-terminal runs are
        // NEVER pruned — the completion gate's evidence (G2–G6) must not be
        // destroyed by the UI compactor. Outside runs: terminal entries
        // prune before active hand-offs, then by age.
        if taskActivities.count > 80 {
            taskActivities = TaskActivity.pruned(
                taskActivities,
                cap: 80,
                activeRunIDs: Set(runCenter.runs.filter { $0.status.isActive }.map { $0.id })
            )
        }
        store.saveTaskActivities(taskActivities)
        armTaskReceipt(for: activity)
        onActivityChanged?()
        // Run trail: creation is recorded here (creation never passes through
        // transitionTask); status recompute may promote planning → running.
        if let runID = activity.runID {
            runCenter.recordEvent(
                .taskCreated, runID: runID, actor: actor,
                taskID: activity.id, agentID: controller.agentID,
                outcome: "assigned",
                detail: activity.depth > 0 ? "depth:\(activity.depth)" : (activity.required ? "" : "optional")
            )
            runCenter.recomputeDerivedStatus(runID: runID)
        }
    }

    // MARK: Task protocol operations (exact ids, real state transitions)

    func task(id: String) -> TaskActivity? {
        if let exact = taskActivities.first(where: { $0.id == id }) { return exact }
        // Same unique-prefix rule as agent addressing.
        guard id.count >= 8 else { return nil }
        let prefixMatches = taskActivities.filter { $0.id.lowercased().hasPrefix(id.lowercased()) }
        return prefixMatches.count == 1 ? prefixMatches[0] : nil
    }

    func tasks() -> [TaskActivity] { taskActivities }

    /// Worker inbox pull — the one required receipt step.
    ///
    /// Returns, in order:
    /// 1. the worker's already-open task (acknowledged + claimed by them), so
    ///    a second `next_task` does not skip ahead while work is in flight;
    /// 2. otherwise the oldest unclaimed `assigned` row for that agent.
    ///
    /// A first pull claims the row, moves it to `acknowledged`, and settles
    /// the delivery receipt. A separate `ack` is not required.
    ///
    /// Trail action (`TaskClaimTrail`) is part of the return value so audit
    /// and run-events are not freelanced in the bridge.
    func claimNextAssignedTask(forAgentID agentID: String) -> TaskClaimTrail.PullResult? {
        // Selection is pure (`TaskInboxPull`); mutation stays here.
        let selection = TaskInboxPull.select(forAgentID: agentID, tasks: taskActivities)
        switch selection {
        case .reentry(let taskID):
            guard let task = taskActivities.first(where: { $0.id == taskID }) else { return nil }
            markAgentReadyFromMCP(agentID: agentID)
            let action = TaskClaimTrail.action(for: selection, taskAfter: task, agentID: agentID)
            return TaskClaimTrail.PullResult(task: task, action: action)

        case .finishReceipt(let taskID):
            let workerName = agentRegistry[agentID]?.name
            markAgentReadyFromMCP(agentID: agentID)
            // Rare: claimed but still assigned (crash mid-transition). Finish
            // the receipt; trail action may catch up observability.
            let after: TaskActivity?
            if let opened = acknowledgeTask(id: taskID, actorName: workerName) {
                after = opened
            } else {
                after = taskActivities.first(where: { $0.id == taskID })
            }
            guard let task = after else { return nil }
            let action = TaskClaimTrail.action(for: selection, taskAfter: task, agentID: agentID)
            return TaskClaimTrail.PullResult(task: task, action: action)

        case .claim(let taskID):
            guard let index = taskActivities.firstIndex(where: { $0.id == taskID }) else { return nil }
            guard taskActivities[index].claimedByAgentID == nil else { return nil }
            let workerName = agentRegistry[agentID]?.name
            taskActivities[index].claimedByAgentID = agentID
            taskActivities[index].claimedAt = Date()
            taskActivities[index].updatedAt = Date()
            store.saveTaskActivities(taskActivities)
            guard taskActivities[index].isVerifiedInboxClaim(by: agentID) else { return nil }
            markAgentReadyFromMCP(agentID: agentID)
            // Claim is the receipt: auto-ack so workers go pull → work → report.
            let after: TaskActivity
            if let opened = acknowledgeTask(id: taskID, actorName: workerName) {
                after = opened
            } else {
                after = taskActivities.first(where: { $0.id == taskID }) ?? taskActivities[index]
            }
            let action = TaskClaimTrail.action(for: selection, taskAfter: after, agentID: agentID)
            return TaskClaimTrail.PullResult(task: after, action: action)

        case .empty:
            return nil
        }
    }

    func isClaimed(_ task: TaskActivity, by agentID: String) -> Bool {
        task.isVerifiedInboxClaim(by: agentID)
    }

    /// Durable trail mark after audit/run emit. Must run only after the
    /// bridge successfully recorded trail side effects.
    func markClaimTrailRecorded(taskID: String, at date: Date = Date()) {
        guard let index = taskActivities.firstIndex(where: { $0.id == taskID }) else { return }
        if taskActivities[index].claimTrailRecordedAt != nil { return }
        taskActivities[index].claimTrailRecordedAt = date
        taskActivities[index].updatedAt = date
        store.saveTaskActivities(taskActivities)
    }

    /// Bridge/UI helper: whether the named card currently has a verified MCP
    /// delivery channel (session-local, workspace lease, or compatible user
    /// config). Missing cards report false.
    func agentCanReceiveMCPTask(idOrName: String) -> Bool {
        controller(named: idOrName)?.canReceiveMCPTaskDelivery() ?? false
    }

    // MARK: Peer collaboration

    func sendPeerMessage(
        toIDOrName target: String,
        body: String,
        conversationID: String?,
        replyToID: String?,
        authority: CallerAuthority
    ) throws -> PeerMessage {
        guard authority != .none else { throw PeerMessagingError.unauthorized }
        guard let targetRecord = agentRecord(idOrName: target) else { throw PeerMessagingError.notFound }
        guard !(Provider.resolve(id: targetRecord.providerID)?.isPlainShell ?? false) else {
            throw PeerMessagingError.invalidArgs("Peer-Ziel muss eine Agentenkarte sein, kein Plain-Terminal.")
        }
        guard let body = PeerMessaging.clean(body, max: PeerMessaging.maxMessageLength) else {
            throw PeerMessagingError.invalidArgs("Nachricht fehlt oder ist zu lang.")
        }
        let conversation = conversationID.flatMap { PeerMessaging.clean($0, max: PeerMessaging.maxConversationIDLength) }
        if conversationID != nil, conversation == nil {
            throw PeerMessagingError.invalidArgs("conversation_id ist leer oder zu lang.")
        }
        let replyTo = replyToID.flatMap { PeerMessaging.clean($0, max: 160) }
        if replyToID != nil, replyTo == nil {
            throw PeerMessagingError.invalidArgs("reply_to ist leer oder zu lang.")
        }

        let senderAgentID: String?
        let senderName: String
        switch authority {
        case .user:
            senderAgentID = nil
            senderName = "user"
        case .agent(let identity):
            senderAgentID = identity.agentID
            senderName = identity.name
        case .none:
            throw PeerMessagingError.unauthorized
        }
        let now = Date()
        let message = PeerMessage(
            id: "msg_\(UUID().uuidString)",
            senderAgentID: senderAgentID,
            senderName: senderName,
            targetAgentID: targetRecord.id,
            targetName: targetRecord.name,
            body: body,
            conversationID: conversation,
            replyToID: replyTo,
            status: .queued,
            createdAt: now,
            deliveredAt: nil,
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )
        guard store.savePeerMessage(message) else { throw PeerMessagingError.persistence }
        guard let targetController = controller(named: targetRecord.name) else {
            _ = store.updatePeerMessage(
                id: message.id,
                status: .failed,
                completedAt: now,
                error: "Ziel-Agent ist nicht mehr geöffnet."
            )
            throw PeerMessagingError.notFound
        }
        _ = targetController.wakeForPeerMessage(messageID: message.id)
        onActivityChanged?()
        return store.loadPeerMessage(id: message.id) ?? message
    }

    private func handlePeerDeliveryReceipt(messageID: String, delivered: Bool) {
        guard let message = store.loadPeerMessage(id: messageID), !message.status.isTerminal else { return }
        if delivered {
            // The PTY/control write only delivered the wake-up. The message
            // becomes delivered when the agent actually reads its inbox.
            // Keeping it unread prevents a fast wake-up from consuming the
            // durable message before MCP/CLI can pull it.
        } else {
            // A failed wake-up is retryable: keep the message queued instead
            // of turning a transport hiccup into a terminal message failure.
            _ = store.updatePeerMessage(
                id: messageID,
                status: .queued,
                error: "Peer-Wakeup konnte nicht zugestellt werden."
            )
        }
        onActivityChanged?()
    }

    func peerInbox(for authority: CallerAuthority, limit: Int) throws -> [PeerMessage] {
        switch authority {
        case .user:
            return store.loadPeerMessages(limit: limit)
        case .agent(let identity):
            var messages = store.loadPeerMessages(
                targetAgentID: identity.agentID,
                limit: max(1, min(limit, PeerMessaging.maxInboxLimit)),
                unreadOnly: true
            )
            let readAt = Date()
            for index in messages.indices {
                let message = messages[index]
                guard store.updatePeerMessage(
                    id: message.id,
                    status: .delivered,
                    deliveredAt: message.deliveredAt ?? readAt,
                    inboxReadAt: readAt,
                    error: nil
                ) else { throw PeerMessagingError.persistence }
                messages[index].status = .delivered
                messages[index].deliveredAt = message.deliveredAt ?? readAt
                messages[index].inboxReadAt = readAt
                messages[index].error = nil
            }
            return messages
        case .none:
            throw PeerMessagingError.unauthorized
        }
    }

    func peerMessage(id: String, for authority: CallerAuthority) throws -> PeerMessage {
        guard let message = store.loadPeerMessage(id: id) else { throw PeerMessagingError.notFound }
        switch authority {
        case .user:
            return message
        case .agent(let identity):
            guard message.targetAgentID == identity.agentID || message.senderAgentID == identity.agentID else {
                throw PeerMessagingError.unauthorized
            }
            return message
        case .none:
            throw PeerMessagingError.unauthorized
        }
    }

    func completePeerMessage(
        id: String,
        status: PeerMessageStatus,
        error: String?,
        authority: CallerAuthority
    ) throws -> PeerMessage {
        guard status == .processing || status == .complete || status == .failed else {
            throw PeerMessagingError.invalidArgs("status muss processing, complete oder failed sein.")
        }
        let message = try peerMessage(id: id, for: authority)
        if case .agent(let identity) = authority, message.targetAgentID != identity.agentID {
            throw PeerMessagingError.unauthorized
        }
        if case .agent = authority, message.inboxReadAt == nil {
            throw PeerMessagingError.conflict("Zuerst paintade_inbox lesen — erst der Inbox-Pull übernimmt die Nachricht.")
        }
        guard PeerMessageStatus.allowsTransition(from: message.status, to: status) else {
            throw PeerMessagingError.conflict(
                "Ungültiger Peer-Statuswechsel: \(message.status.rawValue) → \(status.rawValue)."
            )
        }
        let now = Date()
        let completedAt = status.isTerminal ? now : nil
        let cleanError = error.flatMap { PeerMessaging.clean($0, max: 2_000) }
        guard store.updatePeerMessage(
            id: id,
            status: status,
            completedAt: completedAt,
            error: cleanError
        ) else { throw PeerMessagingError.persistence }
        onActivityChanged?()
        return store.loadPeerMessage(id: id) ?? message
    }

    func writePeerMemory(
        scope: PeerMemoryScope,
        scopeID requestedScopeID: String?,
        key rawKey: String,
        value rawValue: String,
        authority: CallerAuthority
    ) throws -> PeerMemoryEntry {
        guard authority != .none else { throw PeerMessagingError.unauthorized }
        guard let key = PeerMessaging.clean(rawKey, max: PeerMessaging.maxKeyLength),
              let value = PeerMessaging.clean(rawValue, max: PeerMessaging.maxMemoryValueLength) else {
            throw PeerMessagingError.invalidArgs("Memory-Key oder Wert fehlt bzw. ist zu lang.")
        }
        let scopeID: String
        switch scope {
        case .shared:
            scopeID = "workspace"
        case .thread:
            guard let requestedScopeID = requestedScopeID.flatMap({ PeerMessaging.clean($0, max: PeerMessaging.maxConversationIDLength) }) else {
                throw PeerMessagingError.invalidArgs("thread-Memory braucht eine conversation_id.")
            }
            scopeID = requestedScopeID
        case .agent:
            switch authority {
            case .agent(let identity):
                if let requestedScopeID, requestedScopeID != identity.agentID {
                    throw PeerMessagingError.unauthorized
                }
                scopeID = identity.agentID
            case .user:
                guard let requestedScopeID = requestedScopeID.flatMap({ PeerMessaging.clean($0, max: 160) }) else {
                    throw PeerMessagingError.invalidArgs("agent-Memory braucht eine agent_id.")
                }
                scopeID = requestedScopeID
            case .none:
                throw PeerMessagingError.unauthorized
            }
        }
        let authorAgentID: String?
        let authorName: String
        switch authority {
        case .user:
            authorAgentID = nil
            authorName = "user"
        case .agent(let identity):
            authorAgentID = identity.agentID
            authorName = identity.name
        case .none:
            throw PeerMessagingError.unauthorized
        }
        let now = Date()
        let entry = PeerMemoryEntry(
            id: "mem_\(UUID().uuidString)",
            scope: scope,
            scopeID: scopeID,
            key: key,
            value: value,
            authorAgentID: authorAgentID,
            authorName: authorName,
            createdAt: now,
            updatedAt: now
        )
        guard store.savePeerMemory(entry) else { throw PeerMessagingError.persistence }
        onActivityChanged?()
        return store.loadPeerMemory(scope: scope, scopeID: scopeID, key: key, limit: 1).first ?? entry
    }

    func readPeerMemory(
        scope: PeerMemoryScope?,
        scopeID: String?,
        key: String?,
        query: String?,
        limit: Int,
        authority: CallerAuthority
    ) throws -> [PeerMemoryEntry] {
        guard authority != .none else { throw PeerMessagingError.unauthorized }
        let entries = store.loadPeerMemory(scope: scope, scopeID: scopeID, key: key, query: query, limit: 200)
        switch authority {
        case .user:
            return Array(entries.prefix(limit))
        case .agent(let identity):
            let visible = entries.filter { entry in
                entry.scope == .shared || entry.scope == .thread ||
                    (entry.scope == .agent && entry.scopeID == identity.agentID)
            }
            return Array(visible.prefix(max(1, min(limit, 200))))
        case .none:
            throw PeerMessagingError.unauthorized
        }
    }

    func nextAssignedTask(forAgentID agentID: String) -> TaskActivity? {
        taskActivities
            .filter { $0.targetAgentID == agentID && $0.state == .assigned }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }
            .first
    }

    /// Agent confirms receipt (`paintade ack`). assigned → acknowledged.
    @discardableResult
    func acknowledgeTask(id: String, actorName: String? = nil) -> TaskActivity? {
        let task = transitionTask(id: id, to: .acknowledged, actorName: actorName)
        if let task {
            settleTaskReceipt(task.id)
            controllerForTask(task)?.settleInitialTaskReceipt(taskID: task.id)
        }
        return task
    }

    /// The binding report: done | failed with a result and optional next
    /// step. A done without a real report text is refused — the protocol
    /// does not allow inventing results.
    @discardableResult
    func reportTask(id: String, outcome: TaskActivityState, result: String?, nextStep: String? = nil, actorName: String? = nil, actor: RunActor = .user, resultOrigin: TaskResultOrigin? = nil) -> TaskActivity? {
        guard outcome == .done || outcome == .failed else { return nil }
        if outcome == .done, (result ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil // no success without an actual result
        }
        let task = transitionTask(id: id, to: outcome, actorName: actorName, actor: actor) { task in
            task.result = result
            task.resultOrigin = resultOrigin ?? TaskResultOrigin.reported(by: actor, outcome: outcome)
            task.nextStep = nextStep
        }
        if let task {
            settleTaskReceipt(task.id)
            controllerForTask(task)?.settleInitialTaskReceipt(taskID: task.id)
        }
        return task
    }

    /// blocked carries the reason in `result` so the overview and the
    /// orchestrator see WHAT is missing.
    @discardableResult
    func blockTask(id: String, reason: String, nextStep: String? = nil, actorName: String? = nil, actor: RunActor = .user, resultOrigin: TaskResultOrigin? = nil) -> TaskActivity? {
        let task = transitionTask(id: id, to: .blocked, actorName: actorName, actor: actor) { task in
            task.result = reason
            task.resultOrigin = resultOrigin ?? TaskResultOrigin.reported(by: actor, outcome: .blocked)
            task.nextStep = nextStep
        }
        if let task {
            settleTaskReceipt(task.id)
            controllerForTask(task)?.settleInitialTaskReceipt(taskID: task.id)
        }
        return task
    }

    /// Re-delivers the assignment to the same agent and re-opens the task
    /// (blocked/failed → assigned), incrementing retryCount.
    @discardableResult
    func retryTask(id: String, actorName: String? = nil, actor: RunActor = .user) -> TaskActivity? {
        guard let existing = task(id: id) else { return nil }
        guard let controller = controllerForTask(existing) else { return nil }
        // Provider configuration is session state, not a permanent promise.
        // A retry after an MCP config was removed must fail here, before the
        // task is re-opened and before a new receipt deadline is armed.
        guard controller.canReceiveMCPTaskDelivery() else { return nil }
        guard let updated = transitionTask(id: id, to: .assigned, actorName: actorName, actor: actor) else { return nil }
        var retry = TaskClaimTrail.clearedForRetry(updated)
        retry.retryCount += 1
        retry.result = nil
        retry.resultOrigin = nil
        retry.nextStep = nil
        replaceTask(retry)
        controller.lastTask = retry.text
        // Retries re-send the full payload — a worker seeing "Retry N" knows
        // the earlier attempt did not land.
        // Retries re-send the FULL briefing (task id, run line, protocol,
        // retry hint) — not just the bare text.
        controller.wakeForMCPTask(taskID: retry.id)
        armTaskReceipt(for: retry)
        return retry
    }

    /// Cancelled tasks are NOT re-sent. If the payload is still queued
    /// (provider booting), it is withdrawn from the terminal backlog too.
    @discardableResult
    func cancelTask(id: String, actorName: String? = nil, actor: RunActor = .user, reason: String? = nil) -> TaskActivity? {
        guard let cancelled = transitionTask(id: id, to: .cancelled, actorName: actorName, actor: actor, mutate: reason.map { reasonText in { task in
            task.result = reasonText
            task.resultOrigin = actor == .user ? .userCancellation : .appCancellation
        } }) else { return nil }
        controllerForTask(cancelled)?.dropPendingInput(taskID: cancelled.id)
        settleTaskReceipt(cancelled.id)
        controllerForTask(cancelled)?.settleInitialTaskReceipt(taskID: cancelled.id)
        return cancelled
    }

    // MARK: Runs (façades over RunCenter — UI, bar, voice and bridge share one path)

    /// User-driven run start. The app elects a lead automatically when none
    /// exists: the focused provider card wins, otherwise the first ready
    /// provider. The visible role badge is therefore status, never setup the
    /// user has to perform before issuing a mission.
    @discardableResult
    func startRun(goal: String, security: RunSecuritySnapshot) -> Run? {
        guard runCenter.activeRun() == nil else { return nil }
        let orchestrator: AgentRecord?
        if let elected = agentRegistry.values.first(where: { $0.isOrchestrator && $0.state != .failed }) {
            orchestrator = elected
        } else if let candidate = automaticLeadCandidate() {
            _ = toggleOrchestrator(named: candidate.name)
            orchestrator = agentRegistry[candidate.agentID]
        } else {
            orchestrator = nil
        }
        guard let orchestrator else { return nil }
        let run = runCenter.startRun(
            goal: goal,
            orchestratorAgentID: orchestrator.id,
            orchestratorName: orchestrator.name,
            limits: runLimits,
            security: security
        )
        if let controller = windows.first(where: { $0.agentID == orchestrator.id }) {
            controller.wakeForRun(run.id)
        }
        return run
    }

    /// An authenticated MCP `run status` from the elected lead is the
    /// delivery receipt for the compact terminal wake-up. Calls from users,
    /// workers and other runs deliberately have no effect.
    func settleRunWakeup(runID: String, agentID: String) {
        guard let run = runCenter.run(id: runID),
              run.orchestratorAgentID == agentID,
              let controller = windows.first(where: { $0.agentID == agentID }) else { return }
        controller.settleRunWakeupReceipt(runID: runID)
    }

    private func automaticLeadCandidate() -> AgentWindowController? {
        let candidates = windows.map { controller in
            let state = agentRegistry[controller.agentID]?.state ?? .created
            return AutomaticLeadSelection.Candidate(
                agentID: controller.agentID,
                isFocused: controller.name == lastFocused,
                isUsable: !controller.provider.isPlainShell && !controller.isProviderMissing && state != .failed,
                state: state
            )
        }
        guard let agentID = AutomaticLeadSelection.preferredAgentID(in: candidates) else { return nil }
        return windows.first(where: { $0.agentID == agentID })
    }

    /// Pause is also a delivery boundary. A control request that is still
    /// polling an OpenCode card must be revoked before the run becomes
    /// paused, otherwise it could append a mission after the user stopped it.
    @discardableResult
    func pauseRun(_ runID: String) -> Run? {
        guard let existing = runCenter.run(id: runID) else { return nil }
        windows.first(where: { $0.agentID == existing.orchestratorAgentID })?
            .cancelRunWakeupReceipt(runID: runID)
        return runCenter.pauseRun(runID)
    }

    /// User-driven resume. Suspended runs require a live orchestrator card
    /// (checked here so UI/bar/voice/bridge enforce ONE path). Types the
    /// recovery notice — with the interrupted-task list only after a relaunch
    /// (a pause-resume never claims interruptions).
    @discardableResult
    func resumeRun(_ runID: String) -> Run? {
        guard let before = runCenter.run(id: runID) else { return nil }
        if before.status == .suspended,
           !agentRegistry.values.contains(where: { $0.isOrchestrator && $0.state != .failed }) {
            return nil
        }
        guard let run = runCenter.resumeRun(runID) else { return nil }
        if let controller = windows.first(where: { $0.agentID == run.orchestratorAgentID }) {
            let relaunched = before.status == .suspended
            let interruptedIDs = relaunched
                ? runCenter.runTasks(run.id).filter { $0.state == .interrupted }.map { $0.id }
                : []
            controller.wakeForRun(run.id, text: RunBriefing.recoveryNotice(run: run, relaunched: relaunched, interruptedTaskIDs: interruptedIDs))
        }
        return run
    }

    /// Cancel a run and sweep every non-terminal run task through the
    /// cancelTask choke point (reason carried so G4 sees honest drops).
    @discardableResult
    func cancelRun(_ runID: String, reason: String?, actor: RunActor, actorName: String?) -> Run? {
        if let existing = runCenter.run(id: runID) {
            windows.first(where: { $0.agentID == existing.orchestratorAgentID })?
                .cancelRunWakeupReceipt(runID: runID)
        }
        let taskIDs = runCenter.runTasks(runID)
            .filter { !$0.state.isTerminal }
            .map { $0.id }
        let cancelled = runCenter.cancelRun(runID, reason: reason, actor: actor)
        guard cancelled != nil else { return nil }
        for taskID in taskIDs {
            _ = cancelTask(id: taskID, actorName: actorName, actor: actor, reason: reason ?? "run-cancelled")
        }
        return cancelled
    }

    /// Single choke point for state transitions: the transition table decides,
    /// everything else (persistence, overview refresh) happens exactly once.
    /// The id is canonicalized through the SAME resolver the read paths use,
    /// so mutations accept exactly what `status` accepts: full ids (any
    /// case) and unique ≥8-char prefixes.
    @discardableResult
    private func transitionTask(
        id: String,
        to newState: TaskActivityState,
        actorName: String? = nil,
        actor: RunActor = .user,
        mutate: ((inout TaskActivity) -> Void)? = nil
    ) -> TaskActivity? {
        guard let canonicalID = task(id: id)?.id else { return nil }
        guard let index = taskActivities.firstIndex(where: { $0.id == canonicalID }) else { return nil }
        guard TaskTransitions.allows(from: taskActivities[index].state, to: newState) else { return nil }
        taskActivities[index].state = newState
        taskActivities[index].updatedAt = Date()
        mutate?(&taskActivities[index])
        store.saveTaskActivities(taskActivities)
        onActivityChanged?()
        // Audit the ACTOR who performed the transition (the resolved bridge
        // principal), not the task's creator — app-internal sweeps pass no
        // actor and fall back to the creator/system attribution.
        auditEvent?(AuditEvent(
            action: "task." + newState.rawValue,
            source: actorName ?? taskActivities[index].sourceName ?? "user",
            target: canonicalID,
            outcome: newState.rawValue
        ))
        // Run event trail: lifecycle events for run tasks are a byproduct of
        // the choke point, so voice/URL/bridge/sweep paths record identically.
        if let runID = taskActivities[index].runID {
            let kind: RunEventKind
            switch newState {
            case .acknowledged: kind = .taskAck
            case .done: kind = .taskDone
            case .blocked: kind = .taskBlocked
            case .failed: kind = .taskFailed
            case .assigned: kind = .taskRetry // creation never passes through here
            case .cancelled: kind = .taskCancelled
            case .interrupted: kind = .taskInterrupted
            }
            runCenter.recordEvent(
                kind, runID: runID, actor: actor,
                taskID: canonicalID, agentID: taskActivities[index].targetAgentID,
                outcome: newState.rawValue,
                detail: taskActivities[index].retryCount > 0 ? "retry:\(taskActivities[index].retryCount)" : ""
            )
            runCenter.recomputeDerivedStatus(runID: runID)
        }
        return taskActivities[index]
    }

    private func replaceTask(_ activity: TaskActivity) {
        guard let index = taskActivities.firstIndex(where: { $0.id == activity.id }) else { return }
        taskActivities[index] = activity
        taskActivities[index].updatedAt = Date()
        store.saveTaskActivities(taskActivities)
        onActivityChanged?()
    }

    private func controllerForTask(_ task: TaskActivity) -> AgentWindowController? {
        // Protocol rows address by exact id and must NOT fall back to names —
        // a reused name is a different agent. The name path exists only for
        // pre-protocol (v4) rows without a target id.
        if let targetAgentID = task.targetAgentID {
            return windows.first { $0.agentID == targetAgentID }
        }
        return controller(named: task.targetName)
    }

    /// Window closed with open work: every non-terminal task of this agent
    /// becomes interrupted (assigned, acknowledged, blocked and failed are
    /// all still "open" in the sense that nobody will ever report on them).
    /// The name fallback covers legacy v4 rows (targetAgentID nil).
    private func interruptOpenTasks(
        of agent: AgentWindowController,
        recomputeRunStatus: Bool = true
    ) {
        var changed = false
        var runTaskIDs: [(String, String)] = [] // (runID, taskID)
        for index in taskActivities.indices where targetsAgent(taskActivities[index], agent)
            && !taskActivities[index].state.isTerminal {
            taskActivities[index].state = AppTerminationCleanup.recoveredTaskState(for: taskActivities[index].state)
            taskActivities[index].updatedAt = Date()
            if let runID = taskActivities[index].runID {
                runTaskIDs.append((runID, taskActivities[index].id))
            }
            changed = true
        }
        if changed {
            store.saveTaskActivities(taskActivities)
            onActivityChanged?()
            for (runID, taskID) in runTaskIDs {
                runCenter.recordEvent(.taskInterrupted, runID: runID, actor: .app, taskID: taskID, agentID: agent.agentID, outcome: "interrupted")
                if recomputeRunStatus {
                    runCenter.recomputeDerivedStatus(runID: runID)
                }
            }
        }
    }

    /// The provider CLI is missing: open tasks of this agent cannot ever be
    /// delivered — fail them with a reason instead of leaving them pending.
    private func failOpenTasks(of agent: AgentWindowController, reason: String) {
        // Do not mutate task rows directly here. The transition choke point
        // writes persistence, audit and run truth together; bypassing it for
        // a missing binary made this particular delivery failure less
        // observable than every other failure path.
        let openTaskIDs = taskActivities
            .filter { targetsAgent($0, agent) && ($0.state == .assigned || $0.state == .acknowledged) }
            .map(\.id)
        for taskID in openTaskIDs {
            guard let failed = transitionTask(id: taskID, to: .failed, actor: .app, mutate: { task in
                task.result = reason
                task.resultOrigin = .appDeliveryFailure
            }) else { continue }
            settleTaskReceipt(failed.id)
            agent.settleInitialTaskReceipt(taskID: failed.id)
        }
    }

    /// Queued input never reached an interactive provider prompt. Mark the
    /// hand-off failed through the same state-transition choke point rather
    /// than leaving a misleading assigned task behind.
    private func failQueuedTasks(_ taskIDs: [String], reason: String) {
        for taskID in Set(taskIDs) {
            settleTaskReceipt(taskID)
            if let failed = transitionTask(
                id: taskID,
                to: .failed,
                actor: .app,
                mutate: { task in
                    task.result = reason
                    task.resultOrigin = .appDeliveryFailure
                }
            ) {
                onUserTaskDeliveryChanged?(failed, false)
            }
        }
    }

    private func failInitialTaskWithoutReceipt(
        _ taskID: String,
        reason: String = "Keine Bestätigung vom Worker innerhalb von 90 Sekunden; Aufgabe nicht als zugestellt bestätigt."
    ) {
        settleTaskReceipt(taskID)
        if let failed = transitionTask(
            id: taskID,
            to: .failed,
            actor: .app,
            mutate: { task in
                task.result = reason
                task.resultOrigin = .appDeliveryFailure
            }
        ) {
            onUserTaskDeliveryChanged?(failed, false)
        }
    }

    private func armTaskReceipt(for task: TaskActivity) {
        settleTaskReceipt(task.id)
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.taskReceiptTimeouts.removeValue(forKey: task.id)
            guard let current = self.task(id: task.id), current.state == .assigned else { return }
            self.failInitialTaskWithoutReceipt(
                task.id,
                reason: "Keine MCP-Bestätigung vom Worker innerhalb von 90 Sekunden; Aufgabe wurde nicht als zugestellt bestätigt."
            )
        }
        taskReceiptTimeouts[task.id] = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + taskReceiptTimeoutInterval, execute: timeout)
    }

    private func settleTaskReceipt(_ taskID: String) {
        taskReceiptTimeouts.removeValue(forKey: taskID)?.cancel()
    }

    private func targetsAgent(_ task: TaskActivity, _ agent: AgentWindowController) -> Bool {
        if let targetAgentID = task.targetAgentID {
            return targetAgentID == agent.agentID
        }
        return task.targetName.caseInsensitiveCompare(agent.name) == .orderedSame
    }

    /// Status snapshot for voice answers (spec §7 Agent Awareness Light):
    /// busy / waiting / idle, the last output line, and the project name.
    func statusInfo(name: String) -> (activity: AgentActivity, lastLine: String?, project: String?)? {
        guard let controller = controller(named: name) else { return nil }
        let projectName = controller.workspace.flatMap { ws in
            projects.first { $0.path == ws }?.name
        }
        return (controller.recorder.activity(now: Date()), controller.recorder.lastLine, projectName)
    }

    /// Short terminal excerpts for the LLM router — only sent when
    /// `awarenessRouting` is enabled in config (opt-in privacy).
    func agentOutputSnippets() -> [(name: String, snippet: String)] {
        windows.compactMap { controller in
            guard let line = controller.recorder.lastLine, !line.isEmpty else { return nil }
            let snippet = line.count > 200 ? String(line.prefix(200)) + " …" : line
            return (controller.name, snippet)
        }
    }

    /// Whether the agent still has an unacknowledged voice-given task (used
    /// by the proactive completion watcher).
    func hasPendingTask(name: String) -> Bool {
        controller(named: name)?.lastTask != nil
    }

    func clearPendingTask(name: String) {
        guard let controller = controller(named: name) else { return }
        controller.lastTask = nil
        setLatestTaskState(for: controller.name, to: .done)
    }

    func activityOverview() -> WorkspaceActivityOverview {
        WorkspaceActivityOverview(
            agents: windows.map { controller in
                WorkspaceActivityOverview.Agent(
                    name: controller.name,
                    provider: controller.provider,
                    activity: controller.recorder.activity(now: Date()),
                    lastLine: controller.recorder.lastLine,
                    isOrchestrator: controller.isOrchestrator,
                    launchState: agentRegistry[controller.agentID]?.state ?? .created
                )
            },
            tasks: taskActivities,
            browsers: browserWindows.map { browser in
                WorkspaceActivityOverview.Browser(
                    id: browser.id,
                    title: browser.pageTitle,
                    url: browser.currentURL,
                    sourceName: browser.sourceName,
                    releasedCount: browser.releasedCount
                )
            }
        )
    }

    private func setLatestTaskState(for targetName: String, to state: TaskActivityState) {
        guard let index = taskActivities.firstIndex(where: {
            $0.targetName.caseInsensitiveCompare(targetName) == .orderedSame && $0.state == .assigned
        }) else { return }
        taskActivities[index].state = state
        taskActivities[index].updatedAt = Date()
        store.saveTaskActivities(taskActivities)
        onActivityChanged?()
    }

    @discardableResult
    func closeAgent(named name: String) -> Bool {
        guard let controller = controller(named: name) else { return false }
        controller.close()
        return true
    }

    private func requestClose(_ controller: AgentWindowController) {
        if let onCloseRequest {
            onCloseRequest(controller.name)
        } else {
            controller.close()
        }
    }

    // MARK: Persistence

    /// Debounce saves while a window is being dragged or resized.
    private func scheduleSave() {
        saveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.saveNow()
            // Window moves/resizes re-anchor the run edges (debounced with
            // the save, same 0.4 s cadence as before).
            self?.refreshRunVisuals()
        }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    private func saveNow() {
        let stored = windows.map { controller in
            let world = agentWorldFrames[ObjectIdentifier(controller)] ?? worldFrame(for: controller.window)
            let frame = isFocusModeActive ? displayFrame(for: world) : controller.window.frame
            return StoredWindow(
                providerID: controller.provider.id,
                name: controller.name,
                x: frame.origin.x,
                y: frame.origin.y,
                width: frame.width,
                height: frame.height,
                workspace: controller.workspace,
                worldX: world.minX,
                worldY: world.minY,
                worldWidth: world.width,
                worldHeight: world.height,
                id: controller.agentID
            )
        }
        store.saveWindows(stored)
        let storedBrowsers = browserWindows.filter { !$0.isLocalPreview }.map { browser in
            let world = browserWorldFrames[ObjectIdentifier(browser)] ?? worldFrame(for: browser.window)
            let frame = isFocusModeActive ? displayFrame(for: world) : browser.window.frame
            return StoredBrowser(
                id: browser.id,
                url: browser.currentURL.absoluteString,
                title: browser.pageTitle,
                sourceName: browser.sourceName,
                x: frame.origin.x,
                y: frame.origin.y,
                width: frame.width,
                height: frame.height,
                worldX: world.minX,
                worldY: world.minY,
                worldWidth: world.width,
                worldHeight: world.height,
                taskID: browser.taskID,
                runID: browser.runID
            )
        }
        store.saveBrowsers(storedBrowsers)
    }

    private func saveCanvasViewport() {
        AppConfig.write { json in
            json["canvasOffsetX"] = Double(canvasViewport.offset.x)
            json["canvasOffsetY"] = Double(canvasViewport.offset.y)
            json["canvasZoom"] = Double(canvasViewport.zoom)
        }
    }

    private func persistOrchestratorName() {
        AppConfig.write { json in
            if let orchestratorName {
                json["orchestratorName"] = orchestratorName
            } else {
                json.removeValue(forKey: "orchestratorName")
            }
        }
    }


    // MARK: Projects

    private func loadProjectsState() {
        projects = store.loadProjects()
        let currentID = store.currentProjectID()
        currentProject = projects.first { $0.id == currentID }
    }

    /// Creates ~/Documents/PaintADE-Projekte/<name> (conflicts → "Name 2"),
    /// registers it, and makes it current. Cards from the previous project
    /// stay alive but are hidden until that project is selected again.
    func createProject(name: String) {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("PaintADE-Projekte", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        var sanitized = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if sanitized.isEmpty { sanitized = "Projekt" }

        var folderName = sanitized
        var folderURL = base.appendingPathComponent(folderName, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: folderURL.path) { // case-insensitive on APFS
            folderName = "\(sanitized) \(n)"
            folderURL = base.appendingPathComponent(folderName, isDirectory: true)
            n += 1
        }
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        } catch {
            NSLog("[Project] could not create folder: \(error)")
            speech.speak("Projektordner konnte nicht angelegt werden.")
            return
        }
        let path = folderURL.resolvingSymlinksInPath().path
        if let existing = projects.first(where: { $0.path.caseInsensitiveCompare(path) == .orderedSame }) {
            switchProject(to: existing.id)
            return
        }
        let project = Project(id: UUID().uuidString, name: folderName, path: path)
        store.addProject(project)
        loadProjectsState()
        switchProject(to: project.id)
    }

    func presentOpenProjectPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Projektordner wählen — neue Agenten starten dort."
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.adoptProjectFolder(url)
        }
    }

    private func adoptProjectFolder(_ url: URL) {
        // Resolve symlinks (/tmp → /private/tmp) and NFD-normalize so
        // dedupe/matching/restore stay consistent.
        let resolved = url.resolvingSymlinksInPath()
        let path = resolved.path.precomposedStringWithCanonicalMapping
        if let existing = projects.first(where: { $0.path.caseInsensitiveCompare(path) == .orderedSame }) {
            switchProject(to: existing.id)
            return
        }
        let project = Project(id: UUID().uuidString, name: resolved.lastPathComponent, path: path)
        store.addProject(project)
        loadProjectsState()
        switchProject(to: project.id)
    }

    func switchProject(to id: String) {
        guard let nextProject = projects.first(where: { $0.id == id }) else { return }
        guard nextProject.id != currentProject?.id else { return }

        // Focus mode is a temporary projection of the old page. Exit it first
        // so its selected card cannot remain visible after the page changes.
        if isFocusModeActive { _ = exitFocusMode() }
        // Preserve the old page's native/world frames before changing the
        // active-project filter. The PTYs and controllers remain untouched.
        saveNow()
        store.setCurrentProject(id: id)
        loadProjectsState()
        applyWorldFrames(animated: true)
        lastFocused = currentProjectWindows.last?.name
        onProjectsChanged?()
        onActivityChanged?()
        if let currentProject {
            speech.speak("Projekt \(currentProject.name) aktiv. Die Terminals dieses Projekts sind geöffnet.")
        }
    }

    /// Removes the registry entry only — never touches the folder on disk.
    func forgetProject(id: String) {
        let wasCurrent = currentProject?.id == id
        if wasCurrent, isFocusModeActive { _ = exitFocusMode() }
        store.forgetProject(id: id)
        loadProjectsState()
        if wasCurrent {
            applyWorldFrames(animated: true)
            lastFocused = currentProjectWindows.last?.name
            onActivityChanged?()
        }
        onProjectsChanged?()
    }
}
