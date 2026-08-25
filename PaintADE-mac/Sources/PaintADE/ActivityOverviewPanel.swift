import AppKit
import ObjectiveC

private var deskActionKey: UInt8 = 0

private final class DeskActionTrampoline: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}

private final class ActivityOverviewWindow: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class DeskTabButton: NSButton {
    var page: WorkspaceDeskPage = .team
}

private final class DeskTextField: NSTextField {
    var onChange: ((String) -> Void)?

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        onChange?(stringValue)
    }
}

private final class FlippedDeskView: NSView {
    override var isFlipped: Bool { true }
}

private enum DeskSurface {
    static var fill: NSColor {
        Theme.appearance == .light
            ? NSColor.black.withAlphaComponent(0.045)
            : NSColor.white.withAlphaComponent(0.05)
    }

    static var hoverFill: NSColor {
        Theme.appearance == .light
            ? NSColor.black.withAlphaComponent(0.075)
            : NSColor.white.withAlphaComponent(0.09)
    }

    static var selectedFill: NSColor {
        Theme.cursor.withAlphaComponent(0.16)
    }
}

/// Mission Control: a movable map of the canvas (Team) and shared notes.
/// Progress remains a command-only checklist. Sticky note stays its own panel.
final class ActivityOverviewPanel: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let glass: GlassSurface
    private var isPresented = false
    private var wantsPresentation = false
    private var outsideClickMonitor: Any?
    private var keyDownMonitor: Any?
    private var workspaceFrameResolver = WorkspaceFrameResolver()
    private weak var attachedParent: NSWindow?
    private var currentPage: WorkspaceDeskPage = .team
    private var memoryQuery = ""
    private var memoryDraft = ""
    private var selectedMemoryID: String?
    private var progressDraft = ""
    private var hasCustomPosition = false
    private var applyingAnchor = false
    private var restoreMemorySearchFocus = false
    private weak var memorySearchField: NSTextField?

    var overviewProvider: (() -> WorkspaceActivityOverview)?
    var deskProvider: (() -> WorkspaceDeskSnapshot)?
    var onDeskAction: ((WorkspaceDeskAction) -> String?)?
    var onFocusAgent: ((String) -> Void)?
    var screenProvider: (() -> NSScreen?)?
    /// Explicit Board compatibility snapshot, kept separate from peer rows.
    var boardSnapshotProvider: (() -> BoardSnapshot?)?

    private static let width: CGFloat = 480
    private static let maxHeight: CGFloat = 560
    private static let minHeight: CGFloat = 200
    private static let chromeInset: CGFloat = 16
    private static let tabPages: [WorkspaceDeskPage] = [.team, .memory]

    override init() {
        panel = ActivityOverviewWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 280),
            styleMask: [.borderless, .titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        glass = Theme.makeGlass(cornerRadius: 18, tintAlpha: max(Theme.glassAlphaPopup, 0.58))
        super.init()

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.delegate = self
        panel.setAccessibilityElement(true)
        panel.setAccessibilityLabel("PaintADE Mission Control")
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.contentView = glass
    }

    deinit {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let keyDownMonitor { NSEvent.removeMonitor(keyDownMonitor) }
    }

    var isVisible: Bool { isPresented }

    func attach(to parent: NSWindow?) {
        if let parent,
           attachedParent === parent,
           parent.childWindows?.contains(where: { $0 === panel }) == true {
            return
        }
        if attachedParent !== parent {
            hasCustomPosition = false
        }
        if parent == nil, attachedParent == nil { return }
        let wasVisible = panel.isVisible
        attachedParent?.removeChildWindow(panel)
        attachedParent = parent
        parent?.addChildWindow(panel, ordered: .above)
        guard isPresented && wasVisible else {
            panel.orderOut(nil)
            return
        }
        panel.orderFront(nil)
    }

    func toggle() {
        if isPresented || wantsPresentation { hide() } else { show() }
    }

    func show(page: WorkspaceDeskPage = .team) {
        if page == .note {
            _ = onDeskAction?(.openSticky)
            return
        }
        currentPage = page
        wantsPresentation = true
        guard rebuild() else {
            // Closing Settings can briefly leave AppKit without a published
            // workspace screen. Keep the user's explicit request alive and
            // retry on the next run-loop turn instead of silently consuming it.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wantsPresentation, !self.isPresented else { return }
                guard self.rebuild() else {
                    self.wantsPresentation = false
                    return
                }
                self.presentAnchored()
            }
            return
        }
        presentAnchored()
    }

    func hide() {
        guard isPresented || wantsPresentation else { return }
        wantsPresentation = false
        hasCustomPosition = false
        restoreMemorySearchFocus = false
        memorySearchField = nil
        guard isPresented else { return }
        isPresented = false
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
            self.keyDownMonitor = nil
        }
        panel.orderOut(nil)
        panel.alphaValue = 0
    }

    func refreshIfVisible() {
        guard isPresented else { return }
        if panel.firstResponder is NSTextView || panel.firstResponder is NSTextField {
            return
        }
        _ = rebuild()
    }

    func reanchorWorkspace() {
        guard wantsPresentation, rebuild() else { return }
        if !isPresented { presentAnchored() }
        else { bringToFront() }
    }

    /// Agent cards are siblings of this panel under the same PaintADE
    /// background window. Re-adding the panel above those siblings keeps the
    /// overview interactive after a card becomes key or a Space transition
    /// reorders the child-window stack.
    func bringToFront() {
        guard isPresented, panel.isVisible else { return }
        let frame = panel.frame
        if let parent = attachedParent {
            parent.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        applyingAnchor = true
        panel.setFrame(frame, display: true)
        applyingAnchor = false
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func windowDidMove(_ notification: Notification) {
        if !applyingAnchor { hasCustomPosition = true }
    }

    private func presentAnchored() {
        isPresented = true
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        bringToFront()
        Theme.animate(duration: 0.14, timingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in
            self?.panel.animator().alphaValue = 1
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPresented else { return }
            self.installDismissMonitor()
        }
    }

    @discardableResult
    private func rebuild() -> Bool {
        glass.clearContent()
        memorySearchField = nil
        let overview = overviewProvider?() ?? WorkspaceActivityOverview(agents: [], messages: [], browsers: [])
        let desk = deskProvider?() ?? .empty
        let innerWidth = Self.width - (Self.chromeInset * 2)

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(
            top: 14,
            left: Self.chromeInset,
            bottom: Self.chromeInset,
            right: Self.chromeInset
        )
        root.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(root)

        let header = makeHeader(desk: desk)
        root.addArrangedSubview(header)
        root.addArrangedSubview(makeTabBar(width: innerWidth))

        let page = NSStackView()
        page.orientation = .vertical
        page.alignment = .leading
        page.spacing = 10
        page.translatesAutoresizingMaskIntoConstraints = false

        switch currentPage {
        case .team, .note:
            addTeamPage(to: page, overview: overview, desk: desk, width: innerWidth)
        case .memory:
            addMemoryPage(to: page, desk: desk, width: innerWidth)
        case .progress:
            addProgressPage(to: page, desk: desk, width: innerWidth)
        }

        for view in page.arrangedSubviews {
            view.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        }
        page.setFrameSize(NSSize(width: innerWidth, height: 10_000))
        page.layoutSubtreeIfNeeded()
        let pageHeight = max(1, page.fittingSize.height)

        let chromeHeight: CGFloat = 126
        let idealHeight = chromeHeight + pageHeight
        let targetHeight = min(Self.maxHeight, max(Self.minHeight, idealHeight))
        let scrollHeight = max(80, targetHeight - chromeHeight)

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.backgroundColor = .clear
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = pageHeight > scrollHeight + 1
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addArrangedSubview(scroll)

        let document = FlippedDeskView(frame: NSRect(x: 0, y: 0, width: innerWidth, height: pageHeight))
        page.translatesAutoresizingMaskIntoConstraints = true
        page.frame = NSRect(x: 0, y: 0, width: innerWidth, height: pageHeight)
        page.autoresizingMask = [.width]
        document.addSubview(page)
        scroll.documentView = document

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: glass.topAnchor),
            root.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
            header.widthAnchor.constraint(equalToConstant: innerWidth),
            scroll.widthAnchor.constraint(equalToConstant: innerWidth),
            scroll.heightAnchor.constraint(equalToConstant: scrollHeight),
        ])
        for view in root.arrangedSubviews where view !== header && view !== scroll {
            view.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        }

        let candidateFrame = screenProvider?()?.visibleFrame
            ?? attachedParent?.screen?.visibleFrame
            ?? attachedParent?.frame
        guard let screen = workspaceFrameResolver.resolve(candidateFrame) else {
            return false
        }
        applyFrame(width: Self.width, height: targetHeight, on: screen)
        restoreSearchFocusIfNeeded()
        return true
    }

    private func applyFrame(width: CGFloat, height: CGFloat, on screen: NSRect) {
        applyingAnchor = true
        defer { applyingAnchor = false }
        if hasCustomPosition {
            var frame = panel.frame
            let top = frame.maxY
            frame.size = NSSize(width: width, height: height)
            frame.origin.y = top - height
            let minX = screen.minX + 12
            let maxX = screen.maxX - width - 12
            let minY = screen.minY + 24
            let maxY = screen.maxY - height - 24
            frame.origin.x = min(max(frame.origin.x, minX), max(minX, maxX))
            frame.origin.y = min(max(frame.origin.y, minY), max(minY, maxY))
            panel.setFrame(frame, display: false)
        } else {
            let x = screen.maxX - width - 24
            let y = screen.maxY - height - 72
            panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: false)
        }
    }

    private func restoreSearchFocusIfNeeded() {
        guard restoreMemorySearchFocus, let field = memorySearchField else {
            restoreMemorySearchFocus = false
            return
        }
        restoreMemorySearchFocus = false
        panel.makeFirstResponder(field)
        let end = (field.stringValue as NSString).length
        field.currentEditor()?.selectedRange = NSRange(location: end, length: 0)
    }

    // MARK: Pages

    private func addTeamPage(
        to root: NSStackView,
        overview: WorkspaceActivityOverview,
        desk: WorkspaceDeskSnapshot,
        width: CGFloat
    ) {
        if overview.agents.isEmpty {
            root.addArrangedSubview(makeEmptyState(
                symbol: "person.2",
                title: "No agents on this page",
                detail: "Start one from the command dock or +.",
                width: width
            ))
        } else {
            let visibleAgents = Array(overview.agents.prefix(8))
            for agent in visibleAgents {
                root.addArrangedSubview(makeAgentRow(agent, width: width))
            }
            if overview.agents.count > visibleAgents.count {
                root.addArrangedSubview(makeOverflowRow("+ \(overview.agents.count - visibleAgents.count) more on the canvas"))
            }
        }

        if let board = boardSnapshotProvider?(), !board.workers.isEmpty {
            root.addArrangedSubview(sectionLabel("Board compatibility"))
            for worker in board.workers.prefix(6) {
                root.addArrangedSubview(makeBoardWorkerRow(worker, width: width))
            }
        }

        if !overview.browsers.isEmpty {
            for browser in overview.browsers.prefix(4) {
                root.addArrangedSubview(makeBrowserRow(browser, width: width))
            }
        }
    }

    private func addMemoryPage(
        to root: NSStackView,
        desk: WorkspaceDeskSnapshot,
        width: CGFloat
    ) {
        root.addArrangedSubview(makeSearchField(
            placeholder: "New note",
            text: memoryDraft,
            role: .addNote
        ))

        if desk.memoryUnavailable {
            root.addArrangedSubview(makeEmptyState(
                symbol: "exclamationmark.triangle",
                title: "Notes unavailable",
                detail: "Shared notes could not be loaded right now.",
                width: width
            ))
            return
        }

        let query = memoryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = PeerMemoryIndex.matches(desk.memory, query: query)
        if desk.memory.count >= 6 || !query.isEmpty {
            root.addArrangedSubview(makeSearchField(
                placeholder: "Search",
                text: memoryQuery,
                role: .searchNotes
            ))
        }

        if matches.isEmpty {
            root.addArrangedSubview(makeCaption(
                query.isEmpty ? "Notes stay here after terminals close." : "No matching notes.",
                width: width
            ))
            return
        }

        let visible = Array(matches.prefix(12))
        for entry in visible {
            let selected = entry.id == selectedMemoryID
            root.addArrangedSubview(makeMemoryRow(entry, selected: selected, width: width))
            if selected {
                root.addArrangedSubview(makeMemoryBody(entry, width: width))
            }
        }
        if matches.count > visible.count {
            root.addArrangedSubview(makeOverflowRow("+ \(matches.count - visible.count) more — search to narrow"))
        }
    }

    private func addProgressPage(to root: NSStackView, desk: WorkspaceDeskSnapshot, width: CGFloat) {
        root.addArrangedSubview(makeSearchField(
            placeholder: "New item",
            text: progressDraft,
            role: .addProgress
        ))
        if desk.progress.items.isEmpty {
            root.addArrangedSubview(makeCaption("No checklist items on this page.", width: width))
            return
        }
        for item in desk.progress.openItems.prefix(12) {
            root.addArrangedSubview(makeProgressRow(item, width: width))
        }
        for item in desk.progress.doneItems.prefix(8) {
            root.addArrangedSubview(makeProgressRow(item, width: width))
        }
    }

    // MARK: Chrome

    private func makeHeader(desk: WorkspaceDeskSnapshot) -> NSView {
        let row = NSView(frame: .zero)
        let title = NSTextField(labelWithString: headerTitle)
        title.font = NSFont.systemFont(ofSize: 18, weight: .semibold)
        title.textColor = Theme.text
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)

        let subtitle = NSTextField(wrappingLabelWithString: desk.projectName)
        subtitle.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        subtitle.textColor = Theme.text.withAlphaComponent(0.58)
        subtitle.preferredMaxLayoutWidth = Self.width - 72
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(subtitle)

        let close = NSButton(title: "", target: self, action: #selector(closeClicked))
        close.isBordered = false
        close.bezelStyle = .regularSquare
        close.contentTintColor = Theme.text.withAlphaComponent(0.5)
        close.toolTip = "Close"
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        close.setAccessibilityLabel("Close Mission Control")
        close.setAccessibilityHelp("Close the Mission Control panel")
        close.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(close)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 52),
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            title.topAnchor.constraint(equalTo: row.topAnchor, constant: 2),
            title.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -12),
            close.topAnchor.constraint(equalTo: row.topAnchor),
            close.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            close.widthAnchor.constraint(equalToConstant: 28),
            close.heightAnchor.constraint(equalToConstant: 28),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 3),
            subtitle.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -12),
        ])
        return row
    }

    private var headerTitle: String {
        switch currentPage {
        case .team, .note: return "Mission Control"
        case .memory: return "Notes"
        case .progress: return "Checklist"
        }
    }

    private func makeTabBar(width: CGFloat) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 4
        row.distribution = .fillEqually
        row.alignment = .centerY
        for page in Self.tabPages {
            let tab = makeTabButton(page)
            row.addArrangedSubview(tab)
        }
        row.heightAnchor.constraint(equalToConstant: 34).isActive = true
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        return row
    }

    private func makeTabButton(_ page: WorkspaceDeskPage) -> DeskTabButton {
        let selected = page == currentPage
        let tab = DeskTabButton(title: "", target: self, action: #selector(selectDeskPage(_:)))
        tab.page = page
        tab.isBordered = false
        tab.bezelStyle = .regularSquare
        tab.wantsLayer = true
        tab.layer?.cornerRadius = 8
        tab.layer?.backgroundColor = selected
            ? DeskSurface.selectedFill.cgColor
            : DeskSurface.fill.cgColor
        tab.contentTintColor = .clear
        tab.setAccessibilityRole(.button)
        tab.setAccessibilityLabel(page.title)
        tab.setAccessibilityHelp(page.help)
        tab.setAccessibilityValue(selected ? "Selected" : "Not selected")
        tab.heightAnchor.constraint(equalToConstant: 34).isActive = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: page.title)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        icon.contentTintColor = selected ? Theme.cursor : Theme.text.withAlphaComponent(0.52)
        icon.translatesAutoresizingMaskIntoConstraints = false
        tab.addSubview(icon)

        let label = NSTextField(labelWithString: page.title)
        label.font = NSFont.systemFont(ofSize: 12, weight: selected ? .semibold : .medium)
        label.textColor = selected
            ? Theme.text.withAlphaComponent(0.95)
            : Theme.text.withAlphaComponent(0.62)
        label.translatesAutoresizingMaskIntoConstraints = false
        tab.addSubview(label)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: tab.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: tab.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.centerYAnchor.constraint(equalTo: tab.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: tab.trailingAnchor, constant: -8),
        ])
        return tab
    }

    // MARK: Rows

    private func makeAgentRow(_ agent: WorkspaceActivityOverview.Agent, width: CGFloat) -> NSView {
        let status = agent.cardStatus.primary
        return makeItemRow(
            title: agent.name,
            subtitle: "\(agent.provider.label) · \(status.title)",
            trailing: status.title,
            color: statusColor(for: status.tone),
            symbol: agent.provider.symbol,
            accessibilityLabel: "\(agent.name), \(status.title), \(status.detail), focus",
            help: "Focus this agent",
            width: width
        ) { [weak self] in
            self?.hide()
            self?.onFocusAgent?(agent.name)
        }
    }

    private func makeMemoryRow(
        _ entry: PeerMemoryEntry,
        selected: Bool,
        width: CGFloat
    ) -> NSView {
        let title = WorkspaceDesk.displayTitle(forKey: entry.key)
        return makeItemRow(
            title: title,
            subtitle: notePreview(entry),
            trailing: "",
            color: Theme.textDim,
            symbol: "square.stack",
            selected: selected,
            accessibilityLabel: title,
            help: "Show this note",
            width: width,
            accessories: [
                makeIconButton(
                    symbol: "trash",
                    label: "Delete note",
                    color: Accent.red.color.withAlphaComponent(0.85)
                ) { [weak self] in
                    _ = self?.onDeskAction?(.deleteMemory(entry.id))
                    if self?.selectedMemoryID == entry.id { self?.selectedMemoryID = nil }
                    _ = self?.rebuild()
                },
            ]
        ) { [weak self] in
            self?.selectedMemoryID = self?.selectedMemoryID == entry.id ? nil : entry.id
            _ = self?.rebuild()
        }
    }

    private func notePreview(_ entry: PeerMemoryEntry) -> String {
        let body = entry.value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return truncated(body, at: 88)
    }

    private func makeProgressRow(_ item: ProgressItem, width: CGFloat) -> NSView {
        makeItemRow(
            title: item.text,
            subtitle: "",
            trailing: item.done ? "Done" : "Open",
            color: item.done ? Accent.mint.color : Accent.cyan.color,
            symbol: item.done ? "checkmark.square" : "square",
            accessibilityLabel: "\(item.text), \(item.done ? "done" : "open")",
            help: "Mark this item \(item.done ? "open" : "done")",
            width: width,
            accessories: [
                makeIconButton(
                    symbol: "trash",
                    label: "Delete item",
                    color: Accent.red.color.withAlphaComponent(0.85)
                ) { [weak self] in
                    _ = self?.onDeskAction?(.removeProgress(item.id))
                    _ = self?.rebuild()
                },
            ]
        ) { [weak self] in
            _ = self?.onDeskAction?(.toggleProgress(item.id))
            _ = self?.rebuild()
        }
    }

    private func makeBoardWorkerRow(_ worker: BoardWorker, width: CGFloat) -> NSView {
        let trailing: String
        let color: NSColor
        if worker.closed {
            trailing = "Closed"
            color = Theme.textDim
        } else if worker.isStale {
            trailing = "Stalled"
            color = Accent.amber.color
        } else if worker.state == .working {
            trailing = "Working"
            color = Accent.cyan.color
        } else {
            trailing = "Ready"
            color = Theme.textDim
        }
        let detail: String
        if let a = worker.assignment {
            detail = truncated(a.text, at: 52)
        } else if let r = worker.lastResult {
            detail = truncated(r.text, at: 52)
        } else {
            detail = worker.providerID
        }
        return makeItemRow(
            title: worker.name,
            subtitle: detail,
            trailing: trailing,
            color: color,
            symbol: "rectangle.split.3x1",
            accessibilityLabel: "\(worker.name), \(trailing)",
            help: "Focus this Board compatibility worker",
            width: width
        ) { [weak self] in
            self?.hide()
            self?.onFocusAgent?(worker.name)
        }
    }

    private func makeBrowserRow(_ browser: WorkspaceActivityOverview.Browser, width: CGFloat) -> NSView {
        let host = browser.url.host ?? browser.url.absoluteString
        let source = browser.sourceName.map { "from \($0)" } ?? "Research card"
        return makeItemRow(
            title: truncated(browser.title, at: 52),
            subtitle: "\(source) · \(host)",
            trailing: "Browser",
            color: Accent.cyan.color,
            symbol: "safari",
            interactive: false,
            accessibilityLabel: browser.title,
            help: host,
            width: width
        )
    }

    private func makeMemoryBody(_ entry: PeerMemoryEntry, width: CGFloat) -> NSView {
        let card = NSView(frame: .zero)
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.backgroundColor = DeskSurface.fill.cgColor
        card.translatesAutoresizingMaskIntoConstraints = false
        let bodyText = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = bodyText.count > 480 ? String(bodyText.prefix(480)) + "…" : bodyText
        let body = NSTextField(wrappingLabelWithString: clipped.isEmpty ? "This note has no text." : clipped)
        body.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        body.textColor = Theme.text.withAlphaComponent(0.88)
        body.preferredMaxLayoutWidth = width - 24
        body.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(body)
        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.group)
        card.setAccessibilityLabel(clipped)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            body.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            body.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            body.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
        ])
        return card
    }

    private func makeItemRow(
        title: String,
        subtitle: String,
        trailing: String,
        color: NSColor,
        symbol: String,
        selected: Bool = false,
        interactive: Bool = true,
        accessibilityLabel: String,
        help: String,
        width _: CGFloat,
        accessories: [NSView] = [],
        action: (() -> Void)? = nil
    ) -> NSView {
        let row = NSView(frame: .zero)
        row.wantsLayer = true
        row.layer?.cornerRadius = 9
        row.layer?.backgroundColor = selected ? DeskSurface.selectedFill.cgColor : NSColor.clear.cgColor
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 44).isActive = true

        let button = NSButton(title: "", target: nil, action: nil)
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.contentTintColor = .clear
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(interactive ? .button : .group)
        button.setAccessibilityLabel(accessibilityLabel)
        button.setAccessibilityHelp(help)
        button.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(button)
        if interactive, let action {
            installAction(button, action: action)
        }

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        icon.contentTintColor = color.withAlphaComponent(0.92)
        icon.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(icon)

        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.textColor = Theme.text.withAlphaComponent(0.94)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(label)

        let detail = NSTextField(labelWithString: subtitle)
        detail.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detail.textColor = Theme.text.withAlphaComponent(0.52)
        detail.lineBreakMode = .byTruncatingTail
        detail.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(detail)

        let accessoryStack = NSStackView()
        accessoryStack.orientation = .horizontal
        accessoryStack.spacing = 2
        accessoryStack.alignment = .centerY
        accessoryStack.translatesAutoresizingMaskIntoConstraints = false
        for accessory in accessories {
            accessoryStack.addArrangedSubview(accessory)
        }
        if !trailing.isEmpty {
            let state = NSTextField(labelWithString: trailing)
            state.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
            state.textColor = color.withAlphaComponent(0.9)
            state.alignment = .right
            accessoryStack.addArrangedSubview(state)
        }
        row.addSubview(accessoryStack)

        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            button.topAnchor.constraint(equalTo: row.topAnchor),
            button.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            button.trailingAnchor.constraint(equalTo: accessoryStack.leadingAnchor, constant: -4),
            icon.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.topAnchor.constraint(equalTo: button.topAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: button.trailingAnchor, constant: -8),
            detail.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            detail.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -6),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: button.trailingAnchor, constant: -8),
            accessoryStack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -6),
            accessoryStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    private func makeEmptyState(symbol: String, title: String, detail: String, width: CGFloat) -> NSView {
        let box = NSView(frame: .zero)
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = DeskSurface.fill.cgColor
        box.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        icon.contentTintColor = Theme.text.withAlphaComponent(0.42)
        icon.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(icon)

        let heading = NSTextField(labelWithString: title)
        heading.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        heading.textColor = Theme.text.withAlphaComponent(0.9)
        heading.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(heading)

        let body = NSTextField(wrappingLabelWithString: detail)
        body.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        body.textColor = Theme.text.withAlphaComponent(0.55)
        body.preferredMaxLayoutWidth = width - 56
        body.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(body)

        box.setAccessibilityElement(true)
        box.setAccessibilityRole(.group)
        box.setAccessibilityLabel("\(title). \(detail)")

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            icon.topAnchor.constraint(equalTo: box.topAnchor, constant: 14),
            icon.widthAnchor.constraint(equalToConstant: 20),
            heading.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            heading.topAnchor.constraint(equalTo: box.topAnchor, constant: 13),
            heading.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            body.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            body.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 3),
            body.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -14),
        ])
        return box
    }

    private enum DeskFieldRole {
        case searchNotes
        case addNote
        case addProgress
    }

    private func makeSearchField(
        placeholder: String,
        text: String,
        role: DeskFieldRole
    ) -> NSView {
        let well = NSView(frame: .zero)
        well.wantsLayer = true
        well.layer?.cornerRadius = 8
        well.layer?.backgroundColor = DeskSurface.fill.cgColor
        well.translatesAutoresizingMaskIntoConstraints = false
        well.heightAnchor.constraint(equalToConstant: 32).isActive = true

        let field = DeskTextField(string: text)
        field.placeholderString = placeholder
        field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        field.textColor = Theme.text
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.target = self
        switch role {
        case .searchNotes: field.action = #selector(memoryQueryChanged(_:))
        case .addNote: field.action = #selector(addMemoryClicked)
        case .addProgress: field.action = #selector(addProgressClicked)
        }
        field.setAccessibilityLabel(placeholder)
        field.translatesAutoresizingMaskIntoConstraints = false
        well.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 10),
            field.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -10),
            field.centerYAnchor.constraint(equalTo: well.centerYAnchor),
            field.heightAnchor.constraint(equalToConstant: 22),
        ])
        switch role {
        case .searchNotes:
            memorySearchField = field
            field.onChange = { [weak self] value in
                guard let self else { return }
                self.memoryQuery = value
                self.restoreMemorySearchFocus = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isPresented else { return }
                    _ = self.rebuild()
                }
            }
        case .addNote:
            field.onChange = { [weak self] value in self?.memoryDraft = value }
        case .addProgress:
            field.onChange = { [weak self] value in self?.progressDraft = value }
        }
        return well
    }

    private func makeCaption(_ text: String, width: CGFloat) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        label.textColor = Theme.text.withAlphaComponent(0.58)
        label.preferredMaxLayoutWidth = width
        return label
    }

    private func sectionLabel(_ text: String, count: Int? = nil) -> NSTextField {
        let title = count.map { "\(text)  ·  \($0)" } ?? text
        let label = NSTextField(labelWithString: title.uppercased())
        label.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        label.textColor = Theme.text.withAlphaComponent(0.45)
        return label
    }

    private func makeOverflowRow(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        label.textColor = Theme.text.withAlphaComponent(0.45)
        label.alignment = .right
        return label
    }

    private func makeIconButton(
        symbol: String,
        label: String,
        color: NSColor,
        action: @escaping () -> Void
    ) -> NSButton {
        let button = NSButton(title: "", target: nil, action: nil)
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        button.contentTintColor = color
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 22).isActive = true
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
        installAction(button, action: action)
        return button
    }

    private func installAction(_ button: NSButton, action: @escaping () -> Void) {
        let trampoline = DeskActionTrampoline(action)
        button.target = trampoline
        button.action = #selector(DeskActionTrampoline.fire)
        objc_setAssociatedObject(button, &deskActionKey, trampoline, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func statusColor(for tone: AgentCardStatusTone) -> NSColor {
        switch tone {
        case .starting: return Accent.amber.color
        case .ready: return Theme.textDim
        case .queued: return Accent.blue.color
        case .delivered: return Accent.cyan.color
        case .processing: return Accent.purple.color
        case .complete: return Accent.mint.color
        case .warning: return Accent.amber.color
        case .failed: return Accent.red.color
        }
    }

    private func truncated(_ text: String, at limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    // MARK: Actions

    @objc private func closeClicked() {
        hide()
    }

    @objc private func selectDeskPage(_ sender: DeskTabButton) {
        currentPage = sender.page
        _ = rebuild()
    }

    @objc private func memoryQueryChanged(_ sender: NSTextField) {
        memoryQuery = sender.stringValue
        restoreMemorySearchFocus = true
        _ = rebuild()
    }

    @objc private func addMemoryClicked(_ sender: NSTextField) {
        let text = sender.stringValue
        memoryDraft = ""
        _ = onDeskAction?(.addMemory(text))
        _ = rebuild()
    }

    @objc private func addProgressClicked(_ sender: NSTextField) {
        let text = sender.stringValue
        progressDraft = ""
        _ = onDeskAction?(.addProgress(text))
        _ = rebuild()
    }

    private func installDismissMonitor() {
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, self.isPresented else { return event }
                let eventScreenPoint = event.window?.convertPoint(toScreen: event.locationInWindow)
                    ?? NSEvent.mouseLocation
                guard event.window !== self.panel,
                      !self.panel.frame.contains(eventScreenPoint) else { return event }
                self.hide()
                return event
            }
        }
        if keyDownMonitor == nil {
            keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isPresented else { return event }
                guard event.keyCode == 53 else { return event }
                guard event.window === self.panel else { return event }
                self.hide()
                return nil
            }
        }
    }
}
