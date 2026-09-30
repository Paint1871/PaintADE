# PaintADE-all — Code-Audit

**Audit-Datum:** 24. September 2026  
**Snapshot:** `b3cdac4` (`main`, vier Commits vor `origin/main`)  
**Arbeitsbaum vor Erstellung dieses Dokuments:** sauber  
**Prüfungsart:** read-only Source-, Architektur-, Security-, Test- und Release-Audit

> Dieses Dokument konsolidiert die Prüfung des Tauri-Workspaces `PaintADE-all`.
> Der Swift/AppKit-Stack wurde nicht vollständig neu auditiert; `PaintADE-mac/docs/current-state.md`
> und die Port-Dokumentation dienten als Vertragsreferenz.

## Executive Summary

Der Workspace ist funktional weit fortgeschritten und die vorhandenen Tests sind überwiegend grün.
Für eine Veröffentlichung ist der aktuelle Stand jedoch **nicht release-reif**.

Die wichtigsten Gründe:

1. Die aktuelle GitHub-CI liefert wegen eines Account-/Billing-Problems keine verlässliche Verifikation.
2. Der konfigurierte Updater-Feed ist anonym nicht erreichbar.
3. Es gibt mehrere bestätigte Datenverlustprobleme bei Worktrees, Editoren, Snapshots und Confirmation-State.
4. Agent-/User-Authority ist auf Unix/Windows nicht wirklich prozessisoliert.
5. Mehrere Pfadprüfungen sind `validate-then-use`-Operationen und daher TOCTOU-anfällig.
6. PTY-Session-, Child-Prozess- und Windows-Containment-Lifecycle sind nicht vollständig abgesichert.
7. Ressourcenlimits für Voice, Preview, Bridge, Browser-Cards und PTY-Eingaben fehlen an mehreren Stellen.

Es wurde **kein unauthentifizierter Remote-RCE-Pfad gegen normale entfernte Research-Webseiten** bestätigt.
Die Host-seitigen Findings sind jedoch serious, wenn der Main-Renderer kompromittiert ist oder ein lokaler Provider-/Workspace-Prozess als nicht vertrauenswürdig betrachtet wird.

---

## 1. Verifikation

| Prüfung | Ergebnis |
|---|---:|
| `cargo fmt --all -- --check` | bestanden |
| `cargo clippy --workspace --all-targets --locked -- -D warnings` | bestanden |
| `cargo test --workspace --locked` | **317 bestanden** |
| `cargo test -p paintade-desktop` | **85 bestanden** |
| `pnpm typecheck` | bestanden |
| `pnpm test` | **173 bestanden** |
| Desktop-Frontend-Build | bestanden |
| `pnpm audit --prod --audit-level high` | keine bekannten Produktionslücken |
| `git diff --check` | bestanden |
| `cargo audit` | keine Advisories, aber sieben Warnungen |

Die Rust-Gesamtsumme umfasste unter anderem:

- Core: 86 Unit- und 21 Integrationstests
- Bridge: 31 Tests
- PTY: 43 Unit-, 15 Readiness- und 14 Unix-PTY-Tests
- Desktop-Host: 85 Tests
- MCP: 5 Unit- und 4 STDIO-E2E-Tests
- ACP: 5 Tests
- CLI: 8 Tests

### Nicht ausgeführt oder nur eingeschränkt geprüft

- Live-Test auf Linux
- Live-Test auf Windows
- Live-Test auf macOS für den installierten Tauri-Bundle
- Windows-Junction-/Reparse- und echte ACL-Tests
- echte ConPTY-Prozessbäume
- GitHub-Release-/Tag-Flow
- tauri-driver-E2E auf macOS
- `cargo audit` als verpflichtendes CI-Gate

Der Windows-Check war nur ein Compile-Check, kein Laufzeittest.

---

# 2. Release- und CI-Blocker

## REL-01 — Aktuell keine verlässliche CI-Verifikation (P0)

Beobachtete GitHub-Actions-Läufe:

- Desktop: `35831245153`
- macOS: `35831245198`

Die Jobs schlugen bereits vor der Ausführung eines Schritts fehl:

> recent account payments have failed or your spending limit needs to be increased

Der aktuelle lokale Stand `b3cdac4` besitzt deshalb keinen aktuellen grünen Matrix-Lauf.

**Risiko:** Ein Release kann trotz eines fehlerhaften Plattform-Builds fortgesetzt werden.

**Empfehlung:** Actions-Billing reparieren, alle Plattform-Jobs erneut ausführen und die Matrix als verpflichtendes Merge-Gate wiederherstellen.

## REL-02 — Updater-Feed anonym nicht erreichbar (P0, sofern Repository privat bleibt)

`apps/desktop/src-tauri/tauri.conf.json:31-37` verwendet:

```text
https://github.com/Paint1871/PaintADE/releases/latest/download/latest.json
```

Der anonyme Zugriff auf Repository-/Release-Metadaten liefert aktuell `404`. Falls das Repository privat ist, können installierte Clients `latest.json` und Release-Assets nicht anonym laden. Es existieren außerdem keine `desktop-v*`-Tags.

**Empfehlung:** Einen bewusst öffentlichen und unveränderlichen Release-Feed verwenden, zum Beispiel öffentliches Releases-Repository, Object Storage oder CDN. Niemals ein GitHub-Token in Clients einbetten.

## REL-03 — Release-Job ist nicht von Tests und Bundle-Checks abhängig (P1)

Der Release-Job in `.github/workflows/desktop.yml` hat keine belastbare `needs`-Abhängigkeit von Desktop-, E2E-, Clippy- und Bundle-Prüfungen.

Zusätzlich:

- Actions werden über mutable Major-Tags verwendet, unter anderem `tauri-apps/tauri-action@v0`.
- Der Release-Job erhält Schreibberechtigung und Signaturgeheimnisse.
- Es fehlt eine Top-Level-`permissions`-Beschränkung.
- Checkout verwendet keine `persist-credentials: false`.
- Helper-Binaries werden im normalen CI nicht geprüft.
- Es gibt keine Apple-Developer-ID-/Notarization-Konfiguration.
- Es gibt keine Windows-Code-Signatur.
- Nur das Updater-Artefakt ist als signiert konfiguriert.

