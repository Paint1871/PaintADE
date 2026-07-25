import AppKit

/// A small floating glass pill at the top of the screen, shown while
/// push-to-talk is actively listening — the visible counterpart to the beep.
final class ListenIndicator {
    private let panel: NSPanel
    /// Bumped on every show(), so a stale deferred orderOut from a superseded
    /// hide() can never remove the pill mid-session.
    private var generation = 0

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false

        let container = Theme.makeGlass(cornerRadius: 22, tintAlpha: 0.45)
        container.frame = NSRect(x: 0, y: 0, width: 240, height: 44)
        panel.contentView = container

        let label = NSTextField(labelWithString: "🎙  Hört zu …")
        label.font = Theme.mono(13)
        label.textColor = Theme.text
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])

        panel.alphaValue = 0
    }

    func show() {
        generation += 1
        positionAtTop()
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 1
        }
    }

    func hide() {
        let gen = generation
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return } // a show() superseded this hide
            self.panel.orderOut(nil)
        })
    }

    private func positionAtTop() {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = screen.minX + (screen.width - panel.frame.width) / 2
        let y = screen.maxY - panel.frame.height - 12
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}
