# Historisch: Orchestrator-Runs und Board-Autorisierung

> **Superseded (Stand 2026-08-06).** Dieses Dokument beschreibt den entfernten
> Claim-/Heavy-Run-/Orchestrator-Stack und den separaten Board-Pfad aus einer
> früheren Version. Es ist nur historische Sicherheits- und Designreferenz.
> Für die aktuelle Produktwahrheit gilt [`docs/current-state.md`](./current-state.md):
> Peer-Kommunikation ist rollenneutral, Inbox/Memory sind direkt nutzbar, und
> kein Agent muss zum Orchestrator gemacht werden.

> **Wichtig:** Alle folgenden Tabellen und Formulierungen sind ein eingefrorener
> historischer Snapshot. Besonders `heavyRunsEnabled`, `run *`, `next-task`,
> Claim-Gates und ein „Reaktivieren“ schwerer Runs beschreiben keinen gültigen
> aktuellen Pfad. Für die heutige Board-Kompatibilität siehe
> [`docs/board-runbook.md`](./board-runbook.md).

Stand: nach der Orchestrierungs-Runde (Run-Modell, Event-Spur, Bridge-Verben,
Run-Übersicht). Dieses Dokument beschreibt die Autorisierungsregeln, die
ehrlichen Sicherheitsgrenzen und den Skizzenpfad für echte Isolation.

## Historischer Snapshot: Board Orchestration (lightweight)

In diesem älteren Snapshot defaultete die Produkt-Orchestrierung auf den
leichten Board-Pfad. Schwere Runs (Claim/Ack, G1–G8, RunCenter-Tick/Nudge)
waren damals geparkt; im heutigen Main-Stand sind sie entfernt.

| Flag | Location | Default |
| --- | --- | --- |
| `heavyRunsEnabled` | `~/Library/Application Support/PaintADE/config.json` | **`false`** |

Für diesen historischen Snapshot galt bei `heavyRunsEnabled == false`:

| Surface | Behavior |
| --- | --- |
| Verbs | `paintade spawn / assign / result / collect / board` |
| Aliases | `paintade agent` → board spawn; `paintade task` → board assign |
| Heavy mutators | `run *`, `next-task`, `ack`, heavy `report`/`block` refused with German redirect |
| Tick | `boardCenter.refreshStale()` every 5s (no `runCenter.tick` / nudge) |
| UI | Run-Übersicht menu hidden; Arbeitsübersicht remains |
| Providers | Board spawn includes **qwen** and **grok** (no MCP preflight for card open) |

Die damalige Notiz „bei `heavyRunsEnabled == true` schwere Runs wiederherstellen“
ist heute nicht mehr gültig; Board-Verben bleiben nur als explizite
Kompatibilität bestehen.

Full design: `docs/lightweight-board-orchestration-design.md`.

### Board verbs im historischen Snapshot (short ACL)

| Verb | user | Lead (orchestrator title-bar) | Worker |
| --- | --- | --- | --- |
| spawn / assign / collect | ✅ | ✅ | ❌ |
| result | ✅ (override, origin=user) | ❌ forge | ✅ own assignment (CAS) |
| board | full | full | own row only |

Assignment delivery is **PTY envelope + board receipt** (90s fail-to-idle). Workers
report with `paintade result done|blocked|failed <assignmentId> "…"`. Collect never
synthesizes results.

## Autorisierungsmatrix (Bridge-Verben)

Identität wird **serverseitig** aus dem präsentierten Secret abgeleitet —
niemals aus behaupteten Request-Feldern. `agentID` im Request ist ein
unverbindlicher Anzeigehinweis; Abweichungen zur aufgelösten Identität werden
als `bridge.identity-mismatch` auditiert.

| Verb | user | Orchestrator (des Runs) | Worker | fremder Orchestrator | `.none` |
| --- | --- | --- | --- | --- | --- |
| run start / pause / resume | ✅ | ❌ | ❌ | ❌ | ❌ |
| run decide (Antwort) | ✅ | **❌ (Anti-Selbstfreigabe)** | ❌ | ❌ | ❌ |
| run ask / ask-cancel / plan / complete / failed / blocked / cancel | ✅ | ✅ (eigener Run) | ❌ | ❌ | ❌ |
| run list / status / events / release-list | ✅ alles | ✅ eigener Run | nur eigene Task-Ereignisse | ❌ | ❌ |
| task report / block / retry / cancel | ✅ | ✅ | nur **eigene** Ziel-Tasks (+ Claim-Gate für Worker, siehe unten) | nur eigene | ❌ |
| task ack (optional) | ✅ nur nach Worker-Pull | ✅ nur nach Worker-Pull | nur eigene + verifizierter Claim | — | ❌ |
| agent / task (Delegation) | ✅ | ✅ (mit Limits) | ❌ innerhalb eines Runs | — | ❌ |

