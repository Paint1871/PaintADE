import AppKit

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
    private let store = SessionStore()
    let speech: SpeechFeedback

    /// Hot-reload TTS engines after Settings key/engine changes.
    func applySpeechConfig(_ config: AppConfig) {
        speech.reconfigure(with: config)
    }
    private let persistenceCoordinator = PersistenceCoordinator()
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
    /// Session registry: stable id → live agent facts. Closed agents leave
    /// the registry; their persisted window id survives for restore.
    private var agentRegistry: [String: AgentRecord] = [:]
    /// Session projection of the durable peer rows addressed to each open
    /// card. The SQLite row remains authoritative; this cache only lets every
    /// visual surface update without repeatedly scraping terminal output.
    private var peerMessagesByTarget: [String: [PeerMessage]] = [:]
    /// Capability registry: per-card agent tokens (SHA256-keyed, in-memory,
    /// per-launch). Provider cards only — plain terminals stay user-equal.
    let agentCapabilities = BridgeAgentRegistry()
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

    /// Lightweight board compatibility surface.
    private(set) var boardCenter = BoardCenter()
    /// Result-command re-ping timers keyed by assignmentId (one per open assign).
    var boardReminderWorkItems: [String: DispatchWorkItem] = [:]
    static let boardReminderDelay: TimeInterval = 8 * 60

    init(config: AppConfig) {
        speech = SpeechFeedback(config: config)
        canvasNavigationEnabled = config.canvasNavigationEnabled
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
        loadProjectsState()
    }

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
    /// AppKit moves child windows while the background window enters/exits a
    /// fullscreen Space. Those callbacks are system choreography, not user
    /// layout edits. Freeze the canonical Canvas projection until the parent
    /// has reached its target mode, then re-project all cards once.
    private var isWorkspaceTransitioning = false
    /// Startup restore can run from windowDidEnterFullScreen while AppKit is
    /// still finishing the Space handoff. Keep durable world frames and
    /// controller identities now, but defer showing PTYs/WebViews until the
    /// one settled completion projection owns the workspace again.
    private struct DeferredRestoredWindow {
        let controller: AgentWindowController
        let worldFrame: NSRect
        let activate: Bool
    }

    private struct DeferredRestoredBrowser {
        let id: String
        let url: URL
        let title: String
        let sourceName: String?
        let worldFrame: NSRect
    }

    private var deferredRestoredWindows: [DeferredRestoredWindow] = []
    private var deferredRestoredBrowsers: [DeferredRestoredBrowser] = []
    /// Lets the lightweight activity overview refresh while it is visible.
    var onActivityChanged: (() -> Void)?
    /// Lightweight lifecycle snapshot for workspace overlays such as the
    /// first-session onboarding. The durable registry remains authoritative.
    var onAgentRecordChanged: ((AgentRecord) -> Void)?
    /// User-originated peer messages are surfaced separately so the Buddy can
    /// animate the actual durable hand-off.
    var onUserPeerMessageDispatched: ((PeerMessage) -> Void)?
    var onUserPeerMessageDeliveryChanged: ((PeerMessage, Bool) -> Void)?
    private(set) var lastPeerMessageFailureMessage: String?
    /// Exact peer lifecycle callback for command feedback and other read-only
    /// UI surfaces. The message itself remains the durable source of truth.
    var onPeerMessageChanged: ((PeerMessage) -> Void)?
    private(set) var lastSendTaskFailureMessage: String?
    /// Called when an image is dropped into an agent terminal. The app shell
    /// owns artifact storage and reference staging; WindowManager only routes
    /// the event from the correct card. A manual drop is not a peer task.
    var onImageDropped: ((AgentWindowController, URL) -> Bool)?
    /// Compact, content-free audit trail (wired to the app's AuditRecorder).
    var auditEvent: ((AuditEvent) -> Void)?

    private(set) var projects: [Project] = []
    private(set) var currentProject: Project?
    /// New windows open inside the current project's folder.
    private var effectiveWorkspace: String? { currentProject?.path }

    /// A failed SQLite layout save is reported once per failure streak. The
    /// next successful save clears the streak so a later failure is visible.
    private var persistenceFailureReported = false
    private(set) var lastPersistenceFailureMessage: String?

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
    /// "close the browser". Kept separate so agent target semantics stay
    /// unchanged.
    private(set) var lastFocusedBrowserID: String?
    var currentAutoArrangeMode: AutoArrangeMode { autoArrangeMode }
    var currentAgentPermissionMode: AgentPermissionMode { agentPermissionMode }

    /// Existing sessions retain their own launch behavior. This is a default
    /// only for cards opened after the setting is changed.
    func setAgentPermissionMode(_ mode: AgentPermissionMode) {
        agentPermissionMode = mode
        auditEvent?(AuditEvent(action: "yolo.provider", source: "user", target: "", outcome: mode.rawValue, detail: "CLI permissions for new windows"))
    }

    /// Restore the persisted desktop layout. Default cards remain available
    /// for explicit legacy callers; the current app startup passes
    /// `createDefaults: false` and lets onboarding guide the first spawn.
    @discardableResult
    func restoreOrCreateDefaults(
        createDefaults: Bool = true,
        deferPresentation: Bool = false
    ) -> WorkspaceRestoreResult {
        guard store.isOperational else {
            reportPersistenceFailure(message: "Persistence could not be loaded.", detail: "store-unavailable")
            return .unavailable
        }
        deferredRestoredWindows.removeAll(keepingCapacity: true)
        deferredRestoredBrowsers.removeAll(keepingCapacity: true)
        let stored = store.loadWindows()
        guard store.isOperational else {
            reportPersistenceFailure(message: "Persistence could not be loaded.", detail: "store-query")
            return .unavailable
        }
        if stored.isEmpty {
            // Read all persisted card tables before creating default agents;
            // a browser-query failure must never look like a clean first run.
            let restoredBrowsers = restoreBrowsers(deferPresentation: deferPresentation)
            guard store.isOperational else { return .unavailable }
            let hasPersistedWorkspace = restoredBrowsers || !projects.isEmpty
            guard createDefaults else { return hasPersistedWorkspace ? .restored : .empty }
            openWindow(for: providers[0]) // Codex / Piko
            openWindow(for: providers[1]) // Claude / Keno
            // First launch gets a helpful team layout once. After that, the
            // canvas camera is never changed implicitly by open/close events.
            arrangeWindows()
            saveNow()
            return .restored
        }
        var removedInvalidRestores = false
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
            if deferPresentation {
                deferredRestoredWindows.append(DeferredRestoredWindow(
                    controller: controller,
                    worldFrame: world,
                    activate: belongsToCurrentProject
                ))
                continue
            }
            guard controller.show(
                frame: displayFrame(for: world),
                activate: belongsToCurrentProject
            ) else {
                windows.removeAll { $0 === controller }
                agentWorldFrames.removeValue(forKey: ObjectIdentifier(controller))
                agentRegistry.removeValue(forKey: controller.agentID)
                discardUnshownController(controller)
                removedInvalidRestores = true
                continue
            }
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
        // Deferred startup restores wait until their controllers own a live PTY.
        if !deferPresentation {
            rebindBoardLeadAfterRestore()
        }
        _ = restoreBrowsers(deferPresentation: deferPresentation)
        guard store.isOperational else { return .unavailable }
        // A session can contain cards from several projects. Restore their
        // PTYs all at once, but only present the selected project's cards.
        if !deferPresentation {
            applyWorldFrames()
        }
        if removedInvalidRestores && !deferPresentation { _ = saveNow() }
        // The last-restored window is the key window — a sensible default
        // target for pronoun commands ("sag ihm …") right after launch.
        lastFocused = currentProjectWindows.last?.name
        return .restored
    }

    /// After layout restore: if a card is the explicit Board lead, start a board session,
    /// set lead on meta, and deliver BoardLeadWake (badge alone is not enough).
    private func rebindBoardLeadAfterRestore() {
        guard let lead = windows.first(where: { $0.isOrchestrator }),
              BoardProviders.isBoardCapable(lead.provider.id) else { return }
        ensureBoardSession()
        boardCenter.setLead(agentID: lead.agentID, name: lead.name)
        deliverBoardLeadWake(to: lead)
        speech.respond("\(lead.name) is the lead — Board briefing is being delivered.")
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
    /// REAL (possibly de-duplicated) name and the launch state. Work is sent
    /// separately as a durable peer message, so a card can never be created
    /// with an implicit Board assignment.
    @discardableResult
    func spawnAgent(
        provider: Provider,
        requestedName: String?,
        sourceAgentID: String? = nil,
        spawnDepth: Int = 0
    ) -> AgentLaunchResult? {
        let base: String
        if let requestedName, !requestedName.trimmingCharacters(in: .whitespaces).isEmpty {
            base = requestedName.trimmingCharacters(in: .whitespaces)
        } else if provider.isPlainShell {
            // Plain shells don't draw from the agent callsign pool — names
            // double as STT vocabulary and shouldn't label dumb terminals.
            base = "Terminal"
        } else {
            let allocation = AgentNaming.nextAvailable(
                pool: namePool,
                takenNames: windows.map(\.name),
                startingAt: nameIndex
            )
            nameIndex = allocation.nextIndex
            base = allocation.name
        }
        let name = uniqueName(base)

        let sourceWorkspace = sourceAgentID.flatMap { agentRegistry[$0]?.workspace }
        let workspace = SpawnWorkspace.resolve(
            sourceWorkspace: sourceWorkspace,
            currentProjectWorkspace: effectiveWorkspace
        )
        let controller = makeController(provider: provider, name: name, agentID: UUID().uuidString, workspace: workspace)
        registerAgent(controller, state: .created, depth: spawnDepth)
        windows.append(controller)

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

        let belongsToCurrentProject = isInCurrentProject(controller)
        let shouldActivate = belongsToCurrentProject
            && CanvasPresentation.shouldActivate(sourceAgentID: sourceAgentID)
        guard controller.show(frame: displayFrame(for: world), activate: shouldActivate) else {
            let failureSource = sourceAgentID.flatMap { agentRegistry[$0]?.name } ?? "user"
            windows.removeAll { $0 === controller }
            agentRegistry.removeValue(forKey: controller.agentID)
            peerMessagesByTarget.removeValue(forKey: controller.agentID)
            discardUnshownController(controller)
            auditEvent?(AuditEvent(
                action: "agent.failed",
                source: failureSource,
                target: name,
                outcome: "failed",
                detail: controller.launchFailureReason == nil ? "launch" : "launch-failed"
            ))
            return nil
        }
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
        let layoutPersisted = saveNow()
        // Background delegation must not rewrite the target behind pronouns
        // such as "sag ihm …" or influence automatic lead selection.
        if CanvasPresentation.shouldReplaceFocus(sourceAgentID: sourceAgentID) { lastFocused = name }
        onActivityChanged?()
        speech.speak(layoutPersisted
            ? "\(name) is starting."
            : "\(name) is starting, but its layout could not be saved.")

        let result = AgentLaunchResult(
            agentID: controller.agentID,
            name: name,
            providerID: provider.id,
            state: agentRegistry[controller.agentID]?.state ?? .created,
            capability: controller.deliveryCapability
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

    /// Opens a peer card and persists an optional first message as one
    /// user-visible operation. If message persistence fails, the newly opened
    /// card is torn down again before the caller receives the failure. The
    /// `rolledBack` bit makes the rare persistence failure during cleanup
    /// explicit instead of pretending that the spawn was atomic.
    @discardableResult
    func spawnAgentWithInitialPeerMessage(
        provider: Provider,
        requestedName: String?,
        sourceAgentID: String?,
        spawnDepth: Int,
        task: String?,
        conversationID: String?,
        authority: CallerAuthority
    ) -> AgentPeerSpawnOutcome? {
        guard let launch = spawnAgent(
            provider: provider,
            requestedName: requestedName,
            sourceAgentID: sourceAgentID,
            spawnDepth: spawnDepth
        ) else {
            return nil
        }
        let firstTask: String?
        if let task, PeerMessaging.shouldDropInventedStartupTask(task) {
            firstTask = nil
        } else {
            firstTask = task
        }
        guard let firstTask else {
            return AgentPeerSpawnOutcome(
                launch: launch,
                message: nil,
                initialMessageError: nil,
                rolledBack: false
            )
        }

        do {
            let message = try sendPeerMessage(
                toIDOrName: launch.agentID,
                body: firstTask,
                conversationID: conversationID,
                replyToID: nil,
                authority: authority
            )
            return AgentPeerSpawnOutcome(
                launch: launch,
                message: message,
                initialMessageError: nil,
                rolledBack: false
            )
        } catch let error as PeerMessagingError {
            let rolledBack = rollbackSpawn(launch)
            return AgentPeerSpawnOutcome(
                launch: launch,
                message: nil,
                initialMessageError: error,
                rolledBack: rolledBack
            )
        } catch {
            let rolledBack = rollbackSpawn(launch)
            return AgentPeerSpawnOutcome(
                launch: launch,
                message: nil,
                initialMessageError: .persistence,
                rolledBack: rolledBack
            )
        }
    }

    private func registerAgent(_ controller: AgentWindowController, state: AgentLaunchState, depth: Int = 0) {
        agentRegistry[controller.agentID] = AgentRecord(
            id: controller.agentID,
            name: controller.name,
            providerID: controller.provider.id,
            state: state,
            failureKind: nil,
            failureReason: nil,
            capability: controller.deliveryCapability,
            isOrchestrator: controller.isOrchestrator,
            workspace: controller.workspace,
            createdAt: Date(),
            readyAt: nil,
            depth: depth
        )
        refreshPeerMessageCache(for: controller.agentID)
        refreshCardStatus(for: controller)
        if let record = agentRegistry[controller.agentID] {
            onAgentRecordChanged?(record)
        }
    }

    private func refreshPeerMessageCache(for agentID: String) {
        guard store.isOperational else { return }
        // On query failure keep the previous cache instead of wiping it to []
        // and pretending the agent has no messages. Prefer live work over the
        // oldest historical rows so a long session cannot hide the current task.
        do {
            let active = try store.loadPeerMessagesOrThrow(
                targetAgentID: agentID,
                limit: PeerMessaging.maxInboxLimit,
                nonTerminalOnly: true,
                newestFirst: true
            )
            if active.isEmpty {
                peerMessagesByTarget[agentID] = try store.loadPeerMessagesOrThrow(
                    targetAgentID: agentID,
                    limit: 1,
                    newestFirst: true
                )
            } else {
                peerMessagesByTarget[agentID] = active.reversed()
            }
        } catch {
            return
        }
    }

    private func cachePeerMessage(_ message: PeerMessage) {
        var messages = peerMessagesByTarget[message.targetAgentID] ?? []
        if let index = messages.firstIndex(where: { $0.id == message.id }) {
            messages[index] = message
        } else {
            messages.append(message)
        }
        messages.sort {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }
        if messages.count > PeerMessaging.maxInboxLimit {
            messages = Array(messages.suffix(PeerMessaging.maxInboxLimit))
        }
        peerMessagesByTarget[message.targetAgentID] = messages
    }

    private func publishPeerMessage(_ message: PeerMessage) {
        let previousStatus = peerMessagesByTarget[message.targetAgentID]?
            .first(where: { $0.id == message.id })?.status
        cachePeerMessage(message)
        onPeerMessageChanged?(message)
        if let controller = windows.first(where: { $0.agentID == message.targetAgentID }) {
            refreshCardStatus(for: controller)
        }
        // A user-originated message is truly delivered only after the target
        // agent's inbox pull advances the durable row. A PTY wake is not this
        // receipt and must never paint the success state.
        if message.senderAgentID == nil,
           message.status == .delivered,
           previousStatus != .delivered {
            onUserPeerMessageDeliveryChanged?(message, true)
        }
    }

    private func cardStatus(for controller: AgentWindowController) -> AgentCardStatus {
        let record = agentRegistry[controller.agentID]
        let messages = peerMessagesByTarget[controller.agentID] ?? []
        // Keep active work visible until it settles. Prefer the newest
        // non-terminal row so a restored cache cannot hide current work
        // behind an older completed receipt.
        let taskMessage = messages
            .filter { !$0.status.isTerminal }
            .max { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }
            ?? messages.max { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }
        let queuedTaskCount = messages.filter { !$0.status.isTerminal }.count
        return AgentCardStatus(
            launchState: record?.state ?? .created,
            launchFailureKind: record?.failureKind ?? controller.launchFailureKind,
            launchFailureReason: record?.failureReason ?? controller.launchFailureReason,
            capability: record?.capability ?? controller.deliveryCapability,
            capabilityFailureReason: controller.capabilityFailureReason,
            task: taskMessage.map(AgentTaskStatus.init),
            queuedTaskCount: queuedTaskCount
        )
    }

    private func refreshCardStatus(for controller: AgentWindowController) {
        controller.updateCardStatus(cardStatus(for: controller))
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
            guard !self.isWorkspaceTransitioning else {
                return
            }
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
        controller.onLaunchStateChanged = { [weak self, weak controller] state in
            guard let controller else { return }
            self?.agentBecame(controller, state: state)
        }
        controller.onProviderUnavailable = { [weak self] c in
            self?.speech.respond("\(c.name): The \(c.provider.label) CLI is missing.")
        }
        controller.onLaunchFailure = { [weak self] c, reason in
            self?.auditEvent?(AuditEvent(
                action: "agent.failed",
                source: c.name,
                target: c.name,
                outcome: "failed",
                detail: reason.localizedCaseInsensitiveContains("workspace")
                    ? "workspace-unavailable"
                    : "launch-failed"
            ))
        }
        controller.onWorkspaceMCPUnavailable = { [weak self] c, reason in
            self?.auditEvent?(AuditEvent(
                action: "provider.mcp",
                source: c.name,
                target: c.provider.id,
                outcome: "fallback",
                detail: "mcp-unavailable"
            ))
        }
        controller.onCapabilityChanged = { [weak self] c, capability in
            guard let self, var record = self.agentRegistry[c.agentID] else { return }
            record.capability = capability
            if capability == .unavailable, record.failureReason == nil {
                record.failureKind = .peerChannelUnavailable
                record.failureReason = c.capabilityFailureReason ?? AgentFailureKind.peerChannelUnavailable.defaultReason
            }
            self.agentRegistry[c.agentID] = record
            self.refreshCardStatus(for: c)
            self.onAgentRecordChanged?(record)
            self.onActivityChanged?()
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
        controller.onBoardUserResultRequest = { [weak self] controller, status in
            self?.promptUserBoardResult(controller: controller, status: status)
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
        if state == .failed {
            record.failureKind = controller.launchFailureKind ?? .unknown
            record.failureReason = controller.launchFailureReason ?? "The \(controller.provider.label) CLI is missing"
            if controller.isProviderMissing || controller.launchFailureKind == .workspaceUnavailable {
                record.capability = .unavailable
            }
        }
        agentRegistry[controller.agentID] = record
        if state == .failed {
            auditEvent?(AuditEvent(action: "agent.failed", source: controller.name, target: controller.name, outcome: "failed", detail: controller.provider.id))
        }
        refreshCardStatus(for: controller)
        onAgentRecordChanged?(record)
        onActivityChanged?()
    }

    /// A capability-authenticated MCP call from a card is stronger evidence
    /// of readiness than terminal chrome: the bundled helper could only have
    /// been discovered and executed by that live provider process. This
    /// closes the window where a card has already reached the bridge but still
    /// appears as `created` merely because its TUI has not repainted a prompt.
    /// A terminal-reported failure remains terminal.
    func markAgentReadyFromMCP(agentID: String) {
        guard var record = agentRegistry[agentID], record.state != .failed else { return }
        guard record.state != .ready else { return }
        record.state = .ready
        record.readyAt = record.readyAt ?? Date()
        record.failureKind = nil
        record.failureReason = nil
        agentRegistry[agentID] = record
        auditEvent?(AuditEvent(
            action: "agent.ready",
            source: record.name,
            target: agentID,
            outcome: "mcp",
            detail: "tool-confirmed"
        ))
        if let controller = windows.first(where: { $0.agentID == agentID }) {
            refreshCardStatus(for: controller)
        }
        onAgentRecordChanged?(record)
        onActivityChanged?()
    }

    private func rollbackSpawn(_ launch: AgentLaunchResult) -> Bool {
        guard let controller = windows.first(where: { $0.agentID == launch.agentID }) else {
            return true
        }
        let wasFocused = focusedTarget == .agent(controller.agentID)
        let originalIndex = windows.firstIndex(where: { $0 === controller }) ?? windows.count
        let world = agentWorldFrames[ObjectIdentifier(controller)]
        // Persist the layout without this card first. Only tear the live PTY
        // down after that save succeeds — otherwise the documented partial
        // state is a still-open card the caller can peer_send to.
        windows.removeAll { $0 === controller }
        agentWorldFrames.removeValue(forKey: ObjectIdentifier(controller))
        let persisted = saveNow()
        if !persisted {
            windows.insert(controller, at: min(originalIndex, windows.count))
            if let world {
                agentWorldFrames[ObjectIdentifier(controller)] = world
            }
            onActivityChanged?()
            auditEvent?(AuditEvent(
                action: "agent.spawn_rollback",
                source: "app",
                target: controller.name,
                outcome: "partial",
                detail: "layout-save-failed"
            ))
            return false
        }

        if boardCenter.hasActiveSession {
            boardCenter.markClosed(agentID: controller.agentID)
        }
        controller.terminateForAppShutdown()
        agentOverviewRefreshes.removeValue(forKey: ObjectIdentifier(controller))?.cancel()
        agentOverviewProxies.removeValue(forKey: ObjectIdentifier(controller))?.hide()
        agentRegistry.removeValue(forKey: controller.agentID)
        peerMessagesByTarget.removeValue(forKey: controller.agentID)
        agentCapabilities.revoke(agentID: controller.agentID)
        if orchestratorName?.caseInsensitiveCompare(controller.name) == .orderedSame {
            orchestratorName = nil
            persistOrchestratorName()
        }
        if wasFocused {
            focusedTarget = firstFocusTarget()
            lastFocused = currentProjectWindows.first?.name
        }
        if isFocusModeActive {
            applyFocusPresentation(animated: true)
        } else if autoArrangeMode == .automatic {
            arrangeWindows()
        }
        onActivityChanged?()
        auditEvent?(AuditEvent(
            action: "agent.spawn_rollback",
            source: "app",
            target: controller.name,
            outcome: "rolled-back",
            detail: "initial-peer-message"
        ))
        return true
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
        peerMessagesByTarget.removeValue(forKey: controller.agentID)
        // The card's capability dies with the card: a surviving PTY (if any)
        // can no longer authenticate as this agent.
        agentCapabilities.revoke(agentID: controller.agentID)
        if orchestratorName?.caseInsensitiveCompare(name) == .orderedSame {
            orchestratorName = nil
            persistOrchestratorName()
        }
        if wasFocused {
            focusedTarget = firstFocusTarget()
            lastFocused = currentProjectWindows.first?.name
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
        saveNow()
        onActivityChanged?()
        auditEvent?(AuditEvent(action: "agent.closed", source: "user", target: name, outcome: "ok"))
        speech.speak("\(name) closed")
    }

    /// NSApplication termination must tear down child processes without
    /// applying the *user closed a card* semantics. In particular, do not
    /// remove persisted cards, clear the Board lead, block an assignment or speak a
    /// misleading "ended" notification. A normal app quit is recoverable on
    /// next launch; force quit remains inherently best-effort.
    func shutdownForAppTermination() {
        persistenceCoordinator.cancel()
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
            controller.terminateForAppShutdown()
        }
        // A quit is not a user-close event, but it is still a useful,
        // content-free support trail. "requested" is deliberate: SIGTERM is
        // asynchronous and the OS may still need to reap the provider tree.
        auditEvent?(AuditEvent(action: "app.shutdown.cleanup", source: "app", target: "cards:\(snapshot.count)", outcome: "requested"))
    }

    /// Begin an AppKit fullscreen/Space transition. Native card windows may
    /// emit move/resize callbacks while their parent is being rehomed; those
    /// callbacks must not overwrite the canonical Canvas coordinates.
    func beginWorkspaceTransition() {
        guard !isWorkspaceTransitioning else { return }
        persistenceCoordinator.cancel()
        isWorkspaceTransitioning = true
    }

    /// Materialize controllers and browser WebViews that were registered
    /// during a deferred startup restore. Registration/world-frame capture is
    /// safe during the AppKit handoff; actual PTY/WebView presentation belongs
    /// to the settled completion path only.
    @discardableResult
    private func materializeDeferredRestores() -> Bool {
        let restoredWindows = deferredRestoredWindows
        let restoredBrowsers = deferredRestoredBrowsers
        deferredRestoredWindows.removeAll(keepingCapacity: true)
        deferredRestoredBrowsers.removeAll(keepingCapacity: true)
        guard !restoredWindows.isEmpty || !restoredBrowsers.isEmpty else { return false }

        for entry in restoredWindows {
            guard entry.controller.show(
                frame: displayFrame(for: entry.worldFrame),
                activate: entry.activate
            ) else {
                windows.removeAll { $0 === entry.controller }
                agentWorldFrames.removeValue(forKey: ObjectIdentifier(entry.controller))
                agentRegistry.removeValue(forKey: entry.controller.agentID)
                discardUnshownController(entry.controller)
                continue
            }
            if !entry.activate {
                entry.controller.window.orderOut(nil)
            }
        }

        for entry in restoredBrowsers {
            _ = openBrowser(
                url: entry.url,
                id: entry.id,
                title: entry.title,
                sourceName: entry.sourceName,
                frame: displayFrame(for: entry.worldFrame),
                automaticallyArrange: false,
                deferCanvasProjection: true
            )
            if let restored = browserWindows.first(where: { $0.id == entry.id }) {
                browserWorldFrames[ObjectIdentifier(restored)] = entry.worldFrame
            }
        }
        rebindBoardLeadAfterRestore()
        return true
    }

    /// Complete an AppKit fullscreen/Space transition. The background window
    /// is now the authoritative anchor again, so project the untouched world
    /// frames into the new workspace and persist only that settled geometry.
    func completeWorkspaceTransition() {
        guard isWorkspaceTransitioning else {
            reanchorWorkspacePresentation()
            return
        }
        isWorkspaceTransitioning = false
        let restoredDeferredCards = materializeDeferredRestores()
        if isFocusModeActive {
            applyFocusPresentation()
        } else if restoredDeferredCards && autoArrangeMode == .automatic {
            // Automatic mode is a persisted policy. Its one shared layout
            // pass is the settled projection for this restore; do not apply
            // the stored frames once and then arrange them a second time.
            arrangeWindows()
        } else {
            applyWorldFrames()
            // AppKit may detach auxiliary child windows while moving the
            // parent between Spaces. Reassert the parent relationship and
            // ordering after the settled projection so cards cannot remain
            // stranded behind the background when returning to windowed mode.
            bringAllToFront()
        }
        _ = saveNow()
    }

    /// Re-run the settled presentation after AppKit has finished updating the
    /// screen/frame metadata. This is intentionally idempotent and is also
    /// used by ordinary background-window resize/display notifications.
    func reanchorWorkspacePresentation() {
        guard !isWorkspaceTransitioning else { return }
        if isFocusModeActive {
            applyFocusPresentation()
        } else {
            applyWorldFrames()
        }
    }

    func bringAllToFront() {
        if isFocusModeActive {
            applyFocusPresentation()
            return
        }
        if usesCanvasOverview {
            for controller in currentProjectWindows {
                if let proxy = agentOverviewProxies[ObjectIdentifier(controller)] {
                    proxy.attach(to: workspaceWindowProvider?())
                    proxy.orderFront()
                }
            }
            for proxy in browserOverviewProxies.values {
                proxy.attach(to: workspaceWindowProvider?())
                proxy.orderFront()
            }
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
        proxy.attach(to: workspaceWindowProvider?())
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
        proxy.attach(to: workspaceWindowProvider?())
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
        frame: NSRect? = nil,
        localReadAccessURL: URL? = nil,
        automaticallyArrange: Bool = true,
        deferCanvasProjection: Bool = false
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
                self.lastFocused = self.currentProjectWindows.first?.name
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
            guard !self.isWorkspaceTransitioning else {
                return
            }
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
            if !deferCanvasProjection {
                applyFocusPresentation(animated: true)
            }
        } else {
            controller.show(frame: displayFrame(for: worldFrame(for: initialFrame)), activate: CanvasPresentation.shouldActivate(sourceName: sourceName))
            if usesCanvasOverview && !deferCanvasProjection { applyWorldFrames() }
            if automaticallyArrange && autoArrangeMode == .automatic && !deferCanvasProjection {
                arrangeWindows()
            }
        }
        if sourceName == nil {
            lastFocusedBrowserID = controller.id
        }
        saveNow()
        onActivityChanged?()
        return id
    }

    struct BrowserInfo {
        let id: String
        let title: String
        let url: URL
        let sourceName: String?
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

    @discardableResult
    private func restoreBrowsers(deferPresentation: Bool = false) -> Bool {
        guard store.isOperational else { return false }
        let storedBrowsers = store.loadBrowsers()
        guard store.isOperational else {
            reportPersistenceFailure(message: "Persistence could not be loaded.", detail: "browser-query")
            return false
        }
        for browser in storedBrowsers {
            guard let url = URL(string: browser.url), BrowserNavigation.isWebURL(url) else { continue }
            let legacyFrame = NSRect(
                x: browser.x,
                y: browser.y,
                width: max(canvasMinimumWindowSize.width, browser.width),
                height: max(canvasMinimumWindowSize.height, browser.height)
            )
            let world = worldFrame(from: browser, legacyFrame: legacyFrame)
            if deferPresentation {
                deferredRestoredBrowsers.append(DeferredRestoredBrowser(
                    id: browser.id,
                    url: url,
                    title: browser.title,
                    sourceName: browser.sourceName,
                    worldFrame: world
                ))
                continue
            }
            openBrowser(url: url, id: browser.id, title: browser.title, sourceName: browser.sourceName, frame: displayFrame(for: world), automaticallyArrange: false)
            if let restored = browserWindows.last {
                browserWorldFrames[ObjectIdentifier(restored)] = world
                restored.window.setFrame(displayFrame(for: world), display: true)
            }
        }
        // Automatic mode is also a persisted workspace policy: after all
        // saved cards are back, give browsers the same shared layout pass as
        // agents instead of leaving an old browser frame on top of the team.
        if autoArrangeMode == .automatic && !deferPresentation { arrangeWindows() }
        return !storedBrowsers.isEmpty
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
                let status = cardStatus(for: controller)
                return FocusAgentRail.Entry(
                    target: .agent(controller.agentID),
                    title: controller.name,
                    detail: "\(controller.provider.label) · \(status.primary.title)",
                    accentColor: controller.provider.accent.color,
                    kind: .agent,
                    activity: controller.recorder.activity(now: moment),
                    launchState: agentRegistry[controller.agentID]?.state ?? .created,
                    cardStatus: status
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
                    launchState: nil,
                    cardStatus: nil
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
            focusedAgent.attachToWorkspaceAnchor(workspaceWindowProvider?())
            focusedAgent.window.setFrame(metrics.primary, display: true, animate: animated)
            focusedAgent.window.orderFront(nil)
        } else if let focusedBrowser {
            focusedBrowser.attachToWorkspaceAnchor(workspaceWindowProvider?())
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
        speech.respond("Automatic arrangement: \(mode.title).")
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
        let capability: ProviderDelivery.Capability
        let cardStatus: AgentCardStatus
    }

    /// Full registry of open agent cards, including cards on other project
    /// pages. Bridge/MCP listing and peer addressing use this so a target on
    /// a background page remains reachable by stable id/name.
    func agents() -> [AgentInfo] {
        windows.map { agentInfo(for: $0) }
    }

    /// Cards visible on the active project page. Voice status, command search
    /// and "who is here" use this so they match what the user can see.
    func visibleAgents() -> [AgentInfo] {
        currentProjectWindows.map { agentInfo(for: $0) }
    }

    private func agentInfo(for controller: AgentWindowController) -> AgentInfo {
        AgentInfo(
            id: controller.agentID,
            name: controller.name,
            provider: controller.provider,
            workspace: controller.workspace,
            isOrchestrator: controller.isOrchestrator,
            capability: agentRegistry[controller.agentID]?.capability ?? controller.deliveryCapability,
            cardStatus: cardStatus(for: controller)
        )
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

    /// Assign exactly one non-terminal agent as the explicit Board lead. The
    /// selected card receives the Board wake; all providers inherit `paintade` in PATH.
    @discardableResult
    func toggleOrchestrator(named name: String) -> Bool? {
        guard let target = controller(named: name), !target.provider.isPlainShell else { return nil }
        let enabling = !target.isOrchestrator
        // Pass 1: both registries first — session records (bridge agents/
        // status, team lists) AND capability roles must be fresh before the
        // Board wake is delivered.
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
        // Explicit Board compatibility: a lead is only used by Board verbs;
        // peer messages remain role-neutral and never inspect this flag.
        ensureBoardSession()
        if enabling {
            boardCenter.setLead(agentID: target.agentID, name: target.name)
            deliverBoardLeadWake(to: target)
        } else {
            boardCenter.setLead(agentID: nil, name: nil)
        }
        onActivityChanged?()
        speech.respond(enabling ? "\(target.name) is now the Board lead." : "Board lead disabled.")
        return enabling
    }

    /// The bridge's authority decision, injected into BridgeServer: identity
    /// is resolved server-side from the presented secret.
    func bridgeAuthority(forToken token: String) -> CallerAuthority {
        BridgeAuthorityResolver.resolve(token: token, userToken: BridgeSession.userToken, registry: agentCapabilities)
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
        // comfort for Board leads, never a guessing back door. Ambiguous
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

    func agentFrame(idOrName: String) -> NSRect? {
        guard let controller = controller(named: idOrName) ?? windows.first(where: { $0.agentID == idOrName }) else {
            return nil
        }
        if isFocusModeActive {
            if case .agent(let id) = focusedTarget, id == controller.agentID {
                return controller.window.frame
            }
            if let railFrame = focusAgentRail?.frame(for: .agent(controller.agentID)) {
                return railFrame
            }
        }
        return controller.window.frame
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

    /// Return keyboard focus to the last agent without entering spotlight
    /// Focus mode. The dock uses this after Esc/commit.
    @discardableResult
    func activateLastFocusedAgent() -> Bool {
        let preferred = lastFocused.flatMap { controller(named: $0) }
        let target = preferred.flatMap { isInCurrentProject($0) ? $0 : nil }
            ?? currentProjectWindows.first
        guard let target else { return false }
        target.attachToWorkspaceAnchor(workspaceWindowProvider?())
        target.window.makeKeyAndOrderFront(nil)
        activateApp()
        lastFocused = target.name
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
            throw PeerMessagingError.invalidArgs("The peer target must be an agent card, not a plain terminal.")
        }
        guard let body = PeerMessaging.clean(body, max: PeerMessaging.maxMessageLength) else {
            throw PeerMessagingError.invalidArgs("Message is missing or too long.")
        }
        let conversation = conversationID.flatMap { PeerMessaging.clean($0, max: PeerMessaging.maxConversationIDLength) }
        if conversationID != nil, conversation == nil {
            throw PeerMessagingError.invalidArgs("conversation_id is empty or too long.")
        }
        let replyTo = replyToID.flatMap { PeerMessaging.clean($0, max: 160) }
        if replyToID != nil, replyTo == nil {
            throw PeerMessagingError.invalidArgs("reply_to is empty or too long.")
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
        if PeerMessaging.isSelfSend(
            senderAgentID: senderAgentID,
            senderName: senderName,
            targetID: targetRecord.id,
            targetName: targetRecord.name
        ) {
            throw PeerMessagingError.invalidArgs(
                "You cannot send a peer message to yourself. The text already in this terminal is your work — do that."
            )
        }
        guard let targetController = controller(named: targetRecord.name) else {
            throw PeerMessagingError.notFound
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
        let delivery = PeerMessaging.terminalDelivery(userOriginated: authority == .user)
        _ = targetController.deliverPeerToTerminal(
            text: PeerMessaging.terminalText(for: message, delivery: delivery),
            messageID: message.id
        )
        let stored = store.loadPeerMessage(id: message.id) ?? message
        guard store.isOperational else { throw PeerMessagingError.persistence }
        publishPeerMessage(stored)
        if authority == .user {
            onUserPeerMessageDispatched?(stored)
        }
        onActivityChanged?()
        return stored
    }

    /// User-facing peer facade used by the typed dock, Fusion and Grok Voice.
    /// The task body is typed into the target terminal. Agent-to-agent still
    /// uses the inbox wake-up.
    @discardableResult
    func sendPeerMessageFromUser(
        toName: String,
        text: String,
        conversationID: String? = nil,
        replyToID: String? = nil
    ) -> PeerMessage? {
        lastPeerMessageFailureMessage = nil
        do {
            return try sendPeerMessage(
                toIDOrName: toName,
                body: text,
                conversationID: conversationID,
                replyToID: replyToID,
                authority: .user
            )
        } catch let error as PeerMessagingError {
            switch error {
            case .invalidArgs(let message): lastPeerMessageFailureMessage = message
            case .notFound: lastPeerMessageFailureMessage = "Agent is not open."
            case .unauthorized: lastPeerMessageFailureMessage = "Peer message is not authorized."
            case .conflict(let message): lastPeerMessageFailureMessage = message
            case .persistence: lastPeerMessageFailureMessage = "Peer message could not be stored."
            }
            return nil
        } catch {
            lastPeerMessageFailureMessage = "Peer message could not be stored."
            return nil
        }
    }

    private func handlePeerDeliveryReceipt(messageID: String, delivered: Bool) {
        guard let message = store.loadPeerMessage(id: messageID), !message.status.isTerminal else { return }
        if delivered {
            if let updated = PeerMessageStatusMachine.afterUserDirectDelivery(message, at: Date()) {
                _ = store.updatePeerMessage(
                    id: messageID,
                    status: .delivered,
                    deliveredAt: updated.deliveredAt,
                    inboxReadAt: updated.inboxReadAt,
                    error: nil,
                    expectedStatus: .queued,
                    requireUnread: true
                )
                if let current = store.loadPeerMessage(id: messageID) {
                    publishPeerMessage(current)
                    onUserPeerMessageDeliveryChanged?(current, true)
                    onActivityChanged?()
                }
                return
            }
            // Agent-to-agent: the PTY write is only the inbox pointer.
            // Delivery stays on the durable inbox pull.
        } else {
            // A failed wake-up is retryable only while the message is still
            // queued and unread. A late callback must not move a delivered,
            // processing, or terminal message backwards.
            guard PeerMessageStatusMachine.canApplyWakeFailure(to: message) else {
                if let current = store.loadPeerMessage(id: messageID) {
                    publishPeerMessage(current)
                }
                onActivityChanged?()
                return
            }
            _ = store.updatePeerMessage(
                id: messageID,
                status: .queued,
                error: PeerMessageStatusMachine.wakeFailureMessage,
                expectedStatus: .queued,
                requireUnread: true
            )
        }
        if let current = store.loadPeerMessage(id: messageID) {
            publishPeerMessage(current)
            if !delivered,
               current.senderAgentID == nil,
               current.status == .queued,
               current.inboxReadAt == nil {
                onUserPeerMessageDeliveryChanged?(current, false)
            }
        }
        onActivityChanged?()
    }

    func peerInbox(for authority: CallerAuthority, limit: Int) throws -> [PeerMessage] {
        guard store.isOperational else { throw PeerMessagingError.persistence }
        switch authority {
        case .user:
            do {
                return try store.loadPeerMessagesOrThrow(limit: limit, newestFirst: true)
            } catch {
                throw PeerMessagingError.persistence
            }
        case .agent(let identity):
            do {
                let messages = try store.pullPeerInbox(
                    targetAgentID: identity.agentID,
                    limit: max(1, min(limit, PeerMessaging.maxInboxLimit))
                )
                for message in messages {
                    publishPeerMessage(message)
                }
                if !messages.isEmpty { onActivityChanged?() }
                return messages
            } catch {
                throw PeerMessagingError.persistence
            }
        case .none:
            throw PeerMessagingError.unauthorized
        }
    }

    /// Run the documented local retention policy without changing any visible
    /// workspace state. AppDelegate calls this at launch and on a quiet timer;
    /// the returned report is available to diagnostics without UI spam.
    @discardableResult
    func runStorageRetentionTick(now: Date = Date()) -> PaintADERetentionReport {
        store.pruneExpiredData(now: now)
    }

    /// Non-consuming user-facing Realtime snapshot. Unlike an agent's MCP
    /// inbox this does not advance any agent's read cursor. It follows the
    /// current peer contract by limiting the view to unread, non-terminal
    /// messages addressed to currently open stable agent ids; old task rows
    /// and messages for closed/replaced cards never enter this surface.
    func currentPeerInboxForVoice(limit: Int) throws -> [PeerMessage] {
        guard store.isOperational else { throw PeerMessagingError.persistence }
        let activeAgentIDs = Set(windows.map(\.agentID))
        guard !activeAgentIDs.isEmpty else { return [] }
        let candidates: [PeerMessage]
        do {
            candidates = try store.loadPeerMessagesOrThrow(
                targetAgentIDs: activeAgentIDs,
                limit: PeerMessaging.maxInboxLimit,
                unreadOnly: true
            )
        } catch {
            throw PeerMessagingError.persistence
        }
        return PeerMessaging.currentVoiceInbox(
            from: candidates,
            activeAgentIDs: activeAgentIDs,
            limit: limit
        )
    }

    var isPersistenceOperational: Bool {
        store.isOperational
    }

    func peerMessage(id: String, for authority: CallerAuthority) throws -> PeerMessage {
        guard store.isOperational else { throw PeerMessagingError.persistence }
        guard let message = store.loadPeerMessage(id: id) else {
            // loadPeerMessage marks the store non-operational on query errors;
            // inspect that before treating absence as notFound.
            throw PeerMessagingStoreOutcome.loadMiss(storeOperational: store.isOperational)
        }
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
            throw PeerMessagingError.invalidArgs("status must be processing, complete, or failed.")
        }
        let message = try peerMessage(id: id, for: authority)
        if case .agent(let identity) = authority, message.targetAgentID != identity.agentID {
            throw PeerMessagingError.unauthorized
        }
        if case .agent = authority, message.inboxReadAt == nil {
            throw PeerMessagingError.conflict("Read paintade_inbox first — only the inbox pull accepts the message.")
        }
        guard PeerMessageStatus.allowsTransition(from: message.status, to: status) else {
            throw PeerMessagingError.conflict(
                "Invalid peer status transition: \(message.status.rawValue) → \(status.rawValue)."
            )
        }
        let now = Date()
        let completedAt = status.isTerminal ? now : nil
        let cleanError = error.flatMap { PeerMessaging.clean($0, max: 2_000) }
        if store.updatePeerMessage(
            id: id,
            status: status,
            completedAt: completedAt,
            error: cleanError,
            expectedStatus: message.status
        ) {
            let updated = store.loadPeerMessage(id: id) ?? message
            publishPeerMessage(updated)
            onActivityChanged?()
            return updated
        }
        // CAS miss (concurrent status change) vs real store failure.
        let current = store.loadPeerMessage(id: id)
        switch PeerMessagingStoreOutcome.updateMiss(
            storeOperational: store.isOperational,
            current: current,
            requestedStatus: status
        ) {
        case .success(let already):
            publishPeerMessage(already)
            onActivityChanged?()
            return already
        case .failure(let error):
            throw error
        }
    }

    func writePeerMemory(
        scope: PeerMemoryScope,
        scopeID requestedScopeID: String?,
        key rawKey: String,
        value rawValue: String,
        authority: CallerAuthority
    ) throws -> PeerMemoryEntry {
        guard authority != .none else { throw PeerMessagingError.unauthorized }
        guard store.isOperational else { throw PeerMessagingError.persistence }
        guard let key = PeerMessaging.clean(rawKey, max: PeerMessaging.maxKeyLength),
              let value = PeerMessaging.clean(rawValue, max: PeerMessaging.maxMemoryValueLength) else {
            throw PeerMessagingError.invalidArgs("Memory key or value is missing or too long.")
        }
        let scopeID: String
        switch scope {
        case .shared:
            scopeID = "workspace"
        case .thread:
            guard let requestedScopeID = requestedScopeID.flatMap({ PeerMessaging.clean($0, max: PeerMessaging.maxConversationIDLength) }) else {
                throw PeerMessagingError.invalidArgs("Thread memory requires a conversation_id.")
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
                    throw PeerMessagingError.invalidArgs("Agent memory requires an agent_id.")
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
        let saved = store.loadPeerMemory(scope: scope, scopeID: scopeID, key: key, limit: 1)
        guard store.isOperational else { throw PeerMessagingError.persistence }
        return saved.first ?? entry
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
        guard store.isOperational else { throw PeerMessagingError.persistence }
        let rawQuery = query.flatMap { PeerMessaging.clean($0, max: 2_000) }
        let useIndex = rawQuery != nil && key == nil
        let entries = store.loadPeerMemory(
            scope: scope,
            scopeID: scopeID,
            key: key,
            query: useIndex ? nil : rawQuery,
            limit: 200
        )
        guard store.isOperational else { throw PeerMessagingError.persistence }
        let scoped: [PeerMemoryEntry]
        switch authority {
        case .user:
            scoped = entries
        case .agent(let identity):
            scoped = entries.filter { entry in
                entry.scope == .shared || entry.scope == .thread ||
                    (entry.scope == .agent && entry.scopeID == identity.agentID)
            }
        case .none:
            throw PeerMessagingError.unauthorized
        }
        let visible: [PeerMemoryEntry]
        if let key, !key.isEmpty {
            visible = scoped
        } else if let rawQuery {
            visible = PeerMemoryIndex.matches(scoped, query: rawQuery)
        } else {
            visible = scoped.filter { !WorkspaceDesk.isReservedKey($0.key) }
        }
        return Array(visible.prefix(max(1, min(limit, 200))))
    }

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

    func activityOverview() -> WorkspaceActivityOverview {
        let messages: [PeerMessage]
        let messagesUnavailable: Bool
        if !store.isOperational {
            messages = []
            messagesUnavailable = true
        } else {
            do {
                messages = try store.loadPeerMessagesOrThrow(limit: 6, newestFirst: true)
                messagesUnavailable = false
            } catch {
                messages = []
                messagesUnavailable = true
            }
        }
        let desk = workspaceDeskSnapshot()
        return WorkspaceActivityOverview(
            agents: windows.map { controller in
                WorkspaceActivityOverview.Agent(
                    name: controller.name,
                    provider: controller.provider,
                    activity: controller.recorder.activity(now: Date()),
                    lastLine: controller.recorder.lastLine,
                    isOrchestrator: controller.isOrchestrator,
                    launchState: agentRegistry[controller.agentID]?.state ?? .created,
                    capability: agentRegistry[controller.agentID]?.capability
                        ?? ProviderDelivery.capability(providerID: controller.provider.id, workspace: controller.workspace),
                    cardStatus: cardStatus(for: controller)
                )
            },
            messages: messages,
            browsers: browserWindows.map { browser in
                WorkspaceActivityOverview.Browser(
                    id: browser.id,
                    title: browser.pageTitle,
                    url: browser.currentURL,
                    sourceName: browser.sourceName
                )
            },
            messagesUnavailable: messagesUnavailable,
            memoryCount: desk.visibleMemoryCount,
            memoryUnavailable: desk.memoryUnavailable,
            progressOpenCount: desk.progress.openCount,
            progressDoneCount: desk.progress.doneCount
        )
    }

    func deskPageID() -> String {
        WorkspaceDesk.pageID(projectID: currentProject?.id)
    }

    func focusedVisibleAgentName() -> String? {
        let visible = visibleAgents()
        if let lastFocused, visible.contains(where: { $0.name == lastFocused }) {
            return lastFocused
        }
        if visible.count == 1 { return visible[0].name }
        return nil
    }

    func workspaceDeskSnapshot() -> WorkspaceDeskSnapshot {
        let pageID = deskPageID()
        let projectName = currentProject?.name ?? "Default page"
        guard store.isOperational else {
            var empty = WorkspaceDeskSnapshot.empty
            empty.pageID = pageID
            empty.projectName = projectName
            empty.memoryUnavailable = true
            empty.focusedAgentName = focusedVisibleAgentName()
            return empty
        }
        let entries = store.loadPeerMemory(limit: 200)
        guard store.isOperational else {
            var empty = WorkspaceDeskSnapshot.empty
            empty.pageID = pageID
            empty.projectName = projectName
            empty.memoryUnavailable = true
            empty.focusedAgentName = focusedVisibleAgentName()
            return empty
        }
        let pins = WorkspacePinDocument.decode(reservedMemoryValue(WorkspaceDesk.pinsKey, in: entries))
        let progress = WorkspaceProgressDocument.decode(reservedMemoryValue(WorkspaceDesk.progressKey, in: entries))
            .list(for: pageID)
        let sticky = WorkspaceStickyDocument.decode(reservedMemoryValue(WorkspaceDesk.stickyKey, in: entries))
            .text(for: pageID)
        let visibleMemory = entries
            .filter { !WorkspaceDesk.isReservedKey($0.key) }
            .sorted { lhs, rhs in
                let leftPinned = pins.contains(lhs.id)
                let rightPinned = pins.contains(rhs.id)
                if leftPinned != rightPinned { return leftPinned && !rightPinned }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id > rhs.id
            }
        return WorkspaceDeskSnapshot(
            pageID: pageID,
            projectName: projectName,
            progress: progress,
            memory: visibleMemory,
            memoryUnavailable: false,
            pinnedIDs: pins.ids,
            stickyPreview: sticky,
            focusedAgentName: focusedVisibleAgentName()
        )
    }

    @discardableResult
    func handleDeskAction(_ action: WorkspaceDeskAction) -> String? {
        switch action {
        case .toggleProgress(let id):
            var list = workspaceDeskSnapshot().progress
            guard list.toggle(id), saveProgressList(list) else {
                return "Progress could not be updated."
            }
            return nil
        case .addProgress(let text):
            var list = workspaceDeskSnapshot().progress
            guard list.add(text) != nil else {
                return list.items.count >= WorkspaceDesk.maxProgressItems
                    ? "Progress is full."
                    : "Add a short progress item first."
            }
            guard saveProgressList(list) else { return "Progress could not be stored." }
            return nil
        case .addMemory(let text):
            do {
                _ = try saveUserMemoryNote(text)
                return nil
            } catch let error as PeerMessagingError {
                return memoryErrorMessage(error)
            } catch {
                return "Note could not be saved."
            }
        case .removeProgress(let id):
            var list = workspaceDeskSnapshot().progress
            guard list.remove(id), saveProgressList(list) else {
                return "Progress item could not be removed."
            }
            return nil
        case .pinMemory(let id, let pinned):
            guard setMemoryPinned(id: id, pinned: pinned) else {
                return "Memory pin could not be saved."
            }
            return nil
        case .deleteMemory(let id):
            do {
                try deleteUserMemory(id: id)
                return nil
            } catch let error as PeerMessagingError {
                return memoryErrorMessage(error)
            } catch {
                return "Memory could not be deleted."
            }
        case .openSticky, .sendSticky:
            return nil
        }
    }

    func loadStickyText() -> String {
        workspaceDeskSnapshot().stickyPreview
    }

    @discardableResult
    func saveStickyText(_ text: String, pageID: String? = nil) -> Bool {
        var document = loadStickyDocument()
        document.setText(text, for: pageID ?? deskPageID())
        return saveReservedMemory(key: WorkspaceDesk.stickyKey, value: document.encode())
    }

    private func saveProgressList(_ list: ProgressList) -> Bool {
        var document = loadProgressDocument()
        document.setList(list, for: deskPageID())
        return saveReservedMemory(key: WorkspaceDesk.progressKey, value: document.encode())
    }

    private func setMemoryPinned(id: String, pinned: Bool) -> Bool {
        var document = loadPinDocument()
        document.setPinned(id, pinned: pinned)
        return saveReservedMemory(key: WorkspaceDesk.pinsKey, value: document.encode())
    }

    @discardableResult
    func saveUserMemoryNote(_ rawText: String) throws -> PeerMemoryEntry {
        guard let value = PeerMessaging.clean(rawText, max: PeerMessaging.maxMemoryValueLength) else {
            throw PeerMessagingError.invalidArgs("Add a short note first.")
        }
        guard let key = PeerMemoryIndex.key(from: value) else {
            throw PeerMessagingError.invalidArgs("Add a short note first.")
        }
        return try writePeerMemory(
            scope: .shared,
            scopeID: nil,
            key: key,
            value: value,
            authority: .user
        )
    }

    private func deleteUserMemory(id: String) throws {
        guard store.isOperational else { throw PeerMessagingError.persistence }
        guard let entry = store.loadPeerMemory(id: id) else {
            throw PeerMessagingStoreOutcome.loadMiss(storeOperational: store.isOperational)
        }
        guard !WorkspaceDesk.isReservedKey(entry.key) else {
            throw PeerMessagingError.invalidArgs("Desk memory is edited in Mission Control.")
        }
        guard store.deletePeerMemory(id: id) else { throw PeerMessagingError.persistence }
        var pins = loadPinDocument()
        if pins.contains(id) {
            pins.setPinned(id, pinned: false)
            _ = saveReservedMemory(key: WorkspaceDesk.pinsKey, value: pins.encode())
        }
        onActivityChanged?()
    }

    private func loadProgressDocument() -> WorkspaceProgressDocument {
        WorkspaceProgressDocument.decode(loadReservedMemory(WorkspaceDesk.progressKey))
    }

    private func loadStickyDocument() -> WorkspaceStickyDocument {
        WorkspaceStickyDocument.decode(loadReservedMemory(WorkspaceDesk.stickyKey))
    }

    private func loadPinDocument() -> WorkspacePinDocument {
        WorkspacePinDocument.decode(loadReservedMemory(WorkspaceDesk.pinsKey))
    }

    private func loadReservedMemory(_ key: String) -> String {
        guard store.isOperational else { return "" }
        let entries = store.loadPeerMemory(scope: .shared, scopeID: WorkspaceDesk.sharedScopeID, key: key, limit: 1)
        return entries.first?.value ?? ""
    }

    private func saveReservedMemory(key: String, value: String) -> Bool {
        do {
            _ = try writePeerMemory(
                scope: .shared,
                scopeID: WorkspaceDesk.sharedScopeID,
                key: key,
                value: value,
                authority: .user
            )
            return true
        } catch {
            return false
        }
    }

    private func reservedMemoryValue(_ key: String, in entries: [PeerMemoryEntry]) -> String {
        entries.first { $0.scope == .shared && $0.scopeID == WorkspaceDesk.sharedScopeID && $0.key == key }?.value ?? ""
    }

    private func memoryErrorMessage(_ error: PeerMessagingError) -> String {
        switch error {
        case .invalidArgs(let message): return message
        case .notFound: return "Memory entry is gone."
        case .unauthorized: return "Memory change is not authorized."
        case .conflict(let message): return message
        case .persistence: return "Memory is temporarily unavailable."
        }
    }

    @discardableResult
    func closeAgent(named name: String) -> Bool {
        closeAgent(idOrName: name)
    }

    @discardableResult
    func closeAgent(idOrName value: String) -> Bool {
        guard let controller = controller(named: value) else { return false }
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
        guard !isWorkspaceTransitioning else { return }
        persistenceCoordinator.schedule { [weak self] in
            self?.saveNow()
        }
    }

    @discardableResult
    private func saveNow() -> Bool {
        guard !isWorkspaceTransitioning else { return true }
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
                worldHeight: world.height
            )
        }
        guard store.saveLayout(windows: stored, browsers: storedBrowsers) else {
            reportPersistenceFailure(message: "Layout could not be stored.", detail: "sqlite")
            return false
        }
        lastPersistenceFailureMessage = nil
        persistenceFailureReported = false
        return true
    }

    private func reportPersistenceFailure(message: String, detail: String) {
        lastPersistenceFailureMessage = message
        guard !persistenceFailureReported else { return }
        persistenceFailureReported = true
        speech.respond(message)
        auditEvent?(AuditEvent(
            action: "persistence.layout_save_failed",
            source: "app",
            target: "workspace",
            outcome: "error",
            detail: detail
        ))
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
        guard store.isOperational else {
            projects = []
            currentProject = nil
            reportPersistenceFailure(message: "Projects could not be loaded.", detail: "store-unavailable")
            return
        }
        projects = store.loadProjects()
        guard store.isOperational else {
            projects = []
            currentProject = nil
            reportPersistenceFailure(message: "Projects could not be loaded.", detail: "project-query")
            return
        }
        let currentID = store.currentProjectID()
        guard store.isOperational else {
            projects = []
            currentProject = nil
            reportPersistenceFailure(message: "Projects could not be loaded.", detail: "project-query")
            return
        }
        currentProject = projects.first { $0.id == currentID }
    }

    /// Creates ~/Documents/PaintADE-Projekte/<name> (conflicts → "Name 2"),
    /// registers it, and makes it current. Cards from the previous project
    /// stay alive but are hidden until that project is selected again.
    func createProject(name: String) {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("PaintADE-Projekte", isDirectory: true)

        let fileManager = FileManager.default
        let folderURL: URL
        let folderName: String
        var newlyCreatedFolder: URL?
        do {
            try fileManager.createDirectory(at: base, withIntermediateDirectories: true)
            guard let resolvedBase = ProjectPathPolicy.resolvedDirectoryURL(base, fileManager: fileManager) else {
                throw ProjectPathError.baseUnavailable
            }
            let normalized = try ProjectPathPolicy.normalizedFolderName(name)
            var candidateName = normalized
            var candidateURL = try ProjectPathPolicy.candidateURL(
                forFolderName: candidateName,
                in: resolvedBase,
                fileManager: fileManager
            )
            var suffix = 2
            var attempts = 0
            while fileManager.fileExists(atPath: candidateURL.path) {
                attempts += 1
                guard attempts < ProjectPathPolicy.maxConflictAttempts else {
                    throw ProjectPathError.tooManyConflicts
                }
                candidateName = "\(normalized) \(suffix)"
                suffix += 1
                candidateURL = try ProjectPathPolicy.candidateURL(
                    forFolderName: candidateName,
                    in: resolvedBase,
                    fileManager: fileManager
                )
            }

            // Do not use withIntermediateDirectories here: the base was
            // checked above and a missing intermediate component would make a
            // path-boundary regression harder to spot.
            try fileManager.createDirectory(at: candidateURL, withIntermediateDirectories: false)
            newlyCreatedFolder = candidateURL
            let resolvedCandidate = candidateURL.resolvingSymlinksInPath().standardizedFileURL
            guard ProjectPathPolicy.isStrictDescendant(resolvedCandidate, of: resolvedBase) else {
                throw ProjectPathError.outsideBase
            }
            folderURL = candidateURL
            folderName = candidateName
        } catch {
            if let newlyCreatedFolder {
                removeNewlyCreatedProjectFolder(newlyCreatedFolder)
            }
            let projectError = (error as? ProjectPathError) ?? .createFailed
            speech.respond(projectError.feedbackMessage)
            auditEvent?(AuditEvent(
                action: "project.create_failed",
                source: "user",
                target: "",
                outcome: "rejected",
                detail: projectError.auditDetail
            ))
            return
        }
        let path = folderURL.resolvingSymlinksInPath().path
        if let existing = projects.first(where: { $0.path.caseInsensitiveCompare(path) == .orderedSame }) {
            switchProject(to: existing.id)
            return
        }
        let project = Project(id: UUID().uuidString, name: folderName, path: path)
        guard store.addProject(project) else {
            removeNewlyCreatedProjectFolder(folderURL)
            speech.respond("Project could not be stored.")
            auditEvent?(AuditEvent(
                action: "project.create_failed",
                source: "user",
                target: "",
                outcome: "persistence",
                detail: "project-registry"
            ))
            return
        }
        loadProjectsState()
        switchProject(to: project.id)
    }

    /// Only removes a real, empty directory that this invocation created. A
    /// symlink or a directory containing anything is left untouched so a
    /// concurrent filesystem change cannot turn error cleanup into deletion of
    /// user/attacker-owned data.
    private func removeNewlyCreatedProjectFolder(_ url: URL) {
        let fileManager = FileManager.default
        guard !ProjectPathPolicy.isSymbolicLink(url, fileManager: fileManager) else { return }
        var isDirectory = ObjCBool(false)
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              let contents = try? fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil),
              contents.isEmpty else { return }
        try? fileManager.removeItem(at: url)
    }

    func presentOpenProjectPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a project folder — new agents start there."
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.adoptProjectFolder(url)
        }
    }

    private func adoptProjectFolder(_ url: URL) {
        // Resolve symlinks (/tmp → /private/tmp) and NFD-normalize so
        // dedupe/matching/restore stay consistent.
        let fileManager = FileManager.default
        var isDirectory = ObjCBool(false)
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              !ProjectPathPolicy.isSymbolicLink(url, fileManager: fileManager),
              fileManager.isReadableFile(atPath: url.path),
              fileManager.isWritableFile(atPath: url.path) else {
            speech.respond("The selected project folder is not a readable and writable directory.")
            auditEvent?(AuditEvent(
                action: "project.open_failed",
                source: "user",
                target: "",
                outcome: "rejected",
                detail: "folder-unavailable"
            ))
            return
        }
        let resolved = url.resolvingSymlinksInPath()
        let path = resolved.path.precomposedStringWithCanonicalMapping
        if let existing = projects.first(where: { $0.path.caseInsensitiveCompare(path) == .orderedSame }) {
            switchProject(to: existing.id)
            return
        }
        let project = Project(id: UUID().uuidString, name: resolved.lastPathComponent, path: path)
        guard store.addProject(project) else {
            speech.respond("Project could not be stored.")
            reportPersistenceFailure(message: "Project could not be stored.", detail: "project-registry")
            return
        }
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
        guard saveNow() else {
            speech.respond("Project switch cancelled because the current layout could not be saved.")
            return
        }
        guard store.setCurrentProject(id: id) else {
            reportPersistenceFailure(message: "Project could not be activated.", detail: "current-project")
            return
        }
        loadProjectsState()
        applyWorldFrames(animated: true)
        lastFocused = currentProjectWindows.last?.name
        onProjectsChanged?()
        onActivityChanged?()
        if let currentProject {
            speech.speak("Project \(currentProject.name) active. This project's terminals are open.")
        }
    }

    /// Removes the registry entry only — never touches the folder on disk.
    func forgetProject(id: String) {
        let wasCurrent = currentProject?.id == id
        if wasCurrent, isFocusModeActive { _ = exitFocusMode() }
        guard store.forgetProject(id: id) else {
            reportPersistenceFailure(message: "Project could not be removed from PaintADE.", detail: "project-registry")
            return
        }
        loadProjectsState()
        if wasCurrent {
            applyWorldFrames(animated: true)
            lastFocused = currentProjectWindows.last?.name
            onActivityChanged?()
        }
        onProjectsChanged?()
    }
}
