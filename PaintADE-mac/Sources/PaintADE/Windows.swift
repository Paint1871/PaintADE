import AppKit

let minWindowSize = NSSize(width: 380, height: 260)
/// Overview zoom may shrink a card beyond its interactive resize minimum,
/// while retaining enough room for recognisable terminal/browser content.
let canvasMinimumWindowSize = NSSize(width: 120, height: 82)

// MARK: - Floating window (borderless, but key-capable so the terminal receives keyboard input)

final class FloatingWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Title bar that drags the window

/// Drag handle for a card. Hover state is shared with chrome controls so
/// close/orchestrator can stay quiet until the cursor arrives.
final class TitleBar: NSView {
    var onHoverChange: ((Bool) -> Void)?
    private var hovering = false {
        didSet {
            guard hovering != oldValue else { return }
            onHoverChange?(hovering)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
    }

    override func mouseExited(with event: NSEvent) {
        // Child controls (close, orchestrator) sit inside the title bar; exiting
        // into a child fires mouseExited on us. Re-check the real cursor.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            let p = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            self.hovering = self.bounds.insetBy(dx: -2, dy: -2).contains(p)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

// MARK: - Minimal close control

/// A single, right-aligned close affordance keeps the custom chrome clean and
/// out of the terminal's way. It appears as a quiet glyph until hovered.
final class WindowCloseButton: NSView {
    var onClose: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onClose?() }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { "Fenster schließen" }
    override func accessibilityPerformPress() -> Bool {
        onClose?()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let inset: CGFloat = hovering ? 2 : 5
        if hovering {
            let bg = CGPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), cornerWidth: 7, cornerHeight: 7, transform: nil)
            ctx.addPath(bg)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.12).cgColor)
            ctx.fillPath()
        }
        let rect = bounds.insetBy(dx: inset, dy: inset)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(hovering ? 0.82 : 0.38).cgColor)
        ctx.setLineWidth(1.2)
        ctx.move(to: CGPoint(x: rect.minX, y: rect.minY))
        ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        ctx.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        ctx.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        ctx.strokePath()
    }
}

// MARK: - Bottom-right resize handle

final class ResizeHandle: NSView {
    private var initialScreenPoint: NSPoint = .zero
    private var initialFrame: NSRect = .zero

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        func gripPath() -> CGMutablePath {
            let p = CGMutablePath()
            p.move(to: NSPoint(x: b.maxX - 12, y: b.minY + 4))
            p.addLine(to: NSPoint(x: b.maxX - 4, y: b.minY + 12))
            p.move(to: NSPoint(x: b.maxX - 7, y: b.minY + 4))
            p.addLine(to: NSPoint(x: b.maxX - 4, y: b.minY + 7))
            return p
        }
        ctx.setLineWidth(1.2)
        // Shadow pass first so the grip survives bright photo regions.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: -1)
        ctx.addPath(gripPath())
        ctx.setStrokeColor(Theme.gripShadow.cgColor)
        ctx.strokePath()
        ctx.restoreGState()
        ctx.addPath(gripPath())
        ctx.setStrokeColor(Theme.gripStroke.cgColor)
        ctx.strokePath()
    }

    override func mouseDown(with event: NSEvent) {
        initialScreenPoint = NSEvent.mouseLocation
        initialFrame = window?.frame ?? .zero
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - initialScreenPoint.x
        let dy = current.y - initialScreenPoint.y
        let newWidth = max(minWindowSize.width, initialFrame.width + dx)
        let newHeight = max(minWindowSize.height, initialFrame.height - dy)
        // Keep the top-left corner fixed; grow toward the bottom-right.
        let newOrigin = NSPoint(x: initialFrame.minX, y: initialFrame.maxY - newHeight)
        window.setFrame(NSRect(origin: newOrigin, size: NSSize(width: newWidth, height: newHeight)), display: true)
    }
}
