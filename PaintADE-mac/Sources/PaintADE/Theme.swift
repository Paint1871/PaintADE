import AppKit

// MARK: - Theme

enum Theme {
    // Mode-independent accents.
    static let controlFocus = NSColor(srgbRed: 0.68, green: 0.80, blue: 0.90, alpha: 1)
    static let floatingGlow = NSColor(srgbRed: 0.48, green: 0.67, blue: 0.80, alpha: 1)

    /// Switchable appearance. `dark` = translucent anthracite glass with light
    /// ink; `light` = milky glass with dark ink (fleet look). Persisted in
    /// config.json; read lazily so the very first painted surface is correct.
    enum Appearance: String {
        case dark, light
        static let changed = Notification.Name("PaintADE.Appearance.changed")
    }

    static var appearance: Appearance =
        Appearance(rawValue: AppConfig.load().appearance) ?? .dark

    private struct Palette {
        let text: NSColor
        let textDim: NSColor
        let card: NSColor
        let bg: NSColor
        let well: NSColor
        let terminalInk: NSColor
        let cursor: NSColor
        let border: NSColor
        let rimBody: NSColor
        let rimTop: NSColor
        let glassAlphaCard: CGFloat
        let glassAlphaBar: CGFloat
        let glassAlphaPopup: CGFloat
        let glassAlphaLauncher: CGFloat
        let terminalTextPlaneAlpha: CGFloat
    }

    private static let darkPalette = Palette(
        text: NSColor(srgbRed: 0.875, green: 0.890, blue: 0.914, alpha: 1),       // #dfe3e9
        textDim: NSColor(srgbRed: 0.541, green: 0.576, blue: 0.639, alpha: 1),   // #8a93a3
        card: NSColor(srgbRed: 0.067, green: 0.075, blue: 0.094, alpha: 1),       // #111318
        bg: NSColor(srgbRed: 0.039, green: 0.047, blue: 0.059, alpha: 1),         // #0a0c0f
        well: NSColor(srgbRed: 0.031, green: 0.039, blue: 0.051, alpha: 1),       // #080a0d
        terminalInk: NSColor(srgbRed: 0.035, green: 0.078, blue: 0.114, alpha: 1),// #09141d
        cursor: NSColor(srgbRed: 0.435, green: 0.702, blue: 0.780, alpha: 1),     // #6fb3c7
        border: NSColor(white: 1, alpha: 0.08),
        rimBody: NSColor(white: 1, alpha: 0.10),
        rimTop: NSColor(white: 1, alpha: 0.28),
        // Low tint = wallpaper shows through empty card regions (CNVS-like).
        glassAlphaCard: 0.04,
        // Bar needs enough body for placeholder/project text over bright sky.
        glassAlphaBar: 0.16,
        // Popovers (settings) should read as solid glass, not washed wallpaper.
        glassAlphaPopup: 0.48,
        // The command palette is a lightweight launcher, not a modal sheet.
        glassAlphaLauncher: 0.05,
        terminalTextPlaneAlpha: 0.04
    )

    private static let lightPalette = Palette(
        text: NSColor(srgbRed: 0.106, green: 0.122, blue: 0.137, alpha: 1),       // #1b1f23
        textDim: NSColor(srgbRed: 0.345, green: 0.380, blue: 0.439, alpha: 1),    // #586170
        card: NSColor(srgbRed: 0.933, green: 0.945, blue: 0.957, alpha: 1),       // #eef1f4
        bg: NSColor(srgbRed: 0.906, green: 0.922, blue: 0.937, alpha: 1),         // #e7ebef
        well: NSColor(srgbRed: 0.867, green: 0.886, blue: 0.906, alpha: 1),       // #dde2e7
        terminalInk: NSColor(srgbRed: 0.965, green: 0.973, blue: 0.980, alpha: 1),// #f6f8fa
        cursor: NSColor(srgbRed: 0.184, green: 0.435, blue: 0.525, alpha: 1),     // #2f6f86
        border: NSColor(white: 0, alpha: 0.10),
        rimBody: NSColor(white: 0, alpha: 0.05),
        rimTop: NSColor(white: 1, alpha: 0.55),
        glassAlphaCard: 0.60,
        glassAlphaBar: 0.65,
        glassAlphaPopup: 0.78,
        glassAlphaLauncher: 0.20,
        terminalTextPlaneAlpha: 0.85
    )

