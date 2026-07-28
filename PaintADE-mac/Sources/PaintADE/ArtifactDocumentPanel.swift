import AppKit

/// A native, readable surface for completed work. The terminal remains the
/// live control plane; reports and synthesis leave the TUI as structured
/// blocks so people do not have to parse a terminal transcript to understand
/// what happened.
struct ArtifactDocument {
    let title: String
    let subtitle: String
    let markdown: String
}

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
        glass = Theme.makeGlass(.panel)
        panel.contentView = glass
    }

    deinit {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
    }

    func present(_ document: ArtifactDocument, on screen: NSScreen? = NSScreen.main) {
        rebuild(document)
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        installDismissMonitor()
        Theme.animate(.appear) { [weak self] in self?.panel.animator().alphaValue = 1 }
    }

    private func rebuild(_ document: ArtifactDocument) {
        glass.subviews.forEach { $0.removeFromSuperview() }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = Theme.Space.sm
        root.edgeInsets = NSEdgeInsets(top: Theme.Space.md, left: Theme.Space.md, bottom: Theme.Space.md, right: Theme.Space.md)
        root.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(root)

        let header = NSTextField(labelWithString: document.title)
        header.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        header.textColor = Theme.text
        root.addArrangedSubview(header)
        let subtitle = NSTextField(labelWithString: document.subtitle)
        subtitle.font = Theme.font(.meta)
        subtitle.textColor = Theme.textDim
        root.addArrangedSubview(subtitle)
        root.addArrangedSubview(divider())

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let documentStack = NSStackView()
        documentStack.orientation = .vertical
        documentStack.alignment = .leading
        documentStack.spacing = Theme.Space.xs
        documentStack.edgeInsets = NSEdgeInsets(top: Theme.Space.xs, left: 0, bottom: Theme.Space.xs, right: Theme.Space.xs)
        documentStack.translatesAutoresizingMaskIntoConstraints = false
        appendMarkdown(document.markdown, to: documentStack)
        let documentView = NSView()
        documentView.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(documentStack)
        NSLayoutConstraint.activate([
            documentStack.topAnchor.constraint(equalTo: documentView.topAnchor),
            documentStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            documentStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            documentStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),
            documentStack.widthAnchor.constraint(equalTo: documentView.widthAnchor),
        ])
        scroll.documentView = documentView
        scroll.translatesAutoresizingMaskIntoConstraints = false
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

    private func appendMarkdown(_ markdown: String, to stack: NSStackView) {
        let lines = markdown.components(separatedBy: .newlines)
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { index += 1; continue }

            if trimmed.hasPrefix("```") {
                var code: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                stack.addArrangedSubview(codeBlock(code.joined(separator: "\n")))
                index += 1
                continue
            }

            if trimmed.hasPrefix("|") {
                var rows: [[String]] = []
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    let cells = lines[index].split(separator: "|", omittingEmptySubsequences: true).map {
                        $0.trimmingCharacters(in: .whitespaces)
                    }
                    if !cells.allSatisfy({ $0.allSatisfy { $0 == "-" || $0 == ":" || $0 == " " } }) {
                        rows.append(cells)
                    }
                    index += 1
                }
                if !rows.isEmpty { stack.addArrangedSubview(table(rows)) }
                continue
            }

            if trimmed.hasPrefix("#") {
                let depth = trimmed.prefix { $0 == "#" }.count
                let title = trimmed.dropFirst(depth).trimmingCharacters(in: .whitespaces)
                stack.addArrangedSubview(heading(title, prominent: depth == 1))
            } else if trimmed.hasPrefix("- [x]") || trimmed.hasPrefix("- [X]") || trimmed.hasPrefix("- [ ]") {
                let done = trimmed.hasPrefix("- [x]") || trimmed.hasPrefix("- [X]")
                stack.addArrangedSubview(checkRow(String(trimmed.dropFirst(5)), done: done))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                stack.addArrangedSubview(bulletRow(String(trimmed.dropFirst(2))))
            } else {
                stack.addArrangedSubview(paragraph(trimmed))
            }
            index += 1
        }
    }

    private func heading(_ text: String, prominent: Bool) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = prominent ? NSFont.systemFont(ofSize: 14, weight: .semibold) : Theme.font(.section)
        label.textColor = prominent ? Theme.text : Theme.textDim
        return label
    }

    private func paragraph(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = Theme.font(.body)
        label.textColor = Theme.text.withAlphaComponent(0.88)
        label.maximumNumberOfLines = 0
        return label
    }

    private func bulletRow(_ text: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = Theme.Space.xs
        let dot = NSTextField(labelWithString: "•")
        dot.font = Theme.font(.body)
        dot.textColor = Theme.controlFocus
        let label = paragraph(text)
        row.addArrangedSubview(dot)
        row.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -16).isActive = true
        return row
    }

    private func checkRow(_ text: String, done: Bool) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Theme.Space.xs
        let symbol = NSImageView()
        symbol.image = NSImage(systemSymbolName: done ? "checkmark.circle.fill" : "circle", accessibilityDescription: nil)
        symbol.contentTintColor = done ? Accent.mint.color : Theme.textDim
        symbol.setFrameSize(NSSize(width: 14, height: 14))
        let label = paragraph(text)
        row.addArrangedSubview(symbol)
        row.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -22).isActive = true
        return row
    }

    private func codeBlock(_ code: String) -> NSView {
        let box = Theme.makeGlass(.inset)
        let label = NSTextField(wrappingLabelWithString: code)
        label.font = Theme.font(.terminal)
        label.textColor = Theme.text.withAlphaComponent(0.92)
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: Theme.Space.sm),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: Theme.Space.sm),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -Theme.Space.sm),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -Theme.Space.sm),
        ])
        return box
    }

    private func table(_ rows: [[String]]) -> NSView {
        let box = Theme.makeGlass(.inset)
        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 1
        grid.translatesAutoresizingMaskIntoConstraints = false
        for (rowIndex, cells) in rows.enumerated() {
            let row = NSStackView()
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = 1
            row.wantsLayer = true
            row.layer?.backgroundColor = rowIndex == 0 ? Theme.hover.cgColor : NSColor.clear.cgColor
            for cell in cells {
                let label = NSTextField(wrappingLabelWithString: cell)
                label.font = rowIndex == 0 ? Theme.font(.status) : Theme.font(.meta)
                label.textColor = rowIndex == 0 ? Theme.text : Theme.textDim
                label.maximumNumberOfLines = 0
                row.addArrangedSubview(label)
            }
            grid.addArrangedSubview(row)
        }
        box.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: box.topAnchor, constant: Theme.Space.xs),
            grid.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: Theme.Space.xs),
            grid.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -Theme.Space.xs),
            grid.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -Theme.Space.xs),
        ])
        return box
    }

    private func divider() -> NSView {
        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = Theme.divider.cgColor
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
