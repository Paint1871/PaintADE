# PaintADE – Orientierung für Agents

Dieses Dokument ist der schnelle Einstieg in die PaintADE-Codebasis. Es beschreibt, wo die wichtigsten Dinge liegen. Für das aktuell gültige Verhalten ist `PaintADE-mac/docs/current-state.md` maßgeblich; dieses Dokument ist eine Landkarte, kein Ersatz für die tieferen Spezifikationen.

## Empfohlene Lesereihenfolge

1. `AGENTS.md` – diese Übersicht.
2. `PaintADE-mac/docs/current-state.md` – aktuelle Produkt- und Betriebswahrheit.
3. `PaintADE-mac/docs/first-session.md` – aktueller Peer-first-Happy-Path für einen neuen Einstieg.
4. `PaintADE-mac/docs/testing.md` – Build, XCTest, Selftest, CI, Privacy/Retention.
5. `PaintADE-mac/HANDOFF.md` – ausführlicher Übergabestand; der Anfang ist aktuell, spätere Abschnitte sind teilweise Historie.
6. `README.md` – Produktüberblick und Einstieg in Build/Entwicklung.
7. `PaintADE-mac/docs/architecture.md` – Architektur und Verantwortungsbereiche.
8. `PaintADE-mac/VOICE-SETUP.md` – nur wenn Voice, Mikrofon oder TTS betroffen sind.
9. `PaintADE-mac/docs/runs.md` – historische Run-/Isolation-Referenz; aktuelle Regeln stehen in `PaintADE-mac/docs/current-state.md`.

## Grobe Projektstruktur

- `PaintADE-mac/` – die native macOS-App in Swift/AppKit.
- `PaintADE-mac/Package.swift` – Swift-Package-Manifest.
- `PaintADE-mac/Sources/PaintADE/main.swift` – App-Start und `--selftest`.
- `PaintADE-mac/Sources/PaintADE/AppDelegate.swift` – Lifecycle, Menüs, Fenster und zentrale Verdrahtung.
- `PaintADE-mac/Sources/PaintADE/WindowManager.swift` – Agent-Fenster, Layout und Workspace-Persistenz.
- `PaintADE-mac/Sources/PaintADE/AgentWindowController.swift` – Terminal-Karte, Chrome, Resize und Schließen.
- `PaintADE-mac/Sources/PaintADE/BrowserNavigation.swift` und `BrowserWindowController.swift` – URL-Validierung, HTML-Workspace-Previews und Browserkarten.
- `PaintADE-mac/Sources/PaintADE/AgentTerminalView.swift` – PTY-/Terminal-Start und Provider-Anbindung.
- `PaintADE-mac/Sources/PaintADE/DesktopBackground.swift` und `CanvasViewport.swift` – Fullscreen-Canvas, Space-Anker und Welt-/Kamerakoordinaten.
- `PaintADE-mac/Sources/PaintADE/CommandBarController.swift` – In-App-Command-Bar am unteren Rand.
- `PaintADE-mac/Sources/PaintADE/InputDispatch.swift` – modaler Feedback-Kanal
  für Text/Voice sowie session-only Command-Status; der sichtbare
  Feedback-Streifen ist im Command-Bar-Modul verdrahtet.
- `PaintADE-mac/Sources/PaintADE/CommandCenterPopup.swift` – integrierte Agent-/Command-Suche.
- `PaintADE-mac/Sources/PaintADE/HotKeyController.swift` – globale Tastenkürzel.
- `PaintADE-mac/Sources/PaintADE/GrokRealtimeVoice.swift` und `GrokTranscriber.swift` – Grok Realtime, Buddy, Voice-Oberfläche, Bild-Tray, Vorschau und den optionalen OAuth-STT-Pfad.
- `PaintADE-mac/Sources/PaintADE/ImageArtifacts.swift` – Bildannahme, Thumbnails, Drag-and-drop und feste Bildvorschau.
- `PaintADE-mac/Sources/PaintADE/PeerMessaging.swift`, `MCPIntegration.swift`, `BridgeServer.swift` und `BridgeAuthority.swift` – Peer-, MCP- und Bridge-Kommunikation.
- `PaintADE-mac/Sources/PaintADE/IntentParser.swift`, `IntentRouter.swift`, `FusionLane.swift` und `VoiceCoordinator.swift` – Voice-Eingabe, Intent-Erkennung und Weiterleitung.
- `PaintADE-mac/Sources/PaintADE/SessionStore.swift`, `PaintADEPaths.swift`, `WorkspaceActivityOverview.swift`, `PersistenceCoordinator.swift`, `ProjectPathPolicy.swift`, `StorageRetention.swift` und `AuditLog.swift` – Persistenz, Pfade, Peer-Aktivitäten, Save-Debounce, Retention und Auditdaten.
- `PaintADE-mac/Sources/PaintADE/SafeLogging.swift` – content-freie Diagnostik (`PAINTADE_DEBUG_DIAGNOSTICS=1` nur lokal).
- `PaintADE-mac/Sources/PaintADE/ProviderDelivery.swift` und `MCPIntegration.swift` – Provider-Launch, MCP-Capability und Workspace-Leases.
- `PaintADE-mac/Sources/PaintADE/BoardCenter.swift`, `BoardModel.swift` und `BoardOrchestration.swift` – explizite Board-Kompatibilität; Claim-/Heavy-Run-/Orchestrator-Stack ist entfernt.
- `PaintADE-mac/Tests/PaintADETests/` – XCTest-Ziel (Safety, Retention, Runtime-Grenzen, PersistenceCoordinator).
- `PaintADE-mac/Tools/paintade` – CLI-/Bridge-Client.
- `PaintADE-mac/build_app.sh` – App-Bundle bauen, signieren und Ressourcen kopieren.
- `PaintADE-mac/Assets/` – Wallpapers, UI-Texturen und Buddy-Sprites.
- `.github/workflows/macos.yml` – CI (Build, `swift test`, Selftests, Bundle-Lint).
- `PaintADE-mac/docs/` – Architektur, Audits, Runbooks und historische Design-/Implementierungsnotizen.

