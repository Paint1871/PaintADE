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

/// A small pixel-HUD surface for the command rail. It deliberately avoids the
/// stock rounded macOS capsule so the persistent control strip reads as part
/// of PaintADE's pixel workspace instead of as a second system dock.
private final class PixelCommandRail: NSView {
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        retheme()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func retheme() {
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let notch: CGFloat = 6

        let surface = NSBezierPath()
        surface.move(to: NSPoint(x: rect.minX + notch, y: rect.minY))
        surface.line(to: NSPoint(x: rect.maxX - notch, y: rect.minY))
        surface.line(to: NSPoint(x: rect.maxX, y: rect.minY + notch))
        surface.line(to: NSPoint(x: rect.maxX, y: rect.maxY - notch))
        surface.line(to: NSPoint(x: rect.maxX - notch, y: rect.maxY))
        surface.line(to: NSPoint(x: rect.minX + notch, y: rect.maxY))
        surface.line(to: NSPoint(x: rect.minX, y: rect.maxY - notch))
        surface.line(to: NSPoint(x: rect.minX, y: rect.minY + notch))
        surface.close()

        Theme.card.withAlphaComponent(Theme.appearance == .dark ? 0.46 : 0.78).setFill()
        surface.fill()

        // The rail is one surface, not a top hairline with loose controls
        // hanging off its right edge. Keep a complete, quiet pixel outline
        // around the capsule so the settings control has a real end-stop.
        Theme.cursor.withAlphaComponent(Theme.appearance == .dark ? 0.46 : 0.64).setStroke()
        surface.lineWidth = 1
        surface.stroke()

        NSColor.white.withAlphaComponent(Theme.appearance == .dark ? 0.035 : 0.22).setStroke()
        let grid = NSBezierPath()
        for x in stride(from: rect.minX + 16, to: rect.maxX - 8, by: 16) {
            grid.move(to: NSPoint(x: x, y: rect.minY + 4))
            grid.line(to: NSPoint(x: x, y: rect.maxY - 4))
        }
        for y in stride(from: rect.minY + 8, to: rect.maxY - 4, by: 8) {
            grid.move(to: NSPoint(x: rect.minX + 4, y: y))
            grid.line(to: NSPoint(x: rect.maxX - 4, y: y))
        }
        grid.lineWidth = 0.5
        grid.stroke()

        Theme.cursor.withAlphaComponent(0.72).setFill()
        NSRect(x: rect.minX + 3, y: rect.maxY - 5, width: 2, height: 2).fill()
        NSRect(x: rect.maxX - 5, y: rect.minY + 3, width: 2, height: 2).fill()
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
        layer?.cornerRadius = 6

        icon.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Dictation")?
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

// MARK: - Grok Realtime status (persistent dock toggle)

/// The Realtime path is separate from Fusion push-to-talk, so it gets its
/// own compact control in the command dock. The color is intentionally
/// persistent: the user can see an active microphone session without opening
/// the Buddy or the Settings panel.
enum GrokVoiceDockState: Equatable {
    case off
    case starting
    case active
    case error(String)

    var color: NSColor {
        switch self {
        case .off: return Theme.textDim
        case .starting: return Accent.amber.color
        case .active: return Accent.mint.color
        case .error: return Accent.red.color
        }
    }

    var toolTip: String {
        switch self {
        case .off: return "Grok Voice off · click to start"
        case .starting: return "Grok Voice starting … · click to stop"
        case .active: return "Grok Voice active · click to stop"
        case .error(let reason): return "Grok Voice error: \(reason) · click to restart"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .off: return "Grok Voice off"
        case .starting: return "Grok Voice starting"
        case .active: return "Grok Voice active"
        case .error(let reason): return "Grok Voice error: \(reason)"
        }
    }
}

final class GrokVoiceStatusView: NSView {
    var onClick: (() -> Void)?

    private let icon = NSImageView()
    private let dot = NSView()
    private var pulse: CAShapeLayer?
    private var state: GrokVoiceDockState = .off

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        wantsLayer = true
        layer?.cornerRadius = 6

        icon.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Grok Voice")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        icon.frame = bounds
        addSubview(icon)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.frame = NSRect(x: 20, y: 20, width: 6, height: 6)
        addSubview(dot)

        updateTrackingAreas()
        applyState()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setState(_ state: GrokVoiceDockState) {
        guard self.state != state else { return }
        self.state = state
        applyState()
    }

    func retheme() {
        applyState()
    }

    private func applyState() {
        let color = state.color
        icon.contentTintColor = color.withAlphaComponent(state == .off ? 0.72 : 1)
        dot.layer?.backgroundColor = color.cgColor
        toolTip = state.toolTip
        setAccessibilityLabel(state.accessibilityLabel)
        if state == .active || state == .starting {
            startPulse()
        } else {
            stopPulse()
        }
    }

    private func startPulse() {
        stopPulse()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: 16, y: 16, width: 14, height: 14), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = state.color.withAlphaComponent(0.28).cgColor
        ring.lineWidth = 1
        layer?.addSublayer(ring)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0
        scale.toValue = 1.65
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.95
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = state == .starting ? 1.0 : 1.4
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
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { state.accessibilityLabel }
    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}

// MARK: - Input field

/// AppKit's stock field cell leaves single-line text optically high inside a
/// compact transparent field. Center it from the cell itself so the placeholder
/// and the live field editor share the same baseline.
private final class CenteredCommandFieldCell: NSTextFieldCell {
    /// Placeholder drawn by us (not via NSTextField.placeholderAttributedString)
    /// so we control vertical centering from the very first frame.
    var centeredPlaceholder: NSAttributedString?
    /// The field editor is a separate NSTextView. Keep the remembered
    /// placeholder out of the cell while that editor is active, otherwise a
    /// previous command can be painted underneath freshly typed text.
    var isEditing = false

    override func titleRect(forBounds rect: NSRect) -> NSRect {
        centeredTextRect(forBounds: rect)
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        centeredTextRect(forBounds: rect)
    }

    override func drawInterior(withFrame frameRect: NSRect, in controlView: NSView) {
        super.drawInterior(withFrame: frameRect, in: controlView)
        // When the field is empty and not being edited, draw our centered placeholder.
        if !isEditing, stringValue.isEmpty, let ph = centeredPlaceholder {
            ph.draw(in: centeredTextRect(forBounds: frameRect))
        }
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
    var onCommandCommit: ((String) -> Void)?
    var onEmptyCommit: (() -> Void)?
    var onEscape: (() -> Void)?
    var onTextChanged: (() -> Void)?
    var onBeginEditing: (() -> Void)?
    var onEndEditing: (() -> Void)?
    var onNavigate: ((Int) -> Bool)?
    var onTab: (() -> Bool)?

    private var history: [String] = []
    private var historyIndex: Int?
    private var placeholderText: String = ""
    private var appearanceObserver: NSObjectProtocol?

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
        layer?.cornerRadius = 5
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.clear.cgColor
        delegate = self
        target = self
        action = #selector(enterPressed)
        setPlaceholder("Enter a command")

        appearanceObserver = NotificationCenter.default.addObserver(
            forName: Theme.Appearance.changed, object: nil, queue: .main
        ) { [weak self] _ in self?.retheme() }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        if let appearanceObserver { NotificationCenter.default.removeObserver(appearanceObserver) }
    }

    private func retheme() {
        textColor = Theme.text
        setPlaceholder(placeholderText)
    }

    /// The command bar is a floating panel. Explicitly key it before handing
    /// the click to AppKit so a click always creates a live field editor,
    /// rather than merely bringing the decorative glass surface forward.
    override func mouseDown(with event: NSEvent) {
        (cell as? CenteredCommandFieldCell)?.isEditing = true
        needsDisplay = true
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    func setPlaceholder(_ text: String) {
        placeholderText = text
        var shown = text.replacingOccurrences(of: "\n", with: " ")
        if shown.count > 90 { shown = String(shown.prefix(90)) + "…" }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Theme.mono(13),
            // Brighter than textDim so the bar stays readable over bright wallpaper.
            .foregroundColor: Theme.text.withAlphaComponent(0.72),
        ]
        let attr = NSAttributedString(string: shown, attributes: attrs)
        // Draw via the cell's drawInterior so vertical centering works from
        // the first frame (NSTextField.placeholderAttributedString bypasses
        // the cell's rect overrides on initial display).
        (cell as? CenteredCommandFieldCell)?.centeredPlaceholder = attr
        placeholderAttributedString = nil
        toolTip = text.count > 90 ? text : nil
        needsDisplay = true
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            enterPressed()
        case #selector(NSResponder.cancelOperation(_:)):
            cancelOperation(nil)
        case #selector(NSResponder.insertTab(_:)):
            if onTab?() == true { return }
            super.doCommand(by: selector)
        default:
            super.doCommand(by: selector)
        }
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
        if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
            onCommandCommit?(text)
        } else {
            onCommit?(text)
        }
        stringValue = ""
        setPlaceholder(text) // the bar remembers what you last typed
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
        if onNavigate?(-1) == true { return }
        guard !history.isEmpty else { return }
        let index = (historyIndex ?? history.count) - 1
        guard index >= 0 else { return }
        historyIndex = index
        stringValue = history[index]
        currentEditor()?.selectedRange = NSRange(location: stringValue.count, length: 0)
    }

