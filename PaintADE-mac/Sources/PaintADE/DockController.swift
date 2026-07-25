import AppKit

// MARK: - Dock panel

/// A Tahoe-style floating dock: one glass capsule, icons float directly on the
/// shelf (no tiles), true cosine-falloff magnification driven by the cursor,
/// hover tooltip labels, and accent running-indicator dots.
///
/// Subclasses NSObject so the tracking-area owner implements the real
/// NSResponder selectors (mouseMoved:/mouseExited:) — a plain Swift class
/// would register mouseMovedWith: and never receive the events.
final class DockController: NSObject {
    let panel: NSPanel
    var onOpenProvider: ((Provider) -> Void)?

    private let container: NSView
    private let pill: NSView
    private var itemViews: [DockItemView] = []
    private var dots: [String: NSView] = [:]
    private var scales: [CGFloat] = []
    private let tooltip = DockTooltip()
    private var tooltipTimer: DispatchWorkItem?
    private var tooltipIndex: Int?

    // Geometry — shelf = capsule; headroom + horizontal bulge margins let
    // magnified icons overhang without ever clipping at the window frame or
    // inside the glass content view (icons are siblings of the shelf, not
    // children of it).
    private static let tile: CGFloat = 52
    private static let gap: CGFloat = 2
    private static let padH: CGFloat = 8
    private static let padBottom: CGFloat = 14 // dot zone
    private static let shelfHeight: CGFloat = 74   // 8 top + 52 tile + 14 bottom
    private static let headroom: CGFloat = 30      // vertical overhang at peak
    private static let bulgeMargin: CGFloat = 70   // horizontal overhang at peak
    private static let influenceR: CGFloat = 114   // 2.2 × tile
    private static let peakScale: CGFloat = 1.62

