import AppKit

private final class ActivityRowButton: NSButton {
    var agentName: String?
}

/// A quiet, read-only map of the currently coordinated workspace. It avoids
/// turning PaintADE into a ticketing tool: agent state, recent hand-offs and
/// research cards are enough to understand the team in one glance.
final class ActivityOverviewPanel {
    private let panel: NSPanel
    private let glass: NSView
    private var isPresented = false
    private var outsideClickMonitor: Any?

    var overviewProvider: (() -> WorkspaceActivityOverview)?
    var onFocusAgent: ((String) -> Void)?
    var screenProvider: (() -> NSScreen?)?
    /// Newest-first audit trail — rendered compactly as "Ereignisse".
    var auditProvider: (() -> [AuditEvent])?

    private static let width: CGFloat = 470
    private static let maxHeight: CGFloat = 520

    init() {
        panel = NSPanel(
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
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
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
        if isPresented { hide() } else { show() }
    }

    func show() {
        isPresented = true
        rebuild()
        installDismissMonitor()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        Theme.animate(duration: 0.12, timingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in
            self?.panel.animator().alphaValue = 1
        }
    }

    func hide() {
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
        rebuild()
    }

    private func rebuild() {
        glass.subviews.forEach { $0.removeFromSuperview() }
        let overview = overviewProvider?() ?? WorkspaceActivityOverview(agents: [], tasks: [], browsers: [])
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 14, left: 15, bottom: 14, right: 15)
        root.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(root)

        let header = makeHeader(overview)
        root.addArrangedSubview(header)
        root.addArrangedSubview(divider())

        if overview.agents.isEmpty {
            root.addArrangedSubview(makeEmptyRow("Noch keine aktiven Agenten."))
        } else {
            root.addArrangedSubview(sectionLabel("TEAM"))
            let visibleAgents = Array(overview.agents.prefix(6))
            for agent in visibleAgents {
                root.addArrangedSubview(makeAgentRow(agent))
            }
            if overview.agents.count > visibleAgents.count {
                root.addArrangedSubview(makeOverflowRow("+ \(overview.agents.count - visibleAgents.count) weitere Karten im Canvas"))
            }
        }

        let recentTasks = Array(overview.tasks.prefix(6))
        if !recentTasks.isEmpty {
            root.addArrangedSubview(sectionLabel("LETZTE AUFGABEN"))
            for task in recentTasks {
                root.addArrangedSubview(makeTaskRow(task))
            }
        }

        if !overview.browsers.isEmpty {
            root.addArrangedSubview(sectionLabel("RECHERCHE"))
            for browser in overview.browsers.prefix(3) {
                root.addArrangedSubview(makeBrowserRow(browser))
            }
        }

        let events = (auditProvider?() ?? []).prefix(6)
        if !events.isEmpty {
            root.addArrangedSubview(sectionLabel("EREIGNISSE"))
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
        let screen = (screenProvider?() ?? NSScreen.main)?.visibleFrame
        let x = (screen?.maxX ?? Self.width) - Self.width - 24
        let y = (screen?.maxY ?? targetHeight) - targetHeight - 72
        panel.setFrame(NSRect(x: x, y: y, width: Self.width, height: targetHeight), display: false)
    }

    private func makeHeader(_ overview: WorkspaceActivityOverview) -> NSView {
        let row = NSView(frame: .zero)
        let title = NSTextField(labelWithString: "Jetzt in Arbeit")
        title.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        title.textColor = Theme.text
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)
        let active = overview.agents.filter {
            switch $0.presentation {
            case .starting, .delivering, .working, .waiting: return true
            case .ready, .resultReady, .needsAttention, .unavailable: return false
            }
        }.count
        let attention = overview.agents.filter { $0.presentation == .needsAttention || $0.presentation == .unavailable }.count
        let resultReady = overview.agents.filter { $0.presentation == .resultReady }.count
        var facts: [String] = []
        if active > 0 { facts.append("\(active) aktiv") }
        if resultReady > 0 { facts.append("\(resultReady) Ergebnis") }
        if attention > 0 { facts.append("\(attention) Hilfe") }
        if facts.isEmpty { facts.append(overview.agents.isEmpty ? "Bereit zum Start" : "Team bereit") }
        let summary = NSTextField(labelWithString: facts.joined(separator: " · "))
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
        let title = agent.isOrchestrator ? "\(agent.name)  ·  ORCHESTRATOR" : agent.name
        let row = compactRow(
            title: title,
            subtitle: agent.provider.label.uppercased(),
            trailing: agent.presentation.title.lowercased(),
            color: agent.presentation.color,
            symbol: agent.provider.symbol
        )
        row.target = self
        row.action = #selector(focusAgent(_:))
        row.agentName = agent.name
        row.toolTip = agent.lastLine?.isEmpty == false ? agent.lastLine : "Agent fokussieren"
        row.setAccessibilityLabel("\(agent.name), \(agent.presentation.accessibilityTitle), fokussieren")
        return row
    }

    private func makeTaskRow(_ task: TaskActivity) -> NSView {
        let source = task.sourceName.map { "\($0) → \(task.targetName)" } ?? "→ \(task.targetName)"
        let stateColor: NSColor = switch task.state {
        case .assigned: Accent.cyan.color
        case .acknowledged: Accent.purple.color
        case .done: Accent.mint.color
        case .blocked: Accent.amber.color
        case .interrupted: Theme.textDim
        case .cancelled: Theme.textDim
        case .failed: Accent.red.color
        }
        // Reported results/blocking reasons are the point of the protocol —
        // show them in place of the bare assignment once present.
        let detail = task.result ?? task.text
        let retryNote = task.retryCount > 0 ? " · Retry \(task.retryCount)" : ""
        return compactRow(
            title: truncated(detail, at: 56),
            subtitle: source + retryNote,
            trailing: task.state.productTitle,
            color: stateColor,
            symbol: "arrow.turn.down.right"
        )
    }

    private func makeBrowserRow(_ browser: WorkspaceActivityOverview.Browser) -> NSView {
        let host = browser.url.host ?? browser.url.absoluteString
        let source = browser.sourceName.map { "von \($0)" } ?? "Research-Karte"
        let released = browser.releasedCount > 0
        return compactRow(
            title: truncated(browser.title, at: 48),
            subtitle: "\(source) · \(host)",
            trailing: released ? "Freigegeben" : "Browser",
            color: released ? Accent.mint.color : Accent.cyan.color,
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
            trailing: isError ? "abgelehnt" : "ok",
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

    private func compactRow(title: String, subtitle: String, trailing: String, color: NSColor, symbol: String) -> ActivityRowButton {
        let row = ActivityRowButton(title: "", target: nil, action: nil)
        row.isBordered = false
        row.bezelStyle = .regularSquare
        row.wantsLayer = true
        row.layer?.cornerRadius = 7
        row.contentTintColor = .clear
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
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isPresented, event.window !== self.panel else { return event }
            self.hide()
            return event
        }
    }
}
