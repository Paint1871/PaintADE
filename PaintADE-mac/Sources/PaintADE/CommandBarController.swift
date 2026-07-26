import AppKit

// MARK: - Project menu model (Phase 2 placeholder contract; Phase 4 feeds it)

enum ProjectItem {
    case project(id: String, name: String, isCurrent: Bool)
    case separator
    case new
    case open
}

// MARK: - Panel (key-capable so the field can take focus, but only on demand)

final class CommandBarPanel: NSPanel {
    weak var commandField: NSTextField?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// The panel owns input activation. This catches a click before AppKit's
    /// glass-content view hierarchy can decline it, then makes the exact field
    /// the first responder on the key window.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, let commandField {
            let point = commandField.convert(event.locationInWindow, from: nil)
            if commandField.bounds.contains(point) {
                NSApp.activate(ignoringOtherApps: true)
                makeKeyAndOrderFront(nil)
                makeFirstResponder(commandField)
            }
        }
        super.sendEvent(event)
    }
}

/// Transparent panel parts must not swallow agent-window clicks/drags along
/// the bottom strip — hitTest returns nil outside the capsule and chip rects.
private final class CommandBarContainer: NSView {
    var hitRects: [NSRect] = []
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hitRects.contains(where: { $0.contains(point) }) else { return nil }
        return super.hitTest(point)
    }
}

// MARK: - Mic status (idle symbol / listening dot + pulse ring)

final class MicStatusView: NSView {
    var onClick: (() -> Void)?

    private let icon = NSImageView()
    private let dot = NSView()
    private var pulse: CAShapeLayer?
    private var isListening = false
    private var isHovered = false

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        wantsLayer = true
        layer?.cornerRadius = 13

        icon.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Diktat")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        icon.contentTintColor = Theme.textDim
        icon.frame = bounds
        addSubview(icon)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.layer?.backgroundColor = Accent.red.color.cgColor
        dot.frame = NSRect(x: 11.5, y: 11.5, width: 7, height: 7)
        dot.isHidden = true
        addSubview(dot)

        updateTrackingAreas()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Idempotent direct state set — no generation race like the old
    /// ListenIndicator hide/show overlap could have.
    func setListening(_ on: Bool) {
        guard on != isListening else { return }
        isListening = on
        icon.isHidden = on
        dot.isHidden = !on
        if on { startPulse() } else { stopPulse() }
    }

    private func startPulse() {
        stopPulse()
        // Reduce Motion: static dot, no breathing ring.
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: 8, y: 8, width: 14, height: 14), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = NSColor.white.withAlphaComponent(0.25).cgColor
        ring.lineWidth = 1
        layer?.addSublayer(ring)
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0
        scale.toValue = 1.7
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 1.4
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.repeatCount = .infinity
        ring.add(group, forKey: "pulse")
        pulse = ring
    }

    private func stopPulse() {
        pulse?.removeFromSuperlayer()
        pulse = nil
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
        isHovered = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

// MARK: - Input field

final class CommandField: NSTextField {
    var onCommit: ((String) -> Void)?
    var onEmptyCommit: (() -> Void)?
    var onEscape: (() -> Void)?

    private var history: [String] = []
    private var historyIndex: Int?

    init() {
        super.init(frame: .zero)
        isEditable = true
        isSelectable = true
        isBordered = false
        drawsBackground = false
        backgroundColor = .clear
        focusRingType = .none
        font = Theme.mono(13)
        textColor = Theme.text
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.clear.cgColor
        delegate = self
        target = self
        action = #selector(enterPressed)
        setPlaceholder("Befehl eingeben – oder Control halten")
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The command bar is a floating panel. Explicitly key it before handing
    /// the click to AppKit so a click always creates a live field editor,
    /// rather than merely bringing the decorative glass surface forward.
    override func mouseDown(with event: NSEvent) {
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    func setPlaceholder(_ text: String) {
        var shown = text.replacingOccurrences(of: "\n", with: " ")
        if shown.count > 90 { shown = String(shown.prefix(90)) + "…" }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Theme.mono(13),
            .foregroundColor: Theme.textDim,
        ]
        placeholderAttributedString = NSAttributedString(string: shown, attributes: attrs)
        toolTip = text.count > 90 ? text : nil
    }

    @objc private func enterPressed() {
        let text = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            onEmptyCommit?()
            return
        }
        history.append(text)
        if history.count > 20 { history.removeFirst() }
        historyIndex = nil
        stringValue = ""
        setPlaceholder(text) // the bar remembers what you last typed
        onCommit?(text)
    }

    override func cancelOperation(_ sender: Any?) {
        // Clear AND blur in one step. (While a dictation is committed, Esc is
        // consumed by SpeechController's monitor first and never lands here.)
        stringValue = ""
        historyIndex = nil
        window?.makeFirstResponder(nil)
        onEscape?()
    }

    override func moveUp(_ sender: Any?) {
        guard !history.isEmpty else { return }
        let index = (historyIndex ?? history.count) - 1
        guard index >= 0 else { return }
        historyIndex = index
        stringValue = history[index]
        currentEditor()?.selectedRange = NSRange(location: stringValue.count, length: 0)
    }

    override func moveDown(_ sender: Any?) {
        guard let index = historyIndex else { return }
        let next = index + 1
        if next >= history.count {
            historyIndex = nil
            stringValue = ""
        } else {
            historyIndex = next
            stringValue = history[next]
        }
        currentEditor()?.selectedRange = NSRange(location: stringValue.count, length: 0)
    }
}

extension CommandField: NSTextFieldDelegate {
    func controlTextDidBeginEditing(_ notification: Notification) {
        layer?.borderColor = Theme.cursor.withAlphaComponent(0.5).cgColor
        // The caret color lives on the shared field editor, not the field.
        (currentEditor() as? NSTextView)?.insertionPointColor = Theme.cursor
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        layer?.borderColor = NSColor.clear.cgColor
    }
}

// MARK: - Small clickable label views (project trigger, plus button)

private final class BarButton: NSView {
    var onClick: (() -> Void)?
    private let content: NSView

    init(content: NSView, frame: NSRect, cornerRadius: CGFloat) {
        self.content = content
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        updateTrackingAreas()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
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
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

private final class ProjectTriggerView: NSView {
    private let label: NSTextField
    private let chevron: NSImageView

    init() {
        label = NSTextField(labelWithString: "(Standard)")
        chevron = NSImageView()
        super.init(frame: .zero)
        label.font = Theme.mono(12)
        label.textColor = Theme.textDim
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold))
        chevron.contentTintColor = Theme.textDim
        chevron.imageScaling = .scaleNone
        chevron.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chevron)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -4),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 10),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setText(_ text: String) {
        label.stringValue = text
    }
}