## Cross-platform port

The host-owned Tauri slice now runs on macOS, Linux and Windows. Swift in
`PaintADE-mac/` stays in-tree as reference. Design:
`PaintADE-all/docs/cross-platform-tauri-port.md`.

- `PaintADE-all/apps/desktop/` – Tauri 2 + React 19 + Vite (`@paintade/desktop`, app-id `com.paintade.desktop`)
- `PaintADE-all/crates/paintade-*` – Rust (`core`, `pty`, `bridge`, `acp`, `cli`, `mcp`)
- `PaintADE-all/packages/ui`, `PaintADE-all/packages/protocol` – shared TypeScript
- `PaintADE-all/Cargo.toml`, `PaintADE-all/pnpm-workspace.yaml`, `PaintADE-all/turbo.json`
- `.github/workflows/desktop.yml` – desktop checks (macOS/Linux/Windows)

Do not change `macos.yml` for port work unless a later PR says so. Do not open
the Swift `sessions.db` from Tauri by default.

## Aktuelle Produktregeln

- PaintADE shipped als Tauri-App auf macOS, Linux und Windows (`PaintADE-all/`); der Swift/AppKit-Stack in `PaintADE-mac/` bleibt die Verhaltensreferenz und wird nicht gelöscht.
- Die aktuelle Produktoberfläche ist English-only: Menüs, Onboarding, Karten,
  Command-Feedback, Bestätigungen, Voice-Prompts und TTS-Defaults verwenden
  Englisch. Deutsche Parser-/Sprachaliasse bleiben höchstens als unsichtbare
  Rückwärtskompatibilität erhalten.
- Das Settings-Panel startet mit einer `Overview` und gruppiert seine Navigation
  in `Setup`, `Workspace` und `App`: `Connections`, `Voice`, `Agent rights`,
  `Workspace`, `Shortcuts`, `App safety` und `Activity`. Die Overview erklärt
  aktuelle Betriebsart, TTS-/Providerkosten und die wählbaren Voice-Backends
  (Grok-OAuth oder OpenAI-/Groq-API-Key). Jede Seite zeigt einen kompakten Live-Status;
  `App safety` und `Agent rights` bleiben ausdrücklich getrennte Scopes.
  Settings ist über den Dock, **View → Settings…** und `⌘,` erreichbar und
  öffnet beim erneuten Anzeigen wieder die Overview. Die read-only Activity-
  Übersicht ist zusätzlich direkt über **View → Mission Control…** (`⌥⌘M`),
  die Command-Suche und **+** erreichbar. Mission Control hat zwei Tabs:
  Team und Notes. Das Panel ist verschiebbar, hat einen Close-Button und
  bleibt per `Esc` oder Klick außerhalb schließbar. Notes sind geteilte
  Workspace-Notizen mit lesbaren Titeln, einem Add-Feld und Löschen; der
  Text klappt nur nach einem Klick auf. Pin-UI, Related-Notes im Command-
  Feedback und der Sticky-Tab gehören nicht in dieses Overlay. Die Sticky
  Note bleibt ein eigenes Panel. Nutzer können Notizen in Mission Control
  oder mit „Remember: …“ anlegen. Memory/Progress/Notiz liegen in reservierten
  Shared-Memory-Keys und ändern weder den MCP-Server noch den
  User-/Voice-Direktpfad ins Terminal. VoiceOver erhält beschriftete Gruppen
  für reine Statuszeilen sowie fokussierbare Button-Zeilen für Agenten.