    private static var palette: Palette { appearance == .light ? lightPalette : darkPalette }

    static var bg: NSColor { palette.bg }
    static var card: NSColor { palette.card }
    static var well: NSColor { palette.well }
    static var terminalInk: NSColor { palette.terminalInk }
    static var text: NSColor { palette.text }
    static var textDim: NSColor { palette.textDim }
    static var cursor: NSColor { palette.cursor }
    static var border: NSColor { palette.border }
    static var rimBody: NSColor { palette.rimBody }
    static var rimTop: NSColor { palette.rimTop }
    static var glassAlphaCard: CGFloat { palette.glassAlphaCard }
    static var glassAlphaBar: CGFloat { palette.glassAlphaBar }
    static var glassAlphaPopup: CGFloat { palette.glassAlphaPopup }
    static var glassAlphaLauncher: CGFloat { palette.glassAlphaLauncher }
    /// Default-cell ink plane alpha for SwiftTerm. Glyphs are painted
    /// independently and stay fully opaque, so this stays translucent in
    /// every appearance (the self-test pins it below 0.46).
    static var terminalTextPlaneAlpha: CGFloat { palette.terminalTextPlaneAlpha }
    /// Dark terminals use the glass surface underneath as their default cell
    /// plane. Explicit ANSI/TUI backgrounds remain visible; only the default
    /// empty terminal canvas is cleared so the wallpaper can breathe through.
    static var terminalTextPlaneColor: NSColor {
        appearance == .dark ? .clear : palette.terminalInk.withAlphaComponent(palette.terminalTextPlaneAlpha)
    }

    /// Switch appearance at runtime: update the active palette, optionally
    /// persist, and broadcast so live surfaces re-theme without a relaunch.
    static func setAppearance(_ value: Appearance, persist: Bool = true) {
        appearance = value
        if persist {
            AppConfig.write { $0["appearance"] = value.rawValue }
        }
        let post = { NotificationCenter.default.post(name: Appearance.changed, object: nil) }
        if Thread.isMainThread { post() } else { DispatchQueue.main.async(execute: post) }
    }

    static let gripStroke = NSColor(white: 1, alpha: 0.75)
    static let gripShadow = NSColor(white: 0, alpha: 0.40)
    /// Clear breathing room inside a borderless window. It gives the custom
    /// rounded shadow a real canvas to fade into instead of clipping it at
    /// the window's rectangular backing edge. Kept modest so cards feel light.
    static let cardExteriorInset: CGFloat = 12

    static func mono(_ size: CGFloat) -> NSFont {
        NSFont(name: "Menlo", size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// A dark Liquid Glass surface.
    ///
    /// On macOS 26+ this is a real `NSGlassEffectView` (Tahoe liquid glass).
    /// Below that — or with Reduce Transparency enabled — it is a
    /// `.hudWindow`/`.behindWindow` material with an anthracite tint (which
    /// itself renders as glass on 26). Both paths add the signature inner rim
    /// (white 0.30 top → 0.10 body) and a 1px outer hairline.
    ///
    /// Add further subviews directly on the returned container — they are
    /// routed into a stable content host (on macOS 26 the glass effect's
    /// content view). Rebuilds must call `clearContent()` so chrome is never
    /// torn down. The glass/rim auto-resize with the container.
    static func makeGlass(cornerRadius: CGFloat, tintAlpha: CGFloat = 0.32, clipsToBounds: Bool = true) -> GlassSurface {
        GlassSurface(cornerRadius: cornerRadius, tintAlpha: tintAlpha, clipsToBounds: clipsToBounds, style: .liquid)
    }

    /// Lightweight workspace surface for the pixel-art canvas. It deliberately
    /// avoids NSGlassEffectView's dense native material so wallpaper remains a
    /// first-class part of terminal cards and command surfaces.
    static func makePixelGlass(cornerRadius: CGFloat, tintAlpha: CGFloat = 0.025, clipsToBounds: Bool = true) -> GlassSurface {
        GlassSurface(cornerRadius: cornerRadius, tintAlpha: tintAlpha, clipsToBounds: clipsToBounds, style: .pixel)
    }

    /// Terminal surface with a very light backdrop blur. The terminal text
    /// plane remains transparent, so this only gives the card enough separation
    /// from the pixel wallpaper to improve readability.
    static func makeTerminalGlass(cornerRadius: CGFloat, tintAlpha: CGFloat = 0.07, clipsToBounds: Bool = true) -> GlassSurface {
        GlassSurface(cornerRadius: cornerRadius, tintAlpha: tintAlpha, clipsToBounds: clipsToBounds, style: .terminal)
    }

    /// Borderless NSWindows still cast a rectangular system shadow. Cards use
    /// this sibling instead, so their elevation follows the same rounded
    /// silhouette as the glass and never leaves square corners behind.
    static func makeCardShadow(cornerRadius: CGFloat) -> NSView {
        RoundedCardShadowView(cornerRadius: cornerRadius)
    }

    /// Central animation helper honoring Reduce Motion: runs `changes`
    /// instantly when the accessibility setting is on, otherwise animates.
    /// Read at call time so toggling the setting takes effect immediately.
    static func animate(
        duration: TimeInterval,
        timingFunction: CAMediaTimingFunction? = nil,
        changes: @escaping () -> Void,
        completion: (() -> Void)? = nil
    ) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            changes()
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            if let timingFunction { ctx.timingFunction = timingFunction }
            changes()
        }, completionHandler: completion)
    }
}

