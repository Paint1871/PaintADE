import AppKit

// MARK: - Theme

enum Theme {
    static let bg      = NSColor(srgbRed: 0.039, green: 0.047, blue: 0.059, alpha: 1) // #0a0c0f
    static let card    = NSColor(srgbRed: 0.067, green: 0.075, blue: 0.094, alpha: 1) // #111318
    static let well    = NSColor(srgbRed: 0.031, green: 0.039, blue: 0.051, alpha: 1) // #080a0d
    static let terminalInk = NSColor(srgbRed: 0.035, green: 0.078, blue: 0.114, alpha: 1) // #09141d
    static let text    = NSColor(srgbRed: 0.875, green: 0.890, blue: 0.914, alpha: 1) // #dfe3e9
    static let textDim = NSColor(srgbRed: 0.541, green: 0.576, blue: 0.639, alpha: 1) // #8a93a3
    static let cursor  = NSColor(srgbRed: 0.435, green: 0.702, blue: 0.780, alpha: 1) // #6fb3c7
    static let border  = NSColor(white: 1, alpha: 0.08)
    static let divider = NSColor(white: 1, alpha: 0.07)
    static let hover = NSColor.white.withAlphaComponent(0.06)
    static let selected = NSColor.white.withAlphaComponent(0.09)
    static let insetFill = NSColor.black.withAlphaComponent(0.20)
    static let controlFocus = NSColor(srgbRed: 0.68, green: 0.80, blue: 0.90, alpha: 1)
    static let floatingGlow = NSColor(srgbRed: 0.48, green: 0.67, blue: 0.80, alpha: 1)

    // MARK: Design system tokens

    /// PaintADE uses a deliberately small 4pt grid. Controls may use half
    /// steps only when pixel-alignment needs it (hairlines, dots, cursors).
    enum Space {
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 8
        static let sm: CGFloat = 12
        static let md: CGFloat = 16
        static let lg: CGFloat = 24
    }

    enum Radius {
        static let control: CGFloat = 8
        static let dock: CGFloat = 12
        static let panel: CGFloat = 14
        static let card: CGFloat = 18
    }

    enum Typography {
        case agentName, role, status, body, meta, section, terminal

        var font: NSFont {
            switch self {
            case .agentName: return NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
            case .role: return mono(10)
            case .status: return NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
            case .body: return mono(11)
            case .meta: return mono(9)
            case .section: return NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
            case .terminal: return mono(13)
            }
        }
    }

    enum GlassStyle {
        case card, dock, panel, inset

        var radius: CGFloat {
            switch self {
            case .card: return Radius.card
            case .dock: return Radius.dock
            case .panel: return Radius.panel
            case .inset: return Radius.control
            }
        }

        var tintAlpha: CGFloat {
            switch self {
            case .card: return glassAlphaCard
            case .dock: return glassAlphaBar
            case .panel: return glassAlphaPopup
            case .inset: return 0.16
            }
        }
    }

    enum Motion {
        case appear, focus, stateChange, attention

        var duration: TimeInterval {
            switch self {
            case .appear: return 0.16
            case .focus: return 0.12
            case .stateChange: return 0.18
            case .attention: return 0.24
            }
        }
    }

    // MARK: Liquid glass treatment (Tahoe-style)
    static let rimBody = NSColor(white: 1, alpha: 0.12)   // inner 1px rim, sides/bottom
    static let rimTop  = NSColor(white: 1, alpha: 0.34)   // inner top specular band
    static let glassAlphaCard = 0.055                     // agent window scrim
    static let glassAlphaBar = 0.075                      // command bar (text field over wallpaper)
    static let glassAlphaPopup = 0.28                     // compact command palette over terminal text
    static let gripStroke = NSColor(white: 1, alpha: 0.75)
    static let gripShadow = NSColor(white: 0, alpha: 0.40)

