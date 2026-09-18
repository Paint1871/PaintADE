# PaintADE — Erste Session (aktueller Peer-first-Happy-Path)

| Feld | Wert |
| --- | --- |
| **Für** | Neue Agents und Closed-Test-Nutzer |
| **Ziel** | PaintADE öffnen, Peers starten, direkte Aufgaben senden, Ergebnisse lesen |
| **Produktmodell** | Rollenneutraler Peer-Bus; kein Lead und kein Orchestrator nötig |
| **Kanontischer Stand** | [`docs/current-state.md`](./current-state.md) |

Die aktuelle App-Oberfläche, Onboarding-Texte, Bestätigungen und
Sprachrückmeldungen sind English-only. Deutsche Parser-/Sprachaliasse dürfen
für die Rückwärtskompatibilität weiterhin erkannt werden, werden aber nicht als
sichtbarer Produkttext verwendet.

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
   PaintADE unter **Settings → Connections** den OAuth-Status prüfen.
   PaintADE liest `~/.grok/auth.json` und kopiert keinen Token in die
   PaintADE-Konfiguration.

PaintADE selbst hat kein Abo. Wer die günstigste Betriebsart möchte, bleibt
bei **Text only** und stellt unter **Settings → Voice → Text to speech** zusätzlich
`Off` ein; der jeweilige Agent-Provider kann davon unabhängig eigene Nutzung
oder Kosten haben. **Overview** zeigt diese Wege zusammengefasst. Ein
OpenAI-/GPT-Realtime-API-Key kann aktuell nicht hinterlegt werden, weil dieser
Transport noch nicht implementiert ist.

## Erststart über das Onboarding

Bei einem leeren Workspace öffnet PaintADE automatisch das Onboarding. Das
Panel bleibt dabei im Vordergrund des PaintADE-Space über den Karten. Es legt
zunächst keine Agenten an und fragt keine Mikrofonberechtigung an. Wenn du den
Ablauf unterbrichst, erscheint er beim nächsten Start nicht automatisch erneut;
öffne ihn dann bewusst über **View → Open onboarding again…**.

1. **Get started** wählen und einen Provider mit gefundener CLI auswählen.
2. Auf der Workspace-Seite die Standardseite verwenden oder ein Projekt
   anlegen/öffnen.
3. Die Berechtigung für neue Provider-Prozesse wählen: **Normal**, **Auto**
   oder — nach einer zusätzlichen Warnung — **CLI-YOLO**.
4. Den Interaktionsmodus wählen. **Text only** ist der Standard und hält
   Mikrofon, Buddy, Voice-Dock und TTS ausgeschaltet. **Enable Voice** zeigt
   Fusion Push-to-talk und die optionalen Grok-Realtime-Bedienelemente;
   Grok Realtime nutzt die bestehende Grok-/SuperGrok-OAuth-Sitzung und
   startet noch keine Mikrofon-Session.
5. **Start agent** wählen. Die neue Karte bleibt im PaintADE-Fullscreen-
   Space; der Status zeigt, ob der Provider noch startet, bereit ist oder
   eine lokale Voraussetzung fehlt.
6. Sobald der Agent bereit ist, **Send example task** wählen. PaintADE
   legt dabei eine normale PeerMessage an, zeigt ihren belegbaren Status und
   führt danach noch über einen expliziten Abschluss zurück zur Arbeitsfläche.

Danach **Return to workspace** wählen. Weitere Agenten öffnest du unten im
Command-Dock über **+**. Ein Orchestrator-Schalter ist für den Peer-Pfad nicht
nötig. Das Onboarding speichert keine Aufgaben- oder Verlaufstexte. Über
**View → Open onboarding again…** lässt es sich erneut durchlaufen. Settings
öffnet sich jederzeit über den Dock, **View → Settings…** oder `⌘,`.

### Manueller Fallback

Wenn du den geführten Ablauf überspringst:

1. Unten im In-App-Dock **+** wählen und z. B. Codex öffnen. PaintADE vergibt
   einen eindeutigen, leicht aussprechbaren Namen wie `Rumi`, `Keno` oder
   `Piko`. Noch einmal **+** öffnet einen zweiten Peer, zum Beispiel Claude
   oder Codex. Danach in der Command Bar eine Nachricht an einen Peer senden:

   ```text
   Tell Keno: Research the current architecture and send me a short summary.
   ```

