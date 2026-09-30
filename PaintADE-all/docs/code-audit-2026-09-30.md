# PaintADE-all — Code-Audit (Folgeaudit)

**Audit-Datum:** 30. September 2026
**Snapshot:** `52fdf86` (`main`, aktuell)
**Basis:** [code-audit-2026-09-24.md](code-audit-2026-09-24.md) (Snapshot `b3cdac4`)
**Arbeitsbaum:** außerhalb des Git-Roots unverändert; das Audit-Dokument selbst ist neu
**Prüfungsart:** read-only Folgeschwerpunkt-Audit — Deltas seit `b3cdac4` (~5.500 Zeilen in 47 Dateien), Verifikation, Re-Prüfung der Alt-Findings

---

## Executive Summary

Seit dem letzten Audit sind die meisten P0/P1-Quellcode-Findings der Basisprüfung **nachweislich geschlossen** — mit Regressionstests. Der Workspace bleibt trotzdem **nicht release-reif**:

1. CI läuft weiterhin wegen des GitHub-Billing-Problems nicht (REL-01, unverändert).
2. Der Updater-Feed ist weiterhin anonym 404 (REL-02, unverändert).
3. Zwei echte P1-Code-Findings aus dem Basisaudit sind noch offen: CONF-01 (Confirmation-Zwei-Lock-Race) und FS-04 (Renderer-Pfad-Freiheit).
4. Neue Codebereiche (Hold-Key-Poller, STT, Single-Connection-Store, Devin-Readiness) sind überwiegend solide, bringen aber neue kleinere Befunde mit (UA-01 bis UA-06).

**Verifikation (lokal, macOS):** 372 Rust-Tests, 192 Frontend-Tests, fmt/clippy `-D warnings`/Typecheck/`pnpm audit` — alles grün.

---

## 1. Verifikation

| Prüfung | Ergebnis |
|---|---:|
| `cargo fmt --all -- --check` | bestanden |
| `cargo clippy --workspace --all-targets --locked -- -D warnings` | bestanden |
| `cargo test --workspace --locked` | **372 bestanden**, 0 failed, 1 ignored |
| `pnpm typecheck` | bestanden (3/3 Tasks) |
| `pnpm test` | **192 bestanden** (protocol 2, ui 12, desktop 178) |
| `pnpm audit --prod --audit-level high` | keine bekannten Produktionslücken |
| GitHub-CI (`36641000121`, `36641000108` vom 29.09.) | **fehlgeschlagen vor Start** — Billing |

### Nicht ausgeführt

- Live-Tests auf Linux/Windows; ConPTY-/Junction-/ACL-Laufzeittests
- macOS-Bundle-/Notarization-Flow; tauri-driver-E2E
- `cargo audit` (kein Gate, wie im Basisaudit)

---

## 2. Release- und CI-Blocker (Re-Prüfung)

### REL-01 — CI-Verifikation weiterhin nicht vorhanden (P0, unverändert)

Alle Läufe der letzten 24 h scheitern vor dem ersten Schritt:

> The job was not started because recent account payments have failed or your spending limit needs to be increased.

**Empfehlung:** Unverändert — Billing reparieren und die Matrix als Merge-Gate wiederherstellen. Bis dahin ist der lokale `--locked`-Lauf die einzige Verifikation.

### REL-02 — Updater-Feed weiterhin 404 (P0, unverändert)

`https://github.com/Paint1871/PaintADE/releases/latest/download/latest.json` liefert weiterhin anonym `404` (live geprüft am 30.09.). Es existieren weiterhin keine `desktop-v*`-Tags. Ein installierter Client kann nicht aktualisieren.

### REL-03 — Release-Job-Härtung weitgehend umgesetzt (P1 → Restarbeiten)

Das Workflow-Review zeigt seit dem Basisaudit:

- ✅ Release-Job hängt an `needs: [desktop, e2e]`, nur `desktop-v*`-Tags
- ✅ Top-Level `permissions: contents: read`; Release-Job hebt gezielt auf `contents: write`
- ✅ `persist-credentials: false` überall

Offen (unverändert aus REL-05):

