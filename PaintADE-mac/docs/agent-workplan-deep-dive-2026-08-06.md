# PaintADE – Deep-Dive-Arbeitsplan für drei Agents

**Stand:** 2026-08-06
**Basis:** vollständiges Code-Audit auf `main`
**Status:** **Umgesetzt** (Agents 1–3). P1/P2-Abnahmen sind im Code und in den
automatisierten Tests grün; P3-Controller-Splits sind nur teilweise erledigt
(`PersistenceCoordinator`). Operative Wahrheit und Verifikation:
[`docs/current-state.md`](./current-state.md), [`docs/testing.md`](./testing.md).

**Ziel (historisch):** Die offenen Audit-Befunde so auf drei Agents verteilen,
dass jeder ein klar abgegrenztes Arbeitspaket mit konkreten Abnahmekriterien erhält.

Die folgenden Abschnitte bleiben als Abnahme-Checkliste und Audit-Spur
erhalten; sie sind **keine offene Bauanleitung** mehr.

## Gemeinsame Regeln

- Vor Beginn immer `git status -sb` und `git diff` prüfen.
- Die Datei `docs/gauntlet-loop-racing-game-prompt.md` bleibt vollständig außerhalb des Scopes.
- Keine Secrets in Nachrichten, Logs, Tests, Commits oder Auditdaten.
- Nach Swift-Änderungen mindestens `swift build` und den PaintADE-Selftest ausführen.
- Nach UI-, Bundle- oder Asset-Änderungen zusätzlich `./build_app.sh debug` ausführen.
- Wenn sich Kommunikationsvertrag, Voice, Window-Management, Bildfluss oder Branch-Workflow ändert, danach `docs/current-state.md` und bei Bedarf `AGENTS.md` aktualisieren.
- Jeder Agent dokumentiert am Ende: geänderte Dateien, Tests, offene Risiken und einen kurzen Merge-Hinweis.

## Bearbeitungsreihenfolge

1. **Agent 1** stabilisiert Daten-, Projekt- und Peer-Zustände.
2. **Agent 2** stabilisiert Bridge, Provider, PTY und Realtime-Laufzeit.
3. **Agent 3** härtet Safety, Privacy, Tests, Dokumentation und anschließend die Architektur.

Agent 1 und Agent 2 können teilweise parallel starten. Agent 3 sollte seine Code-Refactorings erst nach den funktionalen Änderungen der Agents 1 und 2 beginnen.

---

# Agent 1 – Core State, Projekte und Peer-Korrektheit

## Verantwortung

Der Agent besitzt die fachliche Datenwahrheit: Projektpfade, Peer-Lifecycle, Inbox-Übergänge, Persistenz und Spawn-Konsistenz.

## Aufgaben

### 1. Projektpfad sicher begrenzen — P1

Betroffene Stellen:

- `PaintADE-mac/Sources/PaintADE/WindowManager.swift`
- insbesondere `createProject`

Probleme:

- Der Projektname `..` kann aus `~/Documents/PaintADE-Projekte` heraus auf `~/Documents` zeigen.
- Punktnamen, Control Characters und ungewöhnliche Pfadsegmente sind nicht ausreichend begrenzt.

Umsetzung:

- `.`, `..`, Control Characters, `/`, `\\` und leere Namen ablehnen oder sicher normalisieren.
- Nach der Normalisierung den real aufgelösten Pfad nochmals gegen den Basisordner prüfen.
- Nur einen tatsächlich darunterliegenden Ordner akzeptieren.
- Verhalten bei ungültigem Namen mit einer klaren Nutzer- bzw. Feedbackmeldung abschließen.

Abnahme:

- `..`, `.`, `/tmp/x`, Backslash-Varianten und Control Characters erzeugen keinen Ordner außerhalb des Basisordners.
- Normale Namen wie `PaintADE Demo`, Umlaute und Bindestriche funktionieren weiterhin.
- Es gibt Regressionstests für erlaubte und abgelehnte Namen.

### 2. Peer-Status gegen verspätete Wake-Callbacks absichern — P1

Betroffene Stellen:

- `PaintADE-mac/Sources/PaintADE/WindowManager.swift`
- `PaintADE-mac/Sources/PaintADE/SessionStore.swift`
- `PaintADE-mac/Sources/PaintADE/PeerMessaging.swift`

Probleme:

- Ein Agent kann die Inbox bereits gelesen haben, während ein alter PTY-Wake noch ausläuft.
- Ein später Wake-Fehler darf `delivered` oder `processing` nicht wieder auf `queued` setzen.
- `updatePeerMessage` erzwingt derzeit keinen SQL-seitigen Compare-and-Swap.