    override init() {
        let count = providers.count
        let restWidth = Self.padH * 2 + CGFloat(count) * Self.tile + CGFloat(count - 1) * Self.gap
        let panelWidth = restWidth + Self.bulgeMargin * 2
        let panelHeight = Self.shelfHeight + Self.headroom

        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: panelWidth, height: panelHeight)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.fullScreenAuxiliary]
        // Windows ignore mouse-moved events by default — without this gate,
        // tracking areas never deliver them and magnification stays dead.
        panel.acceptsMouseMovedEvents = true

        container = NSView(frame: NSRect(origin: .zero, size: NSSize(width: panelWidth, height: panelHeight)))
        panel.contentView = container

        // The glass shelf sits centered at the bottom; icons are added to the
        // CONTAINER (siblings above the glass), so they can overhang the
        // capsule freely on every macOS version.
        pill = Theme.makeGlass(cornerRadius: Self.shelfHeight / 2, tintAlpha: Theme.glassAlphaDock, clipsToBounds: false)
        pill.frame = NSRect(x: Self.bulgeMargin, y: 0, width: restWidth, height: Self.shelfHeight)
        container.addSubview(pill)

        super.init()

        scales = Array(repeating: 1, count: count)
        for provider in providers {
            let item = DockItemView(provider: provider)
            item.onClick = { [weak self] in self?.onOpenProvider?(provider) }
            itemViews.append(item)
            container.addSubview(item)

            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 2
            dot.layer?.backgroundColor = provider.accent.color.cgColor
            dot.layer?.shadowColor = NSColor.black.withAlphaComponent(0.5).cgColor
            dot.layer?.shadowOpacity = 1
            dot.layer?.shadowRadius = 3
            dot.layer?.shadowOffset = NSSize(width: 0, height: -1)
            dot.frame = NSRect(x: 0, y: 4, width: 4, height: 4)
            dot.alphaValue = 0
            container.addSubview(dot)
            dots[provider.id] = dot
        }

        relayout()
        installTracking()
    }

    func show() {
        positionAtBottom()
        panel.orderFrontRegardless()
    }

    func refreshIndicators(openIDs: Set<String>) {
        for (id, dot) in dots {
            let open = openIDs.contains(id)
            let target: CGFloat = open ? 1 : 0
            guard dot.alphaValue != target else { continue }
            Theme.animate(duration: 0.2) {
                dot.animator().alphaValue = target
            }
        }
    }

    func positionAtBottom() {
        guard let screen = NSScreen.main else { return }
        let f = screen.visibleFrame
        let x = f.minX + (f.width - panel.frame.width) / 2
        let y = f.minY + 8
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    // MARK: Magnification

    private func installTracking() {
        let area = NSTrackingArea(
            rect: container.bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        container.addTrackingArea(area)
    }

    @objc(mouseMoved:)
    func mouseMoved(with event: NSEvent) {
        let p = pill.convert(event.locationInWindow, from: nil)
        var changed = false
        for (i, _) in itemViews.enumerated() {
            let restMidX = Self.padH + CGFloat(i) * (Self.tile + Self.gap) + Self.tile / 2
            let d = abs(restMidX - p.x)
            let t = min(d / Self.influenceR, 1)
            let f = (1 + cos(.pi * t)) / 2
            let target = 1 + (Self.peakScale - 1) * f
            if abs(scales[i] - target) > 0.001 {
                scales[i] = target
                changed = true
            }
        }
        if p.y < 0 || p.y > Self.shelfHeight {
            // Pointer above/below the shelf line — fall off vertically too.
            for i in scales.indices where scales[i] != 1 {
                scales[i] = max(1, scales[i] - 0.2)
                changed = true
            }
        }
        if changed { relayout() }
        updateTooltipHover(pillPoint: p)
    }

    @objc(mouseExited:)
    func mouseExited(with event: NSEvent) {
        hideTooltip()
        guard scales.contains(where: { $0 != 1 }) else { return }
        for i in scales.indices { scales[i] = 1 }
        relayout(animationDuration: 0.18)
    }

    /// Bottom-aligned layout: width grows with the cosine scale, each icon
    /// stays centered on its rest position and lifts slightly off the shelf.
    /// Driven straight from mouse events (no per-event animation — the
    /// falloff IS the easing); the collapse uses one short animation.
    private func relayout(animationDuration: TimeInterval = 0) {
        let apply = { [self] in
            var x = Self.bulgeMargin + Self.padH
            for (i, item) in itemViews.enumerated() {
                let s = scales[i]
                let w = Self.tile * s
                let h = Self.tile * s
                let lift = (s - 1) * 4
                let frame = NSRect(x: x, y: Self.padBottom + lift, width: w, height: h)
                if animationDuration > 0 {
                    item.animator().frame = frame
                } else {
                    item.frame = frame
                }
                item.applyScale(s)
                item.setLifted(s > 1.01)

                if let dot = dots[item.provider.id] {
                    let dotFrame = NSRect(x: x + w / 2 - 2, y: 4, width: 4, height: 4)
                    if animationDuration > 0 {
                        dot.animator().frame = dotFrame
                    } else {
                        dot.frame = dotFrame
                    }
                }
                x += w + Self.gap
            }
        }
        if animationDuration > 0 {
            Theme.animate(
                duration: animationDuration,
                timingFunction: CAMediaTimingFunction(name: .easeOut),
                changes: apply
            )
        } else {
            apply()
        }
    }

    // MARK: Tooltip

    private func updateTooltipHover(pillPoint: NSPoint) {
        var index: Int?
        for (i, item) in itemViews.enumerated() {
            // Item frames live in container space (pill is offset by the
            // bulge margin), so translate the pill-space cursor to match.
            let shifted = NSPoint(x: pillPoint.x + pill.frame.minX, y: pillPoint.y)
            if item.frame.contains(shifted) {
                index = i
                break
            }
        }
        guard index != tooltipIndex else { return }
        hideTooltip()
        tooltipIndex = index
        guard let index else { return }
        let timer = DispatchWorkItem { [weak self] in
            self?.showTooltip(for: index)
        }
        tooltipTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: timer)
    }

    private func showTooltip(for index: Int) {
        guard index < itemViews.count else { return }
        let item = itemViews[index]
        // Tile top center (container space) → screen coordinates.
        let inContainer = NSPoint(x: item.frame.midX, y: item.frame.maxY)
        let inWindow = container.convert(inContainer, to: nil)
        let screenPoint = NSPoint(
            x: panel.frame.minX + inWindow.x,
            y: panel.frame.minY + inWindow.y
        )
        tooltip.show(text: item.provider.label, above: screenPoint)
    }

    private func hideTooltip() {
        tooltipTimer?.cancel()
        tooltipTimer = nil
        tooltipIndex = nil
        tooltip.hide()
    }
}

