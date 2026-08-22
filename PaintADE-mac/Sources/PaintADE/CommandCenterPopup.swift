import AppKit

// MARK: - Launcher panel

/// The launcher is a suggestion surface for the command bar. The command bar
/// remains the key window and owns the only text field, so opening suggestions
/// never creates a second keyboard context.
final class LauncherPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Result row

private final class ResultRowView: NSView {
    var onClick: (() -> Void)?
    private let selectionMarker = NSView()
    private let titleLabel: NSTextField
    private let subtitleLabel: NSTextField
    private let hintLabel: NSTextField
    private let accessibilityText: String

    init(title: String, subtitle: String, hint: String, symbol: String, accent: Accent, selected: Bool) {
        titleLabel = NSTextField(labelWithString: title)
        subtitleLabel = NSTextField(labelWithString: subtitle)
        hintLabel = NSTextField(labelWithString: hint)
        accessibilityText = subtitle.isEmpty ? title : "\(title), \(subtitle)"
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = selected
            ? Theme.cursor.withAlphaComponent(0.16).cgColor
            : .clear
        layer?.borderWidth = selected ? 1 : 0
        layer?.borderColor = Theme.cursor.withAlphaComponent(0.28).cgColor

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

        titleLabel.font = Theme.mono(12)
        titleLabel.textColor = Theme.text
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        subtitleLabel.font = Theme.mono(10)
        subtitleLabel.textColor = Theme.textDim
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subtitleLabel)

        hintLabel.font = Theme.mono(10)
        hintLabel.textColor = Theme.textDim
        hintLabel.alignment = .right
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hintLabel)

        NSLayoutConstraint.activate([
            selectionMarker.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            selectionMarker.centerYAnchor.constraint(equalTo: centerYAnchor),
            selectionMarker.widthAnchor.constraint(equalToConstant: 2),
            selectionMarker.heightAnchor.constraint(equalToConstant: 24),

            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),

            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 9),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: hintLabel.leadingAnchor, constant: -12),

            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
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
        layer?.backgroundColor = selected
            ? Theme.cursor.withAlphaComponent(0.16).cgColor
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

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { accessibilityText }
    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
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

/// Suggestions for the command bar. It deliberately contains no input field:
/// the persistent dock is the single command surface, while this panel grows
/// upward from it and only renders the current matches.
final class CommandCenterPopup {
    private struct PopupResult {
        enum Kind: Int {
            case agent = 0, action = 1, project = 2, provider = 3
        }

        let kind: Kind
        let order: Int
        let title: String
        let subtitle: String
        let hint: String
        let symbol: String
        let accent: Accent
        let action: () -> Void
    }

    let panel: LauncherPanel
    private let glass: GlassSurface
    private let headerLabel = NSTextField(labelWithString: "COMMAND SEARCH")
    private let footerLabel = NSTextField(labelWithString: "Return open · ⌘Return send · Esc close")
    private let emptyLabel = NSTextField(labelWithString: "No matching command")
    private let rowsContainer = RowsContainerView()
    private var rowViews: [ResultRowView] = []
    private var results: [PopupResult] = []
    private var selectedIndex = -1
    private var query = ""

    /// Panel visibility changes asynchronously during a fade. This state is
    /// intentionally independent from NSWindow.isVisible.
    private var isPresented = false
    private var wantsPresentation = false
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
    var onOpenDesk: ((WorkspaceDeskPage) -> Void)?

    /// Supplies and focuses the canonical field in the bottom command bar.
    var commandTextProvider: (() -> String)?
    var onRequestCommandFocus: (() -> Void)?
    var onReplaceCommandText: ((String) -> Void)?
    var onCommandSelection: (() -> Void)?

    /// Uses the workspace display instead of jumping to the primary display.
    var screenProvider: (() -> NSScreen?)?
    /// The background window supplies the real workspace frame for positioning.
    var workspaceWindowProvider: (() -> NSWindow?)?
    /// The command bar is the stacking parent, so hiding suggestions cannot
    /// leave the dock behind the fullscreen background.
    private weak var attachedParent: NSWindow?