private final class RoundedCardShadowView: NSView {
    private let shadowCornerRadius: CGFloat

    init(cornerRadius: CGFloat) {
        shadowCornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        // A nearly transparent fill gives Core Animation a shape to cast
        // without introducing another visible dark card behind the glass.
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.008).cgColor
        layer?.shadowColor = NSColor.black.cgColor
        // Soft lift only — heavy shadows make translucent cards look solid.
        layer?.shadowOpacity = 0.22
        // Keep the entire falloff inside `cardExteriorInset` (12pt).
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        layer?.masksToBounds = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: max(0, shadowCornerRadius - 0.5),
            cornerHeight: max(0, shadowCornerRadius - 0.5),
            transform: nil
        )
    }
}

// MARK: - Glass surface

final class GlassSurface: NSView {
    enum Style {
        case liquid, pixel, terminal
    }

    private var glassEffectView: NSView?
    private var blurEffectView: NSVisualEffectView?
    /// Stable host for caller content. Never torn down by `clearContent()`.
    /// On macOS 26 this is the `NSGlassEffectView` content view; elsewhere it
    /// is a full-bleed sibling above the chrome layers.
    private let contentHost = NSView(frame: .zero)
    private let tintAlpha: CGFloat
    private let reduceTransparency: Bool
    private let style: Style
    private var tintLayerView: NSView?

