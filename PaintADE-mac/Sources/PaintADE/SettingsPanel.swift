import AppKit
import ObjectiveC

/// Decorative artwork must never participate in the window's fitting size.
/// NSImageView otherwise exposes the bitmap's intrinsic dimensions to the
/// content host, which can make AppKit expand the settings panel to the image
/// size during the next layout pass.
private final class SettingsTextureView: NSImageView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

/// Top-down document view so scroll position (0,0) is the top of the content.
private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Selectable option row inside a detail page.
private final class SettingsRow: NSButton {
    var onPick: (() -> Void)?
    private var tracking: NSTrackingArea?
    private let isSelected: Bool
    private let isDestructive: Bool

    init(isSelected: Bool, isDestructive: Bool = false) {
        self.isSelected = isSelected
        self.isDestructive = isDestructive
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = isSelected
            ? (isDestructive ? Accent.amber.color : Theme.cursor).withAlphaComponent(0.14).cgColor
            : SettingsSurface.fill.cgColor
        layer?.borderWidth = isSelected ? 1 : 0
        layer?.borderColor = (isDestructive ? Accent.amber.color : Theme.cursor)
            .withAlphaComponent(0.42).cgColor
        contentTintColor = .clear
        target = self
        action = #selector(handlePick)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func handlePick() { onPick?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if !isSelected {
            layer?.backgroundColor = SettingsSurface.hoverFill.cgColor
        }
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = isSelected
            ? (isDestructive ? Accent.amber.color : Theme.cursor).withAlphaComponent(0.14).cgColor
            : SettingsSurface.fill.cgColor
    }
}

/// Sidebar nav item (left column).
private final class SidebarItemButton: NSButton {
    var onPick: (() -> Void)?
    private var tracking: NSTrackingArea?
    private let active: Bool

    init(title: String, symbol: String, active: Bool) {
        self.active = active
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.backgroundColor = active
            ? Theme.cursor.withAlphaComponent(0.18).cgColor
            : NSColor.clear.cgColor
        contentTintColor = .clear
        target = self
        action = #selector(fire)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 36).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
        setAccessibilityValue(active ? "Selected" : "Not selected")
        setAccessibilityHelp("Open \(title) settings")

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        icon.contentTintColor = active
            ? Theme.cursor
            : Theme.text.withAlphaComponent(0.55)
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)

        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 13, weight: active ? .semibold : .medium)
        label.textColor = active
            ? Theme.text.withAlphaComponent(0.95)
            : Theme.text.withAlphaComponent(0.62)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func fire() { onPick?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if !active {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        }
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = active
            ? Theme.cursor.withAlphaComponent(0.18).cgColor
            : NSColor.clear.cgColor
    }
}

// MARK: - Categories

private enum SettingsCategory: Int, CaseIterable {
    case overview
    case connections
    case voice
    case agents
    case workspace
    case shortcuts
    case safety
    case activity

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .connections: return "Connections"
        case .voice: return "Voice"
        case .agents: return "Agent rights"
        case .workspace: return "Workspace"
        case .shortcuts: return "Shortcuts"
        case .safety: return "App safety"
        case .activity: return "Activity"
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "rectangle.grid.2x2"
        case .connections: return "point.3.connected.trianglepath.dotted"
        case .voice: return "waveform"
        case .agents: return "person.badge.key"
        case .workspace: return "rectangle.3.group"
        case .shortcuts: return "keyboard"
        case .safety: return "shield.checkered"
        case .activity: return "list.bullet.rectangle"
        }
    }

    var pageTitle: String {
        switch self {
        case .overview: return "Overview"
        case .connections: return "Connections"
        case .voice: return "Voice"
        case .agents: return "Agent rights"
        case .workspace: return "Workspace"
        case .shortcuts: return "Shortcuts"
        case .safety: return "App safety"
        case .activity: return "Activity"
        }
    }

    var pageSubtitle: String {
        switch self {
        case .overview: return "Your current mode, provider paths, and cost guidance."
        case .connections: return "Provider access, OAuth, and local credentials."
        case .voice: return "Realtime Voice, speech output, and your pixel Buddy."
        case .agents: return "Permissions for new provider windows and peer work."
        case .workspace: return "Wallpaper, readability, and card arrangement."
        case .shortcuts: return "Keyboard shortcuts and command-center access."
        case .safety: return "PaintADE confirmations for risky actions."
        case .activity: return "Mission Control: team, memory, progress, and the sticky note."
        }
    }

    var groupTitle: String {
        switch self {
        case .overview, .connections, .voice: return "SETUP"
        case .agents, .workspace: return "WORKSPACE"
        case .shortcuts, .safety, .activity: return "APP"
        }
    }
}

private enum SettingsSurface {
    static var fill: NSColor {
        Theme.appearance == .light
            ? NSColor.black.withAlphaComponent(0.045)
            : NSColor.white.withAlphaComponent(0.045)
    }

    static var hoverFill: NSColor {
        Theme.appearance == .light
            ? NSColor.black.withAlphaComponent(0.075)
            : NSColor.white.withAlphaComponent(0.085)
    }
}

/// Floating settings: left sidebar categories + right detail page (reference: sidebar prefs UI).
final class SettingsPanel {
    private let panel: NSPanel
    private let glass: GlassSurface
    private var isPresented = false
    private var wantsPresentation = false
    private var outsideClickMonitor: Any?
    private var keyDownMonitor: Any?
    private var workspaceFrameResolver = WorkspaceFrameResolver()
    private weak var attachedParent: NSWindow?
    private var selectedCategory: SettingsCategory = .overview

    var configProvider: (() -> AppConfig)?
    var onSaveAPIKeys: ((_ groq: String?, _ dashscope: String?) -> Void)?
    var onSelectSTTEngine: ((String) -> Void)?
    var onSelectTTSEngine: ((String) -> Void)?
    var onTestVoice: (() -> Void)?
    var voiceInterfaceEnabledProvider: (() -> Bool)?
    var onSelectVoiceInterfaceEnabled: ((Bool) -> Void)?
    var grokOAuthStatusProvider: (() -> String)?
    var grokRealtimeStatusProvider: (() -> String)?
    var grokRealtimeRunningProvider: (() -> Bool)?
    var grokVoiceProvider: (() -> String)?
    var grokBuddyEnabledProvider: (() -> Bool)?
    var onConnectGrokOAuth: (() -> Void)?
    var onStartGrokRealtime: (() -> Void)?
    var onStopGrokRealtime: (() -> Void)?
    var onSelectGrokVoice: ((String) -> Void)?
    var onSelectGrokBuddyEnabled: ((Bool) -> Void)?

    var confirmationModeProvider: (() -> String)?
    var onSelectConfirmationMode: ((String) -> Void)?
    var agentPermissionModeProvider: (() -> AgentPermissionMode)?
    var onSelectAgentPermissionMode: ((AgentPermissionMode) -> Void)?
    var backgroundScrimProvider: (() -> Double)?
    var onSelectBackgroundScrim: ((Double) -> Void)?
    var wallpaperProvider: (() -> String?)?
    var onSelectWallpaper: ((String) -> Void)?
    var onChooseCustomWallpaper: (() -> Void)?
    var onRemoveWallpaper: (() -> Void)?
    var autoArrangeModeProvider: (() -> AutoArrangeMode)?
    var onSelectAutoArrangeMode: ((AutoArrangeMode) -> Void)?
    var onOpenActivityOverview: (() -> Void)?
    var activityOverviewProvider: (() -> WorkspaceActivityOverview)?
    var screenProvider: (() -> NSScreen?)?

    private var groqField: NSSecureTextField?
    private var dashscopeField: NSSecureTextField?
    private var keysStatusLabel: NSTextField?

