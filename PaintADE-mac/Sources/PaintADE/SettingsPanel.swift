import AppKit

/// A clickable option/link row with a soft hover highlight. The whole row is
/// the hit target; styling stays quiet until the cursor arrives.
private final class SettingsRow: NSButton {
    var onPick: (() -> Void)?
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.backgroundColor = NSColor.clear.cgColor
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
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
    }
}

/// Floating settings surface replacing the old gear dropdown. It mirrors the
/// ActivityOverviewPanel chrome (borderless glass NSPanel, outside-click
/// dismissal, workspace anchoring) but renders the preferences as labelled,
/// selectable rows inside a scrollable column.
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
    var screenProvider: (() -> NSScreen?)?

    private static let width: CGFloat = 420
    private static let maxHeight: CGFloat = 480
    private static let horizontalPadding: CGFloat = 16
    private static let headerHeight: CGFloat = 22
    private static let topPadding: CGFloat = 12

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        // Stay with the PaintADE workspace space — do not follow Mission Control
        // swipes onto other desktops (`.canJoinAllSpaces` was the ghost-box bug).
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.isMovableByWindowBackground = false
        panel.isFloatingPanel = true

        glass = Theme.makeGlass(cornerRadius: 12, tintAlpha: Theme.glassAlphaPopup)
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
        Theme.animate(duration: 0.12, timingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in
            self?.panel.animator().alphaValue = 1
        }
        // Delay dismiss monitor so the opening click doesn't immediately hide us.
        DispatchQueue.main.async { [weak self] in
            self?.installDismissMonitor()
        }
    }

    @discardableResult
    private func rebuild() -> Bool {
        // Never `glass.subviews.forEach(remove)` — that destroys NSGlassEffectView
        // chrome on macOS 26 and leaves a bordered ghost panel.
        glass.clearContent()

        let contentWidth = Self.width - Self.horizontalPadding * 2

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 3
        root.edgeInsets = NSEdgeInsets(
            top: Self.topPadding,
            left: Self.horizontalPadding,
            bottom: 14,
            right: Self.horizontalPadding
        )
        root.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(root)

        root.addArrangedSubview(makeHeader(contentWidth: contentWidth))
        root.addArrangedSubview(spacer(height: 6))

        buildConfirmationSection(into: root, contentWidth: contentWidth)
        buildAgentPermissionSection(into: root, contentWidth: contentWidth)
        buildBackgroundSection(into: root, contentWidth: contentWidth)
        buildAutoArrangeSection(into: root, contentWidth: contentWidth)
        buildQuickLinks(into: root, contentWidth: contentWidth)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: glass.topAnchor),
            root.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            root.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        for view in root.arrangedSubviews {
            view.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        }

        glass.layoutSubtreeIfNeeded()
        let contentHeight = root.fittingSize.height
        let targetHeight = min(Self.maxHeight, max(160, contentHeight))

        let resolvedScreen = workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame)
        let fallbackScreen = NSScreen.main?.visibleFrame
        guard let screen = resolvedScreen ?? fallbackScreen else { return false }

        let x = screen.minX + (screen.width - Self.width) / 2
        let y = screen.minY + (screen.height - targetHeight) / 2
        panel.setFrame(NSRect(x: x, y: y, width: Self.width, height: targetHeight), display: true)
        return true
    }

    // MARK: Header

    private func makeHeader(contentWidth: CGFloat) -> NSView {
        let row = NSView(frame: .zero)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: Self.headerHeight).isActive = true

        let title = NSTextField(labelWithString: "Einstellungen")
        title.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        title.textColor = Theme.text
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)

        let close = NSButton(title: "", target: self, action: #selector(closeClicked))
        close.isBordered = false
        close.bezelStyle = .regularSquare
        close.contentTintColor = Theme.textDim
        close.toolTip = "Schließen"
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Schließen")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        close.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(close)

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            title.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            close.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 22),
            close.heightAnchor.constraint(equalToConstant: 22),
        ])
        return row
    }

    // MARK: Sections

    private func buildConfirmationSection(into stack: NSStackView, contentWidth: CGFloat) {
        stack.addArrangedSubview(sectionHeader("Sicherheitsmodus", contentWidth: contentWidth))
        let current = confirmationModeProvider?() ?? "dangerous"
        let modes: [(id: String, title: String)] = [
            ("dangerous", "Standard — nur Risiken bestätigen"),
            ("always", "Strikt — alles bestätigen"),
            ("yolo", "YOLO — alles automatisch bestätigen"),
        ]
        for mode in modes {
            let row = optionRow(
                title: mode.title,
                isSelected: current == mode.id,
                isDestructive: mode.id == "yolo",
                contentWidth: contentWidth
            ) { [weak self] in
                self?.onSelectConfirmationMode?(mode.id)
                self?.refreshIfVisible()
            }
            stack.addArrangedSubview(row)
        }
        stack.addArrangedSubview(spacer(height: 8))
    }

    private func buildAgentPermissionSection(into stack: NSStackView, contentWidth: CGFloat) {
        stack.addArrangedSubview(sectionHeader("Agenten-Rechte", subtitle: "nur neue Fenster", contentWidth: contentWidth))
        let current = agentPermissionModeProvider?() ?? .defaultMode
        for mode in AgentPermissionMode.allCases {
            let row = optionRow(
                title: mode.menuTitle,
                isSelected: current == mode,
                isDestructive: mode == .yolo,
                contentWidth: contentWidth
            ) { [weak self] in
                self?.onSelectAgentPermissionMode?(mode)
                self?.refreshIfVisible()
            }
            stack.addArrangedSubview(row)
        }
        stack.addArrangedSubview(spacer(height: 8))
    }

    private func buildBackgroundSection(into stack: NSStackView, contentWidth: CGFloat) {
        stack.addArrangedSubview(sectionHeader("Arbeitsfläche", contentWidth: contentWidth))
        let current = backgroundScrimProvider?() ?? 0.18
        let brightness: [(Double, String)] = [
            (0.12, "Hell"),
            (0.18, "Ausgewogen"),
            (0.28, "Gedämpft"),
            (0.38, "Dunkel"),
        ]
        for (value, title) in brightness {
            let row = optionRow(
                title: title,
                isSelected: abs(current - value) < 0.035,
                isDestructive: false,
                contentWidth: contentWidth
            ) { [weak self] in
                self?.onSelectBackgroundScrim?(value)
                self?.refreshIfVisible()
            }
            stack.addArrangedSubview(row)
        }
        stack.addArrangedSubview(spacer(height: 8))
    }

    private func buildAutoArrangeSection(into stack: NSStackView, contentWidth: CGFloat) {
        stack.addArrangedSubview(sectionHeader("Karten-Anordnung", contentWidth: contentWidth))
        let current = autoArrangeModeProvider?() ?? .defaultMode
        for mode in AutoArrangeMode.allCases {
            let row = optionRow(
                title: mode.menuTitle,
                isSelected: current == mode,
                isDestructive: false,
                contentWidth: contentWidth
            ) { [weak self] in
                self?.onSelectAutoArrangeMode?(mode)
                self?.refreshIfVisible()
            }
            stack.addArrangedSubview(row)
        }
        stack.addArrangedSubview(spacer(height: 8))
    }

    private func buildQuickLinks(into stack: NSStackView, contentWidth: CGFloat) {
        stack.addArrangedSubview(divider(contentWidth: contentWidth))
        stack.addArrangedSubview(linkRow(
            title: "Arbeitsübersicht anzeigen",
            symbol: "list.bullet.rectangle",
            contentWidth: contentWidth
        ) { [weak self] in
            self?.hide()
            self?.onOpenActivityOverview?()
        })
        stack.addArrangedSubview(linkRow(
            title: "Run-Übersicht anzeigen",
            symbol: "point.3.connected.trianglepath.dotted",
            contentWidth: contentWidth
        ) { [weak self] in
            self?.hide()
            self?.onOpenRunOverview?()
        })
    }

    // MARK: Row builders

    private func sectionHeader(_ text: String, subtitle: String? = nil, contentWidth: CGFloat) -> NSView {
        let label = NSTextField(labelWithString: subtitle.map { "\(text) · \($0)" } ?? text)
        label.font = Theme.mono(11)
        label.textColor = Theme.textDim
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return label
    }

    private func optionRow(title: String, isSelected: Bool, isDestructive: Bool, contentWidth: CGFloat, action: @escaping () -> Void) -> SettingsRow {
        let row = SettingsRow()
        row.onPick = action
        row.heightAnchor.constraint(equalToConstant: 30).isActive = true

        let label = NSTextField(labelWithString: title)
        label.font = Theme.mono(12)
        label.textColor = isDestructive ? NSColor.systemRed : Theme.text
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -30),
        ])

        if isSelected {
            let check = NSImageView()
            check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
            check.contentTintColor = Theme.cursor
            check.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(check)
            NSLayoutConstraint.activate([
                check.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
                check.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
        }
        return row
    }

    private func linkRow(title: String, symbol: String, contentWidth: CGFloat, action: @escaping () -> Void) -> SettingsRow {
        let row = SettingsRow()
        row.onPick = action
        row.heightAnchor.constraint(equalToConstant: 30).isActive = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        icon.contentTintColor = Theme.textDim
        icon.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(icon)

        let label = NSTextField(labelWithString: title)
        label.font = Theme.mono(12)
        label.textColor = Theme.text
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -10),
        ])
        return row
    }

    private func divider(contentWidth: CGFloat) -> NSView {
        let line = NSView(frame: .zero)
        line.wantsLayer = true
        line.layer?.backgroundColor = Theme.border.cgColor
        line.translatesAutoresizingMaskIntoConstraints = false
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    private func spacer(height: CGFloat) -> NSView {
        let view = NSView(frame: .zero)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: height).isActive = true
        return view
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