- ❌ Actions weiterhin über mutable Tags (`actions/checkout@v4`, `tauri-apps/tauri-action@v0`, `dtolnay/rust-toolchain@stable`)
- ❌ Kein SHA-Pinning, keine Environment-Approval für die Signatur-Secrets
- ❌ Keine Apple-Notarization-/Windows-Signatur-Konfiguration

### REL-04 — MSRV korrigiert (geschlossen)

`[workspace.package] rust-version = "1.89"` — entspricht nun der höchste Abhängigkeitsanforderung (`notify-rust`). `rust-toolchain.toml`/`.node-version` existieren weiterhin nicht; CI fährt `stable` und `node 22` → Risikorest: Werkzeugdrift, kein Fehler.

### Neue Beobachtung: Release-Job-Zukunftsaufgabe

Das Workflow-Upgrade auf `ubuntu-26` (Migration `ubuntu-latest` ab 19.10.2026, Runner-Image-Announcement im Log) ist rechtzeitig zu testen.

---

## 3. Status der Basis-Findings

### Geschlossen (mit Regressionstests verifiziert)

| Finding | Status | Nachweis |
|---|---|---|
| **AUTH-01** User-origin im Agent-Inbox | ✅ geschlossen | `peer.rs::after_inbox_pull` verlangt jetzt `sender_agent_id.is_some()`; `PeerMessageQuery::agent_origin_only` filtert in SQL |
| **AUTH-03** Token bleibt nach Exit gültig | ✅ weitgehend geschlossen | `on_exit` und `LaunchState::Failed`-Pfad rufen `bridge_registry.revoke()`; `spawn_seq`-Generation verhindert Cross-Spawn-Widerruf; alte Registry-Mappings werden bei jedem Revoke entfernt |
| **CONF-02** UI/Voice-Confirmation-Drift | ✅ erheblich verbessert | `voice_spawn` meldet den Awaiting-Confirmation-Zustand synchron zurück; `paintade_confirm_spawn` kann nur abbrechen („Never approve“); Expiry-Event trägt Handle |
| **DB-01** Leere/defekte SQLite-Datei | ✅ geschlossen | `open_inner` failt geschlossen bei fehlendem `SQLite format 3\0`-Header und lässt die Datei unberührt |
| **DB-05** Retentionfehler als leerer Erfolg | ✅ geschlossen | `prune_expired_data` gibt `Result<RetentionReport, StoreError>` zurück |
| **DB-06** Memory-Filter nach LIMIT | ✅ geschlossen | `visible_to_agent`/`exclude_reserved` in `PeerMemoryQuery` → SQL-Filter vor LIMIT; neuer Integrationstest mit 205 fremden Rows |
| **DB-07** Reserved-Key-Umgehung | ✅ geschlossen | `exclude_reserved` greift auch für exakte `key=`-Fetches (getestet) |
| **FS-01** FIFO blockiert Bridge-Sweep | ✅ geschlossen | `O_NONBLOCK` auf allen `open`-Pfaden; `S_IFREG`-Prüfung nach `fstat`; `write_restricted` entfernt Nicht-Regular-Files |
| **PTY-04** Control-Bytes im Task-Body | ✅ geschlossen | `deliver_programmatic` lehnt Control-Zeichen im Payload ab (einzelnes Trailing-CR ausgenommen); Queue-Grenze bleibt char-basiert (siehe UA-02) |
| **PTY-05** Prozessidentität zu schwach | ✅ geschlossen | `terminate_tree` mit High-res `start`-Zeit (µs-String), `is_direct_child`-Fallback |
| **PTY-08** Alte Events kontaminieren neue Sessions | ✅ geschlossen | `spawn_seq` in Status- und Exit-Callbacks; stale Events ändern weder Card noch Token |
| **PTY-10** Unbegrenztes `join()` | ✅ geschlossen | Reader-Drain über `mpsc::Receiver` + 2 s `DRAIN_GRACE`; Timeout-Pfad detached die Reader bewusst |
| **UI-09** PTT ohne Voice global registriert | ✅ geschlossen | Binding läuft hostseitig pro Slot; Host lehnt Kollisionen (`ptt == dictate`) ab; config-Validierung erzwingt die Invariante |
| **WT-01** Ignored Files beim Prune | ✅ geschlossen | `ignored_files_keep_reason` hält Checkout mit `!!`/`??`-Daten zurück; Test mit `.env` und ignoriertem Build-Dir |
| **WT-03** `.git/info/exclude`-Symlink | ✅ geschlossen | `ensure_excluded` verweigert Nicht-Regular-Files (Test mit Symlink auf Opferdatei) |
| **REL-04** MSRV | ✅ geschlossen (siehe oben) | `rust-version = "1.89"` |
| **HOST-10** `queued` als „delivered“ | ✅ geschlossen | `delivery_result_text(status)` unterscheidet queued/delivered/failed |
| **VOICE-04** Voice-Args stillschweigend verworfen | ✅ geschlossen | `clean()`-Pfade antworten mit expliziten Fehlermeldungen statt stiller `null` |

