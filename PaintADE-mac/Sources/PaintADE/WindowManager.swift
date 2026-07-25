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
            controller.show(frame: NSRect(x: sw.x, y: sw.y, width: sw.width, height: sw.height))
        }
        nameIndex = windows.count
        cascadeIndex = windows.count
        notifyChanged()
    }

    @discardableResult
    func openWindow(for provider: Provider, requestedName: String? = nil) -> String {
        let name: String
        if let requestedName, !requestedName.trimmingCharacters(in: .whitespaces).isEmpty {
            name = requestedName
        } else {
            name = namePool[nameIndex % namePool.count]
            nameIndex += 1
        }

        let controller = makeController(provider: provider, name: name)
        windows.append(controller)

        let size = controller.window.frame.size
        controller.show(at: nextCascadeOrigin(windowSize: size))
        cascadeIndex += 1

        notifyChanged()
        saveNow()
        speech.speak("\(name) gestartet")
        return name
    }

    private func makeController(provider: Provider, name: String) -> AgentWindowController {
        let controller = AgentWindowController(provider: provider, name: name)
        controller.onClose = { [weak self] c in self?.remove(c) }
        controller.onFrameChanged = { [weak self] _ in self?.scheduleSave() }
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
        let needle = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return nil }
        return windows.first { $0.name.lowercased() == needle }
    }

    @discardableResult
    func focus(name: String) -> Bool {
        guard let controller = controller(named: name) else { return false }
        controller.window.makeKeyAndOrderFront(nil)
        activateApp()
        return true
    }

    @discardableResult
    func sendTask(toName name: String, text: String) -> Bool {
        guard let controller = controller(named: name) else { return false }
        controller.sendInput(text + "\n")
        return true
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
        let dockReserve: CGFloat = 104

        let rangeX = max(1, screen.width - windowSize.width - leftMargin * 2)
        let rangeY = max(1, screen.height - windowSize.height - topMargin - dockReserve)
        let offset = CGFloat(cascadeIndex) * step

        let x = screen.minX + leftMargin + offset.truncatingRemainder(dividingBy: rangeX)
        let topLeftY = screen.maxY - topMargin - offset.truncatingRemainder(dividingBy: rangeY)
        // Convert a top-left position to the bottom-left origin NSWindow expects.
        return NSPoint(x: x, y: topLeftY - windowSize.height)
    }
}
