import AppKit

final class WindowManager {
    private var windows: [AgentWindowController] = []
    private var nameIndex = 0
    private var cascadeIndex = 0
    private let store = SessionStore()
    let speech: SpeechFeedback
    private var saveWorkItem: DispatchWorkItem?

    private let layoutMargin: CGFloat = 24
    private let layoutGap: CGFloat = 16
    /// Leaves visual breathing room above the command bar and agent shelf.
    private let layoutBottomInset: CGFloat = 88

    init(config: AppConfig) {
        speech = SpeechFeedback(config: config)
        loadProjectsState()
    }

    /// Called with the open agents and the currently focused name — drives
    /// the command bar's chip row.
    var onAgentsChanged: (([AgentInfo], _ focused: String?) -> Void)?
    /// Project list / current project changed — refresh menus + bar label.
    var onProjectsChanged: (() -> Void)?

    private(set) var projects: [Project] = []
    private(set) var currentProject: Project?
    /// New windows open inside the current project's folder.
    private var effectiveWorkspace: String? { currentProject?.path }

    /// The most recently opened or focused window — the target for pronoun
    /// commands like "sag ihm, er soll …".
    private(set) var lastFocused: String?

    /// Restore the persisted desktop layout, or open two default agents on first launch.
    func restoreOrCreateDefaults() {
        let stored = store.loadWindows()
        if stored.isEmpty {
            openWindow(for: providers[0]) // Codex / Chase
            openWindow(for: providers[1]) // Claude / Marshall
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
        cascadeIndex = windows.count
        notifyChanged()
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

        let size = controller.window.frame.size
        controller.show(at: nextCascadeOrigin(windowSize: size))
        cascadeIndex += 1

        arrangeWindows()
        notifyChanged()
        saveNow()
        lastFocused = name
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
        controller.onFrameChanged = { [weak self] _ in self?.scheduleSave() }
        controller.onDidBecomeKey = { [weak self] c in
            self?.lastFocused = c.name
            self?.notifyChanged() // highlight the focused chip on click-focus
        }
        return controller
    }

    private func remove(_ controller: AgentWindowController) {
        let name = controller.name
        windows.removeAll { $0 === controller }
        arrangeWindows()
        notifyChanged()
        saveNow()
        speech.speak("\(name) beendet")
    }

    func bringAllToFront() {
        for controller in windows {
            controller.window.orderFront(nil)
        }
    }

    /// Explicit user-facing reflow, used after manual rearrangement.
    func arrangeWindowsNow() {
        arrangeWindows()
        saveNow()
    }

    /// Reflow windows after an open or close. A manual move stays intact until
    /// that next lifecycle event, so the desktop feels organized without
    /// fighting the user's placement while they work.
    private func arrangeWindows() {
        guard !windows.isEmpty,
              let visible = NSScreen.main?.visibleFrame else { return }

        let canvas = NSRect(
            x: visible.minX + layoutMargin,
            y: visible.minY + layoutBottomInset,
            width: max(minWindowSize.width, visible.width - layoutMargin * 2),
            height: max(minWindowSize.height, visible.height - layoutBottomInset - layoutMargin)
        )
        let frames = layoutFrames(count: windows.count, canvas: canvas)
        for (controller, frame) in zip(windows, frames) {
            controller.window.setFrame(frame, display: true, animate: true)
        }
    }

    private func layoutFrames(count: Int, canvas: NSRect) -> [NSRect] {
        let halfWidth = (canvas.width - layoutGap) / 2
        let halfHeight = (canvas.height - layoutGap) / 2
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
                rect(canvas.minX + halfWidth + layoutGap, canvas.minY, halfWidth, canvas.height),
            ]
        case 3:
            let primaryWidth = (canvas.width - layoutGap) * 0.59
            let sideWidth = canvas.width - primaryWidth - layoutGap
            return [
                rect(canvas.minX, canvas.minY, primaryWidth, canvas.height),
                rect(canvas.minX + primaryWidth + layoutGap, canvas.minY + halfHeight + layoutGap, sideWidth, halfHeight),
                rect(canvas.minX + primaryWidth + layoutGap, canvas.minY, sideWidth, halfHeight),
            ]
        case 4:
            return [
                rect(canvas.minX, canvas.minY + halfHeight + layoutGap, halfWidth, halfHeight),
                rect(canvas.minX + halfWidth + layoutGap, canvas.minY + halfHeight + layoutGap, halfWidth, halfHeight),
                rect(canvas.minX, canvas.minY, halfWidth, halfHeight),
                rect(canvas.minX + halfWidth + layoutGap, canvas.minY, halfWidth, halfHeight),
            ]
        default:
            let columns = Int(ceil(sqrt(Double(count))))
            let rows = Int(ceil(Double(count) / Double(columns)))
            let width = (canvas.width - layoutGap * CGFloat(columns - 1)) / CGFloat(columns)
            let height = (canvas.height - layoutGap * CGFloat(rows - 1)) / CGFloat(rows)
            return (0..<count).map { index in
                let row = index / columns
                let column = index % columns
                return rect(
                    canvas.minX + CGFloat(column) * (width + layoutGap),
                    canvas.maxY - CGFloat(row + 1) * height - CGFloat(row) * layoutGap,
                    width,
                    height
                )
            }
        }
    }

    // MARK: Agent control (used by the voice layer)

    struct AgentInfo {
        let name: String
        let provider: Provider
        let workspace: String?
    }

    func agents() -> [AgentInfo] {
        windows.map { AgentInfo(name: $0.name, provider: $0.provider, workspace: $0.workspace) }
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
    func sendTask(toName name: String, text: String) -> Bool {
        guard let controller = controller(named: name) else { return false }
        controller.sendInput(text + "\n")
        controller.lastTask = text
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
        controller(named: name)?.lastTask = nil
    }

    @discardableResult
    func closeAgent(named name: String) -> Bool {
        guard let controller = controller(named: name) else { return false }
        controller.close()
        return true
    }

    private func notifyChanged() {
        onAgentsChanged?(agents(), lastFocused)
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
    }

    /// Cascade new windows down-right within the visible screen, wrapping around,
    /// and reserve space at the bottom for the dock.
    private func nextCascadeOrigin(windowSize: NSSize) -> NSPoint {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let step: CGFloat = 34
        let leftMargin: CGFloat = 32
        let topMargin: CGFloat = 24
        // Command bar: capsule 44 + gap 10 + chip row 26 + chip gap 6 + slack.
        let dockReserve: CGFloat = 96

        let rangeX = max(1, screen.width - windowSize.width - leftMargin * 2)
        let rangeY = max(1, screen.height - windowSize.height - topMargin - dockReserve)
        let offset = CGFloat(cascadeIndex) * step

        let x = screen.minX + leftMargin + offset.truncatingRemainder(dividingBy: rangeX)
        let topLeftY = screen.maxY - topMargin - offset.truncatingRemainder(dividingBy: rangeY)
        // Convert a top-left position to the bottom-left origin NSWindow expects.
        return NSPoint(x: x, y: topLeftY - windowSize.height)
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