    override func moveDown(_ sender: Any?) {
        if onNavigate?(1) == true { return }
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
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            enterPressed()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancelOperation(nil)
            return true
        case #selector(NSResponder.insertTab(_:)):
            return onTab?() == true
        case #selector(NSResponder.moveUp(_:)):
            return onNavigate?(-1) == true
        case #selector(NSResponder.moveDown(_:)):
            return onNavigate?(1) == true
        default:
            return false
        }
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        (cell as? CenteredCommandFieldCell)?.isEditing = true
        needsDisplay = true
        layer?.borderColor = Theme.cursor.withAlphaComponent(0.5).cgColor
        // The caret color lives on the shared field editor, not the field.
        if let editor = currentEditor() as? NSTextView {
            editor.insertionPointColor = Theme.cursor
            // Vertically center the field editor's text to match the placeholder.
            let lineHeight = ceil((font?.ascender ?? 0) - (font?.descender ?? 0))
            let topInset = max(0, floor((bounds.height - lineHeight) / 2))
            editor.textContainerInset = NSSize(width: 0, height: topInset)
        }
        onBeginEditing?()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        (cell as? CenteredCommandFieldCell)?.isEditing = false
        needsDisplay = true
        layer?.borderColor = NSColor.clear.cgColor
        onEndEditing?()
    }

    func controlTextDidChange(_ notification: Notification) {
        onTextChanged?()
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
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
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
        label.font = Theme.mono(12)
        label.textColor = Theme.text.withAlphaComponent(0.82)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold))
        chevron.contentTintColor = Theme.text.withAlphaComponent(0.55)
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

    func retheme() {
        label.textColor = Theme.text.withAlphaComponent(0.82)
        chevron.contentTintColor = Theme.text.withAlphaComponent(0.55)
    }
}

