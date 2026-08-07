# Run-System Compatibility & Regression Audit

> **Historischer Kompatibilitäts-Audit.** Die Run-Analyse bleibt als technische
> Referenz erhalten; der frühere Claim-/Heavy-Run-/Orchestrator-Stack ist im
> aktuellen Main-Stand entfernt und nicht per Konfiguration reaktivierbar.
> Damalige Selftest-Zahlen (307) und Run-Schicht-Vorschläge beschreiben keinen
> gültigen Pfad. Siehe [`docs/current-state.md`](./current-state.md).

Audit of the proposed ORCHESTRATOR RUNS feature (Goals A–G) against a historical
codebase snapshot. Baseline at audit time: `swift build` clean,
`PaintADE --selftest` → **307 passed, 0 failed** (obsolete count).

Every constraint below is anchored to a real file/type/test from that era. The
run system was planned as additive; it is **not** present in the current
product contract.

---

## 0. The one rule that makes everything else easy

The run system must be a **new, additive layer** that reuses the existing
choke points (`deliverTask`, `transitionTask`, `spawnAgent`, `BridgeServer`,
`BridgeACL`, `SafetyGate`, `SessionStore.migrate`) rather than forking them.
The existing 307 tests pin *behavior* of those choke points; the run layer sits
on top and must never change their observable contract.

---

## 1. Voice dispatch & IntentParser  (VoiceCoordinator.swift, IntentParser.swift)

`VoiceCoordinator.dispatch` is a **strictly ordered** pipeline:
(1) pending-gate answer → (2) `IntentParser.parseResult` → (3) typed-only
provider shortcut → (4) LLM router → (5) offline fallback. The parser is a
cascade: `parseSendTask` → browserWords → `parseOpen` → `parseClose` →
`parseShowAll` → `parseFocus` → `parseStatus` → `parseBareName`. ~110 of the
307 tests pin exact parse outcomes.

Hazards a run system introduces:
- `starte`/`start`/`open` are **openTriggers**. "starte einen Run" currently
  parses as `.open(providerID: nil, …)` → opens a Codex card. `run`/`lauf` are
  **not** in `IntentParser.stopWords`, so they can also be mistaken for an agent
  name or become task content.
- Adding run triggers ahead of `parseSendTask` will re-order the cascade and
  break sendTask pins.

Constraints:
- **C1.1** Prefer non-NL run controls first: command-bar menu, orchestrator-card
  button, and new bridge verbs. Treat voice run-control as opt-in and late.
- **C1.2** Any new run trigger word must (a) be added to
  `IntentParser.stopWords` (so it cannot become a recipient or task text), and
  (b) be inserted **after** `parseSendTask` in the cascade, never before.
- **C1.3** Run phrasings must be validated against the full parser regression
  set; in particular they must not disturb the `mach`/`Starte Chase`/bare-name
  pins.
- **C1.4** `IntentRouter.RouteDecision` is `.intent/.answer/.unknown` and
  `normalize()` degrades unknown JSON to `.unknown` (a pinned safety property:
  "garbage → unknown, never a wrong window action"). A run action added to the
  router must be added to **both** `systemPrompt`'s action whitelist **and**
  `normalize()`; otherwise it must stay `.unknown`. Do not weaken the
  hallucinated-target → `.answer` clarification path.

## 2. Pending gate & SafetyGate  (VoiceCoordinator.swift, SafetyGate.swift, AppDelegate.swift)

There is **exactly one** confirmation slot: `VoiceCoordinator.pendingAction`
(+ `hasPendingConfirmation`, 20s TTL). `SafetyGate.classify(taskText:expectedOutput:)`
is the single classifier both the voice lane and the bridge lane call.

Hazards:
- An autonomous orchestrator delegating dangerous subtasks will trip
  `taskRequiresGate` in `AppDelegate.handleBridgeRequest` (`.agent`/`.task`).
  The first dangerous delegation raises a spoken confirmation and returns
  **ok with no taskID**; every further gated delegation while one is pending
  returns **`.conflict`** ("Eine andere Sicherheitsabfrage wartet noch").
