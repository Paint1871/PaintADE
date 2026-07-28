import Foundation
import SwiftTerm

/// The visible contract given to a card elected as the team's coordinator.
/// It is a normal first prompt, never a hidden provider system instruction.
///
/// The prompt is built at send time: a fixed contract plus the LIVE team
/// (names + stable ids), so the orchestrator can address workers exactly
/// instead of guessing names.
enum OrchestratorBriefing {
    /// Builds the contract for the current team state. `agents` excludes the
    /// orchestrator itself.
    static func prompt(agents: [AgentRecord], orchestratorName: String) -> String {
        var lines: [String] = [
            "Du koordinierst diese PaintADE-Mission (\(orchestratorName)). Die PaintADE-Tools sind deine Schnittstelle: delegiere ausschließlich darüber, warte auf echte Tool-Ergebnisse und fasse nur gemeldete Ergebnisse zusammen.",
        ]
        if agents.isEmpty {
            lines.append("Es gibt noch keine Worker. Starte sie bei Bedarf mit dem Tool für neue Worker.")
        } else {
            lines.append("Offenes Team:")
            for agent in agents where !agent.isOrchestrator {
                let state = agent.state == .ready ? "bereit" : agent.state.title.lowercased()
                lines.append("- \(agent.name) · \(agent.providerID) · \(state) · ID \(agent.id)")
            }
            lines.append("Nutze die zurückgegebenen IDs aus Tool-Ergebnissen, nicht geratenen Text.")
        }
        return lines.joined(separator: "\n")
    }
}

/// The short briefing block automatically prepended to agent-to-agent task
/// delivery. A worker spawned or tasked by another agent sees: the task id,
/// its parent, the expected output, and the exact report path. Human-given
/// tasks (voice/typed/URL) stay untouched — no protocol noise in prose.
enum WorkerBriefing {
    /// The briefing block typed with a delivery. Human tasks OUTSIDE a run
    /// (sourceAgentID nil, runLabel nil) stay EXACTLY the bare text — pinned
    /// by self-test. Run tasks carry the run line even when user-started, so
    /// the worker knows which run/task to report against.
    static func terminalPayload(for task: TaskActivity, runLabel: String? = nil) -> String {
        guard task.sourceAgentID != nil || runLabel != nil else { return task.text }
        var lines: [String] = [
            "[PaintADE-Aufgabe · Task-ID \(task.id)]",
        ]
        if let runLabel {
            lines.append("Run: \(runLabel) — Reports zählen für diesen Run; `paintade run events` zeigt dir der Orchestrator.")
        }
        if let source = task.sourceName {
            lines.append("Von: \(source)")
        }
        if let expected = task.expectedOutput, !expected.isEmpty {
            lines.append("Erwartetes Ergebnis: \(expected)")
        }
        lines.append("Aufgabe:")
        lines.append(task.text)
        lines.append("")
        lines.append("Bestätige den Eingang sofort: nutze in PaintADE-MCP `paintade_ack_task` mit Task-ID \(task.id) (oder nur falls MCP nicht verfügbar ist: `paintade ack \(task.id)`). Melde danach das echte Ergebnis über das PaintADE-Report-Tool mit dieser Task-ID. Bei einer Blockade nutze das Blockade-Tool. Erfinde kein Ergebnis.")
        if task.retryCount > 0 {
            lines.append("Hinweis: Dies ist Retry \(task.retryCount) — ein früherer Versuch ist blockiert oder fehlgeschlagen.")
        }
        return lines.joined(separator: "\n")
    }
}

/// Makes the bundled `paintade` client available to every PTY shell and every
/// provider process launched from it. The source-tree fallback also keeps
/// `swift run` useful for development without touching the user's PATH.
enum PaintADETooling {
    static var helperDirectory: URL? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("paintade"),
           FileManager.default.isExecutableFile(atPath: bundled.path),
           // Case-insensitive volumes resolve "paintade" to the PaintADE app
           // binary itself when running unbundled — that is not the client.
           bundled.path.caseInsensitiveCompare(Bundle.main.executableURL?.path ?? "") != .orderedSame {
            return bundled.deletingLastPathComponent()
        }
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let developmentTool = sourceRoot.appendingPathComponent("Tools/paintade")
        return FileManager.default.isExecutableFile(atPath: developmentTool.path)
            ? developmentTool.deletingLastPathComponent()
            : nil
    }

    /// Builds the PTY environment. IDENTITY IS TIERED:
    /// - Provider cards (`agentToken` non-nil) carry their per-card AGENT
    ///   capability under `PAINTADE_AGENT_TOKEN` AND `PAINTADE_TOKEN` (the
    ///   classic name, now deliberately decoupled in VALUE from the user
    ///   token in session.json — an old CLI inside a card presents the agent
    ///   token and gets scoped rights, never user rights). `PAINTADE_AGENT_ID`
    ///   and `PAINTADE_AGENT_NAME` are DISPLAY-ONLY labels; the server never
    ///   reads them for authorization.
    /// - Plain terminal cards and everything else get NO identity vars — the
    ///   CLI authenticates through session.json as the real user.
    /// The per-launch USER capability is never injected anywhere.
    static func terminalEnvironment(agentName: String? = nil, agentID: String? = nil, agentToken: String? = nil) -> [String] {
        var values: [String: String] = [:]
        for entry in Terminal.getEnvironmentVariables(termName: "xterm-256color") {
            let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
        let inheritedPath = ProcessInfo.processInfo.environment["PATH"]
            ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        values["PATH"] = helperDirectory.map { $0.path + ":" + inheritedPath } ?? inheritedPath
        values["PAINTADE_DESKTOP_PROTOCOL"] = "1"
        if let agentToken, !agentToken.isEmpty {
            values["PAINTADE_TOKEN"] = agentToken
            values["PAINTADE_AGENT_TOKEN"] = agentToken
            // This is a liveness handle, not a capability. The MCP facade
            // compares it to the live PaintADE process so an orphaned
            // provider fails before publishing a bridge request, even when
            // session.json was deliberately withheld in degraded mode.
            if let liveness = BridgeSession.processLiveness {
                values["PAINTADE_SESSION_PID"] = "\(liveness.pid)"
                values["PAINTADE_SESSION_START"] = liveness.start
            }
            if let agentName, !agentName.isEmpty {
                values["PAINTADE_AGENT_NAME"] = agentName
            }
            if let agentID, !agentID.isEmpty {
                values["PAINTADE_AGENT_ID"] = agentID
            }
        }
        return values.map { "\($0.key)=\($0.value)" }
    }
}