- Ein leerer Erststart öffnet ein versioniertes Onboarding statt automatisch
  zwei Provider-Karten anzulegen: PATH-Check, optionale Projektauswahl,
  Berechtigungsmodus, optionale Grok-Voice-Verbindung, Agent-Start, eine feste
  Beispiel-PeerMessage und ein expliziter Abschluss. Das Panel bleibt als
  modales Vordergrund-Panel im PaintADE-Space über den Karten verankert, passt
  sich an die reale Fullscreen-Höhe an und zeigt während einer Space-Transition
  keine leere Ghost-Fläche. Ein unterbrochener Ablauf wird beim nächsten Start
  nicht automatisch wiederholt; **View → Open onboarding again…** startet
  ihn bewusst erneut. Ein vorhandener Workspace wird direkt restauriert.
  Navigation und Session-IDs dürfen persistieren, Aufgaben- und Verlaufstext
  nicht.
- Text-only ist eine echte Erststart-Betriebsart: Neue Installationen starten
  ohne aktive Mikrofon-/Grok-Bedienelemente, Buddy und Sprachrückmeldungen;
  Control-Hold-to-Talk bleibt aus, bis Voice ausdrücklich eingeschaltet ist.
  Der Dock zeigt dabei einen gedimmten Mic-Schalter als einzige sichtbare
  Affordance — ein Klick darauf ist die ausdrückliche Aktivierung (persistiert
  `voiceInterfaceEnabled` und startet die Realtime-Session); Settings → Voice
  bleibt der gleichwertige Weg.
  Der Command-Dock bleibt vollständig typed nutzbar. Unter `Settings → Voice`
  werden Voice controls, Speech-to-Text-Pfad und TTS unabhängig voneinander
  aktiviert. Der STT-Pfad bietet `Auto`, `Grok STT` über die bestehende
  Grok-/SuperGrok-OAuth-Sitzung, `Groq Whisper` und `On-device`; die anderen
  Pfade bleiben erhalten. `Off` ist ein gültiger TTS-Modus und ein neu
  gespeicherter Groq-/DashScope-Key schaltet keinen Cloud-Sprachdienst
  automatisch um.
- Agentenkarten zeigen dauerhaft den erklärten Lifecycle und den letzten
  Peer-Auftrag als leisen, einzeiligen Metadatenlauf im Kartenkopf, direkt
  neben Provider, Capability und Berechtigungsmodus:
  `AGENT · STARTING/READY`, `TASK · CREATED/DELIVERED/IN PROGRESS/COMPLETE/ERROR`
  sowie konkrete CLI-, Workspace-, Timeout-, Peer- und Persistenzfehler. Die
  vollständige Ursache bleibt als Tooltip/Accessibility-Text verfügbar.
  Ein unerwarteter Provider-Exit bleibt als sichtbare `AGENT · ERROR`-Karte mit
  Exit-Ursache bestehen und wird nicht als User-Close oder Erfolg projiziert.
  `DELIVERED` gilt bei User/Voice nach dem PTY-Write des Auftragstexts;
  Agent-zu-Agent erst nach Inbox-Pull. Ein Inbox-Wakeup ist kein User-Auftrag.
  Übersicht, Fokus-Rail und Command-Suche verwenden dieselbe Statusprojektion.
  Der Provider-Handoff verwendet `exec`, reicht `TMPDIR` für interaktive CLIs
  weiter und erkennt provider-eigenes Readiness-Chrome; bei Grok gehört der
  stabile Build-Footer zum Ready-Beleg.
- Namenlose Provider-Agenten erhalten aus einem gemeinsamen Pool kurzer,
  englisch gut aussprechbarer PaintADE-Callsigns zuerst einen noch freien
  Basisnamen; nummerierte Varianten wie `Keno 2` sind erst der Fallback, wenn
  der gesamte Pool gleichzeitig belegt ist. Stable Agent-IDs bleiben davon
  unabhängig.
