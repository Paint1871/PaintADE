import AppKit

// MARK: - Launcher panel

final class LauncherPanel: NSPanel {
    var onHide: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        onHide?()
    }
}

// MARK: - Search field (owns the keyboard vocabulary)

private final class SearchField: NSTextField {
    var onEnter: (() -> Void)?
    var onCommandEnter: (() -> Void)?
    var onTab: (() -> Void)?
    var onCancel: (() -> Void)?
    var onNavigate: ((Int) -> Void)?
    var onTextChanged: (() -> Void)?

    init() {
        super.init(frame: .zero)
        isEditable = true
        isSelectable = true
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = Theme.mono(15)
        textColor = Theme.text
        placeholderAttributedString = NSAttributedString(
            string: "Suchen oder eingeben …",
            attributes: [.font: Theme.mono(15), .foregroundColor: Theme.textDim]
        )
        delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The field editor forwards command selectors here while editing
    /// (NSResponder's doCommandBySelector:, Swift-renamed).
    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                onCommandEnter?()
            } else {
                onEnter?()
            }
        case #selector(NSResponder.cancelOperation(_:)):
            onCancel?()
        case #selector(NSResponder.moveUp(_:)):
            onNavigate?(-1)
        case #selector(NSResponder.moveDown(_:)):
            onNavigate?(1)
        case #selector(NSResponder.insertTab(_:)):
            onTab?()
        default:
            super.doCommand(by: selector)
        }
    }
}

extension SearchField: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        onTextChanged?()
    }
}

// MARK: - Result row

private final class ResultRowView: NSView {
    var onClick: (() -> Void)?

    init(title: String, subtitle: String, hint: String, symbol: String, accent: Accent, selected: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = (selected ? NSColor.white.withAlphaComponent(0.08) : .clear).cgColor

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        icon.contentTintColor = accent.color
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = Theme.mono(13)
        titleLabel.textColor = Theme.text
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        let subtitleLabel = NSTextField(labelWithString: subtitle)
        subtitleLabel.font = Theme.mono(11)
        subtitleLabel.textColor = Theme.textDim
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subtitleLabel)

