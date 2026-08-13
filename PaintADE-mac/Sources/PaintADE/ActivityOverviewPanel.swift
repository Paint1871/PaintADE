import AppKit

private final class ActivityOverviewWindow: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class ActivityRowButton: NSButton {
    var agentName: String?
}

/// A quiet, read-only map of the currently coordinated workspace. It avoids
/// turning PaintADE into a ticketing tool: agent state, peer hand-offs and
/// browser cards are enough to understand the team in one glance.
final class ActivityOverviewPanel {
    private let panel: NSPanel
    private let glass: GlassSurface
    private var isPresented = false
    private var wantsPresentation = false
    private var outsideClickMonitor: Any?
    private var keyDownMonitor: Any?
    private var workspaceFrameResolver = WorkspaceFrameResolver()
    private weak var attachedParent: NSWindow?

    var overviewProvider: (() -> WorkspaceActivityOverview)?
    var onFocusAgent: ((String) -> Void)?
    var screenProvider: (() -> NSScreen?)?
    /// Newest-first audit trail — rendered compactly as "Ereignisse".
    var auditProvider: (() -> [AuditEvent])?
    /// Explicit Board compatibility snapshot, kept separate from peer rows.
    var boardSnapshotProvider: (() -> BoardSnapshot?)?

    private static let width: CGFloat = 470
    private static let maxHeight: CGFloat = 520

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
        panel.setAccessibilityLabel("PaintADE activity overview")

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

    func show() {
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

        let header = makeHeader(
            agentCount: overview.agents.count,
            messageCount: overview.messages.filter { !$0.status.isTerminal }.count,
            messagesUnavailable: overview.messagesUnavailable
        )
        root.addArrangedSubview(header)
        root.addArrangedSubview(divider())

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

        // Board is a compatibility report, intentionally below the peer
        // activity so it cannot read as the default collaboration path.
        if let board = boardSnapshotProvider?(), !board.workers.isEmpty {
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

        if !overview.browsers.isEmpty {
            root.addArrangedSubview(sectionLabel("RESEARCH"))
            for browser in overview.browsers.prefix(3) {
                root.addArrangedSubview(makeBrowserRow(browser))
            }
        }

        let events = (auditProvider?() ?? []).prefix(6)
        if !events.isEmpty {
            root.addArrangedSubview(sectionLabel("EVENTS"))
            for event in events {
                root.addArrangedSubview(makeAuditRow(event))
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

    private func makeHeader(agentCount: Int, messageCount: Int, messagesUnavailable: Bool) -> NSView {
        let row = NSView(frame: .zero)
        let title = NSTextField(labelWithString: "Activity overview")
        title.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        title.textColor = Theme.text
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)
        let openLabel = messagesUnavailable ? "peer history unavailable" : "\(messageCount) open"
        let summary = NSTextField(labelWithString: "\(agentCount) agents · \(openLabel)")
        summary.font = Theme.mono(10)
        summary.textColor = Theme.textDim
        summary.alignment = .right
        summary.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(summary)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 18),
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            title.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            summary.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            summary.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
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
                self.hide()
                return nil
            }
        }
    }
}