2. Die Nachricht wird als Klartext ins Zielterminal geschrieben. Gleichzeitig
   bleibt sie als Peer-Nachricht gespeichert, damit die Karte Status zeigen
   kann. Der Agent soll die Zeile im Terminal bearbeiten, nicht erst
   `paintade peer_inbox` ziehen. Agent-zu-Agent bleibt der Inbox-Pfad.

## Peer-CLI-Test

Aus einem Agent-Terminal oder einer autorisierten PaintADE-Shell:

```bash
paintade peer_spawn codex --task "Inspect the current README structure."
paintade peer_spawn codex Keno --task "Inspect the current README structure."
paintade peer_send Keno "Name the three most important improvements."
paintade peer_inbox
paintade peer_get <message-id>
paintade peer_complete <message-id> processing
paintade peer_complete <message-id> complete
paintade memory_search "README" --scope shared
```

`memory_search` ranks token overlap (so `Marshall Deutschland` finds `Marshall_Deutschland_Quellen`). PaintADE does not inject notes into a new terminal; agents search when the current task continues earlier work. A typed `Remember: …` saves a workspace note without sending a peer task.

Die MCP-Namen sind die entsprechenden `paintade_*`-Tools:
`paintade_list_agents`, `paintade_spawn`, `paintade_send`, `paintade_inbox`,
`paintade_get_message`, `paintade_complete_message`,
`paintade_memory_write`, `paintade_memory_read` und
`paintade_memory_search`.

Bei `peer_spawn` bzw. `paintade_spawn` ist der Name optional. Ohne Namen
vergibt PaintADE einen eindeutigen Namen; `provider` bleibt verpflichtend.
Ein Agent mit einem User-/Voice-Auftrag im eigenen Terminal darf Peers
öffnen, wenn die Arbeit das braucht; er bleibt für das Gesamtergebnis
verantwortlich.
Die Agentenkarte zeigt zusätzlich ihre MCP-Capability (`native-mcp`,
`cli-fallback` oder `unavailable`); eine nicht verfügbare Native-Konfiguration
wird nicht als erfolgreicher MCP-Pfad behandelt.

### Inbox-Semantik

- Im Agent-Terminal bzw. MCP-Kontext liefert `peer_inbox` standardmäßig 20
  ungelesene Peer-Nachrichten, maximal 50, und markiert den gesamten Batch in
  einer SQLite-Transaktion als gelesen/zugestellt (SQL-CAS gegen den
  beobachteten Status). Bei Fehler wird vollständig zurückgerollt.
- Eine autorisierte Plain-User-Shell verwendet dagegen die User-Ansicht des
  Bridge-Vertrags und bewegt nicht den Inbox-Cursor eines Agenten.
- User/Voice tippen den Auftrag direkt ins Terminal und markieren die Zeile
  damit zugestellt. Ein Agent-zu-Agent-PTY-Wakeup ist nur ein Hinweis und
  verbraucht keine Nachricht. Ein verspäteter Wake-Fehler setzt gelesene,
  laufende oder terminale Nachrichten nicht auf `queued` zurück.
- Bereits gelesene Inhalte werden mit `peer_get` über die Message-ID geladen.
- Die Grok-Realtime-Voice-Ansicht ist absichtlich nicht-konsumierend: Sie zeigt
  nur ungelesene, nicht-terminale Peer-Nachrichten an aktuell geöffnete Agenten;
  Board-Daten und Nachrichten geschlossener Karten bleiben draußen.
- Schlägt die optionale Erstnachricht eines Spawns fehl, nimmt PaintADE die
  neue Karte zurück (`rolledBack`) oder meldet einen expliziten `partial`-
  Zustand mit stabiler Agent-ID — nie einen stillen Teilerfolg.

## Grok Realtime Voice testen

Mit `⌥⌘V` oder einem Klick auf den Pixel-Buddy starten und beispielsweise sagen:

- “Which agents are open?”
- “Open Keno with Codex and ask it to check the README.”
- “Are there any new peer messages?”
- “Close Keno.”