- Die Agent-Kommunikation ist peer-first und rollenneutral. Kein Agent muss automatisch Orchestrator sein, und es soll kein riesiger Manual-Prompt in jede Übergabe injiziert werden. **Board is compatibility only; peer is the product path.** Board-Lead-UI und CLI-Verben bleiben optional/legacy und werden nicht als Happy Path beworben.
- Agents und Grok Voice können über `paintade_preview` eine Ergebnis-Preview öffnen: genau eine `http`/`https`-URL oder ein relativer `.html`/`.htm`-Pfad im eigenen bzw. aktuellen Workspace; lokale Previews sind temporär und brauchen keine Task-ID.
- Die automatische Canvas-Anordnung behandelt Agenten- und Browserkarten gemeinsam. „Nur neue Karten“ vergibt für beide den nächsten Layout-Slot; „Automatisch“ ordnet beide beim Öffnen, Schließen und Wiederherstellen neu an. Der explizite Befehl „Fenster automatisch anordnen“ bleibt immer verfügbar.
- Projekte sind getrennte Canvas-Seiten: Beim Wechsel bleiben die laufenden Terminal-Controller und PTYs erhalten, sichtbar und anordnbar sind aber nur Terminalkarten des aktiven Projekts; Browserkarten bleiben als globale Workspace-Researchkarten erhalten. Benutzerseitig neue Terminals gehören zur aktuellen Projektmappe; delegierte Spawns behalten den Workspace ihres Quell-Agenten. Beim Zurückwechseln werden die vorherigen Karten und ihre Positionen wiederhergestellt. Karten ohne Workspace-Zuordnung gehören nur zur projektlosen Standardseite und werden auf ausgewählten Projektseiten ausgeblendet.
- Aufwecken und Zustellen sind getrennte Vorgänge. Für Nachrichten immer den aktuellen Inbox-/History-Vertrag aus `PaintADE-mac/docs/current-state.md` verwenden.
- Der Peer-Spawn-Vertrag verlangt nur den Provider: Name und Erstauftrag sind optional (`paintade peer_spawn codex --task "…" --thread <conversation_id>`); MCP, CLI und Grok verwenden denselben Vertrag. Ein Öffnen ohne ausdrücklichen Auftrag bleibt idle — keine Peer-Nachricht und kein Wake-up, bis jemand wirklich Arbeit zuteilt. Voice darf keinen Welcome- oder Inbox-Check erfinden. Ein Agent mit User-/Voice-Auftrag im eigenen Terminal bleibt für das Ergebnis verantwortlich, darf aber Peers holen, wenn die Arbeit einen anderen Provider, parallele Hilfe oder ausdrücklich weitere Agents braucht; den ganzen Auftrag abgeben und stillstehen bleibt verboten. Gefährliche User-/Voice-Erstaufträge werden erst nach Confirmation zugestellt; Agent-zu-Agent-Spawns bleiben ungegated.
- `peer_inbox` markiert einen Batch transaktional; ein verspäteter Wake-Fehler darf gelesene, laufende oder terminale Nachrichten nicht auf `queued` zurücksetzen. Statusänderungen werden per SQL-CAS gegen den beobachteten Status gesichert; ein CAS-Miss rollt den ganzen Batch zurück. Die User-CLI ist dabei ein nicht-konsumierender Workspace-Message-Dump; nur ein identitätsgebundener Agent-Pull bewegt seinen Inbox-Cursor.
- Ein Spawn mit Erstnachricht wird bei einem Persistenzfehler zurückgerollt. Nur wenn auch der Rollback nicht persistiert werden kann, wird ein expliziter Teilzustand mit stabiler Agent-ID und Retry-Hinweis ausgegeben.
- Projektordner werden als einzelne, validierte Komponenten unter `~/Documents/PaintADE-Projekte` angelegt. `.`, `..`, leere Namen, Separatoren und Control Characters werden abgelehnt; Basis- und Zielpfad-Symlinks werden nicht verfolgt, der real aufgelöste Pfad muss unter der Basis bleiben, und ein leerer neu erzeugter Ordner wird bei einem nachgelagerten Fehler sicher bereinigt.
- SQLite-Initialisierung sowie relevante Query-Fehler sind fail-closed; `busy_timeout` und ein gemeinsamer transaktionaler Layout-Snapshot für Agenten- und Browserkarten liefern Fehler an das UI zurück. Layout-Fehler werden als content-freies Feedback/Audit-Ereignis sichtbar gemacht.
- Command-Dock, Command-Suche und Fusion Voice laufen über denselben Ingress
  und einen flüchtigen `CommandFeedbackEntry` pro Befehl. Die ungerahmte
  Statuszeile oberhalb des Docks zeigt Routing, optionale Bestätigung,
  Zustellung/Inbox, Arbeit und Abschluss; Ablehnung und Ablauf bleiben als
  `cancelled` bzw. `expired` sichtbar. Grok-Realtime-Tools verwenden denselben
  Kanal und dieselbe ursprüngliche Zeile für Bestätigungen. Der aufgeklappte
  Verlauf nutzt eine zurückhaltende Pixel-Glass-Fläche; Eingabetext und Verlauf
  bleiben session-only und werden weder persistiert noch auditiert.
