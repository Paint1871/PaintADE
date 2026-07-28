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
        layer?.backgroundColor = Theme.hover.cgColor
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

/// AppKit's stock field cell leaves single-line text optically high inside a
/// compact transparent field. Center it from the cell itself so the placeholder
/// and the live field editor share the same baseline.
private final class CenteredCommandFieldCell: NSTextFieldCell {
    override func titleRect(forBounds rect: NSRect) -> NSRect {
        centeredTextRect(forBounds: rect)
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        centeredTextRect(forBounds: rect)
    }

    private func centeredTextRect(forBounds rect: NSRect) -> NSRect {
        let activeFont = font ?? Theme.mono(13)
        let fontHeight = ceil(activeFont.ascender - activeFont.descender)
        return NSRect(
            x: rect.minX,
            y: floor(rect.midY - fontHeight / 2),
            width: rect.width,
            height: fontHeight
        ).integral
    }
}

final class CommandField: NSTextField {
    var onCommit: ((String) -> Void)?
    var onEmptyCommit: (() -> Void)?
    var onEscape: (() -> Void)?

    private var history: [String] = []
    private var historyIndex: Int?

    init() {
        super.init(frame: .zero)
        cell = CenteredCommandFieldCell(textCell: "")
        isEditable = true
        isSelectable = true
        isBordered = false
        drawsBackground = false
        backgroundColor = .clear
        focusRingType = .none
        font = Theme.mono(13)
        textColor = Theme.text
        wantsLayer = true
        layer?.cornerRadius = Theme.Radius.control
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
    private let accessibilityLabelText: String

    init(content: NSView, frame: NSRect, cornerRadius: CGFloat, accessibilityLabel: String) {
        self.content = content
        self.accessibilityLabelText = accessibilityLabel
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
        layer?.backgroundColor = Theme.hover.cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    func setPersistentAccent(_ color: NSColor?) {
        layer?.borderWidth = color == nil ? 0 : 1
        layer?.borderColor = color?.withAlphaComponent(0.72).cgColor
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { accessibilityLabelText }
    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}

private final class ProjectTriggerView: NSView {
    private let label: NSTextField
    private let chevron: NSImageView

    init() {
        label = NSTextField(labelWithString: "(Standard)")
        chevron = NSImageView()
        super.init(frame: .zero)
        label.font = Theme.font(.role)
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

/// A compact, optically quiet run anchor. It is intentionally not another
/// control surface: clicking it opens the existing detailed run overview.
private final class MissionChipView: NSView {
    private let dot = NSView()
    private let goalLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let stateLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dot)

        goalLabel.font = Theme.font(.body)
        goalLabel.textColor = Theme.text
        goalLabel.lineBreakMode = .byTruncatingTail
        goalLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(goalLabel)

        detailLabel.font = Theme.font(.role)
        detailLabel.textColor = Theme.textDim
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(detailLabel)

        stateLabel.font = Theme.font(.status)
        stateLabel.alignment = .right
        stateLabel.lineBreakMode = .byTruncatingTail
        stateLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stateLabel)

        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            goalLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 7),
            goalLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            goalLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 160),
            detailLabel.leadingAnchor.constraint(equalTo: goalLabel.trailingAnchor, constant: 8),
            detailLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: stateLabel.leadingAnchor, constant: -8),
            stateLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stateLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            stateLabel.widthAnchor.constraint(equalToConstant: 92),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setMission(_ mission: MissionPresentation) {
        goalLabel.stringValue = mission.goal
        detailLabel.stringValue = mission.detail
        stateLabel.stringValue = mission.status
        dot.layer?.backgroundColor = mission.color.cgColor
        stateLabel.textColor = mission.color
        toolTip = "\(mission.goal) · \(mission.detail)"
    }
}

// MARK: - Command bar controller

/// The persistent glass bar at the bottom: mic state + transcript/input
/// field + project/search/+ menus. Replaces the icon dock and listening pill.
final class CommandBarController {
    let panel: CommandBarPanel
    private let container: CommandBarContainer
    private let capsule: NSView
    private let mic: MicStatusView
    let field: CommandField
    private let projectTrigger: BarButton
    private let projectTriggerContent = ProjectTriggerView()
    private let searchButton: BarButton
    private let arrangeButton: BarButton
    private let plusButton: BarButton
    private let settingsButton: BarButton
    private let missionButton: BarButton
    private let missionContent = MissionChipView()

