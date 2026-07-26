import AppKit
import SwiftTerm

final class AgentWindowController: NSObject, LocalProcessTerminalViewDelegate, NSWindowDelegate {
    let provider: Provider
    let name: String
    /// The folder this window's shell runs in (nil = home). Persisted per
    /// window — the restore source of truth, independent of project switches.
    let workspace: String?
    private(set) var window: FloatingWindow!
    private var terminal: AgentTerminalView!
    private var titleLabel: NSTextField!
    private var trafficLights: TrafficLights!
    private var isClosed = false
    /// Frame before the last zoom — the green traffic light swaps back to it.
    private var preZoomFrame: NSRect?
    var onClose: ((AgentWindowController) -> Void)?
    var onFrameChanged: ((AgentWindowController) -> Void)?
    var onDidBecomeKey: ((AgentWindowController) -> Void)?

    /// Rolling tail of this agent's terminal output (status answers).
    let recorder = TerminalRecorder()
    /// The last task handed to this agent by voice — reported with status.
    var lastTask: String?

    init(provider: Provider, name: String, workspace: String? = nil) {
        self.provider = provider
        self.name = name
        self.workspace = workspace
        super.init()
        build()
    }

    private func build() {
        window = FloatingWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 700, height: 440)),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.delegate = self

        let contentView = window.contentView!

        // Card (liquid glass floating over the desktop background)
        let card = Theme.makeGlass(cornerRadius: 18, tintAlpha: Theme.glassAlphaCard)
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)

        // Title bar (drag handle)
        let titleBar = TitleBar()
        titleBar.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(titleBar)

        // Traffic-light control cluster (hand-drawn; borderless windows have none)
        trafficLights = TrafficLights()
        trafficLights.translatesAutoresizingMaskIntoConstraints = false
        trafficLights.onClose = { [weak self] in self?.close() }
        trafficLights.onZoom = { [weak self] in self?.toggleZoom() }
        titleBar.addSubview(trafficLights)

        // Provider identity lives in the title text color now (crisper than a
        // small dot over photo glass).
        titleLabel = NSTextField(labelWithString: "\(name.lowercased()) · \(provider.label.lowercased())")
        titleLabel.font = Theme.mono(12)
        titleLabel.textColor = provider.accent.color.withAlphaComponent(0.85)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleLabel)

        // Terminal scrim: plain dark fill BETWEEN the glass and the terminal —
        // combined with well@0.85 it keeps text contrast stable over any photo
        // region (no per-pixel shimmer while scrolling).
        let scrim = NSView()
        scrim.wantsLayer = true
        scrim.layer?.backgroundColor = Theme.bg.withAlphaComponent(0.6).cgColor
        scrim.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(scrim)

        // Terminal (PTY-backed)
        terminal = AgentTerminalView(frame: .zero)
        terminal.font = Theme.mono(13)
        terminal.nativeBackgroundColor = Theme.well.withAlphaComponent(0.85)
        terminal.nativeForegroundColor = Theme.text
        terminal.caretColor = Theme.cursor
        terminal.processDelegate = self
        terminal.onOutput = { [weak self] slice in self?.recorder.append(slice) }
        terminal.onLaunchSent = { [weak self] in
            guard let self else { return }
            self.isReadyForInput = true
            guard !self.pendingInputs.isEmpty else { return }
            // Give the CLI a moment to boot before flushing queued input.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.flushPendingInputs()
            }
        }
        terminal.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(terminal)

        // Resize handle (bottom-right corner)
        let resizeHandle = ResizeHandle()
        resizeHandle.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(resizeHandle)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.topAnchor),
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            titleBar.topAnchor.constraint(equalTo: card.topAnchor),
            titleBar.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            titleBar.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            titleBar.heightAnchor.constraint(equalToConstant: 34),

            trafficLights.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 10),
            trafficLights.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            trafficLights.widthAnchor.constraint(equalToConstant: 56),
            trafficLights.heightAnchor.constraint(equalToConstant: 34),

            titleLabel.leadingAnchor.constraint(equalTo: trafficLights.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: titleBar.trailingAnchor, constant: -12),

            scrim.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            scrim.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scrim.bottomAnchor.constraint(equalTo: card.bottomAnchor),

            terminal.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            terminal.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            terminal.bottomAnchor.constraint(equalTo: card.bottomAnchor),

            resizeHandle.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            resizeHandle.widthAnchor.constraint(equalToConstant: 18),
            resizeHandle.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    func show(at origin: NSPoint) {
        window.setFrameOrigin(origin)
        launch()
    }

    func show(frame: NSRect) {
        window.setFrame(frame, display: true)
        launch()
    }

    private func launch() {
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        activateApp()
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        // Project cwd — a missing/trashed folder falls back to home, never
        // refuses the window.
        var directory = NSHomeDirectory()
        if let workspace {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: workspace, isDirectory: &isDir), isDir.boolValue {
                directory = workspace
            } else {
                NSLog("[Window] workspace missing, falling back to home: \(workspace)")
            }
        }
        terminal.setLaunchCommand(provider.command)
        terminal.startProcess(executable: shell, currentDirectory: directory)
        window.makeFirstResponder(terminal)
        // Gentle fade-in (Reduce Motion: appear instantly).
        Theme.animate(
            duration: 0.35,
            timingFunction: CAMediaTimingFunction(name: .easeOut),
            changes: { [weak self] in self?.window.animator().alphaValue = 1 }
        )
    }

    /// True while toggleZoom moves the window — so the delegate does not
    /// discard the zoom-restore frame for a programmatic change.
    private var isProgrammaticFrameChange = false

    private func setFrameProgrammatically(_ frame: NSRect) {
        isProgrammaticFrameChange = true
        window.setFrame(frame, display: true)
        isProgrammaticFrameChange = false
    }

    /// Green traffic light: swap between the current frame and a large
    /// centered frame (borderless windows have no native zoom). Manual
    /// moves/resizes while zoomed discard the restore frame (the user's
    /// placement wins).
    private func toggleZoom() {
        guard let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        if let restore = preZoomFrame {
            preZoomFrame = nil
            setFrameProgrammatically(restore)
        } else {
            preZoomFrame = window.frame
            let w = max(minWindowSize.width, screen.width * 0.72)
            let h = max(minWindowSize.height, screen.height * 0.78)
            setFrameProgrammatically(NSRect(
                x: screen.minX + (screen.width - w) / 2,
                y: screen.minY + (screen.height - h) / 2,
                width: w,
                height: h
            ))
        }
        onFrameChanged?(self)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        terminal.terminate()
        window.close()
        onClose?(self)
    }

    /// Write text into this agent's terminal exactly as given (no newline added).
    /// If the provider CLI has not been launched yet, the input is queued and
    /// flushed once the launch command has been sent — this keeps an early
    /// voice task from being interpreted by the raw login shell.
    private var isReadyForInput = false
    private var pendingInputs: [String] = []

    func sendInput(_ text: String) {
        // FIFO: while a pre-launch backlog is awaiting its deferred flush,
        // new input queues behind it instead of cutting ahead.
        guard isReadyForInput, pendingInputs.isEmpty else {
            pendingInputs.append(text)
            return
        }
        terminal.process.send(data: ArraySlice(Array(text.utf8)))
    }

    private func flushPendingInputs() {
        let queued = pendingInputs
        pendingInputs = []
        for text in queued {
            terminal.process.send(data: ArraySlice(Array(text.utf8)))
        }
    }

    // MARK: NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        if !isProgrammaticFrameChange { preZoomFrame = nil }
        onFrameChanged?(self)
    }

    func windowDidResize(_ notification: Notification) {
        if !isProgrammaticFrameChange { preZoomFrame = nil }
        onFrameChanged?(self)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        trafficLights?.setActive(true)
        onDidBecomeKey?(self)
    }

    func windowDidResignKey(_ notification: Notification) {
        trafficLights?.setActive(false)
    }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        titleLabel.stringValue = "\(name.lowercased()) · \(title)"
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        close()
    }
}
