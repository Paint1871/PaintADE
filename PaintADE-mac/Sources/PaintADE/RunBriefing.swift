import Foundation

/// The run briefing typed ONCE into the orchestrator's terminal at run
/// start (INVITED input through the sendInput FIFO — queued behind
/// ProviderLaunchReadiness, so it never lands in a raw shell). Separate
/// typing, not an edit of OrchestratorBriefing (whose pinned strings stay
/// byte-identical).
enum RunBriefing {
    static func prompt(run: Run, agents: [AgentRecord], readiness: [String: ProviderReadinessDetail] = [:]) -> String {
        var lines: [String] = []
        // 1 — identity + goal
        lines.append("ORCHESTRATOR-RUN \(run.displayLabel) (ID \(run.id))")
        lines.append("Ziel: \(run.goal)")
        lines.append("")
        // 2 — working contract
        lines.append("Arbeitsvertrag: Zerlege das Ziel in überprüfbare Teilaufgaben mit je einem erwarteten Ergebnis. Delegiere über exakte IDs (eindeutige Präfixe ab 8 Zeichen genügen). Integriere nur Berichte, die tatsächlich eingegangen sind — erfinde niemals Ergebnisse, und behaupte keinen Erfolg, den kein Report belegt.")
        lines.append("")
        // 3 — team
        let team = agents.filter { !$0.isPlainShell }
        if team.isEmpty {
            lines.append("Team: keine weiteren Agenten offen — starte welche mit `paintade agent <provider> <name> \"<aufgabe>\" --expect \"<ergebnis>\"`.")
        } else {
            lines.append("Team:")
            for agent in team where agent.id != run.orchestratorAgentID {
                let stateLabel = readiness[agent.id]?.label ?? agent.state.title
                lines.append("- \(agent.name) · \(agent.providerID) · \(stateLabel) · ID \(agent.id)")
            }
        }
        lines.append("")
        // 4 — limits (the LLM can read its cage, never write it)
        let limits = run.limits
        lines.append("Harte Limits (App-erzwungen): \(limits.maxWorkers) Worker · \(limits.maxParallel) parallel · \(limits.maxTasks) Aufgaben · \(limits.maxRetriesPerTask) Retries/Aufgabe · \(limits.maxTotalRetries) Retries gesamt · \(limits.maxRuntimeMinutes) min Laufzeit · Tiefe binär: nur du delegierst innerhalb dieses Runs.")
        lines.append("")
        // 5 — research boundary
        lines.append("Research-Grenze: Browser-Inhalte kommen nur über vom Nutzer freigegebene Zusammenfassungen zu dir. Zitierbare Freigabe-IDs liefert `paintade run release-list \(run.id)`.")
        lines.append("")
        // 6 — THE PULL CONTRACT
        lines.append("Deine einzige Nachrichtenquelle: `paintade run events \(run.id) --new`. Rufe es nach jeder Delegation, nach jedem Report und vor jeder Zusammenfassung auf — und wähle dann genau eine Reaktion: nächste Teilaufgabe starten · Ergebnis in die Synthese integrieren · blockierten Worker befragen (`paintade task <agent-id> \"<frage>\"`) · Retry vorschlagen (`paintade retry <task-id>`, das Budget erzwingt die App) · oder eine Nutzer-Entscheidung anfordern (`paintade run ask \"<frage>\"`, maximal eine offene).")
        lines.append("")
        // 7 — completion contract
        lines.append("Abschluss NUR über `paintade run complete \(run.id) --facts \"<fakten>\" --assumptions \"<annahmen oder 'keine'>\" --open \"<offene punkte oder 'keine'>\" --sources \"<id1,id2>\"`. Die App prüft: alle Pflichtaufgaben erledigt (G1–G3), Stornierungen nur mit Grund (G4), alle Synthese-Felder sichtbar behauptet (G5), Quellen existieren als Freigaben oder erledigte Aufgaben dieses Runs (G6), keine offenen Entscheidungen (G7), innerhalb der Limits (G8). `completed` ist ein App-Zustand, den die App dir nur nach dieser Prüfung gibt — dein Text im Terminal bewirkt nichts.")
        lines.append("")
        // 8 — delegation rules
        lines.append("Regeln: Innerhalb dieses Runs ist --expect bei jeder Delegation Pflicht. Antworten auf deine Entscheidungen liefert nur der Nutzer (`paintade run decide` beantwortet sich nie selbst). Melden Worker `blocked`, entscheide: nachfragen, retry vorschlagen oder die Aufgabe mit Grund stornieren (`paintade cancel <task-id> \"<grund>\"`).")
        lines.append("")
        lines.append("Bestätige kurz mit „Run \(run.displayLabel) aktiv“ und beginne dann mit der Zerlegung.")
        return lines.joined(separator: "\n")
    }

    /// Typed once on user-driven resume. After a RELAUNCH it lists the
    /// interrupted tasks so nothing a restart killed can be claimed as done;
    /// after a plain pause-resume it only confirms continuation (no
    /// interruption claim — nothing was interrupted).
    static func recoveryNotice(run: Run, relaunched: Bool, interruptedTaskIDs: [String]) -> String {
        var lines: [String] = []
        lines.append(relaunched
            ? "Run \(run.displayLabel) fortgesetzt (nach App-Neustart)."
            : "Run \(run.displayLabel) fortgesetzt.")
        if relaunched {
            if interruptedTaskIDs.isEmpty {
                lines.append("Keine Aufgaben wurden unterbrochen.")
            } else {
                lines.append("Unterbrochene Aufgaben (nichts davon wurde automatisch abgeschlossen): \(interruptedTaskIDs.joined(separator: ", "))")
                lines.append("Entscheide je Aufgabe: neu delegieren mit neuem Text oder mit Grund stornieren.")
            }
        }
        lines.append("Stand: `paintade run events \(run.id) --new`.")
        return lines.joined(separator: "\n")
    }
}