    private static let width: CGFloat = 594
    private static let headerH: CGFloat = 28
    private static let footerH: CGFloat = 25
    private static let rowH: CGFloat = 46
    private static let maxRows = 6

    init() {
        panel = LauncherPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: Self.width, height: 100)),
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
        glass.frame = NSRect(origin: .zero, size: NSSize(width: Self.width, height: 100))
        panel.contentView = glass

        headerLabel.font = Theme.mono(9)
        headerLabel.textColor = Theme.textDim
        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(headerLabel)

        footerLabel.font = Theme.mono(9)
        footerLabel.textColor = Theme.textDim
        footerLabel.alignment = .right
        footerLabel.lineBreakMode = .byTruncatingTail
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(footerLabel)

        emptyLabel.font = Theme.mono(11)
        emptyLabel.textColor = Theme.textDim
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(emptyLabel)

        rowsContainer.translatesAutoresizingMaskIntoConstraints = false
        rowsContainer.onHover = { [weak self] index in self?.select(index) }
        glass.addSubview(rowsContainer)

        NSLayoutConstraint.activate([
            headerLabel.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 16),
            headerLabel.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -16),
            headerLabel.centerYAnchor.constraint(equalTo: glass.topAnchor, constant: Self.headerH / 2),

            footerLabel.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 16),
            footerLabel.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -16),
            footerLabel.centerYAnchor.constraint(equalTo: glass.bottomAnchor, constant: Self.footerH / 2),

            rowsContainer.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 6),
            rowsContainer.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -6),
            rowsContainer.topAnchor.constraint(equalTo: glass.topAnchor, constant: Self.headerH),
            rowsContainer.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -Self.footerH),

            emptyLabel.leadingAnchor.constraint(equalTo: rowsContainer.leadingAnchor, constant: 12),
            emptyLabel.trailingAnchor.constraint(equalTo: rowsContainer.trailingAnchor, constant: -12),
            emptyLabel.centerYAnchor.constraint(equalTo: rowsContainer.centerYAnchor),
        ])
    }

    deinit {
        removeDismissObservers()
    }

    // MARK: Show / hide

    func attach(to parent: NSWindow?) {
        attachedParent?.removeChildWindow(panel)
        attachedParent = parent
        parent?.addChildWindow(panel, ordered: .above)
        if wantsPresentation {
            _ = sizeAndPosition(rowsVisible: rowViews.count)
        } else {
            panel.orderOut(nil)
            panel.alphaValue = 0
        }
    }

    var isVisible: Bool { isPresented }

    func toggle() {
        if isVisible || wantsPresentation { hide() } else { show() }
    }

    func show() {
        wantsPresentation = true
        query = commandTextProvider?() ?? query
        rebuildResults()
        guard sizeAndPosition(rowsVisible: rowViews.count) else { return }
        guard !isPresented else {
            panel.orderFront(nil)
            return
        }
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

    /// Called by the command bar whenever its canonical field changes.
    func updateQuery(_ text: String) {
        query = text
        rebuildResults()
        if !isPresented, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            show()
        }
    }

    /// Normal Return selects the highlighted suggestion. Returning false lets
    /// the command bar send free-form text through the normal typed ingress.
    @discardableResult
    func commitFromCommandBar(_ text: String) -> Bool {
        guard isPresented, results.indices.contains(selectedIndex) else { return false }
        execute(selectedIndex)
        return true
    }

    @discardableResult
    func navigate(_ delta: Int) -> Bool {
        guard isPresented else { return false }
        let visible = min(results.count, Self.maxRows)
        guard visible > 0 else { return false }
        let next = (selectedIndex + delta + visible) % visible
        select(next)
        return true
    }

    @discardableResult
    func autocomplete() -> Bool {
        guard isPresented, results.indices.contains(selectedIndex) else { return false }
        onReplaceCommandText?(results[selectedIndex].title)
        return true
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

        // The command bar is the parent and remains the key window. The
        // suggestion panel is above it, but can never steal the text focus.
        if let attachedParent {
            attachedParent.makeKeyAndOrderFront(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        onRequestCommandFocus?()
        panel.orderFront(nil)
        Theme.animate(duration: 0.12, timingFunction: CAMediaTimingFunction(name: .easeOut), changes: { [weak self] in
            self?.panel.animator().alphaValue = 1
        })
    }

    // MARK: Results

    private func rebuildResults() {
        let trimmedQuery = query.trimmingCharacters(in: .whitespaces)
        var candidates: [PopupResult] = []

        func add(
            kind: PopupResult.Kind,
            title: String,
            subtitle: String,
            hint: String,
            symbol: String,
            accent: Accent,
            action: @escaping () -> Void
        ) {
            candidates.append(PopupResult(
                kind: kind,
                order: candidates.count,
                title: title,
                subtitle: subtitle,
                hint: hint,
                symbol: symbol,
                accent: accent,
                action: action
            ))
        }

        for agent in agentsProvider?() ?? [] {
            let boardLead = agent.isOrchestrator ? " · optional Board compatibility lead" : ""
            add(
                kind: .agent,
                title: agent.name,
                subtitle: "\(agent.provider.label) · \(agent.capability.rawValue) · \(agent.cardStatus.primary.title)\(boardLead)",
                hint: "↵ focus",
                symbol: agent.provider.symbol,
                accent: agent.provider.accent,
                action: { [weak self] in self?.onFocusAgent?(agent.name) }
            )
        }

        add(
            kind: .action,
            title: "Mission Control",
            subtitle: "Team, memory, progress, sticky note",
            hint: "↵ open",
            symbol: "square.grid.2x2",
            accent: .cyan,
            action: { [weak self] in self?.onOpenDesk?(.team) }
        )
        add(
            kind: .action,
            title: "Memory",
            subtitle: "Browse shared, thread, and agent memory",
            hint: "↵ open",
            symbol: "brain",
            accent: .purple,
            action: { [weak self] in self?.onOpenDesk?(.memory) }
        )
        add(
            kind: .action,
            title: "Progress",
            subtitle: "Open and done items for this project",
            hint: "↵ open",
            symbol: "checklist",
            accent: .mint,
            action: { [weak self] in self?.onOpenDesk?(.progress) }
        )
        add(
            kind: .action,
            title: "Sticky note",
            subtitle: "One note · send types into the focused terminal",
            hint: "↵ open",
            symbol: "note.text",
            accent: .amber,
            action: { [weak self] in self?.onOpenDesk?(.note) }
        )
        add(
            kind: .action,
            title: "Open browser",
            subtitle: "Research card",
            hint: "↵ open",
            symbol: "safari",
            accent: .cyan,
            action: { [weak self] in self?.onOpenBrowser?() }
        )

        let projects = (projectsProvider?() ?? []).sorted { lhs, rhs in
            if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        for project in projects {
            add(
                kind: .project,
                title: project.name,
                subtitle: project.isCurrent ? "Current project" : "Switch project",
                hint: "↵ switch",
                symbol: "folder.fill",
                accent: .cyan,
                action: { [weak self] in self?.onSwitchProject?(project.id) }
            )
        }

        for provider in providers + [Provider.plainTerminal] {
            add(
                kind: .provider,
                title: "Open \(provider.label)",
                subtitle: "New window · \(provider.command ?? "shell")",
                hint: "↵ open",
                symbol: provider.symbol,
                accent: provider.accent,
                action: { [weak self] in self?.onOpenProvider?(provider) }
            )
        }

        add(
            kind: .action,
            title: "New project…",
            subtitle: "Create a project folder",
            hint: "↵ open",
            symbol: "folder.badge.plus",
            accent: .slate,
            action: { [weak self] in self?.onNewProject?() }
        )
        add(
            kind: .action,
            title: "Open project…",
            subtitle: "Use an existing folder",
            hint: "↵ open",
            symbol: "folder",
            accent: .slate,
            action: { [weak self] in self?.onOpenProject?() }
        )
        add(
            kind: .action,
            title: "Settings",
            subtitle: "Security · Layout · Brightness",
            hint: "↵ open",
            symbol: "gearshape",
            accent: .slate,
            action: { [weak self] in self?.onOpenSettings?() }
        )

        let ranked = FuzzyMatcher.rank(query, in: candidates) { candidate in
            "\(candidate.title) \(candidate.subtitle)"
        }
        results = Array(
            ranked
                .sorted { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.item.order < rhs.item.order
                }
                .map { $0.item }
                .prefix(50)
        )
        selectedIndex = results.isEmpty ? -1 : 0
        headerLabel.stringValue = trimmedQuery.isEmpty ? "COMMAND SEARCH" : "SUGGESTIONS"
        renderRows()
        _ = sizeAndPosition(rowsVisible: rowViews.count)
    }

    private func renderRows() {
        for row in rowViews { row.removeFromSuperview() }
        rowViews.removeAll()

        let visible = Array(results.prefix(Self.maxRows))
        for (index, result) in visible.enumerated() {
            let row = ResultRowView(
                title: result.title,
                subtitle: result.subtitle,
                hint: result.hint,
                symbol: result.symbol,
                accent: result.accent,
                selected: index == selectedIndex
            )
            row.onClick = { [weak self] in self?.execute(index) }
            rowViews.append(row)
            rowsContainer.addSubview(row)
        }
        rowsContainer.setRows(rowViews)
        emptyLabel.isHidden = !visible.isEmpty
        if results.count > Self.maxRows {
            footerLabel.stringValue = "\(Self.maxRows) shown · keep typing to narrow · Return open · ⌘Return send"
        } else {
            footerLabel.stringValue = "Return open · ⌘Return send · Esc close"
        }
        layoutRows()
    }

    private func layoutRows() {
        let count = rowViews.count
        let rowWidth = Self.width - 12
        for (index, row) in rowViews.enumerated() {
            let y = CGFloat(count - 1 - index) * Self.rowH
            row.frame = NSRect(x: 0, y: y, width: rowWidth, height: Self.rowH)
        }
    }

    private func select(_ index: Int) {
        guard results.indices.contains(index), index < Self.maxRows else { return }
        let old = selectedIndex
        selectedIndex = index
        if rowViews.indices.contains(old) { rowViews[old].setSelected(false) }
        if rowViews.indices.contains(index) { rowViews[index].setSelected(true) }
    }

    @discardableResult
    private func sizeAndPosition(rowsVisible: Int) -> Bool {
        let workspaceFrame = workspaceWindowProvider?()?.frame
            ?? workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame)
        guard let workspaceFrame, workspaceFrame.width > 0, workspaceFrame.height > 0 else { return false }

        let anchorFrame = attachedParent?.frame
        let width = min(Self.width, max(480, workspaceFrame.width - 24))
        let visibleRows = max(1, min(rowsVisible, Self.maxRows))
        let height = Self.headerH + CGFloat(visibleRows) * Self.rowH + Self.footerH
        let x = anchorFrame?.minX ?? workspaceFrame.midX - width / 2
        let preferredY = (anchorFrame?.maxY ?? workspaceFrame.minY + 10) + 6
        let y = min(preferredY, workspaceFrame.maxY - height - 12)
        panel.setFrame(NSRect(x: x, y: max(workspaceFrame.minY + 12, y), width: width, height: height), display: false)
        glass.frame = NSRect(origin: .zero, size: NSSize(width: width, height: height))
        layoutRows()
        return true
    }

    // MARK: Dismissal

    private func installDismissObservers() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isPresented else { return event }
            if event.window === self.panel || event.window === self.attachedParent { return event }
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

    private func execute(_ index: Int) {
        guard results.indices.contains(index), index < Self.maxRows else { return }
        let result = results[index]
        hide()
        onCommandSelection?()
        result.action()
    }
}
