# PaintADE — Aktueller Übergabestand

**Stand:** 2026-09-16
**Canonical handoff:** Dieses Dokument beschreibt den aktuellen Produkt- und
Implementierungsstand. `HANDOFF.md` verlinkt hierher; ältere Audit-, Review- und
Design-Dokumente sind historische Belege und dürfen aktuelle Aussagen nicht
überschreiben.

## Cross-platform port

A Tauri 2 + React 19 + Rust port lives under `apps/` and `crates/`, specified
in [`docs/cross-platform-tauri-port.md`](./cross-platform-tauri-port.md). The
host-owned slice is now runnable: the Rust host owns SQLite v12, bridge
identity, PTY lifetime, peer send/spawn/inbox, confirmation, projects,
arrangement/focus, onboarding, settings, previews, in-app research cards
(external `http(s)` renders in a host-owned child webview whose top-level
navigation is confined to web URLs and which matches no IPC capability;
session-only local HTML keeps the sandboxed loopback iframe) and the
session-only editor. Tauri uses a distinct `PaintADE-Desktop` root and never
opens Swift's `sessions.db`; Swift remains in-tree as a reference surface.
`.github/workflows/macos.yml` stays the Swift merge gate; `desktop.yml` checks
the optional desktop workspace on macOS, Linux and Windows.

PTY cards use `portable-pty`: `$SHELL` (or zsh/bash) on Unix and a direct
provider root through ConPTY on Windows (plain terminals use COMSPEC, and
`.cmd`/`.bat` provider shims spawn through `cmd /c`), with no login flag.
Provider handoff, readiness evidence, 30-second launch timeout
and identity-pinned teardown are shared; Windows additionally uses a Job Object
with `KILL_ON_JOB_CLOSE`. User task writes are prompt-gated while keyboard
`pty_write` remains ungated: a programmatic body is bounded to 32_000 chars,
waits for observed prompt chrome plus a 750 ms quiet window before the input
permit arms, and one prompt admits exactly one body. Plain shells refuse
programmatic delivery entirely, and closing a card settles every queued
receipt as undelivered. The WebView cannot mint tokens or start/close
sessions; it only attaches to host-owned cards.
ACP v1 is an optional adapter model behind `acpEnabled`; provider-specific
transport selection is still disabled in the current UI, so ordinary PTY
remains active and peer messages remain the collaboration bus. Editor cards
are RAM only behind `editorCardsEnabled` and never enter schema v12.
The Tauri build bundles the Rust `paintade` and `paintade-mcp` bridge helpers
inside the app resources; provider cards therefore retain peer access after
installation instead of depending on a developer checkout.
The command dock parses German and English commands with an `IntentParser`
port (`apps/desktop/src/intent.ts`): send-task, open/focus/close/show-all/
arrange/browser intents, fuzzy + Kölner-phonetic name matching, negation
cancelling, then the `Name: body` form, a bare provider word, and finally the
focused/sole agent as the typed fallback. Named sends that do not resolve
fail with the open-agent list rather than typing into a random PTY.
Worktree-Isolation ist überall opt-in (`wt:`/`worktree:`/`iso:` im Dock,
`worktree`-Flag auf `agent_spawn`/`peer_spawn`/MCP): der Agent läuft in
`<repo>/.paintade/worktrees/<callsign>` auf Branch `paintade/<callsign>`,
ab dem HEAD des Quell-Workspace; Projektseiten-Sichtbarkeit strippt das
verwaltete Segment vor dem Pfadvergleich. Der Lifecycle schließt über
`wt: clean` bzw. die "Clean worktrees"-Suche: `worktree_prune` entfernt
nur saubere Managed-Checkouts — offene Karten, dirty/locked Checkouts
(`git worktree remove` verweigert selbst) und ungemergte Branches
(`git branch -d`, nie `-D`) bleiben immer stehen. `wt: merge` (bare oder
mit Slug, auch "merge worktree <name>") landet `paintade/<slug>` per
`git merge --no-edit` auf dem Haupt-Checkout; Konflikt → `merge --abort`
mit restauriertem Tree, danach räumt derselbe Pfad Checkout und Branch ab
(offene Karten bleiben als "open card" gemergt aber stehen). Ein schon
laufender Git-Sequenzer im Haupt-Checkout (Merge, Cherry-Pick, Revert,
Rebase, Squash) wird vorher erkannt und fail-closed abgelehnt, damit der
Cleanup-Abort nie einen fremden Zustand verwirft. Eine 10-s-Host-Sweep
pro Agent-Workspace füllt den `±files +a −d`-Diff-Chip im Kartenkopf
(`agent://diff`, `agent_diffs`-Seed nach Reload). Die Attention-Inbox
sammelt wartende Provider-Karten plus agent-seitige OSC-Notifications
(`ESC ] 9` / `ESC ] 777`, vom Host direkt aus dem PTY-Stream geparst und
sanitisiert) in einem Dock-Popover; Klick fokussiert die Karte. `OSC 9;4`
(ConEmu/Windows-Terminal-Fortschritt) rendert eine 3-px-Leiste an der
Kartenunterkante (`agent://progress` + `agent_progress`-Seed; Zustände
normal/error/indeterminate/warning, Exit und state 0 räumen auf). Klick
auf den `±`-Chip öffnet den echten `git diff HEAD` (plus Untracked-Liste,
256-KiB-Cap) als modales Sheet. Rechtsklick auf den Kartenkopf öffnet ein
Kontextmenü (Focus / Reveal workspace / Export transcript… / Restart /
Close — dieselben Helfer wie die Dock-Verben; Rechtsklick im Terminal
behält seine eigene Bedeutung). `restart <name>` respawnt
Provider/Name/Workspace/Frame unter der stabilen Agent-ID (Ausweg aus der
`AGENT · ERROR`-Sackgasse; Worktree-Karte behält ihr Checkout) und ist
wegen der Session-Zerstörung wie ein Close bestätigungsgatet; `export
<name>` schreibt das ANSI-bereinigte Scrollback über den Save-Dialog in
eine Datei; `rename <name> to <new>` ändert den Anzeigenamen (Layout
persistiert zuerst, Bridge-Token bleibt gültig); `all: <body>` sendet
eine User-Aufgabe an alle Provider-Karten unter einem einzigen armed
Confirmation-Slot (Shell-Karten ausgenommen, Teilausfälle werden im
Report benannt, Timeout stellt jede Karte auf `TASK · IDLE` zurück).
`⌘=`/`⌘−`/`⌘0` zoomen die Terminal-Schrift live (8–24 px, session-only,
Refit passt cols/rows an) und greifen auch bei fokussiertem Terminal.
Windows
und Linux laufen mit `decorations: false` + DOM-Titelleiste (Drag-Region,
Min/Max/Close); macOS behält Overlay-Titelleiste und Traffic Lights.

## Produktmodell

PaintADE ist eine native macOS-App für mehrere CLI-Agenten. Die App verwaltet
Fenster, PTYs, Agent-Identitäten, Projekte, Voice, Persistenz und den lokalen
Bridge-/MCP-Zugang. Die Agenten bleiben eigenständige Peers.

## Product language

The current product surface is English-only: menus, onboarding, cards, command
feedback, confirmations, voice prompts, TTS defaults and bundle permission
descriptions use English. Stable protocol values and filesystem names remain
unchanged. German parser aliases and speech vocabulary may remain internally as
backward-compatible input recognition, but they are not presented as product
copy.