    private static let width: CGFloat = 820
    private static let height: CGFloat = 560
    private static let sidebarW: CGFloat = 188
    private static let pad: CGFloat = 16
    private static let cardInset: CGFloat = 12
    private static let accentGold = Theme.cursor

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.height),
            styleMask: [.borderless, .titled, .fullSizeContentView],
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
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.setAccessibilityElement(true)
        panel.setAccessibilityLabel("PaintADE settings")

        glass = Theme.makeGlass(cornerRadius: 18, tintAlpha: max(Theme.glassAlphaPopup, 0.58))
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
        // Every new Settings session starts with a compact overview. Keeping a
        // previous deep page while the panel is open is useful; reopening the
        // panel should always give the user a reliable orientation point.
        selectedCategory = .overview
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
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
            self.keyDownMonitor = nil
        }
        groqField = nil
        dashscopeField = nil
        keysStatusLabel = nil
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

    /// Reassert Settings as the topmost PaintADE child after AppKit or a
    /// terminal card has reordered sibling windows during a Space transition.
    /// The panel stays attached to the workspace anchor; it never follows the
    /// active desktop as an independent floating window.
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
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.isPresented,
                  self.panel.isVisible,
                  self.panel.frame == frame else { return }
            self.panel.setFrame(frame, display: true)
        }
    }

    private func presentAnchored() {
        isPresented = true
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        Theme.animate(duration: 0.16, timingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in
            self?.panel.animator().alphaValue = 1
        }
        DispatchQueue.main.async { [weak self] in
            self?.installDismissMonitor()
        }
    }

    @discardableResult
    private func rebuild() -> Bool {
        glass.clearContent()
        groqField = nil
        dashscopeField = nil
        keysStatusLabel = nil

        let resolvedScreen = workspaceFrameResolver.resolve(screenProvider?()?.visibleFrame)
        // A missing frame is a transient workspace state, not permission to
        // jump to the primary monitor. The caller retries after the Space
        // transition has published the PaintADE screen again.
        guard let screen = resolvedScreen else { return false }

        let availableH = max(320, screen.height - 60)
        let preferredH: CGFloat = {
            switch selectedCategory {
            case .overview, .connections, .voice, .workspace:
                return Self.height
            case .agents, .safety:
                // Short pages should read like focused preference panes, not
                // like a mostly empty canvas-sized modal.
                return 420
            case .shortcuts, .activity:
                return 400
            }
        }()
        let targetH = min(preferredH, availableH)
        let targetW = min(Self.width, screen.width - 40)

        // Root: sidebar | divider | detail
        let texture = SettingsTextureView()
        if let textureURL = Bundle.main.url(forResource: "paintade-settings-texture", withExtension: "png") {
            texture.image = NSImage(contentsOf: textureURL)
        }
        texture.imageScaling = .scaleAxesIndependently
        texture.alphaValue = 0.08
        texture.isEditable = false
        texture.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(texture)

        let root = NSView(frame: .zero)
        root.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(root)

        let sidebar = makeSidebar(height: targetH - Self.pad * 2)
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebar)

        let divider = NSView(frame: .zero)
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(divider)

        // The detail pane starts after the sidebar, divider and its 16pt leading gap.
        // Keep this width in sync with the root constraints so cards never bleed out
        // of the panel on the right edge.
        let detailWidth = targetW - Self.sidebarW - Self.pad * 2 - 1 - 16
        let detail = makeDetailPane(width: detailWidth, height: targetH - Self.pad * 2)
        detail.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(detail)

        NSLayoutConstraint.activate([
            texture.topAnchor.constraint(equalTo: glass.topAnchor),
            texture.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            texture.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            texture.bottomAnchor.constraint(equalTo: glass.bottomAnchor),

            root.topAnchor.constraint(equalTo: glass.topAnchor, constant: Self.pad),
            root.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: Self.pad),
            root.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -Self.pad),
            root.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -Self.pad),

            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: Self.sidebarW),

            divider.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -4),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),

            detail.topAnchor.constraint(equalTo: root.topAnchor),
            detail.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 16),
            detail.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            detail.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        let x = screen.minX + (screen.width - targetW) / 2
        let y = screen.minY + (screen.height - targetH) / 2
        panel.setFrame(NSRect(x: x, y: y, width: targetW, height: targetH), display: true)
        glass.layoutSubtreeIfNeeded()
        return true
    }

    // MARK: Sidebar

    private func makeSidebar(height: CGFloat) -> NSView {
        let box = NSView(frame: .zero)
        let stackWidth = Self.sidebarW - 8
        let paddedTextWidth = Self.sidebarW - 20
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)

        let header = NSTextField(labelWithString: "PAINTADE")
        header.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
        header.textColor = Theme.cursor.withAlphaComponent(0.9)
        header.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(header)

        let headerDetail = NSTextField(labelWithString: "SETTINGS")
        headerDetail.font = NSFont.monospacedSystemFont(ofSize: 8, weight: .medium)
        headerDetail.textColor = Theme.text.withAlphaComponent(0.46)
        headerDetail.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(headerDetail)

        let spacer = NSView(frame: .zero)
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.heightAnchor.constraint(equalToConstant: 16).isActive = true
        stack.addArrangedSubview(spacer)

        var lastGroup: String?
        for cat in SettingsCategory.allCases {
            if lastGroup != cat.groupTitle {
                if lastGroup != nil {
                    let groupSpacer = NSView(frame: .zero)
                    groupSpacer.translatesAutoresizingMaskIntoConstraints = false
                    groupSpacer.heightAnchor.constraint(equalToConstant: 8).isActive = true
                    stack.addArrangedSubview(groupSpacer)
                }
                let group = NSTextField(labelWithString: cat.groupTitle)
                group.font = NSFont.systemFont(ofSize: 9, weight: .semibold)
                group.textColor = Theme.text.withAlphaComponent(0.38)
                group.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(group)
                group.widthAnchor.constraint(equalToConstant: paddedTextWidth).isActive = true
                group.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 12).isActive = true
                lastGroup = cat.groupTitle
            }
            let item = SidebarItemButton(
                title: cat.title,
                symbol: cat.symbol,
                active: cat == selectedCategory
            )
            item.onPick = { [weak self] in
                guard let self, self.selectedCategory != cat else { return }
                self.selectedCategory = cat
                _ = self.rebuild()
            }
            stack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalToConstant: stackWidth).isActive = true
        }

        let flex = NSView(frame: .zero)
        flex.translatesAutoresizingMaskIntoConstraints = false
        flex.setContentHuggingPriority(.defaultLow, for: .vertical)
        stack.addArrangedSubview(flex)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 12),
            headerDetail.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 12),
            flex.heightAnchor.constraint(greaterThanOrEqualToConstant: 1),
        ])
        return box
    }

    // MARK: Detail pane

    private func makeDetailPane(width: CGFloat, height: CGFloat) -> NSView {
        let box = NSView(frame: .zero)
        let cat = selectedCategory

        // Title row + close
        let title = NSTextField(labelWithString: cat.pageTitle)
        title.font = NSFont.systemFont(ofSize: 22, weight: .semibold)
        title.textColor = Theme.text
        title.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(title)

        let subtitle = NSTextField(wrappingLabelWithString: cat.pageSubtitle)
        subtitle.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        subtitle.textColor = Theme.text.withAlphaComponent(0.58)
        subtitle.preferredMaxLayoutWidth = width - 40
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(subtitle)

        let close = NSButton(title: "", target: self, action: #selector(closeClicked))
        close.isBordered = false
        close.bezelStyle = .regularSquare
        close.contentTintColor = Theme.text.withAlphaComponent(0.5)
        close.toolTip = "Close"
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        close.setAccessibilityLabel("Close settings")
        close.setAccessibilityHelp("Close the settings panel")
        close.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(close)

        let summary = statusSummaryView(for: cat, width: width)
        summary.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(summary)

        let content = contentStack(for: cat, width: width)
        content.translatesAutoresizingMaskIntoConstraints = false

        // Measure content
        content.setFrameSize(NSSize(width: width, height: 10_000))
        content.layoutSubtreeIfNeeded()
        let contentH = max(1, content.fittingSize.height)
        let headerBlock: CGFloat = 108
        let scrollH = max(80, height - headerBlock - 8)
        let needsScroll = contentH > scrollH + 1

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.backgroundColor = .clear
        scroll.hasVerticalScroller = needsScroll
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(scroll)

        let document = FlippedDocumentView(frame: NSRect(x: 0, y: 0, width: width, height: contentH))
        content.translatesAutoresizingMaskIntoConstraints = true
        content.frame = NSRect(x: 0, y: 0, width: width, height: contentH)
        content.autoresizingMask = [.width]
        document.addSubview(content)
        scroll.documentView = document

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: box.topAnchor, constant: 2),
            title.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -12),

            close.topAnchor.constraint(equalTo: box.topAnchor),
            close.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            close.widthAnchor.constraint(equalToConstant: 28),
            close.heightAnchor.constraint(equalToConstant: 28),

            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            subtitle.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            subtitle.trailingAnchor.constraint(equalTo: box.trailingAnchor),

            summary.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 10),
            summary.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            summary.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            summary.heightAnchor.constraint(equalToConstant: 38),

            scroll.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])

        document.setFrameSize(NSSize(width: width, height: contentH))
        document.scroll(NSPoint(x: 0, y: 0))
        return box
    }

    private typealias SummarySpec = (symbol: String, title: String, detail: String, color: NSColor)

    private func statusSummaryView(for category: SettingsCategory, width: CGFloat) -> NSView {
        let spec = statusSummary(for: category)
        let strip = NSView(frame: .zero)
        strip.wantsLayer = true
        strip.layer?.cornerRadius = 9
        strip.layer?.backgroundColor = spec.color.withAlphaComponent(0.10).cgColor
        strip.layer?.borderWidth = 1
        strip.layer?.borderColor = spec.color.withAlphaComponent(0.28).cgColor

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: spec.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        icon.contentTintColor = spec.color
        icon.translatesAutoresizingMaskIntoConstraints = false
        strip.addSubview(icon)

        let title = NSTextField(labelWithString: spec.title)
        title.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        title.textColor = Theme.text.withAlphaComponent(0.92)
        title.lineBreakMode = .byTruncatingTail
        title.translatesAutoresizingMaskIntoConstraints = false
        strip.addSubview(title)

        let detail = NSTextField(labelWithString: spec.detail)
        detail.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detail.textColor = Theme.text.withAlphaComponent(0.58)
        detail.lineBreakMode = .byTruncatingTail
        detail.translatesAutoresizingMaskIntoConstraints = false
        strip.addSubview(detail)

        strip.setAccessibilityElement(true)
        strip.setAccessibilityRole(.group)
        strip.setAccessibilityLabel("\(spec.title). \(spec.detail)")

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            title.topAnchor.constraint(equalTo: strip.topAnchor, constant: 6),
            title.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -12),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            detail.trailingAnchor.constraint(equalTo: title.trailingAnchor),
        ])
        return strip
    }

    private func statusSummary(for category: SettingsCategory) -> SummarySpec {
        let cfg = configProvider?() ?? AppConfig.load()
        switch category {
        case .overview:
            let voice = cfg.voiceInterfaceEnabled ? "Voice controls on" : "Text only"
            let speech = ttsTitle(cfg.ttsEngine)
            let realtime = cfg.voiceInterfaceEnabled
                ? compactStatus(grokRealtimeStatusProvider?(), fallback: "Unavailable")
                : "Disabled"
            return (
                "rectangle.grid.2x2",
                voice,
                "Speech output: \(speech) · Realtime: \(realtime)",
                Accent.cyan.color
            )
        case .connections:
            let keyCount = [cfg.usesGroq, cfg.usesDashScope].filter { $0 }.count
            let oauth = compactStatus(grokOAuthStatusProvider?(), fallback: "Not connected")
            let oauthLower = oauth.lowercased()
            let oauthNeedsAttention = oauthLower.contains("refresh")
                || oauthLower.contains("expired")
                || oauthLower.contains("error")
            let hasOptionalConnection = keyCount > 0 || oauthLower.hasPrefix("connected")
            let summaryTitle: String
            let color: NSColor
            if oauthNeedsAttention {
                summaryTitle = "OAuth needs attention"
                color = Accent.amber.color
            } else if hasOptionalConnection {
                summaryTitle = "Optional connections ready"
                color = Accent.mint.color
            } else {
                summaryTitle = "Text mode ready"
                color = Accent.cyan.color
            }
            return (
                "checkmark.shield",
                summaryTitle,
                "Cloud access is optional · Grok OAuth: \(oauth) · optional keys \(keyCount)/2",
                color
            )
        case .voice:
            let stt = sttTitle(cfg.sttEngine)
            let tts = ttsTitle(cfg.ttsEngine)
            let enabled = voiceInterfaceEnabledProvider?() ?? cfg.voiceInterfaceEnabled
            let realtime = enabled
                ? compactStatus(grokRealtimeStatusProvider?(), fallback: "Unavailable")
                : "Disabled"
            let buddy = (grokBuddyEnabledProvider?() ?? cfg.grokRealtimeBuddyEnabled) ? "Buddy on" : "Buddy off"
            return (
                "waveform",
                enabled ? "Voice controls on" : (cfg.ttsEngine == "off" ? "Text only" : "Voice controls off"),
                "Speech input: \(stt) · Output: \(tts) · Realtime: \(realtime) · \(buddy)",
                Accent.cyan.color
            )
        case .agents:
            let mode = agentPermissionModeProvider?() ?? .defaultMode
            let title = agentPermissionTitle(mode)
            let detail = mode == .yolo
                ? "Session-scoped · provider confirmations skipped for new windows"
                : "Session-scoped · applies to new provider windows only"
            return ("person.badge.key", "Agent rights: \(title)", detail, mode == .yolo ? Accent.amber.color : Accent.cyan.color)
        case .workspace:
            let wallpaper = wallpaperTitle()
            let scrim = scrimTitle(backgroundScrimProvider?() ?? 0.14)
            let arrangement = (autoArrangeModeProvider?() ?? .defaultMode).title
            return (
                "rectangle.3.group",
                "Workspace status",
                "Wallpaper: \(wallpaper) · Dimming: \(scrim) · Layout: \(arrangement)",
                Accent.cyan.color
            )
        case .shortcuts:
            if cfg.voiceInterfaceEnabled {
                return ("keyboard", "3 global shortcuts", "⌥⌘V Voice · ⌘K Command Center · ⌘, Settings", Accent.blue.color)
            }
            return ("keyboard", "2 active shortcuts", "Voice controls off · ⌘K Command Center · ⌘, Settings", Accent.blue.color)
        case .safety:
            let mode = confirmationModeProvider?() ?? "dangerous"
            let title = confirmationTitle(mode)
            let color = mode == "yolo" ? Accent.amber.color : Accent.mint.color
            return ("shield.checkered", "App confirmations: \(title)", "PaintADE only · agent rights are configured separately", color)
        case .activity:
            return ("list.bullet.rectangle", "Read-only workspace view", "Recent agents, peer messages, and audit events", Accent.cyan.color)
        }
    }

    private func compactStatus(_ raw: String?, fallback: String) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        return raw.split(separator: "·", maxSplits: 1, omittingEmptySubsequences: true)
            .first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? fallback
    }

    private func ttsTitle(_ engine: String) -> String {
        switch engine {
        case "off": return "Off"
        case "grok": return "Grok TTS"
        case "qwen": return "Qwen"
        case "piper": return "Piper"
        default: return "System"
        }
    }

    private func ttsUsageDetail(_ engine: String) -> String {
        switch engine {
        case "off": return "visual feedback only"
        case "grok": return "Grok plan usage may apply"
        case "qwen": return "DashScope usage may apply"
        case "piper": return "local speech"
        default: return "local macOS speech"
        }
    }

    private func sttTitle(_ engine: String) -> String {
        SpeechInputEngine(rawValue: engine)?.title ?? SpeechInputEngine.automatic.title
    }

    private func sttUsageDetail(_ engine: String) -> String {
        switch SpeechInputEngine(rawValue: engine) ?? .automatic {
        case .automatic:
            return "Groq when configured, otherwise local"
        case .grok:
            return "Grok OAuth · fallback enabled"
        case .groq:
            return "Groq API key · fallback enabled"
        case .onDevice:
            return "local macOS speech"
        }
    }

    private func agentPermissionTitle(_ mode: AgentPermissionMode) -> String {
        switch mode {
        case .normal: return "Normal"
        case .automatic: return "Auto"
        case .yolo: return "CLI YOLO"
        }
    }

    private func confirmationTitle(_ mode: String) -> String {
        switch mode {
        case "always": return "Strict"
        case "yolo": return "YOLO"
        default: return "Standard"
        }
    }

    private func scrimTitle(_ value: Double) -> String {
        switch value {
        case ..<0.11: return "Light"
        case ..<0.19: return "Balanced"
        case ..<0.29: return "Dim"
        default: return "Dark"
        }
    }

    private func wallpaperTitle() -> String {
        guard let currentName = wallpaperProvider?(), !currentName.isEmpty else {
            return "Default"
        }
        return PaintADEWallpaperCatalog.all.first { $0.persistedName == currentName }?.title ?? "Custom"
    }

    private func contentStack(for cat: SettingsCategory, width: CGFloat) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12

        switch cat {
        case .overview:
            stack.addArrangedSubview(overviewSetupCard(width: width))
            stack.addArrangedSubview(usagePathsCard(width: width))
        case .connections:
            stack.addArrangedSubview(grokOAuthCard(width: width))
            stack.addArrangedSubview(keysContent(width: width))
            stack.addArrangedSubview(realtimeProviderCard(width: width))
        case .voice:
            stack.addArrangedSubview(sectionCard(
                title: "Interaction mode",
                subtitle: "Voice is optional; the command field always remains available",
                width: width,
                rows: voiceInterfaceRows()
            ))
            stack.addArrangedSubview(sectionCard(
                title: "Speech to text",
                subtitle: "Choose the transcription path for Fusion push-to-talk",
                width: width,
                rows: sttRows()
            ))
            stack.addArrangedSubview(sectionCard(
                title: "Text to speech",
                subtitle: "Choose the speech output path for acknowledgements and status",
                width: width,
                rows: ttsRows()
            ))
            stack.addArrangedSubview(voiceActionsCard(width: width))
            stack.addArrangedSubview(grokRealtimeCard(width: width))
            stack.addArrangedSubview(grokBuddyCard(width: width))
        case .agents:
            stack.addArrangedSubview(scopeCallout(
                title: "New windows only",
                detail: "This setting is captured when a provider window opens. Existing windows keep their current permission mode.",
                color: Accent.cyan.color,
                width: width
            ))
            stack.addArrangedSubview(sectionCard(
                title: "Agent rights",
                subtitle: "Provider permissions for new windows",
                width: width,
                rows: agentRows()
            ))
        case .workspace:
            stack.addArrangedSubview(sectionCard(
                title: "Wallpaper dimming",
                subtitle: "Adjust how much the wallpaper recedes behind the UI",
                width: width,
                rows: desktopRows()
            ))
            stack.addArrangedSubview(wallpaperCard(width: width))
            stack.addArrangedSubview(sectionCard(
                title: "Card arrangement",
                subtitle: "How new and existing agents are placed",
                width: width,
                rows: layoutRows()
            ))
        case .shortcuts:
            stack.addArrangedSubview(shortcutsCard(width: width))
        case .safety:
            stack.addArrangedSubview(scopeCallout(
                title: "PaintADE confirmations only",
                detail: "These confirmations are separate from provider permissions. Configure new-agent rights under Agent rights.",
                color: Accent.amber.color,
                width: width
            ))
            stack.addArrangedSubview(sectionCard(
                title: "App confirmations",
                subtitle: "For risky tasks and closing windows",
                width: width,
                rows: securityRows()
            ))
        case .activity:
            stack.addArrangedSubview(activityCard(width: width))
        }

        for v in stack.arrangedSubviews {
            v.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        return stack
    }

    // MARK: Overview / provider guidance

    private func openCategory(_ category: SettingsCategory) {
        selectedCategory = category
        _ = rebuild()
    }

    private func overviewSetupCard(width: CGFloat) -> NSView {
        let cfg = configProvider?() ?? AppConfig.load()
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 10, bottom: Self.cardInset, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 20
        let tileW = (innerW - 8) / 2
        let voiceMode = cfg.voiceInterfaceEnabled ? "Voice controls" : "Text only"
        let buddy = cfg.grokRealtimeBuddyEnabled ? "Buddy visible" : "Buddy hidden"
        let oauth = compactStatus(grokOAuthStatusProvider?(), fallback: "Not connected")
        let keys = [
            cfg.usesGroq ? "Groq" : nil,
            cfg.usesDashScope ? "DashScope" : nil,
        ].compactMap { $0 }
        let keyDetail = keys.isEmpty ? "No optional cloud keys" : keys.joined(separator: " + ") + " configured"

        stack.addArrangedSubview(sectionLabel(
            "Current setup",
            subtitle: "A quick read of what PaintADE will use right now",
            width: innerW
        ))

        let firstMetrics = NSStackView()
        firstMetrics.orientation = .horizontal
        firstMetrics.alignment = .top
        firstMetrics.spacing = 8
        firstMetrics.translatesAutoresizingMaskIntoConstraints = false
        firstMetrics.addArrangedSubview(compactMetricTile(
            title: "Interaction",
            detail: "\(voiceMode) · \(buddy)",
            symbol: cfg.voiceInterfaceEnabled ? "waveform" : "keyboard",
            color: Accent.cyan.color,
            width: tileW
        ))
        firstMetrics.addArrangedSubview(compactMetricTile(
            title: "Speech output",
            detail: "\(ttsTitle(cfg.ttsEngine)) · \(ttsUsageDetail(cfg.ttsEngine))",
            symbol: "speaker.wave.2",
            color: Accent.mint.color,
            width: tileW
        ))
        stack.addArrangedSubview(firstMetrics)

        let secondMetrics = NSStackView()
        secondMetrics.orientation = .horizontal
        secondMetrics.alignment = .top
        secondMetrics.spacing = 8
        secondMetrics.translatesAutoresizingMaskIntoConstraints = false
        secondMetrics.addArrangedSubview(compactMetricTile(
            title: "Grok OAuth",
            detail: oauth,
            symbol: "person.crop.circle.badge.checkmark",
            color: oauth.lowercased().hasPrefix("connected") ? Accent.mint.color : Accent.amber.color,
            width: tileW
        ))
        secondMetrics.addArrangedSubview(compactMetricTile(
            title: "Optional cloud keys",
            detail: keyDetail,
            symbol: "key",
            color: keys.isEmpty ? Accent.cyan.color : Accent.mint.color,
            width: tileW
        ))
        stack.addArrangedSubview(secondMetrics)

        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 8
        actions.translatesAutoresizingMaskIntoConstraints = false
        actions.addArrangedSubview(makePillButton(title: "Voice settings", emphasis: true) { [weak self] in
            self?.openCategory(.voice)
        })
        actions.addArrangedSubview(makePillButton(title: "Connections", emphasis: false) { [weak self] in
            self?.openCategory(.connections)
        })
        stack.addArrangedSubview(actions)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            firstMetrics.widthAnchor.constraint(equalToConstant: innerW),
            secondMetrics.widthAnchor.constraint(equalToConstant: innerW),
            actions.widthAnchor.constraint(equalToConstant: innerW),
        ])
        return card
    }

    private func usagePathsCard(width: CGFloat) -> NSView {
        let cfg = configProvider?() ?? AppConfig.load()
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 10, bottom: Self.cardInset, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 20
        stack.addArrangedSubview(sectionLabel(
            "Usage paths",
            subtitle: "Lowest-cost defaults first · provider usage is optional · PaintADE has no subscription",
            width: innerW
        ))
        let textBadge = !cfg.voiceInterfaceEnabled && cfg.ttsEngine == "off" ? "CURRENT" : "LOWEST COST"
        stack.addArrangedSubview(pathOptionRow(
            title: "Text only",
            detail: "Typed commands; no microphone or Realtime. Set TTS to Off to avoid speech-provider usage.",
            badge: textBadge,
            symbol: "keyboard",
            color: Accent.cyan.color,
            width: innerW
        ))
        stack.addArrangedSubview(pathOptionRow(
            title: "Fusion · on-device",
            detail: "Push-to-talk with macOS speech recognition; no cloud key required.",
            badge: "NO CLOUD KEY",
            symbol: "mic",
            color: Accent.mint.color,
            width: innerW
        ))
        stack.addArrangedSubview(pathOptionRow(
            title: "Optional cloud speech",
            detail: "Grok STT, Groq Whisper, and Qwen TTS; provider quota or billing may apply.",
            badge: "OPTIONAL CLOUD",
            symbol: "cloud",
            color: Accent.amber.color,
            width: innerW
        ))
        stack.addArrangedSubview(pathOptionRow(
            title: "Grok Realtime",
            detail: "Live two-way voice through Grok OAuth; usage follows your Grok plan.",
            badge: "GROK PLAN",
            symbol: "waveform",
            color: Accent.cyan.color,
            width: innerW
        ))
        stack.addArrangedSubview(pathOptionRow(
            title: "GPT / API-key Realtime",
            detail: "No transport or API-key field is active in PaintADE yet.",
            badge: "NOT WIRED",
            symbol: "exclamationmark.triangle",
            color: Accent.amber.color,
            width: innerW,
            muted: true
        ))

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }
        return card
    }

    private func compactMetricTile(
        title: String,
        detail: String,
        symbol: String,
        color: NSColor,
        width: CGFloat
    ) -> NSView {
        let tile = NSView(frame: .zero)
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 9
        tile.layer?.backgroundColor = SettingsSurface.hoverFill.cgColor
        tile.layer?.borderWidth = 1
        tile.layer?.borderColor = Theme.border.cgColor
        tile.translatesAutoresizingMaskIntoConstraints = false
        tile.widthAnchor.constraint(equalToConstant: width).isActive = true
        tile.heightAnchor.constraint(equalToConstant: 64).isActive = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        icon.contentTintColor = color
        icon.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(icon)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = Theme.text.withAlphaComponent(0.84)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = Theme.text.withAlphaComponent(0.54)
        detailLabel.preferredMaxLayoutWidth = width - 42
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(textStack)

        tile.setAccessibilityElement(true)
        tile.setAccessibilityRole(.group)
        tile.setAccessibilityLabel("\(title). \(detail)")

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 10),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            icon.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            textStack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            textStack.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -10),
            textStack.centerYAnchor.constraint(equalTo: tile.centerYAnchor),
        ])
        return tile
    }

    private func pathOptionRow(
        title: String,
        detail: String,
        badge: String,
        symbol: String,
        color: NSColor,
        width: CGFloat,
        muted: Bool = false
    ) -> NSView {
        let row = NSView(frame: .zero)
        row.wantsLayer = true
        row.layer?.cornerRadius = 9
        row.layer?.backgroundColor = (muted ? SettingsSurface.fill : SettingsSurface.hoverFill).cgColor
        row.layer?.borderWidth = 1
        row.layer?.borderColor = Theme.border.cgColor
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 58).isActive = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        icon.contentTintColor = color.withAlphaComponent(muted ? 0.72 : 1)
        icon.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(icon)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = Theme.text.withAlphaComponent(muted ? 0.72 : 0.88)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = Theme.text.withAlphaComponent(muted ? 0.42 : 0.54)
        detailLabel.preferredMaxLayoutWidth = width - 158
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(textStack)

        let badgeContainer = NSView(frame: .zero)
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 5
        badgeContainer.layer?.backgroundColor = color.withAlphaComponent(muted ? 0.08 : 0.13).cgColor
        badgeContainer.layer?.borderWidth = 1
        badgeContainer.layer?.borderColor = color.withAlphaComponent(muted ? 0.18 : 0.28).cgColor
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(badgeContainer)

        let badgeLabel = NSTextField(labelWithString: badge)
        badgeLabel.font = NSFont.monospacedSystemFont(ofSize: 8, weight: .semibold)
        badgeLabel.textColor = color.withAlphaComponent(muted ? 0.78 : 0.92)
        badgeLabel.alignment = .center
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.addSubview(badgeLabel)

        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.group)
        let accessibilityDetail = detail.hasSuffix(".") ? detail : "\(detail)."
        row.setAccessibilityLabel("\(title). \(accessibilityDetail) \(badge)")

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            icon.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            textStack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            textStack.trailingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: -8),
            textStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            badgeContainer.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
            badgeContainer.widthAnchor.constraint(equalToConstant: 96),
            badgeContainer.heightAnchor.constraint(equalToConstant: 20),
            badgeContainer.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            badgeLabel.centerXAnchor.constraint(equalTo: badgeContainer.centerXAnchor),
            badgeLabel.centerYAnchor.constraint(equalTo: badgeContainer.centerYAnchor),
        ])
        return row
    }

    private func realtimeProviderCard(width: CGFloat) -> NSView {
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 10, bottom: Self.cardInset, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 20
        stack.addArrangedSubview(sectionLabel(
            "Realtime providers",
            subtitle: "PaintADE shows the current transport boundary explicitly",
            width: innerW
        ))
        let grokStatus = compactStatus(grokRealtimeStatusProvider?(), fallback: "Unavailable")
        stack.addArrangedSubview(infoRow(
            title: "Grok OAuth",
            detail: "Native Realtime · \(grokStatus)",
            symbol: "waveform",
            color: grokStatus.lowercased().contains("available") || grokStatus.lowercased().contains("running") ? Accent.mint.color : Accent.amber.color,
            width: innerW
        ))
        stack.addArrangedSubview(infoRow(
            title: "OpenAI / GPT Realtime",
            detail: "Not wired yet · no API-key field or transport is active",
            symbol: "exclamationmark.triangle",
            color: Accent.amber.color,
            width: innerW
        ))

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }
        return card
    }

    private func infoRow(
        title: String,
        detail: String,
        symbol: String,
        color: NSColor,
        width: CGFloat
    ) -> NSView {
        let row = NSView(frame: .zero)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 48).isActive = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        icon.contentTintColor = color
        icon.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(icon)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = Theme.text.withAlphaComponent(0.88)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(titleLabel)

        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = Theme.text.withAlphaComponent(0.50)
        detailLabel.preferredMaxLayoutWidth = width - 58
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(detailLabel)

        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.group)
        row.setAccessibilityLabel("\(title). \(detail)")

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
            icon.topAnchor.constraint(equalTo: row.topAnchor, constant: 11),
            icon.widthAnchor.constraint(equalToConstant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 7),
            titleLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            detailLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
        ])
        return row
    }

    // MARK: Row data

    private typealias RowSpec = (title: String, detail: String, selected: Bool, destructive: Bool, action: () -> Void)

    private func sttRows() -> [RowSpec] {
        let cfg = configProvider?() ?? AppConfig.load()
        let current = cfg.speechInputEngine
        return SpeechInputEngine.allCases.map { engine in
            (
                engine.title,
                engine == .grok
                    ? "\(engine.detail) · current Grok OAuth session"
                    : engine.detail,
                current == engine,
                false,
                { [weak self] in
                    self?.onSelectSTTEngine?(engine.rawValue)
                    self?.refreshIfVisible()
                }
            )
        }
    }

    private func ttsRows() -> [RowSpec] {
        let cfg = configProvider?() ?? AppConfig.load()
        let current = cfg.ttsEngine
        return [
            ("Off", "Visual feedback only; no speech-provider usage", current == "off", false, { [weak self] in
                self?.onSelectTTSEngine?("off"); self?.refreshIfVisible()
            }),
            ("Grok TTS", "Grok OAuth · same voice as Realtime (\(cfg.grokRealtimeVoice)); plan usage may apply", current == "grok", false, { [weak self] in
                self?.onSelectTTSEngine?("grok"); self?.refreshIfVisible()
            }),
            ("System", "Always available (macOS) · local speech", current == "system" || !AppConfig.ttsEngines.contains(current), false, { [weak self] in
                self?.onSelectTTSEngine?("system"); self?.refreshIfVisible()
            }),
            ("Qwen", cfg.usesDashScope ? "DashScope access configured · usage may apply" : "Needs DashScope access under Connections", current == "qwen", false, { [weak self] in
                self?.onSelectTTSEngine?("qwen"); self?.refreshIfVisible()
            }),
            ("Piper", cfg.piperConfigured ? "Configured locally · no cloud usage" : "Binary/model in config.json", current == "piper", false, { [weak self] in
                self?.onSelectTTSEngine?("piper"); self?.refreshIfVisible()
            }),
        ]
    }

    private func voiceInterfaceRows() -> [RowSpec] {
        let cfg = configProvider?() ?? AppConfig.load()
        let enabled = voiceInterfaceEnabledProvider?() ?? cfg.voiceInterfaceEnabled
        return [
            ("Text only", "Hide microphone and Grok controls; speech output is configured below", !enabled, false, { [weak self] in
                self?.onSelectVoiceInterfaceEnabled?(false); self?.refreshIfVisible()
            }),
            ("Voice controls", "Show Fusion push-to-talk and the optional Grok Realtime controls", enabled, false, { [weak self] in
                self?.onSelectVoiceInterfaceEnabled?(true); self?.refreshIfVisible()
            }),
        ]
    }

    private func securityRows() -> [RowSpec] {
        let current = confirmationModeProvider?() ?? "dangerous"
        return [
            ("Standard", "Confirm risks only", current == "dangerous", false, { [weak self] in
                self?.onSelectConfirmationMode?("dangerous"); self?.refreshIfVisible()
            }),
            ("Strict", "Confirm everything", current == "always", false, { [weak self] in
                self?.onSelectConfirmationMode?("always"); self?.refreshIfVisible()
            }),
            ("YOLO", "App confirmations off (intentional)", current == "yolo", true, { [weak self] in
                self?.onSelectConfirmationMode?("yolo"); self?.refreshIfVisible()
            }),
        ]
    }

    private func agentRows() -> [RowSpec] {
        let current = agentPermissionModeProvider?() ?? .defaultMode
        return AgentPermissionMode.allCases.map { mode in
            let (title, detail): (String, String) = {
                switch mode {
                case .normal: return ("Normal", "CLI asks when needed")
                case .automatic: return ("Auto", "When supported")
                case .yolo: return ("CLI YOLO", "Skip provider confirmations")
                }
            }()
            return (title, detail, current == mode, mode == .yolo, { [weak self] in
                self?.onSelectAgentPermissionMode?(mode); self?.refreshIfVisible()
            })
        }
    }

    private func desktopRows() -> [RowSpec] {
        let current = backgroundScrimProvider?() ?? 0.14
        return [
            (0.08, "Light", "More wallpaper visible"),
            (0.14, "Balanced", "A readable middle ground"),
            (0.24, "Dim", "More contrast behind cards"),
            (0.34, "Dark", "Maximum focus on the UI"),
        ].map { value, title, detail in
            (title, detail, abs(current - value) < 0.035, false, { [weak self] in
                self?.onSelectBackgroundScrim?(value); self?.refreshIfVisible()
            })
        }
    }

    private func wallpaperCard(width: CGFloat) -> NSView {
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 12, bottom: Self.cardInset, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 24
        stack.addArrangedSubview(sectionLabel(
            "Pixel wallpaper",
            subtitle: "Choose a motif for Buddy",
            width: innerW
        ))

        let currentName = wallpaperProvider?()
        let previews = NSStackView()
        previews.orientation = .horizontal
        previews.alignment = .top
        previews.distribution = .fillEqually
        previews.spacing = 8
        previews.translatesAutoresizingMaskIntoConstraints = false

        for wallpaper in PaintADEWallpaperCatalog.all {
            let selected = currentName == wallpaper.persistedName
            let button = NSButton(title: wallpaper.title, target: nil, action: nil)
            button.font = NSFont.systemFont(ofSize: 10, weight: selected ? .semibold : .medium)
            button.contentTintColor = selected ? Theme.cursor : Theme.text.withAlphaComponent(0.82)
            button.alignment = .center
            button.lineBreakMode = .byTruncatingTail
            button.toolTip = wallpaper.title
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.setButtonType(.momentaryPushIn)
            button.imagePosition = .imageAbove
            button.imageScaling = .scaleAxesIndependently
            if let url = PaintADEWallpaperCatalog.url(for: wallpaper),
               let image = NSImage(contentsOf: url) {
                image.size = NSSize(width: 118, height: 62)
                button.image = image
            }
            button.wantsLayer = true
            button.layer?.cornerRadius = 8
            button.layer?.backgroundColor = (selected
                ? Theme.cursor.withAlphaComponent(0.16)
                : NSColor.white.withAlphaComponent(0.045)).cgColor
            button.layer?.borderWidth = 1
            button.layer?.borderColor = (selected
                ? Theme.cursor.withAlphaComponent(0.72)
                : NSColor.white.withAlphaComponent(0.08)).cgColor
            button.translatesAutoresizingMaskIntoConstraints = false
            button.heightAnchor.constraint(equalToConstant: 94).isActive = true
            button.setAccessibilityElement(true)
            button.setAccessibilityRole(.radioButton)
            button.setAccessibilityLabel(wallpaper.title)
            button.setAccessibilityValue(selected ? "Selected" : "Not selected")
            button.setAccessibilityHelp("Use \(wallpaper.title) as the workspace wallpaper")

            let callback = CallbackBox { [weak self] in
                self?.onSelectWallpaper?(wallpaper.filename)
                self?.refreshIfVisible()
            }
            button.target = callback
            button.action = #selector(CallbackBox.invoke)
            objc_setAssociatedObject(button, &AssociatedKeys.callback, callback, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            previews.addArrangedSubview(button)
        }
        stack.addArrangedSubview(previews)

        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 10
        actions.translatesAutoresizingMaskIntoConstraints = false
        actions.addArrangedSubview(makePillButton(title: "Choose custom image", emphasis: true) { [weak self] in
            self?.onChooseCustomWallpaper?()
        })
        actions.addArrangedSubview(makePillButton(title: "Remove wallpaper", emphasis: false) { [weak self] in
            self?.onRemoveWallpaper?()
            self?.refreshIfVisible()
        })
        stack.addArrangedSubview(actions)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            previews.widthAnchor.constraint(equalToConstant: innerW),
            actions.widthAnchor.constraint(equalToConstant: innerW),
        ])
        return card
    }

    private func layoutRows() -> [RowSpec] {
        let current = autoArrangeModeProvider?() ?? .defaultMode
        return AutoArrangeMode.allCases.map { mode in
            let detail: String = {
                switch mode {
                case .manual: return "Keep positions"
                case .newCards: return "Place new cards only"
                case .automatic: return "On open/close"
                }
            }()
            return (mode.title, detail, current == mode, false, { [weak self] in
                self?.onSelectAutoArrangeMode?(mode); self?.refreshIfVisible()
            })
        }
    }

    // MARK: Cards / content builders

    private func scopeCallout(title: String, detail: String, color: NSColor, width: CGFloat) -> NSView {
        let callout = NSView(frame: .zero)
        callout.wantsLayer = true
        callout.layer?.cornerRadius = 9
        callout.layer?.backgroundColor = color.withAlphaComponent(0.09).cgColor
        callout.layer?.borderWidth = 1
        callout.layer?.borderColor = color.withAlphaComponent(0.24).cgColor
        callout.translatesAutoresizingMaskIntoConstraints = false
        callout.heightAnchor.constraint(equalToConstant: 62).isActive = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        icon.contentTintColor = color
        icon.translatesAutoresizingMaskIntoConstraints = false
        callout.addSubview(icon)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = Theme.text.withAlphaComponent(0.92)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        callout.addSubview(titleLabel)

        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = Theme.text.withAlphaComponent(0.58)
        detailLabel.preferredMaxLayoutWidth = width - 58
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        callout.addSubview(detailLabel)

        callout.setAccessibilityElement(true)
        callout.setAccessibilityRole(.group)
        callout.setAccessibilityLabel("\(title). \(detail)")

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: callout.leadingAnchor, constant: 12),
            icon.topAnchor.constraint(equalTo: callout.topAnchor, constant: 13),
            icon.widthAnchor.constraint(equalToConstant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: callout.topAnchor, constant: 9),
            titleLabel.trailingAnchor.constraint(equalTo: callout.trailingAnchor, constant: -12),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            detailLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
        ])
        return callout
    }

    private func activityCard(width: CGFloat) -> NSView {
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 10, bottom: Self.cardInset, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 20
        stack.addArrangedSubview(sectionLabel(
            "Mission Control",
            subtitle: "Inspect agents, shared memory, project progress, and the latest audit events.",
            width: innerW
        ))

        let overview = activityOverviewProvider?()
            ?? WorkspaceActivityOverview(agents: [], messages: [], browsers: [])
        let openMessages = overview.messages.filter { !$0.status.isTerminal }.count
        stack.addArrangedSubview(infoRow(
            title: "Agent cards",
            detail: overview.agents.isEmpty ? "No active agents" : "\(overview.agents.count) visible in this workspace",
            symbol: "person.2",
            color: Accent.cyan.color,
            width: innerW
        ))
        let peerDetail: String
        let peerColor: NSColor
        if overview.messagesUnavailable {
            peerDetail = "Peer history unavailable"
            peerColor = Accent.amber.color
        } else if openMessages == 0 {
            peerDetail = "No open peer messages"
            peerColor = Accent.cyan.color
        } else {
            peerDetail = "\(openMessages) open peer message\(openMessages == 1 ? "" : "s")"
            peerColor = Accent.mint.color
        }
        stack.addArrangedSubview(infoRow(
            title: "Peer activity",
            detail: peerDetail,
            symbol: "arrow.triangle.2.circlepath",
            color: peerColor,
            width: innerW
        ))
        stack.addArrangedSubview(infoRow(
            title: "Research cards",
            detail: overview.browsers.isEmpty ? "No browser cards" : "\(overview.browsers.count) browser card\(overview.browsers.count == 1 ? "" : "s")",
            symbol: "safari",
            color: Accent.cyan.color,
            width: innerW
        ))
        let memoryDetail: String
        if overview.memoryUnavailable {
            memoryDetail = "Memory unavailable"
        } else if overview.memoryCount == 0 {
            memoryDetail = "No shared memory keys"
        } else {
            memoryDetail = "\(overview.memoryCount) memory key\(overview.memoryCount == 1 ? "" : "s")"
        }
        stack.addArrangedSubview(infoRow(
            title: "Memory",
            detail: memoryDetail,
            symbol: "brain",
            color: overview.memoryUnavailable ? Accent.amber.color : Accent.purple.color,
            width: innerW
        ))
        stack.addArrangedSubview(infoRow(
            title: "Progress",
            detail: overview.progressOpenCount == 0 && overview.progressDoneCount == 0
                ? "No checklist on this project page"
                : "\(overview.progressOpenCount) open · \(overview.progressDoneCount) done",
            symbol: "checklist",
            color: Accent.mint.color,
            width: innerW
        ))

        let row = linkRow(title: "Open Mission Control", symbol: "square.grid.2x2") { [weak self] in
            self?.hide()
            self?.onOpenActivityOverview?()
        }
        row.setAccessibilityLabel("Open Mission Control")
        row.setAccessibilityHelp("Open Mission Control for team, memory, progress, and the sticky note")
        stack.addArrangedSubview(row)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }
        return card
    }

    private func sectionCard(title: String, subtitle: String?, width: CGFloat, rows: [RowSpec]) -> NSView {
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 10, bottom: Self.cardInset, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 20
        stack.addArrangedSubview(sectionLabel(title, subtitle: subtitle, width: innerW))

        // Choice cards in a flow — for few options, vertical stack of wide tiles
        for row in rows {
            stack.addArrangedSubview(optionRow(
                title: row.title,
                detail: row.detail,
                isSelected: row.selected,
                isDestructive: row.destructive,
                width: innerW,
                action: row.action
            ))
        }

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        for v in stack.arrangedSubviews {
            v.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }
        return card
    }

    private func sectionLabel(_ text: String, subtitle: String?, width: CGFloat) -> NSView {
        let row = NSView(frame: .zero)
        row.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: text)
        title.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        title.textColor = Theme.text.withAlphaComponent(0.68)
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)

        if let subtitle, !subtitle.isEmpty {
            row.heightAnchor.constraint(equalToConstant: 36).isActive = true
            let sub = NSTextField(labelWithString: subtitle)
            sub.font = NSFont.systemFont(ofSize: 11, weight: .regular)
            sub.textColor = Theme.text.withAlphaComponent(0.52)
            sub.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(sub)
            NSLayoutConstraint.activate([
                title.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 4),
                title.topAnchor.constraint(equalTo: row.topAnchor, constant: 2),
                sub.leadingAnchor.constraint(equalTo: title.leadingAnchor),
                sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            ])
        } else {
            row.heightAnchor.constraint(equalToConstant: 20).isActive = true
            NSLayoutConstraint.activate([
                title.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 4),
                title.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
        }
        return row
    }

    private func optionRow(
        title: String,
        detail: String,
        isSelected: Bool,
        isDestructive: Bool,
        width: CGFloat,
        action: @escaping () -> Void
    ) -> SettingsRow {
        let row = SettingsRow(isSelected: isSelected, isDestructive: isDestructive)
        row.onPick = action
        row.heightAnchor.constraint(equalToConstant: detail.isEmpty ? 44 : 52).isActive = true

        row.setAccessibilityRole(.radioButton)
        row.setAccessibilityLabel("\(title)\(isSelected ? ", selected" : "")")
        row.setAccessibilityValue(isSelected ? "Selected" : "Not selected")
        if !detail.isEmpty {
            row.setAccessibilityHelp(detail)
        }

        let titleColor: NSColor = {
            if isDestructive {
                return Accent.amber.color.withAlphaComponent(isSelected ? 0.95 : 0.80)
            }
            return Theme.text.withAlphaComponent(isSelected ? 0.95 : 0.82)
        }()

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: isSelected ? .semibold : .medium)
        titleLabel.textColor = titleColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(titleLabel)

        let marker = NSImageView()
        marker.image = NSImage(
            systemSymbolName: isSelected ? "checkmark.circle.fill" : "circle",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        marker.contentTintColor = isDestructive
            ? Accent.amber.color.withAlphaComponent(isSelected ? 0.95 : 0.58)
            : (isSelected ? Theme.cursor : Theme.text.withAlphaComponent(0.30))
        marker.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(marker)

        if detail.isEmpty {
            NSLayoutConstraint.activate([
                marker.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
                marker.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                marker.widthAnchor.constraint(equalToConstant: 18),
                titleLabel.leadingAnchor.constraint(equalTo: marker.trailingAnchor, constant: 10),
                titleLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                titleLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
            ])
        } else {
            let detailLabel = NSTextField(labelWithString: detail)
            detailLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
            detailLabel.textColor = Theme.text.withAlphaComponent(0.42)
            detailLabel.lineBreakMode = .byTruncatingTail
            detailLabel.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(detailLabel)
            NSLayoutConstraint.activate([
                marker.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
                marker.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                marker.widthAnchor.constraint(equalToConstant: 18),
                titleLabel.leadingAnchor.constraint(equalTo: marker.trailingAnchor, constant: 10),
                titleLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 8),
                titleLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
                detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
                detailLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
            ])
        }
        return row
    }

    private func keysContent(width: CGFloat) -> NSView {
        let cfg = configProvider?() ?? AppConfig.load()
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 12, bottom: Self.cardInset, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 24

        let statusTitle = NSTextField(labelWithString: "Provider credentials")
        statusTitle.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        statusTitle.textColor = Theme.text.withAlphaComponent(0.68)
        statusTitle.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(statusTitle)

        let status = NSTextField(labelWithString: keysStatusLine(cfg))
        status.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        status.textColor = Theme.text.withAlphaComponent(0.68)
        status.lineBreakMode = .byTruncatingTail
        status.translatesAutoresizingMaskIntoConstraints = false
        keysStatusLabel = status
        stack.addArrangedSubview(status)

        let groq = makeKeyField(
            title: "Groq",
            detail: "Optional cloud STT, intent routing, and voice task rewrite",
            hasKey: cfg.usesGroq,
            width: innerW
        )
        groqField = groq.field
        stack.addArrangedSubview(groq.block)

        let dash = makeKeyField(
            title: "DashScope",
            detail: "Optional cloud Qwen TTS · provider usage may apply",
            hasKey: cfg.usesDashScope,
            width: innerW
        )
        dashscopeField = dash.field
        stack.addArrangedSubview(dash.block)

        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 10
        actions.translatesAutoresizingMaskIntoConstraints = false
        actions.addArrangedSubview(makePillButton(title: "Save credentials", emphasis: true) { [weak self] in
            self?.saveKeysClicked()
        })
        actions.addArrangedSubview(makePillButton(title: "Clear all", emphasis: false, destructive: true) { [weak self] in
            self?.clearKeysClicked()
        })
        stack.addArrangedSubview(actions)

        let hint = NSTextField(wrappingLabelWithString: "Empty field = unchanged. Keys are optional: text-only mode and local speech recognition work without them. Stored locally in config.json (0600); credentials are never inserted into agent chats.")
        hint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hint.textColor = Theme.text.withAlphaComponent(0.50)
        hint.preferredMaxLayoutWidth = innerW
        hint.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(hint)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            statusTitle.widthAnchor.constraint(equalToConstant: innerW),
            status.widthAnchor.constraint(equalToConstant: innerW),
            groq.block.widthAnchor.constraint(equalToConstant: innerW),
            dash.block.widthAnchor.constraint(equalToConstant: innerW),
            actions.widthAnchor.constraint(equalToConstant: innerW),
            hint.widthAnchor.constraint(equalToConstant: innerW),
        ])
        return card
    }

    private func keysStatusLine(_ cfg: AppConfig) -> String {
        let g = cfg.usesGroq ? "Groq ✓\(maskedTail(cfg.groqApiKey))" : "Groq not configured"
        let d = cfg.usesDashScope ? "DashScope ✓\(maskedTail(cfg.dashscopeApiKey))" : "DashScope not configured"
        return "\(g)  ·  \(d)"
    }

    private func maskedTail(_ key: String?) -> String {
        guard let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), key.count >= 4 else { return "" }
        return " …\(key.suffix(4))"
    }

    private func makeKeyField(title: String, detail: String, hasKey: Bool, width: CGFloat) -> (block: NSView, field: NSSecureTextField) {
        let block = NSView(frame: .zero)
        block.translatesAutoresizingMaskIntoConstraints = false

        let titleL = NSTextField(labelWithString: title)
        titleL.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleL.textColor = Theme.text.withAlphaComponent(0.92)
        titleL.translatesAutoresizingMaskIntoConstraints = false
        block.addSubview(titleL)

        let badge = NSTextField(labelWithString: hasKey ? "configured" : "missing")
        badge.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        badge.textColor = hasKey
            ? Accent.mint.color.withAlphaComponent(0.9)
            : Accent.amber.color.withAlphaComponent(0.85)
        badge.translatesAutoresizingMaskIntoConstraints = false
        block.addSubview(badge)

        let detailL = NSTextField(labelWithString: detail)
        detailL.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detailL.textColor = Theme.text.withAlphaComponent(0.52)
        detailL.translatesAutoresizingMaskIntoConstraints = false
        block.addSubview(detailL)

        let field = NSSecureTextField(string: "")
        field.placeholderString = hasKey ? "••••  type again to replace" : "Paste API key"
        field.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .exterior
        field.translatesAutoresizingMaskIntoConstraints = false
        field.wantsLayer = true
        field.layer?.cornerRadius = 6
        block.addSubview(field)

        NSLayoutConstraint.activate([
            block.heightAnchor.constraint(equalToConstant: 68),
            titleL.leadingAnchor.constraint(equalTo: block.leadingAnchor),
            titleL.topAnchor.constraint(equalTo: block.topAnchor),
            badge.leadingAnchor.constraint(equalTo: titleL.trailingAnchor, constant: 8),
            badge.centerYAnchor.constraint(equalTo: titleL.centerYAnchor),
            detailL.leadingAnchor.constraint(equalTo: block.leadingAnchor),
            detailL.topAnchor.constraint(equalTo: titleL.bottomAnchor, constant: 2),
            field.leadingAnchor.constraint(equalTo: block.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: block.trailingAnchor),
            field.topAnchor.constraint(equalTo: detailL.bottomAnchor, constant: 8),
            field.heightAnchor.constraint(equalToConstant: 30),
        ])
        return (block, field)
    }

    private func voiceActionsCard(width: CGFloat) -> NSView {
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 12, bottom: Self.cardInset, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let cfg = configProvider?() ?? AppConfig.load()
        let innerW = width - 24
        stack.addArrangedSubview(sectionLabel(
            "Voice paths",
            subtitle: "Local first; cloud and Realtime are deliberate choices",
            width: innerW
        ))
        stack.addArrangedSubview(infoRow(
            title: "Fusion push-to-talk",
            detail: "Choose Grok STT, Groq Whisper, or on-device macOS recognition. Cloud paths fall back when unavailable.",
            symbol: "mic",
            color: Accent.mint.color,
            width: innerW
        ))
        stack.addArrangedSubview(infoRow(
            title: "Grok Realtime",
            detail: "Live two-way voice through Grok OAuth. Native Realtime is currently Grok-only; GPT/API-key transport is not wired.",
            symbol: "waveform",
            color: Accent.cyan.color,
            width: innerW
        ))

        let stt = "STT: \(sttTitle(cfg.sttEngine)) · \(sttUsageDetail(cfg.sttEngine))"
        let note = NSTextField(labelWithString: stt)
        note.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        note.textColor = Theme.text.withAlphaComponent(0.66)
        note.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(note)

        let testButton = makePillButton(title: "Play test", emphasis: true) { [weak self] in
            self?.onTestVoice?()
        }
        if cfg.ttsEngine == "off" {
            testButton.isEnabled = false
            testButton.toolTip = "Speech output is off. Select an engine above to test it."
        }
        stack.addArrangedSubview(testButton)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            note.widthAnchor.constraint(equalToConstant: width - 24),
        ])
        for view in stack.arrangedSubviews where view !== note && view !== testButton {
            view.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }
        return card
    }

    private func grokRealtimeCard(width: CGFloat) -> NSView {
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 12, bottom: Self.cardInset, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let title = NSTextField(labelWithString: "Grok Realtime Voice")
        title.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        title.textColor = Theme.text.withAlphaComponent(0.92)
        title.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(title)

        let subtitle = NSTextField(wrappingLabelWithString: "Native live voice through your existing Grok/SuperGrok OAuth session. No xAI token is copied into PaintADE's config.json.")
        subtitle.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        subtitle.textColor = Theme.text.withAlphaComponent(0.58)
        subtitle.preferredMaxLayoutWidth = width - 24
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(subtitle)

        let oauth = NSTextField(labelWithString: "OAuth: \(grokOAuthStatusProvider?() ?? "Status unknown")")
        oauth.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        oauth.textColor = Theme.text.withAlphaComponent(0.58)
        oauth.lineBreakMode = .byTruncatingTail
        oauth.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(oauth)

        let realtimeStatus = grokRealtimeStatusProvider?() ?? "Ready"
        let realtime = NSTextField(labelWithString: "Realtime: \(realtimeStatus)")
        realtime.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let realtimeLower = realtimeStatus.lowercased()
        realtime.textColor = realtimeLower.contains("error") || realtimeLower.contains("failed")
            ? Accent.red.color.withAlphaComponent(0.92)
            : (realtimeLower.contains("active") ? Accent.mint.color.withAlphaComponent(0.88) : Accent.cyan.color.withAlphaComponent(0.84))
        realtime.lineBreakMode = .byTruncatingTail
        realtime.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(realtime)

        let selected = grokVoiceProvider?() ?? "eve"
        let voiceRow = NSStackView()
        voiceRow.orientation = .horizontal
        voiceRow.spacing = 8
        voiceRow.translatesAutoresizingMaskIntoConstraints = false
        for voice in ["ara", "eve", "leo", "rex", "sal"] {
            let label = voice.capitalized
            voiceRow.addArrangedSubview(makePillButton(title: selected == voice ? "✓ \(label)" : label, emphasis: selected == voice) { [weak self] in
                self?.onSelectGrokVoice?(voice)
                self?.refreshIfVisible()
            })
        }
        stack.addArrangedSubview(voiceRow)

        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 8
        actions.translatesAutoresizingMaskIntoConstraints = false
        let startVoice = makePillButton(title: "Start Voice", emphasis: true) { [weak self] in
            self?.onStartGrokRealtime?()
        }
        let voiceControlsEnabled = voiceInterfaceEnabledProvider?()
            ?? (configProvider?() ?? AppConfig.load()).voiceInterfaceEnabled
        let isRunning = grokRealtimeRunningProvider?() ?? false
        if !voiceControlsEnabled {
            startVoice.isEnabled = false
            startVoice.toolTip = "Enable Voice controls above before starting Realtime."
        } else if isRunning {
            startVoice.isEnabled = false
            startVoice.toolTip = "Grok Realtime is already running."
        }
        actions.addArrangedSubview(startVoice)
        let stopVoice = makePillButton(title: "Stop", emphasis: false) { [weak self] in
            self?.onStopGrokRealtime?()
            self?.refreshIfVisible()
        }
        stopVoice.isEnabled = isRunning
        stopVoice.toolTip = isRunning ? "Stop Grok Realtime" : "Grok Realtime is not running."
        actions.addArrangedSubview(stopVoice)
        stack.addArrangedSubview(actions)

        let idleSeconds = (configProvider?() ?? AppConfig.load()).grokRealtimeIdleTimeoutSec
        let idleLabel = idleSeconds > 0 ? "\(Int(idleSeconds / 60)) min of silence" : "disabled"
        let hint = NSTextField(wrappingLabelWithString: "The pixel Voice agent appears at the bottom right; the Command Dock shows its live status and feedback. Realtime usage follows your Grok plan. After \(idleLabel) without speech, the connection ends automatically. Agent, Memory, and peer tools continue to use PaintADE permissions and safety confirmations.")
        hint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hint.textColor = Theme.text.withAlphaComponent(0.50)
        hint.preferredMaxLayoutWidth = width - 24
        hint.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(hint)

        NSLayoutConstraint.activate([
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 246),
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            title.widthAnchor.constraint(equalToConstant: width - 24),
            subtitle.widthAnchor.constraint(equalToConstant: width - 24),
            oauth.widthAnchor.constraint(equalToConstant: width - 24),
            realtime.widthAnchor.constraint(equalToConstant: width - 24),
            voiceRow.widthAnchor.constraint(equalToConstant: width - 24),
            actions.widthAnchor.constraint(equalToConstant: width - 24),
            hint.widthAnchor.constraint(equalToConstant: width - 24),
        ])
        return card
    }

    private func grokOAuthCard(width: CGFloat) -> NSView {
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 12, bottom: Self.cardInset, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let title = NSTextField(labelWithString: "Grok OAuth")
        title.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        title.textColor = Theme.text.withAlphaComponent(0.72)
        title.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(title)

        let subtitle = NSTextField(wrappingLabelWithString: "Connect your existing Grok/SuperGrok session for Realtime Voice, Grok TTS, and optional Grok STT. PaintADE does not store an xAI token in config.json.")
        subtitle.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        subtitle.textColor = Theme.text.withAlphaComponent(0.58)
        subtitle.preferredMaxLayoutWidth = width - 24
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(subtitle)

        let oauthStatus = grokOAuthStatusProvider?() ?? "unknown"
        let status = NSTextField(labelWithString: "Status: \(oauthStatus)")
        status.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        status.textColor = Theme.text.withAlphaComponent(0.64)
        status.lineBreakMode = .byTruncatingTail
        status.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(status)

        let oauthLower = oauthStatus.lowercased()
        let oauthNeedsReconnect = oauthLower.hasPrefix("connected")
            || oauthLower.contains("refresh")
            || oauthLower.contains("expired")
            || oauthLower.contains("error")
        let oauthTitle = oauthNeedsReconnect ? "Reconnect Grok OAuth" : "Connect Grok OAuth"
        stack.addArrangedSubview(makePillButton(title: oauthTitle, emphasis: true) { [weak self] in
            self?.onConnectGrokOAuth?()
        })

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            title.widthAnchor.constraint(equalToConstant: width - 24),
            subtitle.widthAnchor.constraint(equalToConstant: width - 24),
            status.widthAnchor.constraint(equalToConstant: width - 24),
        ])
        return card
    }

    private func grokBuddyCard(width: CGFloat) -> NSView {
        let enabled = grokBuddyEnabledProvider?() ?? false
        return sectionCard(
            title: "Voice Buddy",
            subtitle: "Keep the character visible in the PaintADE workspace",
            width: width,
            rows: [
                ("On", "Character and image tray are visible; voice status appears in the Command Dock", enabled, false, { [weak self] in
                    self?.onSelectGrokBuddyEnabled?(true)
                    self?.refreshIfVisible()
                }),
                ("Off", "Hide Buddy completely; enable Voice controls before using Realtime", !enabled, false, { [weak self] in
                    self?.onSelectGrokBuddyEnabled?(false)
                    self?.refreshIfVisible()
                }),
            ]
        )
    }

    private func shortcutsCard(width: CGFloat) -> NSView {
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 10, bottom: Self.cardInset, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 20
        stack.addArrangedSubview(sectionLabel(
            "Keyboard shortcuts",
            subtitle: "Works even when an agent window is active",
            width: innerW
        ))

        let cfg = configProvider?() ?? AppConfig.load()
        var rows: [(String, String, String)] = [
            ("⌘K", "Command Center", "Search agents and actions"),
            ("⌥⌘M", "Mission Control", "Team, memory, progress, sticky note"),
            ("⌘,", "Settings", "Open this panel"),
        ]
        if cfg.voiceInterfaceEnabled {
            rows.insert(("⌥⌘V", "Voice", "Start / stop Grok Realtime Voice"), at: 0)
        }
        for (key, title, detail) in rows {
            let row = shortcutRow(key: key, title: title, detail: detail, width: innerW)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }

        let note = NSTextField(wrappingLabelWithString: "Shortcuts are collected here intentionally. The Voice key and Buddy use the same Voice state.")
        note.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        note.textColor = Theme.text.withAlphaComponent(0.50)
        note.preferredMaxLayoutWidth = innerW
        note.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(note)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            note.widthAnchor.constraint(equalToConstant: innerW),
        ])
        return card
    }

    private func shortcutRow(key: String, title: String, detail: String, width: CGFloat) -> NSView {
        let row = NSView(frame: .zero)
        row.wantsLayer = true
        row.layer?.cornerRadius = 7
        row.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 48).isActive = true

        let keyLabel = NSTextField(labelWithString: key)
        keyLabel.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
        keyLabel.alignment = .center
        keyLabel.textColor = Theme.cursor.withAlphaComponent(0.9)
        keyLabel.wantsLayer = true
        keyLabel.layer?.cornerRadius = 5
        keyLabel.layer?.backgroundColor = Theme.cursor.withAlphaComponent(0.10).cgColor
        keyLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(keyLabel)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = Theme.text.withAlphaComponent(0.9)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(titleLabel)

        let detailLabel = NSTextField(labelWithString: detail)
        detailLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = Theme.text.withAlphaComponent(0.52)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(detailLabel)

        NSLayoutConstraint.activate([
            keyLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
            keyLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            keyLabel.widthAnchor.constraint(equalToConstant: 62),
            keyLabel.heightAnchor.constraint(equalToConstant: 26),
            titleLabel.leadingAnchor.constraint(equalTo: keyLabel.trailingAnchor, constant: 12),
            titleLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 8),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            detailLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
        ])
        return row
    }

    private func linksCard(width: CGFloat) -> NSView {
        let card = makeCardChrome()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: Self.cardInset, left: 10, bottom: Self.cardInset, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let innerW = width - 20
        stack.addArrangedSubview(linkRow(title: "Mission Control", symbol: "square.grid.2x2") { [weak self] in
            self?.hide()
            self?.onOpenActivityOverview?()
        })
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        for v in stack.arrangedSubviews {
            v.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }
        return card
    }

    private func linkRow(title: String, symbol: String, action: @escaping () -> Void) -> SettingsRow {
        let row = SettingsRow(isSelected: false)
        row.onPick = action
        row.heightAnchor.constraint(equalToConstant: 40).isActive = true
        row.setAccessibilityRole(.button)
        row.setAccessibilityLabel(title)
        row.setAccessibilityHelp("Open \(title)")

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        icon.contentTintColor = Theme.text.withAlphaComponent(0.55)
        icon.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(icon)

        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.textColor = Theme.text.withAlphaComponent(0.9)
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)

        let chevron = NSImageView()
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        chevron.contentTintColor = Theme.text.withAlphaComponent(0.28)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(chevron)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            chevron.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
            chevron.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    private func footerNote(width: CGFloat) -> NSView {
        let label = NSTextField(wrappingLabelWithString: "Credentials: ~/Library/Application Support/PaintADE/config.json (0600). No PaintADE subscription — BYOK.")
        label.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        label.textColor = Theme.text.withAlphaComponent(0.48)
        label.preferredMaxLayoutWidth = width
        label.translatesAutoresizingMaskIntoConstraints = false
        let wrap = NSView(frame: .zero)
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: wrap.topAnchor),
            label.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -4),
            label.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
        ])
        return wrap
    }

    private func makeCardChrome() -> NSView {
        let card = NSView(frame: .zero)
        card.wantsLayer = true
        card.layer?.cornerRadius = 9
        card.layer?.backgroundColor = SettingsSurface.fill.cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = Theme.border.cgColor
        card.translatesAutoresizingMaskIntoConstraints = false
        return card
    }

    private func makePillButton(title: String, emphasis: Bool, destructive: Bool = false, action: @escaping () -> Void) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.bezelStyle = .rounded
        b.isBordered = true
        b.font = NSFont.monospacedSystemFont(ofSize: 11, weight: emphasis ? .semibold : .medium)
        b.contentTintColor = destructive
            ? Accent.amber.color
            : (emphasis ? Theme.cursor : Theme.text.withAlphaComponent(0.78))
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 30).isActive = true
        b.setButtonType(.momentaryPushIn)
        b.setAccessibilityElement(true)
        b.setAccessibilityRole(.button)
        b.setAccessibilityLabel(title)
        if destructive {
            b.setAccessibilityHelp("Destructive action")
        }
        let box = CallbackBox(action)
        b.target = box
        b.action = #selector(CallbackBox.invoke)
        objc_setAssociatedObject(b, &AssociatedKeys.callback, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return b
    }

    // MARK: Actions

    @objc private func closeClicked() { hide() }

    private func saveKeysClicked() {
        let groqRaw = groqField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let dashRaw = dashscopeField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let groq: String? = (groqRaw?.isEmpty == false) ? groqRaw : nil
        let dash: String? = (dashRaw?.isEmpty == false) ? dashRaw : nil
        if groq == nil && dash == nil {
            keysStatusLabel?.stringValue = "Nothing changed — enter a key, then save."
            keysStatusLabel?.textColor = Accent.amber.color.withAlphaComponent(0.9)
            return
        }
        onSaveAPIKeys?(groq, dash)
        groqField?.stringValue = ""
        dashscopeField?.stringValue = ""
        refreshIfVisible()
    }

    private func clearKeysClicked() {
        let alert = NSAlert()
        alert.messageText = "Clear API keys?"
        alert.informativeText = "Groq and DashScope will be removed from the local config.json."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        onSaveAPIKeys?("", "")
        groqField?.stringValue = ""
        dashscopeField?.stringValue = ""
        refreshIfVisible()
    }

    private func installDismissMonitor() {
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, self.isPresented else { return event }
                // Accessibility-generated clicks and child-window handoffs can
                // report the workspace window instead of the Settings panel.
                // The screen-space hit test keeps an actual click inside the
                // panel from dismissing it before the control receives action.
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
                if event.keyCode == 53 {
                    self.hide()
                    return nil
                }
                return event
            }
        }
    }
}

// MARK: - Button callback retain

private enum AssociatedKeys {
    static var callback: UInt8 = 0
}

private final class CallbackBox: NSObject {
    let block: () -> Void
    init(_ block: @escaping () -> Void) { self.block = block }
    @objc func invoke() { block() }
}
