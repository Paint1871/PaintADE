import AppKit

/// The user-controlled release dialog for browser research. Nothing in this
/// panel reads page content — it offers the page's public metadata (title +
/// address, already visible in the card chrome) as a starting point and lets
/// the user write, edit and consciously release a summary to one agent.
final class ResearchReleasePanel: NSPanel {
    struct Release {
        let summary: String
        let targetAgentID: String?
        let taskID: String?
    }

    var onRelease: ((Release) -> Void)?
    var onCancel: (() -> Void)?

    private let summaryView = NSTextView()
    private let targetPopup = NSPopUpButton()
    private let taskField = NSTextField(string: "")
    private var targetIDs: [String?] = []

    init(researchID: String, pageTitle: String, url: URL, agents: [(id: String, name: String, isOrchestrator: Bool)], boundTaskID: String? = nil) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 380),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.fullScreenAuxiliary]

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 380))
        contentView = content

        let card = Theme.makeGlass(cornerRadius: 16, tintAlpha: Theme.glassAlphaPopup)
        card.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(card)

        let heading = NSTextField(labelWithString: "Research-Zusammenfassung freigeben")
        heading.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        heading.textColor = Theme.text
        heading.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(heading)

        let note = NSTextField(wrappingLabelWithString: "Karte \(researchID) · Nur was du hier freigibst, gelangt an einen Agenten — niemals automatisch.")
        note.font = Theme.mono(10)
        note.textColor = Theme.textDim
        note.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(note)

        targetPopup.font = Theme.mono(12)
        targetPopup.translatesAutoresizingMaskIntoConstraints = false
        // The orchestrator (when present) is the natural release target; ids
        // travel in parallel so the popup text stays human.
        let ordered = agents.sorted { lhs, rhs in lhs.isOrchestrator && !rhs.isOrchestrator }
        for agent in ordered {
            let suffix = agent.isOrchestrator ? " (Orchestrator)" : ""
            targetPopup.addItem(withTitle: "\(agent.name)\(suffix)")
            targetIDs.append(agent.id)
        }
        if agents.isEmpty {
            targetPopup.addItem(withTitle: "Kein Agent offen")
            targetIDs.append(nil)
        }
        card.addSubview(targetPopup)

        taskField.placeholderString = "Task-ID als Bezug (optional)"
        if let boundTaskID {
            taskField.stringValue = boundTaskID
            taskField.isEditable = false
            taskField.toolTip = "Diese Browserkarte ist dauerhaft an diese Aufgabe gebunden."
        }
        taskField.font = Theme.mono(11)
        taskField.isBordered = false
        taskField.drawsBackground = false
        taskField.focusRingType = .none
        taskField.textColor = Theme.text
        taskField.translatesAutoresizingMaskIntoConstraints = false
        let taskWell = glassWell()
        taskWell.addSubview(taskField)
        card.addSubview(taskWell)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        summaryView.isRichText = false
        summaryView.font = Theme.mono(12)
        summaryView.textColor = Theme.text
        summaryView.backgroundColor = .clear
        summaryView.insertionPointColor = Theme.cursor
        summaryView.string = "Seite: \(pageTitle)\nAdresse: \(url.absoluteString)\n\nZusammenfassung: "
        scroll.documentView = summaryView
        let summaryWell = glassWell()
        summaryWell.addSubview(scroll)
        card.addSubview(summaryWell)

        let releaseButton = NSButton(title: "Freigeben", target: self, action: #selector(release))
        releaseButton.bezelStyle = .rounded
        releaseButton.keyEquivalent = "\r"
        releaseButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(releaseButton)

        let cancelButton = NSButton(title: "Abbrechen", target: self, action: #selector(cancel))
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cancelButton)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: content.topAnchor),
            card.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            card.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            heading.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            heading.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            heading.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            note.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 4),
            note.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: heading.trailingAnchor),

            targetPopup.topAnchor.constraint(equalTo: note.bottomAnchor, constant: 12),
            targetPopup.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            targetPopup.widthAnchor.constraint(equalToConstant: 240),
            taskWell.centerYAnchor.constraint(equalTo: targetPopup.centerYAnchor),
            taskWell.leadingAnchor.constraint(equalTo: targetPopup.trailingAnchor, constant: 10),
            taskWell.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            taskWell.heightAnchor.constraint(equalToConstant: 27),
            taskField.leadingAnchor.constraint(equalTo: taskWell.leadingAnchor, constant: 9),
            taskField.trailingAnchor.constraint(equalTo: taskWell.trailingAnchor, constant: -9),
            taskField.centerYAnchor.constraint(equalTo: taskWell.centerYAnchor),

            summaryWell.topAnchor.constraint(equalTo: targetPopup.bottomAnchor, constant: 12),
            summaryWell.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            summaryWell.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            summaryWell.bottomAnchor.constraint(equalTo: releaseButton.topAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: summaryWell.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: summaryWell.bottomAnchor, constant: -4),
            scroll.leadingAnchor.constraint(equalTo: summaryWell.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: summaryWell.trailingAnchor, constant: -4),

            releaseButton.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            releaseButton.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            cancelButton.centerYAnchor.constraint(equalTo: releaseButton.centerYAnchor),
            cancelButton.trailingAnchor.constraint(equalTo: releaseButton.leadingAnchor, constant: -8),
        ])
    }

    private func glassWell() -> NSView {
        let well = NSView()
        well.wantsLayer = true
        well.layer?.cornerRadius = 7
        well.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.20).cgColor
        well.layer?.borderWidth = 1
        well.layer?.borderColor = NSColor.white.withAlphaComponent(0.06).cgColor
        well.translatesAutoresizingMaskIntoConstraints = false
        return well
    }

    @objc private func release() {
        let summary = summaryView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return }
        let taskID = taskField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        onRelease?(Release(
            summary: summary,
            targetAgentID: targetIDs[targetPopup.indexOfSelectedItem] ?? nil,
            taskID: taskID.isEmpty ? nil : taskID
        ))
    }

    @objc private func cancel() {
        onCancel?()
    }
}