// MARK: - Dock item

final class DockItemView: NSView {
    let provider: Provider
    var onClick: (() -> Void)?
    let iconView: NSImageView
    private let baseImage: NSImage
    private var lastScale: CGFloat = 1

    init(provider: Provider) {
        self.provider = provider
        self.iconView = NSImageView()
        self.baseImage = NSImage(systemSymbolName: provider.symbol, accessibilityDescription: provider.label)
            ?? NSImage(systemSymbolName: "circle.fill", accessibilityDescription: provider.label)!
        super.init(frame: .zero)
        wantsLayer = true

        // Symbols render at their true point size (sharp vector rendering),
        // never raster-upscaled: magnification re-renders at 23pt × scale.
        iconView.image = baseImage.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 23, weight: .medium)
        )
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        iconView.contentTintColor = provider.accent.color
        iconView.wantsLayer = true
        iconView.layer?.shadowColor = NSColor.black.withAlphaComponent(0.2).cgColor
        iconView.layer?.shadowOpacity = 0
        iconView.layer?.shadowRadius = 6
        iconView.layer?.shadowOffset = NSSize(width: 0, height: -2)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalTo: widthAnchor),
            iconView.heightAnchor.constraint(equalTo: heightAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Re-render the symbol at the magnified point size (optically correct —
    /// SF Symbols are vectors), throttled so mouseMoved events don't thrash.
    func applyScale(_ s: CGFloat) {
        guard abs(s - lastScale) > 0.05 else { return }
        lastScale = s
        iconView.image = baseImage.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 23 * s, weight: .medium)
        )
    }

    func setLifted(_ lifted: Bool) {
        guard (iconView.layer?.shadowOpacity ?? 0) != (lifted ? 1 : 0) else { return }
        iconView.layer?.shadowOpacity = lifted ? 1 : 0
    }

    override func mouseDown(with event: NSEvent) {
        // Tactile click pulse (scale fights the magnification relayout, so
        // pulse alpha instead).
        Theme.animate(duration: 0.08, changes: { [weak self] in
            self?.iconView.animator().alphaValue = 0.7
        }, completion: { [weak self] in
            Theme.animate(duration: 0.10, changes: {
                self?.iconView.animator().alphaValue = 1
            })
        })
        onClick?()
    }
}

// MARK: - Hover tooltip label

final class DockTooltip {
    private let panel: NSPanel
    private let label: NSTextField

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 80, height: 26),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient]

        let glass = Theme.makeGlass(cornerRadius: 13, tintAlpha: 0.55)
        glass.frame = NSRect(x: 0, y: 0, width: 80, height: 26)
        panel.contentView = glass

        label = NSTextField(labelWithString: "")
        label.font = Theme.mono(12)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: glass.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: glass.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: glass.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: glass.trailingAnchor, constant: -10),
        ])
    }

    func show(text: String, above point: NSPoint) {
        label.stringValue = text
        let width = max(48, label.intrinsicContentSize.width + 24)
        panel.setContentSize(NSSize(width: width, height: 26))
        if let glass = panel.contentView {
            glass.frame = NSRect(x: 0, y: 0, width: width, height: 26)
        }
        panel.setFrameOrigin(NSPoint(x: point.x - width / 2, y: point.y + 8))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        Theme.animate(duration: 0.10, changes: { [weak self] in
            self?.panel.animator().alphaValue = 1
        })
    }

    func hide() {
        panel.orderOut(nil)
        panel.alphaValue = 0
    }
}