Umsetzung:

- Statusübergänge atomar absichern, zum Beispiel mit `WHERE status = 'queued'`.
- Wake-Fehler ignorieren, wenn `inbox_read_at` bereits gesetzt ist.
- Den Statusautomaten in einer testbaren Funktion bündeln.
- Einen Test für die Reihenfolge „queued → Inbox gelesen → verspäteter Wake-Fehler“ ergänzen.

Abnahme:

- Kein terminaler oder bereits gelesener Status kann durch einen verspäteten Wake rückwärts laufen.
- Wiederholte identische Callbacks bleiben idempotent.
- Peer-Selftest und neue Zustands-Tests sind grün.

### 3. Inbox-Pull transaktional machen — P2

Betroffene Stellen:

- `SessionStore.peer_messages`-Zugriffe
- `WindowManager.peerInbox`

Probleme:

- Mehrere Inbox-Nachrichten werden einzeln als gelesen markiert.
- Ein Fehler in der Mitte kann zu einem partiellen Pull führen, ohne dass der Agent die vollständige Antwort erhalten hat.

Umsetzung:

- Nachrichten in einer SQLite-Transaktion markieren und erst danach als Ergebnis zurückgeben.
- Rollback bei Fehlern.
- Falls eine echte Batch-Transaktion nicht sinnvoll ist: mindestens explizite Fehler-/Retry-Semantik dokumentieren und testen.

### 4. Spawn und Erstnachricht konsistent machen — P2

Betroffene Stellen:

- `PaintADE-mac/Sources/PaintADE/AppDelegate.swift`
- Bridge-`peer_spawn`
- Grok-`paintade_spawn_agent`

Problem:

- Der Agent wird zuerst geöffnet. Wenn die initiale Peer-Nachricht danach fehlschlägt, bleibt ein teilweise eingerichteter Agent zurück.
- Ein Retry kann dadurch Duplikate erzeugen.

Umsetzung:

- Entweder Spawn und Erstnachricht rollback-fähig machen,
- oder ein explizites `partial`-Ergebnis mit stabiler Request-ID und idempotentem Retry einführen.
- Keine falsche Erfolgsmeldung ausgeben.

Abnahme:

- Jeder Fehlerfall ist für CLI, MCP und Grok eindeutig.
- Retry erzeugt keinen unbeabsichtigten zweiten Agenten.
- Der Zustand nach einem absichtlich simulierten Persistenzfehler ist dokumentiert und getestet.

### 5. SQLite-Betriebsfestigkeit — P2

Betroffene Stellen:

- `PaintADE-mac/Sources/PaintADE/SessionStore.swift`
- `WindowManager.saveNow`

Umsetzung:

- Fehler der initialen `CREATE TABLE`- und `PRAGMA`-Statements nicht mehr ignorieren.
- `busy_timeout` oder eine gleichwertige Retry-Strategie prüfen.
- Speicherfehler aus `saveWindows` und `saveBrowsers` nach außen sichtbar machen.
- Layout-Persistenzfehler im Feedback/Audit klar anzeigen, ohne Inhalte zu loggen.

Abnahme:

- Beschädigte oder gesperrte Datenbank wird fail-closed und verständlich behandelt.
- Erfolgreiche Transaktionen behalten weiterhin ihre Rollback-Garantie.

## Nicht in diesem Paket

- Provider-MCP-Setup, Bridge-Locks und Audio-Queues gehören zu Agent 2.
- Raw-Log-Redaktion, CI und größere Controller-Refactorings gehören zu Agent 3.

---

# Agent 2 – Bridge, Provider, PTY und Grok Runtime

## Verantwortung

Der Agent besitzt alle externen Laufzeitgrenzen: CLI-Bridge, MCP-Fassade, Provider-Konfiguration, PTY-Zustellung, Prozess-Lifecycle und native Grok-Realtime-Verbindung.

## Aufgaben

### 1. Single-Instance- und Bridge-Lifecycle absichern — P2

Betroffene Stellen:

- `PaintADE-mac/Sources/PaintADE/BridgeServer.swift`
- `PaintADE-mac/Tools/paintade`

Probleme:

- Zwei App-Instanzen teilen `session.json`, `sessions.db`, Inbox und Outbox.
- Eine zweite Instanz kann die Bridge-Dateien der ersten löschen.
- CLI-Timeouts lassen Antwortdateien zurück.

Umsetzung:

