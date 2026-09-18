# PaintADE – Test- und Privacy-Runbook

**Stand:** 2026-09-16. Kanonische Produktwahrheit: [`docs/current-state.md`](./current-state.md).

## Automatische Prüfung

Im Projektverzeichnis `PaintADE-mac/` laufen die app-freien Vertrags- und
Zustandstests mit:

```bash
swift build
swift test
swift run PaintADE --selftest
swift run PaintADEMCP --selftest
./build_app.sh debug
PaintADE.app/Contents/MacOS/PaintADE --selftest
```

Erwartung (2026-08-13):

| Check | Ergebnis |
| --- | --- |
| `swift build` | grün |
| `swift test` | XCTest-Ziel `PaintADETests` grün (inkl. Workspace-Desk/Progress/Sticky-Memory und Mission-Control-Parser; Provider-Exit-Projektion, Grok-Readiness, Missing-CLI-Erkennung, Bridge-Response-Budget, Bridge-Request-Framing, symlink-sicherer Bridge-Start, lokale Preview-Grenzen, Speech-Input-Optionen, Grok-Confirm ohne Modell-Selbstfreigabe, Voice-Metadata ohne Body und newest-first Peer-Load) |
| `PaintADE --selftest` | **90 passed, 0 failed** |
| `PaintADEMCP --selftest` | PASS (Peer-Toolvertrag, bounded stdio-Request-Reader, optionaler Spawn-Name, `conversation_id`/`--thread`, Preview, Limits) |
| `swift build -Xswiftc -warn-concurrency` | grün; bekannte Swift-6-Migrationswarnungen in bestehenden AppKit-/Formatter-Stellen bleiben separat offen |
| Bundle | `build_app.sh debug` + `Info.plist`/Helfer-Lint |

Die macOS-GitHub-Action (`.github/workflows/macos.yml`) führt dieselben Schritte
aus und prüft zusätzlich `Info.plist`, die Bundle-Binaries und die mitgelieferten
Bridge-Helfer.

Tauri portable PTY (`crates/paintade-pty`, Unix PTY and Windows ConPTY):

```bash
cargo test -p paintade-pty
pnpm typecheck
```

Live cards: `pnpm --filter @paintade/desktop tauri dev` on macOS, Linux or
Windows. The renderer attaches to host-owned sessions; `pty_spawn` and
`pty_close` are intentionally not public invoke commands. Windows uses a
direct provider root through ConPTY and a Job Object through `portable-pty`.
Manual browser check: open a research card for a real `https` site, drag and
resize it, use back/forward/reload and the address bar, and confirm the page
stays inside the card, `window.open`/`target=_blank` do not spawn windows,
file:/custom schemes are refused, the stored URL follows in-page navigation,
and the page parks (not closes) while the close confirmation, project dialog,
onboarding or settings are open.

Desktop workspace checks:

```bash
cargo test --workspace --exclude paintade-desktop
cargo check -p paintade-desktop
pnpm typecheck
pnpm --filter @paintade/desktop build

# Tauri package (also builds and bundles paintade / paintade-mcp helpers)
pnpm --filter @paintade/desktop prepare:tauri
pnpm --filter @paintade/desktop tauri build --debug --bundles app
```

### Was die Tests abdecken

- **Selftest:** Peer-Statusmaschine und CAS/late-wake, transaktionaler Inbox-
  Pull, Projektpfad-Policy, fail-closed SQLite, Bridge-Autorität, Provider-
  Capability-Matrix, Bridge-Lock, Grok-Audio-Backpressure, Grok-Output-Gate
  und Grok-Tool-Batch,
  PTY-Identität,
  Board-Kompatibilität, Command-Feedback-Lifecycle, SafetyGate-Parität und
  den gemeinsamen Confirmation-Slot mit 20-Sekunden-Ablauf, Voice-Close-
  Target-Auflösung (Fokus/Sole-Open) sowie Layout-/Projekt-Scope — ohne
  echte OAuth/Mic-Session.