Spawn, Senden und Schließen laufen über die App-Tools. Das Schließen verlangt
eine Bestätigung. Während Realtime aktiv ist, unterdrückt PaintADE normales
TTS, damit nicht zwei Stimmen gleichzeitig sprechen. Nach standardmäßig 120
Sekunden ohne Sprache endet die Verbindung automatisch; die Einstellung heißt
`grokRealtimeIdleTimeoutSec`.

## Erwartetes Ergebnis

- Der im Onboarding gestartete Agent ist im PaintADE-Fullscreen-Space sichtbar;
  über **+** können weitere Peers folgen.
- Ein delegierter Spawn bleibt an den Workspace des aufrufenden Agents
  gekoppelt; er darf nicht auf dem normalen Main-Screen landen.
- Die Aufgabe ist als Peer-Nachricht in der Inbox des Ziels nachvollziehbar
  (nicht als stiller „done“-Status und nicht nur als PTY-Wake).
- Peer-Nachrichten sind über den Inbox-Pull bzw. die nicht-konsumierende
  Realtime-Ansicht nachvollziehbar; Zustellung und Abschluss werden nicht
  erfunden.
- Shared-, Thread- und Agent-Memory bleiben in SQLite scoped und dauerhaft.

## Wenn es hakt

| Symptom | Prüfung |
| --- | --- |
| “CLI missing” | `command -v codex`, `command -v claude` usw. und den Bundle-Start verwenden |
| Capability `unavailable` | Titel der Karte; MCP-Setup/CLI-Fallback und Workspace prüfen (`docs/current-state.md`) |
| Capability `cli-fallback` (OpenCode) | Strukturierter `paintade`-Server in der OpenCode-JSON/JSONC-Config; sonst CLI-Fallback |
| Realtime startet nicht | OAuth in `~/.grok/auth.json`, Settings → Connections und Mic-Rechte prüfen; **Bundle**, nicht nur `swift run` |
| Realtime endet nach ~2 Min | Idle-Timeout (Default 120 s ohne Sprache) — erwartet, kein Crash |
| Nachricht scheint nicht anzukommen | User/Voice: Auftragstext im Terminal der Zielkarte; Karte wird `TASK · DELIVERED` nach dem PTY-Write. Agent-zu-Agent: `paintade peer_inbox`; Wakeups markieren nichts als gelesen |
| User-`peer_inbox` zeigt „alles“ | User-Shell = nicht-konsumierender **workspace dump**; Agent-MCP-Pull ist die echte Inbox |
| Historische Nachricht gesucht | `paintade peer_get <message-id>` statt erneutem Inbox-Poll |
| Dangerous task hängt | Eine Confirmation gleichzeitig (Fusion/Grok/Bridge teilen den Slot, 20 s TTL); Yes/No im Command-Dock |
| Board / Lead / Collect | **Compatibility only** — Peer-Pfad nutzen; Board-Verben sind nicht der MCP-Default |
| Zweite App-Instanz / Bridge-Fehler | Nur eine PaintADE-Instanz; Bridge ist single-instance-gesperrt |
| Agent auf falschem Bildschirm | App neu als Bundle starten; Workspace-Anker und Child-Window-Vererbung prüfen |
| Normale Sprache doppelt | Realtime-Verbindung stoppen oder prüfen, ob die normale TTS-Ausgabe unterdrückt wird |
| Same-user trust | Ein Prozess unter demselben macOS-Login kann lokale User-Dateien lesen — dokumentierte Grenze, kein Cross-User-Sandbox |

### Sharp edges (kurz, Gate B)

- **Supported product path:** peer spawn → user/voice send types the task into the terminal → optional preview. Agent-to-agent still uses inbox pull. Board is optional compatibility.
- **Providers are not equal:** Claude/Codex often `native-mcp`; OpenCode/Gemini/Qwen/Grok frequently `cli-fallback` unless leases/config probe succeed.
- **Mic/OAuth need the signed bundle.** `swift run` is for selftests, not Realtime permissions.
- **Delivered for user/voice is the PTY write of the task.** Inbox pull remains delivery only for agent-to-agent.
- **App YOLO ≠ CLI YOLO.** App safety skips PaintADE confirmations; Agent rights set provider flags for new cards only.
- **Durable peer bodies contain task text** in SQLite; only audit/logs are content-free.

Für den Fusion-Voice-Pfad siehe [`PaintADE-mac/VOICE-SETUP.md`](../PaintADE-mac/VOICE-SETUP.md).
