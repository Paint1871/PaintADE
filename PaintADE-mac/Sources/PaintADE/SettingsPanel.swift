import AppKit

/// Top-down document view so scroll position (0,0) is the top of the settings list.
private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Selectable settings row. Selected state uses a soft fill + check so the
/// panel reads as a real preference surface, not a bare text list.
private final class SettingsRow: NSButton {
    var onPick: (() -> Void)?
    private var tracking: NSTrackingArea?
    private let isSelected: Bool

    init(isSelected: Bool) {
        self.isSelected = isSelected
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = isSelected
            ? Theme.cursor.withAlphaComponent(0.12).cgColor
            : NSColor.clear.cgColor
        contentTintColor = .clear
        target = self
        action = #selector(handlePick)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func handlePick() { onPick?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if !isSelected {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        }
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = isSelected
            ? Theme.cursor.withAlphaComponent(0.12).cgColor
            : NSColor.clear.cgColor
    }
}

/// Floating settings surface. Dense glass, grouped sections, short labels —
/// readable over wallpaper and quieter than the old gear menu.
final class SettingsPanel {
    private let panel: NSPanel
    private let glass: GlassSurface
    private var isPresented = false
    private var wantsPresentation = false
    private var outsideClickMonitor: Any?
    private var workspaceFrameResolver = WorkspaceFrameResolver()

    var confirmationModeProvider: (() -> String)?
    var onSelectConfirmationMode: ((String) -> Void)?
    var agentPermissionModeProvider: (() -> AgentPermissionMode)?
    var onSelectAgentPermissionMode: ((AgentPermissionMode) -> Void)?
    var backgroundScrimProvider: (() -> Double)?
    var onSelectBackgroundScrim: ((Double) -> Void)?
    var autoArrangeModeProvider: (() -> AutoArrangeMode)?
    var onSelectAutoArrangeMode: ((AutoArrangeMode) -> Void)?
    var onOpenActivityOverview: (() -> Void)?
    var onOpenRunOverview: (() -> Void)?
    /// When false, the heavy Run-Übersicht link is hidden (board is product path).
    var heavyRunsEnabledProvider: (() -> Bool)?
    var screenProvider: (() -> NSScreen?)?

    private static let width: CGFloat = 360
    private static let maxHeight: CGFloat = 520
    private static let pad: CGFloat = 14
    /// Symmetric inset inside each grouped card (top/bottom matched).
    private static let cardInset: CGFloat = 12

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.isMovableByWindowBackground = false
        panel.isFloatingPanel = true

