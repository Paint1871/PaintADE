import AppKit

/// Human-facing output surface for completed orchestration runs. Terminals
/// stay interactive workspaces; confirmed outcomes become native sections,
/// checklists and source rows instead of another TUI transcript.
final class ArtifactDocumentPanel {
    private let panel: NSPanel
    private let glass: NSView
    private var outsideClickMonitor: Any?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 620),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        glass = Theme.makeGlass(cornerRadius: 14, tintAlpha: Theme.glassAlphaPopup)
        panel.contentView = glass
    }

    deinit {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
    }

    func present(title: String, subtitle: String, synthesis: RunSynthesis, releases: [ResearchReleaseRecord], in workspaceFrame: NSRect?) {
        // This action originates from a positioned run panel. If AppKit still
        // has no workspace frame, defer to the next user action rather than
        // inventing a primary-display-sized rectangle.
        guard let visible = workspaceFrame, visible.width > 0, visible.height > 0 else { return }
        rebuild(title: title, subtitle: subtitle, synthesis: synthesis, releases: releases)
        presentCentered(in: visible)
    }

    /// Opens an already confirmed worker report as native content. This stays
    /// deliberately read-only: opening a result never focuses a terminal,
    /// submits input, opens a browser or changes task state.
    func presentReport(title: String, subtitle: String, expectedOutput: String?, result: String, in workspaceFrame: NSRect?) {
        guard let visible = workspaceFrame, visible.width > 0, visible.height > 0 else { return }
        rebuildReport(title: title, subtitle: subtitle, expectedOutput: expectedOutput, result: result)
        presentCentered(in: visible)
    }

    /// Read-only explanation for a terminal task state. Unlike a report this
    /// does not claim that a worker produced the text: the caller supplies an
    /// explicit state label and the panel performs no task action.
    func presentTaskStatus(title: String, subtitle: String, state: String, detail: String, recommendedNextStep: String?, in workspaceFrame: NSRect?) {
        guard let visible = workspaceFrame, visible.width > 0, visible.height > 0 else { return }
        rebuildStatus(title: title, subtitle: subtitle, state: state, detail: detail, recommendedNextStep: recommendedNextStep)
        presentCentered(in: visible)
    }

    private func presentCentered(in visible: NSRect) {
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        installDismissMonitor()
        Theme.animate(duration: 0.16, timingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in
            self?.panel.animator().alphaValue = 1
        }
    }

    private func rebuild(title: String, subtitle: String, synthesis: RunSynthesis, releases: [ResearchReleaseRecord]) {
        glass.subviews.forEach { $0.removeFromSuperview() }
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(root)

        let titleLabel = NSTextField(wrappingLabelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = Theme.text
        root.addArrangedSubview(titleLabel)
        let subtitleLabel = NSTextField(labelWithString: subtitle)
        subtitleLabel.font = Theme.mono(9)
        subtitleLabel.textColor = Theme.textDim
        root.addArrangedSubview(subtitleLabel)
        root.addArrangedSubview(divider())

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        content.addArrangedSubview(section("FAKTEN", text: synthesis.facts, color: Accent.mint.color))
        content.addArrangedSubview(section("ANNAHMEN", text: synthesis.assumptions, color: Accent.amber.color))
        content.addArrangedSubview(section("OFFENE RISIKEN", text: synthesis.openPoints, color: Accent.red.color))
        if !releases.isEmpty {
            content.addArrangedSubview(sourceTable(releases))
        }
        let document = NSView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            content.widthAnchor.constraint(equalTo: document.widthAnchor),
        ])
        scroll.documentView = document
        root.addArrangedSubview(scroll)
        scroll.heightAnchor.constraint(equalToConstant: 500).isActive = true

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: glass.topAnchor),
            root.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
        ])
        for view in root.arrangedSubviews { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
    }

    private func rebuildReport(title: String, subtitle: String, expectedOutput: String?, result: String) {
        glass.subviews.forEach { $0.removeFromSuperview() }
        let root = documentRoot(title: title, subtitle: subtitle)
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        if let expectedOutput, !expectedOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            content.addArrangedSubview(section("ERWARTETES ERGEBNIS", text: expectedOutput, color: Accent.cyan.color))
        }
        content.addArrangedSubview(section("BESTÄTIGTE AGENTENMELDUNG", text: result, color: Accent.mint.color))
        addScrollable(content: content, to: root)
    }

    private func rebuildStatus(title: String, subtitle: String, state: String, detail: String, recommendedNextStep: String?) {
        glass.subviews.forEach { $0.removeFromSuperview() }
        let root = documentRoot(title: title, subtitle: subtitle)
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        content.addArrangedSubview(section("TASK-STATUS · \(state.uppercased())", text: detail, color: Accent.amber.color))
        if let recommendedNextStep, !recommendedNextStep.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            content.addArrangedSubview(section("EMPFOHLENER NÄCHSTER SCHRITT", text: recommendedNextStep, color: Accent.cyan.color))
        }
        addScrollable(content: content, to: root)
    }

    private func documentRoot(title: String, subtitle: String) -> NSStackView {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(root)

        let titleLabel = NSTextField(wrappingLabelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = Theme.text
        root.addArrangedSubview(titleLabel)
        let subtitleLabel = NSTextField(labelWithString: subtitle)
        subtitleLabel.font = Theme.mono(9)
        subtitleLabel.textColor = Theme.textDim
        root.addArrangedSubview(subtitleLabel)
        root.addArrangedSubview(divider())
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: glass.topAnchor),
            root.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
        ])
        return root
    }

    private func addScrollable(content: NSStackView, to root: NSStackView) {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let document = NSView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            content.widthAnchor.constraint(equalTo: document.widthAnchor),
        ])
        scroll.documentView = document
        root.addArrangedSubview(scroll)
        scroll.heightAnchor.constraint(equalToConstant: 500).isActive = true
        for view in root.arrangedSubviews { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
    }

    private func section(_ title: String, text: String, color: NSColor) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        let heading = NSTextField(labelWithString: title)
        heading.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        heading.textColor = color.withAlphaComponent(0.92)
        stack.addArrangedSubview(heading)
        appendStructuredText(text, to: stack)
        return stack
    }

    /// Small Markdown subset deliberately rendered as native rows. This covers
    /// the forms agents commonly return without pretending a terminal transcript
    /// is a document: headings, bullets, task lists, fenced code, paragraphs.
    private func appendStructuredText(_ text: String, to stack: NSStackView) {
        let lines = text.components(separatedBy: .newlines)
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.isEmpty { index += 1; continue }
            if line.hasPrefix("```") {
                var code = [String]()
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index]); index += 1
                }
                stack.addArrangedSubview(codeBlock(code.joined(separator: "\n")))
            } else if line.hasPrefix("- [x]") || line.hasPrefix("- [X]") || line.hasPrefix("- [ ]") {
                let done = line.hasPrefix("- [x]") || line.hasPrefix("- [X]")
                stack.addArrangedSubview(taskRow(String(line.dropFirst(5)), done: done))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                stack.addArrangedSubview(bulletRow(String(line.dropFirst(2))))
            } else if line.hasPrefix("#") {
                let title = line.drop { $0 == "#" || $0 == " " }
                let label = NSTextField(wrappingLabelWithString: String(title))
                label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
                label.textColor = Theme.text
                stack.addArrangedSubview(label)
            } else {
                let label = NSTextField(wrappingLabelWithString: line)
                label.font = Theme.mono(11)
                label.textColor = Theme.text.withAlphaComponent(0.88)
                stack.addArrangedSubview(label)
            }
            index += 1
        }
    }

    private func bulletRow(_ text: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8
        let dot = NSTextField(labelWithString: "•")
        dot.textColor = Theme.controlFocus
        dot.font = Theme.mono(12)
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = Theme.mono(11)
        label.textColor = Theme.text.withAlphaComponent(0.88)
        row.addArrangedSubview(dot)
        row.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -16).isActive = true
        return row
    }

    private func taskRow(_ text: String, done: Bool) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: done ? "checkmark.circle.fill" : "circle", accessibilityDescription: nil)
        icon.contentTintColor = done ? Accent.mint.color : Theme.textDim
        icon.setFrameSize(NSSize(width: 14, height: 14))
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = Theme.mono(11)
        label.textColor = Theme.text.withAlphaComponent(0.88)
        row.addArrangedSubview(icon)
        row.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -22).isActive = true
        return row
    }

    private func codeBlock(_ code: String) -> NSView {
        let box = Theme.makeGlass(cornerRadius: 8, tintAlpha: 0.16)
        let label = NSTextField(wrappingLabelWithString: code)
        label.font = Theme.mono(11)
        label.textColor = Theme.text.withAlphaComponent(0.92)
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
        ])
        return box
    }

    private func sourceTable(_ releases: [ResearchReleaseRecord]) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        let heading = NSTextField(labelWithString: "FREIGEGEBENE QUELLEN")
        heading.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        heading.textColor = Accent.cyan.color
        stack.addArrangedSubview(heading)
        for release in releases {
            let row = NSStackView()
            row.orientation = .vertical
            row.alignment = .leading
            row.spacing = 2
            row.wantsLayer = true
            row.layer?.cornerRadius = 8
            row.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.045).cgColor
            let title = NSTextField(labelWithString: release.pageTitle)
            title.font = Theme.mono(10)
            title.textColor = Theme.text
            let url = NSTextField(labelWithString: release.pageURL)
            url.font = Theme.mono(9)
            url.textColor = Theme.textDim
            row.addArrangedSubview(title); row.addArrangedSubview(url)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func divider() -> NSView {
        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.07).cgColor
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    private func installDismissMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self, let window = event.window, window !== self.panel else { return event }
            self.panel.orderOut(nil)
            return event
        }
    }
}