- User-, Dock- und Voice-Aufträge werden als Klartext ins Zielterminal
  geschrieben; die Sternschnuppe ist nur der sichtbare Hand-off. Die Inbox
  bleibt der Agent-zu-Agent-Pfad und ist kein Umweg für eine Aufgabe, die
  der Nutzer schon formuliert hat. Ein Agent darf sich nicht selbst
  `paintade_send`en — der Terminaltext ist bereits seine Arbeit.
- Fusion Voice, Grok Realtime und User-Bridge-Mutationen teilen einen einzigen
  20-Sekunden-Confirmation-Slot. Eine zweite gated Action wird abgelehnt;
  `Yes`/`No` und Ablauf aktualisieren dieselbe ursprüngliche Feedback-Zeile.
  Grok-`approved: true` ist kein User-Ja; Freigabe kommt nur über Dock oder
  abgeschlossenes Realtime-Transcript. Agent-zu-Agent-Peer-Sends und -Spawns
  über die Bridge bleiben bewusst ungegated.
- The bottom command field is also the single keyboard surface for command
  search: the dock search button and `⌥Space` focus it, suggestions grow
  upward from the dock, `Return` opens the selected result, `Tab` autocompletes,
  `⌘Return` sends raw text, and `Esc` closes suggestions and returns keyboard
  focus to the last agent without entering spotlight Focus mode. The suggestion
  panel remains attached to the dock and uses the active PaintADE workspace frame.
- Grok-Realtime-Transportfehler erscheinen zusätzlich als rote ERROR-Zeile im
  flüchtigen Command-Verlauf und mit konkreter Ursache am Voice-Dock; sie sind
  nicht nur im Terminal oder in versteckten Logs sichtbar.
- Voice-Backends sind in der Tauri-App pro Fähigkeit wählbar
  (`realtimeProvider`, `sttProvider`, `ttsEngine`): Realtime über Grok
  (Grok-/SuperGrok-OAuth) oder OpenAI (`gpt-realtime`, GA-Interface), Diktat
  über Grok STT, OpenAI (`gpt-4o-mini-transcribe`) oder Groq Whisper,
  Sprachausgabe über Grok oder OpenAI. OpenAI-/Groq-API-Keys liegen host-seitig
  in `voice-keys.json` (0600, getrennt von `config.json`) und werden nie an
  das Webview zurückgegeben — `voice_status` meldet nur ihr Vorhandensein.
  Grok bleibt Default. Die Swift-Referenz ist weiterhin Grok-only für Realtime;
  Fusion dort kann Grok STT, Groq Whisper oder lokale macOS-Spracherkennung
  verwenden.
- Grok-Realtime-Audio darf nur aus der aktuellen Laufzeitgeneration in eine
  laufende AVAudio-Engine eingeplant werden; beim Stop werden Player-Puffer
  synchron verworfen. Function-Call-Ausgaben werden als Batch gesammelt und
  erst nach dem weitgehenden Ablauf bereits eingeplanten Audios mit genau
  einem anschließenden `response.create` fortgesetzt.
- Grok Realtime sendet keine optionalen Keyterms im Session-Handshake, weil
  der aktuelle OAuth-Backendpfad größere Keyterm-Payloads ablehnt. Der
  separate Grok-STT-Pfad bleibt auf höchstens 30 kanonische Agenten-/Provider-
  begriffe begrenzt; das größere lokale Sprachglossar mit Aussprachevarianten
  bleibt auf lokale Erkennung und Transcript-Reparaturen beschränkt.
- Delegierte Agent-Fenster und Browserkarten gehören zum PaintADE-Workspace und müssen an dessen Space/Canvas gebunden bleiben, nicht an den normalen Hauptbildschirm.
- Der Voice-Buddy ist eine Workspace-Affordanz und darf weder Key- noch
  Main-Window werden; ein sichtbarer Hide-Schalter blendet ihn aus, ohne Voice-
  Controls oder Settings zu entfernen. Start/Stop-Zustände in Settings müssen
  dem echten Realtime-Laufzeitstatus entsprechen.
- Der In-App-Command-Dock, Feedback-Streifen, Launcher, Activity- und
  Settings-Panel sind ebenfalls Child-Windows des PaintADE-Hintergrunds. Sie
  dürfen keine `.stationary`-Semantik verwenden und dürfen beim Wechsel in
  eine andere App oder einen anderen Desktop nicht als Floating-Überrest auf
  dem normalen Homescreen stehen bleiben.
  Nach einem Space-/Fullscreen-Reorder werden Settings und Onboarding nach der
  Terminal-Reprojektion erneut als oberste PaintADE-Child-Windows geordnet,
  damit eine geöffnete Einstellungsfläche interaktiv bleibt.
