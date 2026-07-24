import AppKit

// MARK: - Background window (full-screen primary; the agent windows float above it)

final class DesktopBackgroundWindow: NSWindow {}

// MARK: - Ambient background rendering (base + soft glows + faint grid)

final class DesktopBackgroundView: NSView {
    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds

        // Base fill
        ctx.setFillColor(Theme.bg.cgColor)
        ctx.fill(rect)

        // Soft ambient glows (top-left mint, bottom-right cyan), matching the design language.
        let span = max(rect.width, rect.height)
        drawGlow(
            ctx,
            center: CGPoint(x: rect.width * 0.12, y: rect.height * 1.04),
            radius: span * 0.62,
            color: Accent.mint.color
        )
        drawGlow(
            ctx,
            center: CGPoint(x: rect.width * 0.88, y: -rect.height * 0.04),
            radius: span * 0.58,
            color: Accent.cyan.color
        )

        drawGrid(ctx, rect: rect)
    }

    private func drawGlow(_ ctx: CGContext, center: CGPoint, radius: CGFloat, color: NSColor) {
        let colors = [
            color.withAlphaComponent(0.07).cgColor,
            color.withAlphaComponent(0).cgColor,
        ] as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0, 1]
        ) else { return }
        ctx.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: radius,
            options: []
        )
    }

    private func drawGrid(_ ctx: CGContext, rect: NSRect) {
        let spacing: CGFloat = 44
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.022).cgColor)
        ctx.setLineWidth(1)

        var x: CGFloat = 0
        while x <= rect.width {
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: rect.height))
            x += spacing
        }
        var y: CGFloat = 0
        while y <= rect.height {
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: rect.width, y: y))
            y += spacing
        }
        ctx.strokePath()
    }
}