- A naive run event loop will read `.conflict` as "retry now" and **busy-loop**,
  or read "ok without taskID" as success.

Constraints:
- **C2.1** The run controller must treat `ok && taskID == nil` as
  *"awaiting user confirmation — not delivered"*, and `.conflict` as
  *"back off, a gate is pending"* (serialize gated delegations, retry on a
  timer, never in a tight loop). The orchestrator briefing already documents
  "eine Antwort ohne Task-ID bedeutet: nicht gesendet" — the app-side run loop
  must honor the same rule.
- **C2.2** No second confirmation slot. Run-level confirmations
  (cancel run? retry-all-blocked?) must reuse `VoiceCoordinator.ask`/the single
  `pendingAction`, or they will silently replace a pending task gate (and vice
  versa).
- **C2.3** Run-generated task text must flow through the **same**
  `SafetyGate.classify(taskText:expectedOutput:)`; orchestrator-authored
  subtasks are not exempt from the gate unless `config.bypassesConfirmations`.
- **C2.4** The run UI must render the two **independent** security levels from
  `config.confirmMode` (app-YOLO) and `config.agentPermissionMode`
  (provider-YOLO) — they are separate settings, pinned separately; never derive
  one from the other.

## 3. Bridge ACL & wire protocol  (BridgeServer.swift, BridgeAuthority.swift, AppDelegate.swift, Tools/paintade)

Identity is server-derived (`CallerAuthority`), `.none` denies everything,
`.agent` reaches only its own target tasks unless `identity.isOrchestrator`,
`.user` sees all. `BridgeACL.mayRead == mayReport`. The wire codec, token shape
(64 hex), session.json `{token,pid,v}`, request-id charset, and CLI exit codes
0/1/2 are all pinned (incl. end-to-end CLI integration tests).

Hazards:
- Runs are a **new resource type** the ACL does not know. A `paintade runs` /
  `paintade run-status` verb that returns run data without an ACL filter would
  let a worker read sibling workers' tasks (the read-ACL pin exists precisely
  to stop this — "a user may put secrets into one worker's briefing").
- Adding cases to `BridgeProtocol.Command` is additive and backward compatible
  (decoder only checks `v==1`; old CLIs simply never call new verbs), but the
  CLI `case` statement must grow in lockstep.

Constraints:
- **C3.1** Every new run-aware bridge verb must apply a read ACL that mirrors
  the write ACL: worker → only runs/tasks it participates in; orchestrator →
  team-wide; user → all; `.none` → nothing. Attribute audit to
  `authority.auditName`, never to claimed request fields.
- **C3.2** Foreign/forbidden run or task ids must answer with the **same
  notFound shape** as a truly unknown id (existence must not leak across the
  ACL) — copy the `.status` handler's pattern.
- **C3.3** An unknown `agent`/`state`/`run` filter must return `notFound` /
  `invalidArgs`, **never** silently degrade to "all" (the `.tasks` handler pins
  this: an unknown filter must not become "all tasks").
- **C3.4** Do not bump `BridgeProtocol.version` for additive verbs; do not
  change `encodeRequest/encodeResponse/decodeRequest`, the request-id charset,
  session.json keys, or the CLI's `read_token`/exit-code behavior.
- **C3.5** Run event exposure to the orchestrator must be a **pull verb**
  (e.g. `paintade run-events <run-id> --since <n>` / `paintade run <id>`), not
  app-typed text into the running orchestrator CLI — typing into a live
  interactive CLI disrupts its input state (see §8). The orchestrator polls.

## 4. Activity overview  (ActivityOverviewPanel.swift, WindowManager.activityOverview)

`ActivityOverviewPanel` is deliberately a quiet, read-only map (not a ticketing
tool): bounded prefixes — 6 agents, 6 tasks, 3 browsers, 6 audit events — and a
`maxHeight` of 520. It reads `WorkspaceActivityOverview(agents,tasks,browsers)`
+ `audit.recent`, and refreshes on `windowManager.onActivityChanged`.

Constraints:
- **C4.1** Adding run info to `WorkspaceActivityOverview` must be an additive
  field; `activityOverview()` and its single consumer must keep compiling and
  the default-empty construction in AppDelegate must stay valid.