Wichtig: Für den Peer-Pfad braucht niemand eine Lead- oder Orchestrator-Rolle.
Ein Agent kann bei Bedarf selbst `paintade_spawn` beziehungsweise
`paintade peer_spawn` benutzen. Der frühere Claim-/Heavy-Run-/Orchestrator-
Stack ist entfernt. Der explizite Board-Pfad bleibt als kleine, getrennte
Kompatibilität für bestehende UI-/Workspace-Daten erhalten; er ist weder
Voraussetzung für Peer-Kommunikation noch Teil des MCP-Peer-Vertrags.

**Board is compatibility only; peer is the product path.** Board-Verben und
Board-Lead-UI bleiben für vorhandene Legacy-Workflows und Daten sichtbar,
werden aber als optional/compatibility gekennzeichnet. Neue Zusammenarbeit,
MCP-Aufrufe, Voice und der Gate-A-Happy-Path verwenden direkte PeerMessages.

## Erststart und Onboarding

Ein leerer Workspace legt beim ersten Start nicht mehr automatisch zwei
Provider-Karten an. Stattdessen öffnet PaintADE ein versioniertes,
sessionübergreifendes Onboarding-Panel im eigenen Fullscreen-Space. Solange es
sichtbar ist, bleibt es als modales Vordergrund-Panel über Agenten- und
Browserkarten verankert; bei einem kurzen Fullscreen-Screen-Randfall wartet es
auf einen gültigen Workspace-Fensterrahmen, statt eine leere Ghost-Fläche am
Bildschirmrand zu zeigen. Die feste Karte passt sich außerdem an die reale
Displayhöhe an und besitzt bei langen Provider-/Setup-Listen einen Scrollbereich.
Es führt durch:

1. kurze Orientierung zu Canvas, Peers und optionaler Voice;
2. einen rein lesenden PATH-Check für die lokalen Provider-CLIs und die
   sichtbare Capability (`native-mcp`, `cli-fallback` oder `unavailable`);
3. die Auswahl der Standardseite oder eines neuen/geöffneten Projekts;
4. die session-lokale Provider-Berechtigung für neue Agenten (`Normal`, `Auto`
   oder `CLI-YOLO`; der riskantere `YOLO`-Pfad verlangt weiterhin eine
   ausdrückliche Bestätigung);
5. die optionale Interaktionswahl. `Text only` ist der sichere Standard und
   hält Mikrofon, Buddy, Voice-Dock und Sprachrückmeldungen ausgeschaltet.
   `Enable Voice` zeigt Fusion Push-to-talk und die optionalen Grok-Voice-
   Bedienelemente; eine Mikrofon-Session startet erst bei tatsächlicher
   Nutzung. Grok Realtime verwendet die bestehende Grok-/SuperGrok-OAuth-
   Sitzung; `Text only` lässt diesen Pfad ausgeschaltet;
6. den Start eines ausgewählten Agents und eine feste, harmlose
   Beispielaufgabe als normale `PeerMessage`;
7. einen echten Abschlussbildschirm, bevor die Fläche wieder freigegeben wird.

Die Beispielaufgabe nutzt denselben User-Peer-Versand und dasselbe flüchtige
Command-Feedback wie der normale Command-Dock. Der Auftragstext wird ins
Terminal geschrieben; die PeerMessage speichert den Status
(`queued` → `delivered` nach dem PTY-Write). Der Onboarding-Zustand speichert nur Navigation,
Provider-ID, Setup-Auswahl und stabile Session-Referenzen; Eingabetext und
Verlauf werden nicht darin abgelegt. Ein unterbrochener Ablauf wird beim nächsten App-Start nicht
automatisch erneut eingeblendet; **View → Open onboarding again…** ist der
bewusste Reopen-Pfad. Bei einem vorhandenen gespeicherten Workspace wird die Karte
restauriert und das Onboarding nicht störend eingeblendet. Über **View →
Open onboarding again…** kann es jederzeit wieder gestartet werden.

PaintADE selbst hat kein Abo. Provider- und Sprachkosten entstehen nur bei den
jeweils gewählten externen Diensten; deshalb erklärt das Onboarding den
Text-only-Pfad und die optionalen Voice-/Cloud-Wege ausdrücklich.

## Entfernt: Claim-/Heavy-Run-/Orchestrator-Stack

Die frühere TaskActivity-/Claim-Lifecycle, RunCenter-/RunModel-/RunBriefing-
Logik, Run-Events und -Entscheidungen, Research-Release-Kopplung, Run-
Wakeups/Receipts, OpenCode-Run-Steuerung, Canvas-Edges und die zugehörigen
Run-/Task-/Research-CLI-Verben sind nicht mehr im Swift-Target verdrahtet.
`paintade` akzeptiert nur noch den Peer-Vertrag, Workspace-Befehle und die
expliziten Board-Kompatibilitätsverben `spawn`, `assign`, `result`, `collect`
und `board`; das MCP-Toolset bleibt ausschließlich Peer/MCP. Die Board-Verben
sind kein alternativer MCP-Peer-Vertrag und kein Happy-Path-Einstieg.

Die frische SQLite-Struktur erzeugt keine alten Claim-/Run-Tabellen mehr.
Vorhandene Datenbanken werden bei der Migration nicht gelöscht: alte Tabellen
bleiben als nicht verwendete historische Daten liegen und werden von der
aktuellen App weder gelesen noch geschrieben. Die Schema-Version wird vor
jedem Schreibzugriff geprüft; Migrationen laufen in einer SQLite-Transaktion
und werden bei einem Fehler vollständig zurückgerollt. Eine unsupported
future-Version bleibt unverändert.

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

Beim Spawn ist nur `provider` verpflichtend. `name` und `task` sind optional.
Ein Öffnen ohne ausdrücklichen Auftrag bleibt idle: keine Peer-Nachricht und
kein PTY-Wake-up, bis jemand wirklich Arbeit zuteilt. Voice darf dafür keinen
Welcome-, Inbox-Check- oder Initialize-Text erfinden. Die MCP-
`initialize.instructions` beschreiben nur Fähigkeiten und dürfen den Provider
nicht zum Tool-Polling beim Start bewegen. Ein User-/Voice-Auftrag im eigenen
Terminal bleibt Verantwortung des empfangenden Agents: kleine Arbeit selbst
erledigen; bei anderem Provider, paralleler Hilfe oder einem ausdrücklichen
Nutzerwunsch nach weiteren Agents `paintade_spawn` nutzen und nur den
Teilauftrag senden. Den ganzen Auftrag abgeben und stillstehen bleibt
verboten. Kein Agent muss dafür Orchestrator sein. Ohne Namen vergibt PaintADE aus einem
gemeinsamen Pool kurzer, englisch gut
sprechbarer PaintADE-Callsigns (`Piko`, `Keno`, `Tavi`, `Rumi`, `Zeno`, `Nemi`,
`Lumo`, `Bimo`, `Arlo`, `Nova`, `Cleo`, `Otis`, `Piper`, `Atlas`, `Rowan`,
`Vega`, `Pixel`, `Sable`, `Echo`, `Hazel`, `Jasper`, `Willow`, `Clover`,
`Indigo`) zunächst immer einen noch freien Basisnamen. Erst wenn alle
Basisnamen gleichzeitig belegt sind, wird eine nummerierte Variante wie
`Keno 2` verwendet. Ein User-/Voice-Erstauftrag wird gespeichert und als
Klartext ins neue Terminal geschrieben. Ein Agent-zu-Agent-Erstauftrag bleibt
eine Inbox-Nachricht mit Wake-up. CLI und MCP
verwenden denselben Vertrag: `paintade peer_spawn codex --task "…" --thread
<conversation_id>` ist gültig, ebenso `paintade_spawn` mit nur `provider` oder
mit `conversation_id`. Ein gefährlicher User-/Voice-Erstauftrag wird zunächst
als idle Agent geöffnet und erst nach derselben SafetyGate-Bestätigung wie ein
Peer-Send ins Terminal geschrieben; Agent-zu-Agent-Spawns bleiben intern
ungegated.