### Claim-/Pull-Gate (zusätzlich zur Matrix)

`task report` / `block` / optionales `ack` prüfen **zwei** Stufen:

1. **ACL** (`BridgeACL.mayReport`) — wer darf diese Task-Zeile überhaupt anfassen.
2. **Claim** (`TaskClaimPolicy.mayAdvance`) — ob ein **Worker** die Zeile per
   `next_task` (Pull = Receipt) übernommen hat.

| Authority | report / block | optionales `ack` |
| --- | --- | --- |
| user | immer freigegeben (manuelle Intervention; kein MCP-Pull nötig) | nur wenn Ziel-Worker bereits verifiziert geclaimt hat (sonst report/block/cancel) |
| Orchestrator (Registry-Rolle) | immer freigegeben (Lead-Intervention) | wie user — kein Ack ohne Worker-Pull (verhindert `acknowledged` ohne Claim) |
| Worker (Ziel-Agent) | nur mit verifiziertem Inbox-Claim (`claimedByAgentID` + `claimedAt`) | dasselbe |
| `.none` / fremder Worker | verweigert | verweigert |

Ein Worker ohne Pull erhält einen Conflict („Zuerst paintade_next_task …“),
**nie** der User bei report/block. Optionales `ack` ohne vorherigen Pull wird
für alle Authorities verweigert — sonst entstünde `acknowledged` ohne Claim,
und der Worker könnte weder erneut pullen noch melden. Der Pull selbst setzt
Claim + `acknowledged`.

`.none` (kein/ungültiges Token) verweigert **alles** — die Umkehr der alten
„keine Identität = Benutzerrechte"-Regel. Ein Worker, der seine
Umgebungsvariablen entfernt, erhält dadurch keine höheren Rechte; der Aufruf
schlägt fehl.

## Harte Limits (App-erzwungen, kein TOCTOU)

Alle Prüfungen laufen im selben Main-Queue-Handler-Tick:

- `maxActiveRuns = 1` (harte Konstante in v1)
- Worker / Parallelität / Aufgaben pro Run (konfigurierbar, beim Start
  gesnapshottet — Config-Änderungen verschieben laufende Runs nie)
- Retries: pro Aufgabe + gesamt, binden **Agent**-Aufrufer; Benutzer-Retries
  bleiben manuell erlaubt (auditiert)
- Globale Spawn-Obergrenze: 12 Agent-Karten durch Agent-Aufrufe (auch ohne Run)
- Tiefe: binär im Run (nur der Orchestrator delegiert darin) + globaler
  numerischer Depth-Cap auf Agent-Ebene (serverseitig berechnet;
  Client-Felder werden ignoriert)
- Laufzeit (nur ungepausste Sekunden — Pause ist darum benutzer-exklusiv) +
  Ereignis-Overflow (1000/Run) als Runaway-Detektor
- Stall: Tasks ohne Bericht im Zeitfenster werden **durch den Choke-Point**
  gefailt (verifizierter Inbox-Pull / Claim zählt als Lebenszeichen; optionales
  `ack` allein ist nicht der Receipt)

## Vollständigkeits-Gate (G1–G8) — Provenienz, nicht Wahrheit

`run complete` wird ausschließlich von der App nach Prüfung geschrieben:

- G1 mindestens eine Aufgabe; G2 alle Pflichtaufgaben terminal
  (interrupted Pflichtaufgaben zählen als offen — ein Neustart kann keinen
  Erfolg waschen); G3 mindestens eine erledigte Aufgabe (alles stornieren
  ist kein Erfolg); G4 Stornierungen nur mit Grund; G5 alle Synthese-Felder
  sichtbar behauptet (leer nur als explizites „keine"/„-"); G6 Quellen ∈
  {Freigaben dieses Runs} ∪ {erledigte Tasks dieses Runs} — **erfundene IDs
  werden abgewiesen**; G7 keine offenen Entscheidungen; G8 innerhalb der
  Limits.