    init(cornerRadius: CGFloat, tintAlpha: CGFloat, clipsToBounds: Bool = true, style: Style = .liquid) {
        self.tintAlpha = tintAlpha
        self.reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        // The terminal renderer is rectangular. The card must own the mask so
        // its ink can never leak into square corners; NSWindow's normal shadow
        // supplies the outside elevation without compromising that clipping.
        layer?.masksToBounds = clipsToBounds
        contentHost.wantsLayer = false

        if style == .liquid, #available(macOS 26.0, *), !reduceTransparency {
            // True liquid glass: the effect view encloses the content host.
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.tintColor = Theme.card.withAlphaComponent(tintAlpha)
            glass.translatesAutoresizingMaskIntoConstraints = false
            glass.contentView = contentHost
            super.addSubview(glass)
            NSLayoutConstraint.activate([
                glass.leadingAnchor.constraint(equalTo: leadingAnchor),
                glass.trailingAnchor.constraint(equalTo: trailingAnchor),
                glass.topAnchor.constraint(equalTo: topAnchor),
                glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            glassEffectView = glass
        } else if reduceTransparency {
            // Fully opaque anthracite instead of blur.
            layer?.backgroundColor = Theme.bg.cgColor
        } else if style == .pixel {
            // Pixel surfaces should expose the actual artwork beneath them.
            // A plain alpha tint is intentionally used instead of a blur
            // material, which otherwise turns the card into a grey slab.
            let tint = NSView(frame: bounds)
            tint.wantsLayer = true
            tint.layer?.backgroundColor = Theme.card.withAlphaComponent(tintAlpha).cgColor
            tint.layer?.cornerRadius = cornerRadius
            tint.autoresizingMask = [.width, .height]
            super.addSubview(tint)
            self.tintLayerView = tint
        } else {
            let blur = NSVisualEffectView(frame: bounds)
            blur.material = .underWindowBackground
            blur.blendingMode = .behindWindow
            blur.state = .active
            // Keep the blur atmospheric rather than turning the terminal into
            // another opaque panel. The card tint supplies the small amount of
            // contrast that remains after the blur is composited.
            blur.alphaValue = 0.24
            blur.autoresizingMask = [.width, .height]
            blur.wantsLayer = true
            blur.layer?.cornerRadius = cornerRadius
            blur.layer?.masksToBounds = true
            super.addSubview(blur)
            self.blurEffectView = blur

            let tint = NSView(frame: bounds)
            tint.wantsLayer = true
            tint.layer?.backgroundColor = Theme.card.withAlphaComponent(tintAlpha).cgColor
            tint.layer?.cornerRadius = cornerRadius
            tint.autoresizingMask = [.width, .height]
            super.addSubview(tint)
            self.tintLayerView = tint
        }

        layer?.borderColor = borderColor.cgColor
        layer?.borderWidth = 1

        if style == .liquid {
            // Inner specular rim — visual only, never steals hits from content.
            let rim = RimView()
            rim.rimCornerRadius = cornerRadius
            rim.autoresizingMask = [.width, .height]
            super.addSubview(rim)
        }

        // Non-glass-effect paths: host sits above chrome so content is visible
        // and clickable. (macOS 26 already embedded it as glass.contentView.)
        if contentHost.superview == nil {
            contentHost.frame = bounds
            contentHost.autoresizingMask = [.width, .height]
            super.addSubview(contentHost)
        }

        NotificationCenter.default.addObserver(self, selector: #selector(handleAppearanceChange), name: Theme.Appearance.changed, object: nil)
        applyAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Preserve the legacy contract: callers add subviews directly to the
    /// surface. They always land in the stable content host.
    override func addSubview(_ view: NSView) {
        contentHost.addSubview(view)
    }

    /// Remove caller content without destroying glass chrome, rim, or host.
    /// Prefer this over `subviews.forEach { $0.removeFromSuperview() }`, which
    /// would tear down `NSGlassEffectView` / blur layers and leave an empty
    /// bordered ghost panel (especially on macOS 26).
    func clearContent() {
        contentHost.subviews.forEach { $0.removeFromSuperview() }
    }

    @objc private func handleAppearanceChange() { applyAppearance() }

    private var borderColor: NSColor {
        if reduceTransparency { return NSColor.white.withAlphaComponent(0.15) }
        if style == .pixel { return Theme.cursor.withAlphaComponent(0.22) }
        return Theme.border
    }

    private func applyAppearance() {
        layer?.borderColor = borderColor.cgColor
        if reduceTransparency {
            layer?.backgroundColor = Theme.bg.cgColor
        } else if let tintLayerView {
            tintLayerView.layer?.backgroundColor = Theme.card.withAlphaComponent(tintAlpha).cgColor
        }
        if #available(macOS 26.0, *), let glass = glassEffectView as? NSGlassEffectView {
            glass.tintColor = Theme.card.withAlphaComponent(tintAlpha)
        }
    }

    deinit { NotificationCenter.default.removeObserver(self) }
}

/// 1px inner glass rim: bright specular band along the top, faint body
/// elsewhere — the defining highlight of the liquid-glass look.
private final class RimView: NSView {
    var rimCornerRadius: CGFloat = 18 {
        didSet { needsLayout = true }
    }
    private let gradient = CAGradientLayer()
    private let mask = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Non-flipped layer: y=0 is bottom, so start at the TOP (1.0).
        gradient.colors = [Theme.rimTop.cgColor, Theme.rimBody.cgColor, Theme.rimBody.cgColor]
        gradient.locations = [0, 0.18, 1]
        gradient.startPoint = CGPoint(x: 0.5, y: 1.0)
        gradient.endPoint = CGPoint(x: 0.5, y: 0.0)
        mask.fillColor = nil
        mask.strokeColor = NSColor.black.cgColor
        mask.lineWidth = 1
        gradient.mask = mask
        layer?.addSublayer(gradient)
        NotificationCenter.default.addObserver(self, selector: #selector(handleAppearanceChange), name: Theme.Appearance.changed, object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Decorative only — clicks must reach content beneath / inside the glass.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    @objc private func handleAppearanceChange() {
        gradient.colors = [Theme.rimTop.cgColor, Theme.rimBody.cgColor, Theme.rimBody.cgColor]
    }
    deinit { NotificationCenter.default.removeObserver(self) }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        mask.frame = bounds
        mask.path = CGPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: max(0, rimCornerRadius - 0.5),
            cornerHeight: max(0, rimCornerRadius - 0.5),
            transform: nil
        )
        CATransaction.commit()
    }
}

