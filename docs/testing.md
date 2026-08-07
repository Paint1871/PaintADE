# PaintADE – Test- und Privacy-Runbook

**Stand:** 2026-08-07. Kanonische Produktwahrheit: [`docs/current-state.md`](./current-state.md).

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

Erwartung (2026-08-07):

| Check | Ergebnis |
| --- | --- |
| `swift build` | grün |
| `swift test` | XCTest-Ziel `PaintADETests` grün (24 Fälle: SafetyGate, Privacy/Retention, Runtime-/Pfad-/Manifest-Grenzen, PersistenceCoordinator) |
| `PaintADE --selftest` | **64 passed, 0 failed** |
| `PaintADEMCP --selftest` | PASS (Peer-Toolvertrag, optionaler Spawn-Name, Preview, Limits) |
| Bundle | `build_app.sh debug` + `Info.plist`/Helfer-Lint |

Die macOS-GitHub-Action (`.github/workflows/macos.yml`) führt dieselben Schritte
aus und prüft zusätzlich `Info.plist`, die Bundle-Binaries und die mitgelieferten
Bridge-Helfer.

### Was die Tests abdecken

- **Selftest:** Peer-Statusmaschine und CAS/late-wake, transaktionaler Inbox-
  Pull, Projektpfad-Policy, fail-closed SQLite, Bridge-Autorität, Provider-
  Capability-Matrix, Bridge-Lock, Grok-Audio-Backpressure, PTY-Identität,
  Board-Kompatibilität, Layout-/Projekt-Scope — ohne echte OAuth/Mic-Session.
- **XCTest:** u. a. SafetyGate nach Rewrite, Audit-Rotation und Dateirechte,
  Peer-/Memory-Retention (nur terminale/alte Zeilen), Bridge zweite Instanz /
  CLI-Timeout, Qwen-Symlink- und Qwen/Gemini-Recovery-Leases, OpenCode-JSONC-
  Probe, Projektpfad-Symlinkgrenzen, Bildmanifest-Traversal/Symlinkschutz,
  PersistenceCoordinator-Debounce und atomarer Layout-Snapshot.

## Optionale Live-Prüfung

Provider-, PTY-, OAuth-, Mikrofon-, Fullscreen- und Grok-Realtime-Pfade sind
bewusst kein Pflicht-CI-Lauf. Sie benötigen lokale Provider-Anmeldungen bzw.
Systemrechte und werden manuell als Bundle geprüft:

1. `./build_app.sh debug && open PaintADE.app` ausführen.
2. Einen Agenten je konfiguriertem Provider öffnen und die Capability-Anzeige
   (`native-mcp`, `cli-fallback` oder `unavailable`) prüfen.
3. Eine Peer-Nachricht senden, im Zielagenten `paintade peer_inbox` ziehen und
   anschließend `paintade peer_complete` ausführen.
4. Optional: `paintade peer_spawn codex --task "…"` ohne Namen und mit Namen.
5. Fusion Voice und – falls OAuth/Mikrofon vorhanden – Grok Realtime starten,
   abbrechen und erneut starten; dabei Dock, Buddy, TTS-Unterdrückung und
   leere Bestätigungszustände nach Abbruch prüfen.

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
gelöscht.
