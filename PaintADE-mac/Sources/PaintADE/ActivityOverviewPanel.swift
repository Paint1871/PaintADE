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

private final class ActivityRowButton: NSButton {
    var agentName: String?
    var progressID: String?
    var memoryID: String?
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

/// Mission Control: the workspace map plus thin Memory / Progress / Note
/// surfaces. Peer delivery stays on the existing user-terminal path.
final class ActivityOverviewPanel {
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
    private var selectedMemoryID: String?
    private var progressDraft = ""

    var overviewProvider: (() -> WorkspaceActivityOverview)?
    var deskProvider: (() -> WorkspaceDeskSnapshot)?
    var onDeskAction: ((WorkspaceDeskAction) -> String?)?
    var onFocusAgent: ((String) -> Void)?
    var screenProvider: (() -> NSScreen?)?
    /// Newest-first audit trail — rendered compactly as "Ereignisse".
    var auditProvider: (() -> [AuditEvent])?
    /// Explicit Board compatibility snapshot, kept separate from peer rows.
    var boardSnapshotProvider: (() -> BoardSnapshot?)?

    private static let width: CGFloat = 500
    private static let maxHeight: CGFloat = 580

    init() {
        panel = ActivityOverviewWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 180),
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
        panel.becomesKeyOnlyIfNeeded = false
        panel.setAccessibilityElement(true)
        panel.setAccessibilityLabel("PaintADE Mission Control")

