import Foundation
import SwiftTerm

/// The visible contract given to a card elected as the team's coordinator.
/// It is a normal first prompt, never a hidden provider system instruction.
enum OrchestratorBriefing {
    static let prompt = """
    Du bist der PaintADE-Orchestrator für dieses Projekt. Koordiniere bei Bedarf Spezialisten, statt alle Arbeit selbst zu erledigen. In deiner Shell steht der lokale Befehl `paintade` bereit:
    - `paintade agent <provider> <name> \"<aufgabe>\"` startet einen Spezialisten und übergibt die erste Aufgabe.
    - `paintade task <name> \"<aufgabe>\"` delegiert an einen offenen Agenten.
    - `paintade browser \"https://…\"` öffnet eine Research-Karte.
    - `paintade focus <name>` holt eine Karte nach vorne.
    Aufrufe aus deiner Karte werden in der Arbeitsübersicht dir zugeordnet; Inhalte aus Terminals oder Webseiten werden dabei nicht automatisch ausgelesen. Nutze nur vorhandene Provider (codex, claude, gemini, grok, qwen, opencode). PaintADE validiert alle Anfragen; Aufgaben folgen weiterhin dem Sicherheitsmodus. Antworte jetzt kurz mit „Orchestrator bereit“ und warte dann auf die eigentliche Aufgabe.
    """
}

/// Makes the bundled `paintade` client available to every PTY shell and every
/// provider process launched from it. The source-tree fallback also keeps
/// `swift run` useful for development without touching the user's PATH.
enum PaintADETooling {
    static var helperDirectory: URL? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("paintade"),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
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

    static func terminalEnvironment(agentName: String? = nil, agentID: String? = nil) -> [String] {
        var values: [String: String] = [:]
        for entry in Terminal.getEnvironmentVariables(termName: "xterm-256color") {
            let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
        let inheritedPath = ProcessInfo.processInfo.environment["PATH"]
            ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        values["PATH"] = helperDirectory.map { $0.path + ":" + inheritedPath } ?? inheritedPath
        values["PAINTADE_DESKTOP_PROTOCOL"] = "1"
        // Capability token for the local request/response bridge: only
        // processes inside a PTY spawned by THIS app launch carry it.
        values["PAINTADE_TOKEN"] = BridgeSession.token
        if let agentName, !agentName.isEmpty {
            values["PAINTADE_AGENT_NAME"] = agentName
        }
        if let agentID, !agentID.isEmpty {
            values["PAINTADE_AGENT_ID"] = agentID
        }
        return values.map { "\($0.key)=\($0.value)" }
    }
}