Wichtig und bewusst: die App prüft **Struktur und Provenienz**, nicht
Wahrheit. Eine Synthese mit korrekten Quellen-IDs und nicht-leeren Feldern
ist formal vollständig — ob die Inhalte stimmen, bleibt Verantwortung des
Orchestrators/Nutzers. „completed" ist ein App-Zustand nach Strukturprüfung;
Terminal-Text des Orchestrators bewirkt nichts.

## Same-User-Grenze (historische Referenz; aktuelle Kurzform in current-state)

Das Token-Modell trennt **Benutzer** und **veraltete Sitzungen**, nicht aber
einen bösartigen Prozess **desselben Logins**:

- `session.json` (User-Capability) ist same-user-lesbar (0600 = Besitzer).
  Ein Prozess desselben Benutzers kann ihn lesen und erhält User-Rechte.
- Die Agent-Tokens stecken in den PTY-Umgebungen; je macOS-Version/SIP/
  Entitlements sind fremde Prozessumgebungen per `ps eww` einsehbar oder
  nicht (auf 26.5 mit SIP gemessen: nicht). Das Restrisiko ist damit auf
  Cross-Agent-Spoofing begrenzt (nie User-Rechte) und wird durch
  `bridge.identity-mismatch` sichtbar.
- Die Mitigationen sind: Kappen (Limits), Revoke bei Karten-Schließung,
  Rotation bei App-Start, Audit-Spur. „Abgeleitete" Identität kann keine
  Rechte erhöhen.

Behaupte daher **keine harte Sicherheitsisolation zwischen Agenten**.

## Architekturpfad für echte Isolation (Skizze, nicht gebaut)

Für harte Isolation bräuchte es eine oder mehrere dieser Stufen:

1. **Sandbox-Profile pro Karte**: `sandbox-exec` mit Karten-eigenem Profil
   (eigener tmp-Bereich, kein Zugriff auf `session.json`/fremde Homes);
   PTYs starten darin. Nachteil: Provider-CLIs mit eigenen Caches/Logins
   brauchen freigegebene Pfade; Profilpflege pro Provider.
2. **Separate UIDs je Worker**: Worker-Prozesse unter eigenem UID; die App
   vermittelt Dateizugriff. Deutlich robuster, aber erheblicher
   Installationsaufwand (Helper, Berechtigungen).
3. **XPC-vermittelte User-Rechte**: die Bridge wird XPC-vermittelt;
   User-Rechte werden pro Anfrage explizit freigegeben (UI-Prompt), statt
   über eine lesbare Datei zu liegen; Run-scoped Tokens, die nie ein
   gemeinsames Home berühren.
4. **Kein geteiltes Home pro Run**: Run-Workspace-Verzeichnisse mit
   ACL-beschränktem Zugriff; Secrets bleiben außerhalb.

Keine dieser Stufen ist in v1 umgesetzt; die aktuelle Architektur ist darauf
ausgelegt, sie nachzurüsten, ohne das Protokoll zu brechen (Identität ist
bereits serverseitig abgeleitet, Limits und Audit existieren).

## Entfernte Run-Semantik (historische Referenz)

- **Pause** stoppt die Laufzeituhr und verweigert neue Arbeit des
  Orchestrators; **Worker-Reports laufen weiter** (ein finishender Worker ist
  keine Schleife). Benutzer-exklusiv, weil ein LLM seine eigene Deadline
  nicht anhalten dürfen soll.
- **Resume** rechnet den wahren Status aus den Fakten neu (offene
  Entscheidung → waiting, erschöpfte Blockaden → blocked, sonst running) und
  tippt die Recovery-Notiz mit den unterbrochenen Tasks („nichts davon wurde
  automatisch abgeschlossen").
- **Neustart** der App: aktive Runs → `suspended` (Resume benutzergesteuert),
  `paused` bleibt `paused` (explizite Benutzerabsicht überlebt den Absturz),
  terminale unverändert.
- **Cancel** storniert alle offenen Run-Tasks **mit Grund** über den
  Task-Choke-Point (G4 sieht ehrliche Stornierungen); bereits in eine CLI
  getippte Eingaben können nicht „zurückgetippt" werden (dokumentiert), und
  Provider-Prozesse werden nicht gekillt (bleibt Benutzeraktion).
