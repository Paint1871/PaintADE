import AppKit
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let config = AppConfig.load()
    private lazy var windowManager = WindowManager(config: config)
    private let dock = DockController()
    private let listenIndicator = ListenIndicator()
    private var voice: VoiceCoordinator?
    private var backgroundWindow: DesktopBackgroundWindow?
    private var dictationItem: NSMenuItem?
    private var removeBackgroundItem: NSMenuItem?
    private var didCreateWorkspace = false

    private var backgroundView: DesktopBackgroundView? {
        backgroundWindow?.contentView as? DesktopBackgroundView
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        setupBackground()

        let voice = VoiceCoordinator(windowManager: windowManager, config: config)
        voice.onListeningChanged = { [weak self] listening in
            self?.updateDictationItem(listening: listening)
            if listening {
                self?.listenIndicator.show()
            } else {
                self?.listenIndicator.hide()
            }
        }
        self.voice = voice

        dock.onOpenProvider = { [weak self] provider in
            self?.windowManager.openWindow(for: provider)
        }
        windowManager.onWindowsChanged = { [weak self] openIDs in
            self?.dock.refreshIndicators(openIDs: openIDs)
        }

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

    // MARK: NSWindowDelegate

    func windowDidEnterFullScreen(_ notification: Notification) {
        // Create (or re-show) the workspace now that we are on the full-screen Space,
        // so the windows are born on the same Space as the background.
        ensureWorkspace()
    }

    private func ensureWorkspace() {
        if !didCreateWorkspace {
            didCreateWorkspace = true
            dock.show()
            windowManager.restoreOrCreateDefaults()
        } else {
            // Re-anchor against the (possibly full-screen) visibleFrame —
            // fixes the race where full-screen completes after the safety net.
            dock.positionAtBottom()
            dock.panel.orderFront(nil)
            windowManager.bringAllToFront()
        }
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
