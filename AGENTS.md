# PaintADE – Orientierung für Agents

Dieses Dokument ist der schnelle Einstieg in die PaintADE-Codebasis. Es beschreibt, wo die wichtigsten Dinge liegen. Für das aktuell gültige Verhalten ist `docs/current-state.md` maßgeblich; dieses Dokument ist eine Landkarte, kein Ersatz für die tieferen Spezifikationen.

## Empfohlene Lesereihenfolge

1. `AGENTS.md` – diese Übersicht.
2. `docs/current-state.md` – aktuelle Produkt- und Betriebswahrheit.
3. `docs/first-session.md` – aktueller Peer-first-Happy-Path für einen neuen Einstieg.
4. `HANDOFF.md` – ausführlicher Übergabestand; der Anfang ist aktuell, spätere Abschnitte sind teilweise Historie.
5. `README.md` – Produktüberblick und Einstieg in Build/Entwicklung.
6. `docs/architecture.md` – Architektur und Verantwortungsbereiche.
7. `PaintADE-mac/VOICE-SETUP.md` – nur wenn Voice, Mikrofon oder TTS betroffen sind.
8. `docs/runs.md` – historische Run-/Isolation-Referenz; aktuelle Regeln stehen in `docs/current-state.md`.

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
- `PaintADE-mac/Sources/PaintADE/GrokRealtimeVoice.swift` – Grok Realtime, Buddy, Voice-Oberfläche, Bild-Tray und Vorschau.
- `PaintADE-mac/Sources/PaintADE/ImageArtifacts.swift` – Bildannahme, Thumbnails, Drag-and-drop und feste Bildvorschau.
- `PaintADE-mac/Sources/PaintADE/PeerMessaging.swift`, `MCPIntegration.swift`, `BridgeServer.swift` und `BridgeAuthority.swift` – Peer-, MCP- und Bridge-Kommunikation.
- `PaintADE-mac/Sources/PaintADE/IntentParser.swift`, `IntentRouter.swift`, `FusionLane.swift` und `VoiceCoordinator.swift` – Voice-Eingabe, Intent-Erkennung und Weiterleitung.
- `PaintADE-mac/Sources/PaintADE/SessionStore.swift`, `PaintADEPaths.swift`, `WorkspaceActivityOverview.swift` und `AuditLog.swift` – Persistenz, Pfade, Peer-Aktivitäten und Auditdaten.
- `PaintADE-mac/Sources/PaintADE/BoardCenter.swift`, `BoardModel.swift` und `BoardOrchestration.swift` – explizite Board-Kompatibilität; Claim-/Heavy-Run-/Orchestrator-Stack ist entfernt.
- `PaintADE-mac/Tools/paintade` – CLI-/Bridge-Client.
- `PaintADE-mac/build_app.sh` – App-Bundle bauen, signieren und Ressourcen kopieren.
- `PaintADE-mac/Assets/` – Wallpapers, UI-Texturen und Buddy-Sprites.
- `docs/` – Architektur, Audits, Runbooks und historische Design-/Implementierungsnotizen.

## Aktuelle Produktregeln

- PaintADE ist eine native macOS-App; der aktive Stack ist Swift/AppKit.
- Die Agent-Kommunikation ist peer-first und rollenneutral. Kein Agent muss automatisch Orchestrator sein, und es soll kein riesiger Manual-Prompt in jede Übergabe injiziert werden.
- Agents und Grok Voice können über `paintade_preview` eine Ergebnis-Preview öffnen: genau eine `http`/`https`-URL oder ein relativer `.html`/`.htm`-Pfad im eigenen bzw. aktuellen Workspace; lokale Previews sind temporär und brauchen keine Task-ID.
- Die automatische Canvas-Anordnung behandelt Agenten- und Browserkarten gemeinsam. „Nur neue Karten“ vergibt für beide den nächsten Layout-Slot; „Automatisch“ ordnet beide beim Öffnen, Schließen und Wiederherstellen neu an. Der explizite Befehl „Fenster automatisch anordnen“ bleibt immer verfügbar.
- Projekte sind getrennte Canvas-Seiten: Beim Wechsel bleiben die laufenden Terminal-Controller und PTYs erhalten, sichtbar und anordnbar sind aber nur Terminalkarten des aktiven Projekts; Browserkarten bleiben als globale Workspace-Researchkarten erhalten. Benutzerseitig neue Terminals gehören zur aktuellen Projektmappe; delegierte Spawns behalten den Workspace ihres Quell-Agenten. Beim Zurückwechseln werden die vorherigen Karten und ihre Positionen wiederhergestellt. Karten ohne Workspace-Zuordnung gehören nur zur projektlosen Standardseite und werden auf ausgewählten Projektseiten ausgeblendet.
- Aufwecken und Zustellen sind getrennte Vorgänge. Für Nachrichten immer den aktuellen Inbox-/History-Vertrag aus `docs/current-state.md` verwenden.
- Text aus dem unteren Command-Dock und der Command-Suche läuft durch denselben
  `FeedbackChannel` wie Fusion Voice. Eine kleine, ungerahmte Statuszeile oberhalb
  des Docks zeigt Routing, Bestätigung, Peer-Inbox, Zustellung/Arbeit und
  Abschluss; der aufgeklappte Verlauf nutzt eine zurückhaltende Pixel-Glass-Fläche.
  Eingabetext und Verlauf bleiben session-only und werden weder persistiert noch
  auditiert.
