# PaintADE — Aktueller Übergabestand

**Stand:** 2026-08-06
**Canonical handoff:** Dieses Dokument beschreibt den aktuellen Produkt- und
Implementierungsstand. `HANDOFF.md` verlinkt hierher; ältere Audit-, Review- und
Design-Dokumente sind historische Belege und dürfen aktuelle Aussagen nicht
überschreiben.

## Produktmodell

PaintADE ist eine native macOS-App für mehrere CLI-Agenten. Die App verwaltet
Fenster, PTYs, Agent-Identitäten, Projekte, Voice, Persistenz und den lokalen
Bridge-/MCP-Zugang. Die Agenten bleiben eigenständige Peers.

Wichtig: Für den Peer-Pfad braucht niemand eine Lead- oder Orchestrator-Rolle.
Ein Agent kann bei Bedarf selbst `paintade_spawn` beziehungsweise
`paintade peer_spawn` benutzen. Der frühere Claim-/Heavy-Run-/Orchestrator-
Stack ist entfernt. Der explizite Board-Pfad bleibt als kleine, getrennte
Kompatibilität für bestehende UI-/Workspace-Daten erhalten; er ist weder
Voraussetzung für Peer-Kommunikation noch Teil des MCP-Peer-Vertrags.

## Entfernt: Claim-/Heavy-Run-/Orchestrator-Stack

Die frühere TaskActivity-/Claim-Lifecycle, RunCenter-/RunModel-/RunBriefing-
Logik, Run-Events und -Entscheidungen, Research-Release-Kopplung, Run-
Wakeups/Receipts, OpenCode-Run-Steuerung, Canvas-Edges und die zugehörigen
Run-/Task-/Research-CLI-Verben sind nicht mehr im Swift-Target verdrahtet.
`paintade` akzeptiert nur noch den Peer-Vertrag, Workspace-Befehle und die
expliziten Board-Kompatibilitätsverben `spawn`, `assign`, `result`, `collect`
und `board`; das MCP-Toolset bleibt ausschließlich Peer/MCP.

Die frische SQLite-Struktur erzeugt keine alten Claim-/Run-Tabellen mehr.
Vorhandene Datenbanken werden bei der Migration nicht gelöscht: alte Tabellen
bleiben als nicht verwendete historische Daten liegen und werden von der
aktuellen App weder gelesen noch geschrieben.

## Peer-Kommunikation und Memory

Der aktuelle MCP-Vertrag ist peer-first und role-neutral:

- `paintade_list_agents`
- `paintade_preview`
- `paintade_spawn`
- `paintade_send`
- `paintade_inbox`
- `paintade_get_message`
- `paintade_complete_message`
- `paintade_memory_write`
- `paintade_memory_read`
- `paintade_memory_search`

Die gleichwertigen CLI-Verben sind `preview`, `peer_spawn`, `peer_send`, `peer_inbox`,
`peer_get`, `peer_complete`, `memory_write`, `memory_read` und
`memory_search`. Der lokale MCP-Server ist nur eine Facade über die
capability-geschützte `paintade`-CLI; er ist keine zweite Autorität und kein
Reasoning-Orchestrator.

`paintade_preview` ist die kleine Präsentationsfläche für Agent-Ergebnisse:
Es akzeptiert genau eine `http`/`https`-URL (auch einen lokalen Dev-Server) oder
einen relativen `.html`/`.htm`-Pfad. Bei Agent-Aufrufen wird der Pfad gegen den
Workspace des aufrufenden Agents geprüft und die Browserkarte mit dessen Namen
attribuiert; eine alte Task-ID ist dafür nicht nötig. Lokale Datei-Previews
bleiben auf die laufende Sitzung beschränkt und werden nicht als Browserkarten
persistiert. Die Karte extrahiert keinen DOM-Inhalt und öffnet keine beliebigen
Datei- oder Custom-Scheme-URLs.

`peer_inbox` ist im Agent-/MCP-Kontext ein Pull-Kanal:

- Standardlimit: 20; hartes Limit: 50.
- Nur ungelesene Nachrichten werden geliefert.
- Ein erfolgreicher Pull markiert sie als gelesen/zugestellt; eine reine
  Wake-up-Nachricht verbraucht sie nicht.
- Alte Nachrichten werden gezielt mit `peer_get` gelesen, nicht durch erneutes
  Abrufen einer großen Inbox.
- Eine autorisierte Plain-User-Shell erhält eine User-Ansicht und bewegt nicht
  den Inbox-Cursor eines Agenten; die konsumierende Semantik gilt für die
  identitätsgebundene Agenten-Inbox.
- Shared-, Thread- und Agent-Memory wird nur bei Bedarf über Tools gelesen und
  nicht pauschal in jeden Prompt kopiert.