- **XCTest:** u. a. SafetyGate nach Rewrite, Audit-Rotation und Dateirechte,
  Peer-/Memory-Retention (nur terminale/alte Zeilen), Bridge zweite Instanz /
  CLI-Timeout, bounded Bridge-Responses, fehlgeschlagenen Request-Konsum,
  symlink-sicheren Inbox-/Outbox-Start, Qwen-Symlink- und Qwen/Gemini-Recovery-Leases, OpenCode-JSONC-
  Probe, Projektpfad-Symlinkgrenzen, Bildmanifest-Traversal/Symlinkschutz,
  PersistenceCoordinator-Debounce, atomarer Layout-Snapshot und die gemeinsame
  Command-Feedback-Zustandsfolge für Text, Fusion Voice und Bestätigungen.
  `ConfirmationCoordinatorTests` prüfen die Isolation von Fusion/Grok und den
  20-Sekunden-Expiry-Callback; `SafetyGateTests` prüfen die Parität des
  unrewritten Grok-/User-Mutationshelfers mit der Fusion-Gate-API.
  Zusätzlich prüfen `FullscreenTransitionTests` das Koaleszieren schneller
  Toggles, die bounded Recovery nach einem fehlenden AppKit-Callback und die
  sichere Rückkehr-/Clamp-Geometrie des normalen Hintergrundfensters.
  Zusätzlich prüft `OnboardingTests` den Fresh-vs.-Restore-Entscheid, die
  siebenstufige Navigation mit Berechtigungs-/Voice-/Abschluss-Schritt,
  rückwärts kompatible Setup-Defaults, den versionierten Navigationszustand
  und den direkten Provider-PATH-Check ohne Shell-Aufruf.
  `ProviderReadinessTests` halten realistische Codex-/Claude-/Grok-/OpenCode-Chrome
  sowie negative Prosa-/Markdown-Fälle fest. `BoardCompatibilityTests` prüfen
  Result-CAS, Delivery-Abandon, Close-Abandon und die Lead-Wake-Cap; Board
  bleibt dabei ausdrücklich Compatibility-only. `PeerMessagingTests` prüfen
  späte Wake-Fehler, transaktionalen Batch-Pull, Status-CAS und idempotentes
  Speichern. `IntentParserTests` decken englische Send/Focus/Close-/Incomplete-
  und Smalltalk-Fälle, Fuzzy-/Phonetic-Namen und die explizite Board-Refusal-
  Route ab. `CanvasNavigationTests` prüfen Roundtrip/Identity-Geometrie, ohne
  die standardmäßig ausgeschaltete Navigation zu aktivieren.
  `RuntimeBoundaryTests` öffnen außerdem eine Upgrade-Datenbank mit einer
  historischen Tabelle und prüfen, dass der aktive Store sie weder liest noch
  schreibt oder löscht. `GrokVoiceCloseTargetTests` pinnen die konservative
  Close-Auflösung für Agenten und Browserkarten (expliziter Name/ID, Fokus,
  Sole-Open, kein Mehrdeutigkeits-Rate).

## Optionale Live-Prüfung

Provider-, PTY-, OAuth-, Mikrofon-, Fullscreen- und Grok-Realtime-Pfade sind
bewusst kein Pflicht-CI-Lauf. Sie benötigen lokale Provider-Anmeldungen bzw.
Systemrechte und werden manuell als Bundle geprüft:

1. `./build_app.sh debug && open PaintADE.app` ausführen.
2. Bei einer frischen lokalen Session prüfen, dass das Onboarding ohne
   automatisch erzeugte Agenten erscheint; Provider-CLI auswählen, Projekt
   optional anlegen/öffnen, Berechtigungsmodus festlegen, **Text only** wählen
   oder Voice bewusst aktivieren, Agent starten und die Beispiel-PeerMessage
   bis zum belegbaren Status verfolgen. Im Text-only-Modus dürfen Buddy,
   Mikrofon-/Grok-Dock und TTS nicht sichtbar bzw. hörbar werden; unter
   Settings → Voice muss Voice später explizit aktivierbar sein. Nach der
   eingereihten Nachricht muss ein eigener Abschlussbildschirm erscheinen.