- Delegierte Agent-Fenster und Browserkarten gehören zum PaintADE-Workspace und müssen an dessen Space/Canvas gebunden bleiben, nicht an den normalen Hauptbildschirm.
- „Fokussiere <Agent>“ aktiviert den temporären Spotlight-Fokus: Das ausgewählte echte Terminal wird groß links gezeigt, die übrigen Agenten erscheinen rechts in einer schmalen, scrollbaren Namens-/Statusleiste ohne Terminal-Snapshots. Darunter stehen Browserkarten mit dezenter Abschnittstrennung in denselben klickbaren Zeilen; ein Klick wechselt die große Primärkarte zwischen Agent und Browser. `paintade_exit_focus` bzw. „Zeig wieder alle Agenten“ stellt das vorherige Layout wieder her.
- Nur nachweisbare Zustellung bzw. Ausführung als abgeschlossen melden; bei Unsicherheit Status und Beleg getrennt ausgeben.
- Keine Secrets in Nachrichten, Logs oder Auditdaten. Zugangsdaten bleiben in lokaler Konfiguration, Keychain oder dem vorgesehenen OAuth-Store.
- Peer ist der aktuelle Kommunikationsvertrag. Der frühere Claim-/Heavy-Run-/Orchestrator-Stack ist entfernt; der explizite Board-Pfad bleibt nur als getrennte UI-/Workspace-Kompatibilität bestehen und ist kein MCP-Peer-Vertrag.
- Grok Realtime folgt beim Senden, beim optionalen Erstauftrag eines Spawns und bei der Voice-Inbox dem aktuellen Peer-first-MCP-Vertrag: Nachrichten laufen als `PeerMessage`; die Voice-Inbox zeigt nur ungelesene, nicht-terminale Nachrichten an aktuell geöffnete Agent-IDs und liest keine Board-Kompatibilitätsdaten.
- Die Voice-Speech-Bubble bleibt im Code vorhanden, ist in der aktuellen Oberfläche aber absichtlich verborgen. Buddy und Bild-Tray bleiben sichtbar; der untere Command-Dock zeigt den Grok-Realtime-Zustand separat. Buddy, Dock-Schalter und `⌥⌘V` müssen denselben Start-/Stop-Toggle verwenden.
- Eine angenommene Grok-Voice-Aufgabe zeigt als Präsentationsmoment einen blau-lilanen Neonpunkt mit leichter Sternschnuppen-Nachziehspur vom Buddy zum Ziel; im Fokusmodus führt die Spur zur sichtbaren Agentenzeile. Das ist kein Zustellbeleg — dafür gilt weiterhin der separate Delivery-Receipt.
- Grok Voice kann Agents über `paintade_close_agent` schließen. Bei „schließ den/ihn/diesen Agenten“ darf der Name fehlen; dann gilt der zuletzt fokussierte bzw. der einzige offene Agent. Im Standardmodus bleibt die explizite Bestätigung über `paintade_confirm_close` Pflicht.
- Grok Voice kann Browserkarten über `paintade_list_browsers` als Metadaten auflisten, über `paintade_focus_browser` fokussieren und über `paintade_close_browser` plus `paintade_confirm_close_browser` mit Bestätigung schließen. Seiteninhalt wird dabei nie an Voice übergeben; bei mehreren Karten braucht Voice eine stabile ID oder einen eindeutigen Titel.
- Bildfluss: Bild auf die PaintADE-Fläche ziehen → Buddy-Inventar; Thumbnail anklicken → Tray; doppelt klicken → feste Vorschau; Thumbnail in ein Agent-Terminal ziehen → Übergabe; Thumbnail-X → gespeichertes Artefakt löschen.
- Fullscreen-, Fensteranker- und Resize-Logik nicht nebenbei ändern. Diese Bereiche hängen zusammen und müssen nach Swift-Änderungen mit Build/App-Test geprüft werden.