Die nativen Grok-Realtime-Tools folgen demselben Peer-Vertrag: `paintade_send`
legt eine normale `PeerMessage` in die Ziel-Inbox, und ein optionaler Erstauftrag
bei `paintade_spawn_agent` wird nach dem Öffnen der Karte ebenfalls als
Peer-Nachricht angelegt. Der Realtime-Handler verwendet dafür ausschließlich
den Peer-Bus.

`paintade_inbox` in der Voice-Oberfläche ist eine nicht-konsumierende
Benutzeransicht: Sie zeigt nur ungelesene, nicht-terminale Peer-Nachrichten,
deren stabile `targetAgentID` zu einer aktuell geöffneten Agentenkarte gehört.
Nachrichten für geschlossene oder ersetzte Karten sowie alte Board-Daten
werden nicht als aktuelle Inbox-Aufträge ausgegeben. Die Ansicht
markiert nichts als gelesen; der jeweilige Agent holt seine Nachrichten weiter
über den normalen MCP-`paintade_inbox`-Pull.

## Voice: zwei bewusst getrennte Pfade

1. **Grok Realtime Voice:** native xAI-Realtime-WebSocket-Verbindung über die
   bestehende Grok-/SuperGrok-OAuth-Sitzung in `~/.grok/auth.json`. Standard:
   Modellalias `grok-voice-latest`, Stimme `eve`, Idle-Abschaltung nach 120 s.
   Der Pixel-Buddy sitzt im PaintADE-Workspace; die Infoblase bleibt in der
   aktuellen Oberfläche verborgen. Im persistenten unteren Command-Dock zeigt
   ein eigener Waveform-Schalter den Zustand: grau = aus, amber = startet,
   mint = aktiv, rot = Fehler. Dock-Klick, Buddy-Klick und `⌥⌘V` verwenden
   denselben Start-/Stop-Toggle.
2. **Fusion Voice:** klassisches Push-to-talk mit gedrückter Control-Taste
   (Groq Whisper, lokaler macOS-Fallback, Parser/LLM-Router, SafetyGate).
   Dieser Pfad ist für kurze Sprachbefehle und Diktat gedacht.

Wenn Grok Realtime aktiv ist, unterdrückt PaintADE seine normalen TTS-
Bestätigungen, damit nicht zwei Stimmen gleichzeitig sprechen. Außerhalb der
Realtime-Session kann Grok TTS mit derselben Stimme als normale
Bestätigungsstimme verwendet werden; danach greifen Qwen, Piper oder die
macOS-Systemstimme als Fallbacks.

Eine über `paintade_send` angenommene Grok-Voice-Aufgabe wird visuell als
blau-lilaner Neonpunkt mit kurzer Nachziehspur vom Buddy zum Ziel dargestellt.
Der Zielpunkt ist im normalen Canvas die Agentenkarte und im Fokusmodus die
sichtbare Agentenzeile im Rail. Die Sternschnuppe ist eine Präsentations-
Bestätigung des App-seitigen Hand-offs; der tatsächliche Zustellstatus bleibt
separat und wird nur durch den Delivery-Receipt bestätigt.

Der Realtime-Voice-Agent besitzt aktuell diese App-Tools:

- Agenten auflisten und öffnen/spawnen — ohne Orchestrator-Zwang.
- `paintade_preview` zum Präsentieren einer HTML-Datei aus dem aktuellen
  Projekt-Workspace oder einer `http`/`https`-URL.
- `paintade_list_browsers` liefert die offenen Browserkarten als Metadaten
  (ID, Titel, URL, Quelle sowie Local-Preview- und Fokusstatus), aber niemals
  Seiteninhalt.
- `paintade_focus_browser` und `paintade_exit_focus` erlauben den Browser-
  Fokus über stabile ID oder Seitentitel; ohne Referenz wird der zuletzt
  fokussierte bzw. einzige Browser verwendet.
- `paintade_close_browser` plus `paintade_confirm_close_browser` schließen
  Browserkarten mit demselben Bestätigungsprinzip wie Agenten. Bei mehreren
  Karten muss Voice eine ID oder einen eindeutigen Titel verwenden.
- `paintade_focus_agent` und `paintade_exit_focus` für die temporäre
  Spotlight-Ansicht: Der gewählte Agent bleibt als echtes interaktives
  Terminal groß sichtbar, die übrigen Agenten erscheinen rechts in einer
  schmalen, scrollbaren Namens-/Statusleiste ohne Terminal-Snapshots. Darunter
  stehen vorhandene Browserkarten in denselben klickbaren Zeilen; ein Klick
  wechselt die große Primärkarte zwischen Terminal und Browser. Beim Verlassen
  wird das normale Canvas-Layout wiederhergestellt.
