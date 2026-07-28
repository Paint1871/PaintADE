import AppKit

private final class RunRowButton: NSButton {
    var agentName: String?
    var report: RunOverview.ReportRow?
    var task: TaskActivity?
}

/// The run/team orientation panel (top-left; the activity overview keeps
/// top-right). Read-only rows + three controls — orientation and control in
/// the canvas, deliberately not a project-management board.
final class RunOverviewPanel {
    private let panel: NSPanel
    private let glass: NSView
    private let artifactPanel = ArtifactDocumentPanel()
    private var currentRun: Run?
    private var currentReleases: [ResearchReleaseRecord] = []
    private var isPresented = false
    private var wantsPresentation = false
    private var outsideClickMonitor: Any?
    private var workspaceFrameResolver = WorkspaceFrameResolver()

    var overviewProvider: (() -> RunOverview?)?
    var onFocusAgent: ((String) -> Void)?
    var onPause: (() -> Void)?
    var onResume: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCluster: (() -> Void)?
    var screenProvider: (() -> NSScreen?)?

    private static let width: CGFloat = 500
    private static let maxHeight: CGFloat = 600

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 200),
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
        installDismissMonitor()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        Theme.animate(duration: 0.12, timingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in
            self?.panel.animator().alphaValue = 1
        }
    }

    @discardableResult
    private func rebuild() -> Bool {
        glass.subviews.forEach { $0.removeFromSuperview() }
        currentRun = nil
        currentReleases = []
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 7
        root.edgeInsets = NSEdgeInsets(top: 13, left: 15, bottom: 13, right: 15)
        root.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(root)

        guard let overview = overviewProvider?() else {
            root.addArrangedSubview(emptyRow("Kein aktiver Run — starte einen mit `paintade run start \"<ziel>\"`."))
            return layout(root: root, height: 90)
        }

        root.addArrangedSubview(makeHeader(overview))
        root.addArrangedSubview(divider())
        root.addArrangedSubview(makeSecurityLine(overview))
        root.addArrangedSubview(makeLimitsLine(overview))

        if !overview.planRows.isEmpty {
            root.addArrangedSubview(sectionLabel("PLAN"))
            for entry in overview.planRows.prefix(6) {
                root.addArrangedSubview(makePlanRow(entry))
            }
        }

        if !overview.taskRows.isEmpty {
            root.addArrangedSubview(sectionLabel("AUFGABEN"))
            for task in overview.taskRows {
                root.addArrangedSubview(makeTaskRow(task, readiness: overview.readiness[task.targetName]))
            }
        }

        if !overview.reports.isEmpty {
            root.addArrangedSubview(sectionLabel("LETZTE BERICHE"))
            for report in overview.reports {
                root.addArrangedSubview(makeReportRow(report))
            }
        }

        if !overview.openDecisions.isEmpty {
            root.addArrangedSubview(sectionLabel("OFFENE ENTSCHEIDUNG"))
            for decision in overview.openDecisions {
                root.addArrangedSubview(makeDecisionRow(decision))
            }
        }

        if !overview.releases.isEmpty {
            root.addArrangedSubview(sectionLabel("RESEARCH-FREIGABEN"))
            for release in overview.releases {
                root.addArrangedSubview(makeReleaseRow(release))
            }
        }

        if let synthesis = overview.run.synthesis {
            root.addArrangedSubview(sectionLabel("SYNTHESE" + (synthesis.forced ? " (ERZWUNGEN)" : "")))
            root.addArrangedSubview(synthesisRow("Fakten", synthesis.facts))
            root.addArrangedSubview(synthesisRow("Annahmen", synthesis.assumptions))
            root.addArrangedSubview(synthesisRow("Offen", synthesis.openPoints))
            root.addArrangedSubview(synthesisRow("Quellen", synthesis.sourceIDs.joined(separator: ", ")))
            currentRun = overview.run
            currentReleases = overview.releases.filter { synthesis.sourceIDs.contains($0.id) }
            root.addArrangedSubview(artifactButton())
        }

        return layout(root: root, height: min(Self.maxHeight, max(160, root.fittingSize.height)))
    }

    private func layout(root: NSStackView, height: CGFloat) -> Bool {
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: glass.topAnchor),
            root.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
        ])
        for view in root.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        glass.layoutSubtreeIfNeeded()
        guard let screen = workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame) else { return false }
        let x = screen.minX + 24
        let y = screen.maxY - height - 24
        panel.setFrame(NSRect(x: x, y: y, width: Self.width, height: height), display: false)
        return true
    }

    // MARK: Rows

    private func makeHeader(_ overview: RunOverview) -> NSView {
        let row = NSView()
        let title = NSTextField(labelWithString: "Run \(overview.run.displayLabel) · \(overview.run.status.title)")
        title.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        title.textColor = Theme.text
        title.lineBreakMode = .byTruncatingTail
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)
        let goal = NSTextField(labelWithString: truncated(overview.run.goal, at: 64))
        goal.font = Theme.mono(10)
        goal.textColor = Theme.textDim
        goal.lineBreakMode = .byTruncatingTail
        goal.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(goal)

        var lastAnchor = row.trailingAnchor
        for action in [RunOverview.ControlAction.pause, .resume, .cancel, .cluster] {
            let isCluster = action == .cluster
            guard isCluster || overview.controls.contains(action) else { continue }
            let button = NSButton(title: "", target: self, action: #selector(controlAction(_:)))
            button.tag = actionTag(action)
            button.image = NSImage(systemSymbolName: actionSymbol(action), accessibilityDescription: actionLabel(action))?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .medium))
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.contentTintColor = action == .cancel ? Accent.red.color : Theme.textDim
            button.toolTip = actionLabel(action)
            button.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(button)
            NSLayoutConstraint.activate([
                button.trailingAnchor.constraint(equalTo: lastAnchor, constant: isCluster && lastAnchor == row.trailingAnchor ? -4 : -10),
                button.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 20),
                button.heightAnchor.constraint(equalToConstant: 18),
            ])
            lastAnchor = button.leadingAnchor
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 34),
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            title.topAnchor.constraint(equalTo: row.topAnchor, constant: 2),
            title.trailingAnchor.constraint(lessThanOrEqualTo: lastAnchor, constant: -8),
            goal.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            goal.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -2),
            goal.trailingAnchor.constraint(lessThanOrEqualTo: lastAnchor, constant: -8),
        ])
        return row
    }

    private func makeSecurityLine(_ overview: RunOverview) -> NSTextField {
        let levels = "App: \(overview.run.security.confirmMode) · CLI: \(overview.run.security.agentPermissionMode)"
        let drift = overview.securityDrifted ? "  ·  GEÄNDERT SEIT START" : ""
        let label = NSTextField(labelWithString: "Sicherheit: \(levels)\(drift)")
        label.font = Theme.mono(9)
        label.textColor = overview.securityDrifted ? Accent.amber.color : Theme.textDim
        return label
    }

    private func makeLimitsLine(_ overview: RunOverview) -> NSTextField {
        let progress = overview.progress
        let minutesHit = progress.minutes >= progress.maxMinutes
        let label = NSTextField(labelWithString: "\(progress.workers)/\(progress.maxWorkers) Worker · \(progress.parallel)/\(progress.maxParallel) parallel · \(progress.retries)/\(progress.maxRetries) Retries · \(progress.minutes)/\(progress.maxMinutes) min")
        label.font = Theme.mono(9)
        label.textColor = minutesHit ? Accent.amber.color : Theme.textDim
        return label
    }

    private func makePlanRow(_ entry: RunOverview.PlanRow) -> NSView {
        let color: NSColor
        switch entry.state {
        case "erledigt": color = Accent.mint.color
        case "aktiv": color = Accent.cyan.color
        case "blockiert", "fehlgeschlagen": color = Accent.amber.color
        case "gestoppt": color = Theme.textDim
        default: color = Theme.textDim.withAlphaComponent(0.7)
        }
        let deps = entry.dependsOn.isEmpty ? "" : " ← \(entry.dependsOn.joined(separator: ","))"
        return compactRow(title: "\(entry.id) · \(truncated(entry.title, at: 40))", subtitle: "Abhängigkeiten\(deps.isEmpty ? ": keine" : deps)", trailing: entry.state, color: color, symbol: "list.number", focusName: nil)
    }

    private func makeTaskRow(_ task: TaskActivity, readiness: String?) -> NSView {
        let color: NSColor
        switch task.state {
        case .done: color = Accent.mint.color
        case .assigned, .acknowledged: color = Accent.cyan.color
        case .blocked, .failed: color = Accent.amber.color
        default: color = Theme.textDim
        }
        let state = readiness.map { "\(task.state.title) · \($0)" } ?? task.state.title
        let required = task.required ? "" : " · optional"
        let isStatusDetail = task.hasStatusDetail
        let detail = task.statusDetail ?? task.text
        let row = compactRow(
            title: "\(truncated(task.targetName, at: 16))\(required): \(truncated(detail, at: 34))",
            subtitle: "ID \(String(task.id.prefix(8)))",
            trailing: isStatusDetail ? "\(task.state.title) · Details" : state,
            color: color,
            symbol: isStatusDetail ? "exclamationmark.circle" : "arrow.turn.down.right",
            focusName: isStatusDetail ? nil : task.targetName
        )
        if isStatusDetail {
            row.task = task
            row.target = self
            row.action = #selector(openTaskStatus(_:))
            row.toolTip = "Task-Status öffnen"
            row.setAccessibilityLabel("Status von \(task.targetName) öffnen")
        }
        return row
    }

    private func makeReportRow(_ report: RunOverview.ReportRow) -> NSView {
        let color = report.state == "done" ? Accent.mint.color : Accent.amber.color
        let row = compactRow(title: truncated(report.excerpt, at: 52), subtitle: "\(report.target) · \(report.state)", trailing: "Öffnen", color: color, symbol: "text.quote", focusName: nil)
        row.report = report
        row.target = self
        row.action = #selector(openReport(_:))
        row.toolTip = "Bestätigte Agentenmeldung öffnen"
        row.setAccessibilityLabel("Agentenmeldung zu \(report.target) öffnen")
        return row
    }

    private func makeDecisionRow(_ decision: RunDecision) -> NSView {
        let options = decision.options.map { " (\($0))" } ?? ""
        return compactRow(title: truncated(decision.question + options, at: 52), subtitle: "Antwort: paintade run decide …", trailing: "offen", color: Accent.amber.color, symbol: "questionmark.circle", focusName: nil)
    }

    private func makeReleaseRow(_ release: ResearchReleaseRecord) -> NSView {
        compactRow(title: truncated(release.pageTitle, at: 44), subtitle: truncated(release.pageURL, at: 44), trailing: "freigegeben", color: Accent.cyan.color, symbol: "safari", focusName: nil)
    }

    private func synthesisRow(_ label: String, _ value: String) -> NSTextField {
        let text = NSTextField(wrappingLabelWithString: "\(label): \(value)")
        text.font = Theme.mono(9)
        text.textColor = Theme.textDim
        return text
    }

    private func artifactButton() -> NSButton {
        let button = NSButton(title: "Abschlussdokument öffnen", target: self, action: #selector(openArtifactDocument))
        button.bezelStyle = .rounded
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 8
        button.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        button.contentTintColor = Theme.controlFocus
        button.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return button
    }

    private func compactRow(title: String, subtitle: String, trailing: String, color: NSColor, symbol: String, focusName: String?) -> RunRowButton {
        let row = RunRowButton(title: "", target: focusName == nil ? nil : self, action: focusName == nil ? nil : #selector(focusAgent(_:)))
        row.agentName = focusName
        row.isBordered = false
        row.bezelStyle = .regularSquare
        row.wantsLayer = true
        row.layer?.cornerRadius = 7
        row.contentTintColor = .clear
        row.heightAnchor.constraint(equalToConstant: 34).isActive = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .medium))
        icon.contentTintColor = color.withAlphaComponent(0.9)
        icon.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(icon)
        let label = NSTextField(labelWithString: title)
        label.font = Theme.mono(10)
        label.textColor = Theme.text
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)
        let detail = NSTextField(labelWithString: subtitle)
        detail.font = Theme.mono(8)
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
            label.topAnchor.constraint(equalTo: row.topAnchor, constant: 4),
            label.trailingAnchor.constraint(lessThanOrEqualTo: state.leadingAnchor, constant: -8),
            detail.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            detail.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -4),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: state.leadingAnchor, constant: -8),
            state.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -8),
            state.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            state.widthAnchor.constraint(greaterThanOrEqualToConstant: 60),
        ])
        return row
    }

    // MARK: Controls

    private func actionTag(_ action: RunOverview.ControlAction) -> Int {
        switch action {
        case .pause: return 1
        case .resume: return 2
        case .cancel: return 3
        case .cluster: return 4
        }
    }

    private func actionFromTag(_ tag: Int) -> RunOverview.ControlAction? {
        switch tag {
        case 1: return .pause
        case 2: return .resume
        case 3: return .cancel
        case 4: return .cluster
        default: return nil
        }
    }

    private func actionSymbol(_ action: RunOverview.ControlAction) -> String {
        switch action {
        case .pause: return "pause.circle"
        case .resume: return "play.circle"
        case .cancel: return "xmark.circle"
        case .cluster: return "rectangle.3.group"
        }
    }

    private func actionLabel(_ action: RunOverview.ControlAction) -> String {
        switch action {
        case .pause: return "Run pausieren"
        case .resume: return "Run fortsetzen"
        case .cancel: return "Run abbrechen"
        case .cluster: return "Run gruppieren"
        }
    }

    @objc private func controlAction(_ sender: NSButton) {
        guard let action = actionFromTag(sender.tag) else { return }
        switch action {
        case .pause: onPause?()
        case .resume: onResume?()
        case .cancel: onCancel?()
        case .cluster: onCluster?()
        }
        refreshIfVisible()
    }

    @objc private func focusAgent(_ sender: RunRowButton) {
        guard let name = sender.agentName else { return }
        hide()
        onFocusAgent?(name)
    }

    @objc private func openReport(_ sender: RunRowButton) {
        guard let report = sender.report else { return }
        artifactPanel.presentReport(
            title: "Agentenmeldung zu \(report.target)",
            subtitle: "Task \(String(report.taskID.prefix(8))) · \(report.state) · nur bestätigter Inhalt",
            expectedOutput: report.expectedOutput,
            result: report.result,
            in: workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame)
        )
    }

    @objc private func openTaskStatus(_ sender: RunRowButton) {
        guard let task = sender.task, let detail = task.statusDetail else { return }
        artifactPanel.presentTaskStatus(
            title: "Task-Status: \(task.targetName)",
            subtitle: "Task \(String(task.id.prefix(8))) · \(task.state.title) · keine Aktion ausgeführt",
            state: task.state.title,
            detail: detail,
            recommendedNextStep: task.recommendedNextStep,
            in: workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame)
        )
    }

    @objc private func openArtifactDocument() {
        guard let run = currentRun, let synthesis = run.synthesis else { return }
        artifactPanel.present(
            title: run.goal,
            subtitle: "Run \(run.displayLabel) · \(run.status.title) · nur bestätigte Reports und freigegebene Artefakte",
            synthesis: synthesis,
            releases: currentReleases,
            in: workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame)
        )
    }

    // MARK: Helpers

    private func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
        label.textColor = Theme.textDim.withAlphaComponent(0.75)
        return label
    }

    private func divider() -> NSView {
        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.07).cgColor
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    private func emptyRow(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = Theme.mono(10)
        label.textColor = Theme.textDim
        label.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return label
    }

    private func truncated(_ text: String, at limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    private func installDismissMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isPresented else { return event }
            if let window = event.window, window === self.panel { return event }
            self.hide()
            return event
        }
    }
}