// MARK: - Command bar controller

/// The persistent glass bar at the bottom: Fusion mic state, Grok Realtime
/// state, transcript/input field + project/search/+ menus. Replaces the old
/// icon dock and listening pill.
final class CommandBarController {
    let panel: CommandBarPanel
    private let container: CommandBarContainer
    private let capsule: PixelCommandRail
    private let mic: MicStatusView
    private let grokVoice: GrokVoiceStatusView
    let field: CommandField
    private let projectTrigger: BarButton
    private let projectTriggerContent = ProjectTriggerView()
    private let searchButton: BarButton
    private let arrangeButton: BarButton
    private let plusButton: BarButton
    private let settingsButton: BarButton
    private var searchIcon: NSImageView?
    private var arrangeIcon: NSImageView?
    private var plusIcon: NSImageView?
    private var settingsIcon: NSImageView?
    private var barHairline: NSView?
    private var voiceHairline: NSView?
    private var appearanceObserver: NSObjectProtocol?

    // Closures wired by AppDelegate
    var onOpenProvider: ((Provider) -> Void)?
    var onOpenBrowser: (() -> Void)?
    var onTypedCommand: ((String) -> Bool)?
    var onCommandCommit: ((String) -> Void)?
    var onNewProject: (() -> Void)?
    var onOpenProject: (() -> Void)?
    var onRequestKeyReturn: (() -> Void)?
    var onEmptyCommit: (() -> Void)?
    var onCommandTextChanged: ((String) -> Void)?
    var onCommandFocusChanged: ((Bool) -> Void)?
    var onCommandEscape: (() -> Void)?
    var onCommandNavigate: ((Int) -> Bool)?
    var onCommandTab: (() -> Bool)?
    var onMicClick: (() -> Void)?
    var onGrokVoiceClick: (() -> Void)?
    var onOpenCommandCenter: (() -> Void)?
    var onOpenActivityOverview: (() -> Void)?
    var onArrangeWindows: (() -> Void)?
    var onOpenSettings: (() -> Void)?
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
    private var wantsPresentation = false
    /// AppKit can briefly report no screen while moving into a full-screen
    /// Space. Keep the bar on its last real workspace instead of silently
    /// falling back to the primary display.
    private var workspaceFrameResolver = WorkspaceFrameResolver()
    /// The command dock belongs to the PaintADE background Space. Keeping it
    /// as a child window prevents a floating panel from remaining on the
    /// desktop that was active before PaintADE entered fullscreen.
    private weak var attachedParent: NSWindow?

