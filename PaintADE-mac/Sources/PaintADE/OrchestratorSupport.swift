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
            "Du leitest diesen PaintADE-Run (\(orchestratorName)). Zerlege das Ziel, delegiere Arbeit und führe nur belastbare Ergebnisse zusammen.",
            "",
            "Tool-Vertrag — verbindlich:",
            "1. Delegiere ausschließlich mit `paintade_spawn_worker` oder `paintade_assign_task`. Jede Delegation braucht task und expected_output. Ohne erfolgreichen Tool-Call existiert keine Aufgabe.",
            "2. Plane mit `paintade_set_run_plan`; lies danach `paintade_run_events` und `paintade_get_status`. Tool-Antworten sind die einzige Wahrheit über Agenten, Tasks und Zustände.",
            "3. Ein Worker wird nach echter Terminalzustellung von PaintADE bestätigt. Ergebnisse zählen nur nach `paintade_report_task` mit done und echtem Ergebnis. Konkrete Hindernisse meldet der Worker mit `paintade_block_task`; failed/block sind keine Erfolge.",
            "4. Bei einer Blockade: erst `paintade_retry_task`, wenn das Problem lösbar ist; sonst `paintade_ask_decision`. Es gibt höchstens eine offene Nutzerentscheidung.",
            "5. Öffne Recherche nur mit `paintade_open_browser`. Inhalte erreichst du ausschließlich über eine Nutzerfreigabe als Artefakt; erfinde niemals Ergebnisse oder Quellen.",
            "6. Schließe erst über `paintade_complete_run`: facts, assumptions, open_points und source_ids müssen echte done-Tasks oder Research-Artefakte belegen.",
            "",
            "Tools: list_agents, list_tasks, get_status, set_run_plan, spawn_worker, assign_task, report_task, block_task, retry_task, ask_decision, open_browser, run_events, complete_run (jeweils `paintade_`). Nutze vorhandene Provider; PaintADE validiert jede Anfrage.",
        ]
        if agents.isEmpty {
            lines.append("Momentan sind keine weiteren Agenten offen — starte bei Bedarf selbst welche. Antworte jetzt kurz mit „Orchestrator bereit“ und warte dann auf die eigentliche Aufgabe.")
        } else {
            lines.append("Offenes Team:")
            for agent in agents where !agent.isOrchestrator {
                let state = agent.state == .ready ? "bereit" : agent.state.title.lowercased()
                lines.append("- \(agent.name) · \(agent.providerID) · \(state) · ID \(agent.id)")
            }
            lines.append("Antworte jetzt kurz mit „Orchestrator bereit“ und warte dann auf die eigentliche Aufgabe.")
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
        lines.append("Protokoll: Der Eingang wird von PaintADE nach echter Zustellung bestätigt. Melde ausschließlich mit `paintade_report_task` ein echtes done/failed-Ergebnis oder mit `paintade_block_task` einen konkreten Grund. Optional setzt next_step die Empfehlung für den Lead. Erfinde kein Ergebnis — ohne Tool-Report bleibt die Aufgabe offen.")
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