- `paintade_send` für Peer-Nachrichten mit Confirmation-Gate; der Rückgabestatus
  stammt aus dem dauerhaften Peer-Bus.
- `paintade_close_agent` plus `paintade_confirm_close` zum sicheren Schließen.
  Der Name ist optional: Bei „schließ den/ihn/diesen Agenten“ verwendet Grok
  den zuletzt fokussierten Agenten oder — wenn genau einer offen ist — diesen;
  bei Mehrdeutigkeit nennt PaintADE die offenen Agenten. Im Standardmodus
  bleibt das Schließen bestätigungspflichtig.
- `paintade_inbox` für eine nicht-konsumierende Zusammenfassung neuer
  Peer-Nachrichten an aktuell geöffnete Agenten. Board-Kompatibilitätsdaten
  gehören nicht zu dieser Ansicht.
- Shared Memory lesen/schreiben.

## Workspace und Fenster

Das PaintADE-Hintergrundfenster ist die physische Fullscreen-/Space-Ankerung.
Agent-Karten, Browserkarten und der Buddy werden als Child Windows daran
befestigt. Ein delegierter Spawn oder eine Research-Preview soll dadurch im
PaintADE-Space erscheinen, auch wenn der Aufruf aus einem Agenten kommt,
während der Benutzer gerade auf einem anderen Monitor oder Desktop arbeitet.

Der aktuelle Arbeitsstand enthält zusätzlich die Spawn-Weitergabe von
Quell-Agent, Spawn-Tiefe und Actor-Identität. Das verhindert, dass ein
Agent-Spawn versehentlich als unabhängiger Main-Screen-Spawn behandelt wird.

UI-Orientierung:

- Fullscreen-PaintADE mit wählbarem Pixel-Wallpaper.
- Translucente Terminal-Karten mit leichtem Blur/Tint.
- In-App-Command-Dock unten mit getrenntem Fusion-Mikrofon und dauerhaft
  sichtbarem Grok-Realtime-Statusschalter.
- Texteingaben aus Dock und Command-Suche verwenden denselben
  `FeedbackChannel` wie Fusion Voice. Eine kleine, ungerahmte Statuszeile über
  dem Dock zeigt Routing, Bestätigung, Peer-Inbox, Zustell-/Arbeitsübergänge
  und Abschluss bzw. Fehler; ein Klick öffnet den kurzen Verlauf in einer
  zurückhaltenden Pixel-Glass-Fläche.
  Eingabetext und Verlauf bleiben flüchtig und werden weder in SessionStore
  noch im Audit-Log gespeichert.
- Spotlight-Launcher über `⌥Space`, nur innerhalb des PaintADE-Workspace.
- Projekte sind getrennte Canvas-Seiten: Beim Wechsel bleiben die laufenden
  Terminal-Controller und PTYs erhalten, aber nur Terminalkarten aus dem
  aktiven Projekt werden angezeigt und angeordnet; Browserkarten bleiben als
  Workspace-Researchkarten global. Benutzerseitig neue Terminals
  werden der aktuell ausgewählten Projektmappe zugeordnet; delegierte Spawns
  behalten weiterhin den Workspace ihres Quell-Agenten. Beim Zurückwechseln
  erscheinen die vorherigen Karten mit ihrem eigenen Layout wieder. Karten
  ohne Workspace-Zuordnung gehören nur zur projektlosen Standardseite und
  werden auf einer ausgewählten Projektseite ausgeblendet.
- Browserkarten für Research und Ergebnis-Previews; lokale HTML-Previews sind
  temporär, Webkarten bleiben wie bisher als Workspace-Fenster erhalten.
- Die Canvas-Anordnung gilt für Agenten- und Browserkarten gemeinsam: „Nur neue
  Karten“ vergibt für beide Kartentypen den nächsten Layout-Slot, „Automatisch“
  ordnet beide beim Öffnen, Schließen und Wiederherstellen neu an; der
  explizite Anordnen-Befehl bleibt in jedem Modus verfügbar.
- Fokusmodus über „Fokussiere <Agent>“: große Live-Karte links, eine schmale
  vertikale Workspace-Leiste rechts mit klickbaren Agenten und Statuspunkten;
  Browserkarten erscheinen darunter, durch eine dezente Abschnittstrennung
  abgesetzt, im selben cleanen Zeilenstil und können
  die große Live-Karte übernehmen. „Zeig wieder alle Agenten“ oder
  „Fokusmodus beenden“ stellt die vorherige Anordnung wieder her.
- Pixel-Buddy unten rechts; die Infoblase bleibt im aktuellen Produktionsmodus
  verborgen.
- Der Image Inspector öffnet sich zunächst neben dem Buddy, lässt sich am
  Kopfbereich frei verschieben und über den Griff unten rechts zwischen
  260×210 und 900×760 Pixeln skalieren; Position und Größe bleiben während
  der Session erhalten.