    private static let capsuleW: CGFloat = 594
    private static let capsuleH: CGFloat = 40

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
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.acceptsMouseMovedEvents = false
        panel.becomesKeyOnlyIfNeeded = true // field clicks key the panel; mic/menu clicks don't
        panel.isFloatingPanel = true

        container = CommandBarContainer(frame: NSRect(origin: .zero, size: NSSize(width: Self.capsuleW, height: Self.capsuleH)))
        panel.contentView = container

        capsule = PixelCommandRail(frame: NSRect(x: 0, y: 0, width: Self.capsuleW, height: Self.capsuleH))
        capsule.frame = NSRect(x: 0, y: 0, width: Self.capsuleW, height: Self.capsuleH)
        container.addSubview(capsule)

        // Zones left→right inside the compact capsule.
        mic = MicStatusView()
        mic.frame = NSRect(x: 6, y: 5, width: 30, height: 30)
        capsule.addSubview(mic)

        let hairline = NSView()
        hairline.wantsLayer = true
        hairline.layer?.backgroundColor = Theme.border.cgColor
        hairline.frame = NSRect(x: 44, y: 8, width: 1, height: 24)
        capsule.addSubview(hairline)
        barHairline = hairline

        grokVoice = GrokVoiceStatusView()
        grokVoice.frame = NSRect(x: 50, y: 5, width: 30, height: 30)
        capsule.addSubview(grokVoice)

        let voiceHairline = NSView()
        voiceHairline.wantsLayer = true
        voiceHairline.layer?.backgroundColor = Theme.border.cgColor
        voiceHairline.frame = NSRect(x: 84, y: 8, width: 1, height: 24)
        capsule.addSubview(voiceHairline)
        self.voiceHairline = voiceHairline

        field = CommandField()
        field.frame = NSRect(x: 90, y: 4, width: 254, height: 32)
        // Keep the editor above the glass surface. This makes its hit target
        // unambiguous on both NSGlassEffectView and fallback materials.
        container.addSubview(field)
        panel.commandField = field

        projectTrigger = BarButton(content: projectTriggerContent, frame: NSRect(x: 350, y: 4, width: 112, height: 32), cornerRadius: 4, accessibilityLabel: "Switch project")
        capsule.addSubview(projectTrigger)

        let actionDivider = NSView()
        actionDivider.wantsLayer = true
        actionDivider.layer?.backgroundColor = Theme.border.cgColor
        actionDivider.frame = NSRect(x: 468, y: 8, width: 1, height: 24)
        capsule.addSubview(actionDivider)

        let iconCfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        let iconTint = Theme.text.withAlphaComponent(0.72)

        let search = NSImageView()
        search.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Command search")?
            .withSymbolConfiguration(iconCfg)
        search.contentTintColor = iconTint
        search.imageScaling = .scaleNone
        search.imageAlignment = .alignCenter
        searchButton = BarButton(content: search, frame: NSRect(x: 476, y: 4, width: 26, height: 32), cornerRadius: 4, accessibilityLabel: "Command search")
        searchButton.toolTip = "Command search (⌥ Space)"
        capsule.addSubview(searchButton)
        searchIcon = search