**Empfehlung:** Release in eine geschützte zweite Phase verschieben: erst testen und bauen, danach exakt die getesteten Artefakte signieren und veröffentlichen.

## REL-04 — Rust-MSRV ist falsch deklariert (P1)

`Cargo.toml` deklariert Rust `1.80`, `Cargo.lock` enthält jedoch Abhängigkeiten mit höheren Anforderungen:

- `notify-rust 4.18.0`: Rust `1.89`
- `plist 1.10.1`: Rust `1.88`
- `time 0.3.55`: Rust `1.88`

Das aktuelle `stable`-Toolchain in CI verdeckt dieses Problem.

**Empfehlung:** MSRV korrigieren, `rust-toolchain.toml` und `.node-version` pinen und alle Cargo-Aufrufe mit `--locked` ausführen.

## REL-05 — Supply-Chain-Risiko durch mutable Actions (P1)

Die Release-Pipeline erhält Secrets und ein schreibfähiges `GITHUB_TOKEN`, vertraut aber beweglichen Action-Tags und lokalen Build-Skripten.

**Empfehlung:**

1. Alle Actions auf vollständige, geprüfte Commit-SHAs pinnen.
2. `permissions: contents: read` als Top-Level-Default setzen.
3. Nur einen geschützten, signierenden Job auf `contents: write` heben.
4. `persist-credentials: false` setzen.
5. SHA-Pinning verpflichtend aktivieren.
6. Signatur-Keys in einer Environment mit Approval und Non-Cancelling Concurrency betreiben.

## REL-06 — E2E-Smoke test ist kein Bundle-/Runtime-Nachweis (P1)

`apps/desktop/e2e/smoke.mjs:28-35, 93-113`:

- testet das Raw-Binary statt eines installierten Bundles,
- prüft nicht die gebündelten `paintade`-/MCP-Helper,
- setzt keinen isolierten `PAINTADE_APP_SUPPORT_DIR`,
- kann dadurch lokale Entwickler-Datenbanken/Bridges berühren,
- loggt den Kartenstatus, assertiert aber keinen konkreten `AGENT · READY`-Zustand.

**Empfehlung:** Temporären App-Support-Root verwenden, Bundle installieren, Helper ausführen, READY/ERROR strikt prüfen und mindestens einen echten Provider-/Bridge-Lifecycle testen.

---

# 3. Authority-, Peer- und Bestätigungsbefunde

## AUTH-01 — Agent-Inbox kann User-origin Tasks konsumieren (P1)

**Fundstellen**

- `crates/paintade-core/src/peer.rs:223-236`
- `crates/paintade-core/src/store.rs:1341-1345`
- `apps/desktop/src-tauri/src/host.rs:5525-5558`

`after_inbox_pull` prüft nicht, ob eine Nachricht von einem Agenten stammt. Auch die Agent-Inbox-Abfrage filtert nicht auf `sender_agent_id IS NOT NULL`.

Eine User-/Voice-Nachricht im Status `queued` kann deshalb vom Zielagenten über `peer_inbox`:

- gelesen,
- als `delivered` markiert,
- vor dem eigentlichen PTY-Write verarbeitet,
- als abgeschlossen gemeldet werden.

Das verletzt den User-Direct-Path und kann doppelte oder verlorene Ausführung erzeugen.

**Fix:** User-origin in Agent-Inbox-Abfrage und Statusübergang strikt ausschließen. Regressionstest mit queued User-Nachricht und konkurrierendem Pull hinzufügen.

## AUTH-02 — User-Authority ist nicht gegen Providerprozesse isoliert (P1, Designgrenze)

**Fundstellen**

- `crates/paintade-pty/src/env.rs:155-160`
- `apps/desktop/src-tauri/src/host.rs:1678-1689, 1741-1745`
- `crates/paintade-cli/src/lib.rs:540-561`
- `docs/cross-platform-tauri-port.md:501-505`

Der Bridge-Pfad wird auch für Provider gesetzt. Der User-Token liegt in `session.json`, das für Prozesse mit derselben UID lesbar ist. Ein Provider kann außerdem seine Agent-Token-Variablen entfernen und den User-Token-Fallback auslösen:

```sh
env -u PAINTADE_TOKEN -u PAINTADE_AGENT_TOKEN paintade peer_send ...
```

Das ist kein Angriff durch einen fremden OS-User, bricht aber die interne Agent-only-Zusage.

**Fix:** Environment-Markierungen nicht als Sicherheitsgrenze verwenden. User- und Agent-Authority über Broker, Socket mit Prozessidentität oder stärkere Sandbox trennen. Falls Same-UID-Prozesse bewusst vertrauenswürdig sind, dies explizit dokumentieren.

## AUTH-03 — Agent-Tokens bleiben nach abnormalem Exit gültig (P1)

**Fundstellen**

- `apps/desktop/src-tauri/src/host.rs:1811-1865`
- `crates/paintade-bridge/src/identity.rs:55-80`
- `crates/paintade-pty/src/session.rs:1405-1427`

Der `on_exit`-Callback widerruft das Bridge-Token nicht und entfernt die PTY-Session nicht aus der Registry. Zusätzlich kann `register()` bei einer bereits vorhandenen Agent-ID alte Hash-Mappings bestehen lassen.

Ein abgefangenes Token kann nach dem Provider-Exit weiterhin Agent-Aktionen ausführen.

**Fix:** Token bei jedem Exit-Pfad widerrufen, alte Mappings entfernen, Session-Generation einführen und vor jeder Mutation erneut autorisieren.

## CONF-01 — Confirmation-TOCTOU kann eine Ersatzaktion autorisieren (P1)

**Fundstellen**

- `apps/desktop/src-tauri/src/host.rs:2579-2609`
- `apps/desktop/src-tauri/src/host.rs:2634-2687`
- `apps/desktop/src-tauri/src/host.rs:1189-1233`
- `apps/desktop/src-tauri/src/host.rs:2470-2495`

Problematische Interleaving:

1. Aktion A wird mit Handle `A` bestätigt.
2. `confirm(A)` prüft den Handle.
3. A läuft ab.
4. Aktion B wird eingetragen.
5. Der ursprüngliche Aufruf nimmt durch den zweiten Lock B.
6. `confirmation.clear(A)` schlägt fehl oder wird ignoriert.
7. B wird trotzdem ausgeführt.