        let hintLabel = NSTextField(labelWithString: hint)
        hintLabel.font = Theme.mono(10)
        hintLabel.textColor = Theme.textDim
        hintLabel.alignment = .right
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hintLabel)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),

            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: hintLabel.leadingAnchor, constant: -12),

            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: hintLabel.leadingAnchor, constant: -12),

            hintLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            hintLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateTrackingAreas()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setSelected(_ selected: Bool) {
        layer?.backgroundColor = (selected ? NSColor.white.withAlphaComponent(0.08) : .clear).cgColor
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
        (superview as? RowsContainerView)?.hover(self)
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

/// Lets rows report hover so the controller can sync the selection index.
private final class RowsContainerView: NSView {
    var onHover: ((Int) -> Void)?
    private var rowViews: [ResultRowView] = []

    func setRows(_ rows: [ResultRowView]) {
        rowViews = rows
    }

    func hover(_ row: ResultRowView) {
        guard let index = rowViews.firstIndex(of: row) else { return }
        onHover?(index)
    }
}

// MARK: - Popup controller

/// Spotlight-style launcher: fuzzy search over open agents, providers
/// (incl. plain Terminal), projects and actions; ↑↓/Enter/Esc/Tab;
/// ⌘Enter always dispatches the raw query through the shared typed pipeline.
final class CommandCenterPopup {
    private struct PopupResult {
        enum Kind: Int {
            case agent = 0, provider = 1, project = 2, action = 3
        }
        let kind: Kind
        let title: String
        let subtitle: String
        let hint: String
        let symbol: String
        let accent: Accent
        let action: () -> Void
    }

    let panel: LauncherPanel
    private let glass: NSView
    private let searchField = SearchField()
    private let rowsContainer = RowsContainerView()
    private var rowViews: [ResultRowView] = []
    private var results: [PopupResult] = []
    private var selectedIndex = -1

    // Data + actions (wired by AppDelegate)
    var agentsProvider: (() -> [WindowManager.AgentInfo])?
    var projectsProvider: (() -> [(id: String, name: String, isCurrent: Bool)])?
    var onFocusAgent: ((String) -> Void)?
    var onOpenProvider: ((Provider) -> Void)?
    var onSwitchProject: ((String) -> Void)?
    var onDispatchTyped: ((String) -> Void)?
    var onNewProject: (() -> Void)?
    var onOpenProject: (() -> Void)?
    var onOpened: (() -> Void)?

    private static let width: CGFloat = 680
    private static let searchRowH: CGFloat = 56
    private static let rowH: CGFloat = 48
    private static let maxRows = 9

    init() {
        panel = LauncherPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: Self.width, height: Self.searchRowH)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu // above the bar's .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.isMovableByWindowBackground = false

        glass = Theme.makeGlass(cornerRadius: 16, tintAlpha: Theme.glassAlphaPopup)
        glass.frame = NSRect(origin: .zero, size: NSSize(width: Self.width, height: Self.searchRowH))
        panel.contentView = glass
        // Scale animation anchored at the top edge.
        glass.wantsLayer = true
        glass.layer?.anchorPoint = CGPoint(x: 0.5, y: 1.0)
        glass.layer?.position = CGPoint(x: Self.width / 2, y: Self.searchRowH)

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        icon.contentTintColor = Theme.textDim
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        icon.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(icon)

        searchField.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(searchField)

        rowsContainer.translatesAutoresizingMaskIntoConstraints = false
        rowsContainer.onHover = { [weak self] index in self?.select(index) }
        glass.addSubview(rowsContainer)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 18),
            icon.centerYAnchor.constraint(equalTo: glass.topAnchor, constant: Self.searchRowH / 2),
            icon.widthAnchor.constraint(equalToConstant: 20),

            searchField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -18),
            searchField.centerYAnchor.constraint(equalTo: glass.topAnchor, constant: Self.searchRowH / 2),

            rowsContainer.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 8),
            rowsContainer.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -8),
            rowsContainer.topAnchor.constraint(equalTo: glass.topAnchor, constant: Self.searchRowH),
            rowsContainer.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -8),
        ])

        panel.onHide = { [weak self] in self?.hide() }

        searchField.onEnter = { [weak self] in self?.executeSelectionOrDispatch() }
        searchField.onCommandEnter = { [weak self] in self?.dispatchQuery() }
        searchField.onTab = { [weak self] in self?.autocomplete() }
        searchField.onCancel = { [weak self] in self?.hide() }
        searchField.onTextChanged = { [weak self] in self?.rebuildResults() }
        searchField.onNavigate = { [weak self] delta in
            guard let self, !self.results.isEmpty else { return }
            // Clamp to the RENDERED window — rows beyond maxRows are not laid
            // out, so selecting them would execute an invisible result.
            let visible = min(self.results.count, Self.maxRows)
            let next = (self.selectedIndex + delta + visible) % visible
            self.select(next)
        }
    }

    deinit {}

    // MARK: Show / hide

    var isVisible: Bool { panel.isVisible }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    func show() {
        searchField.stringValue = ""
        rebuildResults()
        sizeAndPosition(rowsVisible: rowViews.count)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = 0
        if !reduceMotion {
            // Scale-in anchored at the top edge.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glass.layer?.setAffineTransform(CGAffineTransform(scaleX: 0.96, y: 0.96))
            CATransaction.commit()
        }
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(searchField)
        Theme.animate(duration: 0.15, timingFunction: CAMediaTimingFunction(name: .easeOut), changes: { [weak self] in
            self?.panel.animator().alphaValue = 1
        })
        if !reduceMotion {
            let scaleIn = CABasicAnimation(keyPath: "transform.scale")
            scaleIn.fromValue = 0.96
            scaleIn.toValue = 1.0
            scaleIn.duration = 0.15
            scaleIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
            glass.layer?.setAffineTransform(.identity)
            glass.layer?.add(scaleIn, forKey: "scale-in")
        }
        onOpened?()
    }

    func hide() {
        // The panel is nonactivating — it never changes which app is
        // frontmost, so there is nothing to restore: focus ends up exactly
        // where the user clicked (or stays put on Esc).
        guard isVisible else { return }
        panel.orderOut(nil)
        panel.alphaValue = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glass.layer?.setAffineTransform(.identity)
        CATransaction.commit()
    }

    // MARK: Results

    private func rebuildResults() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        var candidates: [PopupResult] = []

        for agent in agentsProvider?() ?? [] {
            candidates.append(PopupResult(
                kind: .agent,
                title: "\(agent.name) · \(agent.provider.label)",
                subtitle: agent.provider.label,
                hint: "↵ fokus",
                symbol: agent.provider.symbol,
                accent: agent.provider.accent,
                action: { [weak self] in self?.onFocusAgent?(agent.name) }
            ))
        }
        for provider in providers + [Provider.plainTerminal] {
            candidates.append(PopupResult(
                kind: .provider,
                title: provider.label,
                subtitle: "Neues Fenster",
                hint: provider.command ?? "shell",
                symbol: provider.symbol,
                accent: provider.accent,
                action: { [weak self] in self?.onOpenProvider?(provider) }
            ))
        }
        for project in projectsProvider?() ?? [] {
            candidates.append(PopupResult(
                kind: .project,
                title: project.name + (project.isCurrent ? "  ✓" : ""),
                subtitle: "Projekt",
                hint: "↵ wechseln",
                symbol: "folder.fill",
                accent: .cyan,
                action: { [weak self] in self?.onSwitchProject?(project.id) }
            ))
        }
        candidates.append(PopupResult(
            kind: .action, title: "Neues Projekt…", subtitle: "Ordner anlegen", hint: "",
            symbol: "folder.badge.plus", accent: .slate,
            action: { [weak self] in self?.onNewProject?() }
        ))
        candidates.append(PopupResult(
            kind: .action, title: "Projekt öffnen…", subtitle: "Bestehender Ordner", hint: "",
            symbol: "folder", accent: .slate,
            action: { [weak self] in self?.onOpenProject?() }
        ))

        let ranked = FuzzyMatcher.rank(query, in: candidates) { $0.title }
        // Score desc, then kind priority, then title length.
        results = Array(
            ranked
                .sorted { a, b in
                    if a.score != b.score { return a.score > b.score }
                    if a.item.kind.rawValue != b.item.kind.rawValue { return a.item.kind.rawValue < b.item.kind.rawValue }
                    return a.item.title.count < b.item.title.count
                }
                .map { $0.item }
                .prefix(50)
        )
        selectedIndex = results.isEmpty ? -1 : 0
        renderRows()
        sizeAndPosition(rowsVisible: rowViews.count)
    }

    private func renderRows() {
        for row in rowViews { row.removeFromSuperview() }
        rowViews.removeAll()

        let visible = Array(results.prefix(Self.maxRows))
        for (i, result) in visible.enumerated() {
            let row = ResultRowView(
                title: result.title,
                subtitle: result.subtitle,
                hint: result.hint,
                symbol: result.symbol,
                accent: result.accent,
                selected: i == selectedIndex
            )
            row.onClick = { [weak self] in self?.execute(i) }
            rowViews.append(row)
            rowsContainer.addSubview(row)
        }
        rowsContainer.setRows(rowViews)
        layoutRows()
    }

    private func layoutRows() {
        let count = rowViews.count
        // Constant width — rows must not be measured against the container
        // before its first layout pass (cold show would render zero-width).
        let rowWidth = Self.width - 16 // glass 680 minus 8pt insets each side
        for (i, row) in rowViews.enumerated() {
            let y = CGFloat(count - 1 - i) * Self.rowH
            row.frame = NSRect(x: 0, y: y, width: rowWidth, height: Self.rowH)
        }
    }

    private func select(_ index: Int) {
        guard results.indices.contains(index) else { return }
        let old = selectedIndex
        selectedIndex = index
        if rowViews.indices.contains(old) { rowViews[old].setSelected(false) }
        if rowViews.indices.contains(index) { rowViews[index].setSelected(true) }
    }

    private func sizeAndPosition(rowsVisible: Int) {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        let rowsH = CGFloat(rowsVisible) * Self.rowH + (rowsVisible > 0 ? 8 : 0)
        let height = Self.searchRowH + rowsH
        let x = screen.midX - Self.width / 2
        let topY = screen.maxY - screen.height * 0.20 // Spotlight measures ~18-20% down
        panel.setFrame(NSRect(x: x, y: topY - height, width: Self.width, height: height), display: false)
        glass.frame = NSRect(origin: .zero, size: NSSize(width: Self.width, height: height))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glass.layer?.position = CGPoint(x: Self.width / 2, y: height)
        CATransaction.commit()
        layoutRows()
    }

    // MARK: Actions

    private func executeSelectionOrDispatch() {
        if results.indices.contains(selectedIndex) {
            execute(selectedIndex)
        } else {
            dispatchQuery()
        }
    }

    private func execute(_ index: Int) {
        guard results.indices.contains(index) else { return }
        let result = results[index]
        hide() // hide FIRST so makeKey lands on the agent window
        result.action()
    }

    private func dispatchQuery() {
        let text = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        hide()
        onDispatchTyped?(text)
    }

    private func autocomplete() {
        guard results.indices.contains(selectedIndex) else { return }
        // Fill the query with the selected title (Alfred-style, no execution).
        searchField.stringValue = results[selectedIndex].title
        searchField.currentEditor()?.selectedRange = NSRange(location: results[selectedIndex].title.count, length: 0)
        rebuildResults()
    }
}