- **C4.2** Respect the bounded prefixes / `maxHeight`. A full run panel is a
  **separate** surface (Goal C), not an unbounded extension of this panel.
- **C4.3** Run state changes may fire `onActivityChanged`, but the run event
  loop must **batch/coalesce** — `onActivityChanged` triggers a synchronous UI
  rebuild; unbounded run events would thrash it.
- **C4.4** Do not repurpose `task.result` to carry synthesis; the task row
  renders `task.result ?? task.text`.

## 5. Auto-arrange & canvas  (AutoArrangeMode.swift, WindowManager.swift, CanvasViewport.swift, DesktopBackground.swift)

`AutoArrangeMode` (manual/newCards/automatic) is pinned (`resolve(unknown) ==
.manual`, `defaultMode == .manual`, allCases round-trip). The cardinal canvas
contract: **the camera is never moved implicitly by open/close events**; reflow
is explicit (`arrangeWindowsNow`). `arrangeWindows()` reflows **agent** windows
only — browser/research cards are never implicitly reflowed. `WindowLayout.frames`
is pinned for counts 1…9. `CanvasTransform.project/unproject` is pinned
reversible; zoom clamps 0.16–2.00. Edges/background are drawn by
`DesktopBackgroundView` via `onCanvasViewportChanged`.

Hazards: Goal C "run clustering" that repositions cards on run start would
violate the manual-mode (default) contract and the "never implicit camera move"
rule.

Constraints:
- **C5.1** Run clustering must be an **explicit** user action (a sibling of
  `arrangeWindowsNow`), never an implicit effect of starting/joining a run. In
  `.manual` (default) it must not move cards at all unless the user invokes it.
- **C5.2** Do not modify `WindowLayout.frames` (pinned 1…9); add a separate
  clustering-layout function.
- **C5.3** Clustering reflows agent cards only; research/browser cards keep
  their own world frames (never implicitly reflowed).
- **C5.4** Run edges/badges must live in **world coordinates** and transform
  through the same `CanvasTransform`, so they track pan/zoom; draw them in the
  background layer (under cards — "subtle") via the existing
  `onCanvasViewportChanged` hook, or as per-card chrome like the existing
  `ORCHESTRATOR` title badge in `AgentWindowController.setWindowTitle`. Do not
  touch `onCanvasPan`/`onCanvasMagnify`/`isApplyingCanvasProjection`.
- **C5.5** "Click focuses the right card" must reuse
  `WindowManager.focus(name:)` / the overview's `onFocusAgent`; do not add a
  parallel focus path.

## 6. Browser research release  (ResearchRelease.swift, ResearchReleasePanel.swift, WindowManager.releaseResearch)

`ResearchRelease.payload` is the *entire* content path and is pinned by exact
substrings: `[Research-Freigabe · Karte X]`, `Seite:`, `Adresse:`, optional
`Bezug: Task Y`, and the `ausdrücklich freigegeben` consent line; with
`taskID == nil` it must **not** contain `Bezug:`. `releaseResearch` validates
the task id, resolves the target, delivers via `deliverTask(sourceName:
"Research")`, marks released, fires `onActivityChanged`, audits
`research.released` (content-free: target = browser.id, detail = target name).

Constraints (Goal E):
- **C6.1** Run/source metadata (run id, release time) may be added as **extra
  lines**, but must not alter any pinned substring or their order relative to
  the summary/consent lines. A release with a run id but no task id must still
  omit `Bezug:`.
- **C6.2** Run-event auditing of releases stays **content-free**: run id / task
  id / target are fine; the user summary is not. Never route summary text into
  `AuditRecorder`.
- **C6.3** Keep `WorkspaceActivityOverview.Browser.releasedCount` and the
  explicit user-dialog release flow (`ResearchReleasePanel`) intact — releases
  remain user-initiated, never auto-extracted.

## 7. Provider readiness  (AgentProtocol.swift, ProviderLaunchReadiness.swift, AgentWindowController.swift)