Das ist ein Confirmation-Gate-Bypass.

**Fix:** Slot und Pending-Action in einem gemeinsamen atomaren State halten; Handleprüfung, Remove, Clear und Ausführung nicht über getrennte Locks zerlegen.

## CONF-02 — Host-, UI- und Voice-Confirmation können auseinanderlaufen (P1/P2)

**Fundstellen**

- `apps/desktop/src/App.tsx:534, 1090-1097, 1559`
- `apps/desktop/src-tauri/src/voice/realtime.rs:660-671`
- `apps/desktop/src-tauri/src/host.rs:1189-1233`

Voice löst Confirmation direkt auf, ohne ein Resolution-Event zu senden. Die UI räumt Karten teils in `finally` oder bei `confirm://expired` ohne belastbaren Handle-Abgleich auf.

**Fix:** Jede Confirmation-Auflösung und jeder Expiry muss Handle, Generation, Status und Resultat tragen; alte Events dürfen keine neue Card betreffen.

## HOST-10 — User-Delivery wird zu früh als „delivered“ gemeldet (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/host.rs:2320-2467`
- `apps/desktop/src-tauri/src/host.rs:2570-2575`
- `apps/desktop/src-tauri/src/host.rs:3052-3078`

`deliver_message()` gibt bei `ProgrammaticOutcome::Queued` eine weiterhin `queued` gespeicherte Zeile zurück. `send_user()` verwendet trotzdem:

```text
Peer message delivered.
```

Broadcasts zählen jedes `Ok(_)` als delivered, auch wenn der Task nur in die Pending-Queue aufgenommen wurde.

**Fix:** `queued/accepted` bis zum asynchronen Write-Callback zurückgeben und Broadcasts nach queued/delivered/failed unterscheiden.

---

# 4. Worktree- und Git-Befunde

## WT-01 — Ignorierte Dateien werden beim Worktree-Entfernen gelöscht (P1)

**Fundstellen**

- `crates/paintade-core/src/worktree.rs:379-395`
- `crates/paintade-core/src/worktree.rs:551-559`

Git kann ignorierte Dateien beim Entfernen eines Worktrees als „clean“ behandeln und trotzdem löschen. Betroffen können `.env`, Credentials und lokale Generationsdaten sein.

**Fix:** Vor `git worktree remove` `git status --porcelain --untracked-files=all --ignored` ausführen und bei `!!`/`??` nicht entfernen.

## WT-02 — Symlinked Managed-Root entzieht Worktrees dem Repository (P1)

**Fundstellen**

- `crates/paintade-core/src/worktree.rs:203-230`
- `crates/paintade-core/src/worktree.rs:306-313`
- `crates/paintade-core/src/worktree.rs:360-364`

`.paintade/worktrees` wird nicht als echter, nicht-symlinkter Directory-Bestandteil verifiziert. Git kann außerhalb des Repositories anlegen; `prune` kann den externen Checkout anschließend entfernen.

**Fix:** Jede Komponente no-follow/reparse-sicher anlegen und prüfen. Kanonischen Parent vor und nach `git worktree add` gegen Repository-Root validieren.

## WT-03 — `.git/info/exclude` kann beliebige Dateien überschreiben (P1)

**Fundstelle**

- `crates/paintade-core/src/worktree.rs:163-185`

`read_to_string` und `fs::write` folgen einem Symlink bei `.git/info/exclude`.

**Fix:** Nicht-following Descriptor-I/O und atomare, ownership-geprüfte Aktualisierung verwenden.

## WT-04 — Worktree-Operationen sind nicht gegen andere Prozesse/Host-Lifecycle geschützt (P1/P2)

**Fundstellen**

- `crates/paintade-core/src/worktree.rs:38-48, 212-264, 517-536`
- `apps/desktop/src-tauri/src/host.rs:1563-1581, 1780-1807, 6238-6273`

Der vorhandene Mutex ist prozesslokal. Er schützt nicht:

- andere Git-Prozesse,
- Branch-Rollbacks,
- Merge/Abort,
- Host-Spawn/Close,
- den Zeitraum zwischen Worktree-Erstellung und Card-Registrierung.

Ein stale Live-Card-Snapshot kann einen gerade gestarteten Worktree als inaktiv behandeln und löschen.

**Fix:** Interprocess-Lock, Ownership-Token für Worktrees, atomare Reservierung vor Spawn und Retry/Compare-and-swap statt unbedingtem `branch -D` oder `merge --abort`.

## WT-05 — Failed Spawn rollt Worktree nicht automatisch zurück (P2)

Worktree-Erstellung und Card-Rollback sind getrennt. Ein Launch- oder Persistenzfehler kann deshalb Checkout und Branch zurücklassen.

**Fix:** Worktree-Reservation in denselben Spawn-Commit-/Rollback-Zustandsautomaton aufnehmen.

---

# 5. Bridge- und Dateisystem-Befunde

## FS-01 — FIFO kann Bridge-Sweep blockieren (P1)

**Fundstellen**

- `crates/paintade-bridge/src/fsutil.rs:220-323`
- `crates/paintade-bridge/src/server.rs:324-350, 216-226`

Dateien werden mit `O_RDONLY`/`O_WRONLY` geöffnet, bevor `fstat()` den Dateityp prüft. Ein FIFO kann bereits in `open(2)` blockieren.

**Fix:** `O_NONBLOCK`, unmittelbares `fstat`, Regular-File-Prüfung und Directory-FD-/handle-relative Operationen.

## FS-02 — Singleton-Lock ist über unlink/recreate umgehbar (P1)

**Fundstellen**

- `crates/paintade-bridge/src/lock.rs:66-97`
- `crates/paintade-bridge/src/server.rs:161-174`

`flock()` schützt ein Inode, nicht den Pfad. Ein zweiter Prozess kann `instance.lock` ersetzen und anschließend die Inbox/Outbox des ersten Servers leeren.

**Fix:** Nicht durch einen ersetzbaren Pfad geschützten Lock verwenden oder Lock-/Directory-Identität vor destruktiven Operationen verifizieren.

