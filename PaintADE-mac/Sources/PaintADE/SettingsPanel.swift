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

    init(isSelected: Bool) {
        self.isSelected = isSelected
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = isSelected
            ? Theme.cursor.withAlphaComponent(0.14).cgColor
            : NSColor.white.withAlphaComponent(0.04).cgColor
        layer?.borderWidth = isSelected ? 1 : 0
        layer?.borderColor = Theme.cursor.withAlphaComponent(0.35).cgColor
        contentTintColor = .clear
        target = self
        action = #selector(handlePick)
        translatesAutoresizingMaskIntoConstraints = false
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
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        }
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = isSelected
            ? Theme.cursor.withAlphaComponent(0.14).cgColor
            : NSColor.white.withAlphaComponent(0.04).cgColor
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
    case canvas
    case shortcuts
    case security
    case more

    var title: String {
        switch self {
        case .connections: return "Verbindungen"
        case .voice: return "Voice"
        case .agents: return "Agenten"
        case .canvas: return "Canvas"
        case .shortcuts: return "Kurzbefehle"
        case .security: return "Sicherheit"
        case .more: return "Mehr"
        }
    }

    var symbol: String {
        switch self {
        case .connections: return "point.3.connected.trianglepath.dotted"
        case .voice: return "waveform"
        case .agents: return "person.3.fill"
        case .canvas: return "rectangle.3.group"
        case .shortcuts: return "command"
        case .security: return "shield.lefthalf.filled"
        case .more: return "ellipsis.circle"
        }
    }

    var pageTitle: String {
        switch self {
        case .connections: return "Verbindungen"
        case .voice: return "Voice"
        case .agents: return "Agenten"
        case .canvas: return "Canvas"
        case .shortcuts: return "Kurzbefehle"
        case .security: return "Sicherheit"
        case .more: return "Mehr"
        }
    }

    var pageSubtitle: String {
        switch self {
        case .connections: return "Provider, OAuth und lokale Zugangsdaten an einem Ort."
        case .voice: return "Realtime Voice, TTS und dein Pixel-Buddy."
        case .agents: return "Agenten-Fenster, Rechte und Zusammenarbeit."
        case .canvas: return "Wallpaper, Lesbarkeit und Karten-Anordnung."
        case .shortcuts: return "Schnelle Wege durch dein PaintADE-Command-Center."
        case .security: return "Bestätigungen und Berechtigungen für riskante Aktionen."
        case .more: return "Übersichten und Hinweise."
        }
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
    var onOpenRunOverview: (() -> Void)?
    var heavyRunsEnabledProvider: (() -> Bool)?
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

        glass = Theme.makeGlass(cornerRadius: 18, tintAlpha: max(Theme.glassAlphaPopup, 0.58))
        panel.contentView = glass
    }

    deinit {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let keyDownMonitor { NSEvent.removeMonitor(keyDownMonitor) }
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
        let fallbackScreen = NSScreen.main?.visibleFrame
        guard let screen = resolvedScreen ?? fallbackScreen else { return false }

        let targetH = min(Self.height, screen.height - 60)
        let targetW = min(Self.width, screen.width - 40)

        // Root: sidebar | divider | detail
        let texture = SettingsTextureView()
        if let textureURL = Bundle.main.url(forResource: "paintade-settings-texture", withExtension: "png") {
            texture.image = NSImage(contentsOf: textureURL)
        }
        texture.imageScaling = .scaleAxesIndependently
        texture.alphaValue = 0.16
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

        let headerDetail = NSTextField(labelWithString: "COMMAND CENTER  //  SETTINGS")
        headerDetail.font = NSFont.monospacedSystemFont(ofSize: 8, weight: .medium)
        headerDetail.textColor = Theme.text.withAlphaComponent(0.34)
        headerDetail.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(headerDetail)

        let spacer = NSView(frame: .zero)
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.heightAnchor.constraint(equalToConstant: 16).isActive = true
        stack.addArrangedSubview(spacer)

        for cat in SettingsCategory.allCases {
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
        subtitle.textColor = Theme.text.withAlphaComponent(0.48)
        subtitle.preferredMaxLayoutWidth = width - 40
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(subtitle)

        let close = NSButton(title: "", target: self, action: #selector(closeClicked))
        close.isBordered = false
        close.bezelStyle = .regularSquare
        close.contentTintColor = Theme.text.withAlphaComponent(0.5)
        close.toolTip = "Schließen"
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Schließen")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        close.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(close)

        let content = contentStack(for: cat, width: width)
        content.translatesAutoresizingMaskIntoConstraints = false

        // Measure content
        content.setFrameSize(NSSize(width: width, height: 10_000))
        content.layoutSubtreeIfNeeded()
        let contentH = max(1, content.fittingSize.height)
        let headerBlock: CGFloat = 56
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

            scroll.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 16),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])

        document.setFrameSize(NSSize(width: width, height: contentH))
        document.scroll(NSPoint(x: 0, y: 0))
        return box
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
                title: "LOKALES TTS",
                subtitle: "Fallback und Sprachprobe",
                width: width,
                rows: ttsRows()
            ))
            stack.addArrangedSubview(voiceActionsCard(width: width))
            stack.addArrangedSubview(grokRealtimeCard(width: width))
            stack.addArrangedSubview(grokBuddyCard(width: width))
        case .agents:
            stack.addArrangedSubview(sectionCard(
                title: "AGENTEN-FENSTER",
                subtitle: "Rechte nur für neu geöffnete Provider-Fenster",
                width: width,
                rows: agentRows()
            ))
        case .canvas:
            stack.addArrangedSubview(sectionCard(
                title: "ARBEITSFLÄCHE",
                subtitle: "Lesbarkeit über dem Pixel-Wallpaper",
                width: width,
                rows: desktopRows()
            ))
            stack.addArrangedSubview(wallpaperCard(width: width))
            stack.addArrangedSubview(sectionCard(
                title: "KARTEN-ANORDNUNG",
                subtitle: "Wie neue und bestehende Agenten platziert werden",
                width: width,
                rows: layoutRows()
            ))
        case .shortcuts:
            stack.addArrangedSubview(shortcutsCard(width: width))
        case .security:
            stack.addArrangedSubview(sectionCard(
                title: "APP-BESTÄTIGUNGEN",
                subtitle: "vor riskanten Tasks und Schließen",
                width: width,
                rows: securityRows()
            ))
        case .more:
            stack.addArrangedSubview(linksCard(width: width))
            stack.addArrangedSubview(footerNote(width: width))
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
            ("Grok Voice", "OAuth · gleiche Stimme wie Realtime (\(cfg.grokRealtimeVoice))", current == "grok", false, { [weak self] in
                self?.onSelectTTSEngine?("grok"); self?.refreshIfVisible()
            }),
            ("System", "Immer verfügbar (Mac)", current == "system" || !AppConfig.ttsEngines.contains(current), false, { [weak self] in
                self?.onSelectTTSEngine?("system"); self?.refreshIfVisible()
            }),
            ("Qwen", cfg.usesDashScope ? "DashScope-Zugang gesetzt" : "Braucht DashScope-Zugang unter Verbindungen", current == "qwen", false, { [weak self] in
                self?.onSelectTTSEngine?("qwen"); self?.refreshIfVisible()
            }),
            ("Piper", cfg.piperConfigured ? "Lokal konfiguriert" : "Binary/Model in config.json", current == "piper", false, { [weak self] in
                self?.onSelectTTSEngine?("piper"); self?.refreshIfVisible()
            }),
        ]
    }

    private func securityRows() -> [RowSpec] {
        let current = confirmationModeProvider?() ?? "dangerous"
        return [
            ("Standard", "Nur Risiken bestätigen", current == "dangerous", false, { [weak self] in
                self?.onSelectConfirmationMode?("dangerous"); self?.refreshIfVisible()
            }),
            ("Strikt", "Alles bestätigen", current == "always", false, { [weak self] in
                self?.onSelectConfirmationMode?("always"); self?.refreshIfVisible()
            }),
            ("YOLO", "App-Bestätigungen aus (bewusst)", current == "yolo", true, { [weak self] in
                self?.onSelectConfirmationMode?("yolo"); self?.refreshIfVisible()
            }),
        ]
    }

    private func agentRows() -> [RowSpec] {
        let current = agentPermissionModeProvider?() ?? .defaultMode
        return AgentPermissionMode.allCases.map { mode in
            let (title, detail): (String, String) = {
                switch mode {
                case .normal: return ("Normal", "CLI fragt selbst")
                case .automatic: return ("Auto", "Soweit unterstützt")
                case .yolo: return ("CLI-YOLO", "Provider-Bestätigungen überspringen")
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
            (0.08, "Hell"),
            (0.14, "Ausgewogen"),
            (0.24, "Gedämpft"),
            (0.34, "Dunkel"),
        ].map { value, title in
            (title, "", abs(current - value) < 0.035, false, { [weak self] in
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
            "Pixel-Wallpaper",
            subtitle: "Motive passend zum Buddy auswählen",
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
        actions.addArrangedSubview(makePillButton(title: "Eigenes Bild wählen", emphasis: true) { [weak self] in
            self?.onChooseCustomWallpaper?()
        })
        actions.addArrangedSubview(makePillButton(title: "Wallpaper entfernen", emphasis: false) { [weak self] in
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
                case .manual: return "Positionen behalten"
                case .newCards: return "Nur neue platzieren"
                case .automatic: return "Bei Open/Close"
                }
            }()
            return (mode.title, detail, current == mode, false, { [weak self] in
                self?.onSelectAutoArrangeMode?(mode); self?.refreshIfVisible()
            })
        }
    }

    // MARK: Cards / content builders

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

        let title = NSTextField(labelWithString: text.uppercased())
        title.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        title.textColor = Theme.text.withAlphaComponent(0.42)
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)

        if let subtitle, !subtitle.isEmpty {
            row.heightAnchor.constraint(equalToConstant: 36).isActive = true
            let sub = NSTextField(labelWithString: subtitle)
            sub.font = NSFont.systemFont(ofSize: 11, weight: .regular)
            sub.textColor = Theme.text.withAlphaComponent(0.38)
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
        let row = SettingsRow(isSelected: isSelected)
        row.onPick = action
        row.heightAnchor.constraint(equalToConstant: detail.isEmpty ? 40 : 48).isActive = true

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

        var trailing = row.trailingAnchor
        if isSelected {
            let check = NSImageView()
            check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .bold))
            check.contentTintColor = Theme.cursor
            check.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(check)
            NSLayoutConstraint.activate([
                check.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
                check.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                check.widthAnchor.constraint(equalToConstant: 14),
            ])
            trailing = check.leadingAnchor
        }

        if detail.isEmpty {
            NSLayoutConstraint.activate([
                titleLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
                titleLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailing, constant: -10),
            ])
        } else {
            let detailLabel = NSTextField(labelWithString: detail)
            detailLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
            detailLabel.textColor = Theme.text.withAlphaComponent(0.42)
            detailLabel.lineBreakMode = .byTruncatingTail
            detailLabel.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(detailLabel)
            NSLayoutConstraint.activate([
                titleLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
                titleLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 8),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailing, constant: -10),
                detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
                detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailing, constant: -10),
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

        let statusTitle = NSTextField(labelWithString: "PROVIDER STATUS")
        statusTitle.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        statusTitle.textColor = Theme.cursor.withAlphaComponent(0.72)
        statusTitle.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(statusTitle)

        let status = NSTextField(labelWithString: keysStatusLine(cfg))
        status.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        status.textColor = Theme.text.withAlphaComponent(0.55)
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
        actions.addArrangedSubview(makePillButton(title: "Zugangsdaten speichern", emphasis: true) { [weak self] in
            self?.saveKeysClicked()
        })
        actions.addArrangedSubview(makePillButton(title: "Alle löschen", emphasis: false) { [weak self] in
            self?.clearKeysClicked()
        })
        stack.addArrangedSubview(actions)

        let hint = NSTextField(wrappingLabelWithString: "Leeres Feld = unverändert. Speicherung bleibt lokal in config.json (0600); Zugangsdaten werden nie in Agent-Chats eingefügt.")
        hint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hint.textColor = Theme.text.withAlphaComponent(0.38)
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
        let g = cfg.usesGroq ? "Groq ✓\(maskedTail(cfg.groqApiKey))" : "Groq fehlt"
        let d = cfg.usesDashScope ? "DashScope ✓\(maskedTail(cfg.dashscopeApiKey))" : "DashScope fehlt"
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

        let badge = NSTextField(labelWithString: hasKey ? "gesetzt" : "fehlt")
        badge.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        badge.textColor = hasKey
            ? Accent.mint.color.withAlphaComponent(0.9)
            : Accent.amber.color.withAlphaComponent(0.85)
        badge.translatesAutoresizingMaskIntoConstraints = false
        block.addSubview(badge)

        let detailL = NSTextField(labelWithString: detail)
        detailL.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detailL.textColor = Theme.text.withAlphaComponent(0.42)
        detailL.translatesAutoresizingMaskIntoConstraints = false
        block.addSubview(detailL)

        let field = NSSecureTextField(string: "")
        field.placeholderString = hasKey ? "••••  neu eintippen zum Ersetzen" : "API-Key einfügen"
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
        let stt = cfg.usesGroq
            ? "STT: Groq Whisper (Zugang unter Verbindungen)"
            : "STT: On-Device / ohne Cloud-Zugang"
        let note = NSTextField(labelWithString: stt)
        note.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        note.textColor = Theme.text.withAlphaComponent(0.5)
        note.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(note)

        stack.addArrangedSubview(makePillButton(title: "Probe abspielen", emphasis: true) { [weak self] in
            self?.onTestVoice?()
        })

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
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

        let subtitle = NSTextField(wrappingLabelWithString: "Realtime Voice und eigenständige Sprachrückmeldungen mit deiner bestehenden Grok-/SuperGrok-OAuth-Sitzung. Beide Pfade nutzen dieselbe Stimme; kein xAI-Token wird in PaintADEs config.json kopiert.")
        subtitle.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        subtitle.textColor = Theme.text.withAlphaComponent(0.48)
        subtitle.preferredMaxLayoutWidth = width - 24
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(subtitle)

        let oauth = NSTextField(labelWithString: "OAuth: \(grokOAuthStatusProvider?() ?? "Status unbekannt")")
        oauth.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        oauth.textColor = Theme.text.withAlphaComponent(0.58)
        oauth.lineBreakMode = .byTruncatingTail
        oauth.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(oauth)

        let realtime = NSTextField(labelWithString: "Realtime: \(grokRealtimeStatusProvider?() ?? "Bereit")")
        realtime.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        realtime.textColor = Accent.mint.color.withAlphaComponent(0.82)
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
        actions.addArrangedSubview(makePillButton(title: "Voice starten", emphasis: true) { [weak self] in
            self?.onStartGrokRealtime?()
        })
        actions.addArrangedSubview(makePillButton(title: "Stoppen", emphasis: false) { [weak self] in
            self?.onStopGrokRealtime?()
            self?.refreshIfVisible()
        })
        stack.addArrangedSubview(actions)

        let idleSeconds = (configProvider?() ?? AppConfig.load()).grokRealtimeIdleTimeoutSec
        let idleLabel = idleSeconds > 0 ? "\(Int(idleSeconds / 60)) Min. Stille" : "deaktiviert"
        let hint = NSTextField(wrappingLabelWithString: "Der Pixel-Voice-Agent erscheint unten rechts und zeigt seine Antworten in einer Sprechblase. Bei \(idleLabel) ohne Sprache wird die Realtime-Verbindung automatisch beendet. Agenten-, Memory- und Peer-Tools nutzen weiterhin PaintADEs Berechtigungen und Sicherheitsabfragen.")
        hint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hint.textColor = Theme.text.withAlphaComponent(0.38)
        hint.preferredMaxLayoutWidth = width - 24
        hint.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(hint)

        NSLayoutConstraint.activate([
            card.heightAnchor.constraint(equalToConstant: 246),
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

        let title = NSTextField(labelWithString: "GROK / OAUTH")
        title.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        title.textColor = Theme.cursor.withAlphaComponent(0.78)
        title.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(title)

        let subtitle = NSTextField(wrappingLabelWithString: "Verbindet deine bestehende Grok-/SuperGrok-Sitzung für Realtime Voice und TTS. PaintADE speichert dabei keinen xAI-Token in config.json.")
        subtitle.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        subtitle.textColor = Theme.text.withAlphaComponent(0.48)
        subtitle.preferredMaxLayoutWidth = width - 24
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(subtitle)

        let oauthStatus = grokOAuthStatusProvider?() ?? "unbekannt"
        let status = NSTextField(labelWithString: "Status: \(oauthStatus)")
        status.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        status.textColor = Theme.text.withAlphaComponent(0.64)
        status.lineBreakMode = .byTruncatingTail
        status.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(status)

        stack.addArrangedSubview(makePillButton(title: "Grok-OAuth verbinden", emphasis: true) { [weak self] in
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
            title: "Voice-Buddy",
            subtitle: "Figur dauerhaft im PaintADE-Workspace anzeigen",
            width: width,
            rows: [
                ("An", "Figur und Sprechblase sind sichtbar", enabled, false, { [weak self] in
                    self?.onSelectGrokBuddyEnabled?(true)
                    self?.refreshIfVisible()
                }),
                ("Aus", "Buddy komplett ausblenden; ⌥⌘V kann ihn manuell zeigen", !enabled, false, { [weak self] in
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
            "GLOBAL SHORTCUTS",
            subtitle: "Funktioniert auch dann, wenn ein Agentenfenster aktiv ist",
            width: innerW
        ))

        let rows: [(String, String, String)] = [
            ("⌥⌘V", "Voice", "Realtime Voice starten / stoppen"),
            ("⌘K", "Command Center", "Agenten und Aktionen suchen"),
            ("⌘,", "Einstellungen", "Dieses Panel öffnen"),
        ]
        for (key, title, detail) in rows {
            let row = shortcutRow(key: key, title: title, detail: detail, width: innerW)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: innerW).isActive = true
        }

        let note = NSTextField(wrappingLabelWithString: "Shortcuts sind bewusst zentral gesammelt. Die Voice-Taste und der Buddy verwenden denselben Voice-Zustand.")
        note.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        note.textColor = Theme.text.withAlphaComponent(0.38)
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
        detailLabel.textColor = Theme.text.withAlphaComponent(0.42)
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
        stack.addArrangedSubview(linkRow(title: "Arbeitsübersicht", symbol: "list.bullet.rectangle") { [weak self] in
            self?.hide()
            self?.onOpenActivityOverview?()
        })
        if heavyRunsEnabledProvider?() ?? false {
            stack.addArrangedSubview(linkRow(title: "Run-Übersicht", symbol: "point.3.connected.trianglepath.dotted") { [weak self] in
                self?.hide()
                self?.onOpenRunOverview?()
            })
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

    private func linkRow(title: String, symbol: String, action: @escaping () -> Void) -> SettingsRow {
        let row = SettingsRow(isSelected: false)
        row.onPick = action
        row.heightAnchor.constraint(equalToConstant: 40).isActive = true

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
        let label = NSTextField(wrappingLabelWithString: "Zugänge: ~/Library/Application Support/PaintADE/config.json (0600). Kein PaintADE-Abo — BYOK.")
        label.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        label.textColor = Theme.text.withAlphaComponent(0.34)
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
        card.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = Theme.cursor.withAlphaComponent(0.11).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false
        return card
    }

    private func makePillButton(title: String, emphasis: Bool, action: @escaping () -> Void) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.bezelStyle = .rounded
        b.isBordered = true
        b.font = NSFont.monospacedSystemFont(ofSize: 11, weight: emphasis ? .semibold : .medium)
        b.contentTintColor = emphasis ? Theme.cursor : Theme.text.withAlphaComponent(0.75)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 30).isActive = true
        b.setButtonType(.momentaryPushIn)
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
            keysStatusLabel?.stringValue = "Nichts geändert — Key eintippen, dann speichern."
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
        alert.messageText = "API-Keys löschen?"
        alert.informativeText = "Groq und DashScope werden aus der lokalen config.json entfernt."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Löschen")
        alert.addButton(withTitle: "Abbrechen")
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