`paintade_preview` ist die kleine Präsentationsfläche für Agent-Ergebnisse:
Es akzeptiert genau eine `http`/`https`-URL (auch einen lokalen Dev-Server) oder
einen relativen `.html`/`.htm`-Pfad. Bei Agent-Aufrufen wird der Pfad gegen den
Workspace des aufrufenden Agents geprüft und die Browserkarte mit dessen Namen
attribuiert; eine alte Task-ID ist dafür nicht nötig. Lokale Datei-Previews
bleiben auf die laufende Sitzung beschränkt und werden nicht als Browserkarten
persistiert. Die Karte extrahiert keinen DOM-Inhalt und öffnet keine beliebigen
Datei- oder Custom-Scheme-URLs. Aus einer lokalen HTML-Preview heraus sind
nur Loopback-`http`/`https`-Adressen erlaubt, kein öffentliches Netz.

`peer_inbox` ist im Agent-/MCP-Kontext ein Pull-Kanal:

- Standardlimit: 20; hartes Limit: 50.
- Nur ungelesene Nachrichten werden geliefert.
- Ein erfolgreicher Pull markiert sie als gelesen/zugestellt; eine reine
  Wake-up-Nachricht verbraucht sie nicht.
- Der Pull markiert nur die tatsächlich gelieferten Zeilen — das längste
  Präfix, das noch in das 480-KiB-Response-Budget der Bridge passt — in einer
  SQLite-Transaktion. Der Rest bleibt ungelesen und kommt beim nächsten Pull
  nach; bei einem Fehler wird vollständig zurückgerollt. Statusupdates
  verwenden einen SQL-Compare-and-Swap gegen den beim Lesen beobachteten
  Status; ein CAS-Miss rollt den gesamten Batch zurück, statt die Zeile still
  zu überspringen.
- Ein verspäteter Wake-Fehler darf nur eine weiterhin ungelesene `queued`-
  Nachricht annotieren. Bereits gelesene, laufende oder terminale Nachrichten
  bleiben unverändert; identische Callbacks sind idempotent.
- Alte Nachrichten werden gezielt mit `peer_get` gelesen, nicht durch erneutes
  Abrufen einer großen Inbox.
- Eine autorisierte Plain-User-Shell erhält eine User-Ansicht und bewegt nicht
  den Inbox-Cursor eines Agenten; die konsumierende Semantik gilt für die
  identitätsgebundene Agenten-Inbox.
- In der User-CLI ist `paintade peer_inbox` ausdrücklich ein nicht-
  konsumierender **workspace message dump**: Er liest die gespeicherten
  Peer-Nachrichten in einem begrenzten Ausschnitt, markiert nichts als gelesen
  und bewegt keinen Agenten-Cursor. Agenten-/MCP-Aufrufe bleiben beim
  ungelesenen, transaktionalen Pull für die konkrete Ziel-Agent-ID.
- Shared-, Thread- und Agent-Memory wird nur bei Bedarf über Tools gelesen und
  nicht pauschal in jeden Prompt kopiert.
- Ein nicht-operationaler SQLite-Store wird auch in den lesenden Peer-/Memory-
  Fassaden als Persistenzfehler gemeldet; ein leerer Query-Rückgabewert darf
  keinen scheinbar leeren Inbox- oder Memory-Zustand vortäuschen.
  `peer_get` mappt Query-Fehler auf Persistenz und nicht auf `notFound`. Ein
  CAS-Miss beim Complete ist `conflict` (idempotent bei gleichem Endstatus).
  Activity-Overview und Settings melden eine nicht lesbare Peer-Historie
  explizit statt „0 Nachrichten“.

Die sichtbare Provider-Capability beschreibt ausschließlich den MCP-Zugang der
jeweiligen Karte: `native-mcp` bedeutet, dass der provider-eigene, session-lokale
MCP-Pfad den gebündelten PaintADE-Helper erreicht; `cli-fallback` bedeutet, dass
die capability-geschützte PaintADE-CLI verfügbar ist; `unavailable` bedeutet,
dass keiner der beiden Pfade sicher vorbereitet werden konnte. Die Matrix ist:

| Provider | Native Voraussetzung | Ohne nativen Pfad |
| --- | --- | --- |
| Claude, Codex | gebündelter Helper und session-lokale Provider-Konfiguration | `cli-fallback` |
| OpenCode | reguläre JSON/JSONC-Konfiguration enthält einen strukturierten `paintade`-Server mit dem gebündelten Helper | `cli-fallback` |
| Gemini, Qwen | verifizierte native Konfiguration, gültiger Workspace und temporäre Workspace-Lease | `cli-fallback` |
| Grok und sonstige Provider | `cli-fallback` | `unavailable` |

Fehlt bei Gemini oder Qwen die verifizierte native Konfiguration, fällt die
Karte trotz gültigem Workspace bewusst auf `cli-fallback` zurück. Fehlt
zusätzlich die CLI-Fallback-Installation, wird jede Zeile zu `unavailable`. Die Karte zeigt diese Capability direkt im Titel; ein
fehlgeschlagener MCP-Setup-Versuch wird nicht als erfolgreicher Native-Pfad
ausgegeben.
Bei `cli-fallback` bzw. `unavailable` zeigt die Karte zusätzlich eine konkrete
englische Hilfestellung. Für OpenCode nennt sie ausdrücklich die Voraussetzung
eines strukturierten PaintADE-MCP-Servers; eine bloße oder unstrukturierte
Konfigurationsdatei wird nie als `native-mcp` behandelt.

Die Karten-Identität erreicht den MCP-Helper über eine karten-eigene
`KEY=VALUE`-Datei unter `<bridge>/mcp-env/<agent-id>`: Provider-CLIs reichen
das Eltern-Environment nicht zuverlässig an stdio-MCP-Kinder weiter (Codex
scrubbt es bis auf eine kleine Allowlist), deshalb tragen argv und
session-lokale Konfiguration nur den nicht-geheimen `--env-file`-Pfad, während
die Datei selbst Token, Agent-ID und Bridge-Pfad mit 0600 im ohnehin
beschränkten Bridge-Verzeichnis liegt. Der Helper akzeptiert aus der Datei
ausschließlich die acht bekannten Identitätsschlüssel, eine bereits
gesetzte Umgebungsvariable gewinnt immer, und die Datei wird beim Schließen
der Karte, bei einem fehlgeschlagenen Launch und beim Token-Revoke entfernt.
Gemini- und Qwen-Leases bleiben davon bewusst ausgenommen: Eine
Workspace-Lease kann von mehreren Karten geteilt werden und kann deshalb
keine karten-eigene Identität tragen; dort erben die MCP-Kinder die
PTY-Umgebung wie bisher.

## Sichtbare Agenten- und Auftragszustände

Jede Agentenkarte zeigt ihren dauerhaften Status als leisen Metadatenlauf in
derselben Kopfzeile wie Provider, Capability und Berechtigungsmodus. Es gibt
keine separate Statusfläche: normale Zustände verwenden dieselbe `·`-Trennung
und Typografie wie die Nachbarwerte; Fehler werden zurückhaltend rot markiert.
Die vollständige Detail- bzw. Fehlerursache bleibt über Tooltip und
Accessibility-Text erreichbar. Die gemeinsame Projektion verwendet:

- `AGENT · STARTING` und `AGENT · READY` für den Karten-Lifecycle;
- `TASK · CREATED`, `DELIVERED`, `IN PROGRESS`, `COMPLETE` und `ERROR` für
  den Peer-Auftrag;
