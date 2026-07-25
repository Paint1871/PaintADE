import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let config = AppConfig.load()
    private lazy var windowManager = WindowManager(config: config)
    private let dock = DockController()
    private var voice: VoiceCoordinator?
    private var backgroundWindow: DesktopBackgroundWindow?
    private var didCreateWorkspace = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        setupBackground()

        voice = VoiceCoordinator(windowManager: windowManager, config: config)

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
    }

    @objc private func toggleFullScreen(_ sender: Any?) {
        backgroundWindow?.toggleFullScreen(nil)
    }

    @objc private func toggleDictation(_ sender: Any?) {
        voice?.toggleDictation()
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
        let viewMenuItem = NSMenuItem()
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        let voiceMenu = NSMenu(title: "Voice")
        let dictationItem = NSMenuItem(
            title: "Dictation starten/stoppen",
            action: #selector(toggleDictation(_:)),
            keyEquivalent: "v"
        )
        dictationItem.keyEquivalentModifierMask = [.control, .shift, .command]
        dictationItem.target = self
        voiceMenu.addItem(dictationItem)
        let voiceMenuItem = NSMenuItem()
        voiceMenuItem.submenu = voiceMenu
        mainMenu.addItem(voiceMenuItem)

        NSApp.mainMenu = mainMenu
    }
}
