import AppKit

// MARK: - Launcher panel

final class LauncherPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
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
        font = Theme.mono(14)
        textColor = Theme.text
        placeholderAttributedString = NSAttributedString(
            string: "Suchen oder eingeben …",
            attributes: [
                .font: Theme.mono(14),
                .foregroundColor: Theme.textDim
            ]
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
    private let selectionMarker = NSView()

    init(title: String, subtitle: String, hint: String, symbol: String, accent: Accent, selected: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = selected
            ? Theme.cursor.withAlphaComponent(0.13).cgColor
            : .clear
        layer?.borderWidth = selected ? 1 : 0
        layer?.borderColor = Theme.cursor.withAlphaComponent(0.22).cgColor

        selectionMarker.wantsLayer = true
        selectionMarker.layer?.cornerRadius = 1
        selectionMarker.layer?.backgroundColor = accent.color.cgColor
        selectionMarker.isHidden = !selected
        selectionMarker.translatesAutoresizingMaskIntoConstraints = false
        addSubview(selectionMarker)

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        icon.contentTintColor = accent.color.withAlphaComponent(0.9)
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = Theme.mono(12)
        titleLabel.textColor = Theme.text
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        // The old two-line row made the launcher read like a settings dialog.
        // The icon already conveys the category; keep the list terminal-compact.
        _ = subtitle

        let hintLabel = NSTextField(labelWithString: hint)
        hintLabel.font = Theme.mono(10)
        hintLabel.textColor = Theme.textDim
        hintLabel.alignment = .right
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hintLabel)

        NSLayoutConstraint.activate([
            selectionMarker.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            selectionMarker.centerYAnchor.constraint(equalTo: centerYAnchor),
            selectionMarker.widthAnchor.constraint(equalToConstant: 2),
            selectionMarker.heightAnchor.constraint(equalToConstant: 16),

            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),

            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 9),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: hintLabel.leadingAnchor, constant: -12),

            hintLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            hintLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateTrackingAreas()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setSelected(_ selected: Bool) {
        layer?.backgroundColor = selected
            ? Theme.cursor.withAlphaComponent(0.13).cgColor
            : .clear
        layer?.borderWidth = selected ? 1 : 0
        selectionMarker.isHidden = !selected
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
    private let glass: GlassSurface
    private let searchField = SearchField()
    private let rowsContainer = RowsContainerView()
    private var rowViews: [ResultRowView] = []
    private var results: [PopupResult] = []
    private var selectedIndex = -1
    /// Panel visibility changes asynchronously during a fade. This state is
    /// intentionally independent from `NSWindow.isVisible`, so two delivery
    /// paths for the same shortcut cannot immediately undo one another.
    private var isPresented = false
    private var wantsPresentation = false
    /// Never send the palette to NSScreen.main when the workspace temporarily
    /// has no screen during a full-screen/Space transition.
    private var workspaceFrameResolver = WorkspaceFrameResolver()
    private var outsideClickMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?

    // Data + actions (wired by AppDelegate)
    var agentsProvider: (() -> [WindowManager.AgentInfo])?
    var projectsProvider: (() -> [(id: String, name: String, isCurrent: Bool)])?
    var onFocusAgent: ((String) -> Void)?
    var onOpenProvider: ((Provider) -> Void)?
    var onOpenBrowser: (() -> Void)?
    var onSwitchProject: ((String) -> Void)?
    var onDispatchTyped: ((String) -> Void)?
    var onNewProject: (() -> Void)?
    var onOpenProject: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    /// Uses the workspace display instead of jumping to the primary display
    /// when PaintADE is running on a second monitor.
    var screenProvider: (() -> NSScreen?)?
    /// Keeps the palette in PaintADE's full-screen Space. A floating panel
    /// that only knows about NSScreen can otherwise remain behind when the
    /// user changes desktop with a three-finger swipe.
    private weak var attachedParent: NSWindow?

    private static let width: CGFloat = 560
    private static let searchRowH: CGFloat = 44
    private static let rowH: CGFloat = 40
    private static let maxRows = 6

    init() {
        panel = LauncherPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: Self.width, height: Self.searchRowH)),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.isMovableByWindowBackground = false

        glass = Theme.makePixelGlass(cornerRadius: 10, tintAlpha: Theme.glassAlphaLauncher)
        glass.frame = NSRect(origin: .zero, size: NSSize(width: Self.width, height: Self.searchRowH))
        panel.contentView = glass

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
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
            icon.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 16),
            icon.centerYAnchor.constraint(equalTo: glass.topAnchor, constant: Self.searchRowH / 2),
            icon.widthAnchor.constraint(equalToConstant: 20),

            searchField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 9),
            searchField.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -16),
            searchField.centerYAnchor.constraint(equalTo: glass.topAnchor, constant: Self.searchRowH / 2),

            rowsContainer.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 6),
            rowsContainer.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -6),
            rowsContainer.topAnchor.constraint(equalTo: glass.topAnchor, constant: Self.searchRowH),
            rowsContainer.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -8),
        ])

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

    deinit {
        removeDismissObservers()
    }

    // MARK: Show / hide

    func attach(to parent: NSWindow?) {
        // Re-attach even when the object is the same. AppKit can detach or
        // re-space child panels while the primary window enters a fullscreen
        // Space; a fresh child relationship keeps the palette with PaintADE.
        attachedParent?.removeChildWindow(panel)
        attachedParent = parent
        parent?.addChildWindow(panel, ordered: .above)
        if wantsPresentation {
            _ = sizeAndPosition(rowsVisible: rowViews.count)
        } else {
            // Adding a child window can order it above its parent even before
            // the first explicit show(). The palette must stay invisible until
            // the Spotlight hotkey or menu item requests it.
            panel.orderOut(nil)
            panel.alphaValue = 0
        }
    }

    var isVisible: Bool { isPresented }

    func toggle() {
        if isVisible || wantsPresentation { hide() } else { show() }
    }

    func show() {
        guard !isPresented else {
            if sizeAndPosition(rowsVisible: rowViews.count) {
                panel.makeKeyAndOrderFront(nil)
                panel.makeFirstResponder(searchField)
            }
            return
        }
        wantsPresentation = true
        searchField.stringValue = ""
        rebuildResults()
        guard sizeAndPosition(rowsVisible: rowViews.count) else { return }
        presentAnchored()
    }

    func hide() {
        guard isPresented || wantsPresentation else { return }
        wantsPresentation = false
        guard isPresented else { return }
        isPresented = false
        removeDismissObservers()
        panel.orderOut(nil)
        panel.alphaValue = 0
    }

    /// Reposition a visible palette on the active workspace, or complete a
    /// user-requested presentation that happened during AppKit's nil-screen
    /// transition.
    func reanchorWorkspace() {
        guard wantsPresentation else { return }
        guard sizeAndPosition(rowsVisible: rowViews.count) else { return }
        if !isPresented { presentAnchored() }
    }

    private func presentAnchored() {
        isPresented = true
        installDismissObservers()
        panel.alphaValue = 0
        // Activate the owning full-screen window first. Activating the child
        // panel by itself can place it on whichever desktop currently owns
        // keyboard focus instead of PaintADE's fullscreen Space.
        if let attachedParent {
            attachedParent.makeKeyAndOrderFront(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        // A key-capable panel reliably accepts input after a mouse click,
        // hot key, or menu action. The palette, not the command bar, owns
        // keyboard focus while it is visible.
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        Theme.animate(duration: 0.12, timingFunction: CAMediaTimingFunction(name: .easeOut), changes: { [weak self] in
            self?.panel.animator().alphaValue = 1
        })
    }

    // MARK: Results

    private func rebuildResults() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        var candidates: [PopupResult] = []

        for agent in agentsProvider?() ?? [] {
            candidates.append(PopupResult(
                kind: .agent,
                title: "\(agent.name) · \(agent.provider.label)\(agent.isOrchestrator ? " · Board-Lead" : "")",
                subtitle: "\(agent.provider.label) · \(agent.capability.rawValue) · \(agent.cardStatus.primary.title)",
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
            kind: .action, title: "Browser öffnen", subtitle: "Recherche", hint: "canvas",
            symbol: "safari", accent: .cyan,
            action: { [weak self] in self?.onOpenBrowser?() }
        ))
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
        candidates.append(PopupResult(
            kind: .action, title: "Einstellungen", subtitle: "Settings · Sicherheit · Layout", hint: "",
            symbol: "gearshape", accent: .slate,
            action: { [weak self] in self?.onOpenSettings?() }
        ))
        candidates.append(PopupResult(
            kind: .action, title: "Settings", subtitle: "Security · Layout · Brightness", hint: "",
            symbol: "gearshape", accent: .slate,
            action: { [weak self] in self?.onOpenSettings?() }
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
        _ = sizeAndPosition(rowsVisible: rowViews.count)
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
        let rowWidth = Self.width - 12 // glass minus 6pt insets each side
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

    @discardableResult
    private func sizeAndPosition(rowsVisible: Int) -> Bool {
        let workspaceFrame: NSRect?
        if let parentFrame = attachedParent?.frame,
           parentFrame.width > 0,
           parentFrame.height > 0 {
            workspaceFrame = parentFrame
        } else {
            workspaceFrame = workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame)
        }
        guard let workspaceFrame else { return false }
        let rowsH = CGFloat(rowsVisible) * Self.rowH + (rowsVisible > 0 ? 8 : 0)
        let height = Self.searchRowH + rowsH
        let x = workspaceFrame.midX - Self.width / 2
        let topY = workspaceFrame.maxY - workspaceFrame.height * 0.20 // Spotlight measures ~18-20% down
        panel.setFrame(NSRect(x: x, y: topY - height, width: Self.width, height: height), display: false)
        glass.frame = NSRect(origin: .zero, size: NSSize(width: Self.width, height: height))
        layoutRows()
        return true
    }

    // MARK: Dismissal

    private func installDismissObservers() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isPresented, event.window !== self.panel else { return event }
            self.hide()
            return event
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            self?.hide()
        }
    }

    private func removeDismissObservers() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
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
