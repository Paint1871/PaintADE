import AppKit

// MARK: - Theme

enum Theme {
    static let bg      = NSColor(srgbRed: 0.039, green: 0.047, blue: 0.059, alpha: 1) // #0a0c0f
    static let card    = NSColor(srgbRed: 0.067, green: 0.075, blue: 0.094, alpha: 1) // #111318
    static let well    = NSColor(srgbRed: 0.031, green: 0.039, blue: 0.051, alpha: 1) // #080a0d
    static let text    = NSColor(srgbRed: 0.875, green: 0.890, blue: 0.914, alpha: 1) // #dfe3e9
    static let textDim = NSColor(srgbRed: 0.541, green: 0.576, blue: 0.639, alpha: 1) // #8a93a3
    static let cursor  = NSColor(srgbRed: 0.435, green: 0.702, blue: 0.780, alpha: 1) // #6fb3c7
    static let border  = NSColor(white: 1, alpha: 0.08)

    static func mono(_ size: CGFloat) -> NSFont {
        NSFont(name: "Menlo", size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

// MARK: - Accent

enum Accent {
    case mint, blue, amber, red, cyan, purple

    var color: NSColor {
        switch self {
        case .mint:   return NSColor(srgbRed: 0.475, green: 0.690, blue: 0.549, alpha: 1) // #79b08c
        case .blue:   return NSColor(srgbRed: 0.435, green: 0.624, blue: 0.780, alpha: 1) // #6f9fc7
        case .amber:  return NSColor(srgbRed: 0.788, green: 0.639, blue: 0.361, alpha: 1) // #c9a35c
        case .red:    return NSColor(srgbRed: 0.702, green: 0.384, blue: 0.384, alpha: 1) // #b36262
        case .cyan:   return NSColor(srgbRed: 0.435, green: 0.702, blue: 0.780, alpha: 1) // #6fb3c7
        case .purple: return NSColor(srgbRed: 0.659, green: 0.510, blue: 0.780, alpha: 1) // #a882c7
        }
    }
}

// MARK: - Provider

struct Provider {
    let id: String
    let label: String
    let command: String
    let accent: Accent
    let symbol: String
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