        glass = Theme.makeGlass(cornerRadius: 12, tintAlpha: Theme.glassAlphaPopup)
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
    /// read-only overview interactive after a card becomes key or a Space
    /// transition reorders the child-window stack.
    func bringToFront() {
        guard isPresented, panel.isVisible else { return }
        let frame = panel.frame
        if let parent = attachedParent {
            parent.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func presentAnchored() {
        isPresented = true
        panel.alphaValue = 0
        // The panel is not visible yet, so `bringToFront()` cannot reorder it
        // until AppKit has put it into the child-window stack once.
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        bringToFront()
        Theme.animate(duration: 0.12, timingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in
            self?.panel.animator().alphaValue = 1
        }
        // Do not let the click that opened the panel immediately count as an
        // outside click. Settings uses the same deferred-install boundary.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPresented else { return }
            self.installDismissMonitor()
        }
    }

    @discardableResult
    private func rebuild() -> Bool {
        glass.clearContent()
        let overview = overviewProvider?() ?? WorkspaceActivityOverview(agents: [], messages: [], browsers: [])
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 14, left: 15, bottom: 14, right: 15)
        root.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(root)

        let desk = deskProvider?() ?? .empty
        let header = makeHeader(
            agentCount: overview.agents.count,
            messageCount: overview.messages.filter { !$0.status.isTerminal }.count,
            messagesUnavailable: overview.messagesUnavailable,
            memoryCount: overview.memoryCount,
            progressOpenCount: overview.progressOpenCount
        )
        root.addArrangedSubview(header)
        root.addArrangedSubview(makeTabBar())
        root.addArrangedSubview(divider())

        switch currentPage {
        case .team:
            addTeamPage(to: root, overview: overview, desk: desk)
        case .memory:
            addMemoryPage(to: root, desk: desk)
        case .progress:
            addProgressPage(to: root, desk: desk)
        case .note:
            addNotePage(to: root, desk: desk)
        }

        if currentPage == .team, let board = boardSnapshotProvider?(), !board.workers.isEmpty {
            var leadBits: [String] = []
            if let n = board.leadName { leadBits.append("compatibility lead \(n)") }
            switch board.leadWakeState {
            case .written: leadBits.append("wake ok")
            case .queued: leadBits.append("wake pending")
            case .failed: leadBits.append("wake failed")
            case .none: break
            }
            let lead = leadBits.isEmpty ? "" : " · " + leadBits.joined(separator: " · ")
            root.addArrangedSubview(sectionLabel("BOARD COMPATIBILITY · OPTIONAL\(lead)"))
            let visible = Array(board.workers.prefix(8))
            for worker in visible {
                root.addArrangedSubview(makeBoardWorkerRow(worker))
            }
            if board.workers.count > visible.count {
                root.addArrangedSubview(makeOverflowRow("+ \(board.workers.count - visible.count) more Board compatibility workers"))
            }
        }

        if currentPage == .team, !overview.browsers.isEmpty {
            root.addArrangedSubview(sectionLabel("RESEARCH"))
            for browser in overview.browsers.prefix(3) {
                root.addArrangedSubview(makeBrowserRow(browser))
            }
        }

        if currentPage == .team {
            let events = (auditProvider?() ?? []).prefix(6)
            if !events.isEmpty {
                root.addArrangedSubview(sectionLabel("EVENTS"))
                for event in events {
                    root.addArrangedSubview(makeAuditRow(event))
                }
            }
        }

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: glass.topAnchor),
            root.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
            header.widthAnchor.constraint(equalTo: root.widthAnchor),
        ])
        for view in root.arrangedSubviews where view !== header {
            view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        glass.layoutSubtreeIfNeeded()
        let targetHeight = min(Self.maxHeight, max(118, root.fittingSize.height))
        // The background window is the authoritative workspace anchor. During
        // a child-panel handoff AppKit can transiently report no NSScreen even
        // though that anchor still has a valid frame; using it avoids dropping
        // an explicit overview request or jumping to the primary monitor.
        let candidateFrame = screenProvider?()?.visibleFrame
            ?? attachedParent?.screen?.visibleFrame
            ?? attachedParent?.frame
        guard let screen = workspaceFrameResolver.resolve(candidateFrame) else {
            return false
        }
        let x = screen.maxX - Self.width - 24
        let y = screen.maxY - targetHeight - 72
        panel.setFrame(NSRect(x: x, y: y, width: Self.width, height: targetHeight), display: false)
        return true
    }

    private func addTeamPage(
        to root: NSStackView,
        overview: WorkspaceActivityOverview,
        desk: WorkspaceDeskSnapshot
    ) {
        root.addArrangedSubview(makeDeskStrip(desk))

        if overview.agents.isEmpty {
            root.addArrangedSubview(makeEmptyRow("No active agents yet."))
        } else {
            root.addArrangedSubview(sectionLabel("TEAM"))
            let visibleAgents = Array(overview.agents.prefix(6))
            for agent in visibleAgents {
                root.addArrangedSubview(makeAgentRow(agent))
            }
            if overview.agents.count > visibleAgents.count {
                root.addArrangedSubview(makeOverflowRow("+ \(overview.agents.count - visibleAgents.count) more cards on the canvas"))
            }
        }

        if overview.messagesUnavailable {
            root.addArrangedSubview(sectionLabel("RECENT PEER MESSAGES"))
            root.addArrangedSubview(makeEmptyRow("Peer message history is temporarily unavailable."))
        } else {
            let recentMessages = Array(overview.messages.prefix(6))
            if !recentMessages.isEmpty {
                root.addArrangedSubview(sectionLabel("RECENT PEER MESSAGES"))
                for message in recentMessages {
                    root.addArrangedSubview(makePeerMessageRow(message))
                }
            }
        }
    }

    private func addMemoryPage(to root: NSStackView, desk: WorkspaceDeskSnapshot) {
        root.addArrangedSubview(makeSearchField(placeholder: "Search memory", text: memoryQuery, action: #selector(memoryQueryChanged(_:))))
        if desk.memoryUnavailable {
            root.addArrangedSubview(makeEmptyRow("Shared memory is temporarily unavailable."))
            return
        }
        let query = memoryQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches = desk.memory.filter { entry in
            guard !query.isEmpty else { return true }
            return entry.key.lowercased().contains(query)
                || entry.value.lowercased().contains(query)
                || entry.authorName.lowercased().contains(query)
                || entry.scope.rawValue.contains(query)
        }
        if matches.isEmpty {
            root.addArrangedSubview(makeEmptyRow(query.isEmpty ? "No shared memory yet." : "No memory matches that search."))
            return
        }
        root.addArrangedSubview(sectionLabel("BRAIN · \(matches.count)"))
        let visible = Array(matches.prefix(8))
        for entry in visible {
            root.addArrangedSubview(makeMemoryRow(entry, pinned: desk.pinnedIDs.contains(entry.id)))
        }
        if matches.count > visible.count {
            root.addArrangedSubview(makeOverflowRow("+ \(matches.count - visible.count) more — narrow the search"))
        }
        if let selected = matches.first(where: { $0.id == selectedMemoryID }) ?? visible.first {
            selectedMemoryID = selected.id
            root.addArrangedSubview(sectionLabel("ENTRY · \(selected.scope.rawValue.uppercased())"))
            root.addArrangedSubview(makeWrappingRow(selected.value, limit: 420))
        }
    }

    private func addProgressPage(to root: NSStackView, desk: WorkspaceDeskSnapshot) {
        root.addArrangedSubview(makeEmptyRow("\(desk.projectName) · \(desk.progress.openCount) open · \(desk.progress.doneCount) done"))
        root.addArrangedSubview(makeSearchField(placeholder: "Add an open item", text: progressDraft, action: #selector(progressDraftChanged(_:)), commit: #selector(addProgressClicked)))
        if desk.progress.items.isEmpty {
            root.addArrangedSubview(makeEmptyRow("Nothing on this project page yet."))
            return
        }
        if !desk.progress.openItems.isEmpty {
            root.addArrangedSubview(sectionLabel("OPEN"))
            for item in desk.progress.openItems.prefix(12) {
                root.addArrangedSubview(makeProgressRow(item))
            }
        }
        if !desk.progress.doneItems.isEmpty {
            root.addArrangedSubview(sectionLabel("DONE"))
            for item in desk.progress.doneItems.prefix(8) {
                root.addArrangedSubview(makeProgressRow(item))
            }
        }
    }

    private func addNotePage(to root: NSStackView, desk: WorkspaceDeskSnapshot) {
        let preview = desk.stickyPreview.trimmingCharacters(in: .whitespacesAndNewlines)
        root.addArrangedSubview(makeEmptyRow("One sticky note for \(desk.projectName). Send types it into the focused terminal."))
        if preview.isEmpty {
            root.addArrangedSubview(makeEmptyRow("The note is empty."))
        } else {
            root.addArrangedSubview(sectionLabel("NOTE"))
            root.addArrangedSubview(makeWrappingRow(preview, limit: 280))
        }
        root.addArrangedSubview(makeActionRow(title: "Open sticky note", subtitle: "Edit on the canvas", symbol: "note.text") { [weak self] in
            _ = self?.onDeskAction?(.openSticky)
        })
        let target = desk.focusedAgentName.map { "Send to \($0)" } ?? "Send to focused agent"
        root.addArrangedSubview(makeActionRow(title: target, subtitle: "Direct terminal text · not inbox", symbol: "paperplane") { [weak self] in
            _ = self?.onDeskAction?(.sendSticky)
        })
    }

    private func makeHeader(
        agentCount: Int,
        messageCount: Int,
        messagesUnavailable: Bool,
        memoryCount: Int,
        progressOpenCount: Int
    ) -> NSView {
        let row = NSView(frame: .zero)
        let title = NSTextField(labelWithString: "Mission Control")
        title.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        title.textColor = Theme.text
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)
        let openLabel = messagesUnavailable ? "peer history unavailable" : "\(messageCount) open"
        let summary = NSTextField(labelWithString: "\(agentCount) agents · \(openLabel) · \(memoryCount) memory · \(progressOpenCount) progress")
        summary.font = Theme.mono(10)
        summary.textColor = Theme.textDim
        summary.alignment = .right
        summary.lineBreakMode = .byTruncatingTail
        summary.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(summary)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 18),
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            title.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            summary.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 12),
            summary.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            summary.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    private func makeTabBar() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        for page in WorkspaceDeskPage.allCases {
            let tab = DeskTabButton(title: page.title, target: self, action: #selector(selectDeskPage(_:)))
            tab.page = page
            tab.isBordered = false
            tab.font = NSFont.monospacedSystemFont(ofSize: 10, weight: page == currentPage ? .semibold : .medium)
            tab.contentTintColor = page == currentPage ? Theme.cursor : Theme.textDim
            tab.wantsLayer = true
            tab.layer?.cornerRadius = 6
            tab.layer?.backgroundColor = page == currentPage
                ? Theme.cursor.withAlphaComponent(0.14).cgColor
                : NSColor.white.withAlphaComponent(0.03).cgColor
            tab.setAccessibilityRole(.button)
            tab.setAccessibilityLabel(page.title)
            tab.setAccessibilityHelp("Show the \(page.title.lowercased()) page")
            tab.heightAnchor.constraint(equalToConstant: 24).isActive = true
            tab.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
            row.addArrangedSubview(tab)
        }
        row.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return row
    }

    private func makeDeskStrip(_ desk: WorkspaceDeskSnapshot) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.addArrangedSubview(sectionLabel("DESK · \(desk.projectName.uppercased())"))
        stack.addArrangedSubview(makeActionRow(
            title: "Progress",
            subtitle: desk.progress.items.isEmpty ? "No checklist yet" : "\(desk.progress.openCount) open · \(desk.progress.doneCount) done",
            symbol: WorkspaceDeskPage.progress.symbol
        ) { [weak self] in
            self?.currentPage = .progress
            _ = self?.rebuild()
        })
        let memoryDetail: String
        if desk.memoryUnavailable {
            memoryDetail = "Memory unavailable"
        } else if desk.visibleMemoryCount == 0 {
            memoryDetail = "No shared keys yet"
        } else {
            memoryDetail = "\(desk.visibleMemoryCount) key\(desk.visibleMemoryCount == 1 ? "" : "s")"
        }
        stack.addArrangedSubview(makeActionRow(
            title: "Memory",
            subtitle: memoryDetail,
            symbol: WorkspaceDeskPage.memory.symbol
        ) { [weak self] in
            self?.currentPage = .memory
            _ = self?.rebuild()
        })
        let preview = desk.stickyPreview.trimmingCharacters(in: .whitespacesAndNewlines)
        stack.addArrangedSubview(makeActionRow(
            title: "Sticky note",
            subtitle: preview.isEmpty ? "Empty" : String(preview.prefix(48)),
            symbol: WorkspaceDeskPage.note.symbol
        ) { [weak self] in
            _ = self?.onDeskAction?(.openSticky)
        })
        return stack
    }

    private func makeSearchField(
        placeholder: String,
        text: String,
        action: Selector,
        commit: Selector? = nil
    ) -> NSTextField {
        let field = DeskTextField(string: text)
        field.placeholderString = placeholder
        field.font = Theme.mono(11)
        field.textColor = Theme.text
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = NSColor.white.withAlphaComponent(0.04)
        field.focusRingType = .none
        field.target = self
        field.action = commit ?? action
        field.setAccessibilityLabel(placeholder)
        field.heightAnchor.constraint(equalToConstant: 26).isActive = true
        if commit != nil {
            field.onChange = { [weak self] value in self?.progressDraft = value }
        } else {
            field.onChange = { [weak self] value in self?.memoryQuery = value }
        }
        return field
    }

    private func makeProgressRow(_ item: ProgressItem) -> ActivityRowButton {
        let row = compactRow(
            title: item.text,
            subtitle: item.done ? "Done on this project page" : "Open on this project page",
            trailing: item.done ? "DONE" : "OPEN",
            color: item.done ? Accent.mint.color : Accent.cyan.color,
            symbol: item.done ? "checkmark.square" : "square",
            interactive: true
        )
        row.progressID = item.id
        row.target = self
        row.action = #selector(toggleProgress(_:))
        row.toolTip = "Click to toggle. Option-click deletes."
        row.setAccessibilityLabel("\(item.text), \(item.done ? "done" : "open")")
        return row
    }

    private func makeMemoryRow(_ entry: PeerMemoryEntry, pinned: Bool) -> ActivityRowButton {
        let row = compactRow(
            title: entry.key,
            subtitle: "\(entry.scope.rawValue) · \(entry.authorName)",
            trailing: pinned ? "PIN" : entry.scope.rawValue,
            color: pinned ? Accent.amber.color : Theme.textDim,
            symbol: pinned ? "pin.fill" : "text.alignleft",
            interactive: true
        )
        row.memoryID = entry.id
        row.target = self
        row.action = #selector(selectMemory(_:))
        row.toolTip = pinned ? "Pinned memory. Option-click deletes." : "Click to read. Option-click deletes. Shift-click pins."
        row.setAccessibilityLabel("\(entry.key), \(entry.scope.rawValue)")
        return row
    }

    private func makeActionRow(title: String, subtitle: String, symbol: String, action: @escaping () -> Void) -> ActivityRowButton {
        let row = compactRow(
            title: title,
            subtitle: subtitle,
            trailing: "Open",
            color: Theme.cursor,
            symbol: symbol,
            interactive: true
        )
        row.setAccessibilityLabel(title)
        row.setAccessibilityHelp(subtitle)
        // Store the action on the button via associated target/action is awkward;
        // use a tiny trampoline.
        let trampoline = DeskActionTrampoline(action)
        row.target = trampoline
        row.action = #selector(DeskActionTrampoline.fire)
        objc_setAssociatedObject(row, &deskActionKey, trampoline, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return row
    }

    private func makeWrappingRow(_ text: String, limit: Int) -> NSTextField {
        let clipped = text.count > limit ? String(text.prefix(limit)) + "…" : text
        let label = NSTextField(wrappingLabelWithString: clipped)
        label.font = Theme.mono(11)
        label.textColor = Theme.text.withAlphaComponent(0.88)
        label.preferredMaxLayoutWidth = Self.width - 30
        return label
    }

    private func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
        label.textColor = Theme.textDim.withAlphaComponent(0.75)
        return label
    }

    private func divider() -> NSView {
        let line = NSView(frame: .zero)
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.07).cgColor
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    private func makeAgentRow(_ agent: WorkspaceActivityOverview.Agent) -> NSButton {
        let status = agent.cardStatus.primary
        let title = agent.isOrchestrator ? "\(agent.name)  ·  BOARD COMPATIBILITY LEAD" : agent.name
        let row = compactRow(
            title: title,
            subtitle: "\(agent.provider.label.uppercased()) · \(agent.capability.rawValue) · \(status.title)",
            trailing: status.title,
            color: statusColor(for: status.tone),
            symbol: agent.provider.symbol,
            interactive: true
        )
        row.target = self
        row.action = #selector(focusAgent(_:))
        row.agentName = agent.name
        row.toolTip = "\(status.title) · \(status.detail)"
        row.setAccessibilityLabel("\(agent.name), \(status.title), \(status.detail), focus")
        return row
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

    private func makeBoardWorkerRow(_ worker: BoardWorker) -> NSView {
        let stateColor: NSColor
        let trailing: String
        if worker.closed {
            stateColor = Theme.textDim
            trailing = "closed"
        } else if worker.state == .working, let a = worker.assignment {
            if a.delivery.channel == "pty-queued" {
                stateColor = Accent.amber.color
                trailing = "Input pending"
            } else if worker.isStale {
                stateColor = Accent.amber.color
                trailing = "stalled"
            } else if let r = worker.lastResult, r.origin == .app,
                      r.text.contains("not delivered in time") {
                stateColor = Accent.red.color
                trailing = "delivery failed"
            } else {
                stateColor = Accent.cyan.color
                trailing = "working"
            }
        } else if worker.isStale {
            stateColor = Accent.amber.color
            trailing = "stalled"
        } else {
            switch worker.state {
            case .working:
                stateColor = Accent.cyan.color
                trailing = "working"
            case .idle:
                if let r = worker.lastResult, r.origin == .app, r.text.contains("not delivered in time") {
                    stateColor = Accent.red.color
                    trailing = "delivery failed"
                } else {
                    stateColor = Theme.textDim
                    trailing = "ready"
                }
            }
        }
        let detail: String
        if let a = worker.assignment {
            detail = truncated(a.text, at: 48)
        } else if let r = worker.lastResult {
            let origin = r.origin == .user ? "user" : (r.origin == .worker ? "worker" : "app")
            detail = truncated("\(r.status.rawValue) (\(origin)): \(r.text)", at: 48)
        } else {
            detail = worker.providerID
        }
        let row = compactRow(
            title: worker.name,
            subtitle: detail,
            trailing: trailing,
            color: stateColor,
            symbol: "rectangle.split.3x1",
            interactive: true
        )
        row.target = self
        row.action = #selector(focusAgent(_:))
        row.agentName = worker.name
        row.toolTip = "Focus Board compatibility worker"
        return row
    }

    private func makePeerMessageRow(_ message: PeerMessage) -> NSView {
        let source = "\(message.senderName) → \(message.targetName)"
        let stateColor: NSColor = switch message.status {
        case .queued: Accent.cyan.color
        case .delivered: Accent.purple.color
        case .processing: Accent.amber.color
        case .complete: Accent.mint.color
        case .failed: Accent.red.color
        }
        let detail = message.error ?? message.body
        return compactRow(
            title: truncated(detail, at: 56),
            subtitle: source,
            trailing: message.status.rawValue,
            color: stateColor,
            symbol: "arrow.turn.down.right"
        )
    }

    private func makeBrowserRow(_ browser: WorkspaceActivityOverview.Browser) -> NSView {
        let host = browser.url.host ?? browser.url.absoluteString
        let source = browser.sourceName.map { "from \($0)" } ?? "Research card"
        return compactRow(
            title: truncated(browser.title, at: 48),
            subtitle: "\(source) · \(host)",
            trailing: "Browser",
            color: Accent.cyan.color,
            symbol: "safari"
        )
    }

    private static let auditTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private func makeAuditRow(_ event: AuditEvent) -> NSView {
        let isError = event.outcome.hasPrefix("error:")
        let time = Self.auditTimeFormatter.string(from: event.timestamp)
        let arrow = event.target.isEmpty ? "" : " → \(truncated(event.target, at: 18))"
        return compactRow(
            title: truncated(event.action, at: 30),
            subtitle: "\(time) · \(event.source)\(arrow)",
            trailing: isError ? "rejected" : "OK",
            color: isError ? Accent.red.color : Theme.textDim,
            symbol: isError ? "xmark.octagon" : "checkmark.circle"
        )
    }

    private func makeEmptyRow(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = Theme.mono(11)
        label.textColor = Theme.textDim
        label.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return label
    }

    private func makeOverflowRow(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = Theme.mono(10)
        label.textColor = Theme.textDim.withAlphaComponent(0.82)
        label.alignment = .right
        label.heightAnchor.constraint(equalToConstant: 17).isActive = true
        return label
    }

    private func compactRow(title: String, subtitle: String, trailing: String, color: NSColor, symbol: String, interactive: Bool = false) -> ActivityRowButton {
        let row = ActivityRowButton(title: "", target: nil, action: nil)
        row.isBordered = false
        row.bezelStyle = .regularSquare
        row.wantsLayer = true
        row.layer?.cornerRadius = 7
        row.contentTintColor = .clear
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(interactive ? .button : .group)
        row.setAccessibilityLabel(title)
        row.setAccessibilityHelp("\(subtitle) · \(trailing)")
        row.heightAnchor.constraint(equalToConstant: 36).isActive = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .medium))
        icon.contentTintColor = color.withAlphaComponent(0.9)
        icon.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(icon)
        let label = NSTextField(labelWithString: title)
        label.font = Theme.mono(11)
        label.textColor = Theme.text
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)
        let detail = NSTextField(labelWithString: subtitle)
        detail.font = Theme.mono(9)
        detail.textColor = Theme.textDim
        detail.lineBreakMode = .byTruncatingTail
        detail.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(detail)
        let state = NSTextField(labelWithString: trailing)
        state.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
        state.textColor = color.withAlphaComponent(0.92)
        state.alignment = .right
        state.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(state)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 15),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            label.topAnchor.constraint(equalTo: row.topAnchor, constant: 5),
            label.trailingAnchor.constraint(lessThanOrEqualTo: state.leadingAnchor, constant: -10),
            detail.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            detail.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -5),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: state.leadingAnchor, constant: -10),
            state.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -8),
            state.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            state.widthAnchor.constraint(greaterThanOrEqualToConstant: 54),
        ])
        return row
    }

    @objc private func focusAgent(_ sender: ActivityRowButton) {
        guard let name = sender.agentName else { return }
        hide()
        onFocusAgent?(name)
    }

    @objc private func selectDeskPage(_ sender: DeskTabButton) {
        currentPage = sender.page
        _ = rebuild()
    }

    @objc private func memoryQueryChanged(_ sender: NSTextField) {
        memoryQuery = sender.stringValue
        _ = rebuild()
    }

    @objc private func progressDraftChanged(_ sender: NSTextField) {
        progressDraft = sender.stringValue
    }

    @objc private func addProgressClicked(_ sender: NSTextField) {
        let text = sender.stringValue
        progressDraft = ""
        _ = onDeskAction?(.addProgress(text))
        _ = rebuild()
    }

    @objc private func toggleProgress(_ sender: ActivityRowButton) {
        guard let id = sender.progressID else { return }
        if NSEvent.modifierFlags.contains(.option) {
            _ = onDeskAction?(.removeProgress(id))
        } else {
            _ = onDeskAction?(.toggleProgress(id))
        }
        _ = rebuild()
    }

    @objc private func selectMemory(_ sender: ActivityRowButton) {
        guard let id = sender.memoryID else { return }
        if NSEvent.modifierFlags.contains(.option) {
            _ = onDeskAction?(.deleteMemory(id))
            if selectedMemoryID == id { selectedMemoryID = nil }
        } else if NSEvent.modifierFlags.contains(.shift) {
            let pinned = !(deskProvider?().pinnedIDs.contains(id) ?? false)
            _ = onDeskAction?(.pinMemory(id, pinned))
        } else {
            selectedMemoryID = id
        }
        _ = rebuild()
    }

    private func truncated(_ text: String, at limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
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