- Fullscreen-/Fenstermodus ist ein serialisierter Übergang: Vor dem Eintritt wird
  der gültige normale Hintergrund-Frame gehalten, während AppKit die Space-
  Transition ausführt werden Kartenbewegungen nicht als Benutzer-Layout
  persistiert, und nach `didEnter`/`didExit` werden Agenten, Browserkarten,
  Overview-Proxies und Overlays einmal gegen den bestätigten Workspace neu
  projiziert. Schnelle Toggles werden koalesziert; ein abgelaufener Übergang
  fällt auf den tatsächlich beobachteten Modus zurück und darf keine alte
  Startup-Absicht wieder aktivieren.
  Beim Kaltstart fällt die Hintergrundfenster-Erzeugung bei fehlendem
  `NSScreen.main` auf den Mauszeiger-Screen bzw. den ersten verfügbaren Screen
  zurück, damit der Workspace nicht headless ohne Kartenrestaurierung bleibt.
- „Fokussiere <Agent>“ aktiviert den temporären Spotlight-Fokus: Das ausgewählte echte Terminal wird groß links gezeigt, die übrigen Agenten erscheinen rechts in einer schmalen, scrollbaren Namens-/Statusleiste ohne Terminal-Snapshots. Darunter stehen Browserkarten mit dezenter Abschnittstrennung in denselben klickbaren Zeilen; ein Klick wechselt die große Primärkarte zwischen Agent und Browser. `paintade_exit_focus` bzw. „Zeig wieder alle Agenten“ stellt das vorherige Layout wieder her.
- Nur nachweisbare Zustellung bzw. Ausführung als abgeschlossen melden; bei Unsicherheit Status und Beleg getrennt ausgeben.
- Providerkarten zeigen den expliziten MCP-Zustand `native-mcp`, `cli-fallback` oder `unavailable`; OpenCode wird nur nach einer strukturellen JSON/JSONC-Prüfung als nativ markiert, Gemini/Qwen zusätzlich nur mit verifizierter nativer Konfiguration, Workspace und Lease. Details der gemeinsamen Matrix stehen in `PaintADE-mac/docs/current-state.md`.
- Die Bridge ist pro PaintADE-Prozess single-instance-gesperrt; CLI/MCP-Aufrufe haben endliche Timeouts, Gemini-/Qwen-Leases sind symlink- und crashfest, PTY-Starts prüfen Workspace/Prozessidentität, und Grok Realtime begrenzt Audio sowie Handshake. MacOS Voice Processing/AEC wird versucht und bei inkompatibler Audio-Route automatisch übersprungen; der lokale Output-Gate verhindert auch im Fallback, dass die eigene Antwort als neuer Voice-Auftrag zurückläuft.
- Bridge-Requests werden vor dem JSON-Parsing owner-only und mit `O_NOFOLLOW` gelesen, auf 128 KiB begrenzt und bei Überschreitung verworfen; Responses sind auf 512 KiB begrenzt und werden bereits bei der app-seitigen JSON-Erzeugung mit einem 480-KiB-Payload-Budget abgebrochen. Symlink- oder dateiförmige Inbox-/Outbox-Pfade stoppen den Bridge-Start fail-closed; ein bloßer Mode-Enforcement-Fehler veröffentlicht keine User-Session. Der MCP-stdio-Reader begrenzt newline-delimited Request-Zeilen streaming-basiert, bevor eine überlange Zeile allokiert wird. Lokale Preview-Navigation bleibt auf den Workspace und HTML/HTM-Hauptdokumente beschränkt.
- Keine Secrets in Nachrichten, Logs oder Auditdaten. Zugangsdaten bleiben in lokaler Konfiguration, Keychain oder dem vorgesehenen OAuth-Store.
- Der SafetyGate klassifiziert nach einem optionalen Voice-Task-Rewrite den tatsächlich versendeten finalen Text; ein Rewrite ist keine Shell-Sandbox. Normale Logs bleiben content-free. Rohdiagnostik ist nur lokal über `PAINTADE_DEBUG_DIAGNOSTICS=1` erlaubt.
- Lokale Retention: `audit.jsonl` rotiert bei 1 MiB oder 30 Tagen und behält zwei Archive; terminale Peer-Nachrichten werden nach 90 Tagen, Memory nach 180 Tagen bereinigt. Der Store prüft Launch/Migration und danach alle 15 Minuten mit denselben `StorageRetention`-Konstanten. Peer-Bodies und Board-JSON sind dauerhafter Volltext; nur normale Logs/Auditdaten bleiben content-free. Bildartefakte liegen in einem `0700`-Verzeichnis mit `0600`-Dateien; Workspace-Kopien werden nicht aufgeräumt.
- Peer ist der aktuelle Kommunikationsvertrag. Der frühere Claim-/Heavy-Run-/Orchestrator-Stack ist entfernt; der explizite Board-Pfad bleibt nur als getrennte UI-/Workspace-Kompatibilität bestehen und ist kein MCP-Peer-Vertrag.
- Grok Realtime folgt beim Senden dem User-Direktpfad: die Aufgabe wird als `PeerMessage` gespeichert und als Klartext ins Terminal geschrieben. Die Voice-Inbox zeigt nur ungelesene, nicht-terminale Nachrichten an aktuell geöffnete Agent-IDs und liest keine Board-Kompatibilitätsdaten. Die Inbox-Antwort enthält zunächst nur Metadaten; Volltext braucht den expliziten Nachrichtenabruf.
- Die Voice-Speech-Bubble bleibt im Code vorhanden, ist in der aktuellen Oberfläche absichtlich verborgen. Buddy, Bild-Tray, Voice-Dock und `⌥⌘V` sind im neuen Text-only-Default ausgeblendet und erscheinen erst nach explizitem Voice-Opt-in; danach verwenden Buddy, Dock-Schalter und `⌥⌘V` denselben Start-/Stop-Toggle.
- Eine angenommene User-/Voice-Aufgabe zeigt als Präsentationsmoment einen blau-lilanen Neonpunkt mit leichter Sternschnuppen-Nachziehspur. Start ist der Buddy, wenn er sichtbar ist, sonst das Command-Dock. Im Fokusmodus führt die Spur zur sichtbaren Agentenzeile. Der Auftragstext steht danach im Terminal; `delivered` gilt nach diesem PTY-Write. Die Spur hängt nicht daran, dass der Buddy eingeblendet ist.
- Grok Voice kann Agents über `paintade_close_agent` schließen. Bei „schließ den/ihn/diesen Agenten“ darf der Name fehlen; dann gilt der zuletzt fokussierte bzw. der einzige offene Agent. Bestätigungsaktionen halten stabile IDs, verfallen nach 20 Sekunden und werden bei Realtime-Abbruch gelöscht. Im Standardmodus bleibt die explizite Bestätigung über `paintade_confirm_close` Pflicht.
- Grok Voice kann Browserkarten über `paintade_list_browsers` als Metadaten auflisten, über `paintade_focus_browser` fokussieren und über `paintade_close_browser` plus `paintade_confirm_close_browser` mit Bestätigung schließen. Seiteninhalt wird dabei nie an Voice übergeben; bei mehreren Karten braucht Voice eine stabile ID oder einen eindeutigen Titel.
- Bildfluss: Bild auf die PaintADE-Fläche ziehen → Buddy-Inventar; Thumbnail anklicken → Tray; doppelt klicken → feste Vorschau; Thumbnail in ein Agent-Terminal ziehen → Bildreferenz nur vorbereiten und den manuellen Prompt nicht absenden; ein ausdrücklicher Voice-Auftrag kann über `paintade_list_images`/`image_id` eine PeerMessage mit Bildreferenz senden; Thumbnail-X → gespeichertes Artefakt löschen. Kann der Terminal die manuelle Referenz nicht einfügen, meldet der Drop-Pfad den Fehler und nicht Erfolg. Manifest-Dateinamen werden als sichere Einzelkomponenten geprüft, Symlinks verworfen und Anzeigenamen vor Workspace-Kopien sanitisiert. Das Manifest ist auf 1 MiB/256 Einträge, ein Artefakt auf 25 MiB begrenzt; Voice-Aufträge schreiben nur workspace-relative Bildpfade.
- Fullscreen-, Fensteranker- und Resize-Logik nicht nebenbei ändern. Diese Bereiche hängen zusammen und müssen nach Swift-Änderungen mit Build/App-Test geprüft werden.