3. Settings über den Dock, **View → Settings…** und `⌘,` öffnen. Die
   **Overview** muss aktuelle Betriebsart, TTS, OAuth/API-Key-Zustände sowie
   die Wege Text-only, on-device, optionale Cloud-Sprache, Grok Realtime und
   die noch nicht verdrahtete GPT-/API-Key-Realtime anzeigen. Unter **Voice**
   muss `Stop` im Idle-Zustand deaktiviert sein; bei aktivem Realtime darf
   `Start Voice` nicht erneut starten. Ein abgelaufener Grok-OAuth-Status muss
   **Reconnect Grok OAuth** anbieten. Wenn der Buddy sichtbar ist, darf er
   beim Restaurieren nicht den Terminal-Fokus übernehmen; **Hide Voice Buddy**
   muss ihn ausblenden, während Voice controls in Dock und Settings erhalten
   bleiben. **Activity** muss Inline-Zählungen zeigen, bevor die vollständige
   read-only Übersicht geöffnet wird; die Übersicht muss sich mit `Esc` oder
   einem Klick außerhalb schließen lassen und ihre Zeilen in VoiceOver
   beschriftet ausgeben.
   Unter **Voice → Speech to text** müssen `Auto`, `Grok STT`, `Groq Whisper`
   und `On-device` als getrennte Auswahl erscheinen. Mit einer verbundenen
   Grok-OAuth-Sitzung `Grok STT` wählen und einen ungefährlichen Fusion-Befehl
   sprechen; nach einem absichtlichen Transport-/Sessionfehler muss der
   dokumentierte Groq-/macOS-Fallback greifen. Die Auswahl `Groq Whisper`
   darf dadurch nicht verschwinden.
4. Einen Agenten je konfiguriertem Provider öffnen und die Capability-Anzeige
   (`native-mcp`, `cli-fallback` oder `unavailable`) prüfen. Bei Claude und
   Codex zusätzlich den echten Handshake prüfen: `/mcp` in der Provider-Karte
   muss `paintade` als verbunden mit den zehn Peer-Tools zeigen — ein
   `failed (0 tools)` bedeutet, dass die `--env-file`-Identität das
   stdio-Kind nicht erreicht hat. Die Datei liegt dabei als
   `<bridge>/mcp-env/<agent-id>` mit 0600 und verschwindet beim Schließen
   der Karte wieder.
5. Eine User-/Dock-Nachricht senden und prüfen, dass der Auftragstext im
   Zielterminal steht und der Kartenkopf nach dem PTY-Write `DELIVERED`
   zeigt, nicht nur eine Inbox-Wakeup-Zeile. Bei Voice muss die
   Sternschnuppe zur Zielkarte laufen. Agent-zu-Agent weiter über
   `paintade peer_inbox` / `paintade peer_complete` prüfen. Als User-Shell
   zusätzlich prüfen, dass `paintade peer_inbox` ein nicht-konsumierender
   Workspace-Dump ist. Board-Verben nur als expliziten Compatibility-Check
   verwenden.
6. Optional: `paintade peer_spawn codex --task "…"` ohne Namen und mit Namen;
   zusätzlich einen `--thread <conversation_id>`-Spawn prüfen. Mehrere
   namenlose Spawns müssen zunächst unterschiedliche freie Callsigns verwenden;
   eine Variante wie `Keno 2` erscheint erst nach Ausschöpfung des Pools. Ein
   gefährlicher User-Erstauftrag muss als idle Agent erscheinen und erst nach
   Confirmation in die Inbox geschrieben werden; Agent-zu-Agent-Spawns bleiben
   ungegated. Ein Öffnen ohne `--task` oder ohne ausdrücklich zugeteilte
   Arbeit darf keine Wake-up-Zeile und keine Inbox-Nachricht erzeugen.
   Ein User- oder Voice-Auftrag muss als Klartext im Zielterminal stehen,
   nicht als Inbox-Wakeup.
7. Nach explizitem Voice-Opt-in Fusion Voice und – falls OAuth/Mikrofon
   vorhanden – Grok Realtime starten,
   abbrechen und erneut starten; dabei Dock, Buddy, TTS-Unterdrückung und
   leere Bestätigungszustände nach Abbruch prüfen. Einen absichtlichen Voice-
   Verbindungsfehler muss der Command-Verlauf als rote `ERROR`-Zeile mit
   Ursache zeigen.
8. Für denselben ungefährlichen Befehl einmal im Text-Dock und einmal über
   Fusion Voice auslösen. Die Statuszeile muss jeweils mit `CHECKING` beginnen;
   bei einer Peer-Nachricht folgen `DELIVERING`/`QUEUED`, später
   `DELIVERED`, `WORKING` und erst nach einem nachweisbaren Peer-Abschluss
   `COMPLETE`. Provider- und Voice-Entscheidungen dürfen die Vordergrundkarte
   nicht hinter Terminalfenster verlieren; bei einer Fullscreen-Transition
   darf keine leere Ghost-Fläche am Rand erscheinen. Die Antwort auf eine
   Sicherheitsfrage darf keine zweite
   Verlaufzeile erzeugen.