## Sicherheit und Identität

Die Bridge leitet die Identität serverseitig aus dem Token ab. Agent-Tokens
liegen nur in den jeweiligen Provider-Prozessen; die User-Capability liegt in
der geschützten `session.json`. Fehlende oder falsche Identität gewährt keine
User-Rechte. Die Grenze bleibt ehrlich: Ein bösartiger Prozess unter demselben
macOS-Login kann lokale User-Dateien lesen.

App-YOLO (`confirmMode`) und Provider-/CLI-YOLO
(`agentPermissionMode`) sind getrennt. Agent-Schließen und gefährliche
Textaufgaben fragen standardmäßig nach Bestätigung.
Eine Preview-Anfrage ist keine Agentenaufgabe und benötigt keine Task-ID; bei
lokalen Dateien begrenzt PaintADE den Zugriff auf den jeweiligen Workspace.

## Branch- und Arbeitsablauf

- `main`: zentraler Integrationsstand und vollständige aktuelle Codebasis.
  Änderungen werden hier zusammengeführt und geprüft.
- `release`: freigegebener Stand für bestätigte Änderungen. Der Branch wird
  ausschließlich über einen bestätigten PR von `main` fortgeschrieben.
- Aufgabenbezogene Branches dürfen bei Bedarf kurzzeitig entstehen, sind aber
  nach dem Merge zu löschen. Dauerhaft vorgesehen sind nur `main` und
  `release`.

Der Release-Branch ist absichtlich kein separater Entwicklungszweig: Er bildet
jeweils einen bestätigten Snapshot von `main`. Wenn einzelne Änderungen aus
`main` noch nicht freigegeben werden sollen, müssen sie dort hinter einem
Feature-Schalter bleiben oder vor der Freigabe getrennt werden.

Wer an PaintADE arbeitet, soll zuerst `git status` und den aktuellen Branch
prüfen, keine fremden Änderungen überschreiben und vor einem Release den
Build/Selftest sowie die App-Oberfläche prüfen. Die untracked Datei
`docs/gauntlet-loop-racing-game-prompt.md` gehört nicht zum PaintADE-Handoff.

## Verifikation

```bash
cd /Users/lennox/Documents/PaintADE/PaintADE-mac
./build_app.sh debug
./PaintADE.app/Contents/MacOS/PaintADE --selftest
swift run PaintADEMCP --selftest
```

### Selftest (2026-08-06)

Der Selftest prüft jetzt ausschließlich den aktuellen Peer-/Workspace-Vertrag,
Bridge-Autorität, Provider-Readiness, die explizite Board-Kompatibilität sowie
Layout- und Persistenzgrenzen. Die entfernten Claim-/Heavy-Run-/Orchestrator-
Pure-Tests sind nicht mehr Teil des Targets.

Nach der Bereinigung: **`PaintADE --selftest` → 40 passed, 0 failed**;
`PaintADEMCP --selftest` prüft weiterhin den Peer-Toolvertrag.

Live-Provider- und Mikrofonläufe bleiben separate manuelle Tests; ein grüner
Selftest beweist nicht automatisch eine echte OAuth-, PTY- oder Audio-Session.

## Wichtige Dateien

- `PaintADE-mac/Sources/PaintADE/AppDelegate.swift` — App-Wiring, Voice-Tools,
  Workspace-Anker, Bridge und Menüs.
- `PaintADE-mac/Sources/PaintADE/GrokRealtimeVoice.swift` — Realtime-Client,
  Tool-Schemas, Buddy und Infoblase.
- `PaintADE-mac/Sources/PaintADE/BrowserNavigation.swift` und
  `BrowserWindowController.swift` — URL-/Workspace-Prüfung und Browserkarten.
- `PaintADE-mac/Sources/PaintADE/PeerMessaging.swift` — Peer-Statusmaschine,
  Inbox-Limits und Memory-Datenmodell.
- `PaintADE-mac/Sources/PaintADE/WindowManager.swift` — Agenten, Fenster,
  Spawn, Close, Workspace-Vererbung.
- `PaintADE-mac/Sources/PaintADE/BoardCenter.swift`, `BoardModel.swift` und
  `BoardOrchestration.swift` — explizite Board-Kompatibilität; nicht mit dem
  peer-first MCP-Vertrag verwechseln.
- `PaintADE-mac/Sources/PaintADE/WorkspaceActivityOverview.swift` und
  `ActivityOverviewPanel.swift` — flüchtige Peer-/Workspace-Übersicht.
- `PaintADE-mac/Sources/PaintADEMCP/main.swift` — MCP-Facade und Tool-Liste.
- `PaintADE-mac/Tools/paintade` — CLI-Vertrag.