## FS-03 — Parent-Symlink-/Junction-Races bleiben möglich (P1)

**Fundstellen**

- `crates/paintade-bridge/src/fsutil.rs`
- `crates/paintade-bridge/src/server.rs:154-174, 291-310, 377-445`
- `crates/paintade-cli/src/lib.rs:603-630`

`O_NOFOLLOW` schützt nur die letzte Komponente. Elternverzeichnisse können ersetzt werden. Bridge-Server und CLI verwenden später erneut Pfade.

**Fix:** Verlässliche Directory-Handles, `openat`-Äquivalente und Revalidation vor jeder destruktiven oder schreibenden Operation.

## FS-04 — Main Renderer kann beliebige Dateien schreiben/lesen (P1, rendererabhängig)

**Fundstellen**

- `apps/desktop/src-tauri/src/lib.rs:54-119`
- `apps/desktop/src-tauri/src/host.rs:6323-6341`
- `apps/desktop/src-tauri/src/host.rs:874-914`
- `apps/desktop/src-tauri/src/host.rs:6733-6743`

`export_transcript` schreibt an einen beliebigen Renderer-Pfad. `wallpaper_import` liest einen beliebigen Renderer-Pfad und gibt die Daten als Data-URL zurück.

Ein kompromittierter Main-WebView kann Dateien überschreiben oder Dateieninhalte auslesen.

**Fix:** Native Picker im Host, keine beliebigen Renderer-Pfade, einmalige Host-Capabilities und no-follow/handle-basierte I/O.

## FS-05 — Editor-, Preview- und Workspace-Pfade sind TOCTOU-anfällig (P1/P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/host.rs:3955-4050, 5635-5663`
- `crates/paintade-core/src/browser.rs:70-100`
- `apps/desktop/src-tauri/src/host.rs:4541-4548, 5913-5929`
- `crates/paintade-pty/src/workspace.rs:19-27`

Nach `canonicalize()` werden Read-/Write-/Server-/CWD-Operationen erneut mit dem ursprünglichen Pfad ausgeführt.

**Fix:** Descriptor-relative no-follow Operationen; Preview aus bereits geöffneten, validierten und begrenzten Bytes bedienen.

## FS-06 — Windows-Reparse-/Junction-Behandlung deckt Ancestors nicht zuverlässig ab (P2)

**Fundstellen**

- `crates/paintade-bridge/src/fsutil.rs:28-42`
- `crates/paintade-bridge/src/server.rs:154-175`
- `apps/desktop/src-tauri/src/mcp.rs:500-517`
- `crates/paintade-pty/src/workspace.rs:19-27`

Das finale Element wird geprüft, nicht zuverlässig jeder Vorfahr.

**Fix:** Jede Komponente prüfen oder den finalen Handle-Pfad gegen den erwarteten Root validieren. Windows-Laufzeittests für Ancestor-Junctions ergänzen.

## FS-07 — Bridge-Request-Verarbeitung ist nicht ausreichend begrenzt (P2)

**Fundstellen**

- `crates/paintade-bridge/src/server.rs:291-310, 377-445`
- `crates/paintade-bridge/src/codec.rs:289-305`
- `crates/paintade-cli/src/lib.rs:623-668`

Es fehlen bzw. sind unvollständig:

- maximale Dateianzahl-/Bytebudgets pro Bridge,
- Request-Rate-Limit,
- Replay-/Idempotency-Ledger,
- Response-ID-Bindung an die konkrete Request-ID,
- harte Handler-Deadlines.

**Fix:** Quotas, Replay-Ledger, Response-Binding und begrenzte Batch-Verarbeitung einführen.

---

# 6. Persistenz- und Datenbankbefunde

## DB-01 — Leere/beschädigte SQLite-Datei wird als neue Datenbank behandelt (P1)

**Fundstellen**

- `crates/paintade-core/src/store.rs:544-580`
- `crates/paintade-core/src/store.rs:645-657`

`peek_user_version() == None` bedeutet bei einer vorhandenen Datei derzeit nicht zuverlässig „ungültig“. SQLite kann eine vorhandene leere Datei als frische Datenbank initialisieren.

**Fix:** Vor jeder Migration Datei-Existenz und gültigen SQLite-Header strikt unterscheiden. Ungültige Dateien unverändert lassen und fail closed reagieren.

## DB-02 — Windows-DB-ACL wird nicht geprüft (P1)

**Fundstelle**

- `crates/paintade-core/src/store.rs:660-676`

`restrict_file_mode()` ist unter Windows ein No-op.

**Fix:** Owner-only-ACL über Windows-APIs anwenden und verifizieren, einschließlich WAL/SHM und bestehender Dateien.

## DB-03 — SQLite-Pfad-Prüfung und Öffnung sind getrennt (P2)

**Fundstellen**

- `crates/paintade-core/src/store.rs:544-580, 660-676`
- `crates/paintade-core/src/paths.rs:54-70`

Ein Pfad wird per `symlink_metadata` geprüft, aber SQLite und `chmod` verwenden später den Namen. Ein same-UID-Prozess kann den Pfad ersetzen.

**Fix:** No-follow/Handle-Open und Prüfung des geöffneten Objekts.

## DB-04 — Bridge-Lock wird erst nach Store-Open/Migration verwendet (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/host.rs:437-449`
- `apps/desktop/src-tauri/src/host.rs:512-519`

Ein zweiter Prozess kann SQLite öffnen, migrieren oder Retention ausführen, bevor er am Bridge-Lock scheitert.

**Fix:** Prozess-/Bridge-Singleton vor jedem Store-Open erzwingen.

## DB-05 — Retentionfehler werden als leerer Erfolg behandelt (P2)

**Fundstellen**

- `crates/paintade-core/src/store.rs:478-480, 684-700, 1564-1607`

Fehlgeschlagene Retention-Sweeps werden nicht an UI/Audit weitergereicht.

**Fix:** `Result` propagieren, Fehler content-free auditieren und erneut versuchen.

## DB-06 — Memory-ACL-Filter greift erst nach dem SQL-Limit (P2)

**Fundstellen**

- `crates/paintade-core/src/store.rs:1496-1543`
- `crates/paintade-bridge/src/dispatch.rs:260-299`