### Weiter offen (aus dem Basisaudit)

| Finding | Schwere | Status 30.09. |
|---|---|---|
| **CONF-01** Confirmation-Zwei-Lock-Race | P1 | **offen** — siehe unten |
| **FS-04 / HOST-01 / HOST-09** Renderer-Pfad-Freiheit | P1 | **offen** — siehe unten |
| **AUTH-02** Same-UID-Authority | P1 (Design) | offen — Bridge-Token liegt weiterhin in `session.json`; Architekturentscheidung steht aus |
| **REL-01/02** CI-Billing, Updater-Feed | P0 | unverändert blockierend |
| **REL-05** SHA-Pinning | P1 | offen |
| **WT-02/04/05** Worktree-Symlink/Interprocess/Failed-Spawn-Rollback | P1/P2 | offen (nur WT-01/WT-03 gefixt) |
| **FS-02/03** Lock-Unlink-Race, Parent-Symlinks | P1 | offen |
| **FS-05/06** TOCTOU nach `canonicalize`, Windows-Ancestors | P1/P2 | offen |
| **FS-07 / RES-02** Bridge-Quotas, Replay-Bindung | P2 | offen (neu: Slow-Hook verbessert die Observability, aber es bleibt ein Limit-freier Sweep) |
| **DB-02** Windows-ACL | P1 | offen (`restrict_file_mode` bleibt Unix-only) |
| **DB-03/04** Pfad-Prüfung/Öffnung getrennt; Lock nach Store-Open | P2 | offen |
| **PTY-01/02/03/06/07/09** Failed-State, Close/Queue-Race, Child-Reap, Job-Object-Timing, Doppelt-Auflösung, Kontingente | P1/P2 | offen — einzige Änderung: `deliver_programmatic` prüft jetzt `failed` vor Accept (reduziert PTY-01-Angriffsfläche teilweise) |
| **HOST-03** Preview-Bearer in Bridge-/Voice-Listen | P2 | offen |
| **HOST-04/06** Voice-Tool-Worker nach Stop | P2 | **verbessert, offen** — `RealtimeSession.stop()` nimmt jetzt `cancel` + `task.abort()` mit; ein hart laufender `handle_voice_tool` (z. B. Spawn) wird dennoch erst am nächsten Await-Punkt gestoppt |
| **HOST-05** Stale Live-Snapshot | P2 | offen |
| **HOST-07** Preview-Asset-404, attach-Fehler | P2 | offen (Preview-CSP jetzt dokumentiert; relative Assets weiterhin nicht auflösbar) |
| **UI-01/02** Editor-Drafts, Save/Load-Race | P1 | offen (keine Änderung an EditorView sichtbar) |
| **UI-03** Fokus-/Ziel-Drift | P1 | offen (Structure unverändert) |
| **UI-04** Config-Whole-Document-Writes | P1 | offen |
| **UI-05** Snapshot-Ordering | P1/P2 | offen |
| **UI-06** Windows-Dateidrop-Quoting | P1 | **offen, konkretisiert** — `shellQuote` ist POSIX-only; unter cmd.exe verletzen `&`, `%`, `!` weiterhin |
| **UI-07** Fuzzy-Ties | P1 | offen — `closestName` nimmt weiterhin strikt `distance < best` (erstes Minimum gewinnt) |
| **UI-08** Onboarding-Fire-and-Forget | P2 | offen |
| **UI-10/11** A11y, Browser-UX | P2/P3 | offen |
| **VOICE-01** OAuth-Issuer-Pinning | P2 | offen (Auth-Reads weiterhin `fs::read` vor dem Limit) |
| **VOICE-02/03** Unbounded Queues/Bodies | P2 | teilweise — STT-Clip jetzt auf 60 s begrenzt; Transcript-/Audio-Queues unverändert unbounded |
| **RES-01** Unbounded Allocations | P2 | teilweise — Wallpaper weiterhin Full-Read vor dem 24-MiB-Check; Preview `fs::read` unbounded; PTY-Input-Byte-Budget fehlt |