- konkrete Fehlerarten wie `CLI missing`, `Workspace unavailable`,
  `Provider startup not confirmed`, `Provider exited`,
  `Peer channel unavailable` und `Persistence error`.

`queued` wird für Menschen als `CREATED` angezeigt. Ein User- oder Voice-
Auftrag wird als Klartext ins Zielterminal geschrieben; `DELIVERED` gilt dort
nach dem erfolgreichen PTY-Write, nicht nach einem Inbox-Pull. Agent-zu-Agent
bleibt beim Inbox-Vertrag: ein PTY-Wecksignal ist kein Zustellbeleg, `DELIVERED`
kommt erst nach `paintade_inbox`. Auch ein queued-Auftrag mit fehlgeschlagenem Wake-up wird
rot als `TASK · ERROR` erklärt, statt den Nutzer auf Terminal-Output zu
verweisen. Dieselbe Statusprojektion wird in Agentenkarte, Aktivitätsübersicht,
Fokusleiste und Command-Suche verwendet; Icon, Text und Farbe ergänzen sich
und die Erklärung ist als Tooltip/Accessibility-Text verfügbar.
Wenn ein Provider unerwartet beendet wird, bleibt die Karte als `AGENT · ERROR`
mit Exit-Ursache sichtbar; Prozessende wird niemals als User-Close oder als
erfolgreiche Zustellung behandelt.

Die externe Laufzeit bleibt ebenfalls begrenzt: Die Bridge besitzt pro
PaintADE-Prozess eine `flock`-basierte `instance.lock`; eine zweite App-Instanz
beendet sich fail-closed, bevor sie Session-, Inbox- oder Outbox-Dateien leert.
`session.json` wird beim geordneten Stop entfernt, und verwaiste Request-,
Response- und temporäre Bridge-Dateien werden nach einer kurzen TTL bereinigt.
Bridge-Requests werden vor dem JSON-Parsing über einen owner-only,
`O_NOFOLLOW`-Descriptor auf 128 KiB begrenzt; Responses sind auf 512 KiB
begrenzt. App-seitige Response-Payloads werden bereits bei der JSON-Erzeugung
mit einem 480-KiB-Budget abgebrochen; ein übergroßes oder ungültiges Payload
wird als begrenzter `unavailable`-Response gemeldet. Inbox und Outbox müssen
reguläre Verzeichnisse sein: Symlinks oder Dateien brechen den Bridge-Start
ab, statt dass ein Watcher oder Cleanup ihnen folgt. Ein reiner
Mode-Enforcement-Fehler veröffentlicht weiterhin keine User-Session und lässt
nur den begrenzten Agent-Transport bestehen. Der newline-delimited MCP-stdio-Reader verwirft überlange
Request-Zeilen streaming-basiert und synchronisiert sich danach auf die
nächste Zeile, statt vor der Größenprüfung eine unbeschränkte Zeile zu
allozieren. CLI und MCP verwenden für einen einzelnen Bridge-Aufruf ein
endliches Timeout und melden einen Timeout separat von einer bestätigten
Zustellung.

Der getrennte Board-Kompatibilitätspfad unterscheidet beim PTY-Versuch
`written`, `queued` und `rejected`. Bei einer Ablehnung wegen leerem/zu großem
Input oder voller Eingabewarteschlange wird kein neues Board-Assignment als
queued persistiert; die regulären Timeout-Callbacks bleiben ausschließlich
für bereits persistierte, tatsächlich wartende Board-Einträge zuständig.

Qwen verwendet `.qwen/settings.json` als session-lokale Lease. `.qwen` und
`settings.json` müssen reguläre, nicht verlinkte Pfade sein; eine Recovery-Datei
wird vor der verwalteten Konfiguration veröffentlicht und erlaubt nach einem
App-Absturz die Wiederherstellung der unveränderten Nutzerkonfiguration. Die
Recovery prüft zusätzlich die Prozess-Startidentität. Gemini verwendet dieselbe
Vorveröffentlichungs- und Identitätsregel. OpenCode wird nur lesend und
strukturell aus JSON/JSONC geprüft; ein unvollständiger Probe darf nie
`native-mcp` vortäuschen. Provider-PTYs starten nicht mehr in einem gelöschten
Workspace und werden über eine identitätsgeprüfte Prozesswurzel beendet. Der
Provider-Handoff ersetzt die Bootstrap-Shell durch `exec`, damit ein
unerwarteter CLI-Exit die echte Prozesswurzel erreicht und als sichtbarer
Kartenfehler projiziert wird; die für interaktive macOS-Provider benötigte
`TMPDIR`-Umgebung wird dabei an den PTY weitergereicht. Die Readiness-Prüfung
akzeptiert nur provider-eigenes Chrome; Grok benötigt neben dem Composer den
stabilen Build-Footer, damit eine bloße Shell-Ausgabe nicht als `READY` gilt.
Grok Realtime begrenzt die Audio-Pufferung auf den neuesten Frame, trennt
Control-Nachrichten vom Audio-Versand und beendet Start/Handshake mit festen
Timeouts. Die native AVAudio-Eingabe versucht macOS Voice Processing/AEC;
wenn die Audio-Route dadurch ein inkompatibles Kanal-Layout meldet, wird der
Start automatisch ohne AEC wiederholt. Ein lokaler Output-Gate blockiert
Mikrofon-Uploads während der eigenen Antwort und bleibt auch im Fallback aktiv.
Audio-Ausgabe wird zusätzlich gegen die aktuelle Laufzeitgeneration und den
laufenden AVAudio-Engine-Zustand geprüft; beim Stop werden geplante
Player-Puffer und die Eingabe-Tap-Installation synchron entfernt. Ein
Verbindungsfehler räumt Voice-Zustand, TTS-Unterdrückung und offene
Voice-Bestätigungen gemeinsam auf. Mehrere Function-Calls einer Realtime-
Antwort werden gesammelt und erst nach einem einzigen `response.create`
fortgesetzt; dieser Folge-Response wartet außerdem, bis bereits eingeplantes
lokales Audio weitgehend abgespielt ist. Ein nicht behebbarer Audio-Startfehler
zeigt den betroffenen Startschritt und den OSStatus im flüchtigen Feedback an.

Die nativen Grok-Realtime-Tools folgen demselben Peer-Vertrag: `paintade_send`
legt eine normale `PeerMessage` an und schreibt den Auftragstext direkt ins
Zielterminal. Die Sternschnuppe ist der sichtbare Hand-off — vom Buddy, wenn
er sichtbar ist, sonst vom Command-Dock zur Karte. Der Agent soll die Zeile
im Terminal bearbeiten und nicht erst
`paintade_inbox` ziehen. `paintade_spawn_agent` öffnet zuerst eine idle Karte;
ein Erstauftrag wird nur dann angelegt und eingetippt, wenn der Nutzer in
derselben Äußerung tatsächlich Arbeit vergeben hat. Voice pollt Inbox, Memory
oder Agentenlisten nicht beim Session-Start und erfindet keinen Welcome- oder
Inbox-Check. Agent-zu-Agent bleibt beim Inbox-Wake. Schlägt eine echte Erstnachricht
fehl, nimmt PaintADE die neue Karte vor der Fehlermeldung zurück; falls auch
das Persistieren des Rollbacks scheitert, wird stattdessen ein explizites
`partial`-Ergebnis mit stabiler Agent-ID und Retry-Hinweis geliefert. Der
Realtime-Handler verwendet dafür ausschließlich den Peer-Bus.