`AgentLaunchState` is pinned: `allCases == [.created, .ready, .failed]`. The
readiness gate (`ProviderLaunchReadiness` in `AgentTerminalView`) releases queued
input exactly once on `.ready`; "command not found" → `.failed` +
`pendingInputs.removeAll()`.

Hazards: Goal D wants `started/cli-missing/login-needed/awaiting-input/ready`.
Adding cases to `AgentLaunchState` breaks the `allCases ==` pin.

Constraints:
- **C7.1** Do **not** add cases to `AgentLaunchState`. Model precise readiness
  as a **parallel** enum/field (e.g. `AgentRecord.readiness: ProviderReadiness`
  with `started/cliMissing/loginNeeded/awaitingInput/ready`), leaving
  `AgentLaunchState` and its test untouched.
- **C7.2** New terminal-observed signals (login prompts) must be detected the
  same best-effort way as `inspectProviderLaunchOutput`, and must **not** change
  the created→ready/failed gate that flushes `pendingInputs` — the gate still
  fires `.ready` exactly once.
- **C7.3** `ActivityOverviewPanel.makeAgentRow` currently derives its label from
  `launchState` + `AgentActivity`; a richer readiness may augment the label but
  must keep the "launch state outranks terminal activity; failed CLI reads as
  'CLI fehlt'" priority.

## 8. Orchestrator & worker briefings  (OrchestratorSupport.swift)

`OrchestratorBriefing.prompt` and `WorkerBriefing.terminalPayload` are pinned by
exact substrings and by **exact equality** for human tasks
(`terminalPayload(humanTask) == "Bitte kurz aufräumen"`).

Constraints:
- **C8.1** The run briefing (Goal A) must be **additive** to
  `OrchestratorBriefing.prompt`: keep every pinned line verbatim (`paintade
  agent/task/report/block/ack/retry/cancel/status/browser/focus`, `--expect`,
  `--next`, "exakten IDs", "erfinde niemals Ergebnisse", the live-team block,
  and "keine weiteren Agenten" for an empty team). Append run context (run id,
  goal, limits, completion format, `paintade run-events` polling instruction)
  after them.
- **C8.2** Run association must **not** add protocol noise to human-given tasks
  (`sourceAgentID == nil` → bare text, byte-identical). Run metadata belongs in
  the worker briefing block only when `sourceAgentID != nil`, and must keep the
  pinned `[PaintADE-Aufgabe · Task-ID X]` / `Von:` / `Erwartetes Ergebnis:` /
  `paintade ack|report|block X` / `Retry N` lines intact.
- **C8.3** The orchestrator receives run context via the briefing text and by
  **polling** a run-events verb — the app must **not** `sendInput` run updates
  into the running orchestrator CLI (disrupts its interactive input state).

## 9. Schema v6 migration ordering hazards  (SessionStore.swift)

Migrations are a linear `version < N` chain; each `CREATE TABLE IF NOT EXISTS`
in the top block defines the full fresh-install schema, and `version < N` blocks
`ALTER` existing DBs up. Version bumps are gated on `ok` (failed ALTER → no bump
→ retry next launch); column additions are gated by `columnExists`.

Hazards:
- `saveWindows/saveBrowsers/saveTaskActivities` are **DELETE-all + re-INSERT in
  a transaction** with **positional** binds, and loads use **positional**
  `sqlite3_column_*(stmt, N)`. Adding a column to `task_activity` (e.g.
  `run_id`) forces simultaneous, index-correct edits to both the SELECT's
  column list + reads and the INSERT's column list + binds — an off-by-one
  silently corrupts every field.
- A half-finished v6 must stay resumable; a fresh install must already contain
  the new tables.
- Adding `TaskActivityState` cases ripples through `init?(stored:)`, `title`,
  `isTerminal`, the exhaustively-pinned `TaskTransitions`, and the legacy
  "completed"→done mapping.

Constraints:
- **C9.1** Put run state in **new tables** `runs` and `run_events`, created via
  `CREATE TABLE IF NOT EXISTS` in the top block **and** a `version < 6` block
  (idempotent — the tables already exist on fresh installs, so the v6 block can
  bump unconditionally *if it only adds tables*).