Ein Agent kann durch 200 fremde/private Einträge die Shared/Thread-Sicht verdrängen.

**Fix:** Scope-Filter vor `LIMIT` in SQL anwenden.

## DB-07 — Reserved Memory Keys sind nicht vollständig isoliert (P2/P3)

**Fundstellen**

- `crates/paintade-core/src/peer.rs:13-14`
- `crates/paintade-bridge/src/dispatch.rs:287-296`
- `apps/desktop/src-tauri/src/host.rs:3687-3721, 5382-5505`
- `apps/desktop/src-tauri/src/voice/tools.rs:510-529`

Explizite Key-Reads umgehen den Reserved-Key-Filter. Agenten/Voice können UI-reservierte Namespaces schreiben oder lesen.

**Fix:** Authority im Core/Store zentralisieren; Host/UI erhält host-only Reserved-Key-Methoden.

---

# 7. PTY-, Prozess- und Windows-Befunde

## PTY-01 — Failed Provider kann wieder READY werden (P1)

**Fundstellen**

- `crates/paintade-pty/src/session.rs:1340-1378`
- `crates/paintade-pty/src/session.rs:1468-1482`

`fail_session()` setzt nur `failed`; der Read-Loop verarbeitet Readiness danach weiter. Der `Ready`-Branch prüft `failed` nicht erneut.

**Fix:** Terminalen `Failed`-Zustand einführen und nach Fehler weder Readiness noch Input-Permit noch `exec` zulassen.

## PTY-02 — Close/Queue-Race kann Pending-Deliveries verlieren oder duplizieren (P1)

**Fundstellen**

- `crates/paintade-pty/src/session.rs:222-330`
- `crates/paintade-pty/src/session.rs:419-470`
- `crates/paintade-pty/src/session.rs:689-781`

`deliver_programmatic()` und `close()` greifen nicht auf denselben Queue-Zustand zu. Ein Eintrag kann nach dem Drain wieder eingefügt werden; gleiche Message-IDs können parallel doppelt eingereiht werden.

**Fix:** Queue-Acceptance, Close, In-flight-Dedupe und Callback in einen State-Machine-Zustand verschieben.

## PTY-03 — Child-/Session-Cleanup ist unvollständig (P1/P2)

**Fundstellen**

- `crates/paintade-pty/src/session.rs:898-930, 1405-1427`
- `apps/desktop/src-tauri/src/pty_host.rs:234-333`
- `apps/desktop/src-tauri/src/lib.rs:139-145`

Fehler nach dem Spawn können Child-Objekte zurücklassen. Ein normal beendetes PTY bleibt in der Registry. Alte Event-Pumps können weiterlaufen.

**Fix:** RAII-Child-Guard, Reap-/Close-Pfade vereinheitlichen, Session beim Exit entfernen.

## PTY-04 — Programmatische Eingaben sind nicht bytebegrenzt und enthalten Control Semantics (P1/P2)

**Fundstellen**

- `crates/paintade-pty/src/session.rs:155-165, 206-330`
- `apps/desktop/src-tauri/src/host.rs:6193-6199`
- `crates/paintade-core/src/peer.rs:145-152`

Die Queue begrenzt Job-Anzahl, nicht Bytes. Task-Text kann CR, LF, ESC, NUL und weitere Control Bytes enthalten und dadurch mehrere Terminal-Submissions oder Provider-Interrupts auslösen.

**Fix:** Host-/Tauri-Eingaben bytebegrenzen, C0/C1/DEL für Programmatic Input definitorisch ablehnen oder provider-spezifisch encodieren; Keyboard-Input separat behandeln.

## PTY-05 — Prozessidentität und Tree-Containment sind zu schwach (P2)

**Fundstellen**

- `crates/paintade-bridge/src/process.rs:63-145`
- `crates/paintade-pty/src/process.rs:97-125, 259-340`

`ps lstart` ist sekundengenau. Ein PID kann innerhalb derselben Sekunde wiederverwendet werden. PPID-Snapshots verfehlen double-forked oder reparented Prozesse.

**Fix:** High-resolution Process-Startdaten, Prozessgruppen/Cgroups/Pidfds oder handle-basierte Terminierung verwenden.

## PTY-06 — Windows Job Object wird nach dem Spawn zugewiesen (P2)

**Fundstellen**

- `crates/paintade-pty/src/session.rs:897-925, 1072-1118`

Der Provider läuft bereits, bevor er dem Job Object zugewiesen wird. Ein schneller Provider kann vorher Descendants erzeugen.

**Fix:** Suspended-Create, Job-Assignment über Originalhandle, danach Resume; Fehler beim Containment als Spawn-Fehler behandeln.

## PTY-07 — Windows löst Providerpfad zweimal auf (P2)

**Fundstellen**

- `crates/paintade-pty/src/session.rs:841-875`
- `crates/paintade-pty/src/command.rs:68-120`

`resolve_program()` liefert einen absoluten Kandidaten, der für Nicht-Batch-Provider anschließend verworfen wird. `CommandBuilder` sucht erneut über PATH.

**Fix:** Einmal auflösen, Pfad/Datei verifizieren und den absoluten Pfad direkt an `CommandBuilder` übergeben.

## PTY-08 — Alte PTY-Events können neue Sessions kontaminieren (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/pty_host.rs:41-80, 234-376`
- `apps/desktop/src-tauri/src/host.rs:1751-1866`

Sessions sind nur über stabile Agent-ID verbunden. Ein spätes Exit-/Status-/Data-Event einer alten Session kann die neue Karte, deren Scrollback oder deren MCP-Lease beeinflussen.

**Fix:** Session-Generation in Registry, Events, Callbacks und Renderer-Payloads aufnehmen.

## PTY-09 — Keine globalen Session-/Input-/Thread-Kontingente (P2)

`GLOBAL_SPAWN_CEILING` gilt nur für delegated Spawns. User-Terminals, Browser-Cards, Preview-Server, Bridge-Requests und PTY-Threads haben keine ausreichenden globalen Limits.

**Fix:** Budgets pro Prozess, Session, Agent und Workspace einführen.

## PTY-10 — `bounded_command_output` kann unbegrenzt joinen (P1/P2)

**Fundstelle**

