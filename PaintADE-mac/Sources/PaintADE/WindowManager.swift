import AppKit

final class WindowManager {
    private var windows: [AgentWindowController] = []
    private var nameIndex = 0
    private var cascadeIndex = 0
    private let store = SessionStore()
    let speech: SpeechFeedback
    private var saveWorkItem: DispatchWorkItem?

    init(config: AppConfig) {
        speech = SpeechFeedback(config: config)
    }

    /// Called with the set of provider ids that currently have open windows.
    var onWindowsChanged: ((Set<String>) -> Void)?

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
            guard let provider = providers.first(where: { $0.id == sw.providerID }) ?? providers.first else {
                continue
            }
            let controller = makeController(provider: provider, name: sw.name)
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
        } else {
            base = namePool[nameIndex % namePool.count]
            nameIndex += 1
        }
        let name = uniqueName(base)

        let controller = makeController(provider: provider, name: name)
        windows.append(controller)

        let size = controller.window.frame.size
        controller.show(at: nextCascadeOrigin(windowSize: size))
        cascadeIndex += 1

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

    private func makeController(provider: Provider, name: String) -> AgentWindowController {
        let controller = AgentWindowController(provider: provider, name: name)
        controller.onClose = { [weak self] c in self?.remove(c) }
        controller.onFrameChanged = { [weak self] _ in self?.scheduleSave() }
        controller.onDidBecomeKey = { [weak self] c in self?.lastFocused = c.name }
        return controller
    }

    private func remove(_ controller: AgentWindowController) {
        let name = controller.name
        windows.removeAll { $0 === controller }
        notifyChanged()
        saveNow()
        speech.speak("\(name) beendet")
    }

    func bringAllToFront() {
        for controller in windows {
            controller.window.orderFront(nil)
        }
    }

    // MARK: Agent control (used by the voice layer)

    struct AgentInfo {
        let name: String
        let provider: Provider
    }

    func agents() -> [AgentInfo] {
        windows.map { AgentInfo(name: $0.name, provider: $0.provider) }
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
    /// busy / waiting / idle plus the last output line.
    func statusInfo(name: String) -> (activity: AgentActivity, lastLine: String?)? {
        guard let controller = controller(named: name) else { return nil }
        return (controller.recorder.activity(now: Date()), controller.recorder.lastLine)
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
        let openIDs = Set(windows.map { $0.provider.id })
        onWindowsChanged?(openIDs)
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
                height: controller.window.frame.height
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
        // Dock: shelf 74 + magnification headroom 30 + float gap 8 + slack.
        let dockReserve: CGFloat = 116

        let rangeX = max(1, screen.width - windowSize.width - leftMargin * 2)
        let rangeY = max(1, screen.height - windowSize.height - topMargin - dockReserve)
        let offset = CGFloat(cascadeIndex) * step

        let x = screen.minX + leftMargin + offset.truncatingRemainder(dividingBy: rangeX)
        let topLeftY = screen.maxY - topMargin - offset.truncatingRemainder(dividingBy: rangeY)
        // Convert a top-left position to the bottom-left origin NSWindow expects.
        return NSPoint(x: x, y: topLeftY - windowSize.height)
    }
}