Bestätigungen für Voice-Sends, gefährliche Erstaufträge und Close-Aktionen halten stabile Agent-/Browser-
IDs statt flüchtiger Namen und verfallen nach 20 Sekunden. Beim asynchronen
Voice-Rewrite wird der einzelne Confirmation-Slot bereits während der
Vorbereitung reserviert, sodass ein zweiter Auftrag die wartende Aktion nicht
ersetzen kann. Ein Realtime-Verbindungsfehler löscht diesen Zustand ebenfalls.
Ja-/Nein-Phrasen gelten nur als ganze Äußerung: „I will do it tomorrow“
bestätigt nichts.

Fusion Voice, Grok Realtime und User-Bridge-Mutationen teilen einen globalen
`ConfirmationCoordinator` mit genau einem Pending-Slot und 20 Sekunden TTL.
Eine zweite gated Action wird abgelehnt; `Yes`/`No` bzw. ein Ablauf aktualisiert
die ursprüngliche flüchtige `CommandFeedbackEntry` (`cancelled`/`expired`).
Grok-Send, Bild-Sends, gefährliche Erstaufträge und Agent-/Browser-Schließen
verwenden denselben Slot. Ein Grok-`paintade_confirm_*` mit `approved: true`
ist kein User-Ja: Freigabe kommt nur über eine klassifizierte Nutzeräußerung
(Dock oder abgeschlossenes Realtime-Transcript). `approved: false` darf die
Aktion abbrechen. Agent-zu-Agent-Peer-Sends und -Spawns über die Bridge bleiben
bewusst ungegated.

`paintade_inbox` in der Voice-Oberfläche ist eine nicht-konsumierende
Benutzeransicht: Sie zeigt nur ungelesene, nicht-terminale Peer-Nachrichten,
deren stabile `targetAgentID` zu einer aktuell geöffneten Agentenkarte gehört.
Nachrichten für geschlossene oder ersetzte Karten sowie alte Board-Daten
werden nicht als aktuelle Inbox-Aufträge ausgegeben. Die Ansicht
markiert nichts als gelesen; der jeweilige Agent holt seine Nachrichten weiter
über den normalen MCP-`paintade_inbox`-Pull.
Die Voice-Zusammenfassung spricht dabei nur Absender, Ziel und stabile
Nachrichten-ID aus; der dauerhafte Body wird nicht automatisch an Grok
übergeben oder vorgelesen. Das JSON der Voice-Inbox und der Voice-Send-
Ergebnisse enthält ebenfalls keinen `body`. Der Body bleibt ein bewusster
`paintade_get_message`-Schritt auf dem Agent-/MCP-Pfad.

## Voice: zwei bewusst getrennte Pfade mit auswählbarem STT

Voice ist eine Opt-in-Oberfläche. Neue Installationen starten im Modus
**Text only**: Der Command-Dock bleibt vollständig nutzbar, der linke Bereich
nimmt keinen Mikrofon-/Grok-Platz ein, und TTS steht auf `off` (visuelles
Feedback bleibt die Quelle der Wahrheit). Unter **Settings → Voice** lässt
sich die Voice-Oberfläche ausdrücklich einschalten und TTS unabhängig davon
als `Off`, `System`, `Piper`, `Qwen` oder `Grok TTS` wählen. Ein neuer Groq-
oder DashScope-Key verändert den ausgewählten Sprachmodus nicht automatisch;
Cloud-Nutzung bleibt eine bewusste Auswahl. Unter **Settings → Voice → Speech
to text** stehen `Auto`, `Grok STT`, `Groq Whisper` und `On-device` getrennt
zur Auswahl. `Text only` verhindert Mikrofon- und Realtime-Nutzung, einschließlich
Fusion-Hold-to-Talk auf der Control-Taste; wer auch
Sprachprovider-Nutzung vermeiden möchte, lässt die separate TTS-Auswahl auf
`Off`.

1. **Grok Realtime Voice:** native xAI-Realtime-WebSocket-Verbindung über die
   bestehende Grok-/SuperGrok-OAuth-Sitzung in `~/.grok/auth.json`. Standard:
   Modellalias `grok-voice-latest`, Stimme `eve`, Idle-Abschaltung nach 120 s.
   Der Pixel-Buddy sitzt im PaintADE-Workspace; die Infoblase bleibt in der
   aktuellen Oberfläche verborgen. Im persistenten unteren Command-Dock zeigt
   ein eigener Waveform-Schalter den Zustand: grau = off, amber = starting,
   mint = active, rot = error. Dock-Klick, Buddy-Klick und `⌥⌘V` verwenden
   denselben Start-/Stop-Toggle. Der Transport ist aktuell Grok-only und
   verwendet OAuth; ein generischer Realtime-API-Key-/OpenAI-Transport ist
   noch nicht verdrahtet und PaintADE fragt dafür bewusst keinen Key ab. Die
   Session fordert für die sichtbare Eingabe-Transkription xAIs natives
   `grok-transcribe` an. Realtime sendet bewusst keine optionalen Keyterms,
   weil der aktuelle OAuth-Backendpfad einen größeren Payload schon beim
   Session-Update ablehnt; der separate Grok-STT-Pfad sendet höchstens 30
   deterministische Kernbegriffe. Das größere Glossar bleibt lokal.
2. **Fusion Voice:** klassisches Push-to-talk mit gedrückter Control-Taste.
   Der STT-Pfad ist auswählbar: `Grok STT` nutzt die bestehende Grok-/SuperGrok-
   OAuth-Sitzung und xAIs Speech-to-Text-Endpunkt, `Groq Whisper` nutzt den
   separaten Groq-Key, `On-device` nutzt macOS; `Auto` bewahrt die historische
   Groq-dann-macOS-Reihenfolge. Grok- und Groq-Anfragen fallen bei einem
   Transport-/Providerfehler auf den jeweils nächsten verfügbaren Pfad zurück.
   Parser/LLM-Router und SafetyGate bleiben unverändert.

Wenn Grok Realtime aktiv ist, unterdrückt PaintADE seine normalen TTS-
Bestätigungen, damit nicht zwei Stimmen gleichzeitig sprechen. Außerhalb der
Realtime-Session kann Grok TTS mit derselben Stimme als normale
Bestätigungsstimme verwendet werden; danach greifen Qwen, Piper oder die
macOS-Systemstimme als Fallbacks. Fusion kann ohne Groq-Key die lokale
macOS-Spracherkennung verwenden. Groq ist optionales Cloud-STT plus Intent-
Routing und Voice-Task-Rewrite; xAI/Grok-STT und Grok-TTS verwenden denselben
lokalen OAuth-Store wie die Realtime-Verbindung; DashScope ist optionales
Cloud-Qwen-TTS.

Eine über `paintade_send` angenommene Grok-Voice-Aufgabe wird visuell als
blau-lilaner Neonpunkt mit kurzer Nachziehspur dargestellt. Start ist der
Buddy, wenn er sichtbar ist, sonst das Command-Dock. Der Zielpunkt ist im
normalen Canvas die Agentenkarte und im Fokusmodus die sichtbare Agentenzeile
im Rail. Die Sternschnuppe ist die Präsentation des Hand-offs; `delivered`
gilt nach dem PTY-Write des Auftragstexts.