        // Settings must be more opaque than agent cards — wallpaper wash kills readability.
        glass = Theme.makeGlass(cornerRadius: 14, tintAlpha: max(Theme.glassAlphaPopup, 0.52))
        panel.contentView = glass
    }

    deinit {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
    }

    var isVisible: Bool { isPresented }

    func toggle() {
        if isPresented || wantsPresentation { hide() } else { show() }
    }

    func show() {
        wantsPresentation = true
        guard rebuild() else { return }
        presentAnchored()
    }

    func hide() {
        guard isPresented || wantsPresentation else { return }
        wantsPresentation = false
        guard isPresented else { return }
        isPresented = false
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        panel.orderOut(nil)
        panel.alphaValue = 0
    }

    func refreshIfVisible() {
        guard isPresented else { return }
        _ = rebuild()
    }

    func reanchorWorkspace() {
        guard wantsPresentation, rebuild() else { return }
        if !isPresented { presentAnchored() }
    }

    private func presentAnchored() {
        isPresented = true
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        Theme.animate(duration: 0.14, timingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in
            self?.panel.animator().alphaValue = 1
        }
        DispatchQueue.main.async { [weak self] in
            self?.installDismissMonitor()
        }
    }

    @discardableResult
    private func rebuild() -> Bool {
        glass.clearContent()

        let innerW = Self.width - Self.pad * 2
        let headerH: CGFloat = 24
        let headerBottomGap: CGFloat = 12
        let chromeH = Self.pad + headerH + headerBottomGap + Self.pad

        // Fixed header outside the scroll region so the title stays put.
        let header = makeHeader(width: innerW)
        header.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(header)

        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 14
        column.translatesAutoresizingMaskIntoConstraints = false

        column.addArrangedSubview(sectionCard(
            title: "Sicherheit",
            width: innerW,
            rows: {
                let current = confirmationModeProvider?() ?? "dangerous"
                return [
                    ("Standard", "Nur Risiken bestätigen", current == "dangerous", false, { [weak self] in
                        self?.onSelectConfirmationMode?("dangerous"); self?.refreshIfVisible()
                    }),
                    ("Strikt", "Alles bestätigen", current == "always", false, { [weak self] in
                        self?.onSelectConfirmationMode?("always"); self?.refreshIfVisible()
                    }),
                    ("YOLO", "Alles automatisch", current == "yolo", true, { [weak self] in
                        self?.onSelectConfirmationMode?("yolo"); self?.refreshIfVisible()
                    }),
                ]
            }()
        ))

        column.addArrangedSubview(sectionCard(
            title: "Agenten-Rechte",
            subtitle: "nur neue Fenster",
            width: innerW,
            rows: {
                let current = agentPermissionModeProvider?() ?? .defaultMode
                return AgentPermissionMode.allCases.map { mode in
                    let (title, detail): (String, String) = {
                        switch mode {
                        case .normal: return ("Normal", "CLI fragt selbst")
                        case .automatic: return ("Auto", "Soweit unterstützt")
                        case .yolo: return ("YOLO", "Bestätigungen überspringen")
                        }
                    }()
                    return (title, detail, current == mode, mode == .yolo, { [weak self] in
                        self?.onSelectAgentPermissionMode?(mode); self?.refreshIfVisible()
                    })
                }
            }()
        ))

        column.addArrangedSubview(sectionCard(
            title: "Arbeitsfläche",
            width: innerW,
            rows: {
                let current = backgroundScrimProvider?() ?? 0.14
                return [
                    (0.08, "Hell"),
                    (0.14, "Ausgewogen"),
                    (0.24, "Gedämpft"),
                    (0.34, "Dunkel"),
                ].map { value, title in
                    (title, "", abs(current - value) < 0.035, false, { [weak self] in
                        self?.onSelectBackgroundScrim?(value); self?.refreshIfVisible()
                    })
                }
            }()
        ))

        column.addArrangedSubview(sectionCard(
            title: "Karten-Anordnung",
            width: innerW,
            rows: {
                let current = autoArrangeModeProvider?() ?? .defaultMode
                return AutoArrangeMode.allCases.map { mode in
                    let detail: String = {
                        switch mode {
                        case .manual: return "Positionen behalten"
                        case .newCards: return "Nur neue platzieren"
                        case .automatic: return "Bei Open/Close"
                        }
                    }()
                    return (mode.title, detail, current == mode, false, { [weak self] in
                        self?.onSelectAutoArrangeMode?(mode); self?.refreshIfVisible()
                    })
                }
            }()
        ))

        column.addArrangedSubview(linksCard(width: innerW))

        for view in column.arrangedSubviews {
            view.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }

        // Measure the column at the panel width before owning it with a scroll view.
        column.setFrameSize(NSSize(width: innerW, height: 10_000))
        column.layoutSubtreeIfNeeded()
        let contentHeight = max(1, column.fittingSize.height)

        let resolvedScreen = workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame)
        let fallbackScreen = NSScreen.main?.visibleFrame
        guard let screen = resolvedScreen ?? fallbackScreen else { return false }

        let maxPanel = min(Self.maxHeight, screen.height - 80)
        let idealPanel = chromeH + contentHeight
        let targetHeight = min(maxPanel, max(220, idealPanel))
        let scrollHeight = max(80, targetHeight - chromeH)
        let needsScroll = contentHeight > scrollHeight + 1

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.backgroundColor = .clear
        scroll.hasVerticalScroller = needsScroll
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // Let trackpad / mouse-wheel scroll even when the scroller is hidden.
        scroll.allowsMagnification = false
        glass.addSubview(scroll)

        // Document host sized explicitly so NSScrollView can scroll the overflow.
        // Frame-based document sizing is more reliable than Auto Layout here —
        // NSScrollView only scrolls when documentView.bounds > clipView.bounds.
        let document = FlippedDocumentView(frame: NSRect(x: 0, y: 0, width: innerW, height: contentHeight))
        column.translatesAutoresizingMaskIntoConstraints = true
        column.frame = NSRect(x: 0, y: 0, width: innerW, height: contentHeight)
        column.autoresizingMask = [.width]
        document.addSubview(column)
        scroll.documentView = document

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: glass.topAnchor, constant: Self.pad),
            header.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: Self.pad),
            header.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -Self.pad),
            header.heightAnchor.constraint(equalToConstant: headerH),

            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: headerBottomGap),
            scroll.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: Self.pad),
            scroll.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -Self.pad),
            scroll.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -Self.pad),
        ])

        let x = screen.minX + (screen.width - Self.width) / 2
        let y = screen.minY + (screen.height - targetHeight) / 2
        panel.setFrame(NSRect(x: x, y: y, width: Self.width, height: targetHeight), display: true)

        // Re-measure after the panel has a real size so scroll metrics are correct.
        glass.layoutSubtreeIfNeeded()
        column.layoutSubtreeIfNeeded()
        let finalHeight = max(contentHeight, column.fittingSize.height)
        document.setFrameSize(NSSize(width: innerW, height: finalHeight))
        column.frame = NSRect(x: 0, y: 0, width: innerW, height: finalHeight)
        // Flipped document: top is y=0.
        document.scroll(NSPoint(x: 0, y: 0))
        return true
    }

    // MARK: Header

    private func makeHeader(width: CGFloat) -> NSView {
        let row = NSView(frame: .zero)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 24).isActive = true

        let title = NSTextField(labelWithString: "Einstellungen")
        title.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        title.textColor = Theme.text
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)

        let close = NSButton(title: "", target: self, action: #selector(closeClicked))
        close.isBordered = false
        close.bezelStyle = .regularSquare
        close.contentTintColor = Theme.text.withAlphaComponent(0.55)
        close.toolTip = "Schließen"
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Schließen")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        close.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(close)

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 2),
            title.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            close.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 22),
            close.heightAnchor.constraint(equalToConstant: 22),
        ])
        return row
    }

    // MARK: Section card

    private typealias RowSpec = (title: String, detail: String, selected: Bool, destructive: Bool, action: () -> Void)

    private func sectionCard(title: String, subtitle: String? = nil, width: CGFloat, rows: [RowSpec]) -> NSView {
        let card = NSView(frame: .zero)
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.06).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false

        let inset = Self.cardInset
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        // Matched top/bottom inset so the last option doesn't hug the border.
        stack.edgeInsets = NSEdgeInsets(top: inset, left: 8, bottom: inset, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 16
        stack.addArrangedSubview(sectionLabel(title, subtitle: subtitle, width: innerW))
        for row in rows {
            stack.addArrangedSubview(optionRow(
                title: row.title,
                detail: row.detail,
                isSelected: row.selected,
                isDestructive: row.destructive,
                width: innerW,
                action: row.action
            ))
        }

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }
        return card
    }

    private func sectionLabel(_ text: String, subtitle: String?, width: CGFloat) -> NSView {
        let row = NSView(frame: .zero)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 22).isActive = true

        let title = NSTextField(labelWithString: text.uppercased())
        title.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        title.textColor = Theme.text.withAlphaComponent(0.45)
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 6),
            title.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])

        if let subtitle, !subtitle.isEmpty {
            let sub = NSTextField(labelWithString: subtitle)
            sub.font = NSFont.systemFont(ofSize: 10, weight: .regular)
            sub.textColor = Theme.text.withAlphaComponent(0.32)
            sub.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(sub)
            NSLayoutConstraint.activate([
                sub.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 6),
                sub.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                sub.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -4),
            ])
        }
        return row
    }

    private func optionRow(
        title: String,
        detail: String,
        isSelected: Bool,
        isDestructive: Bool,
        width: CGFloat,
        action: @escaping () -> Void
    ) -> SettingsRow {
        let row = SettingsRow(isSelected: isSelected)
        row.onPick = action
        row.heightAnchor.constraint(equalToConstant: detail.isEmpty ? 30 : 36).isActive = true

        let titleColor: NSColor = {
            if isDestructive {
                return Accent.amber.color.withAlphaComponent(isSelected ? 0.95 : 0.80)
            }
            return Theme.text.withAlphaComponent(isSelected ? 0.95 : 0.82)
        }()

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: isSelected ? .semibold : .medium)
        titleLabel.textColor = titleColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(titleLabel)

        var trailingAnchor = row.trailingAnchor
        if isSelected {
            let check = NSImageView()
            check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .bold))
            check.contentTintColor = Theme.cursor
            check.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(check)
            NSLayoutConstraint.activate([
                check.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
                check.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                check.widthAnchor.constraint(equalToConstant: 12),
            ])
            trailingAnchor = check.leadingAnchor
        }

        if detail.isEmpty {
            NSLayoutConstraint.activate([
                titleLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
                titleLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            ])
        } else {
            let detailLabel = NSTextField(labelWithString: detail)
            detailLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
            detailLabel.textColor = Theme.text.withAlphaComponent(0.42)
            detailLabel.lineBreakMode = .byTruncatingTail
            detailLabel.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(detailLabel)
            NSLayoutConstraint.activate([
                titleLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
                titleLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 5),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
                detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
                detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            ])
        }
        return row
    }

    private func linksCard(width: CGFloat) -> NSView {
        let card = NSView(frame: .zero)
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.06).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false

        let inset = Self.cardInset
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: inset, left: 8, bottom: inset, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 16
        stack.addArrangedSubview(linkRow(
            title: "Arbeitsübersicht",
            symbol: "list.bullet.rectangle",
            width: innerW
        ) { [weak self] in
            self?.hide()
            self?.onOpenActivityOverview?()
        })
        // Heavy run panel only when heavyRunsEnabled (board is product default).
        if heavyRunsEnabledProvider?() ?? false {
            stack.addArrangedSubview(linkRow(
                title: "Run-Übersicht",
                symbol: "point.3.connected.trianglepath.dotted",
                width: innerW
            ) { [weak self] in
                self?.hide()
                self?.onOpenRunOverview?()
            })
        }

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }
        return card
    }

    private func linkRow(title: String, symbol: String, width: CGFloat, action: @escaping () -> Void) -> SettingsRow {
        let row = SettingsRow(isSelected: false)
        row.onPick = action
        row.heightAnchor.constraint(equalToConstant: 32).isActive = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        icon.contentTintColor = Theme.text.withAlphaComponent(0.55)
        icon.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(icon)

        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = Theme.text.withAlphaComponent(0.88)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)

        let chevron = NSImageView()
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        chevron.contentTintColor = Theme.text.withAlphaComponent(0.28)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(chevron)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            chevron.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
            chevron.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -8),
        ])
        return row
    }

    // MARK: Actions

    @objc private func closeClicked() {
        hide()
    }

    private func installDismissMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isPresented, event.window !== self.panel else { return event }
            self.hide()
            return event
        }
    }
}