    // Closures wired by AppDelegate
    var onOpenProvider: ((Provider) -> Void)?
    var onOpenBrowser: (() -> Void)?
    var onTypedCommand: ((String) -> Void)?
    var onNewProject: (() -> Void)?
    var onOpenProject: (() -> Void)?
    var onRequestKeyReturn: (() -> Void)?
    var onEmptyCommit: (() -> Void)?
    var onMicClick: (() -> Void)?
    var onOpenCommandCenter: (() -> Void)?
    var onOpenActivityOverview: (() -> Void)?
    var onOpenRunOverview: (() -> Void)?
    var onArrangeWindows: (() -> Void)?
    var onSelectConfirmationMode: ((String) -> Void)?
    var onSelectAutoArrangeMode: ((AutoArrangeMode) -> Void)?
    var onSelectAgentPermissionMode: ((AgentPermissionMode) -> Void)?
    var onSelectBackgroundScrim: ((Double) -> Void)?
    var projectMenuModel: (() -> [ProjectItem])?
    var confirmationModeProvider: (() -> String)?
    var autoArrangeModeProvider: (() -> AutoArrangeMode)?
    var agentPermissionModeProvider: (() -> AgentPermissionMode)?
    var backgroundScrimProvider: (() -> Double)?
    var screenProvider: (() -> NSScreen?)?

    private var isYoloMode = false
    private var currentAutoArrangeMode = AutoArrangeMode.defaultMode

