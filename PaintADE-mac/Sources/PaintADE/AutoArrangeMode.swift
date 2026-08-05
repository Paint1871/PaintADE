import Foundation

/// Persistent policy for placing PaintADE canvas cards. The manual command
/// remains available in every mode; this policy only decides what lifecycle
/// events do.
enum AutoArrangeMode: String, CaseIterable, Equatable {
    /// Keep the workspace user-directed. New cards use a gentle cascade near
    /// the visible center but never derive a layout slot.
    case manual
    /// Give only a newly opened agent or browser the next deterministic layout
    /// slot; existing cards retain their position and size.
    case newCards
    /// Reflow all agent and browser cards on open, close and restore. Useful
    /// for a dashboard-like workspace, but deliberately opt-in because it
    /// changes the team view.
    case automatic

    static let defaultMode: AutoArrangeMode = .manual

    static func resolve(_ raw: String?) -> AutoArrangeMode {
        guard let raw, let mode = AutoArrangeMode(rawValue: raw) else { return defaultMode }
        return mode
    }

    var title: String {
        switch self {
        case .manual: "Manuell"
        case .newCards: "Nur neue Karten"
        case .automatic: "Automatisch"
        }
    }

    var menuTitle: String {
        switch self {
        case .manual: "Manuell — Kartenpositionen bewahren"
        case .newCards: "Bei neuen Karten — freie Layout-Position nutzen"
        case .automatic: "Automatisch — beim Öffnen und Schließen anordnen"
        }
    }
}