- **C9.2** v6 must be strictly **after** v5 in the linear chain; never reorder.
  Every v6 `ALTER` gated by `columnExists`; bump `PRAGMA user_version = 6` only
  when all succeed.
- **C9.3** Model run lifecycle in a **separate `RunState` enum**; do **not** add
  `TaskActivityState` cases (keeps the pinned transition table and the
  "completed"→done legacy mapping intact).
- **C9.4** Prefer linking tasks to runs via `run_events` / a `runs`↔`tasks`
  relation over adding a `run_id` column to `task_activity`. If a `run_id`
  column is unavoidable, treat it as a high-risk change: update SELECT+INSERT
  positional indices together and add an explicit round-trip self-test.
- **C9.5** The run event trail (Goal B) that carries **content** (last reports,
  synthesis) belongs in SQLite `run_events` with its own retention/pruning —
  **not** in `audit.jsonl`, which is content-free by contract.
- **C9.6** Keep the "migration idempotent on reopen" property: opening a v6 DB
  three times must not alter `windows`/`browser_cards`/`task_activity` rows.

## 10. Byte-identical invariants (do not change under any circumstance)

- Wire codec + request-id charset + token shape; session.json `{token,pid,v}`
  with key `token` = USER capability only (agent tokens never on disk there).
- PTY env: `PAINTADE_TOKEN`/`PAINTADE_AGENT_TOKEN` (same agent-token value),
  `PAINTADE_AGENT_ID`/`_NAME` display-only; plain terminals get **no** identity
  vars; the user token is **never** injected. (A new display-only run var, e.g.
  `PAINTADE_RUN_ID`, is allowed only if it cannot affect authorization and does
  not disturb the CLI's agent-without-token hard error keyed on
  `PAINTADE_AGENT_ID`.)
- `OrchestratorBriefing.prompt` and `WorkerBriefing.terminalPayload` pinned
  substrings + the human-task exact-equality.
- `ResearchRelease.payload` pinned substrings + the no-task-no-`Bezug:` rule.
- `AuditLog.line` compact single-line JSON (keys t/action/source/outcome +
  optional target/detail, empties omitted, no embedded newlines) and the
  no-content-leak guarantee.
- `SafetyGate` word lists + `classifyConfirmation`; `TaskTransitions` table;
  `WindowLayout.frames` (1…9); `CanvasTransform` reversibility + zoom clamps;
  `AutoArrangeMode.resolve/default`; `Provider.launchConfiguration` exact
  command strings; CLI exit codes 0/1/2 and stderr messages.

---

## Cross-cutting design constraints (Goals A–G)

- **X1 Pull over push.** The orchestrator observes runs by polling a run-events
  verb; the app never types run state into a live CLI. Completion is computed by
  the app from `TaskActivity` states (`reportTask` already refuses done-without-
  result), never by parsing orchestrator output — "anything the app cannot verify
  stays open, never done."
- **X2 App-enforced completion gate.** `run.completed` requires (a) all required
  tasks in `.done` (from the state machine) **and** (b) a synthesis artifact with
  sources/uncertainties recorded in `run_events`. Text output alone never
  completes a run.
- **X3 Limits scoped to the run, never the user.** Max workers/parallelism
  enforced in the bridge `.agent` handler must reject only **run-spawned** workers
  (those carrying a run id / `sourceAgentID`); user-initiated spawns are never
  blocked by run limits. Retry caps check `task.retryCount` and return a clear
  `.conflict`, never a silent drop. Delegation depth must default to permitting
  today's single-level orchestrator→worker flow. Runtime expiry cancels open tasks
  via the existing `cancelTask`.
- **X4 One confirmation slot, one classifier, one audit contract.** Reuse
  `VoiceCoordinator`'s single gate, `SafetyGate`'s single classifier, and the
  content-free `AuditRecorder` — extend, never duplicate.
- **X5 Bridge stays the only mutating automation path.** Runs add read/poll verbs
  and app-side enforcement; they introduce no new unauthenticated channel (the
  `paintade://` URL scheme stays refuse+audit only).
```