- `crates/paintade-core/src/process.rs:60-84`

Der direkte Child wird beendet, aber Reader-Threads werden unbegrenzt gejoint. Ein Descendant mit geerbten Pipes kann den Timeout effektiv aufheben.

**Fix:** Prozessgruppen-/Job-Objekt-Terminierung, bounded reader cancellation und niemals unbegrenztes `join()` nach Timeout.

---

# 8. Host-, Preview- und Voice-Befunde

## HOST-01 — Main-Renderer-Dateizugriff (P1, rendererabhängig)

Siehe FS-04. Die normale UI nutzt zwar Dialoge, aber der Host erzwingt deren Provenienz nicht.

## HOST-02 — Confirmation-State (P1)

Siehe CONF-01/CONF-02.

## HOST-03 — Preview-Bearer-URLs werden global offengelegt (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/host.rs:1347-1359, 5134-5139`
- `apps/desktop/src-tauri/src/voice/tools.rs:406-466`
- `apps/desktop/src-tauri/src/host.rs:3891-3927, 5870-5894`

Bridge-/Voice-Browserlisten enthalten lokale Preview-URLs inklusive Bearer-Token. Nach Card-Schließen bleibt der Listener bis zu zehn Minuten aktiv.

**Fix:** Nur opaque IDs ausgeben, Host-Mediation verwenden, Preview-Capabilities an Session/Agent binden und Listener beim Schließen beenden.

## HOST-04 — Voice-Tool-Worker laufen nach Voice Off weiter (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/voice/realtime.rs:375-459`
- `apps/desktop/src-tauri/src/voice/manager.rs:164-182`
- `apps/desktop/src-tauri/src/voice/tools.rs:302-529`

Der separate Tool-Worker wird beim Stop nicht zuverlässig abgebrochen/gejoint. Bereits gestartete Host-Mutationen können nach Voice Off noch Karten, Messages, Memory oder Confirmations verändern.

**Fix:** Worker als Teil der RealtimeSession speichern, stoppen/joinen und Cancellation in jede Mutation reichen.

## HOST-05 — Worktree-Live-Snapshot ist veraltet (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/host.rs:6238-6273`
- `crates/paintade-core/src/worktree.rs:38-48, 349-399, 460-574`

Der Core-Mutex schützt nicht den Host-Lifecycle zwischen Live-Snapshot und destruktiver Operation.

**Fix:** Host-Lifecycle-Lock oder versionierter Live-State mit Retry.

## HOST-06 — Voice-Worker-/Host-Operationen nach Stop (P2)

Siehe HOST-04.

## HOST-07 — Preview-/Browser-Resource-Lifecycle (P2)

- Detached Preview-Threads laufen nach Card-Schließen weiter.
- Relative Assets lokaler HTML-Previews liefern derzeit `404`.
- Browser-Webview-Anhang-Fehler werden in `BrowserCard.tsx` verworfen.
- Native Child-Webviews können Dock/DOM-Chrome überdecken.

**Fix:** Cancellation-Handle, Asset-Resolver im Workspace, sichtbare Attach-Fehler und geschützte Dock-Zonen.

## HOST-08 — Lokale Preview-/Editor-Dateien können außerhalb des Workspaces landen (P1/P2)

Siehe FS-05.

## HOST-09 — Main-Renderer-Commands (P1, rendererabhängig)

Siehe FS-04.

## HOST-10 — User-Delivery-Status (P2)

Siehe HOST-10 im Authority-Abschnitt.

---

# 9. Frontend-Befunde

## UI-01 — Ungespeicherte Editor-Inhalte gehen bei Fokuswechsel verloren (P1)

**Fundstellen**

- `apps/desktop/src/App.tsx:1415-1416`
- `apps/desktop/src/EditorView.tsx:68-87`

Alle Editor-Views werden beim Fokuswechsel unmounted. Drafts leben nur im React-/CodeMirror-State.

## UI-02 — Editor-Save-/Load-Race (P1)

**Fundstellen**

- `apps/desktop/src/EditorView.tsx:133-169`
- `apps/desktop/src-tauri/src/host.rs:4027-4050` (Editor-Hostpfade)

Save setzt Dirty-State ohne Revision; Load kann neuere Eingaben überschreiben.

## UI-03 — Fokus-/Projektwechsel kann an falschen Agenten senden (P1)

**Fundstellen**

- `apps/desktop/src/App.tsx:868-870, 1142-1145, 1185-1189, 1307-1310, 448-453`

`focusedId` und `activeId` sind getrennt; nach Fokus-/Projektwechsel kann `activeId` auf eine unsichtbare Karte zeigen.

## UI-04 — Config-/Onboarding-Race (P1)

**Fundstellen**

- `apps/desktop/src/Settings.tsx:316-332`
- `apps/desktop/src/App.tsx:302-307`
- `apps/desktop/src/Onboarding.tsx:131-145`
- `apps/desktop/src-tauri/src/host.rs:6397-6405, 6484-6508`

Overlapping Whole-Document-Writes können Disk und In-Memory-Config trennen. Onboarding-Persistenz ist fire-and-forget; der erste Agent kann mit dem vorherigen Permission-Modus starten.

## UI-05 — Snapshot-Ordering (P1/P2)

**Fundstellen**

- `packages/protocol/src/index.ts:142-153`
- `apps/desktop/src/App.tsx:417-453`
- `apps/desktop/src-tauri/src/host.rs:1058-1119`

Snapshots haben keine Revision; ein älterer Snapshot kann einen neueren überschreiben. Der initiale Snapshot-Request läuft vor garantierter Listener-Registrierung.

## UI-06 — Windows-Dateidrop in `cmd.exe` (P1)

**Fundstellen**

- `apps/desktop/src/App.tsx:118-120, 626-641`
- `crates/paintade-pty/src/session.rs:473-492`

Single Quotes schützen unter Windows/cmd.exe nicht vor `&`, `%`, `!` und weiteren Metazeichen.

## UI-07 — Fuzzy-Name-Ties (P1)

**Fundstelle**

- `apps/desktop/src/intent.ts:312-325, 341-355, 441-451`

Gleicher minimaler Edit-Distance-Abstand wird nicht als mehrdeutig abgewiesen; dadurch kann ein Task an den falschen Agenten gehen.

