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
            "2. Starte Worker mit `paintade agent <provider> <name> \"<aufgabe>\" --expect \"<erwartetes Ergebnis>\"` — die Antwort liefert dir Agent-ID und Task-ID (löst eine Aufgabe eine Sicherheitsabfrage aus, entsteht sie erst bei Bestätigung; eine Antwort ohne Task-ID bedeutet: nicht gesendet). Delegiere an bestehende Agenten mit `paintade task <agent-id> \"<aufgabe>\" --expect \"<erwartetes Ergebnis>\"`.",
            "3. Adressiere Agenten und Aufgaben über ihre exakten IDs (eindeutige Präfixe ab 8 Zeichen genügen), nie über ungefähr geratene Namen.",
            "4. Prüfe den Fortschritt mit `paintade tasks` und `paintade status <id>`. Ein Worker kann `ack` (empfangen), `done`/`failed` (Bericht) oder `blocked` (blockiert) melden; mit `paintade retry <id>` sendest du eine blockierte/fehlgeschlagene Aufgabe erneut, `paintade cancel <id>` bricht ab.",
            "5. Berichte von Workern haben das Format done | blocked | failed mit Ergebnis und nächstem Schritt. Ohne echten Report gilt eine Aufgabe als offen oder blockiert — erfinde niemals Ergebnisse oder behaupte Erfolg, den kein Report belegt.",
            "6. Führe die geprüften Ergebnisse zusammen und antworte dem Nutzer. Research im Browser bekommst du nur, wenn der Nutzer Inhalte ausdrücklich freigibt — lese niemals selbst Webseiten oder Terminals anderer Karten aus.",
            "",
            "Verfügbare Befehle: `paintade agent`, `paintade task`, `paintade agents`, `paintade tasks`, `paintade status <id>`, `paintade ack <id>`, `paintade report <id> done|failed \"<ergebnis>\" [--next \"<nächster Schritt>\"]`, `paintade block <id> \"<grund>\" [--next \"<nächster Schritt>\"]`, `paintade retry <id>`, `paintade cancel <id>`, `paintade browser \"https://…\"`, `paintade focus <id|name>`. Bei agent/task übergibt `--expect \"<text>\"` das erwartete Ergebnis.",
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
        lines.append("Protokoll: Bestätige den Eingang sofort mit `paintade ack \(task.id)`. Melde das Ergebnis mit `paintade report \(task.id) done \"<ergebnis>\"` (bei Erfolg, mit echtem Ergebnis) oder `paintade report \(task.id) failed \"<grund>\"`. Wenn du nicht weiterkommst: `paintade block \(task.id) \"<was fehlt>\"`. Optional übergibt `--next \"<nächster Schritt>\"` dem Orchestrator eine Empfehlung. Erfinde kein Ergebnis — ohne Meldung bleibt die Aufgabe offen.")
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
