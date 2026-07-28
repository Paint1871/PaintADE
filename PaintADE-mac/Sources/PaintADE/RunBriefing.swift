import Foundation

/// A run start is a compact hand-off, not a second system prompt. The MCP
/// tool schemas carry the operational contract; this message only conveys
/// the user goal and the live team snapshot.
enum RunBriefing {
    static func prompt(run: Run, agents: [AgentRecord], readiness: [String: ProviderReadinessDetail] = [:]) -> String {
        let team = agents.filter { !$0.isPlainShell && $0.id != run.orchestratorAgentID }
            .map { "\($0.name) (\($0.providerID), \(readiness[$0.id]?.label ?? $0.state.title), \($0.id))" }
            .joined(separator: "; ")
        return [
            "PaintADE-Run \(run.displayLabel) (ID \(run.id)): \(run.goal)",
            "Nutze die eingeblendeten PaintADE-Tools zum Starten und Delegieren. Jeder Teilauftrag braucht ein erwartetes Ergebnis. Verarbeite ausschließlich echte Tool-Reports; bei Blockade hole eine Entscheidung ein.",
            team.isEmpty ? "Keine Worker offen." : "Offene Worker: \(team)",
        ].joined(separator: "\n")
    }

    static func recoveryNotice(run: Run, relaunched: Bool, interruptedTaskIDs: [String]) -> String {
        var lines = [relaunched
            ? "Run \(run.displayLabel) nach App-Neustart fortgesetzt."
            : "Run \(run.displayLabel) fortgesetzt."]
        if relaunched, !interruptedTaskIDs.isEmpty {
            lines.append("Unterbrochene Aufgaben: \(interruptedTaskIDs.joined(separator: ", ")). Entscheide anhand ihres Status über eine erneute Delegation.")
        }
        lines.append("Lies den aktuellen Stand über die PaintADE-Tools.")
        return lines.joined(separator: "\n")
    }
}