## UI-08 — Onboarding-Timeout bricht Side Effects nicht ab (P2)

**Fundstellen**

- `apps/desktop/src/Onboarding.tsx:20-31, 201-240, 307-318, 569-572`

Ein kosmetisches Promise-Timeout lässt den ursprünglichen `agent_spawn`/`sendPeer`-Aufruf weiterlaufen. Retries können doppelte Cards oder doppelte Messages erzeugen.

## UI-09 — PTT bleibt trotz deaktivierter Voice global registriert (P2)

**Fundstellen**

- `apps/desktop/src/Settings.tsx:604-615`
- `apps/desktop/src/App.tsx:414-415`
- `apps/desktop/src-tauri/src/host.rs:7238-7255`

Host/Config erzwingen die Invariante `PTT enabled ⇒ Voice enabled` nicht. EinShortcut kann systemweit verschluckt bleiben.

## UI-10 — Accessibility (P2/P3)

- Modale Dialoge nutzen `aria-modal`, aber keinen Focus-Trap, kein `inert` und keine Fokus-Rückgabe.
- Command-Search hat keine vollständige Combobox-/Listbox-Semantik.
- `Settings.tsx` definiert `Seg`/`Toggle` innerhalb der Renderfunktion; Controls können bei State-Updates remounten.
- Terminal-Kontextmenü wird unterdrückt, ohne Ersatz.
- Voice-/Status-Zeilen und Feedback-Button sind nicht durchgängig ausreichend benannt.

## UI-11 — Browser-/Preview-UX (P2)

- Browser-Anhangfehler bleiben unsichtbar.
- Native Child-Webviews können Command-Dock und andere DOM-Chrome überdecken.
- Lokale Preview-Assets funktionieren nicht vollständig.
- System-Opener-Pfad umgeht Host-Revalidation.

## UI-12 — Provider-/Dokumentationsdrift (P2/P3)

- Frontend nennt `gemini`, Rust startet `agy`.
- Onboarding persistiert `automatic`, Settings verwendet `auto`.
- TTS-Konfiguration unterstützt nicht alle dokumentierten Engines.
- Port-Dokumentation enthält widersprüchliche Aussagen zu Voice, Browser-Webviews und Release-Status.
- Mehrere Dokumentationslinks zeigen auf nicht vorhandene relative Pfade.
- Windows-Drop-Dokumentation behauptet fälschlich, der Pfad sei für jede Shell sicher.

---

# 10. Voice- und Ressourcenbefunde

## VOICE-01 — OAuth-Issuer/Token-Endpoint werden nicht gepinnt (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/voice/oauth.rs:368-430`

Der Issuer aus der lokalen Auth-Datei wird ungeprüft für OIDC Discovery verwendet. Discovery- und Token-Responses werden ohne Body-Limit gelesen; Redirects sind nicht eingeschränkt.

**Fix:** Bekannte xAI-Issuer/Endpoints festlegen, HTTPS/Host-Allowlist erzwingen, Redirects begrenzen, Responses streamen und `expires_in` begrenzen.

## VOICE-02 — Realtime-Transcript-/Audiowarteschlange unbounded (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/voice/realtime.rs:645-688`
- `apps/desktop/src-tauri/src/voice/audio.rs:162-168`

Transcript-Akkumulation und Audio-Queue haben keine globalen Limits.

## VOICE-03 — TTS-/OAuth-Antworten und Auth-Dateien unbounded (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/voice/tts.rs:167-175`
- `apps/desktop/src-tauri/src/voice/oauth.rs:361-365, 441-442`

Body-/Dateilimits erst nach dem vollständigen Lesen sind ineffektiv.

## VOICE-04 — Voice-Tool-Argumente werden stillschweigend verworfen (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/voice/tools.rs:302-313` und ähnliche `clean()`-Aufrufe

Ungültige `task`, `name`, `conversation_id` oder `reference` werden zu `None`; dadurch kann ein Task verloren gehen oder ein Close-/Focus-Befehl auf den falschen kontextuellen Agenten fallen.

## VOICE-05 — Voice-Inbox-/Memory-Fehler werden als leer ausgegeben (P2)

**Fundstellen**

- `apps/desktop/src-tauri/src/host.rs:3648-3654`
- `apps/desktop/src-tauri/src/host.rs:3667-3681`

Datenbankfehler werden mit `unwrap_or_default()` in eine leere Liste verwandelt.

## VOICE-06 — Voice-Tool-Worker überleben Stop (P2)

Siehe HOST-04.

## RES-01 — Mehrere unbounded Allocations (P2)

Betroffene Pfade:

- Wallpaper-Import liest vor dem 24-MiB-Limit vollständig.
- Preview-Server nutzt unbeschränktes `fs::read`.
- PTY-Input hat keine Gesamtbyte-Budget.
- Audio-/Transcript-Queues sind unbounded.
- OAuth-/TTS-Responses haben kein Body-Limit.
- Bridge-Requests haben keine ausreichenden Datei-/Batchquoten.

**Fix:** Streaming, Metadatenprüfung vor Allokation, bounded queues, Request-/Response-/Thread-Budgets und Rate-Limits.

## RES-02 — Bridge-Replay-/Response-Bindung (P2)

**Fundstellen**

- `crates/paintade-bridge/src/server.rs:291-310, 377-445`
- `crates/paintade-bridge/src/codec.rs:289-305`
- `crates/paintade-cli/src/lib.rs:623-668`

Response-Dateien werden nicht ausreichend an die konkrete Request-ID gebunden; ein Replay-/Idempotency-Ledger fehlt.

---

# 11. Weitere bestätigte P2/P3-Befunde

## Schema- und Migrations-Lücken

- `store.rs:679-719, 922-1005, 1264-1292, 1470-1493` prüft bei Current-v12 primär Spalten, nicht alle benötigten Constraints.
- Der v11-Testfixture enthält bereits `inbox_read_at`; der historische ALTER-Pfad wird dadurch nicht vollständig getestet.
- Retention- und Projektcreate-Fehler werden nicht immer vollständig zurückgerollt.

## URL- und Pfad-API

