import AppKit

/// Pure, deterministic window geometry. Keeping this separate from AppKit
/// window ownership makes every arrangement testable without launching UI.
enum WindowLayout {
    static func frames(count: Int, canvas: NSRect, gap: CGFloat = 16) -> [NSRect] {
        guard count > 0 else { return [] }
        let halfWidth = (canvas.width - gap) / 2
        let halfHeight = (canvas.height - gap) / 2
        func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSRect {
            NSRect(x: x, y: y, width: width, height: height).integral
        }

        switch count {
        case 1:
            let width = min(canvas.width, max(minWindowSize.width, canvas.width * 0.72))
            let height = min(canvas.height, max(minWindowSize.height, canvas.height * 0.78))
            return [rect(canvas.midX - width / 2, canvas.midY - height / 2, width, height)]
        case 2:
            return [
                rect(canvas.minX, canvas.minY, halfWidth, canvas.height),
                rect(canvas.minX + halfWidth + gap, canvas.minY, halfWidth, canvas.height),
            ]
        case 3:
            let primaryWidth = (canvas.width - gap) * 0.59
            let sideWidth = canvas.width - primaryWidth - gap
            return [
                rect(canvas.minX, canvas.minY, primaryWidth, canvas.height),
                rect(canvas.minX + primaryWidth + gap, canvas.minY + halfHeight + gap, sideWidth, halfHeight),
                rect(canvas.minX + primaryWidth + gap, canvas.minY, sideWidth, halfHeight),
            ]
        case 4:
            return [
                rect(canvas.minX, canvas.minY + halfHeight + gap, halfWidth, halfHeight),
                rect(canvas.minX + halfWidth + gap, canvas.minY + halfHeight + gap, halfWidth, halfHeight),
                rect(canvas.minX, canvas.minY, halfWidth, halfHeight),
                rect(canvas.minX + halfWidth + gap, canvas.minY, halfWidth, halfHeight),
            ]
        default:
            let columns = Int(ceil(sqrt(Double(count))))
            let rows = Int(ceil(Double(count) / Double(columns)))
            let width = (canvas.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
            let height = (canvas.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
            return (0..<count).map { index in
                let row = index / columns
                let column = index % columns
                return rect(
                    canvas.minX + CGFloat(column) * (width + gap),
                    canvas.maxY - CGFloat(row + 1) * height - CGFloat(row) * gap,
                    width,
                    height
                )
            }
        }
    }
}

final class WindowManager {
    private var windows: [AgentWindowController] = []
    private var browserWindows: [BrowserWindowController] = []
    private var nameIndex = 0
    private let store = SessionStore()
    let speech: SpeechFeedback
    private var saveWorkItem: DispatchWorkItem?
    private var canvasViewport: CanvasViewport
    private var orchestratorName: String?
    private var autoArrangeMode: AutoArrangeMode
    private var taskActivities: [TaskActivity] = []

    private let layoutMargin: CGFloat = 24
    private let layoutGap: CGFloat = 16
    /// Leaves visual breathing room above the compact command bar.
    private let layoutBottomInset: CGFloat = 64

    init(config: AppConfig) {
        speech = SpeechFeedback(config: config)
        canvasViewport = CanvasViewport(
            offset: NSPoint(x: config.canvasOffsetX, y: config.canvasOffsetY),
            zoom: CGFloat(config.canvasZoom)
        )
        orchestratorName = config.orchestratorName
        autoArrangeMode = config.autoArrangeMode
        loadProjectsState()
        taskActivities = store.loadTaskActivities()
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
    /// Lets the lightweight activity overview refresh while it is visible.
    var onActivityChanged: (() -> Void)?

    private(set) var projects: [Project] = []
    private(set) var currentProject: Project?
    /// New windows open inside the current project's folder.
    private var effectiveWorkspace: String? { currentProject?.path }

    /// The most recently opened or focused window — the target for pronoun
    /// commands like "sag ihm, er soll …".
    private(set) var lastFocused: String?
    var currentAutoArrangeMode: AutoArrangeMode { autoArrangeMode }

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
            // Restore with the STORED workspace — after a mid-session project
            // switch + relaunch every window returns to the folder it ran in.
            let controller = makeController(provider: provider, name: sw.name, workspace: sw.workspace)
            windows.append(controller)
            // Clamp to the minimum size so a stale or hand-edited frame can
            // never restore an unusably small window.
            let frame = NSRect(
                x: sw.x,
                y: sw.y,
                width: max(minWindowSize.width, sw.width),
                height: max(minWindowSize.height, sw.height)
            )
            controller.show(frame: frame)
        }
        nameIndex = windows.count
        if let orchestratorName,
           !windows.contains(where: { $0.name.caseInsensitiveCompare(orchestratorName) == .orderedSame }) {
            self.orchestratorName = nil
            persistOrchestratorName()
        }
        restoreBrowsers()
        // The last-restored window is the key window — a sensible default
        // target for pronoun commands ("sag ihm …") right after launch.
        lastFocused = windows.last?.name
    }

    @discardableResult
    func openWindow(for provider: Provider, requestedName: String? = nil) -> String {
        let base: String
        if let requestedName, !requestedName.trimmingCharacters(in: .whitespaces).isEmpty {
            base = requestedName.trimmingCharacters(in: .whitespaces)
        } else if provider.isPlainShell {
            // Plain shells don't draw from the Paw Patrol pool — agent names
            // double as STT vocabulary and shouldn't label dumb terminals.
            base = "Terminal"
        } else {
            base = namePool[nameIndex % namePool.count]
            nameIndex += 1
        }
        let name = uniqueName(base)

        let controller = makeController(provider: provider, name: name, workspace: effectiveWorkspace)
        windows.append(controller)

        let initialFrame: NSRect
        switch autoArrangeMode {
        case .manual, .automatic:
            initialFrame = spawnCanvasFrame(size: controller.window.frame.size, index: canvasWindows.count - 1)
        case .newCards:
            initialFrame = arrangedFrames(count: windows.count).last
                ?? spawnCanvasFrame(size: controller.window.frame.size, index: canvasWindows.count - 1)
        }
        controller.show(frame: initialFrame)
        if autoArrangeMode == .automatic { arrangeWindows() }
        saveNow()
        lastFocused = name
        onActivityChanged?()
        speech.speak("\(name) gestartet")
        return name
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

    private func makeController(provider: Provider, name: String, workspace: String?) -> AgentWindowController {
        let controller = AgentWindowController(provider: provider, name: name, workspace: workspace)
        controller.onClose = { [weak self] c in self?.remove(c) }
        controller.onCloseRequest = { [weak self] c in self?.requestClose(c) }
        controller.onFrameChanged = { [weak self] _ in self?.scheduleSave() }
        controller.onDidBecomeKey = { [weak self] c in
            self?.lastFocused = c.name
        }
        controller.onToggleOrchestrator = { [weak self] c in
            _ = self?.toggleOrchestrator(named: c.name)
        }
        controller.onProviderUnavailable = { [weak self] c in
            self?.setLatestTaskState(for: c.name, to: .failed)
            self?.speech.respond("\(c.name): Die \(c.provider.label)-CLI fehlt. Wartende Aufgaben wurden nicht gesendet.")
        }
        if let orchestratorName,
           orchestratorName.caseInsensitiveCompare(name) == .orderedSame {
            controller.setOrchestrator(true)
        }
        return controller
    }

    private func remove(_ controller: AgentWindowController) {
        let name = controller.name
        windows.removeAll { $0 === controller }
        if orchestratorName?.caseInsensitiveCompare(name) == .orderedSame {
            orchestratorName = nil
            persistOrchestratorName()
        }
        if autoArrangeMode == .automatic { arrangeWindows() }
        setLatestTaskState(for: name, to: .interrupted)
        saveNow()
        onActivityChanged?()
        speech.speak("\(name) beendet")
    }

    func bringAllToFront() {
        for window in canvasWindows { window.orderFront(nil) }
    }

    var currentCanvasViewport: CanvasViewport { canvasViewport }

    /// Opens a persisted research card. It is still intentionally one tab per
    /// card; that maps directly to a task/research context without importing a
    /// browser's private profile, cookies, or arbitrary history.
    func openBrowser(
        url: URL = URL(string: "https://www.google.com")!,
        id: String = UUID().uuidString,
        title: String = "Research",
        sourceName: String? = nil,
        frame: NSRect? = nil
    ) {
        guard BrowserNavigation.isWebURL(url) else { return }
        let controller = BrowserWindowController(id: id, url: url, title: title, sourceName: sourceName)
        controller.onClose = { [weak self] browser in
            self?.browserWindows.removeAll { $0 === browser }
            self?.saveNow()
            self?.onActivityChanged?()
        }
        controller.onFrameChanged = { [weak self] _ in self?.scheduleSave() }
        controller.onNavigationChanged = { [weak self] _ in self?.scheduleSave() }
        browserWindows.append(controller)
        let initialFrame = frame ?? spawnCanvasFrame(
            size: controller.window.frame.size,
            index: canvasWindows.count - 1
        )
        controller.show(frame: initialFrame)
        saveNow()
        onActivityChanged?()
    }

    private func restoreBrowsers() {
        for browser in store.loadBrowsers() {
            guard let url = URL(string: browser.url), BrowserNavigation.isWebURL(url) else { continue }
            let frame = NSRect(
                x: browser.x,
                y: browser.y,
                width: max(canvasMinimumWindowSize.width, browser.width),
                height: max(canvasMinimumWindowSize.height, browser.height)
            )
            openBrowser(url: url, id: browser.id, title: browser.title, sourceName: browser.sourceName, frame: frame)
        }
    }

    private var canvasWindows: [NSWindow] {
        windows.map(\.window) + browserWindows.map(\.window)
    }

    /// Scroll on empty desktop space translates all agent cards together.
    func panCanvas(by delta: NSPoint) {
        guard delta != .zero else { return }
        for window in canvasWindows {
            window.setFrameOrigin(NSPoint(
                x: window.frame.minX + delta.x,
                y: window.frame.minY + delta.y
            ))
        }
        canvasViewport.pan(by: delta)
        saveCanvasViewport()
        saveNow()
        onCanvasViewportChanged?(canvasViewport)
    }

    /// Pinch on empty desktop space scales the native terminal cards around
    /// the visible workspace center. This is the compatible bridge until the
    /// later embedded-card canvas replaces separate NSWindows entirely.
    func magnifyCanvas(by magnification: CGFloat) {
        guard let visible = (screenProvider?() ?? NSScreen.main)?.visibleFrame else { return }
        let factor = canvasViewport.magnify(by: magnification)
        guard factor != 1 else { return }
        let center = NSPoint(x: visible.midX, y: visible.midY)
        for window in canvasWindows {
            let frame = window.frame
            let size = NSSize(
                width: max(canvasMinimumWindowSize.width, frame.width * factor),
                height: max(canvasMinimumWindowSize.height, frame.height * factor)
            )
            let origin = NSPoint(
                x: center.x + (frame.minX - center.x) * factor,
                y: center.y + (frame.minY - center.y) * factor
            )
            window.setFrame(NSRect(origin: origin, size: size), display: true)
        }
        saveCanvasViewport()
        saveNow()
        onCanvasViewportChanged?(canvasViewport)
    }

    /// The escape hatch for a workspace panned away from the screen: restore
    /// default navigation and apply the deterministic team layout.
    func resetCanvas() {
        canvasViewport.reset()
        arrangeWindows()
        for (index, browser) in browserWindows.enumerated() {
            browser.window.setFrame(
                spawnCanvasFrame(size: browser.window.frame.size, index: windows.count + index),
                display: true,
                animate: true
            )
        }
        saveCanvasViewport()
        saveNow()
        onCanvasViewportChanged?(canvasViewport)
    }

    /// Explicit user-facing reflow. Open/close events deliberately do not call
    /// this: a Canvas camera must stay where the user left it.
    func arrangeWindowsNow() {
        arrangeWindows()
        saveNow()
    }

    func setAutoArrangeMode(_ mode: AutoArrangeMode) {
        guard autoArrangeMode != mode else { return }
        autoArrangeMode = mode
        AppConfig.write { $0["autoArrangeMode"] = mode.rawValue }
        speech.respond("Automatische Anordnung: \(mode.title).")
    }

    /// A conscious team reflow in world space. The current pan/zoom is
    /// projected onto the resulting frames, so layout never resets the camera.
    private func arrangeWindows() {
        let frames = arrangedFrames(count: windows.count)
        for (controller, frame) in zip(windows, frames) {
            controller.window.setFrame(frame, display: true, animate: true)
        }
    }

    private func arrangedFrames(count: Int) -> [NSRect] {
        guard count > 0, let visible = (screenProvider?() ?? NSScreen.main)?.visibleFrame else { return [] }
        let canvas = NSRect(
            x: visible.minX + layoutMargin,
            y: visible.minY + layoutBottomInset,
            width: max(minWindowSize.width, visible.width - layoutMargin * 2),
            height: max(minWindowSize.height, visible.height - layoutBottomInset - layoutMargin)
        )
        let baseFrames = WindowLayout.frames(count: count, canvas: canvas, gap: layoutGap)
        let center = NSPoint(x: visible.midX, y: visible.midY)
        return baseFrames.map { projectCanvasFrame($0, around: center) }
    }

    /// New cards open close to the current visual center at the CURRENT zoom.
    /// This is intentionally separate from auto-layout: a new card must not
    /// zoom the whole workspace back to a full-screen desktop arrangement.
    private func spawnCanvasFrame(size: NSSize, index: Int) -> NSRect {
        guard let visible = (screenProvider?() ?? NSScreen.main)?.visibleFrame else {
            return NSRect(origin: .zero, size: size)
        }
        let zoomedSize = NSSize(
            width: max(canvasMinimumWindowSize.width, size.width * canvasViewport.zoom),
            height: max(canvasMinimumWindowSize.height, size.height * canvasViewport.zoom)
        )
        let step = CGFloat(index % 5) * 18 * canvasViewport.zoom
        return NSRect(
            x: visible.midX - zoomedSize.width / 2 + step,
            y: visible.midY - zoomedSize.height / 2 - step,
            width: zoomedSize.width,
            height: zoomedSize.height
        )
    }

    private func projectCanvasFrame(_ frame: NSRect, around center: NSPoint) -> NSRect {
        let zoom = canvasViewport.zoom
        let size = NSSize(
            width: max(canvasMinimumWindowSize.width, frame.width * zoom),
            height: max(canvasMinimumWindowSize.height, frame.height * zoom)
        )
        return NSRect(
            x: center.x + (frame.minX - center.x) * zoom + canvasViewport.offset.x,
            y: center.y + (frame.minY - center.y) * zoom + canvasViewport.offset.y,
            width: size.width,
            height: size.height
        )
    }

    // MARK: Agent control (used by the voice layer)

    struct AgentInfo {
        let name: String
        let provider: Provider
        let workspace: String?
        let isOrchestrator: Bool
    }

    func agents() -> [AgentInfo] {
        windows.map {
            AgentInfo(name: $0.name, provider: $0.provider, workspace: $0.workspace, isOrchestrator: $0.isOrchestrator)
        }
    }

    /// Assign exactly one non-terminal agent as coordinator. The selected card
    /// receives the visible briefing; all providers inherit `paintade` in PATH.
    @discardableResult
    func toggleOrchestrator(named name: String) -> Bool? {
        guard let target = controller(named: name), !target.provider.isPlainShell else { return nil }
        let enabling = !target.isOrchestrator
        for controller in windows {
            controller.setOrchestrator(enabling && controller === target)
        }
        orchestratorName = enabling ? target.name : nil
        persistOrchestratorName()
        speech.respond(enabling ? "\(target.name) ist jetzt Orchestrator." : "Orchestrator deaktiviert.")
        return enabling
    }

    private func controller(named name: String) -> AgentWindowController? {
        let needle = name.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return nil }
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

    @discardableResult
    func focus(name: String) -> Bool {
        guard let controller = controller(named: name) else { return false }
        controller.window.makeKeyAndOrderFront(nil)
        activateApp()
        lastFocused = controller.name
        return true
    }

    @discardableResult
    func sendTask(toName name: String, text: String, sourceName: String? = nil) -> Bool {
        guard let controller = controller(named: name) else { return false }
        // Interactive terminal UIs (Gemini et al.) submit on the physical
        // Return byte, not a line-feed merely pasted into their editor.
        controller.sendInput(TerminalInput.submitting(text))
        controller.lastTask = text
        let now = Date()
        taskActivities.insert(TaskActivity(
            id: UUID().uuidString,
            targetName: controller.name,
            sourceName: sourceName.flatMap { resolveAgentName($0) },
            text: text,
            state: .assigned,
            createdAt: now,
            updatedAt: now
        ), at: 0)
        // Keep the overview compact and bounded while retaining a useful
        // restart-safe history. Completed entries are pruned before active
        // hand-offs, never the other way around.
        if taskActivities.count > 80 {
            taskActivities = Array(taskActivities.prefix(80))
        }
        store.saveTaskActivities(taskActivities)
        onActivityChanged?()
        return true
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
        setLatestTaskState(for: controller.name, to: .completed)
    }

    func activityOverview() -> WorkspaceActivityOverview {
        WorkspaceActivityOverview(
            agents: windows.map { controller in
                WorkspaceActivityOverview.Agent(
                    name: controller.name,
                    provider: controller.provider,
                    activity: controller.recorder.activity(now: Date()),
                    lastLine: controller.recorder.lastLine,
                    isOrchestrator: controller.isOrchestrator
                )
            },
            tasks: taskActivities,
            browsers: browserWindows.map { browser in
                WorkspaceActivityOverview.Browser(
                    title: browser.pageTitle,
                    url: browser.currentURL,
                    sourceName: browser.sourceName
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
        let item = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    private func saveNow() {
        let stored = windows.map { controller in
            StoredWindow(
                providerID: controller.provider.id,
                name: controller.name,
                x: controller.window.frame.origin.x,
                y: controller.window.frame.origin.y,
                width: controller.window.frame.width,
                height: controller.window.frame.height,
                workspace: controller.workspace
            )
        }
        store.saveWindows(stored)
        let storedBrowsers = browserWindows.map { browser in
            StoredBrowser(
                id: browser.id,
                url: browser.currentURL.absoluteString,
                title: browser.pageTitle,
                sourceName: browser.sourceName,
                x: browser.window.frame.origin.x,
                y: browser.window.frame.origin.y,
                width: browser.window.frame.width,
                height: browser.window.frame.height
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
    /// registers it, and makes it current. Affects only NEW windows.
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
        store.setCurrentProject(id: project.id)
        loadProjectsState()
        onProjectsChanged?()
        speech.speak("Projekt \(folderName) bereit. Neue Agenten öffnen dort.")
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
        store.setCurrentProject(id: project.id)
        loadProjectsState()
        onProjectsChanged?()
        speech.speak("Projekt \(project.name) aktiv. Neue Agenten öffnen dort.")
    }

    func switchProject(to id: String) {
        store.setCurrentProject(id: id)
        loadProjectsState()
        onProjectsChanged?()
        if let currentProject {
            speech.speak("Projekt \(currentProject.name) aktiv. Laufende Fenster bleiben, wo sie sind.")
        }
    }

    /// Removes the registry entry only — never touches the folder on disk.
    func forgetProject(id: String) {
        store.forgetProject(id: id)
        loadProjectsState()
        onProjectsChanged?()
    }
}