## Typische Befehle

```sh
cd /Users/lennox/Documents/PaintADE/PaintADE-mac
swift build
swift run PaintADE --selftest
./build_app.sh debug
open PaintADE.app
```

Für Voice, Mikrofon und globale Hotkeys die gebaute/signierte `PaintADE.app` testen, nicht nur `swift run`. Vor Änderungen:

```sh
git status -sb
git diff
```

Nach Swift-Änderungen mindestens Build und Selftest ausführen; nach UI- oder Asset-Änderungen zusätzlich das App-Bundle bauen und die Oberfläche starten.

## Suchkarte nach Aufgabe

- MCP, Peer-Zustellung, Inbox und Bridges: `docs/current-state.md`, der aktuelle Anfang von `HANDOFF.md`, `docs/mcp-voice-audit-2026-08-01.md`, `PeerMessaging.swift`, `MCPIntegration.swift`, `BridgeServer.swift`, `BridgeAuthority.swift`.
- Grok Voice, OAuth, STT und TTS: `docs/grok-realtime-voice.md`, `PaintADE-mac/VOICE-SETUP.md`, `GrokRealtimeVoice.swift`, `VoiceCoordinator.swift`, `GrokTTS.swift`; die Grok-App-Tools enthalten außerdem `paintade_preview`.
- Visuals, Fullscreen und Fenster: `DesktopBackground.swift`, `CanvasViewport.swift`, `Theme.swift`, `AgentWindowController.swift`, `Windows.swift`, `WindowManager.swift` (`FocusLayout`), `FocusAgentRail.swift`, `CanvasOverviewProxy.swift`, `CommandBarController.swift`, `CommandCenterPopup.swift`, `SettingsPanel.swift`, `GrokRealtimeVoice.swift`, `Assets/`.
- Peer-Kommunikation, Board-Kompatibilität und Handoffs: `docs/current-state.md`, `PeerMessaging.swift`, `BridgeServer.swift`, `BoardCenter.swift`, `BoardModel.swift`, `BoardOrchestration.swift`.
- Voice-Parser und Sicherheit: `IntentParser.swift`, `IntentRouter.swift`, `FusionLane.swift`, `SpeechVocabulary.swift`, `Phonetics.swift`, `TaskRewriter.swift`, `SafetyGate.swift`.
- Persistenz und Nachvollziehbarkeit: `SessionStore.swift`, `PaintADEPaths.swift`, `WorkspaceActivityOverview.swift`, `AuditLog.swift`.

## Branch- und Arbeitsregeln

- `main` ist der zentrale Integrations- und Arbeitsstand mit der vollständigen aktuellen Codebasis; die letzten Pushes laufen dort auf.
- `release` ist der bestätigte Snapshot für freigegebene Änderungen und wird bewusst von `main` fortgeschrieben.
- Aufgabenbezogene Branches dürfen kurzzeitig entstehen und werden nach dem Merge entfernt. Einen Branch oder eine `develop`-Linie nicht voraussetzen, sondern die tatsächlichen Refs prüfen.
- Vor Branchwechseln oder Merges den Status prüfen und lokale Änderungen nicht überschreiben.
- `codex/desktop-command-center` ist eine abweichende historische Entwicklungsroute. Nicht ohne bewusste Konfliktauflösung mergen.
- `docs/gauntlet-loop-racing-game-prompt.md` ist ein bewusst ausgeklammertes Nutzerartefakt. Nicht ändern, nicht zur Arbeit zählen und nicht versehentlich committen.

## Wichtiger Hinweis zur Dokumentation

Bei Änderungen an Kommunikationsvertrag, Voice, Window-Management, Bildfluss oder Branch-Workflow zuerst `docs/current-state.md` und anschließend dieses Dokument aktualisieren. Historische Audits und alte Handoffs dürfen nicht stillschweigend als aktuelle Implementierungsanleitung verwendet werden.