// MARK: - Accent

enum Accent {
    case mint, blue, amber, red, cyan, purple, slate

    var color: NSColor {
        switch self {
        case .mint:   return NSColor(srgbRed: 0.475, green: 0.690, blue: 0.549, alpha: 1) // #79b08c
        case .blue:   return NSColor(srgbRed: 0.435, green: 0.624, blue: 0.780, alpha: 1) // #6f9fc7
        case .amber:  return NSColor(srgbRed: 0.788, green: 0.639, blue: 0.361, alpha: 1) // #c9a35c
        case .red:    return NSColor(srgbRed: 0.702, green: 0.384, blue: 0.384, alpha: 1) // #b36262
        case .cyan:   return NSColor(srgbRed: 0.435, green: 0.702, blue: 0.780, alpha: 1) // #6fb3c7
        case .purple: return NSColor(srgbRed: 0.659, green: 0.510, blue: 0.780, alpha: 1) // #a882c7
        case .slate:  return NSColor(srgbRed: 0.541, green: 0.576, blue: 0.639, alpha: 1) // #8a93a3
        }
    }
}

// MARK: - Provider

struct Provider {
    let id: String
    let label: String
    let command: String? // nil = plain shell, no CLI auto-launch
    let accent: Accent
    let symbol: String

    var isPlainShell: Bool { command == nil }

    /// Exact, session-only CLI invocation. PaintADE never writes provider
    /// configuration files, so closing the card ends this permission policy.
    func launchConfiguration(for mode: AgentPermissionMode) -> ProviderLaunchConfiguration {
        guard let command else {
            return ProviderLaunchConfiguration(command: nil, badge: nil, usesFallback: false)
        }
        switch mode {
        case .normal:
            return ProviderLaunchConfiguration(command: command, badge: nil, usesFallback: false)
        case .automatic:
            switch id {
            case "claude":
                return ProviderLaunchConfiguration(command: "\(command) --permission-mode auto", badge: "auto", usesFallback: false)
            case "grok":
                return ProviderLaunchConfiguration(command: "\(command) --permission-mode auto", badge: "auto", usesFallback: false)
            case "opencode":
                return ProviderLaunchConfiguration(command: "\(command) --auto", badge: "auto", usesFallback: false)
            default:
                // Keep providers with no verified interactive auto mode safe;
                // never guess an undocumented permission flag.
                return ProviderLaunchConfiguration(command: command, badge: "auto?", usesFallback: true)
            }
        case .yolo:
            switch id {
            case "codex":
                // This bypasses both approvals and Codex's sandbox.
                // Quiet title badge only — full risk copy lives in the tooltip.
                return ProviderLaunchConfiguration(command: "\(command) --dangerously-bypass-approvals-and-sandbox", badge: "yolo", usesFallback: false)
            case "claude", "gemini":
                return ProviderLaunchConfiguration(command: "\(command) --dangerously-skip-permissions", badge: "yolo", usesFallback: false)
            case "grok":
                return ProviderLaunchConfiguration(command: "\(command) --always-approve", badge: "yolo", usesFallback: false)
            case "qwen":
                return ProviderLaunchConfiguration(command: "\(command) --approval-mode=yolo", badge: "yolo", usesFallback: false)
            case "opencode":
                // OpenCode keeps explicit deny rules even in this closest
                // session-scoped equivalent.
                return ProviderLaunchConfiguration(command: "\(command) --auto", badge: "auto", usesFallback: false)
            default:
                return ProviderLaunchConfiguration(command: command, badge: "auto?", usesFallback: true)
            }
        }
    }
}

/// Provider-process permissions for new cards. Separate from PaintADE's own
/// confirmation mode, which governs desktop actions such as task dispatch.
enum AgentPermissionMode: String, CaseIterable {
    case normal
    case automatic
    case yolo

    static let defaultMode: AgentPermissionMode = .normal

    static func resolve(_ rawValue: String?) -> AgentPermissionMode {
        guard let rawValue, let mode = AgentPermissionMode(rawValue: rawValue) else { return defaultMode }
        return mode
    }

    var menuTitle: String {
        switch self {
        case .normal: return "Normal — the CLI asks when needed"
        case .automatic: return "Auto — when supported by the provider"
        case .yolo: return "YOLO — skip provider confirmations"
        }
    }
}