## Typische Befehle

```sh
cd /Users/lennox/Documents/PaintADE/PaintADE-mac
swift build
swift test
swift run PaintADE --selftest
swift run PaintADEMCP --selftest
./build_app.sh debug
open PaintADE.app
```

Für Voice, Mikrofon und globale Hotkeys die gebaute/signierte `PaintADE.app` testen, nicht nur `swift run`. Vor Änderungen:

```sh
git status -sb
git diff
```

Nach Swift-Änderungen mindestens Build, `swift test` und beide Selftests ausführen; nach UI- oder Asset-Änderungen zusätzlich das App-Bundle bauen und die Oberfläche starten. Details und manuelle Live-Checks: `PaintADE-mac/docs/testing.md`.

Portable PTY / ConPTY (Tauri):

```sh
cargo test -p paintade-pty
cargo fmt
pnpm typecheck
pnpm --filter @paintade/desktop tauri dev
```

## Suchkarte nach Aufgabe

- Unix PTY / Windows ConPTY / xterm: `PaintADE-all/crates/paintade-pty/`, `PaintADE-all/apps/desktop/src/XtermView.tsx`, `PaintADE-all/apps/desktop/src-tauri/src/pty_host.rs`.
- Browserkarten / In-App-Research (Tauri): `PaintADE-all/apps/desktop/src/BrowserCard.tsx`, `PaintADE-all/apps/desktop/src/browserNav.ts`, `browser_view_*` in `PaintADE-all/apps/desktop/src-tauri/src/host.rs` (host-owned child webviews, `unstable` feature).
- MCP, Peer-Zustellung, Inbox und Bridges: `PaintADE-mac/docs/current-state.md`, der aktuelle Anfang von `PaintADE-mac/HANDOFF.md`, `PeerMessaging.swift`, `MCPIntegration.swift`, `BridgeServer.swift`, `BridgeAuthority.swift`, `ProviderDelivery.swift` (historisches Audit: `PaintADE-mac/docs/mcp-voice-audit-2026-08-01.md`).
- Grok Voice, OAuth, STT und TTS: `PaintADE-mac/docs/grok-realtime-voice.md`, `PaintADE-mac/VOICE-SETUP.md`, `GrokRealtimeVoice.swift`, `GrokTranscriber.swift`, `VoiceCoordinator.swift`, `GrokTTS.swift`; die Grok-App-Tools enthalten außerdem `paintade_preview`.
- Visuals, Fullscreen und Fenster: `DesktopBackground.swift`, `CanvasViewport.swift`, `Theme.swift`, `AgentWindowController.swift`, `Windows.swift`, `WindowManager.swift` (`FocusLayout`), `FocusAgentRail.swift`, `CanvasOverviewProxy.swift`, `CommandBarController.swift`, `CommandCenterPopup.swift`, `SettingsPanel.swift`, `GrokRealtimeVoice.swift`, `Assets/`.
- Peer-Kommunikation, Board-Kompatibilität und Handoffs: `PaintADE-mac/docs/current-state.md`, `PeerMessaging.swift`, `BridgeServer.swift`, `BoardCenter.swift`, `BoardModel.swift`, `BoardOrchestration.swift`.
- Voice-Parser und Sicherheit: `IntentParser.swift`, `IntentRouter.swift`, `FusionLane.swift`, `SpeechVocabulary.swift`, `Phonetics.swift`, `TaskRewriter.swift`, `SafetyGate.swift`, `ConfirmationCoordinator.swift`, `SafeLogging.swift`.
- Persistenz und Nachvollziehbarkeit: `SessionStore.swift`, `PaintADEPaths.swift`, `ProjectPathPolicy.swift`, `PersistenceCoordinator.swift`, `StorageRetention.swift`, `WorkspaceActivityOverview.swift`, `AuditLog.swift`.
- Mission Control, Memory-Browser, Progress und Sticky Note: `WorkspaceDesk.swift`, `ActivityOverviewPanel.swift`, `StickyNotePanel.swift`, `WindowManager.swift`; kein MCP- oder Inbox-Vertrag.
- Tests und CI: `PaintADE-mac/docs/testing.md`, `SelfTest.swift`, `Tests/PaintADETests/`, `.github/workflows/macos.yml`.