---

## 4. Offene P1 im Detail (Stand 30.09.)

### CONF-01 — Confirmation-Zwei-Lock-Race (P1, offen)

`host.rs::confirm()` (Zeilen ~2748–2790): Handle-Abgleich und `take()` laufen in **zwei getrennten `pending`-Locks**; `arm_send` (~2637) belegt `confirmation`-Lock und `pending`-Lock nacheinander. Das Interleaving aus dem Basisaudit (confirm(A) prüft → A expiriert → B wird eingetragen → take() nimmt B → clear(A) ignoriert) bleibt möglich.

**Warum das 30.09. relevanter ist:** Voice-Spawn-Confirmation ist jetzt synchron, aber `pending` kennt nur EIN Slot. Ein Voice-`paintade_confirm_spawn` kann dasselbe Slot-Modell nicht schützen, das zwei quasi-gleichzeitige Arms verschiedener Owner (User-UI vs. Voice-Worker) durchläuft.

**Fix-Vorschlag (unverändert):** Slot + Pending-Action in einem atomaren State (`Mutex<ConfirmationState>` mit Handle, Generation, Action); `confirm()` prüft-und-nimmt in einem Lock; `arm_*` respektiert dieselbe Struktur. Regressionstest mit konkurrierendem Expire + Re-Arm.

### FS-04 — Renderer kann beliebige Pfade lesen/schreiben (P1, offen)

- `export_transcript` (`host.rs:6663`): `std::fs::write(PathBuf::from(path.trim()), text)` — freier Renderer-Pfad, kein Picker-Nachweis, kein Root-Constraint.
- `wallpaper_import`/`wallpaper_data` (`host.rs:7075`, `~970`): beliebiger Renderer-Read-Pfad → Data-URL.
- `import_wallpaper`: Full-Read vor dem 24-MiB-Limit (RES-01-Schnittstelle).

Solange der Main-Renderer kompromittierbar ist (Third-Party-Webviews, Research-Cards), bleiben alle drei Commands eine Exfiltrations-/Überschreib-Linie. Fix aus dem Basisaudit steht: nativer Host-Picker, capability-basierte Einmaltokens, no-follow/handle-basiertes I/O.

---

## 5. Neue Befunde (seit `b3cdac4`)

### UA-01 — Hold-Key-Poller: Binding-Verlust bei Initialisierung (P2)

`holdkey.rs::set_binding` startet den Poll-Thread einmalig; `state.app` wird bei jedem `set_binding` aktualisiert, `thread_started` aber nie zurückgesetzt. Wenn der allererste `set_binding`-Aufruf **vor** `app.run()` mit einem noch nicht laufenden AppHandle kommt und der Thread vor dem ersten Poll stirbt (Join-Fehler wird mit `.ok()` verworfen), bleiben alle Slots still — PTT und Dictate ohne Diagnose.

**Fix:** Thread-Start-Ergebnis protokollieren; bei `Err` `thread_started` zurücksetzen und beim nächsten `set_binding` erneut versuchen; Poison-Errors loggen statt `.ok()`.

### UA-02 — PTY-Programmatic-Queue zählt Zeichen, nicht Bytes (P2, Rest aus PTY-04)

`MAX_PROGRAMMATIC_CHARS = 32_000` begrenzt Zeichen, nicht Sum-Bytes pro Flush-Fenster. Ein `deliver_programmatic`-Strom (Peer-Broadcasts) mit Multibyte-Bodies kann weiterhin das OS-PTY-Buffer-Fenster füllen, bevor der Writer dran ist. Der neue Control-Char-Filter reduziert die Missbrauchsfläche deutlich; das Byte-Budget bleibt trotzdem die richtige Grenze.