    static func mono(_ size: CGFloat) -> NSFont {
        NSFont(name: "Menlo", size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    static func font(_ role: Typography) -> NSFont { role.font }

    /// A dark Liquid Glass surface.
    ///
    /// On macOS 26+ this is a real `NSGlassEffectView` (Tahoe liquid glass).
    /// Below that — or with Reduce Transparency enabled — it is a
    /// `.hudWindow`/`.behindWindow` material with an anthracite tint (which
    /// itself renders as glass on 26). Both paths add the signature inner rim
    /// (white 0.30 top → 0.10 body) and a 1px outer hairline.
    ///
    /// Add further subviews directly on the returned container — on macOS 26
    /// they are routed into the glass' content view, so the glass encloses
    /// them. The glass/rim auto-resize with the container, so this works for
    /// both constraint- and frame-laid-out parents.
    static func makeGlass(cornerRadius: CGFloat, tintAlpha: CGFloat = 0.32, clipsToBounds: Bool = true) -> NSView {
        GlassSurface(cornerRadius: cornerRadius, tintAlpha: tintAlpha, clipsToBounds: clipsToBounds)
    }

    static func makeGlass(_ style: GlassStyle, clipsToBounds: Bool = true) -> NSView {
        makeGlass(cornerRadius: style.radius, tintAlpha: style.tintAlpha, clipsToBounds: clipsToBounds)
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

    static func animate(_ motion: Motion, changes: @escaping () -> Void, completion: (() -> Void)? = nil) {
        animate(duration: motion.duration, timingFunction: CAMediaTimingFunction(name: .easeOut), changes: changes, completion: completion)
    }
}

// MARK: - Glass surface

final class GlassSurface: NSView {
    private var glassEffectView: NSView?
    private var contentBox: NSView?

    init(cornerRadius: CGFloat, tintAlpha: CGFloat, clipsToBounds: Bool = true) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        // Blur/tint sublayers clip independently. Keeping the host layer
        // unclipped lets elevated cards cast a quiet cool glow past the rim.
        layer?.masksToBounds = false
        if clipsToBounds, cornerRadius >= Theme.Radius.card {
            layer?.shadowColor = Theme.floatingGlow.cgColor
            layer?.shadowOpacity = 0.22
            layer?.shadowRadius = 18
            layer?.shadowOffset = CGSize(width: 0, height: -2)
        }

        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        if #available(macOS 26.0, *), !reduceTransparency {
            // True liquid glass: the effect view encloses the content.
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.tintColor = Theme.card.withAlphaComponent(tintAlpha)
            glass.translatesAutoresizingMaskIntoConstraints = false
            let box = NSView()
            glass.contentView = box
            super.addSubview(glass)
            NSLayoutConstraint.activate([
                glass.leadingAnchor.constraint(equalTo: leadingAnchor),
                glass.trailingAnchor.constraint(equalTo: trailingAnchor),
                glass.topAnchor.constraint(equalTo: topAnchor),
                glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            glassEffectView = glass
            contentBox = box
        } else if reduceTransparency {
            // Fully opaque anthracite instead of blur.
            layer?.backgroundColor = Theme.bg.cgColor
        } else {
            let blur = NSVisualEffectView(frame: bounds)
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.autoresizingMask = [.width, .height]
            blur.wantsLayer = true
            blur.layer?.cornerRadius = cornerRadius
            blur.layer?.masksToBounds = true
            super.addSubview(blur)

            let tint = NSView(frame: bounds)
            tint.wantsLayer = true
            tint.layer?.backgroundColor = Theme.card.withAlphaComponent(tintAlpha).cgColor
            tint.layer?.cornerRadius = cornerRadius
            tint.autoresizingMask = [.width, .height]
            super.addSubview(tint)
        }

        layer?.borderColor = (reduceTransparency
            ? NSColor.white.withAlphaComponent(0.15)
            : Theme.border).cgColor
        layer?.borderWidth = 1

        // Inner specular rim, above the glass/tint, below caller subviews.
        let rim = RimView()
        rim.rimCornerRadius = cornerRadius
        rim.autoresizingMask = [.width, .height]
        super.addSubview(rim)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Preserve the legacy contract: callers add subviews directly to the
    /// container. On macOS 26 they land inside the glass' content view.
    override func addSubview(_ view: NSView) {
        if let contentBox {
            contentBox.addSubview(view)
        } else {
            super.addSubview(view)
        }
    }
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
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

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

    /// Exact, session-only CLI invocation. Permission flags are never written
    /// to a provider configuration file, so closing the card ends this
    /// policy. The separate local PaintADE MCP registration is capability-
    /// guarded and does not change a provider's approval policy.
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
                return ProviderLaunchConfiguration(command: "\(command) --permission-mode auto", badge: "AUTO", usesFallback: false)
            case "grok":
                return ProviderLaunchConfiguration(command: "\(command) --permission-mode auto", badge: "AUTO", usesFallback: false)
            case "opencode":
                return ProviderLaunchConfiguration(command: "\(command) --auto", badge: "AUTO", usesFallback: false)
            default:
                // Keep providers with no verified interactive auto mode safe;
                // never guess an undocumented permission flag.
                return ProviderLaunchConfiguration(command: command, badge: "AUTO N/V", usesFallback: true)
            }
        case .yolo:
            switch id {
            case "codex":
                // This bypasses both approvals and Codex's sandbox.
                return ProviderLaunchConfiguration(command: "\(command) --dangerously-bypass-approvals-and-sandbox", badge: "YOLO · UNSANDBOXED", usesFallback: false)
            case "claude", "gemini":
                return ProviderLaunchConfiguration(command: "\(command) --dangerously-skip-permissions", badge: "YOLO", usesFallback: false)
            case "grok":
                return ProviderLaunchConfiguration(command: "\(command) --always-approve", badge: "YOLO", usesFallback: false)
            case "qwen":
                return ProviderLaunchConfiguration(command: "\(command) --approval-mode=yolo", badge: "YOLO", usesFallback: false)
            case "opencode":
                // OpenCode keeps explicit deny rules even in this closest
                // session-scoped equivalent.
                return ProviderLaunchConfiguration(command: "\(command) --auto", badge: "AUTO", usesFallback: false)
            default:
                return ProviderLaunchConfiguration(command: command, badge: "AUTO N/V", usesFallback: true)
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
        case .normal: return "Normal — CLI fragt selbst nach"
        case .automatic: return "Auto — soweit der Anbieter es unterstützt"
        case .yolo: return "YOLO — Anbieter-Bestätigungen überspringen"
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
            return ProviderCapabilities(autoFlag: nil, yoloFlag: "--dangerously-bypass-approvals-and-sandbox", notes: "Kein verifizierter Auto-Modus. YOLO deaktiviert zusätzlich die Sandbox (UNSANDBOXED).")
        case "claude":
            return ProviderCapabilities(autoFlag: "--permission-mode auto", yoloFlag: "--dangerously-skip-permissions", notes: "")
        case "gemini":
            return ProviderCapabilities(autoFlag: nil, yoloFlag: "--dangerously-skip-permissions", notes: "Kein verifizierter Auto-Modus.")
        case "grok":
            return ProviderCapabilities(autoFlag: "--permission-mode auto", yoloFlag: "--always-approve", notes: "")
        case "qwen":
            return ProviderCapabilities(autoFlag: nil, yoloFlag: "--approval-mode=yolo", notes: "Kein verifizierter Auto-Modus.")
        case "opencode":
            return ProviderCapabilities(autoFlag: "--auto", yoloFlag: "--auto", notes: "YOLO nutzt --auto als nächstliegende Entsprechung; explizite Deny-Regeln bleiben aktiv.")
        default:
            return ProviderCapabilities(autoFlag: nil, yoloFlag: nil, notes: "Plain shell ohne Provider-CLI — keine Berechtigungsflags.")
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

let namePool = ["Chase", "Marshall", "Skye", "Rocky", "Zuma", "Rubble", "Everest", "Tracker"]