- Eine robuste Single-Instance-Sperre oder einen klaren Multi-Instance-Modus einführen.
- Bei zweiter Instanz fail-closed und verständlich abbrechen.
- Timeout-Responses und verwaiste Bridge-Dateien kontrolliert aufräumen.
- Session-Datei beim geordneten Stop entweder entfernen oder eindeutig als stale markieren.

Abnahme:

- Zwei parallele App-Starts zerstören keine laufende Session.
- Ein CLI-Timeout hinterlässt keine unbegrenzt wachsenden Response-Dateien.
- Normaler Neustart, Absturz und stale Session sind getestet.

### 2. Provider-Fähigkeiten als echten Vertrag sichtbar machen — P2

Betroffene Stellen:

- `ProviderDelivery.swift`
- `MCPIntegration.swift`
- `AgentWindowController.swift`
- `PaintADEMCP/main.swift`

Probleme:

- MCP-Schema und tatsächliche Provider-Matrix sind nicht vollständig deckungsgleich.
- Qwen besitzt einen eigenen Setup-Pfad, ist aber aus der generischen MCP-Matrix ausgeschlossen.
- Fehlende MCP-Vorbereitung wird nicht zuverlässig als sichtbarer Zustand gemeldet.

Umsetzung:

- Pro Agent eine explizite Capability ausgeben: `native-mcp`, `cli-fallback`, `unavailable`.
- Spawn-/Agentenliste und UI mit dieser Capability versehen.
- `prepareWorkspaceMCP()`-Fehler entweder sichtbar anzeigen oder den automatischen Pfad sauber blockieren.
- Provider-Matrix und Dokumentation auf eine einzige Quelle bringen.

### 3. Qwen-MCP-Lease sicher und crashfest machen — P2

Betroffene Stellen:

- `MCPIntegration.swift`

Umsetzung:

- Symlink-Prüfungen für `.qwen` und `settings.json` ergänzen.
- Vor dem Schreiben Modus und regulären Dateityp prüfen.
- Eine Recovery-Datei wie beim Gemini-Lease einführen.
- Schreibfehler und `chmod`-Fehler nicht verschlucken.
- Bestehende Nutzerkonfiguration nur wiederherstellen, wenn sie unverändert geblieben ist.

Abnahme:

- Symlink-Targets außerhalb des Workspace werden niemals überschrieben.
- Crash zwischen Acquire und Release lässt keine PaintADE-Konfiguration dauerhaft zurück.

### 4. CLI/MCP-Spawn-Vertrag vereinheitlichen — P2

Betroffene Stellen:

- `PaintADE-mac/Sources/PaintADEMCP/main.swift`
- `PaintADE-mac/Tools/paintade`
- `README.md`
- `docs/first-session.md`

Entscheidung treffen:

- Name überall optional machen, oder
- Name überall verpflichtend machen.

Empfohlen ist optional, weil Grok und die aktuelle Produktbeschreibung bereits so arbeiten.

Abnahme:

- `paintade peer_spawn codex --task "..."` funktioniert.
- MCP-Schema, CLI-Usage, README und Grok-Schema beschreiben exakt denselben Vertrag.

### 5. PTY-Prozess-Lifecycle härten — P2

Betroffene Stellen:

- `AgentTerminalView.swift`
- `AgentWindowController.swift`

Probleme:

- Die Root-Prozessidentität wird nur kurz gesucht.
- Bei Fehlschlag ist die Beendigung sicher, kann aber einen Provider-Prozess zurücklassen.
- Ein gelöschter Workspace fällt derzeit still auf `$HOME` zurück.

Umsetzung:

- Startup-Handshake und Prozessidentität robuster machen.
- Einen sicheren Fallback für die Prozessbereinigung ergänzen.
- Bei gelöschtem Workspace entweder Start verweigern oder eine klare Nutzerentscheidung verlangen.

### 6. Grok-Realtime-Backpressure und Fehler-Lifecycle — P2

Betroffene Stellen:

- `GrokRealtimeVoice.swift`

Umsetzung:

- Audio-Queue begrenzen.
- Bei nicht schreibbarem Socket Audioframes droppen oder zusammenfassen.
- Audio- und Control-Nachrichten trennen, damit Tool-Aufrufe nicht hinter Audio hängen.
- Konkrete Request-/Handshake-Timeouts setzen.
- Bei `finishStart` dieselbe Cleanup-/Stop-Semantik wie bei manuellem Stop auslösen.
- Offene Bestätigungszustände bei Verbindungsabbruch löschen.

Abnahme:

- Simulierter Socket-Stall lässt Speicher und Queue nicht unbegrenzt wachsen.
- Tool-Response und Stop bleiben auch bei Audio-Überlastung zeitnah.
- Fehler setzt Voice, Dock, Buddy und normale TTS-Unterdrückung konsistent zurück.

## Runtime-Tests

Agent 2 ergänzt, soweit ohne echte Zugangsdaten möglich, reproduzierbare Tests für:

- Bridge-Neustart und stale Session
- CLI/MCP-Timeout
- Provider-Capability-Matrix
- Qwen-Symlink- und Recovery-Fälle
- PTY-Timeout und Prozess-Identität
- Grok-State-Machine ohne echte Audio-/OAuth-Anmeldung

---

# Agent 3 – Safety, Privacy, Tests, Dokumentation und Architektur

## Verantwortung

Der Agent besitzt Sicherheitskommunikation, Datenschutz, Observability, Testabdeckung und die nachgelagerte strukturelle Bereinigung.

## Aufgaben

### 1. SafetyGate nach Task-Rewrite erneut anwenden — P1

Betroffene Stellen:

- `VoiceCoordinator.swift`
- `TaskRewriter.swift`
- `SafetyGate.swift`

Umsetzung:

- Nach dem Rewrite den tatsächlich versendeten Text erneut klassifizieren.
- Falls der finale Text gefährlicher ist als der bestätigte Originaltext: erneute Bestätigung oder Abbruch.
- Im Confirmation-Feedback klar sagen, welcher finale Text versendet wird.
- SafetyGate als Schutzschicht, nicht als vollständige Shell-Sandbox dokumentieren.

Abnahme:

- Original harmlos, Rewrite gefährlich → kein Versand ohne neue Bestätigung.
- Original gefährlich → bestehendes Bestätigungsverhalten bleibt erhalten.
- Typed-, Fusion- und Voice-Pfade bleiben konsistent.

### 2. Sensitive Logs redigieren — P1/P2

Betroffene Stellen:

- `VoiceCoordinator.swift`
- `SpeechController.swift`
- `TaskRewriter.swift`
- `IntentRouter.swift`
- `GroqChat.swift`
- `GroqTranscriber.swift`

Probleme:

- Vollständige Transkripte, Task-Texte und Modellantworten werden geloggt.
- HTTP-Fehler können Response-Bodies enthalten.

Umsetzung:

- Standardlogs auf Event, Länge, Statuscode und Request-ID reduzieren.
- Raw-Diagnostics nur über einen expliziten lokalen Debug-Schalter erlauben.
- Keine Task-, Transcript-, Audio- oder Modellinhalte in normalen Logs.
- `LocalizedError`-Texte von Cloud-Clients dürfen keine Response-Bodies enthalten.

Abnahme:

- Ein künstliches Secret in Transkript, Task und HTTP-Fehler erscheint nicht in stdout/NSLog/Audit.
- Audit bleibt weiterhin content-free.

### 3. Retention und Dateirechte definieren — P2

Betroffene Stellen:

- `AuditLog.swift`
- `SessionStore.swift`
- `ImageArtifacts.swift`
- `PaintADEPaths.swift`

Umsetzung:

- Audit-Rotation nach Größe oder Zeit einführen.
- Retention für alte Peer-Nachrichten und Memory festlegen.
- Bildartefakt-Verzeichnis explizit auf `0700` setzen; Dateien auf `0600` prüfen.
- Aufräumen darf niemals den aktuellen Workspace-Inhalt löschen.
- Retention in `docs/current-state.md` dokumentieren.

### 4. XCTest- und AppKit-E2E-Grundlage aufbauen — P2

**Audit-Befund (vor Umsetzung):**

- `swift build` und PaintADE-Selftest waren grün, aber `swift test` hatte kein
  Testziel und es gab keine GitHub-Actions-CI.
- Reale PTY-, Provider-, OAuth-, Mikrofon- und Fullscreen-Pfade sind weiterhin
  nicht automatisiert geprüft (bewusst).

**Umgesetzt (2026-08-06):**

- XCTest-Target `PaintADETests` (SafetyGate, Privacy/Retention, Runtime-
  Grenzen, PersistenceCoordinator).
- macOS-CI `.github/workflows/macos.yml` (Build, `swift test`, Selftests,
  Bundle-Lint).
- Manueller Live-Lauf in `docs/testing.md` dokumentiert.

### 5. Dokumentationsvertrag synchronisieren — P2

Betroffene Stellen:

- `README.md`
- `docs/current-state.md`
- `docs/first-session.md`
- `AGENTS.md`

Zu prüfen:

