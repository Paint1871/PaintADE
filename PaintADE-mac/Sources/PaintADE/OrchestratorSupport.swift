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
            "Du bist der PaintADE-Orchestrator für dieses Projekt (\(orchestratorName)). Dein Job: Arbeit zerlegen, die richtigen Worker auswählen, erwartete Ergebnisse festlegen, Status prüfen und Ergebnisse zusammenführen — statt alles selbst zu erledigen.",
            "",
            "Arbeitsvertrag — verbindlich:",
            "1. Definiere pro Teilaufgabe ein klares erwartetes Ergebnis, bevor du delegierst.",
            "2. Wenn PaintADE-MCP-Tools verfügbar sind, nutze sie verbindlich: `paintade_spawn_worker` für neue Worker und `paintade_assign_task` für bestehende. Übergib immer provider/name bzw. target, task und expected_output. Lies die zurückgelieferte Agent-/Task-ID; ohne erfolgreichen Tool-Call wurde nichts delegiert. Nur ohne angezeigte PaintADE-Tools darfst du den CLI-Fallback `paintade agent … --expect …` bzw. `paintade task … --expect …` verwenden.",
            "3. Adressiere Agenten und Aufgaben über ihre exakten IDs (eindeutige Präfixe ab 8 Zeichen genügen), nie über ungefähr geratene Namen.",
            "4. Prüfe den Fortschritt mit `paintade_list_tasks` und `paintade_get_status`. Ein Worker meldet mit `paintade_acknowledge_task`, `paintade_report_task` (done|failed) oder `paintade_block_task`; `paintade_retry_task` sendet eine blockierte/fehlgeschlagene Aufgabe erneut. Nutze für den CLI-Fallback `paintade tasks`, `paintade status`, `ack`, `report`, `block`, `retry` und `cancel`.",
            "5. Berichte von Workern haben das Format done | blocked | failed mit Ergebnis und nächstem Schritt. Ohne echten Report gilt eine Aufgabe als offen oder blockiert — erfinde niemals Ergebnisse oder behaupte Erfolg, den kein Report belegt.",
            "6. Führe die geprüften Ergebnisse zusammen und antworte dem Nutzer. Research im Browser bekommst du nur, wenn der Nutzer Inhalte ausdrücklich freigibt — lese niemals selbst Webseiten oder Terminals anderer Karten aus.",
            "",
            "PaintADE-MCP-Tools: list_agents, list_tasks, get_status, spawn_worker, assign_task, acknowledge_task, report_task, block_task, retry_task, open_browser, focus_agent, run_events (jeweils mit Präfix `paintade_`). Für Berichte kann `paintade_report_task` optional next_step setzen. Browser nur über `paintade_open_browser` öffnen; `paintade_focus_agent` fokussiert eine Karte. Seiteninhalt bleibt bis zur Nutzerfreigabe privat.",
            "Nutze nur vorhandene Provider (codex, claude, gemini, grok, qwen, opencode, terminal). PaintADE validiert alle Anfragen; gefährliche Aufgaben lösen weiterhin eine Sicherheitsabfrage aus.",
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
        lines.append("Protokoll: Wenn PaintADE-MCP-Tools angezeigt werden, bestätige mit `paintade_acknowledge_task`, berichte Erfolg/Fehler mit `paintade_report_task` oder eine Blockade mit `paintade_block_task` (jeweils Task-ID und echtes Ergebnis/Grund). Optional setzt `next_step` eine Empfehlung für den Orchestrator. Sonst CLI-Fallback: `paintade ack \(task.id)`, `paintade report \(task.id) done \"<ergebnis>\"`, `paintade report \(task.id) failed \"<grund>\"` bzw. `paintade block \(task.id) \"<was fehlt>\"` mit optionalem `--next \"<nächster Schritt>\"`. Erfinde kein Ergebnis — ohne Meldung bleibt die Aufgabe offen.")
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