        let arrange = NSImageView()
        arrange.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: "Arrange windows")?
            .withSymbolConfiguration(iconCfg)
        arrange.contentTintColor = iconTint
        arrange.imageScaling = .scaleNone
        arrange.imageAlignment = .alignCenter
        arrangeButton = BarButton(content: arrange, frame: NSRect(x: 504, y: 4, width: 26, height: 32), cornerRadius: 4, accessibilityLabel: "Arrange windows")
        arrangeButton.toolTip = "Arrange windows"
        capsule.addSubview(arrangeButton)
        arrangeIcon = arrange

        let plus = NSImageView()
        plus.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New window")?
            .withSymbolConfiguration(iconCfg)
        plus.contentTintColor = iconTint
        plus.imageScaling = .scaleNone
        plus.imageAlignment = .alignCenter
        plusButton = BarButton(content: plus, frame: NSRect(x: 532, y: 4, width: 26, height: 32), cornerRadius: 4, accessibilityLabel: "New window")
        capsule.addSubview(plusButton)
        plusIcon = plus

        let settings = NSImageView()
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")?
            .withSymbolConfiguration(iconCfg)
        settings.contentTintColor = iconTint
        settings.imageScaling = .scaleNone
        settings.imageAlignment = .alignCenter
        settingsButton = BarButton(content: settings, frame: NSRect(x: 560, y: 4, width: 26, height: 32), cornerRadius: 4, accessibilityLabel: "Settings")
        settingsButton.toolTip = "Settings"
        capsule.addSubview(settingsButton)
        settingsIcon = settings

        updateHitRects()

        // Wire actions only after every stored property exists (Swift requires
        // full initialization before closures may capture self).
        mic.onClick = { [weak self] in self?.onMicClick?() }
        grokVoice.onClick = { [weak self] in self?.onGrokVoiceClick?() }
        field.onCommit = { [weak self] text in
            guard let self else { return }
            let handledByCommandSearch = self.onTypedCommand?(text) ?? false
            if handledByCommandSearch {
                self.blurFieldOnly()
            } else {
                self.blurField()
            }
        }
        field.onCommandCommit = { [weak self] text in
            guard let self else { return }
            self.onCommandCommit?(text)
            self.blurField()
        }
        field.onEmptyCommit = { [weak self] in self?.onEmptyCommit?() }
        field.onEscape = { [weak self] in
            self?.onCommandEscape?()
            self?.onRequestKeyReturn?()
        }
        field.onTextChanged = { [weak self] in
            guard let self else { return }
            self.onCommandTextChanged?(self.field.stringValue)
        }
        field.onBeginEditing = { [weak self] in self?.onCommandFocusChanged?(true) }
        field.onEndEditing = { [weak self] in self?.onCommandFocusChanged?(false) }
        field.onNavigate = { [weak self] delta in self?.onCommandNavigate?(delta) ?? false }
        field.onTab = { [weak self] in self?.onCommandTab?() ?? false }
        projectTrigger.onClick = { [weak self] in self?.popProjectMenu() }
        searchButton.onClick = { [weak self] in self?.onOpenCommandCenter?() }
        arrangeButton.onClick = { [weak self] in self?.onArrangeWindows?() }
        plusButton.onClick = { [weak self] in self?.popProviderMenu() }
        settingsButton.onClick = { [weak self] in self?.onOpenSettings?() }

        appearanceObserver = NotificationCenter.default.addObserver(
            forName: Theme.Appearance.changed, object: nil, queue: .main
        ) { [weak self] _ in self?.retheme() }
    }

    deinit {
        if let appearanceObserver { NotificationCenter.default.removeObserver(appearanceObserver) }
    }

    private func retheme() {
        let tint = Theme.text.withAlphaComponent(0.72)
        capsule.retheme()
        grokVoice.retheme()
        searchIcon?.contentTintColor = tint
        arrangeIcon?.contentTintColor = tint
        plusIcon?.contentTintColor = tint
        settingsIcon?.contentTintColor = tint
        projectTriggerContent.retheme()
        barHairline?.layer?.backgroundColor = Theme.border.cgColor
        voiceHairline?.layer?.backgroundColor = Theme.border.cgColor
    }

    // MARK: Public API

    /// Reassert the physical Space anchor after setup and native fullscreen
    /// transitions. A hidden, not-yet-presented dock stays hidden when the
    /// child relationship is installed.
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
        guard wantsPresentation && wasVisible else {
            panel.orderOut(nil)
            return
        }
        panel.orderFront(nil)
    }

    func show() {
        wantsPresentation = true
        guard positionAtBottom() else { return }
        panel.orderFront(nil)
    }

    /// Called after the workspace changes displays or completes a full-screen
    /// transition. A deferred first show is retried here, but never anchored
    /// to an unrelated primary display.
    @discardableResult
    func reanchorWorkspace() -> Bool {
        guard positionAtBottom() else { return false }
        if wantsPresentation { panel.orderFront(nil) }
        return true
    }

    @discardableResult
    func positionAtBottom() -> Bool {
        guard let f = workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame) else { return false }
        let x = f.minX + (f.width - panel.frame.width) / 2
        let y = f.minY + 10
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        return true
    }

    func setListening(_ listening: Bool) {
        mic.setListening(listening)
        if listening {
            field.setPlaceholder("Listening …")
        }
    }

    func setGrokVoiceState(_ state: GrokVoiceDockState) {
        grokVoice.setState(state)
    }

    /// Voice is an opt-in part of the workspace. In text-only mode reclaim
    /// the left side of the dock for the command field instead of leaving two
    /// inactive microphone affordances visible.
    func setVoiceControlsVisible(_ visible: Bool) {
        mic.isHidden = !visible
        grokVoice.isHidden = !visible
        barHairline?.isHidden = !visible
        voiceHairline?.isHidden = !visible
        field.frame = NSRect(
            x: visible ? 90 : 6,
            y: 4,
            width: visible ? 254 : 338,
            height: 32
        )
    }

    func setLastTranscript(_ text: String) {
        guard !text.isEmpty else { return }
        field.setPlaceholder(text)
    }

    var commandText: String { field.stringValue }

    func focusCommandField() {
        if panel.firstResponder === field || panel.firstResponder === field.currentEditor() {
            return
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    /// AppKit may briefly replace the field editor while an attached child
    /// window is relaid out. Restore the editor without selecting its text so
    /// the next physical key appends instead of replacing the query.
    func ensureCommandFieldFocus() {
        focusCommandField()
    }

    func setCommandText(_ text: String) {
        field.stringValue = text
        field.currentEditor()?.selectedRange = NSRange(location: text.count, length: 0)
    }

    func clearCommandField() {
        let previousText = field.stringValue
        field.stringValue = ""
        if !previousText.isEmpty {
            field.setPlaceholder(previousText)
        }
    }

    func setProjectLabel(_ text: String) {
        projectTriggerContent.setText(text)
    }

    func setYoloMode(_ enabled: Bool) {
        isYoloMode = enabled
        refreshSettingsPresentation()
    }

    /// Refreshes the compact Settings affordance after either of the two
    /// independent safety scopes changes. The dock must not collapse them into
    /// one ambiguous "YOLO active" label.
    func refreshSettingsStatus() {
        refreshSettingsPresentation()
    }

    func setAutoArrangeMode(_ mode: AutoArrangeMode) {
        currentAutoArrangeMode = mode
        refreshSettingsPresentation()
    }

    private func refreshSettingsPresentation() {
        // Keep the gear's accent quiet, but make its tooltip precise: PaintADE
        // confirmations and provider-window rights are separate scopes.
        settingsButton.setPersistentAccent(isYoloMode ? Theme.controlFocus : nil)
        let appSafety = isYoloMode ? "YOLO" : "Standard"
        let agentRights: String = {
            switch agentPermissionModeProvider?() ?? .defaultMode {
            case .normal: return "Normal"
            case .automatic: return "Auto"
            case .yolo: return "CLI YOLO"
            }
        }()
        settingsButton.toolTip = "Settings · Layout: \(currentAutoArrangeMode.title) · App safety: \(appSafety) · Agent rights: \(agentRights)"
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
        container.hitRects = [capsule.frame]
    }

    // MARK: Menus (pop UPWARD — bar sits at the screen bottom)

    private func popProjectMenu() {
        let items = projectMenuModel?() ?? [.project(id: "", name: "(Default)", isCurrent: true), .separator, .new, .open]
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
                let mi = NSMenuItem(title: "New project…", action: #selector(projectMenuNew), keyEquivalent: "")
                mi.target = self
                menu.addItem(mi)
            case .open:
                let mi = NSMenuItem(title: "Open project…", action: #selector(projectMenuOpen), keyEquivalent: "")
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
        let browser = NSMenuItem(title: "Open browser", action: #selector(openBrowserFromMenu), keyEquivalent: "")
        browser.target = self
        browser.image = NSImage(systemSymbolName: "safari", accessibilityDescription: nil)
        menu.addItem(browser)
        let mission = NSMenuItem(title: "Mission Control", action: #selector(openMissionControlFromMenu), keyEquivalent: "")
        mission.target = self
        mission.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
        menu.addItem(mission)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: plusButton.bounds.maxY + 6), in: plusButton)
    }

    @objc private func providerMenuPick(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let provider = Provider.resolve(id: id) else { return }
        onOpenProvider?(provider)
    }

    @objc private func openBrowserFromMenu() {
        onOpenBrowser?()
    }

    @objc private func openMissionControlFromMenu() {
        onOpenActivityOverview?()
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

private final class CommandFeedbackPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The collapsed feedback state is deliberately just a quiet line of text.
/// When the history is opened, the same surface gains a restrained pixel-glass
/// frame so the extra rows remain legible without changing the dock itself.
private final class CommandFeedbackSurface: NSView {
    var showsHistorySurface = false {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard showsHistorySurface else { return }

        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
        Theme.card.withAlphaComponent(Theme.appearance == .dark ? 0.78 : 0.92).setFill()
        path.fill()
        Theme.cursor.withAlphaComponent(Theme.appearance == .dark ? 0.28 : 0.42).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// Compact status strip above the command dock. It is intentionally session
/// only and uses the same pixel-glass language as the dock and launcher.
final class CommandFeedbackPanelController {
    private let panel: CommandFeedbackPanel
    private let surface: CommandFeedbackSurface
    private let summaryButton: NSButton
    private let historyStack: NSStackView
    private let center: CommandFeedbackCenter
    private var expanded = false
    private var wantsPresentation = false
    private var frameResolver = WorkspaceFrameResolver()
    private var observer: NSObjectProtocol?
    private weak var attachedParent: NSWindow?

    var screenProvider: (() -> NSScreen?)?

    private static let compactWidth: CGFloat = 420
    private static let compactHeight: CGFloat = 26
    private static let expandedWidth: CGFloat = 620
    private static let expandedHeight: CGFloat = 262

    init(center: CommandFeedbackCenter) {
        self.center = center
        panel = CommandFeedbackPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.compactWidth, height: Self.compactHeight),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.isFloatingPanel = true

        surface = CommandFeedbackSurface(frame: NSRect(
            x: 0, y: 0,
            width: Self.compactWidth,
            height: Self.compactHeight
        ))
        surface.autoresizingMask = [.width, .height]
        panel.contentView = surface

        summaryButton = NSButton(frame: NSRect(
            x: 0, y: 0,
            width: Self.compactWidth,
            height: Self.compactHeight
        ))
        summaryButton.isBordered = false
        summaryButton.alignment = .center
        summaryButton.font = Theme.mono(9)
        summaryButton.contentTintColor = Theme.textDim
        summaryButton.lineBreakMode = .byTruncatingTail
        summaryButton.setAccessibilityLabel("Show command feedback")
        surface.addSubview(summaryButton)

        historyStack = NSStackView()
        historyStack.orientation = .vertical
        historyStack.alignment = .width
        historyStack.spacing = 6
        historyStack.translatesAutoresizingMaskIntoConstraints = false
        historyStack.isHidden = true
        surface.addSubview(historyStack)
        NSLayoutConstraint.activate([
            historyStack.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 12),
            historyStack.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -12),
            historyStack.topAnchor.constraint(equalTo: summaryButton.bottomAnchor, constant: 3),
        ])
        summaryButton.target = self
        summaryButton.action = #selector(toggleExpanded)

        center.onChanged = { [weak self] entries in self?.render(entries) }
        observer = NotificationCenter.default.addObserver(
            forName: Theme.Appearance.changed, object: nil, queue: .main
        ) { [weak self] _ in self?.render(self?.center.entries ?? []) }
        render([])
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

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
        guard wantsPresentation && wasVisible else {
            panel.orderOut(nil)
            return
        }
        panel.orderFront(nil)
    }

    func show() {
        wantsPresentation = true
        guard position() else { return }
        panel.orderFront(nil)
    }

    func reanchorWorkspace() {
        guard wantsPresentation else { return }
        if position() { panel.orderFront(nil) }
    }

    private func position() -> Bool {
        guard let frame = frameResolver.resolve(screenProvider?()?.visibleFrame) else { return false }
        let height = expanded ? Self.expandedHeight : Self.compactHeight
        let width = expanded ? Self.expandedWidth : Self.compactWidth
        let x = frame.minX + (frame.width - width) / 2
        panel.setFrame(NSRect(x: x, y: frame.minY + 54, width: width, height: height), display: true)

        summaryButton.frame = expanded
            ? NSRect(x: 10, y: 5, width: width - 20, height: 32)
            : NSRect(x: 0, y: 0, width: width, height: Self.compactHeight)
        surface.showsHistorySurface = expanded
        return true
    }

    @objc private func toggleExpanded() {
        expanded.toggle()
        historyStack.isHidden = !expanded
        _ = position()
    }

    private func render(_ entries: [CommandFeedbackEntry]) {
        if let latest = entries.first {
            let source = latest.sourceLabel ?? (latest.source == .voice ? "VOICE" : "TEXT")
            let target = latest.targetName.map { " → \($0)" } ?? ""
            summaryButton.title = "\(latest.state.label)  ·  \(source)\(target)  ·  \(short(latest.detail, 58))"
            summaryButton.contentTintColor = color(for: latest.state)
            summaryButton.toolTip = latest.input
            wantsPresentation = true
        } else {
            summaryButton.title = "COMMAND FEEDBACK  ·  ready"
            summaryButton.contentTintColor = Theme.textDim
            summaryButton.toolTip = nil
        }
        historyStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for entry in entries.prefix(8) { historyStack.addArrangedSubview(makeRow(entry)) }
        if entries.count > 8 {
            let more = NSTextField(labelWithString: "+ \(entries.count - 8) more entries")
            more.font = Theme.mono(9)
            more.textColor = Theme.textDim
            more.alignment = .right
            historyStack.addArrangedSubview(more)
        }
        if expanded { _ = position() }
    }

    private func makeRow(_ entry: CommandFeedbackEntry) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.layer?.backgroundColor = color(for: entry.state).cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(dot)
        let label = NSTextField(labelWithString: rowText(entry))
        label.font = Theme.mono(9)
        label.textColor = Theme.text.withAlphaComponent(0.84)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            dot.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    private func rowText(_ entry: CommandFeedbackEntry) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(entry.createdAt)))
        let age = seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m"
        let source = entry.sourceLabel ?? (entry.source == .voice ? "VOICE" : "TEXT")
        let target = entry.targetName.map { " → \($0)" } ?? ""
        let related = entry.annotation.map { " · \($0)" } ?? ""
        return "\(entry.state.label.padding(toLength: 14, withPad: " ", startingAt: 0)) \(source.padding(toLength: 12, withPad: " ", startingAt: 0)) \(short(entry.detail, 48))\(related)\(target)  \(age)"
    }

    private func short(_ value: String, _ limit: Int) -> String {
        let oneLine = value.replacingOccurrences(of: "\n", with: " ")
        return oneLine.count > limit ? String(oneLine.prefix(max(0, limit - 1))) + "…" : oneLine
    }

    private func color(for state: CommandFeedbackState) -> NSColor {
        switch state {
        case .routing, .delivering: return Accent.cyan.color
        case .awaitingConfirmation: return Accent.amber.color
        case .queued, .delivered: return Accent.blue.color
        case .working: return Accent.purple.color
        case .completed: return Accent.mint.color
        case .failed: return Accent.red.color
        case .cancelled, .expired: return Accent.amber.color
        }
    }
}
