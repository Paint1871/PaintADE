import AppKit

/// A quiet, name-first switcher for the temporary focus presentation.
///
/// The live terminal stays in the normal agent window. This rail is only
/// navigation chrome: it never mirrors PTY pixels and therefore stays legible
/// when a workspace contains more agents than fit on screen.
final class FocusAgentRail: NSObject {
    struct Entry: Equatable {
        let id: String
        let name: String
        let provider: String
        let providerColor: NSColor
        let activity: AgentActivity
        let launchState: AgentLaunchState
    }

    private final class DocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    private final class AgentRow: NSView {
        private let entry: Entry
        private let statusDot = NSView()
        private let divider = NSView()
        private let nameLabel: NSTextField
        private let providerLabel: NSTextField
        private var hovering = false {
            didSet {
                guard hovering != oldValue else { return }
                applyAppearance()
            }
        }
        var onActivate: (() -> Void)?

        init(entry: Entry) {
            self.entry = entry
            nameLabel = NSTextField(labelWithString: entry.name)
            providerLabel = NSTextField(labelWithString: entry.provider.uppercased())
            super.init(frame: .zero)

            wantsLayer = true
            layer?.cornerRadius = 7
            layer?.masksToBounds = true

            statusDot.wantsLayer = true
            statusDot.layer?.cornerRadius = 3
            statusDot.translatesAutoresizingMaskIntoConstraints = false
            addSubview(statusDot)

            nameLabel.font = Theme.mono(11)
            nameLabel.textColor = Theme.text
            nameLabel.lineBreakMode = .byTruncatingTail
            nameLabel.translatesAutoresizingMaskIntoConstraints = false
            addSubview(nameLabel)

            providerLabel.font = Theme.mono(8)
            providerLabel.textColor = Theme.textDim.withAlphaComponent(0.78)
            providerLabel.alignment = .right
            providerLabel.lineBreakMode = .byTruncatingTail
            providerLabel.translatesAutoresizingMaskIntoConstraints = false
            addSubview(providerLabel)

            divider.wantsLayer = true
            divider.translatesAutoresizingMaskIntoConstraints = false
            addSubview(divider)

            setAccessibilityRole(.button)
            setAccessibilityLabel("Agent \(entry.name), \(entry.provider)")
            setAccessibilityHelp("Agentenfokus öffnen")

            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: 36),
                statusDot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                statusDot.centerYAnchor.constraint(equalTo: centerYAnchor),
                statusDot.widthAnchor.constraint(equalToConstant: 5),
                statusDot.heightAnchor.constraint(equalToConstant: 5),
                nameLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 8),
                nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: providerLabel.leadingAnchor, constant: -8),
                providerLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                providerLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                providerLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 72),
                divider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                divider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                divider.bottomAnchor.constraint(equalTo: bottomAnchor),
                divider.heightAnchor.constraint(equalToConstant: 0.5),
            ])

            applyAppearance()
            updateTrackingAreas()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported")
        }

        override func updateTrackingAreas() {
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            ))
        }

        override func mouseEntered(with event: NSEvent) { hovering = true }
        override func mouseExited(with event: NSEvent) { hovering = false }
        override func mouseDown(with event: NSEvent) { onActivate?() }

        override func accessibilityPerformPress() -> Bool {
            onActivate?()
            return true
        }

        private func applyAppearance() {
            layer?.backgroundColor = (hovering
                ? Theme.cursor.withAlphaComponent(0.12)
                : NSColor.clear).cgColor
            layer?.borderColor = Theme.cursor.withAlphaComponent(0.32).cgColor
            layer?.borderWidth = hovering ? 0.75 : 0
            divider.layer?.backgroundColor = Theme.border.withAlphaComponent(0.18).cgColor
            statusDot.layer?.backgroundColor = statusColor.cgColor
        }

        private var statusColor: NSColor {
            if entry.launchState == .failed { return Accent.red.color }
            switch entry.activity {
            case .busy: return Accent.cyan.color
            case .waiting: return Accent.amber.color
            case .idle:
                return entry.launchState == .created
                    ? entry.providerColor.withAlphaComponent(0.82)
                    : Theme.textDim.withAlphaComponent(0.86)
            }
        }
    }

    private let window: FloatingWindow
    private weak var attachedParent: NSWindow?
    private let surface: GlassSurface
    private let titleLabel = NSTextField(labelWithString: "AGENTEN")
    private let countLabel = NSTextField(labelWithString: "")
    private let scrollView = NSScrollView()
    private let stack = NSStackView()
    private var entries: [Entry] = []

    var onSelect: ((String) -> Void)?
    var isVisible: Bool { window.isVisible }

    override init() {
        window = FloatingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 560),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        // Match the terminal cards: a quiet backdrop blur with only a trace
        // of tint. The wallpaper should remain visible through the rail.
        surface = Theme.makeTerminalGlass(cornerRadius: 15, tintAlpha: 0.035)
        super.init()
        build()
    }

    private func build() {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.level = .normal
        window.setAccessibilityLabel("Agentenleiste im Fokusmodus")

        guard let content = window.contentView else { return }
        let shadow = Theme.makeCardShadow(cornerRadius: 15)
        shadow.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(shadow)

        surface.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(surface)

        titleLabel.font = Theme.mono(9)
        titleLabel.textColor = Theme.textDim.withAlphaComponent(0.88)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(titleLabel)

        countLabel.font = Theme.mono(9)
        countLabel.textColor = Theme.textDim.withAlphaComponent(0.70)
        countLabel.alignment = .right
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(countLabel)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScrollElasticity = .automatic
        scrollView.horizontalScrollElasticity = .none
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(scrollView)

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false

        let document = DocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scrollView.documentView = document

        NSLayoutConstraint.activate([
            shadow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            shadow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            shadow.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            shadow.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            surface.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            surface.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            surface.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            surface.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            titleLabel.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 15),
            titleLabel.topAnchor.constraint(equalTo: surface.topAnchor, constant: 12),
            titleLabel.heightAnchor.constraint(equalToConstant: 13),
            countLabel.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -15),
            countLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            scrollView.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 9),
            scrollView.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -9),
            scrollView.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 9),
            scrollView.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -9),
            document.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            document.bottomAnchor.constraint(equalTo: scrollView.contentView.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
    }

    func attach(to parent: NSWindow?) {
        guard let parent, parent !== window else { return }
        guard attachedParent !== parent else { return }
        attachedParent?.removeChildWindow(window)
        attachedParent = parent
        parent.addChildWindow(window, ordered: .above)
    }

    func update(frame: NSRect, entries: [Entry]) {
        self.entries = entries
        countLabel.stringValue = entries.isEmpty ? "" : "\(entries.count)"
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        for entry in entries {
            let row = AgentRow(entry: entry)
            row.onActivate = { [weak self] in self?.onSelect?(entry.id) }
            row.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        window.setFrame(frame, display: true)
    }

    func orderFront() {
        window.orderFront(nil)
    }

    func hide() {
        window.orderOut(nil)
    }

    deinit {
        attachedParent?.removeChildWindow(window)
        window.close()
    }
}
