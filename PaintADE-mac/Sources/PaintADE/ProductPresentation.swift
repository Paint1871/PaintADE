import AppKit

/// The small set of human-facing states PaintADE uses everywhere. Bridge,
/// PTY and provider details remain diagnostic facts; this is the product
/// language a person sees while following work on the canvas.
enum AgentPresentationState: Equatable {
    case starting
    case delivering
    case working
    case waiting
    case ready
    case resultReady
    case needsAttention
    case unavailable

    var title: String {
        switch self {
        case .starting: return "STARTET"
        case .delivering: return "ZUSTELLUNG"
        case .working: return "ARBEITET"
        case .waiting: return "WARTET"
        case .ready: return "BEREIT"
        case .resultReady: return "ERGEBNIS BEREIT"
        case .needsAttention: return "BRAUCHT HILFE"
        case .unavailable: return "CLI FEHLT"
        }
    }

    var accessibilityTitle: String { title.lowercased() }

    var color: NSColor {
        switch self {
        case .starting, .ready: return Theme.textDim
        case .delivering: return Accent.cyan.color
        case .working: return Accent.cyan.color
        case .waiting: return Accent.purple.color
        case .resultReady: return Accent.mint.color
        case .needsAttention: return Accent.amber.color
        case .unavailable: return Accent.red.color
        }
    }

    /// Deterministic priority: a delivery problem is never hidden behind
    /// a lively terminal; a real result is visible until new work arrives.
    static func resolve(
        launch: AgentLaunchState,
        latestTask: TaskActivityState?,
        terminal: AgentActivity,
        requiresUserDecision: Bool = false
    ) -> AgentPresentationState {
        switch launch {
        case .failed: return .unavailable
        case .created: return .starting
        case .ready: break
        }
        if requiresUserDecision { return .needsAttention }
        switch latestTask {
        case .blocked, .failed, .interrupted:
            return .needsAttention
        case .assigned:
            return .delivering
        case .acknowledged:
            return terminal == .waiting ? .waiting : .working
        case .done:
            return .resultReady
        case .cancelled, .none:
            break
        }
        switch terminal {
        case .busy: return .working
        case .waiting: return .waiting
        case .idle: return .ready
        }
    }
}

/// The one-line summary above the command bar. It deliberately answers just
/// three questions: what is happening, who owns it, and whether the user is
/// needed. The detailed graph stays behind the Run overview instead of
/// competing with the canvas.
struct MissionPresentation: Equatable {
    let goal: String
    let detail: String
    let status: String
    let color: NSColor

    static func resolve(
        status: RunStatus,
        goal: String,
        lead: String,
        activeTasks: Int,
        attentionTasks: Int
    ) -> MissionPresentation {
        let cleanGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = cleanGoal.isEmpty ? "Unbenannte Mission" : cleanGoal

        switch status {
        case .planning:
            return MissionPresentation(goal: title, detail: "\(lead) plant den Ablauf", status: "PLANT", color: Theme.textDim)
        case .running:
            if attentionTasks > 0 {
                return MissionPresentation(goal: title, detail: "\(lead) braucht eine Entscheidung", status: "BRAUCHT HILFE", color: Accent.amber.color)
            }
            let work = activeTasks == 1 ? "1 Agent aktiv" : "\(activeTasks) Agenten aktiv"
            return MissionPresentation(goal: title, detail: "\(lead) führt · \(work)", status: "LÄUFT", color: Accent.cyan.color)
        case .waiting:
            return MissionPresentation(goal: title, detail: "\(lead) wartet auf deine Entscheidung", status: "FREIGABE NÖTIG", color: Accent.amber.color)
        case .blocked:
            return MissionPresentation(goal: title, detail: "\(lead) kann nicht weiterarbeiten", status: "BRAUCHT HILFE", color: Accent.amber.color)
        case .paused:
            return MissionPresentation(goal: title, detail: "\(lead) ist pausiert", status: "PAUSIERT", color: Theme.textDim)
        case .suspended:
            return MissionPresentation(goal: title, detail: "\(lead) kann fortgesetzt werden", status: "FORTSETZEN", color: Accent.purple.color)
        case .completed:
            return MissionPresentation(goal: title, detail: "\(lead) hat das Ergebnis bereit", status: "FERTIG", color: Accent.mint.color)
        case .failed:
            return MissionPresentation(goal: title, detail: "\(lead) ist fehlgeschlagen", status: "FEHLER", color: Accent.red.color)
        case .cancelled:
            return MissionPresentation(goal: title, detail: "\(lead) wurde abgebrochen", status: "ABGEBROCHEN", color: Theme.textDim)
        }
    }
}