Fehler der Grok-Realtime-Verbindung erscheinen zusätzlich als rote `ERROR`-
Zeile im flüchtigen Command-Verlauf und mit der konkreten Ursache im Dock-
Tooltip/Accessibility-Text. Die absichtlich verborgene Buddy-Blase ist damit
nicht mehr die einzige sichtbare Fehlerquelle. Der Buddy ist eine
Workspace-Affordanz und wird weder zum Key- noch zum Main-Window; ein
sichtbarer **Hide Voice Buddy**-Button blendet ihn aus, ohne die Voice-
Einstellungen aus dem Dock oder Settings zu entfernen. Das Ausblenden stoppt
eine laufende Voice-Session nicht; nur der separate Voice-Stop beendet Audio.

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
- `paintade_list_images` liefert gespeicherte Buddy-Bildartefakte nur als
  Metadaten mit stabiler ID und Anzeigename. `paintade_send` kann mit einer
  ausdrücklich gesetzten `image_id` genau ein solches Bild als Referenz in den
  Ziel-Workspace kopieren und als workspace-relativen Pfad in den Voice-
  Auftrag aufnehmen; absolute lokale PaintADE-Pfade werden nicht dauerhaft
  in Peer-Bodies geschrieben. Der Ziel-Agent benötigt dafür einen Workspace.
  Ein manueller Bild-Drop ist davon getrennt und darf keine Peer-Nachricht
  erzeugen.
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
Beim Kaltstart darf ein fehlendes `NSScreen.main` PaintADE nicht headless
zurücklassen: Der Hintergrund verwendet dann zuerst den Displayrahmen unter
dem Mauszeiger und anschließend den ersten verfügbaren Screen, bevor der
Workspace restauriert oder ein Provider gestartet wird.

Fullscreen und Fenstermodus sind ein serialisierter AppKit-Übergang. Vor dem
Eintritt wird der aktuelle normale Hintergrund-Frame als Rückkehrziel gehalten;
beim Austritt wird er gegen die aktuelle sichtbare Displayfläche validiert und
bei einem Displaywechsel geklemmt. Während `willEnter`/`willExit` bis zum
bestätigten `didEnter`/`didExit` ignoriert PaintADE systembedingte Child-Window-
Move-/Resize-Callbacks für die Layout-Persistenz. Danach werden die
kanonischen Weltframes der Agenten und Browserkarten einmal neu projiziert,
inklusive Fokus-/Overview-Darstellung und Overlays. Ein zweiter Toggle während
der Transition wird nur als finales Ziel vorgemerkt; ein bounded Watchdog nutzt
bei ausbleibendem AppKit-Callback den tatsächlich beobachteten Modus und lässt
keine veraltete Startup-Fullscreen-Absicht wiederaufleben. Kein Overlay darf
für diesen Zwischenzustand auf `NSScreen.main` ausweichen.

Der In-App-Command-Dock, der flüchtige Feedback-Streifen, die Command-Suche,
Activity-Übersicht und Settings bleiben als Child-Windows am PaintADE-
Hintergrund verankert. `.stationary`-Floating-Panels sind für diese Flächen
nicht zulässig: Beim Wechsel in eine andere App oder einen anderen Desktop
müssen sie mit der PaintADE-Space verschwinden und beim Zurückkehren dort
wieder erscheinen. Nach einem Space-/Fullscreen-Reorder werden die Terminal-
Geschwister zuerst wiederhergestellt; anschließend reasserten Settings und
Onboarding ihre eigene Child-Window-Reihenfolge, damit eine geöffnete
Einstellungsfläche interaktiv über den Terminalkarten bleibt.

Der aktuelle Arbeitsstand enthält zusätzlich die Spawn-Weitergabe von
Quell-Agent, Spawn-Tiefe und Actor-Identität. Das verhindert, dass ein
Agent-Spawn versehentlich als unabhängiger Main-Screen-Spawn behandelt wird.

UI-Orientierung:

- Fullscreen-PaintADE mit wählbarem Pixel-Wallpaper.
- The Settings panel starts on an `Overview` with the current interaction mode,
  speech output, connection status and a path guide from text-only through
  on-device/cloud speech to Grok Realtime. It has grouped navigation for
  `Setup`, `Workspace`, and `App`: `Connections`, `Voice`, `Agent rights`,
  `Workspace`, `Shortcuts`, `App safety`, and `Activity`. Each page shows a
  compact live status summary; `App safety` and `Agent rights` explicitly
  describe their separate scopes. Settings is reachable from the dock,
  **View → Settings…**, and `⌘,`; reopening it returns to the Overview. The
  read-only Activity overview is also directly reachable from
  **View → Mission Control…** (`⌥⌘M`), the command search, and **+**.
- Mission Control is a movable two-tab map: **Team** (open agents and
  browser cards) and **Notes** (shared workspace notes). It has a close
  button and still dismisses with `Esc` or an outside click. Notes use
  human titles, an add field, click-to-expand body and delete — not a key
  dump, pin UI or always-open detail pane. Search appears once there are
  several notes. The sticky note stays its own panel; a command-only
  checklist remains behind “Show progress”. Memory, progress and the sticky
  note persist in reserved shared-memory keys (`paintade.progress`,
  `paintade.sticky`, `paintade.pins`) so agents can already read or write
  them through the existing memory tools. Shared-note search is
  token-ranked; reserved desk keys stay out of listings. Users can add a
  note in Mission Control or with “Remember: …”; “Tell Keno to remember …”
  stays a send. A user/voice task body is never rewritten with notes.
  Agents still pull via `memory_search` / `memory_read` and must not search
  at startup. The MCP server, inbox pull and user/voice terminal delivery
  are unchanged. Sending the sticky note uses SafetyGate and then
  `sendPeerMessageFromUser` with the note text unchanged. It does not wrap
  the note in `Tell …` for IntentParser, so words like "to" stay in the
  terminal write. It is not an inbox wake-up.
- The Voice page separates interaction mode, TTS, Fusion, Grok Realtime and
  Buddy presentation. `Start Voice` is unavailable while Realtime is already
  running and `Stop` is unavailable while it is idle. Connections names the
  Grok OAuth path and the not-yet-wired OpenAI/GPT API-key path separately.
- Activity has inline counts for agent cards, open peer messages, research
  cards, shared notes and project progress before opening Mission Control.
  Short pages use a shorter panel height so an empty Activity surface does
  not dominate the workspace. Mission Control closes with the close button,
  `Esc`, or an outside click; the sticky note stays until the user closes it.
  VoiceOver receives labelled group rows for read-only entries and button
  rows for focusable agent/compatibility entries.
- Choice rows expose their selected state as radio-style controls, destructive
  actions are marked separately, and the panel remains accessible to VoiceOver.
- Translucente Terminal-Karten mit leichtem Blur/Tint.
- In-App-Command-Dock unten mit getrenntem Fusion-Mikrofon und dauerhaft
  sichtbarem Grok-Realtime-Statusschalter.
- Dock, Command-Suche und Fusion Voice haben einen gemeinsamen Ingress und
  verwenden pro Befehl genau einen flüchtigen `CommandFeedbackEntry`. Die
  Statuszeile oberhalb des Docks zeigt dieselbe Zustandsfolge für Text und
  Sprache: `routing` → optional `awaitingConfirmation` → `delivering`/
  `queued` → `delivered` → `working` → `completed` bzw. `failed`.
  Bestätigungsantworten (“Yes”/“No”) erzeugen keine zweite Zeile, sondern
  aktualisieren den ursprünglichen Befehl; ein Ablauf wird als `expired`, eine
  Ablehnung als `cancelled` sichtbar. Jede Zeile trägt ein kleines
  Kind-Glyph vor dem Zustandswort (`▸` routing/starting, `→` queued/
  delivering/delivered, `…` working, `?` confirmation, `!` partial,
  `✕` failed, `–` cancelled/expired, `·` info, `✓` Abschluss), damit der
  Verlauf auch ohne Farbe scanbar bleibt. Grok-Realtime-Tools hängen sich an
  denselben Feedback-Kanal, einschließlich Peer-Zustellung und Bestätigungen.
  Ein Klick öffnet den kurzen Verlauf in einer zurückhaltenden Pixel-Glass-
  Fläche; Esc oder ein Klick daneben klappt ihn wieder zu. Der ganze
  Streifen lässt sich über Settings → Workspace ausblenden
  (`feedbackStripEnabled`, Standard an) — Befehle laufen dann ohne die
  Statuszeile weiter. Eingabetext und Verlauf bleiben flüchtig und werden
  weder in SessionStore noch im Audit-Log gespeichert.