### UA-03 — `replace_case_insensitive` ist ASCII-Kaninchen (P3)

`stt.rs::replace_case_insensitive` lowercase via `to_lowercase()`, aber `find` auf Bytes kann bei Unicode-Nadeln (z. B. „öffne“ mit U+00F6) den Cursor auf ein Nicht-Char-Boundary setzen → `&text[cursor..start]` kann panicken, wenn `from`/`to` unterschiedliche Char-Längen haben. In der Praxis sind alle aktuellen Nadeln ASCII-klar; jede zukünftige nicht-ASCII-Erweiterung ist ein Panic-Risiko.

**Fix:** Char-Indices via `char_indices` verwenden oder auf `str::replacen`/Casefold-Vergleich umstellen.

### UA-04 — Devin-Readiness: Hartcodierte deutschlastige Hints (P3)

`readiness.rs` erkennt Devin-Idle-Chrome über exakte englische Phrasen („type @ to mention files“, „ask devin to build features“). Devin-CLI-Sprachwechsel oder minor Versionierung brechen die Erkennung still. `has_blocking_dialog` ist robuster (Glyph-/Muster-Basis), aber die Composer-Erkennung ist fragil.

**Fix:** Mindestens einen Fallback über generische Prompt-Regex plus eine Telemetrie, wenn `devin_hint` eine Session lang nicht mehr feuert.

### UA-05 — Single-Connection-Store: Reconnect-Wettlauf mit `close()` (P3)

`with_conn!` reconnectet bei `conn.is_none()`; `SessionStore::close` nimmt `inner` und schließt. Der konsumierende `close(self)` verhindert Nebenläufe strukturell, und `kill()` feuert nur innerhalb des Locks — aktuell daher haltbar. Falls der Host künftig eine fehlgeschlagene Store-Instanz durch eine neue ersetzt (ein Replace-Pfad existiert heute nicht), sollte dieser Austausch mit einem Test gegen hängende `with_conn!`-Aufrufe abgesichert werden.

### UA-06 — `verify_submission`-Dedupe-Limits (P3)

`verified_message_ids`/`delivered_message_ids` wachsen auf 256 Einträge und eviktieren dann das älteste. Bei > 256 programmatic deliveries in einer Session (lang laufende Karten mit Broadcast-Storm) verlieren Redelivery-Checks ihre Erinnerung → ein schon getypter Body kann ein zweites Mal eingereiht werden. Begrenzt realistisch, aber dokumentieren oder einen Ring-Index pro Agent pflegen.

---

## 6. Voice-Bereich (neu bewertet)

**Positiv:**
- `stt.rs`: Captures auf `MIN_DICTATION_SAMPLES`/`MAX_DICTATION_SAMPLES` begrenzt; `api_error_reason` auf 160 Zeichen; Form-Felder fest; `format`- ohne-`language`-400 explizit getestet.
- `keys.rs`: Owner-only-0600-Keyfile, kein Key-Readback über die Config-API, `is_ascii_graphic`-Validierung, atomic write restricted.
- `tts.rs`: Generation-Invalidierung schließt Barge-in-Races; veraltete Generierungen werden vor Netz-Call verworfen.

**Offen:**
- VOICE-01 (Issuer-Pinning, Redirect-Limits, Body-Limits) unverändert.
- `Stt::transcribe` liest die Antwort via `response.json()` **vor** einem Größencheck — ein fehlerkonfigurierter/angegriffener STT-Endpoint kann beliebig große JSON-Body pumpen (Variant von VOICE-03). Empfehlung: `bytes()` mit `content_length`-Vorprüfung + hartes Limit, dann parsen.

---

## 7. Test- und Nachweis-Lücken (Delta)

Neu fehlende Regressionstests:

1. CONF-01-Interleaving (confirm prüft → expire → re-arm → take nimmt den neuen Handle).
2. UA-01-Poller-Verlust nach fehlgeschlagenem Thread-Start.
3. UA-03-Unicode-Nadel in `replace_case_insensitive`.
4. `Stt::transcribe` mit riesiger Antwort (Body-Limit-Nachweis).
5. Windows: Devin-Permission-Flags sind eingeführt, aber der `cmd.exe`-Drop-Quoting-Fix (UI-06) fehlt weiterhin.

