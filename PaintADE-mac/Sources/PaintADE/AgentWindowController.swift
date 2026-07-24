import AppKit
import SwiftTerm

final class AgentWindowController: NSObject, LocalProcessTerminalViewDelegate, NSWindowDelegate {
    let provider: Provider
    let name: String
    private(set) var window: FloatingWindow!
    private var terminal: AgentTerminalView!
    private var titleLabel: NSTextField!
    private var isClosed = false
    var onClose: ((AgentWindowController) -> Void)?
    var onFrameChanged: ((AgentWindowController) -> Void)?

    init(provider: Provider, name: String) {
        self.provider = provider
        self.name = name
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

        // Card (dark glass floating over the desktop background)
        let card = Theme.makeGlass(cornerRadius: 14)
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)

        // Title bar (drag handle)
        let titleBar = TitleBar()
        titleBar.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(titleBar)

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.layer?.backgroundColor = provider.accent.color.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(dot)

        titleLabel = NSTextField(labelWithString: "\(name.lowercased()) · \(provider.label.lowercased())")
        titleLabel.font = Theme.mono(12)
        titleLabel.textColor = Theme.textDim
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleLabel)

        let close = NSButton(title: "×", target: self, action: #selector(closeClicked))
        close.isBordered = false
        close.font = NSFont.systemFont(ofSize: 16, weight: .medium)
        close.contentTintColor = Theme.textDim
        close.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(close)

        // Terminal (PTY-backed)
        terminal = AgentTerminalView(frame: .zero)
        terminal.font = Theme.mono(13)
        terminal.nativeBackgroundColor = Theme.well.withAlphaComponent(0.5)
        terminal.nativeForegroundColor = Theme.text
        terminal.caretColor = Theme.cursor
        terminal.processDelegate = self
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

            dot.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 14),
            dot.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),

            titleLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 9),
            titleLabel.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),

            close.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -10),
            close.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 24),
            close.heightAnchor.constraint(equalToConstant: 24),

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
        window.makeKeyAndOrderFront(nil)
        activateApp()
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        terminal.setLaunchCommand(provider.command)
        terminal.startProcess(executable: shell, currentDirectory: NSHomeDirectory())
        window.makeFirstResponder(terminal)
    }

    @objc private func closeClicked() {
        close()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        terminal.terminate()
        window.close()
        onClose?(self)
    }

    /// Write text into this agent's terminal exactly as given (no newline added).
    func sendInput(_ text: String) {
        terminal.process.send(data: ArraySlice(Array(text.utf8)))
    }

    // MARK: NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        onFrameChanged?(self)
    }

    func windowDidResize(_ notification: Notification) {
        onFrameChanged?(self)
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