## Branch- und Arbeitsregeln

- `main` ist der zentrale Integrations- und Arbeitsstand mit der vollständigen aktuellen Codebasis; die letzten Pushes laufen dort auf.
- `release` ist der bestätigte Snapshot für freigegebene Änderungen und wird bewusst von `main` fortgeschrieben.
- Aufgabenbezogene Branches dürfen kurzzeitig entstehen und werden nach dem Merge entfernt. Einen Branch oder eine `develop`-Linie nicht voraussetzen, sondern die tatsächlichen Refs prüfen.
- Vor Branchwechseln oder Merges den Status prüfen und lokale Änderungen nicht überschreiben.
- `codex/desktop-command-center` ist eine abweichende historische Entwicklungsroute. Nicht ohne bewusste Konfliktauflösung mergen.
- `PaintADE-mac/docs/gauntlet-loop-racing-game-prompt.md` ist ein bewusst ausgeklammertes Nutzerartefakt. Nicht ändern, nicht zur Arbeit zählen und nicht versehentlich committen.

## Wichtiger Hinweis zur Dokumentation

Bei Änderungen an Kommunikationsvertrag, Voice, Window-Management, Bildfluss, Safety/Retention oder Branch-Workflow zuerst `PaintADE-mac/docs/current-state.md` und anschließend dieses Dokument sowie bei Bedarf `PaintADE-mac/docs/testing.md` aktualisieren. Historische Audits und alte Handoffs dürfen nicht stillschweigend als aktuelle Implementierungsanleitung verwendet werden.