Weiterhin offene Lücken: die Liste 1–25 aus dem Basisaudit gilt unverändert fort. Neu vorhanden und grün sind Tests zu AUTH-01, WT-01, WT-03, DB-01, DB-06, PTY-04/05, Kitty-Submit-Probe und Devin-Error-Glyph.

### Test-Flakiness

Die im Basisaudit beobachteten zeitabhängigen PTY-Tests liefen in diesem Audit (serial, `--locked`) stabil grün. Kein neuer Flakiness-Nachweis.

---

## 8. Positive Kontrollen (neu seit `b3cdac4`)

- **Store-Redesign** (`store.rs`): Single owned Connection statt Pool — entfernt die Pool-Return-Starvation-Quelle der 30–90-s-Stalls; per-call `ping()`-Reconnect statt permanenter Kill; `Wedged` als einziger tödlicher Zustand; `set_on_fatal`-Hook für Audit.
- **Slow-Request-Beobachtbarkeit** (`server.rs`): `SLOW_REQUEST_THRESHOLD` + content-freier `bridge.slow`-Audit-Hook — macht die serial-Sweep-Stalls aus dem Basisaudit sichtbar.
- **Kitty-Keyboard-Tracking** (`readiness.rs`): `ESC [ > n u`-Parsing mit Last-Wins; Submit-Retry wechselt CR ↔ `CSI 13 u` — schließt die „Return geschluckt“-Klasse für Devin-artige TUIs.
- **Submit-Verifier** (`session.rs` + `readiness.rs`): Echo-Probe (24-Zeichen-Whitespace-normalisiert), Busy-Detektion (braille-spinner, „to interrupt“), Dialog-Veto vor jedem Retry — verhindert, dass ein Retry den falschen Menüpunkt bestätigt.
- **`has_blocking_dialog`**: Trust/Login-Picker werden VOR der Prompt-Erkennung ausgewertet; der Wake-Pfad prüft separat `has_blocking_dialog()` — ein `(y/n)`-Dialog kann nie mit einem Task-Body beantwortet werden.
- **Env-Scrubbing** (`env.rs`): `ACP_BACKEND`/`WINDSURF_EXT_HOST_PID` werden aus Card-Umgebungen entfernt (Fremd-Host-Marker).
- **Ambient-PATH** (`env.rs`): macOS `~/.local/bin` wird aufgenommen — Devin-Installer-Fundort.

---

## 9. Empfohlene Reihenfolge (aktualisiert)

1. **P0 unverändert:** CI-Billing reparieren; Updater-Feed auf öffentliches, unveränderliches Ziel umziehen.
2. **P1-Code:** CONF-01 (atomarer Confirmation-State) und FS-04 (Host-Picker/Capabilities) — die beiden letzten bestätigten P1-Quellcode-Findings.
3. **P1-Fortsetzung:** WT-02/04, FS-02/03, PTY-01/02, UI-01–07 aus dem Basisaudit.
4. **Neu klein:** UA-01–UA-06 (jeweils < 1 Tag) mit den Tests aus Abschnitt 7.
5. **Release-Härtung:** SHA-Pinning, Signing-Environment, Notarization — vor dem ersten `desktop-v*`-Tag.
6. **Cross-Platform-Laufzeittests:** weiterhin der größte blinde Fleck (Windows-ACL, ConPTY, Junctions).

## Schlussfolgerung

Die seit dem letzten Audit geflossenen ~5.500 Zeilen sind bemerkenswert diszipliniert: sicherheitsrelevante Fixes kommen mit Regressionstests, der Store-Redesign löst die Bridge-Stalls an der Wurzel, und die Devin/Voice-Integration baut Veto-Schichten (Dialog-Veto, Submit-Verifier) statt blinder Retries. Die verbleibenden Blocker sind zwei bestätigte P1-Quellcode-Findings (CONF-01, FS-04) und die unveränderten Release-Infrastruktur-Probleme (Billing, Updater-Feed, Signing). Nach deren Behebung steht einer ersten getaggten Veröffentlichung nichts im Weg — vorausgesetzt, ein echter CI-Lauf bestätigt die Plattformmatrix.
