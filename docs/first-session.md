# PaintADE — Erste Session (aktueller Peer-first-Happy-Path)

| Feld | Wert |
| --- | --- |
| **Für** | Neue Agents und Closed-Test-Nutzer |
| **Ziel** | PaintADE öffnen, Peers starten, direkte Aufgaben senden, Ergebnisse lesen |
| **Produktmodell** | Rollenneutraler Peer-Bus; kein Lead und kein Orchestrator nötig |
| **Kanontischer Stand** | [`docs/current-state.md`](./current-state.md) |

Dieses Runbook beschreibt den aktuellen Standardpfad. Die ältere Board-/Lead-
Demo bleibt als Kompatibilitätspfad erhalten und steht separat in
[`docs/board-runbook.md`](./board-runbook.md). Begriffe wie „Krone“, „Lead“
oder `collect` sind dort keine Voraussetzung für normale Peer-Kommunikation.

## Vor dem Start

1. App und mindestens eine Provider-CLI installieren (`codex`, `claude`,
   `gemini`, `grok`, `qwen` oder `opencode`).
2. PaintADE als Bundle starten, damit Mic, globale Hotkeys und Workspace-
   Fenster korrekt funktionieren:

   ```bash
   cd /Users/lennox/Documents/PaintADE/PaintADE-mac
   ./build_app.sh debug
   open PaintADE.app
   ```

3. Optional Grok Realtime aktivieren: In Grok Build CLI einloggen, dann in
   PaintADE unter **Einstellungen → Verbindungen** den OAuth-Status prüfen.
   PaintADE liest `~/.grok/auth.json` und kopiert keinen Token in die
   PaintADE-Konfiguration.

## Schnelltest in der Oberfläche

1. Unten im In-App-Dock **+** wählen und z. B. Codex öffnen. PaintADE vergibt
   einen eindeutigen, leicht aussprechbaren Namen wie `Rumi`, `Keno` oder
   `Piko`.
2. Noch einmal **+** wählen und einen zweiten Peer öffnen, zum Beispiel
   `Keno` mit Claude oder Codex. Ein Orchestrator-Schalter ist nicht nötig.
3. In der Command Bar eine Nachricht an einen Peer senden:

   ```text
   Sag Keno: Recherchiere die aktuelle Architektur und schicke mir eine kurze Zusammenfassung.
   ```

4. Das Zielterminal erhält eine normale Textaufgabe. Die Kommunikation ist
   kein schwerer Run- oder MCP-Claim-Workflow.

## Peer-CLI-Test

Aus einem Agent-Terminal oder einer autorisierten PaintADE-Shell:

```bash
paintade peer_spawn codex Keno --task "Prüfe die aktuelle README-Struktur."
paintade peer_send Keno "Bitte nenne die drei wichtigsten Verbesserungen."
paintade peer_inbox
paintade peer_get <message-id>
paintade peer_complete <message-id> processing
paintade peer_complete <message-id> complete
paintade memory_search "README" --scope shared
```

Die MCP-Namen sind die entsprechenden `paintade_*`-Tools:
`paintade_list_agents`, `paintade_spawn`, `paintade_send`, `paintade_inbox`,
`paintade_get_message`, `paintade_complete_message`,
`paintade_memory_write`, `paintade_memory_read` und
`paintade_memory_search`.

### Inbox-Semantik

- Im Agent-Terminal bzw. MCP-Kontext liefert `peer_inbox` standardmäßig 20
  ungelesene Peer-Nachrichten, maximal 50, und markiert sie bei diesem Abruf
  als gelesen/zugestellt.
- Eine autorisierte Plain-User-Shell verwendet dagegen die User-Ansicht des
  Bridge-Vertrags und bewegt nicht den Inbox-Cursor eines Agenten.
- Ein PTY-Wakeup ist nur ein Hinweis und verbraucht keine Nachricht.
- Bereits gelesene Inhalte werden mit `peer_get` über die Message-ID geladen.
- Die Grok-Realtime-Voice-Ansicht ist absichtlich nicht-konsumierend: Sie zeigt
  nur ungelesene, nicht-terminale Peer-Nachrichten an aktuell geöffnete Agenten;
  Board-Daten und Nachrichten geschlossener Karten bleiben draußen.

## Grok Realtime Voice testen

Mit `⌥⌘V` oder einem Klick auf den Pixel-Buddy starten und beispielsweise sagen:

- „Welche Agents sind offen?“
- „Öffne Keno mit Codex und gib ihm die Aufgabe, die README zu prüfen.“
- „Welche neuen Peer-Nachrichten gibt es?“
- „Schließe Keno.“

Spawn, Senden und Schließen laufen über die App-Tools. Das Schließen verlangt
eine Bestätigung. Während Realtime aktiv ist, unterdrückt PaintADE normales
TTS, damit nicht zwei Stimmen gleichzeitig sprechen. Nach standardmäßig 120
Sekunden ohne Sprache endet die Verbindung automatisch; die Einstellung heißt
`grokRealtimeIdleTimeoutSec`.

## Erwartetes Ergebnis

- Beide Agenten sind im PaintADE-Fullscreen-Space sichtbar.
- Ein delegierter Spawn bleibt an den Workspace des aufrufenden Agents
  gekoppelt; er darf nicht auf dem normalen Main-Screen landen.
- Die Aufgabe steht als Text im Zielterminal.
- Peer-Nachrichten sind über den Inbox-Pull bzw. die nicht-konsumierende
  Realtime-Ansicht nachvollziehbar; Zustellung und Abschluss werden nicht
  erfunden.
- Shared-, Thread- und Agent-Memory bleiben in SQLite scoped und dauerhaft.

## Wenn es hakt

| Symptom | Prüfung |
| --- | --- |
| „CLI fehlt“ | `command -v codex`, `command -v claude` usw. und den Bundle-Start verwenden |
| Realtime startet nicht | OAuth in `~/.grok/auth.json`, Einstellungen → Verbindungen und Mic-Rechte prüfen |
| Nachricht scheint nicht anzukommen | Im Ziel-Agent `paintade peer_inbox` ausführen; Wakeups markieren nichts als gelesen |
| Historische Nachricht gesucht | `paintade peer_get <message-id>` statt erneutem Inbox-Poll |
| Agent auf falschem Bildschirm | App neu als Bundle starten; Workspace-Anker und Child-Window-Vererbung prüfen |
| Normale Sprache doppelt | Realtime-Verbindung stoppen oder prüfen, ob die normale TTS-Ausgabe unterdrückt wird |

Für den Fusion-Voice-Pfad siehe [`PaintADE-mac/VOICE-SETUP.md`](../PaintADE-mac/VOICE-SETUP.md).