- `crates/paintade-core/src/browser.rs` ist bei malformed schemes, IPv6, `0.0.0.0` und Windows drive-relative paths schwächer als der strengere Frontend-Resolver.
- Projekt-Scope-Vergleich lowercased Pfade auch auf case-sensitive Volumes.
- `PathResolver` akzeptiert nicht-UTF8-Umgebungswerte via `std::env::vars()` potenziell panic-fähig und validiert einige Plattform-Home-Umgebungen nicht streng genug.

## ACP

`acp_host.rs` ist aktuell nicht produktiv verdrahtet. Für eine spätere Aktivierung müssen vorab behoben werden:

- unbounded `BufReader::lines()`
- fehlende Handshake-/Session-Timeouts
- nicht implementierte Permission-Requests
- Drop beendet nur den direkten Child, nicht den Prozessbaum

## Datenschutz

OS-Benachrichtigungen können Confirmation-Text, Agent-Fehler oder OSC-Notify-Inhalte enthalten. Das kann Task- oder Secret-Inhalte außerhalb der App sichtbar machen. Benachrichtigungen sollten generisch/redigiert oder Authority-basiert konfigurierbar sein.

## Dependency-/Audit-Härtung

Ein separater `cargo audit`-Lauf meldete keine Advisories, aber sieben Warnungen:

- `glib 0.18.5`: RUSTSEC-2024-0429, mögliche Unsoundness
- `proc-macro-error 1.0.4`: unmaintained
- mehrere `unic-* 0.9.0`: unmaintained

Es gibt kein CI-Advisory-Gate, keine SBOM und keine Provenance-Policy.

---

# 12. Test- und Nachweis-Lücken

Die wichtigsten fehlenden Regressionstests sind:

1. User-origin queued message vs. Agent-Inbox-Pull.
2. Ignorierte Dateien bei `worktree prune/merge`.
3. Symlink/Junction bei `.paintade/worktrees`.
4. Symlink bei `.git/info/exclude`.
5. Cross-process Branch-/Merge-Races.
6. Leere, abgeschnittene und Nicht-SQLite-Dateien.
7. Windows-ACL- und Reparse-Point-Tests.
8. FIFO-/Device-/Directory-Angriffe auf Bridge-Dateien.
9. Lock-file-unlink/recreate.
10. Provider-Fehler mit anschließendem Shell-Prompt.
11. PTY-Close/Delivery-Race und doppelte Message-IDs.
12. Respawn mit alter Event-Generation.
13. Windows Job Object vor Provider-Start.
14. Windows absolute PATH-Auflösung und `.cmd`-Quoting.
15. Editor-Fokuswechsel und Save/Load-Revisionen.
16. Fokus-/Projektwechsel-Zielauswahl.
17. Parallele Config-Writes.
18. Confirmation-Handle-Races zwischen Host, UI und Voice.
19. Windows-Dateidrop.
20. OAuth-Datei-/Response-Limits.
21. Preview-Symlink-Race und große Dateien.
22. Bridge-Request-/Preview-/Browser-Kontingente.
23. MCP-Env-File-Symlink/FIFO/Übersize.
24. Reservierte Memory Keys nach Authority.
25. Notification-/Datenschutzverhalten.

### PTY-Test-Flakiness

Bei parallelem Testen traten zeitabhängige Fehler in diesen Tests auf:

- `exec_is_sent_after_any_shell_output_and_grok_footer_is_ready`
- `queued_body_flushes_when_the_provider_paints_a_prompt`
- `unexpected_exit_is_agent_error_not_success`

Serielle und spätere `--locked`-Läufe bestanden. Das ist kein stabiler Produktfehlernachweis, aber ein Testisolations- und Deadline-Problem.

---

# 13. Positive Kontrollen

Folgende Mechanismen haben den Audit nicht widerlegt:

- kein direkter React-XSS-Sink (`dangerouslySetInnerHTML`, `eval`)
- Local-Preview-Iframes sind sandboxed
- Bridge-Authority wird aus dem Token aufgelöst, nicht aus dem behaupteten `agent_id`
- finaler Unix-Dateipfad wird bei vielen Reads mit `O_NOFOLLOW` geschützt
- Agent-Tokens werden im Registry nur als Hashes gespeichert
- Inbox-CAS und transaktionale Layout-Snapshots
- SafetyGate/Confirmation-Coordinator besitzen grundsätzlich eine sinnvolle Struktur
- Provider-Argumente werden überwiegend als strukturierte argv-Werte erzeugt
- Remote Research-WebViews haben keine Main-Custom-Command-Capability

Diese Kontrollen schützen jedoch nicht gegen die in diesem Dokument beschriebenen Renderer-, Same-UID-, TOCTOU- und Lifecycle-Risiken.

---

# 14. Empfohlene Reihenfolge der Behebung

1. **Release einfrieren:** Billing, Updater-Feed, Secrets, SHA-Pinning, Signing, Bundle-Checks.
2. **Authority härten:** User-Inbox-Filter, Token-Revoke, Session-Generation, Same-UID-Broker.
3. **Dateisystem/Worktree härten:** no-follow/handle-based I/O, ignored-file checks, lock/ownership.
4. **PTY-Lifecycle reparieren:** Failed-State, Queue/Close-Atomizität, Child-Reap, Windows Job Object.
5. **Frontend-Races beheben:** Editor, Target-Auswahl, Config, Snapshots, Confirmation, Onboarding.
6. **Ressourcen begrenzen:** Preview, Browser, Bridge, Audio, Transcript, PTY-Bytes, Threads.
7. **Cross-Platform-Absicherung:** echte macOS-/Windows-/ConPTY-/Bundle-Smokes, ACL- und Reparse-Tests.
8. **Dokumentation konsolidieren:** eine kanonische Port-, Release- und Testing-Dokumentation.

## Schlussfolgerung

Die Codebasis ist eine gute technische Basis und enthält bereits mehrere richtige Sicherheits- und Konsistenzkontrollen. Die konkreten Findings zeigen jedoch, dass die Authority-, Pfad- und Lifecycle-Grenzen noch nicht releasefest sind. Besonders die bestätigten Datenverlust-, Confirmation- und Token-Lifecycle-Befunde sollten vor einer weiteren Veröffentlichung behoben werden.
