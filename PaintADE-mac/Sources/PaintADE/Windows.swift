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

// MARK: - Traffic-light control cluster (hand-drawn; borderless windows have no system lights)

final class TrafficLights: NSView {
    var onClose: (() -> Void)?
    var onZoom: (() -> Void)?

    private var hovering = false
    private var isActive = true
    private let centers: [CGFloat] = [12, 28, 44] // x-centers in the 34pt title bar

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { false }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 56, height: 34))
        updateTrackingAreas()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setActive(_ active: Bool) {
        isActive = active
        needsDisplay = true
    }

    override func updateTrackingAreas() {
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
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        switch centers.min(by: { abs($0 - x) < abs($1 - x) }) {
        case 12: onClose?()
        case 44: onZoom?()
        default: break // minimize is decorative
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let colors = [Theme.trafficClose, Theme.trafficMinimize, Theme.trafficZoom]
        for (i, center) in centers.enumerated() {
            let circle = CGRect(x: center - 6, y: 17 - 6, width: 12, height: 12)
            let path = CGPath(ellipseIn: circle, transform: nil)

            // Fill: accent color when the window is key, flat dark otherwise.
            ctx.addPath(path)
            ctx.setFillColor((isActive ? colors[i] : Theme.trafficInactive).cgColor)
            ctx.fillPath()

            // 1pt outer ring.
            ctx.addPath(path)
            ctx.setStrokeColor(Theme.trafficRing.cgColor)
            ctx.setLineWidth(1)
            ctx.strokePath()

            // Inner top highlight arc (the specular cue).
            let highlight = CGMutablePath()
            highlight.addArc(
                center: CGPoint(x: center, y: 17),
                radius: 4.5,
                startAngle: .pi * 1.15,
                endAngle: .pi * 1.85,
                clockwise: false
            )
            ctx.addPath(highlight)
            ctx.setStrokeColor(Theme.trafficHighlight.cgColor)
            ctx.setLineWidth(1)
            ctx.strokePath()

            // Glyphs appear on cluster hover — classic Mac behavior.
            if hovering && isActive {
                ctx.setStrokeColor(Theme.trafficGlyph.cgColor)
                ctx.setLineWidth(1)
                let c = CGPoint(x: center, y: 17)
                switch i {
                case 0: // ×
                    ctx.move(to: CGPoint(x: c.x - 2.5, y: c.y - 2.5))
                    ctx.addLine(to: CGPoint(x: c.x + 2.5, y: c.y + 2.5))
                    ctx.move(to: CGPoint(x: c.x - 2.5, y: c.y + 2.5))
                    ctx.addLine(to: CGPoint(x: c.x + 2.5, y: c.y - 2.5))
                case 1: // −
                    ctx.move(to: CGPoint(x: c.x - 2.5, y: c.y))
                    ctx.addLine(to: CGPoint(x: c.x + 2.5, y: c.y))
                default: // +
                    ctx.move(to: CGPoint(x: c.x - 2.5, y: c.y))
                    ctx.addLine(to: CGPoint(x: c.x + 2.5, y: c.y))
                    ctx.move(to: CGPoint(x: c.x, y: c.y - 2.5))
                    ctx.addLine(to: CGPoint(x: c.x, y: c.y + 2.5))
                }
                ctx.strokePath()
            }
        }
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
