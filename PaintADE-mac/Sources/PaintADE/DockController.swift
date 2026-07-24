import AppKit

// MARK: - Dock panel

final class DockController {
    let panel: NSPanel
    private var items: [String: DockItemView] = [:]
    var onOpenProvider: ((Provider) -> Void)?

    init() {
        let itemWidth: CGFloat = 56
        let itemHeight: CGFloat = 64
        let spacing: CGFloat = 8
        let padding: CGFloat = 12
        let count = providers.count
        let width = padding * 2 + CGFloat(count) * itemWidth + CGFloat(count - 1) * spacing
        let height = padding * 2 + itemHeight

        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: width, height: height)),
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

        let pill = NSView(frame: NSRect(origin: .zero, size: NSSize(width: width, height: height)))
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 18
        pill.layer?.backgroundColor = Theme.card.withAlphaComponent(0.88).cgColor
        pill.layer?.borderColor = Theme.border.cgColor
        pill.layer?.borderWidth = 1
        panel.contentView = pill

        for (i, provider) in providers.enumerated() {
            let x = padding + CGFloat(i) * (itemWidth + spacing)
            let item = DockItemView(
                provider: provider,
                frame: NSRect(x: x, y: padding, width: itemWidth, height: itemHeight)
            )
            item.onClick = { [weak self] in self?.onOpenProvider?(provider) }
            items[provider.id] = item
            pill.addSubview(item)
        }
    }

    func show() {
        positionAtBottom()
        panel.orderFrontRegardless()
    }

    func refreshIndicators(openIDs: Set<String>) {
        for (id, item) in items {
            item.setOpen(openIDs.contains(id))
        }
    }

    private func positionAtBottom() {
        guard let screen = NSScreen.main else { return }
        let f = screen.visibleFrame
        let x = f.minX + (f.width - panel.frame.width) / 2
        let y = f.minY + 14
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

// MARK: - Dock item

final class DockItemView: NSView {
    let provider: Provider
    var onClick: (() -> Void)?

    private let iconView: NSImageView
    private let label: NSTextField
    private let indicator: NSView
    private var iconBaseFrame: NSRect = .zero
    private var tracking: NSTrackingArea?

    init(provider: Provider, frame: NSRect) {
        self.provider = provider
        self.iconView = NSImageView()
        self.label = NSTextField(labelWithString: provider.label)
        self.indicator = NSView()
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setup() {
        wantsLayer = true
        layer?.cornerRadius = 10

        // Icon: tinted SF Symbol inside a rounded, accent-tinted square.
        let iconSize: CGFloat = 38
        iconBaseFrame = NSRect(
            x: (bounds.width - iconSize) / 2,
            y: bounds.height - iconSize - 5,
            width: iconSize,
            height: iconSize
        )
        iconView.frame = iconBaseFrame
        let symbolName = provider.symbol
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: provider.label)
            ?? NSImage(systemSymbolName: "circle.fill", accessibilityDescription: provider.label)
        iconView.image = image?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        )
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        iconView.contentTintColor = provider.accent.color
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 11
        iconView.layer?.backgroundColor = provider.accent.color.withAlphaComponent(0.13).cgColor
        iconView.layer?.borderColor = provider.accent.color.withAlphaComponent(0.3).cgColor
        iconView.layer?.borderWidth = 1
        addSubview(iconView)

        // Label
        label.font = Theme.mono(9.5)
        label.textColor = Theme.textDim
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 13, width: bounds.width, height: 12)
        addSubview(label)

        // Open indicator dot
        indicator.wantsLayer = true
        indicator.layer?.cornerRadius = 1.5
        indicator.layer?.backgroundColor = provider.accent.color.cgColor
        indicator.frame = NSRect(x: (bounds.width - 3) / 2, y: 5, width: 3, height: 3)
        indicator.isHidden = true
        addSubview(indicator)

        updateTrackingAreas()
    }

    func setOpen(_ open: Bool) {
        indicator.isHidden = !open
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        label.textColor = Theme.text
        let scale: CGFloat = 1.12
        let w = iconBaseFrame.width * scale
        let h = iconBaseFrame.height * scale
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.1
            iconView.animator().frame = NSRect(
                x: iconBaseFrame.midX - w / 2,
                y: iconBaseFrame.midY - h / 2,
                width: w,
                height: h
            )
        }
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
        label.textColor = Theme.textDim
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.1
            iconView.animator().frame = iconBaseFrame
        }
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}