- Agentenkarten zeigen ihren aktuellen Agenten-, Auftrag- und Fehlerstatus in
  einem persistenten, einzeiligen Metadatenlauf im Kartenkopf; dieselben Werte
  erscheinen in Übersicht, Fokus-Rail und Command-Suche. Am Ende des Laufs
  steht ein leiser `age …`-Stempel mit dem Sitzungsalter der stabilen
  Agent-ID (`age 42s`/`age 7m`/`age 2h 15m`; ein Restart behält die ID und
  damit das Alter, ein Projektwechsel setzt es nicht zurück).
- The bottom command field is the canonical input for both typed commands and
  command search. The dock search button and `⌥Space` focus that same field;
  fuzzy suggestions grow upward from the dock, retain the current query, and
  keep the command bar as the keyboard owner. `Return` executes the selected
  result, `Tab` autocompletes it, `⌘Return` sends the raw text through the
  normal command ingress, and `Esc` closes the suggestions. The suggestion
  panel is attached to the command bar and uses the active workspace frame,
  so hiding it cannot hide or strand the dock. Esc and a raw command commit
  return keyboard focus to the last agent card; they do not enter spotlight
  Focus mode.
- Projekte sind getrennte Canvas-Seiten: Beim Wechsel bleiben die laufenden
  Terminal-Controller und PTYs erhalten, aber nur Terminalkarten aus dem
  aktiven Projekt werden angezeigt und angeordnet; Browserkarten bleiben als
  Workspace-Researchkarten global. Benutzerseitig neue Terminals
  werden der aktuell ausgewählten Projektmappe zugeordnet; delegierte Spawns
  behalten weiterhin den Workspace ihres Quell-Agenten. Beim Zurückwechseln
  erscheinen die vorherigen Karten mit ihrem eigenen Layout wieder. Karten
  ohne Workspace-Zuordnung gehören nur zur projektlosen Standardseite und
  werden auf einer ausgewählten Projektseite ausgeblendet.
- Neue Projektordner werden ausschließlich als einzelne, validierte
  Verzeichnis-Komponente unter `~/Documents/PaintADE-Projekte` angelegt.
  `.`, `..`, Separatoren, Control Characters und leere Namen werden abgelehnt;
  der Basisordner und der Zielname dürfen keine Symlinks sein, und nach dem
  Anlegen wird der real aufgelöste Pfad erneut gegen die Basis geprüft. Ein
  leerer, in diesem Vorgang neu erzeugter Ordner wird bei einem nachgelagerten
  Persistenzfehler sicher wieder entfernt.
- SQLite-Schema- und Queryfehler führen zu einem geschlossenen Store statt zu
  stillen leeren Defaults. Agenten- und Browser-Layout werden als ein
  gemeinsamer SQLite-Snapshot transaktional gespeichert; ein Fehler wird
  einmal pro Fehlerstrecke als content-freies Feedback und Audit-Ereignis
  angezeigt.
- Browserkarten für Research und Ergebnis-Previews; lokale HTML-Previews sind
  temporär, Webkarten bleiben wie bisher als Workspace-Fenster erhalten.
- Die Canvas-Anordnung gilt für Agenten- und Browserkarten gemeinsam: „Nur neue
  Karten“ vergibt für beide Kartentypen den nächsten Layout-Slot, „Automatisch“
  ordnet beide beim Öffnen, Schließen und Wiederherstellen neu an; der
  explizite Anordnen-Befehl bleibt in jedem Modus verfügbar.
- Canvas-Navigation (Pan/Pinch-Zoom und die zugehörige Kamera) ist weiterhin
  experimentell und über `canvasNavigationEnabled` standardmäßig **off**. Bei
  ausgeschaltetem Flag bleibt die Kamera auf Identity; dieser Stand reaktiviert
  die Navigation nicht und besitzt keinen stillen Settings-Reenable.
- Die Activity-Übersicht und Command-Suche stellen den Board-Lead nur als
  **optional Board compatibility lead** dar. Peer-Nachrichten und aktive
  Agenten bleiben die primäre Orientierung.
- Fokusmodus über „Fokussiere <Agent>“: große Live-Karte links, eine schmale
  vertikale Workspace-Leiste rechts mit klickbaren Agenten und Statuspunkten;
  Browserkarten erscheinen darunter, durch eine dezente Abschnittstrennung
  abgesetzt, im selben cleanen Zeilenstil und können
  die große Live-Karte übernehmen. „Zeig wieder alle Agenten“ oder
  „Fokusmodus beenden“ stellt die vorherige Anordnung wieder her.
- Pixel-Buddy unten rechts; die Infoblase bleibt im aktuellen Produktionsmodus
  verborgen.
- Bildfluss und Auftragsgrenze: Ein Bild auf die Canvas-Fläche legt ein
  Artefakt in den Buddy. Ein manueller Drop aus dem Buddy in ein Agent-Terminal
  kopiert die Datei in den Ziel-Workspace und fügt nur eine nicht absendende
  `Bildreferenz` in den aktuellen Composer ein; der Nutzer schreibt und sendet
  den Prompt selbst. Dabei entsteht weder eine `PeerMessage` noch ein
  Peer-Wakeup, und das Artefakt bleibt für spätere Nutzung gespeichert. Wenn
  der Composer die Referenz wegen eines nicht verfügbaren Terminals nicht
  einfügen kann, meldet der Drop-Pfad den Fehlschlag statt einen erfolgreichen
  Drop zu behaupten. Nur
  ein ausdrücklicher Voice-Auftrag mit `paintade_list_images` und `image_id`
  materialisiert die Referenz gemeinsam mit einer neuen PeerMessage.
- Der Image Inspector öffnet sich zunächst neben dem Buddy, lässt sich am
  Kopfbereich frei verschieben und über den Griff unten rechts zwischen
  260×210 und 900×760 Pixeln skalieren; Position und Größe bleiben während
  der Session erhalten.
- Bildartefakte validieren beim Laden Manifest-Dateinamen als einzelne sichere
  Komponenten, lehnen Symlink-Dateien ab, begrenzen Manifest auf 1 MiB,
  Artefakte auf 25 MiB und 256 Einträge und sanitizen Anzeigenamen vor einer
  Workspace-Kopie. Ein Symlink am privaten Artefaktverzeichnis wird nicht
  verfolgt; Workspace-Kopien bleiben außerhalb der PaintADE-Retention.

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
Top-Level-Navigationen bleiben zusätzlich auf HTML-Dokumente beschränkt;
HTTP/HTTPS-Navigation und lokale Ressourcen bleiben getrennte Pfade.

Der SafetyGate klassifiziert den tatsächlich versendeten Text. Bei Voice wird
ein optionaler Task-Rewrite zuerst abgeschlossen; erst danach wird der finale
Text geprüft und in der Bestätigungsfrage vollständig angezeigt. Fusion,
Grok-Realtime-Send/Spawn und User-Bridge-Mutationen rufen dafür dieselbe
rewrite-aware Gate-API auf, auch wenn `finalText == originalText`. Der explizite
App-YOLO-/`confirmMode`-Bypass bleibt der einzige dokumentierte User-Bypass.
Ein Rewrite ist damit keine Sanitizer- oder Shell-Sandbox-Grenze. Agent-zu-
Agent-Peer-Texte über die Bridge umgehen den User-SafetyGate absichtlich.
Provider-Rechte und die CLI bleiben eine zusätzliche, getrennte Schutzschicht.

