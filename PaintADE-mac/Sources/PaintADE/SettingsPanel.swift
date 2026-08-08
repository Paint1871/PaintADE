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
    case connections
    case voice
    case agents
    case workspace
    case shortcuts
    case safety
    case activity

    var title: String {
        switch self {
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
        case .connections: return "Provider access, OAuth, and local credentials."
        case .voice: return "Realtime Voice, speech output, and your pixel Buddy."
        case .agents: return "Permissions for new provider windows and peer work."
        case .workspace: return "Wallpaper, readability, and card arrangement."
        case .shortcuts: return "Keyboard shortcuts and command-center access."
        case .safety: return "PaintADE confirmations for risky actions."
        case .activity: return "A read-only view of workspace activity."
        }
    }

    var groupTitle: String {
        switch self {
        case .connections, .voice: return "SETUP"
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
    private var selectedCategory: SettingsCategory = .connections

    var configProvider: (() -> AppConfig)?
    var onSaveAPIKeys: ((_ groq: String?, _ dashscope: String?) -> Void)?
    var onSelectTTSEngine: ((String) -> Void)?
    var onTestVoice: (() -> Void)?
    var grokOAuthStatusProvider: (() -> String)?
    var grokRealtimeStatusProvider: (() -> String)?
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
        let targetH = min(Self.height, availableH)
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
                group.widthAnchor.constraint(equalToConstant: Self.sidebarW - 4).isActive = true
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
            item.widthAnchor.constraint(equalToConstant: Self.sidebarW - 4).isActive = true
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
        case .connections:
            let keyCount = [cfg.usesGroq, cfg.usesDashScope].filter { $0 }.count
            let oauth = compactStatus(grokOAuthStatusProvider?(), fallback: "Not connected")
            let oauthLower = oauth.lowercased()
            let oauthNeedsAttention = oauthLower.contains("refresh")
                || oauthLower.contains("expired")
                || oauthLower.contains("error")
            let connected = keyCount == 2 && !oauthNeedsAttention
            let summaryTitle = oauthNeedsAttention
                ? "OAuth needs attention"
                : (connected ? "Connections ready" : "Provider access incomplete")
            return (
                "checkmark.shield",
                summaryTitle,
                "Grok OAuth: \(oauth) · provider keys \(keyCount)/2",
                connected ? Accent.mint.color : Accent.amber.color
            )
        case .voice:
            let tts = ttsTitle(cfg.ttsEngine)
            let realtime = compactStatus(grokRealtimeStatusProvider?(), fallback: "Ready")
            let buddy = (grokBuddyEnabledProvider?() ?? true) ? "Buddy on" : "Buddy off"
            return (
                "waveform",
                "Voice status",
                "TTS: \(tts) · Realtime: \(realtime) · \(buddy)",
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
            return ("keyboard", "3 global shortcuts", "⌥⌘V Voice · ⌘K Command Center · ⌘, Settings", Accent.blue.color)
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
        case "grok": return "Grok Voice"
        case "qwen": return "Qwen"
        case "piper": return "Piper"
        default: return "System"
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
        case .connections:
            stack.addArrangedSubview(grokOAuthCard(width: width))
            stack.addArrangedSubview(keysContent(width: width))
        case .voice:
            stack.addArrangedSubview(sectionCard(
                title: "Local TTS",
                subtitle: "Fallback and voice test",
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

    // MARK: Row data

    private typealias RowSpec = (title: String, detail: String, selected: Bool, destructive: Bool, action: () -> Void)

    private func ttsRows() -> [RowSpec] {
        let cfg = configProvider?() ?? AppConfig.load()
        let current = cfg.ttsEngine
        return [
            ("Grok Voice", "OAuth · same voice as Realtime (\(cfg.grokRealtimeVoice))", current == "grok", false, { [weak self] in
                self?.onSelectTTSEngine?("grok"); self?.refreshIfVisible()
            }),
            ("System", "Always available (Mac)", current == "system" || !AppConfig.ttsEngines.contains(current), false, { [weak self] in
                self?.onSelectTTSEngine?("system"); self?.refreshIfVisible()
            }),
            ("Qwen", cfg.usesDashScope ? "DashScope access configured" : "Needs DashScope access under Connections", current == "qwen", false, { [weak self] in
                self?.onSelectTTSEngine?("qwen"); self?.refreshIfVisible()
            }),
            ("Piper", cfg.piperConfigured ? "Configured locally" : "Binary/model in config.json", current == "piper", false, { [weak self] in
                self?.onSelectTTSEngine?("piper"); self?.refreshIfVisible()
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
            "Workspace activity",
            subtitle: "Inspect agents, recent peer messages, and the latest audit events.",
            width: innerW
        ))

        let row = linkRow(title: "Open activity overview", symbol: "list.bullet.rectangle") { [weak self] in
            self?.hide()
            self?.onOpenActivityOverview?()
        }
        row.setAccessibilityLabel("Open activity overview")
        row.setAccessibilityHelp("Open the read-only workspace activity overview")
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
            detail: "STT (Whisper) + Intent-Router",
            hasKey: cfg.usesGroq,
            width: innerW
        )
        groqField = groq.field
        stack.addArrangedSubview(groq.block)

        let dash = makeKeyField(
            title: "DashScope",
            detail: "Qwen TTS (Voice)",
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

        let hint = NSTextField(wrappingLabelWithString: "Empty field = unchanged. Stored locally in config.json (0600); credentials are never inserted into agent chats.")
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
        let g = cfg.usesGroq ? "Groq ✓\(maskedTail(cfg.groqApiKey))" : "Groq missing"
        let d = cfg.usesDashScope ? "DashScope ✓\(maskedTail(cfg.dashscopeApiKey))" : "DashScope missing"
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
        let realtimeDescription = NSTextField(wrappingLabelWithString: "Realtime conversation uses the Buddy, the lower Command Dock, and ⌥⌘V. Realtime sends, dangerous first tasks, and close actions show their confirmation in the Command Dock; while Realtime is active, normal PaintADE TTS confirmations are suppressed.")
        realtimeDescription.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        realtimeDescription.textColor = Theme.text.withAlphaComponent(0.58)
        realtimeDescription.preferredMaxLayoutWidth = width - 24
        realtimeDescription.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(realtimeDescription)

        let fusionDescription = NSTextField(wrappingLabelWithString: "Push-to-talk commands use Fusion: hold Control and release to send. Fusion routes typed and spoken mutations through SafetyGate; dangerous tasks and agent closes ask for an explicit Yes or No.")
        fusionDescription.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        fusionDescription.textColor = Theme.text.withAlphaComponent(0.58)
        fusionDescription.preferredMaxLayoutWidth = width - 24
        fusionDescription.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(fusionDescription)

        let stt = cfg.usesGroq
            ? "STT: Groq Whisper (access under Connections)"
            : "STT: On-device / no cloud access"
        let note = NSTextField(labelWithString: stt)
        note.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        note.textColor = Theme.text.withAlphaComponent(0.66)
        note.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(note)

        stack.addArrangedSubview(makePillButton(title: "Play test", emphasis: true) { [weak self] in
            self?.onTestVoice?()
        })

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            realtimeDescription.widthAnchor.constraint(equalToConstant: width - 24),
            fusionDescription.widthAnchor.constraint(equalToConstant: width - 24),
            note.widthAnchor.constraint(equalToConstant: width - 24),
        ])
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

        let subtitle = NSTextField(wrappingLabelWithString: "Realtime Voice and standalone spoken feedback using your existing Grok/SuperGrok OAuth session. Both paths use the same voice; no xAI token is copied into PaintADE's config.json.")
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
        actions.addArrangedSubview(makePillButton(title: "Start Voice", emphasis: true) { [weak self] in
            self?.onStartGrokRealtime?()
        })
        actions.addArrangedSubview(makePillButton(title: "Stop", emphasis: false) { [weak self] in
            self?.onStopGrokRealtime?()
            self?.refreshIfVisible()
        })
        stack.addArrangedSubview(actions)

        let idleSeconds = (configProvider?() ?? AppConfig.load()).grokRealtimeIdleTimeoutSec
        let idleLabel = idleSeconds > 0 ? "\(Int(idleSeconds / 60)) min of silence" : "disabled"
        let hint = NSTextField(wrappingLabelWithString: "The pixel Voice agent appears at the bottom right; the Command Dock shows its live status and feedback. The speech bubble is hidden in the current surface. After \(idleLabel) without speech, the Realtime connection ends automatically. Agent, Memory, and peer tools continue to use PaintADE permissions and safety confirmations.")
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

        let subtitle = NSTextField(wrappingLabelWithString: "Connect your existing Grok/SuperGrok session for Realtime Voice and TTS. PaintADE does not store an xAI token in config.json.")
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

        stack.addArrangedSubview(makePillButton(title: "Connect Grok OAuth", emphasis: true) { [weak self] in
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
        let enabled = grokBuddyEnabledProvider?() ?? true
        return sectionCard(
            title: "Voice Buddy",
            subtitle: "Keep the character visible in the PaintADE workspace",
            width: width,
            rows: [
                ("On", "Character and image tray are visible; voice status appears in the Command Dock", enabled, false, { [weak self] in
                    self?.onSelectGrokBuddyEnabled?(true)
                    self?.refreshIfVisible()
                }),
                ("Off", "Hide Buddy completely; ⌥⌘V can show it manually", !enabled, false, { [weak self] in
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

        let rows: [(String, String, String)] = [
            ("⌥⌘V", "Voice", "Start / stop Realtime Voice"),
            ("⌘K", "Command Center", "Search agents and actions"),
            ("⌘,", "Settings", "Open this panel"),
        ]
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
        stack.addArrangedSubview(linkRow(title: "Activity overview", symbol: "list.bullet.rectangle") { [weak self] in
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
                guard let self, self.isPresented, event.window !== self.panel else { return event }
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