    private static let capsuleW: CGFloat = 636
    private static let capsuleH: CGFloat = 34
    private static let missionH: CGFloat = 20
    private static let missionGap: CGFloat = 5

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
        // Agent windows can temporarily become floating while a provider
        // opens its own prompt. The command bar is the persistent canvas
        // anchor, so it lives one deliberate layer above those cards.
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .stationary]
        panel.acceptsMouseMovedEvents = false
        panel.becomesKeyOnlyIfNeeded = true // field clicks key the panel; mic/menu clicks don't
        panel.isFloatingPanel = true

        container = CommandBarContainer(frame: NSRect(origin: .zero, size: NSSize(width: Self.capsuleW, height: Self.capsuleH)))
        panel.contentView = container

        capsule = Theme.makeGlass(.dock)
        capsule.frame = NSRect(x: 0, y: 0, width: Self.capsuleW, height: Self.capsuleH)
        container.addSubview(capsule)

        missionButton = BarButton(
            content: missionContent,
            frame: NSRect(x: 88, y: Self.capsuleH + Self.missionGap, width: 460, height: Self.missionH),
            cornerRadius: Theme.Radius.control,
            accessibilityLabel: "Aktuelle Mission anzeigen"
        )
        missionButton.wantsLayer = true
        missionButton.layer?.backgroundColor = Theme.insetFill.cgColor
        missionButton.layer?.borderWidth = 1
        missionButton.layer?.borderColor = Theme.divider.cgColor
        missionButton.isHidden = true
        container.addSubview(missionButton)

        // Zones left→right inside the capsule.
        mic = MicStatusView()
        mic.frame = NSRect(x: 4, y: 3, width: 28, height: 28)
        capsule.addSubview(mic)

        let hairline = NSView()
        hairline.wantsLayer = true
        hairline.layer?.backgroundColor = Theme.divider.cgColor
        hairline.frame = NSRect(x: 38, y: 7, width: 1, height: 20)
        capsule.addSubview(hairline)

        field = CommandField()
        field.frame = NSRect(x: 46, y: 2, width: 300, height: 30)
        // Keep the editor above the glass surface. This makes its hit target
        // unambiguous on both NSGlassEffectView and fallback materials.
        container.addSubview(field)
        panel.commandField = field

        projectTrigger = BarButton(content: projectTriggerContent, frame: NSRect(x: 355, y: 2, width: 130, height: 30), cornerRadius: Theme.Radius.control, accessibilityLabel: "Projekt wechseln")
        capsule.addSubview(projectTrigger)

        let search = NSImageView()
        search.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Spotlight-Suche")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        search.contentTintColor = Theme.textDim
        search.imageScaling = .scaleNone
        search.imageAlignment = .alignCenter
        searchButton = BarButton(content: search, frame: NSRect(x: 494, y: 2, width: 28, height: 30), cornerRadius: Theme.Radius.control, accessibilityLabel: "Spotlight-Suche")
        searchButton.toolTip = "Spotlight-Suche (⌥ Leertaste)"
        capsule.addSubview(searchButton)

        let arrange = NSImageView()
        arrange.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: "Fenster anordnen")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        arrange.contentTintColor = Theme.textDim
        arrange.imageScaling = .scaleNone
        arrange.imageAlignment = .alignCenter
        arrangeButton = BarButton(content: arrange, frame: NSRect(x: 530, y: 2, width: 28, height: 30), cornerRadius: Theme.Radius.control, accessibilityLabel: "Fenster anordnen")
        arrangeButton.toolTip = "Fenster anordnen"
        capsule.addSubview(arrangeButton)

        let plus = NSImageView()
        plus.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Neues Fenster")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        plus.contentTintColor = Theme.textDim
        plus.imageScaling = .scaleNone
        plus.imageAlignment = .alignCenter
        plusButton = BarButton(content: plus, frame: NSRect(x: 566, y: 2, width: 28, height: 30), cornerRadius: Theme.Radius.control, accessibilityLabel: "Neues Fenster")
        capsule.addSubview(plusButton)

        let settings = NSImageView()
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Einstellungen")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        settings.contentTintColor = Theme.textDim
        settings.imageScaling = .scaleNone
        settings.imageAlignment = .alignCenter
        settingsButton = BarButton(content: settings, frame: NSRect(x: 600, y: 2, width: 32, height: 30), cornerRadius: Theme.Radius.control, accessibilityLabel: "Einstellungen")
        settingsButton.toolTip = "Einstellungen"
        capsule.addSubview(settingsButton)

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
        arrangeButton.onClick = { [weak self] in self?.onArrangeWindows?() }
        plusButton.onClick = { [weak self] in self?.popProviderMenu() }
        settingsButton.onClick = { [weak self] in self?.popSettingsMenu() }
        missionButton.onClick = { [weak self] in self?.onOpenRunOverview?() }
    }

    // MARK: Public API

    func show() {
        positionAtBottom()
        panel.orderFrontRegardless()
    }

    func positionAtBottom() {
        guard let screen = screenProvider?() ?? NSScreen.main else { return }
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

    func setYoloMode(_ enabled: Bool) {
        isYoloMode = enabled
        refreshSettingsPresentation()
    }

    func setAutoArrangeMode(_ mode: AutoArrangeMode) {
        currentAutoArrangeMode = mode
        refreshSettingsPresentation()
    }

    func setMission(_ mission: MissionPresentation?) {
        let visible = mission != nil
        missionButton.isHidden = !visible
        if let mission { missionContent.setMission(mission) }

        let height = visible ? Self.capsuleH + Self.missionGap + Self.missionH : Self.capsuleH
        guard panel.contentView?.frame.height != height else {
            updateHitRects()
            return
        }
        panel.setContentSize(NSSize(width: Self.capsuleW, height: height))
        container.frame = NSRect(x: 0, y: 0, width: Self.capsuleW, height: height)
        capsule.frame = NSRect(x: 0, y: 0, width: Self.capsuleW, height: Self.capsuleH)
        missionButton.frame = NSRect(x: 88, y: Self.capsuleH + Self.missionGap, width: 460, height: Self.missionH)
        updateHitRects()
        positionAtBottom()
    }

    private func refreshSettingsPresentation() {
        // YOLO remains explicit in the menu; the gear is a selected control,
        // not a destructive action, so its ring stays in the cool palette.
        settingsButton.setPersistentAccent(isYoloMode ? Theme.controlFocus : nil)
        let yolo = isYoloMode ? " · YOLO aktiv" : ""
        settingsButton.toolTip = "Einstellungen · Anordnung: \(currentAutoArrangeMode.title)\(yolo)"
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

    private func updateHitRects() {
        container.hitRects = missionButton.isHidden ? [capsule.frame] : [capsule.frame, missionButton.frame]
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
        menu.addItem(NSMenuItem.separator())
        let browser = NSMenuItem(title: "Browser öffnen", action: #selector(openBrowserFromMenu), keyEquivalent: "")
        browser.target = self
        browser.image = NSImage(systemSymbolName: "safari", accessibilityDescription: nil)
        menu.addItem(browser)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: plusButton.bounds.maxY + 6), in: plusButton)
    }

    private func popSettingsMenu() {
        let current = confirmationModeProvider?() ?? "dangerous"
        let menu = NSMenu()

        let heading = NSMenuItem(title: "Sicherheitsmodus", action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)

        let modes: [(id: String, title: String)] = [
            ("dangerous", "Standard — nur Risiken bestätigen"),
            ("always", "Strikt — alles bestätigen"),
            ("yolo", "YOLO — alles automatisch bestätigen"),
        ]
        for mode in modes {
            let item = NSMenuItem(title: mode.title, action: #selector(confirmationModePick(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.id
            item.state = current == mode.id ? .on : .off
            if mode.id == "yolo" {
                item.attributedTitle = NSAttributedString(
                    string: mode.title,
                    attributes: [.foregroundColor: NSColor.systemRed]
                )
            }
            menu.addItem(item)
        }
        menu.addItem(NSMenuItem.separator())
        let note = NSMenuItem(title: "YOLO überspringt alle Rückfragen.", action: nil, keyEquivalent: "")
        note.isEnabled = false
        menu.addItem(note)
        menu.addItem(NSMenuItem.separator())

        let agentHeading = NSMenuItem(title: "Agenten-Rechte · nur neue Fenster", action: nil, keyEquivalent: "")
        agentHeading.isEnabled = false
        menu.addItem(agentHeading)
        let agentMode = agentPermissionModeProvider?() ?? .defaultMode
        for mode in AgentPermissionMode.allCases {
            let item = NSMenuItem(title: mode.menuTitle, action: #selector(agentPermissionModePick(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = agentMode == mode ? .on : .off
            if mode == .yolo {
                item.attributedTitle = NSAttributedString(
                    string: mode.menuTitle,
                    attributes: [.foregroundColor: NSColor.systemRed]
                )
            }
            menu.addItem(item)
        }
        let agentNote = NSMenuItem(title: "Sitzungsbezogen: Anbieter-Konfigurationen bleiben unverändert.", action: nil, keyEquivalent: "")
        agentNote.isEnabled = false
        menu.addItem(agentNote)
        menu.addItem(NSMenuItem.separator())

        let canvasHeading = NSMenuItem(title: "Arbeitsfläche", action: nil, keyEquivalent: "")
        canvasHeading.isEnabled = false
        menu.addItem(canvasHeading)
        let currentScrim = backgroundScrimProvider?() ?? 0.18
        let brightness: [(Double, String)] = [
            (0.12, "Hell — Wallpaper im Vordergrund"),
            (0.18, "Ausgewogen — empfohlen"),
            (0.28, "Gedämpft — mehr Kontrast"),
            (0.38, "Dunkel — konzentriert"),
        ]
        for (value, title) in brightness {
            let item = NSMenuItem(title: title, action: #selector(backgroundScrimPick(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = abs(currentScrim - value) < 0.035 ? .on : .off
            menu.addItem(item)
        }
        let canvasBrightnessNote = NSMenuItem(title: "Helligkeit wird direkt auf dein Hintergrundbild angewendet.", action: nil, keyEquivalent: "")
        canvasBrightnessNote.isEnabled = false
        menu.addItem(canvasBrightnessNote)
        menu.addItem(NSMenuItem.separator())

        let overview = NSMenuItem(title: "Arbeitsübersicht anzeigen", action: #selector(openActivityOverviewFromSettings), keyEquivalent: "")
        overview.target = self
        overview.image = NSImage(systemSymbolName: "list.bullet.rectangle", accessibilityDescription: nil)
        menu.addItem(overview)
        let runOverview = NSMenuItem(title: "Run-Übersicht anzeigen", action: #selector(openRunOverviewFromSettings), keyEquivalent: "")
        runOverview.target = self
        runOverview.image = NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: nil)
        menu.addItem(runOverview)
        menu.addItem(NSMenuItem.separator())

        let layoutHeading = NSMenuItem(title: "Karten-Anordnung", action: nil, keyEquivalent: "")
        layoutHeading.isEnabled = false
        menu.addItem(layoutHeading)
        let layoutMode = autoArrangeModeProvider?() ?? currentAutoArrangeMode
        for mode in AutoArrangeMode.allCases {
            let item = NSMenuItem(title: mode.menuTitle, action: #selector(autoArrangeModePick(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = layoutMode == mode ? .on : .off
            menu.addItem(item)
        }
        let layoutNote = NSMenuItem(title: "„Fenster automatisch anordnen“ bleibt immer manuell verfügbar.", action: nil, keyEquivalent: "")
        layoutNote.isEnabled = false
        menu.addItem(layoutNote)
        let canvasNote = NSMenuItem(title: "Canvas: Leerer Raum scrollt · Pinch zoomt · ⌘0 zentriert.", action: nil, keyEquivalent: "")
        canvasNote.isEnabled = false
        menu.addItem(canvasNote)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: settingsButton.bounds.maxY + 6), in: settingsButton)
    }

    @objc private func confirmationModePick(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        onSelectConfirmationMode?(mode)
    }

    @objc private func autoArrangeModePick(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = AutoArrangeMode(rawValue: raw) else { return }
        onSelectAutoArrangeMode?(mode)
    }

    @objc private func agentPermissionModePick(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = AgentPermissionMode(rawValue: raw) else { return }
        onSelectAgentPermissionMode?(mode)
    }

    @objc private func backgroundScrimPick(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double else { return }
        onSelectBackgroundScrim?(value)
    }

    @objc private func openActivityOverviewFromSettings() {
        onOpenActivityOverview?()
    }

    @objc private func openRunOverviewFromSettings() {
        onOpenRunOverview?()
    }

    @objc private func providerMenuPick(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let provider = Provider.resolve(id: id) else { return }
        onOpenProvider?(provider)
    }

    @objc private func openBrowserFromMenu() {
        onOpenBrowser?()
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