// MARK: - Agent chip

final class AgentChipView: NSView {
    let agentName: String
    var onClick: (() -> Void)?
    var onRightClick: (() -> Void)?

    init(name: String, accent: Accent, isFocused: Bool) {
        self.agentName = name
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = (isFocused ? accent.color.withAlphaComponent(0.50) : NSColor.clear).cgColor

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 2
        dot.layer?.backgroundColor = accent.color.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dot)

        let label = NSTextField(labelWithString: name.lowercased())
        label.font = Theme.mono(11)
        label.textColor = Theme.text
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 4),
            dot.heightAnchor.constraint(equalToConstant: 4),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateTrackingAreas()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    static func preferredWidth(name: String) -> CGFloat {
        let attrs: [NSAttributedString.Key: Any] = [.font: Theme.mono(11)]
        let width = NSAttributedString(string: name.lowercased(), attributes: attrs).size().width
        return 8 + 4 + 5 + ceil(width) + 8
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
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    // AppKit routes the secondary button (and Control-click) here, never to
    // mouseDown — buttonNumber is always 0 there.
    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }
}

// MARK: - Command bar controller

/// The persistent glass bar at the bottom: mic state + transcript/input
/// field + project menu + "+" provider menu + running-agent chips. Replaces
/// the icon dock and the listening pill.
final class CommandBarController {
    let panel: CommandBarPanel
    private let container: CommandBarContainer
    private let capsule: NSView
    private let mic: MicStatusView
    let field: CommandField
    private let projectTrigger: BarButton
    private let projectTriggerContent = ProjectTriggerView()
    private let searchButton: BarButton
    private let plusButton: BarButton
    private var chips: [AgentChipView] = []

    // Closures wired by AppDelegate
    var onOpenProvider: ((Provider) -> Void)?
    var onTypedCommand: ((String) -> Void)?
    var onCloseAgent: ((String) -> Void)?
    var onNewProject: (() -> Void)?
    var onOpenProject: (() -> Void)?
    var onRequestKeyReturn: (() -> Void)?
    var onEmptyCommit: (() -> Void)?
    var onMicClick: (() -> Void)?
    var onOpenCommandCenter: (() -> Void)?
    var projectMenuModel: (() -> [ProjectItem])?

    private static let capsuleW: CGFloat = 600
    private static let capsuleH: CGFloat = 34

