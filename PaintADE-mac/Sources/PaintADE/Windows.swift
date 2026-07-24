import AppKit

let minWindowSize = NSSize(width: 380, height: 260)

// MARK: - Floating window (borderless, but key-capable so the terminal receives keyboard input)

final class FloatingWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Title bar that drags the window

final class TitleBar: NSView {
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

// MARK: - Bottom-right resize handle

final class ResizeHandle: NSView {
    private var initialScreenPoint: NSPoint = .zero
    private var initialFrame: NSRect = .zero

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        ctx.setStrokeColor(Theme.textDim.withAlphaComponent(0.55).cgColor)
        ctx.setLineWidth(1.2)
        ctx.move(to: NSPoint(x: b.maxX - 12, y: b.minY + 4))
        ctx.addLine(to: NSPoint(x: b.maxX - 4, y: b.minY + 12))
        ctx.move(to: NSPoint(x: b.maxX - 7, y: b.minY + 4))
        ctx.addLine(to: NSPoint(x: b.maxX - 4, y: b.minY + 7))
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