Normale Logs und Auditdaten bleiben content-free: Transkripte, Aufgaben,
Audiodaten, Modellantworten und HTTP-Response-Bodies werden nicht geschrieben.
Das ist von den ausdrücklich dauerhaften Fachdaten getrennt: `PeerMessage.body`
sowie Assignment-/Result-Text in den Board-JSON-Dateien sind begrenzter,
dauerhafter Volltext, damit Inbox-History bzw. der bestehende Compatibility-
Workflow nachlesbar bleiben. Diese Bodies gehören nicht in Logs oder Auditdaten.
Rohdiagnostik ist nur über den ausdrücklich lokalen Schalter
`PAINTADE_DEBUG_DIAGNOSTICS=1` verfügbar und darf nicht in Bugs, CI oder
Commits landen.

PaintADE-Retention ist festgelegt: `audit.jsonl` rotiert bei 1 MiB oder nach
30 Tagen und behält zwei owner-only Archive; terminale Peer-Nachrichten werden
nach 90 Tagen, Memory-Einträge nach 180 Tagen bereinigt. Queued-, delivered-
und processing-Nachrichten bleiben erhalten. Das Bildartefakt-Verzeichnis ist
`0700`, seine Dateien `0600`; gelieferte Kopien im Workspace werden niemals
von dieser Bereinigung gelöscht. Die Peer-/Memory-Bereinigung läuft einmal
beim Store-Launch/Migrationspfad und danach in einem leisen 15-Minuten-Tick;
Board-JSON und Workspace-Kopien werden dabei nicht automatisch gelöscht.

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
swift build
swift test
swift run PaintADE --selftest
swift run PaintADEMCP --selftest
./build_app.sh debug
./PaintADE.app/Contents/MacOS/PaintADE --selftest
```

Details und manuelle Live-Checks: [`docs/testing.md`](./testing.md). Die
macOS-GitHub-Action (`.github/workflows/macos.yml`) führt Build, XCTest,
beide Selftests und Bundle-Lint aus.

### Selftest (2026-08-11)

Der Selftest prüft jetzt ausschließlich den aktuellen Peer-/Workspace-Vertrag,
Bridge-Autorität, Provider-Readiness, Runtime-Grenzen (Lock, Capability, Audio-
Backpressure, PTY-Identität), die explizite Board-Kompatibilität sowie Layout-
und Persistenzgrenzen. Die entfernten Claim-/Heavy-Run-/Orchestrator-
Pure-Tests sind nicht mehr Teil des Targets.

Aktueller Stand: **`PaintADE --selftest` → 90 passed, 0 failed**;
`PaintADEMCP --selftest` prüft weiterhin den Peer-Toolvertrag (inkl. optionalem
Spawn-Namen und `conversation_id`/`--thread`-Weitergabe); `swift test` deckt zusätzlich Provider-Readiness-Fixtures,
Board-CAS/Abandon/Wake-Cap, Peer-Inbox-CAS/Pull/Idempotenz, IntentParser/
Phonetics, Canvas-Transform, Voice-Close-Targets, Speech-Input-Optionen,
Grok-Confirm-User-Attestation, Voice-Inbox ohne Body, Workspace-Desk/
Progress/Sticky und Legacy-Schema-Fail-soft ab (122 XCTest-Fälle; die finale
Verifikation ist maßgeblich).

Live-Provider- und Mikrofonläufe bleiben separate manuelle Tests; ein grüner
Selftest beweist nicht automatisch eine echte OAuth-, PTY- oder Audio-Session.

## Wichtige Dateien

- `PaintADE-mac/Sources/PaintADE/AppDelegate.swift` — App-Wiring, Voice-Tools,
  Workspace-Anker, Bridge und Menüs.
- `PaintADE-mac/Sources/PaintADE/Onboarding.swift` und
  `OnboardingPanel.swift` — versionierter Erststart, Provider-PATH-Check,
  Projektauswahl und erster Peer-Handoff.
- `PaintADE-mac/Sources/PaintADE/GrokRealtimeVoice.swift` — Realtime-Client,
  Tool-Schemas, Buddy und Infoblase; Audio-Backpressure und Handshake-Timeouts.
- `PaintADE-mac/Sources/PaintADE/GrokTranscriber.swift` — optionaler xAI/Grok-
  STT-Adapter über die bestehende OAuth-Sitzung.
- `PaintADE-mac/Sources/PaintADE/GroqTranscriber.swift` — separater Groq-
  Whisper-STT-Adapter.
- `PaintADE-mac/Sources/PaintADE/BrowserNavigation.swift` und
  `BrowserWindowController.swift` — URL-/Workspace-Prüfung und Browserkarten.
- `PaintADE-mac/Sources/PaintADE/PeerMessaging.swift` — Peer-Statusmaschine,
  Inbox-Limits und Memory-Datenmodell.
- `PaintADE-mac/Sources/PaintADE/SessionStore.swift` — SQLite fail-closed, CAS,
  transaktionaler Inbox-Pull, Retention.
- `PaintADE-mac/Sources/PaintADE/WindowManager.swift` — Agenten, Fenster,
  Spawn/Rollback, Close, Workspace-Vererbung, Layout-Save-Feedback.
- `PaintADE-mac/Sources/PaintADE/WorkspaceDesk.swift` — Progress, Sticky Note
  und Pin-Dokument über reservierte Shared-Memory-Keys.
- `PaintADE-mac/Sources/PaintADE/ActivityOverviewPanel.swift` — Mission Control
  (Team/Memory/Progress/Note).
- `PaintADE-mac/Sources/PaintADE/StickyNotePanel.swift` — eine projektbezogene
  Notiz; Senden tippt in das fokussierte Terminal.
- `PaintADE-mac/Sources/PaintADE/ProjectPathPolicy.swift` — Projektordner-
  Grenze unter `PaintADE-Projekte`.
- `PaintADE-mac/Sources/PaintADE/ProviderDelivery.swift` und
  `MCPIntegration.swift` — Capability-Matrix und Workspace-MCP-Leases.
- `PaintADE-mac/Sources/PaintADE/BridgeServer.swift` — Single-Instance-Lock und
  Bridge-Transport.
- `PaintADE-mac/Sources/PaintADE/BoardCenter.swift`, `BoardModel.swift` und
  `BoardOrchestration.swift` — explizite Board-Kompatibilität; nicht mit dem
  peer-first MCP-Vertrag verwechseln.
- `PaintADE-mac/Sources/PaintADE/WorkspaceActivityOverview.swift` und
  `ActivityOverviewPanel.swift` — flüchtige Peer-/Workspace-Übersicht.
- `PaintADE-mac/Sources/PaintADE/SafeLogging.swift` und
  `StorageRetention.swift` — content-freie Diagnostik und lokale Retention.
- `PaintADE-mac/Sources/PaintADE/PersistenceCoordinator.swift` — testbarer
  Save-Debounce-Seam; Snapshotbildung und SQLite-Fehlerbehandlung bleiben im
  `WindowManager`.
- `PaintADE-mac/Sources/PaintADE/ConfirmationCoordinator.swift` — gemeinsamer
  20s-Confirm-Slot für Fusion, Grok Realtime und user-facing Bridge.
- `PaintADE-mac/Sources/PaintADE/SafetyGate.swift` und
  `VoiceCoordinator.swift` — finale Textklassifikation nach Rewrite.
- `PaintADE-mac/Sources/PaintADEMCP/main.swift` — MCP-Facade und Tool-Liste.
- `PaintADE-mac/Tools/paintade` — CLI-Vertrag.
- `PaintADE-mac/Tests/PaintADETests/` — XCTest-Ziel.
- `.github/workflows/macos.yml` — CI.