- README beschreibt Canvas-Navigation als aktiv, während der aktuelle Default sie einfriert.
- Spawn-Namen sind zwischen README, CLI und MCP uneinheitlich.
- Provider-MCP-Capabilities müssen nach Agent 2 eindeutig dokumentiert werden.
- Delivery-Receipt darf nicht als bloßes PTY-Wake beschrieben werden.

### 6. Große Controller strukturell aufteilen — P3

Erst nach Agent 1 und Agent 2 beginnen.

Zielaufteilung:

- `PeerService` für Peer-Nachrichten, Inbox und Memory
- `WorkspaceService` für Projekte, Karten und Anordnung
- `BridgeService` für Request-/Response-Transport
- `ProviderRuntimeService` für PTY-Readiness und Launch
- `VoiceToolRouter` für Grok-Tools und Confirmation-State
- `PersistenceCoordinator` für Debounce und Speichern

Wichtig:

- Keine fachliche Änderung nur durch den Refactor.
- Bestehende Status- und Capability-Verträge zuerst mit Tests absichern.
- Kleine, einzeln kompilierbare Schritte statt einer Komplettmigration.

## Nicht in diesem Paket

- Peer-CAS und Projektpfad-Fixes gehören zu Agent 1.
- Bridge-/Provider-/PTY-Runtime-Fixes gehören zu Agent 2.

---

# Gemeinsame Abschlusskriterien

Die Arbeit gilt erst als abgeschlossen, wenn:

- `swift build` erfolgreich ist.
- `./build_app.sh debug` erfolgreich ist, sofern App-Code geändert wurde.
- `PaintADE --selftest` ohne Fehler läuft.
- `PaintADEMCP --selftest` ohne Fehler läuft.
- Neue Tests die jeweils behobenen Regressionen abdecken.
- Kein Secret in Diff, Log, Audit oder Dokumentation landet.
- `git diff --check` sauber ist.
- Die drei Agents ihre Änderungen und verbleibenden Risiken separat dokumentieren.

## Abschlussverifikation (2026-08-06)

| Kriterium | Stand |
| --- | --- |
| `swift build` / `swift test` / beide Selftests / `build_app.sh debug` | grün |
| Agent 1 (Projektpfad, Peer-CAS, Inbox-Tx, Spawn-Rollback, SQLite) | umgesetzt |
| Agent 2 (Bridge-Lock, Capability, Qwen-Lease, Spawn-Vertrag, PTY, Grok) | umgesetzt |
| Agent 3 (SafetyGate post-rewrite, Logs, Retention, XCTest/CI, Docs) | umgesetzt |
| Agent 3 P3 (große Controller-Splits) | teilweise: `PersistenceCoordinator`; weitere Services offen |
| Restlücke | optional: automatisierter Spawn-Rollback-Test mit simulierter Persistenzstörung; manueller Live-Lauf laut `docs/testing.md` |

## Nachaudit und Nacharbeiten (2026-08-07)

Die erneute Prüfung der uncommitteten Arbeitskopie hat zusätzlich folgende
Grenzen gehärtet und mit XCTest abgedeckt:

- SessionStore-Queryfehler werden ebenso wie unbekannte Schema-Versionen
  fail-closed behandelt; Agenten- und Browserlayout werden in einer
  gemeinsamen Transaktion gespeichert.
- Projektbasis und Zielkomponenten verfolgen keine Symlinks; ein leerer, im
  fehlgeschlagenen Erstellungsversuch neu angelegter Ordner wird sicher
  bereinigt. Bildmanifeste lehnen Traversal-/Symlink-Dateien ab und werden vor
  Workspace-Kopien sanitisiert.
- OpenCode wird nur nach einer strukturellen JSON/JSONC-Prüfung als natives
  MCP markiert; Voice-/Grok-Bestätigungen verwenden stabile IDs mit TTL und
  blockieren konkurrierende Vorbereitungen.
- Qwen-TTS, Bridge- und MCP-Fehlerpfade geben keine HTTP-Response-Bodies,
  lokalen Pfade oder rohe Fehlertexte in normale Diagnostik weiter.

Die optionale echte AppKit-Fehlerfault-Injection für den Spawn-Rollback bleibt
bewusst als manueller Live-Check offen: Der Produktionspfad liefert bereits
ein explizites `rolledBack`/`partial`-Ergebnis mit stabiler Agent-ID, aber ein
isolierter Test müsste zusätzlich den vollständigen Fenster-/PTY-Lifecycle
simulieren. Dieser Rest ist kein stiller Erfolgspfad.