    init() {
        panel = CommandBarPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: Self.capsuleW, height: Self.capsuleH)),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .stationary]
        panel.acceptsMouseMovedEvents = false
        panel.becomesKeyOnlyIfNeeded = true // field clicks key the panel; mic/menu clicks don't
        panel.isFloatingPanel = true

        container = CommandBarContainer(frame: NSRect(origin: .zero, size: NSSize(width: Self.capsuleW, height: Self.capsuleH)))
        panel.contentView = container

        capsule = Theme.makeGlass(cornerRadius: 10, tintAlpha: Theme.glassAlphaBar)
        capsule.frame = NSRect(x: 0, y: 0, width: Self.capsuleW, height: Self.capsuleH)
        container.addSubview(capsule)

        // Zones left→right inside the capsule.
        mic = MicStatusView()
        mic.frame = NSRect(x: 4, y: 3, width: 28, height: 28)
        capsule.addSubview(mic)

        let hairline = NSView()
        hairline.wantsLayer = true
        hairline.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        hairline.frame = NSRect(x: 38, y: 7, width: 1, height: 20)
        capsule.addSubview(hairline)

        field = CommandField()
        field.frame = NSRect(x: 46, y: 3, width: 318, height: 28)
        // Keep the editor above the glass surface. This makes its hit target
        // unambiguous on both NSGlassEffectView and fallback materials.
        container.addSubview(field)
        panel.commandField = field

        projectTrigger = BarButton(content: projectTriggerContent, frame: NSRect(x: 373, y: 3, width: 130, height: 28), cornerRadius: 6)
        capsule.addSubview(projectTrigger)

        let search = NSImageView()
        search.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Spotlight-Suche")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        search.contentTintColor = Theme.textDim
        search.imageScaling = .scaleNone
        search.imageAlignment = .alignCenter
        searchButton = BarButton(content: search, frame: NSRect(x: 512, y: 3, width: 28, height: 28), cornerRadius: 6)
        searchButton.toolTip = "Spotlight-Suche (⌥ Leertaste)"
        capsule.addSubview(searchButton)

        let plus = NSImageView()
        plus.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Neues Fenster")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        plus.contentTintColor = Theme.textDim
        plus.imageScaling = .scaleNone
        plus.imageAlignment = .alignCenter
        plusButton = BarButton(content: plus, frame: NSRect(x: 552, y: 3, width: 34, height: 28), cornerRadius: 6)
        capsule.addSubview(plusButton)

        updateHitRects()

        // Wire actions only after every stored property exists (Swift requires
        // full initialization before closures may capture self).
        mic.onClick = { [weak self] in self?.onMicClick?() }
        field.onCommit = { [weak self] text in
            guard let self else { return }
            self.onTypedCommand?(text)
            self.blurField()
        }
        field.onEmptyCommit = { [weak self] in self?.onEmptyCommit?() }
        field.onEscape = { [weak self] in self?.onRequestKeyReturn?() }
        projectTrigger.onClick = { [weak self] in self?.popProjectMenu() }
        searchButton.onClick = { [weak self] in self?.onOpenCommandCenter?() }
        plusButton.onClick = { [weak self] in self?.popProviderMenu() }
    }

    // MARK: Public API

    func show() {
        positionAtBottom()
        panel.orderFrontRegardless()
    }

    func positionAtBottom() {
        guard let screen = NSScreen.main else { return }
        let f = screen.visibleFrame
        let x = f.minX + (f.width - panel.frame.width) / 2
        let y = f.minY + 10
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func setListening(_ listening: Bool) {
        mic.setListening(listening)
        if listening {
            field.setPlaceholder("Hört zu …")
        }
    }

    func setLastTranscript(_ text: String) {
        guard !text.isEmpty else { return }
        field.setPlaceholder(text)
    }

    func setProjectLabel(_ text: String) {
        projectTriggerContent.setText(text)
    }

    /// Release the bar's field editor only — used when the popup takes over
    /// (returning keys to the agent here would make the popup resign key and
    /// dismiss itself).
    func blurFieldOnly() {
        panel.makeFirstResponder(nil)
    }

    /// Blur AND return keys to the last agent — used after committing a
    /// command and on Esc, where returning to the agent is the desired UX.
    func blurField() {
        blurFieldOnly()
        onRequestKeyReturn?()
    }

    func setAgents(_ agents: [WindowManager.AgentInfo], focused: String?) {
        for chip in chips { chip.removeFromSuperview() }
        chips.removeAll()
        // Agent identity belongs on the windows themselves (title/accent) and
        // in Spotlight. A second floating chip shelf made the dock feel like
        // a separate app rather than a quiet terminal toolbar.
        _ = (agents, focused)
        resizePanel(chipsPresent: false)
        positionAtBottom()
    }

    /// Extra closure: chip focus (wired separately from provider opening).
    var onRequestFocus: ((String) -> Void)?

    // MARK: Layout

    private func layoutChips() {
        updateHitRects()
    }

    private func resizePanel(chipsPresent: Bool) {
        let chipsWidth = chips.reduce(CGFloat.zero) {
            $0 + AgentChipView.preferredWidth(name: $1.agentName)
        } + CGFloat(max(0, chips.count - 1)) * 6
        let width = max(Self.capsuleW, chipsWidth + 16)
        _ = chipsPresent
        let height = Self.capsuleH
        panel.setContentSize(NSSize(width: width, height: height))
        container.frame = NSRect(origin: .zero, size: NSSize(width: width, height: height))
        capsule.frame = NSRect(x: (width - Self.capsuleW) / 2, y: 0, width: Self.capsuleW, height: Self.capsuleH)
        layoutChips()
    }

    private func updateHitRects() {
        container.hitRects = [capsule.frame] + chips.map { $0.frame }
    }

    // MARK: Menus (pop UPWARD — bar sits at the screen bottom)

    private func popProjectMenu() {
        let items = projectMenuModel?() ?? [.project(id: "", name: "(Standard)", isCurrent: true), .separator, .new, .open]
        let menu = NSMenu()
        for item in items {
            switch item {
            case .project(let id, let name, let isCurrent):
                let title = name.count > 24 ? String(name.prefix(24)) + "…" : name
                let mi = NSMenuItem(title: title, action: #selector(projectMenuPick(_:)), keyEquivalent: "")
                mi.target = self
                mi.state = isCurrent ? .on : .off
                mi.representedObject = id
                menu.addItem(mi)
            case .separator:
                menu.addItem(NSMenuItem.separator())
            case .new:
                let mi = NSMenuItem(title: "Neues Projekt…", action: #selector(projectMenuNew), keyEquivalent: "")
                mi.target = self
                menu.addItem(mi)
            case .open:
                let mi = NSMenuItem(title: "Projekt öffnen…", action: #selector(projectMenuOpen), keyEquivalent: "")
                mi.target = self
                menu.addItem(mi)
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: projectTrigger.bounds.maxY + 6), in: projectTrigger)
    }

    @objc private func projectMenuPick(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        onSwitchProject?(id)
    }

    @objc private func projectMenuNew() { onNewProject?() }
    @objc private func projectMenuOpen() { onOpenProject?() }

    /// Phase 4 wires this; Phase 2 leaves it nil.
    var onSwitchProject: ((String) -> Void)?

    private func popProviderMenu() {
        let menu = NSMenu()
        for provider in providers {
            let mi = NSMenuItem(title: provider.label, action: #selector(providerMenuPick(_:)), keyEquivalent: "")
            mi.target = self
            mi.image = dotImage(color: provider.accent.color)
            mi.representedObject = provider.id
            menu.addItem(mi)
        }
        menu.addItem(NSMenuItem.separator())
        let terminal = NSMenuItem(title: Provider.plainTerminal.label, action: #selector(providerMenuPick(_:)), keyEquivalent: "")
        terminal.target = self
        terminal.image = dotImage(color: Provider.plainTerminal.accent.color)
        terminal.representedObject = Provider.plainTerminal.id
        menu.addItem(terminal)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: plusButton.bounds.maxY + 6), in: plusButton)
    }

    @objc private func providerMenuPick(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let provider = Provider.resolve(id: id) else { return }
        onOpenProvider?(provider)
    }

    private func popChipMenu(name: String) {
        let menu = NSMenu()
        let focus = NSMenuItem(title: "«\(name)» in den Vordergrund", action: #selector(chipMenuFocus(_:)), keyEquivalent: "")
        focus.target = self
        focus.representedObject = name
        menu.addItem(focus)
        let close = NSMenuItem(title: "«\(name)» beenden…", action: #selector(chipMenuClose(_:)), keyEquivalent: "")
        close.target = self
        close.representedObject = name
        menu.addItem(close)
        guard let chip = chips.first(where: { $0.agentName == name }) else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: chip.bounds.maxY + 6), in: chip)
    }

    @objc private func chipMenuFocus(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        onRequestFocus?(name)
    }

    @objc private func chipMenuClose(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        onCloseAgent?(name)
    }

    private func popOverflowMenu(excluded: [String]) {
        // Overflow chips focus hidden agents — Phase 2 keeps it simple: the
        // chip itself is informational; the popup (Phase 3) is the fast path.
    }

    private func dotImage(color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.setFill()
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2))
            circle.fill()
            return true
        }
    }
}