struct ProviderLaunchConfiguration: Equatable {
    let command: String?
    let badge: String?
    let usesFallback: Bool
}

/// Documented, verified capabilities per provider — the single reference
/// for what a permission flag actually does. Pinned by self-test against
/// launchConfiguration so the table and the launched command never drift.
struct ProviderCapabilities: Equatable {
    let autoFlag: String?     // verified auto-approve flag (nil: none verified)
    let yoloFlag: String?     // flag used in provider-YOLO mode
    let notes: String         // documented limitation, shown to the user

    static func capabilities(for providerID: String) -> ProviderCapabilities {
        switch providerID {
        case "codex":
            return ProviderCapabilities(autoFlag: nil, yoloFlag: "--dangerously-bypass-approvals-and-sandbox", notes: "No verified auto mode. YOLO also disables the sandbox (UNSANDBOXED).")
        case "claude":
            return ProviderCapabilities(autoFlag: "--permission-mode auto", yoloFlag: "--dangerously-skip-permissions", notes: "")
        case "gemini":
            return ProviderCapabilities(autoFlag: nil, yoloFlag: "--dangerously-skip-permissions", notes: "No verified auto mode.")
        case "grok":
            return ProviderCapabilities(autoFlag: "--permission-mode auto", yoloFlag: "--always-approve", notes: "")
        case "qwen":
            return ProviderCapabilities(autoFlag: nil, yoloFlag: "--approval-mode=yolo", notes: "No verified auto mode.")
        case "opencode":
            return ProviderCapabilities(autoFlag: "--auto", yoloFlag: "--auto", notes: "YOLO uses --auto as the closest equivalent; explicit deny rules remain active.")
        default:
            return ProviderCapabilities(autoFlag: nil, yoloFlag: nil, notes: "Plain shell without a provider CLI — no permission flags.")
        }
    }
}

extension Provider {
    /// Plain shell windows are first-class but deliberately NOT in `providers`
    /// — that array feeds the parser's word matching, the Whisper conditioning
    /// prompt and SFSpeechRecognizer context, none of which should learn
    /// "Terminal" as an invocable name ("mach das im Terminal" must not open
    /// a window). Launchability/restore come from resolve(id:).
    static let plainTerminal = Provider(
        id: "terminal",
        label: "Terminal",
        command: nil,
        accent: .slate,
        symbol: "apple.terminal"
    )

    static func resolve(id: String) -> Provider? {
        providers.first { $0.id == id } ?? (id == plainTerminal.id ? plainTerminal : nil)
    }
}

let providers: [Provider] = [
    Provider(id: "codex",    label: "Codex",    command: "codex",    accent: .mint,   symbol: "chevron.left.forwardslash.chevron.right"),
    Provider(id: "claude",   label: "Claude",   command: "claude",   accent: .blue,   symbol: "sparkles"),
    Provider(id: "gemini",   label: "Gemini",   command: "agy",      accent: .amber,  symbol: "diamond.fill"),
    Provider(id: "grok",     label: "Grok",     command: "grok",     accent: .red,    symbol: "bolt.fill"),
    Provider(id: "qwen",     label: "Qwen",     command: "qwen",     accent: .purple, symbol: "brain"),
    Provider(id: "opencode", label: "OpenCode", command: "opencode", accent: .cyan,   symbol: "terminal.fill"),
]

/// Short, voice-friendly PaintADE callsigns. These are display names only;
/// agent identity and MCP routing continue to use the stable UUID. The pool
/// mixes PaintADE-flavoured callsigns with familiar, current English names so
/// spoken targets stay easy to distinguish.
let namePool = [
    "Piko", "Keno", "Tavi", "Rumi", "Zeno", "Nemi", "Lumo", "Bimo",
    "Arlo", "Nova", "Cleo", "Otis", "Piper", "Atlas", "Rowan", "Vega",
    "Pixel", "Sable", "Echo", "Hazel", "Jasper", "Willow", "Clover", "Indigo",
]

/// Names from older PaintADE sessions remain parseable as a migration
/// courtesy, but are never selected for new agents or shown in the voice
/// glossary. Persisted windows keep their original display name until the
/// user explicitly renames them.
let legacyNamePool = ["Chase", "Marshall", "Skye", "Rocky", "Zuma", "Rubble", "Everest", "Tracker"]

let recognizedNamePool = namePool + legacyNamePool