9. Den Moduswechsel mit mindestens einer Agentenkarte, einer Browserkarte und
   sichtbarem Dock prüfen: im Fenstermodus Größe/Position merken, in den
   Vollbildmodus wechseln, wieder zurückkehren und danach erneut in den
   Vollbildmodus wechseln. Die Karten müssen sichtbar, ansprechbar und an
   derselben Canvas-Position bleiben; während des Wechsels darf kein Overlay
   auf einem anderen Monitor erscheinen. Zu einer anderen App bzw. auf den
   normalen Desktop wechseln: In-App-Dock und Feedback-Streifen dürfen dort
   nicht als Floating-Überrest sichtbar bleiben; beim Zurückkehren müssen sie
   wieder in PaintADE sitzen. Bei geöffneter Settings- oder Onboarding-Fläche
   muss die jeweilige Oberfläche nach dem Space-Wechsel weiterhin über den
   Terminalkarten liegen und bedienbar sein. Den Toggle während der Animation
   zweimal schnell auslösen und prüfen, dass nur der finale Zielmodus zählt.
   Zusätzlich einmal mit aktivem Fokusmodus und einmal mit einer Canvas-
   Übersicht unterhalb der Overview-Schwelle prüfen.
   Die Canvas-Navigation bleibt im Produktstand standardmäßig aus; ein
   Navigationstest ist nur mit bewusst gesetztem Experiment-Flag zulässig.
10. Die integrierte Command-Suche prüfen: Suchbutton oder `⌥Space` öffnen und
   fokussieren dasselbe Dock-Feld; beim Tippen muss die Vorschlagsfläche direkt
   darüber wachsen. Mit Pfeilen bzw. Hover selektieren, mit `Tab` ergänzen,
   mit `Return` den Treffer ausführen, mit `⌘Return` denselben Text als freien
   Command senden und mit `Esc` schließen. Danach muss das Dock sichtbar und
   der Command-Feedback-Eintrag erhalten bleiben.
11. Im Grok-Realtime-Pfad `paintade_send`, einen gefährlichen optionalen
   Erstauftrag und eine bestätigungspflichtige Close-Aktion prüfen. Die
   ursprüngliche `GROK VOICE`-Zeile muss sich von
   `CONFIRMATION` zu `CANCELLED`/`COMPLETE` bzw. zur Peer-Zustellung bewegen;
   nach 20 Sekunden muss sie `EXPIRED` zeigen. Der Buddy-Effekt ist nur der
   App-seitige Hand-off und kein Zustellbeleg.
12. Den Bildfluss getrennt prüfen: Bild auf die Canvas-Fläche ziehen, aus dem
   Buddy in ein Agent-Terminal ziehen und kontrollieren, dass nur eine nicht
   absendende `Bildreferenz` im Composer erscheint, keine neue PeerMessage bzw.
   kein Peer-Wakeup entsteht und der Nutzer den Prompt selbst mit Return senden
   kann. Danach über Grok Voice `paintade_list_images` und einen ausdrücklichen
   `paintade_send` mit `image_id` prüfen; erst dieser Voice-Auftrag darf die
   Bildreferenz mit einer PeerMessage versenden.

Dieser Lauf darf nur mit Testdaten erfolgen. Zugangsdaten werden aus der
lokalen Provider-/OAuth-Konfiguration gelesen und weder in Testargumente noch
in Logs, Audit oder Dokumentation kopiert.

## Logs und lokale Retention

Normale Logs enthalten keine Transkripte, Aufgaben, Audiodaten,
Modellantworten oder HTTP-Response-Bodies. Für eine ausschließlich lokale,
kurzlebige Diagnose kann `PAINTADE_DEBUG_DIAGNOSTICS=1` gesetzt werden; die
Ausgabe darf danach nicht geteilt werden.

PaintADE rotiert `audit.jsonl` bei 1 MiB oder nach 30 Tagen und behält zwei
owner-only Archive. Terminale Peer-Nachrichten werden nach 90 Tagen entfernt,
Memory-Einträge nach 180 Tagen. Nicht-terminale Peer-Nachrichten bleiben
erhalten. Das Bildartefakt-Verzeichnis ist `0700`, seine Dateien sind `0600`;
gelieferte Kopien im aktuellen Workspace werden von dieser Retention niemals
gelöscht. PeerMessage-Bodies und Board-Assignment-/Result-JSON sind dagegen
bewusst dauerhafter Volltext innerhalb ihrer jeweiligen Limits; content-free
gilt für normale Logs und Auditdaten. Der Store bereinigt beim Launch und
danach leise alle 15 Minuten mit denselben Konstanten aus `StorageRetention`.
