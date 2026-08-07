# Lightweight Board Orchestration (PaintADE)

> **Historisches Design.** Beschreibt den expliziten Board-/Lead-Pfad und den
> früheren `heavyRunsEnabled`-Park. Der aktuelle Produktvertrag ist peer-first
> und rollenneutral; Claim-/Heavy-Run ist entfernt. Für Betrieb und MCP siehe
> [`docs/current-state.md`](./current-state.md) und
> [`docs/board-runbook.md`](./board-runbook.md). Die Tabellen unten sind
> Entwurfs-/Reviewstand, keine offene Bauanleitung.

| Field | Value |
| --- | --- |
| **Status** | Historical design (PR1–PR4 shipped as Board **compatibility** only; not the peer-first product path) |
| **Author** | — |
| **Date** | 2026-07-31 |
| **Audience** | Senior engineers implementing multi-agent orchestration |
| **Related** | `docs/architecture.md`, `docs/runs.md`, `docs/orchestrator-runs-ui-persistence-design.md`, `docs/run-system-compatibility-audit.md` |

> **Einordnung (2026-08-06):** Dieses Dokument ist ein historisches Board-
> Design. Der frühere Claim-/Heavy-Run-/Orchestrator-Stack, auf den es sich
> bezieht, ist entfernt; nur die kleine Board-Kompatibilität ist noch separat
> vorhanden. Der aktuelle Standard ist der rollenneutrale Peer-Bus; siehe
> [`docs/current-state.md`](./current-state.md). Agents dürfen aus diesem
> Dokument keine Pflicht ableiten, einen Lead/Orchestrator zu wählen oder MCP
> als alleinigen Zustellweg zu verwenden.
>
> Alle Abschnitte darunter — auch Überschriften wie „Current state“,
> `heavyRunsEnabled` und die MCP-Board-Schemas — sind der Entwurfs-/Reviewstand
> vom 2026-07-31. Sie sind keine Beschreibung des aktuellen Quellcodes und
> dürfen nicht als Implementierungsanweisung verwendet werden.

---

## Overview

PaintADE already has a **heavy orchestration stack**: RunCenter, G1–G8 completion gates, claim/pull receipts (`paintade_next_task`), optional ack, run events, plan entries, stall timers (`RunCenter.tick` / `nudgePump`), and an MCP-only delivery matrix limited to Claude / Codex / Gemini / OpenCode. That stack is correct for provenance-heavy missions, but it is too heavy for the product goal of “one lead agent spawns helpers, assigns work, reads results, and continues.” Rocky (often Qwen) and Grok cards open fine, yet the MCP-strict path returns false “agent not found / not orchestrable” failures because `deliverTask` refuses non-MCP providers.

This design introduces **Board Orchestration**: a lightweight, file-backed shared board where the lead spawns named workers, assigns tasks via a **PTY envelope with a full queue→flush→timeout contract** (never permanent `working` if the envelope is dropped), workers write results with **CAS on `assignmentId`**, and the lead **collects only what workers (or labeled user overrides) actually wrote**. No claim gate, no ack requirement, no G1–G8, no run plan machine on this path.

**Honest v1 success criteria** (not marketing):

1. Lead (CLI and MCP) can **spawn + assign any** window-capable provider including Qwen/Grok.
2. **MCP workers** report via board tools (`paintade_result`).
3. **Non-MCP workers** report via CLI `paintade result` **or** user-labeled override; automatic terminal scraping is out of scope.
4. **Collect never synthesizes** results.
5. Follow-up assign works after a real collect.

The heavy run/MCP system described here was later removed. This document is
kept only to explain why the explicit Board compatibility surface exists.

---

## Background & Motivation

### Historical code snapshot (what existed in that design round)

| Layer | Role today | Primary files |
| --- | --- | --- |
| Identity | Per-card agent tokens in PTY env; user capability in `session.json` | `BridgeAuthority.swift`, `OrchestratorSupport.swift` (`PaintADETooling.terminalEnvironment`) |
| Lead role | Title-bar orchestrator toggle; registry `isOrchestrator` — **badge only, no PTY paste** | `WindowManager.toggleOrchestrator`, `AgentWindowController.setOrchestrator` |
| Structured delivery | MCP inbox only; refuses Qwen/Grok | `WindowManager.deliverTaskResult` → `canReceiveMCPTaskDelivery()` |
| Voice / typed send | MCP when possible, else PTY paste | `WindowManager.sendTask` (already fixed for Rocky) |
| Spawn + first task | **MCP-gates** initial task: `spawnAgent` discards card if `hasInitialTask && !canReceiveMCPTaskDelivery()` | `WindowManager.spawnAgent` L420–424 |
| Task lifecycle | `assigned → acknowledged → done\|blocked\|failed` + claim | `TaskActivity.swift`, `TaskClaimPolicy` |
| Runs | Goals, plans, G1–G8, events; **tick every 5s** | `AppDelegate.runTickTimer` → `RunCenter.tick()` → stall fail + `nudgePump()` |
| Bridge CLI | `agent`, `task`, `next-task`, `ack`, `report`, `block`, `run *` | `Tools/paintade`, `BridgeServer.swift`, `AppDelegate` |
| MCP facade | Wraps CLI; spawn enum excludes grok/qwen | `PaintADEMCP/main.swift` |
| Restricted files | `BridgeFilePermissions.ensureRestrictedDirectory` (0700) + `atomicWriteRestricted` (0600) | `BridgeServer.swift` |

### Pain points

1. **Product complexity > value** for simple multi-agent collaboration.
2. **Provider split**: orchestrable = `{claude, codex, gemini, opencode}` only. Qwen/Grok open windows but cannot be assigned on the bridge/MCP path.
3. **Voice vs bridge asymmetry**: `sendTask` PTY-falls-back; `deliverTask` stays MCP-strict.
4. **Lead never learns board verbs** if we only change a string in `OrchestratorBriefing` — toggle is badge-only; heavy `wakeForRun` never fires when runs are parked.
5. **Workers that only print in the TUI** leave `collect` empty — report path must be designed, not hoped.

---

## Goals & Non-Goals

### Goals

1. **Lead can spawn** any board-capable provider (including Qwen, Grok) with a display name — **no MCP inject required for card creation**.
2. **Lead can assign** a task string that is committed as `working` only when the envelope is **written or queued with a board receipt**; if the queue times out or is abandoned, the board **fails the assignment back to idle** (no ghost working).
3. **Worker can report** `done | blocked | failed` with free text + **assignmentId CAS** onto the board.
4. **Lead can collect** a worker’s latest result (or whole board) and **only** that — never synthetic success.
5. **Lead can assign follow-ups** after collecting (briefing: collect before reassign).
6. **Lightweight**: five core verbs + optional cancel sugar; two worker states; no claim/ack/G-gates.
7. **Park** the heavy run system at real call sites without deleting code.
8. **Reuse** agent tokens, title-bar orchestrator role, bridge transport, SafetyGate, spawn card machinery, `BridgeFilePermissions`.

### Non-Goals (v1)

- Deleting RunCenter / TaskClaimPolicy / G1–G8 / run events.
- Multi-board switching UI, nested boards, cross-session merge.
- Project-management UI (Kanban, dependencies).
- Hard multi-tenant isolation (same-user trust model unchanged — `docs/runs.md`).
- Auto-synthesis / mission-complete gates on the board path.
- Requiring MCP for board workers.
- Migrating historical `task_activity` / run rows into boards.
- Automatic scraping of terminal output into `result`.
- Restoring prior-session worker auth across token re-mint (v1 archives).

---

## Proposed Design

### Product model (one sentence)

**A board is a process-scoped scratchpad of named workers and their current assignment/result; the lead writes assignments after successful delivery and reads results; workers write only their own result bound to an assignment id.**

### Directory layout

```
~/Library/Application Support/PaintADE/   # PaintADEPaths.root
  boards/
    <session-id>/
      meta.json                # session id, createdAt, leadAgentID?, revision, archived?, leadWakeState, leadWokenAt?
      BOARD.md                 # generated after successful mutation only
      workers/
        <sanitizedName>.json   # one file per worker; SoT key is agentID inside JSON
```

**SoT keying**

- In-memory map: `workersByAgentID: [String: BoardWorker]`.
- On-disk filename: sanitized **current display name** (for human browsing); on rename/uniqueName, rewrite file name and update `name` field. Never use name alone for auth.
- Secondary index `name → agentID` for CLI resolution (case-insensitive), rebuilt on load/mutate.

**Why JSON per worker + generated BOARD.md**

- CLI/agents want a readable `paintade board` dump.
- App needs atomic single-writer updates → `workers/*.json` is the write target; `BOARD.md` regenerates after successful mutation only (never on failed delivery).

```swift
// PaintADEPaths.swift — add
static var boardsDirectory: URL {
    root.appendingPathComponent("boards", isDirectory: true)
}
```

### Board-capable providers (separate from heavy orchestrable set)

```swift
/// Heavy MCP path (unchanged):
ProviderDelivery.orchestrableProviderIDs  // claude, codex, gemini, opencode

/// Board spawn / assign targets (new, do NOT reuse orchestrableProviderIDs):
static let boardSpawnProviderIDs: [String] =
    ["claude", "codex", "gemini", "opencode", "qwen", "grok"]
```

- Plain `terminal` is **excluded** (no agent token by design — `PaintADETooling` only injects tokens for provider cards).
- SelfTest today pins orchestrable == four providers; **board tests pin the separate list**. Do not widen `ProviderDelivery.orchestrableProviderIDs` for board mode.

### Session lifecycle (v1 — prefer archive)

| Event | Behavior |
| --- | --- |
| App launch | **Always archive** any non-archived board under `boards/` (`meta.archived=true`, move or leave read-only). **Do not** restore worker auth: agent tokens are re-minted on card register (`BridgeAgentRegistry.register`), so old `agentID`s would fail `result`. |
| First board verb **or** orchestrator toggle while `heavyRunsEnabled==false` | `BoardCenter.ensureSession()` mints new `sessionID`, creates restricted dirs, registers **all currently open** board-capable cards as `idle` workers (rebind by **live** `agentID` + display name). |
| Voice/UI opens a card after session exists | Auto-register on board as `idle` when provider ∈ `boardSpawnProviderIDs`. |
| Orchestrator toggle | `setLead(agentID)`; paste **board lead wake** (see below). |
| App quit | Session left on disk; next launch archives it. |
| Multi-board / multi-project | **Out of scope.** Exactly one active board per app process. |

Archive format: set `meta.json` `"archived": true` and optionally rename directory to `boards/archived-<session-id>-<ts>/`. No re-open UI in v1.

### Worker identity

Unchanged from today:

- Card has stable `agentID` (UUID).
- PTY gets `PAINTADE_AGENT_TOKEN` and `PAINTADE_TOKEN` (same agent secret), plus display-only `PAINTADE_AGENT_ID` / `PAINTADE_AGENT_NAME` (`PaintADETooling.terminalEnvironment`).
- Name is unique on the canvas (`WindowManager.uniqueName`).
- Closing a card revokes the token and marks the worker `closed` on the board (row kept for lead `collect`).

### Lead becomes orchestrator + **board lead wake**

**Reuse the existing title-bar orchestrator role** — no second “board lead” concept.

| Mechanism | Behavior |
| --- | --- |
| UI | Crown button → `WindowManager.toggleOrchestrator` |
| Registry | `agentCapabilities.setOrchestrator` — only one lead |
| Persistence | `AppConfig.orchestratorName` |
| Board ACL | User **or** `identity.isOrchestrator` may `spawn` / `assign` / `collect` / full `board`. Workers: `result` + own-row `board` only. |
| **Lead wake (required)** | When `heavyRunsEnabled==false` and orchestrator is **enabled**, app **must** content-deliver the five-verb contract into the lead card — do **not** rely on badge-only `setOrchestrator` or unused `OrchestratorBriefing` alone. |

**Board lead wake triggers** (v1 — explicit only):

1. User toggles orchestrator **on** while `heavyRunsEnabled==false`.
2. First `spawn`/`assign` by an **already elected** lead if the wake has not yet been **written** this session (see `leadWakeState` below) — does **not** auto-elect a lead.

**No soft-elect in v1.** A user/agent cannot become lead merely by calling board verbs; title-bar (or equivalent UI/user path that calls `toggleOrchestrator`) is required. Matches Open Question #5 lock.

**Delivery of lead wake — reliability contract** (same underlying `sendInput` / `pendingInputs` machinery as assign, with board tags):

| Field | Meaning |
| --- | --- |
| `meta.leadWakeState` | `none` \| `queued` \| `written` \| `failed` |
| `meta.leadWokenAt` | Set **only** when channel becomes `pty` (actually typed). **Never** set on mere queue attempt. |

```text
deliverBoardLeadWake(leadController):
  if meta.leadWakeState == written: return  // once per session unless re-elect
  envelope = BoardLeadWake.prompt
  // Tag pending with boardKind=leadWake (not assignmentId)
  delivery = sendBoardEnvelope(controller, envelope, tag: .leadWake)
  if delivery.channel == "pty":
       meta.leadWakeState = written; meta.leadWokenAt = now; persist
  else if delivery.channel == "pty-queued":
       meta.leadWakeState = queued  // leadWokenAt stays nil
       // On flush success → written + leadWokenAt
       // On timeout/abandon → failed; clear queued; allow retry
  else:
       meta.leadWakeState = failed
  Speak/return to user if queued: "Lead-Briefing noch in Warteschlange."
```

**Retry:** When the lead card first becomes input-safe (`flushNextPendingInputIfSafe` path / readiness callback) and `leadWakeState == queued`, flush proceeds via existing pending pipeline. If timeout fires with only a lead-wake tag (see queue contract): set `leadWakeState = failed`, **do not** set `leadWokenAt`, and **re-arm** on next orchestrator interaction (toggle off→on, or next lead board verb) so Qwen/Grok leads are not permanently silent. Cap retries at 3 per session (audit `board.lead-wake`).

For MCP leads, board tools in `tools/list` remain the primary contract surface even if paste is delayed; PTY wake is still required for non-MCP leads (Qwen/Grok).

```text
# BoardLeadWake.prompt (German product copy, English verb tokens)
Du bist PaintADE-Lead auf dem Board. Nur echte Worker-Ergebnisse verwenden — nie erfinden.

Verben:
  paintade spawn <provider> <name>
  paintade assign <name> "<aufgabe>"
  paintade collect <name>          # poll; vor erneutem assign immer collect
  paintade board                   # Übersicht; stale=true wartet auf dich
  paintade assign <name> --cancel  # hängende Aufgabe beenden

Worker melden mit:
  paintade result done|blocked|failed <assignmentId> "<text>"

User-Override (session.json):
  paintade result done|blocked|failed <assignmentId> "<text>"
  (assignmentId ist global eindeutig — kein --target nötig)

Provider: claude, codex, gemini, opencode, qwen, grok
```

### Minimal state machine

```
idle ──assign(delivery ok|queued)──► working ──result(CAS)──► idle
                                      │
                                      ├── assign --cancel / user result ──► idle
                                      └── card closed ──► idle + closed + app failed result
```

| State | Meaning |
| --- | --- |
| `idle` | No open assignment; may hold `lastResult` |
| `working` | Assignment **committed after delivery accepted or queued** |

Result statuses `done | blocked | failed` live on `lastResult`, not as long-lived worker states.

### Worker record schema

```json
{
  "name": "Rocky",
  "agentID": "A1B2C3D4-…",
  "providerID": "qwen",
  "state": "working",
  "closed": false,
  "assignment": {
    "id": "t_9f3a12c0",
    "text": "Search the repo for sendTask PTY fallback and summarize.",
    "assignedAt": "2026-07-31T12:00:00Z",
    "assignedBy": "Chase",
    "stale": false,
    "delivery": {
      "ok": true,
      "channel": "pty-queued",
      "at": "2026-07-31T12:00:00Z"
    }
  },
  "lastResult": null,
  "updatedAt": "2026-07-31T12:00:00Z"
}
```

- `assignment.id` (`t_` + 8 hex or UUID prefix): required on `result` for CAS.
- New assign while `working` **without** prior collect: allowed but lead briefing forbids it; server overwrites assignment; previous `lastResult` retained until new result arrives; superseded assignment ids reject late `result` with conflict.
- `delivery.ok` is always `true` on committed rows (undelivered never committed).

### Generated BOARD.md

Regenerated **only after successful BoardCenter mutation**. Example:

```markdown
# Board  (session 7c2e… · lead Chase)

| Worker | Provider | State | Assignment | Last result |
| --- | --- | --- | --- | --- |
| Rocky | qwen | working | Search the repo… | — |
| Skye | claude | idle | — | done: Found 3 call sites… |
```

### Minimal verbs

| Verb | Who | Effect |
| --- | --- | --- |
| `paintade spawn <provider> <name>` | user, lead | Open card **without MCP preflight**; register worker idle; optional `--task` → `assignBoardTask` **after** show |
| `paintade assign <name\|id> "<task>"` | user, lead | SafetyGate → deliver envelope → **then** commit working |
| `paintade assign <name\|id> --cancel` | user, lead | Clear stuck working; `lastResult` failed origin user/app; state idle |
| `paintade result <status> <assignmentId> "<text>"` | **target worker** (token); **user** override labeled | CAS write result → idle |
| `paintade collect <name\|id>` | user, lead | Return schema below; never invent `lastResult` |
| `paintade board` | user, lead: full; worker: own row only | Schema below |

Sugar: `paintade spawn <provider> <name> --task "…"` ≡ spawn (no MCP gate) + assign after card is registered/shown.

**Five product verbs** remain spawn/assign/result/collect/board; `--cancel` is assign flag sugar (not a sixth concept).

---

## Delivery semantics (assign — transactional + queue contract)

### Hard rule

**Never leave permanent `state=working` without a delivery that was written or is still live in the pending queue with a board receipt.**  
Ghost working (board says working, envelope discarded, no callback) is worse than a refused assign.

### Real code constraint (`AgentWindowController`)

Verified behavior that the board path must design against:

| Fact | Code |
| --- | --- |
| Not ready / not safe / queue non-empty / terminal reject | `sendInput` **appends** to `pendingInputs`, returns `false` |
| Timeout | `pendingInputTimeoutInterval = **30**` then `pendingInputs.removeAll()` |
| Timeout callbacks | Only entries with `taskID` → `onPendingInputTimedOut`; only `runID` → `onRunWakeupTimedOut` |
| Untagged lines | **Dropped silently** — no callback |
| Heavy path | Task-tagged timeouts → `WindowManager.failQueuedTasks` |
| Run wake receipt | Separate 90s receipt path for MCP run wake |

**Therefore:** board envelopes that only call `sendInput(text)` without a tag **will ghost** on the common `spawn … --task` before-ready path. The design requires a board receipt tag + fail-on-timeout.

### End-to-end board queue contract (locked)

#### 1. Extend pending tags for board

```swift
// AgentWindowController.PendingInput — extend (or parallel board receipt)
private struct PendingInput {
    let taskID: String?          // heavy TaskActivity id (unchanged)
    let runID: String?           // heavy run wake (unchanged)
    let boardAssignmentId: String?  // NEW: board assign receipt
    let boardLeadWake: Bool         // NEW: board lead wake receipt
    let text: String
}
```

Board assign uses `sendInput` overload / wrapper that sets `boardAssignmentId = assignmentId`.  
Board lead wake sets `boardLeadWake = true`.

Timeout / `abandonPendingInputs` must collect these tags:

```swift
// schedulePendingInputTimeout / abandonPendingInputs — also:
let timedOutBoardIds = pendingInputs.compactMap(\.boardAssignmentId)
let leadWakeTimedOut = pendingInputs.contains { $0.boardLeadWake }
// after removeAll:
onBoardAssignmentTimedOut?(self, timedOutBoardIds)  // NEW callback
if leadWakeTimedOut { onBoardLeadWakeTimedOut?(self) }  // NEW
```

#### 2. Timeout policy for board (not 30s silent drop)

| Kind | Timeout | On fire |
| --- | --- | --- |
| Board assignment pending | **90s** from enqueue (align with run/initial receipt, not the 30s generic permit timer) | `BoardCenter.failDelivery(assignmentId)` → `lastResult` status `failed`, origin **`app`**, text `„Eingabe nicht rechtzeitig zugestellt.“`, state **`idle`**, audit `board.delivery-timeout` |
| Board lead wake pending | **90s** | `leadWakeState = failed`; `leadWokenAt` stays nil; allow re-arm (see lead wake section) |
| Generic non-board pending | Keep existing 30s + taskID/runID behavior | Unchanged heavy path |

**Implementation options (pick one in PR2; both valid):**

- **A (preferred):** Board-tagged entries use a **separate** `boardPendingTimeout` (90s) and are **not** cleared by the 30s generic timer (generic timer only clears untagged / task / run entries, or board entries are filtered out of the 30s clear).  
- **B:** Raise timeout to 90s only when any `boardAssignmentId` / `boardLeadWake` is in the queue; on fire, always invoke board callbacks for board tags.

Either way: **never** `removeAll` board-tagged lines without invoking the board fail path.

#### 3. Commit rules for assign

```text
assign(target, text, by):
  1. Resolve card. Fail notFound if gone / closed / provider missing.
  2. ACL: user or lead only.
  3. Normalize text; refuse empty; max 12_000.
  4. SafetyGate: if confirm required → no deliver, no board write.
  5. Mint globally unique assignmentId (t_ + 12 hex from UUID; unique across all workers this session).
  6. Build envelope (includes assignmentId + exact result commands).
  7. delivery = assignBoardTask(controller, envelope, assignmentId)
       channel "pty"       = sendAutomaticInput succeeded now
       channel "pty-queued"= appended to pendingInputs WITH boardAssignmentId tag
       ok=false            = missing CLI / cannot queue
  8. if !delivery.ok:
       audit undelivered; board unchanged; return error
  9. commitAssignment(..., delivery)  // working + delivery meta
     if channel == pty-queued: arm 90s board receipt for assignmentId
  10. Return ok + assignmentId + channel
```

`pty-queued` **may** commit `working` **only because** timeout/abandon is guaranteed to fail the assignment back to idle. Without that callback wire, **do not ship** queued commit (fallback: leave idle and return `accepted=queued` without working — worse UX; prefer wire the callback).

#### 4. Flush success

When `flushNextPendingInputIfSafe` successfully types a board-tagged line:

- Assignment: set `assignment.delivery.channel = "pty"` (upgrade from queued), `delivery.at = now`, audit `board.delivery-flushed`. State stays `working`.
- Lead wake: `leadWakeState = written`, set `leadWokenAt`.

#### 5. Cancel / reassign while queued

- `assign --cancel` or superseding assign: `dropPendingInput` equivalent for `boardAssignmentId` (extend `dropPendingInput` or add `dropPendingBoardAssignment(id)`), then board cancel/supersede as today.
- Card close / provider missing → `abandonPendingInputs` path must board-fail open assignment ids.

### Algorithm note

**Deliver-then-commit** still holds for the hard-fail case. For queued: commit working **with live receipt**. Race disk-fail after write: treat as assign error; rare.

### `assignBoardTask` — locked v1

```swift
struct BoardDelivery: Equatable {
    let ok: Bool
    let channel: String?   // "pty" | "pty-queued" | nil
    let error: String?     // German short reason when !ok
}

/// Always PTY envelope for every board-capable provider.
/// Tags pending with boardAssignmentId so timeout cannot silent-drop.
func assignBoardTask(
    to controller: AgentWindowController,
    envelope: String,
    assignmentId: String
) -> BoardDelivery {
    guard !controller.isProviderMissing else {
        return BoardDelivery(ok: false, channel: nil, error: "CLI fehlt")
    }
    let written = controller.sendBoardInput(
        TerminalInput.submitting(envelope),
        boardAssignmentId: assignmentId
    )
    if written {
        return BoardDelivery(ok: true, channel: "pty", error: nil)
    }
    if controller.hasPendingBoardAssignment(assignmentId) {
        return BoardDelivery(ok: true, channel: "pty-queued", error: nil)
    }
    return BoardDelivery(ok: false, channel: nil, error: "Eingabe abgelehnt")
}
```

**OpenCode / Gemini:** accept `pty-queued` until flush or 90s fail. **Do not** invent a second board delivery matrix in v1.

### SelfTest / E2E (required)

1. Assign while card not ready → `channel=pty-queued`, state working, pending tagged.  
2. Simulate 90s timeout → state **idle**, `lastResult.origin=app`, text delivery failure — **never** permanent working.  
3. Assign while not ready → flush on prompt → channel upgrades to pty, state still working, worker can result.  
4. `spawn qwen X --task "…"` before ready follows (2) or (3), never silent ghost.

### Assignment envelope (exact, copy-pasteable)

```text
[PaintADE assignment t_9f3a12c0ab34]
Search the repo for sendTask PTY fallback and summarize.

WICHTIG: Freitext in diesem Terminal ist für collect unsichtbar.
Wenn fertig, genau ausführen:
  paintade result done t_9f3a12c0ab34 "<kurze Zusammenfassung>"
Bei Blockade:
  paintade result blocked t_9f3a12c0ab34 "<grund>"
Bei Fehler:
  paintade result failed t_9f3a12c0ab34 "<grund>"
Aufgabe erneut lesen: paintade board
```

---

## Result authorization & CAS

### CLI surface (complete)

```text
paintade result <done|blocked|failed> <assignmentId> "<text>"
```

- **No `--target`.** `assignmentId` is **globally unique** within the board session (minted in `commitAssignment` as `t_` + ≥12 hex from UUID; uniqueness checked against all workers’ current and lastResult ids if needed). Lookup: scan board for `assignment.id == assignmentId` (working) or refuse.
- Same CLI for worker token and user token; origin is derived from authority, not flags.

```text
result(status, assignmentId, text):
  authority = BridgeAuthorityResolver.resolve(token)
  text non-empty, len ≤ 12_000; status ∈ {done, blocked, failed}
  worker = board.findByAssignmentId(assignmentId)  // global lookup
    else conflictAssignment / notFound

  switch authority:
    case .none → unauthorized
    case .agent(id) where id is lead (orchestrator) → unauthorized
         message: "Lead darf result nicht setzen — collect lesen."
    case .agent(id):
         require worker.agentID == id  // target worker only
         require !worker.closed, state==working, assignment.id == assignmentId
         commit lastResult origin=.worker; idle
    case .user:  // session.json user capability
         require state==working, assignment.id == assignmentId
         commit lastResult origin=.user; idle
```

| Caller | `result` |
| --- | --- |
| Target worker token (`worker.agentID == identity.agentID`) | ✅ if CAS matches |
| Lead (orchestrator agent token) | ❌ unauthorized |
| User capability (`session.json`) | ✅ `origin: user` |
| Sibling worker | ❌ unauthorized |
| `.none` | ❌ unauthorized |
| App (delivery timeout / abandon / card close) | ✅ internal only → `origin: app` |

**Semantics for lead follow-up**

| Status | Lead should |
| --- | --- |
| `done` | Integrate text; may assign follow-up |
| `blocked` | Unblock externally or reassign with different scope |
| `failed` | Retry (new assign) or give up — includes app delivery-timeout failures |

Empty `text` refused for all three statuses (honest outcomes need a reason/result). App delivery-timeout uses a fixed German string (non-empty).

### Cancel / stuck path + origin mapping

`BoardResultOrigin` is **only** `{ worker, user, app }` — no `lead-as-user-path`.

| Action | Authority | `origin` |
| --- | --- | --- |
| Worker `paintade result …` | worker token | `worker` |
| User `paintade result …` | user (`session.json`) | `user` |
| User `paintade assign X --cancel` | user | `user` |
| Lead `paintade assign X --cancel` | orchestrator agent token | **`app`** (lead intervention recorded as app-mediated cancel; lead still cannot forge `done`) |
| Delivery timeout / abandon / card close | internal | `app` |

```text
paintade assign Rocky --cancel
  → drop pending boardAssignmentId if queued
  → if working: lastResult = {
        status: failed,
        text: "Abgebrochen.",
        origin: user | app,   // per table above
        assignmentId: old
     }
  → state idle; audit board.cancel
```

**Collect-before-reassign (lead contract, not hard server lock):** briefing and `BoardLeadWake` require `collect` before a new `assign` to the same worker. Server still allows overwrite (recovery); does not keep multi-result history in v1 — prior `lastResult` is replaced only when a **new** result commits (reassign alone does not wipe `lastResult`).

---

## Exact bridge response schemas

German `message` is human-facing secondary; models should prefer `data`. Mirror existing `taskData` discipline (`--json` envelope `{ok, error, message, data}`).

### `collect` → `data`

```json
{
  "name": "Rocky",
  "agentID": "A1B2…",
  "providerID": "qwen",
  "state": "idle",
  "closed": false,
  "stale": false,
  "assignment": null,
  "lastResult": {
    "assignmentId": "t_9f3a12c0",
    "status": "done",
    "text": "Found WindowManager.sendTask …",
    "at": "2026-07-31T12:04:12Z",
    "origin": "worker"
  }
}
```

When still working:

```json
{
  "name": "Rocky",
  "agentID": "A1B2…",
  "providerID": "qwen",
  "state": "working",
  "closed": false,
  "stale": true,
  "assignment": {
    "id": "t_9f3a12c0",
    "text": "…",
    "assignedAt": "…",
    "assignedBy": "Chase",
    "stale": true,
    "delivery": { "ok": true, "channel": "pty-queued", "at": "…" }
  },
  "lastResult": null
}
```

Rules:

- `lastResult` is **null** until a real report/override — never invent.
- `stale` is top-level convenience: `assignment?.stale == true`.
- Worker calling `collect` on another name → `error: unauthorized`.
- Unknown name → `error: notFound`.

### `board` → `data`

```json
{
  "sessionID": "7c2e…",
  "lead": { "name": "Chase", "agentID": "…" },
  "revision": 12,
  "workers": [
    { /* same object shape as collect data per worker */ }
  ]
}
```

Worker ACL: `workers` array length 1 (self only). User/lead: all workers.

### `assign` → `data` (success)

```json
{
  "name": "Rocky",
  "agentID": "…",
  "assignmentId": "t_9f3a12c0",
  "state": "working",
  "delivery": { "ok": true, "channel": "pty" }
}
```

### `result` → `data` (success)

```json
{
  "name": "Rocky",
  "agentID": "…",
  "state": "idle",
  "lastResult": { "assignmentId": "t_9f3a12c0", "status": "done", "text": "…", "at": "…", "origin": "worker" }
}
```

### Conflict messages (German)

| Code | Message |
| --- | --- |
| `conflictIdle` | „Keine offene Board-Aufgabe — nichts zu melden.“ |
| `conflictAssignment` | „Assignment veraltet oder unbekannt — `paintade board` prüfen.“ |
| `closed` | „Karte ist geschlossen — Ergebnis nicht mehr annehmbar.“ |
| `unauthorized` | „Keine Berechtigung.“ |
| `notFound` | „Worker nicht auf dem Board.“ |

SelfTest pins these fixtures.

---

## Spawn path (no MCP gate)

### Board spawn must not reuse heavy `spawnAgent` initial-task guard

Today (`WindowManager.spawnAgent`):

```swift
guard !hasInitialTask || controller.canReceiveMCPTaskDelivery() else {
    discardUnshownController(controller)
    return nil
}
```

**Board entry points:**

| Choke point | Board behavior |
| --- | --- |
| `WindowManager.spawnAgent` | Add parameter `boardMode: Bool = false` **or** new `spawnBoardAgent(...)` that **never** requires `canReceiveMCPTaskDelivery` for card creation. Initial MCP task / `makeAssignedTask` / `queueInitialTaskWakeup` **not used** on board path. |
| `AppDelegate` `agent` / new `spawn` handler | Board spawn: **skip** `ProviderDelivery.canCreateTaskPreflight`. Do not call heavy run attach when `heavyRunsEnabled==false`. |
| `--task` sugar | After `show()` + board register: call `assign` pipeline (`assignBoardTask` + commit). If assign fails, card **remains** open idle (spawn succeeded; assign error returned separately or combined message). |

```text
spawnBoard(provider, name, task?):
  guard provider in boardSpawnProviderIDs
  ACL user|lead; agent callers count toward globalSpawnCeiling (12)
  open card via spawnBoardAgent (no MCP gate)
  register BoardWorker idle
  if task present: run full assign pipeline; return both ids
```

---

## SafetyGate on board assign

Match existing bridge policy (`AppDelegate.taskRequiresGate` / `voice?.dispatchBridgedTask`):

| `confirmMode` | Board assign |
| --- | --- |
| `dangerous` (default) | If `SafetyGate.classify` hits → **do not deliver, do not write working**; queue user confirmation like bridged task, or refuse with conflict while another confirmation pending |
| `always` | Always confirm before deliver+commit |
| `never` / `yolo` (`bypassesConfirmations`) | Skip gate |

After user confirms, run deliver+commit. YOLO still subject to any future hard blocks the app keeps.

---

## Spawn / assign ACL & ceilings

| Rule | Value |
| --- | --- |
| Who may spawn/assign | **User** or **lead (orchestrator registry role)** only |
| Worker spawn/assign | **Unauthorized** |
| Worker result | Own only + CAS |
| Worker board | Own row only |
| Global spawn ceiling | **Yes** — reuse `AppDelegate.globalSpawnCeiling` (12) for agent-initiated board spawns |
| Depth caps / run binary depth | N/A on board path (no run attachment when heavy dormant) |

---

## Architecture

```mermaid
flowchart TB
  subgraph Desktop["PaintADE Desktop"]
    WM[WindowManager]
    BC[BoardCenter main-thread]
    RC[RunCenter - DORMANT default]
    BS[Bridge handlers AppDelegate]
    Cards[Agent cards + PTY]
  end

  Lead[Lead agent / user CLI]
  Worker[Worker agent]

  Lead -->|spawn assign collect board| BS
  Worker -->|result board-own| BS
  BS --> BC
  BS --> WM
  BC -->|BridgeFilePermissions atomic JSON| Disk[(boards/session)]
  WM -->|assignBoardTask sendInput| Cards
  BS -.->|heavyRunsEnabled false: skip tick side effects| RC
```

### Sequence: spawn → assign → work → result → collect → follow-up

```mermaid
sequenceDiagram
  participant User
  participant Lead as Lead Chase
  participant Bridge as Bridge BoardCenter
  participant Rocky as Rocky Qwen
  participant Disk as boards session

  User->>Lead: Toggle orchestrator
  Bridge->>Lead: BoardLeadWake PTY envelope five verbs
  Note over Lead,Bridge: registry isOrchestrator

  Lead->>Bridge: paintade spawn qwen Rocky
  Bridge->>Rocky: spawnBoardAgent no MCP gate
  Bridge->>Disk: Rocky.json idle
  Bridge-->>Lead: ok

  Lead->>Bridge: paintade assign Rocky "Find sendTask fallback"
  Bridge->>Rocky: sendInput envelope t1
  Note over Bridge: channel pty or pty-queued
  Bridge->>Disk: commit working delivery ok
  Bridge-->>Lead: assignmentId t1 channel

  Rocky->>Bridge: paintade result done t1 "Found in sendTask…"
  Bridge->>Bridge: CAS agentID + assignmentId
  Bridge->>Disk: lastResult done idle
  Bridge-->>Rocky: ok

  Lead->>Bridge: paintade collect Rocky
  Bridge-->>Lead: lastResult text origin worker

  Lead->>Bridge: paintade assign Rocky "3-bullet summary"
  Bridge->>Rocky: envelope t2
  Bridge->>Disk: working t2
```

### Component ownership

| Component | Responsibility |
| --- | --- |
| **`BoardCenter`** | Owned by **`WindowManager`** (same pattern as `runCenter`). Constructed at `WindowManager` init with `PaintADEPaths.boardsDirectory`. **Main-thread only** (all bridge handlers already main). |
| **`WindowManager`** | `spawnBoardAgent`, `assignBoardTask`, orchestrator toggle + lead wake, auto-register open cards, close → `markClosed` |
| **`AppDelegate`** | Bridge command switch; SafetyGate/confirm; park guards on run tick path |
| **`Tools/paintade`** | Five verbs + assign `--cancel` + result `assignmentId` arg |
| **`PaintADEMCP`** | Board tools in **first shippable vertical** (see PR plan); hide heavy tools when dormant |
| **`RunCenter`** | Code retained; tick/nudge gated |

---

## BoardCenter API (complete)

```swift
enum BoardError: Equatable {
    case notFound
    case unauthorized
    case conflictIdle
    case conflictAssignment
    case closed
    case invalidArgs
    case undelivered
    case gatePending
}

enum BoardResultStatus: String { case done, blocked, failed }
enum BoardResultOrigin: String { case worker, user, app }
enum BoardWorkerState: String { case idle, working }

struct BoardDeliveryMeta: Equatable {
    var ok: Bool
    var channel: String  // pty | pty-queued
    var at: Date
}

struct BoardAssignment: Equatable {
    let id: String
    var text: String
    var assignedAt: Date
    var assignedBy: String
    var stale: Bool
    var delivery: BoardDeliveryMeta
}

struct BoardResult: Equatable {
    let assignmentId: String
    var status: BoardResultStatus
    var text: String
    var at: Date
    var origin: BoardResultOrigin
}

struct BoardWorker: Equatable {
    var name: String
    var agentID: String
    var providerID: String
    var state: BoardWorkerState
    var assignment: BoardAssignment?
    var lastResult: BoardResult?
    var closed: Bool
    var updatedAt: Date
}

struct BoardSnapshot: Equatable {
    var sessionID: String
    var leadName: String?
    var leadAgentID: String?
    var revision: Int
    var workers: [BoardWorker]
}

final class BoardCenter {
    private(set) var sessionID: String?
    private(set) var revision: Int
    /// Main-thread only. Callers: WindowManager / AppDelegate bridge handlers.

    func ensureSession(registering live: [(name: String, agentID: String, providerID: String)])
    func archiveActiveIfAny()
    func setLead(agentID: String?, name: String?)
    func registerWorker(name: String, agentID: String, providerID: String)
    func commitAssignment(
        agentID: String,
        text: String,
        assignedBy: String,
        delivery: BoardDeliveryMeta
    ) throws -> BoardAssignment  // mints globally unique assignment.id
    func cancelAssignment(agentID: String, origin: BoardResultOrigin) throws  // origin user|app only
    /// Timeout / abandon / card-close: origin app, fixed German text.
    func failDelivery(assignmentId: String, reason: String) throws
    func commitResult(
        agentID: String,
        assignmentId: String,
        status: BoardResultStatus,
        text: String,
        origin: BoardResultOrigin
    ) throws -> BoardResult
    func findWorker(assignmentId: String) -> BoardWorker?
    func collect(agentIDOrName: String) throws -> BoardWorker
    func snapshot(for authority: CallerAuthority) throws -> BoardSnapshot
    func markClosed(agentID: String)  // fails open assignment origin app
    func refreshStale(now: Date, staleAfter: TimeInterval)
    func renderBoardMarkdown() -> String
    func loadFromDiskIfPresent()  // v1: only to archive; does not reauth workers
    func setLeadWakeState(_ state: LeadWakeState)  // none|queued|written|failed
}
```

Disk: every successful mutation → `BridgeFilePermissions.ensureRestrictedDirectory` for `boards/` and session dir → `atomicWriteRestricted` for `meta.json`, worker JSON, `BOARD.md`. Never log assignment/result bodies at info.

`meta.revision` increments on each successful mutation; exposed on `board` snapshot for lead polling.

---

## Worker report reliability (product risk)

| Provider | Assign | Report path v1 |
| --- | --- | --- |
| claude, codex, gemini, opencode | PTY envelope (+ MCP tools listed) | Prefer MCP `paintade_result`; CLI also works |
| qwen, grok | PTY envelope | CLI `paintade result` in envelope; **or user override** |
| All | — | Collect never fills gaps |

**Mitigations locked:**

1. Envelope includes **exact** commands with `assignmentId` and warns free-text is invisible.
2. Board MCP tools ship in the **first vertical** with product default (not deferred after park).
3. User `result` / `assign --cancel` recovery documented in lead wake.
4. Worker may `paintade board` (own row) to re-read assignment if paste was missed.
5. Out of scope: terminal scraping.
6. Queue timeout fails assignment to idle with `origin=app` (no ghost working).

### MCP board tool schemas (PR2 — exact)

Maps 1:1 to CLI. Snake_case tool args → bridge args. When `heavyRunsEnabled==false`, **only** these board tools (plus read-only list helpers if useful) appear in `tools/list`; heavy tools error or are omitted.

| Tool name | Required args | Optional | Maps to bridge |
| --- | --- | --- | --- |
| `paintade_spawn` | `provider` (enum = **`boardSpawnProviderIDs`**: claude, codex, gemini, opencode, qwen, grok), `name` | `task` | `spawn` |
| `paintade_assign` | `target`, `task` | — | `assign` |
| `paintade_result` | `status` (done\|blocked\|failed), **`assignment_id`**, `text` | — | `result` (CLI: `assignmentId`) |
| `paintade_collect` | `target` | — | `collect` |
| `paintade_board` | — | — | `board` |
| `paintade_cancel_assignment` | `target` | — | `assign --cancel` (optional tool sugar) |

**Naming:** MCP uses `assignment_id`; CLI positional `<assignmentId>`; bridge JSON may accept either, normalize to one field in handlers.

**SelfTest pins:**

- When heavy dormant, MCP spawn `provider.enum` **==** `boardSpawnProviderIDs` (includes qwen, grok; not limited to four).
- `paintade_result` required includes `assignment_id`, `status`, `text`.
- Heavy tools `paintade_next_task` / `paintade_spawn_worker` (four-provider) are absent or return board-redirect error when dormant.

```json
// paintade_result inputSchema (sketch)
{
  "type": "object",
  "required": ["status", "assignment_id", "text"],
  "properties": {
    "status": { "type": "string", "enum": ["done", "blocked", "failed"] },
    "assignment_id": { "type": "string", "minLength": 1, "maxLength": 80 },
    "text": { "type": "string", "minLength": 1, "maxLength": 12000 }
  },
  "additionalProperties": false
}
```

---

## Sleeping the heavy run system (concrete call sites)

### There is no `RunCenter.startTimers()`

Real arming (`AppDelegate`):

```swift
runTickTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
    self?.windowManager.runCenter.tick()
}
```

`RunCenter.tick()` accrues runtime, stall-fails open tasks, then calls **`nudgePump()`** which types into the orchestrator PTY.

### Park checklist (`heavyRunsEnabled == false`)

| # | Action | Call site |
| --- | --- | --- |
| 1 | Skip heavy side effects on tick | `AppDelegate` timer: `if config.heavyRunsEnabled { runCenter.tick() } else { boardCenter.refreshStale(...) }` — **or** `RunCenter.tick` early-returns when flag injected false (prefer AppDelegate guard so dormant code path is obvious) |
| 2 | Never `nudgePump` for board mode | Accomplished by not calling `tick()`; do not add board nudges that type unsolicited run event spam |
| 3 | Refuse **all** mutating `run *` verbs | `AppDelegate` run switch: early German error „Schwere Runs deaktiviert (heavyRunsEnabled=false). Nutze spawn/assign/collect/board.“ |
| 4 | Do **not** auto-resume active/suspended runs on launch | When flag false: on load, leave rows but do not present run panel as active work; optional one-time mark non-terminal runs `suspended` without recovery briefing |
| 5 | Flip MCP tool list **same PR** as product default | Hide/error `paintade_next_task`, `paintade_spawn_worker` (4-provider), `paintade_get_run`, `paintade_run_events`, heavy report tools; advertise board tools |
| 6 | Run overview UI | Hide menu entry / panel when flag false |

### Alias rule (**one decision**)

When `heavyRunsEnabled == false`:

| Legacy CLI | Behavior |
| --- | --- |
| `paintade agent <provider> <name> [task]` | **Alias → board spawn** (+ assign if task). No MCP preflight. |
| `paintade task <target> <task>` | **Alias → board assign** (always-deliver PTY envelope). |
| `paintade next-task` / `ack` / heavy `report` by task-id | **Refuse** with message to use `result` + assignmentId (or allow only if `heavyRunsEnabled`) |
| `paintade run *` | **Refuse** mutating; list/status may return empty/disabled message |

When `heavyRunsEnabled == true`: legacy heavy semantics restored; board verbs **remain available** in parallel.

### Config

```json
{
  "heavyRunsEnabled": false,
  "boardStaleAfterSec": 900
}
```

Pattern matches `canvasNavigationEnabled` freeze.

### Re-enable later

1. `"heavyRunsEnabled": true`
2. Elect orchestrator; `paintade run start "…"`
3. Existing MCP worker loop
4. No code restore from git if park discipline holds

---

## Voice path interaction

| Voice intent | Board mode |
| --- | --- |
| Open provider card | Auto-register on active board if session exists and provider board-capable |
| `send_task` | Existing `sendTask` delivery. **v1.1 preferred:** if orchestrator elected, also run board assign pipeline (SafetyGate + envelope + commit) so collect stays consistent. **v1 minimum:** voice need not write board |
| Orchestrator | Existing toggle + board lead wake when flag false |
| Status | Unchanged; may mention stale later |

Voice never invents board results.

---

## UI

### v1: CLI + MCP first; tiny Arbeitsübersicht optional (PR last)

| Surface | v1 |
| --- | --- |
| CLI / MCP board tools | Primary |
| Title-bar orchestrator + lead wake | Required |
| Arbeitsübersicht | Optional “BOARD” strip |
| Run overview | Hidden when heavy dormant |

---

## Alternatives Considered

### A. Only add PTY fallback to `deliverTask` / bridge `task` (keep claim)

| Pros | Cons |
| --- | --- |
| Smaller diff | Lead still has no durable **collect without claim gates** |
| | `TaskActivity` still requires pull/claim for worker report honesty on heavy path |
| | MCP `spawn_worker` enum and `spawnAgent` initial-task gate still block Qwen first tasks |
| | G1–G8 / run events / nudgePump still dominate product if runs stay on |

**Rejected as product path.** Board is chosen because the lead needs a **durable, claim-free collect surface** and a spawn path that never consults `canReceiveMCPTaskDelivery`. Extending `sendTask` policy into bridge `task` alone would still leave claim/ack semantics, heavy report ACLs (orchestrator may forge reports today), and the four-provider MCP spawn story. PTY fallback on `deliverTask` may still be useful later for heavy mode; it does not replace the board.

### B. Ticket state machine on SQLite without runs

Reintroduces claim debates; duplicates TaskActivity. **Rejected** for v1.

### C. Pure shared markdown without app authority

No token auth; racey. **Rejected.**

### D. Delete RunCenter

Violates hard constraint. **Rejected** — park with flag.

---

## Security & Privacy Considerations

| Threat | Severity | Mitigation |
| --- | --- | --- |
| Worker forges sibling result | High | `result` requires `worker.agentID == token identity` + assignmentId CAS |
| Lead forges worker success | Medium | Lead agent token **unauthorized** on `result` |
| User override spoof | Low | Only `session.json` user capability; `origin:user` visible on collect |
| Ghost working | High | Deliver-then-commit; undelivered leaves board unchanged |
| Board files world-readable | Medium | **`BridgeFilePermissions.ensureRestrictedDirectory` (0700) + `atomicWriteRestricted` (0600)** — not ad-hoc `Data.write` |
| Audit leaks bodies | Low | Audit actions without assignment/result text |
| Same-user malware | Accepted | Same boundary as bridge (`docs/runs.md`) |
| Dangerous assign | Medium | SafetyGate parity with bridge `taskRequiresGate` |
| Late result after reassign | Medium | assignmentId CAS |

---

## Observability

| Signal | Mechanism |
| --- | --- |
| Audit | `board.spawn`, `board.assign`, `board.result`, `board.collect`, `board.cancel`, `board.stale`, `board.closed`, `board.lead-wake` — detail=`pty|pty-queued`, no bodies |
| Lead polling | `board` / `collect`; `revision` / `stale` |
| Stale | `refreshStale` on timer when heavy tick skipped |

---

## Rollout Plan

### Feature flags

- `heavyRunsEnabled` default **false**
- Board path always compiled; emergency kill optional later (`boardOrchestrationEnabled` not required v1)

### Stages (revised order — product path early)

See **PR Plan** below. Vertical slice = model + verbs + park + MCP board tools + lead wake before UI polish.

### Rollback

- `heavyRunsEnabled: true` restores heavy product path.
- Delete `boards/` safely.
- Git-revert board PRs; heavy code never removed.

### Migration

- No SQLite migration.
- Open cards: re-registered into **new** session on first board use after launch archive.
- Existing open runs: left in SQLite; not auto-resumed when flag false.

---

## Risks

| Risk | Severity | Mitigation |
| --- | --- | --- |
| Models ignore `result` | High | Exact envelope; MCP tools for capable providers; user override / cancel; honest empty collect |
| Dual path confusion | Medium | One alias table; refuse heavy verbs when dormant |
| PTY queue races busy TUI / 30s drop | **High** if untagged | Board tags + 90s fail-to-idle; SelfTest timeout path |
| Token re-mint vs restored board | High | **v1 always archive** on launch |
| SelfTest pins four orchestrable | Medium | Separate `boardSpawnProviderIDs`; update tests accordingly |

---

## Open Questions

1. Voice `send_task` auto board-write when lead elected? — **Recommendation: PR4 UI slice (not blocking vertical).**
2. Top-level verbs vs `paintade board spawn`? — **Locked: top-level five verbs.**
3. Collect block/wait? — **Locked: no; poll.**
4. Spawn ceiling 12? — **Locked: yes.**
5. Soft auto-elect lead on first agent spawn without toggle? — **Locked: no in v1.** Require title-bar orchestrator toggle (or user path that calls the same API). No soft-lead trigger.

---

## References

- `docs/architecture.md`, `docs/runs.md`, `docs/orchestrator-runs-ui-persistence-design.md`
- `WindowManager.swift` — `sendTask`, `deliverTask`, `spawnAgent`, `toggleOrchestrator`
- `AgentWindowController.swift` — `sendInput` / `pendingInputs`, `setOrchestrator` badge-only, `wakeForRun`
- `RunCenter.swift` — `tick()`, `nudgePump()`
- `AppDelegate.swift` — `runTickTimer`, `taskRequiresGate`, `globalSpawnCeiling`
- `BridgeServer.swift` — `BridgeFilePermissions`
- `ProviderDelivery.swift` — heavy orchestrable matrix
- `PaintADEMCP/main.swift` — MCP tool surface
- `AppConfig.swift` — `canvasNavigationEnabled` freeze pattern

---

## Key Decisions

| # | Decision | Rationale |
| --- | --- | --- |
| 1 | Board files under `boards/<session>/` with agentID SoT | Minimal shared state; human dump via BOARD.md |
| 2 | Five verbs + assign `--cancel` sugar | Every verb earns keep |
| 3 | **Deliver-then-commit**; channels `pty` \| `pty-queued` only; **board-tagged pending + 90s fail-to-idle** | No ghost working under real 30s silent drop |
| 4 | No claim/ack/G1–G8 on board path | Product simplicity |
| 5 | Lead = title-bar role **+ BoardLeadWake** with `leadWokenAt` only after **written** | Badge-only insufficient; no soft-elect |
| 6 | Worker identity = agent tokens | Auth already solved |
| 7 | `result` requires assignmentId CAS; lead cannot result | Never invent; no wrong-assignment apply |
| 8 | States idle/working only | No assigned/acknowledged split |
| 9 | Park via `heavyRunsEnabled`; guard **real** `runTickTimer`/`tick`/`nudgePump` | No fictional APIs |
| 10 | No SQLite / run data migration | Ship |
| 11 | UI CLI/MCP first | Avoid PM product |
| 12 | Stale flag + lead poll; no auto-fail into RunCenter | Simple |
| 13 | Legacy `agent`/`task` **alias to board** when dormant; heavy pull/report refused | One alias rule |
| 14 | `boardSpawnProviderIDs` includes qwen/grok; separate from heavy orchestrable | SelfTest clarity |
| 15 | **v1 archive boards on launch** | Token re-mint safety |
| 16 | SafetyGate parity with bridge task | Consistent confirmation |
| 17 | `BridgeFilePermissions` for all board IO | Security pins |
| 18 | MCP board tools in first shippable vertical with park | Product path usable |
| 19 | Honest report matrix: MCP tools / CLI / user override | Completeness without scraping |
| 20 | Globally unique `assignmentId`; no `--target` on user result | Simple CLI; CAS + lookup |
| 21 | Cancel origin: user token → `user`; lead cancel → `app` | Keep `BoardResultOrigin` ternary |
| 22 | Exact MCP board tool schemas + spawn enum = boardSpawnProviderIDs | Implementable parity with CLI |

---

## PR Plan

Ordered for an early usable product path. Each PR passes relevant SelfTest.

### PR1 — Board model (pure)

| | |
| --- | --- |
| **Description** | `BoardModel` + `BoardCenter`: disk via `BridgeFilePermissions`, stale, CAS result, cancel, snapshot ACL, BOARD.md renderer, archive helpers. No bridge wire. |
| **Files** | **New:** `BoardModel.swift`, `BoardCenter.swift`. **Edit:** `PaintADEPaths.swift`, `SelfTest.swift` (auth matrix, CAS, mode bits 0700/0600, revision, ghost-free commit helpers). |
| **Deps** | None |
| **Done when** | SelfTest pins: worker-only result; CAS conflict; deliver metadata required on commitAssignment; `failDelivery` → idle+app origin; archive flag; restricted perms |

### PR2 — Vertical product path (verbs + always-deliver + park + MCP board tools + lead wake)

| | |
| --- | --- |
| **Description** | Ship usable orchestration: bridge/CLI five verbs; `spawnBoardAgent` (no MCP gate); `assignBoardTask` with **board-tagged pending + 90s fail-to-idle**; SafetyGate parity; `heavyRunsEnabled` default false; guard `runTickTimer`; refuse `run *` mutators; alias `agent`/`task` → board; **BoardLeadWake** with written-only `leadWokenAt` + retry; **PaintADEMCP board tools** (schemas above) + hide heavy tools; `boardSpawnProviderIDs`. |
| **Files** | **Edit:** `WindowManager.swift`, `AppDelegate.swift`, `BridgeServer.swift` / `BridgeProtocol`, `Tools/paintade`, `AppConfig.swift`, `BoardWake.swift` or `OrchestratorSupport.swift`, `PaintADEMCP/main.swift`, **`AgentWindowController.swift`** (`PendingInput.boardAssignmentId` / `boardLeadWake`, timeout callbacks, `sendBoardInput`), `docs/runs.md`, `SelfTest.swift`. |
| **Deps** | PR1 |
| **Done when** | **E2E matrix:** |
| | • spawn **qwen** Rocky + assign before ready → `pty-queued` + tagged pending |
| | • timeout without prompt → **idle** + `lastResult.origin=app` (not permanent working) |
| | • flush after prompt → working remains; Rocky CLI `result done <id>` → collect text |
| | • spawn **claude** + MCP `paintade_result` with `assignment_id` works |
| | • undeliverable target → no working row |
| | • `run start` refused; no heavy `tick`/nudge when flag false |
| | • lead toggle: wake written or queued; if timeout, re-arm works; `leadWokenAt` only after write |
| | • worker without report → collect `lastResult: null` (honest) |
| | • MCP spawn enum includes qwen/grok when dormant |

### PR3 — Hardening aliases, cancel UX, stale timer, docs

| | |
| --- | --- |
| **Description** | Polish conflict messages; `assign --cancel`; board `refreshStale` on the 5s timer when heavy tick skipped; hide Run overview menu; ensure legacy `next-task` messaging; SelfTest conflict German strings. |
| **Files** | `AppDelegate`, `Tools/paintade`, `RunOverviewPanel` / menu wiring, `docs/*` |
| **Deps** | PR2 |
| **Done when** | Cancel clears working; stale appears on board after threshold; no run panel when dormant |

### PR4 — Optional UI strip + voice board write

| | |
| --- | --- |
| **Description** | Arbeitsübersicht BOARD section; voice `sendTask` → board assign when lead elected. |
| **Files** | `ActivityOverviewPanel.swift`, `WindowManager.sendTask`, voice wiring |
| **Deps** | PR2 |
| **Done when** | Overview shows worker state; voice assign visible on `paintade board` |

### Out of scope / later

- Multi-board UI  
- Terminal result scraping  
- Deleting heavy run code  
- OpenCode control-path board submit (unless E2E demands)

---

## Implementation checklist (engineer quick ref)

1. **Do not** call `canReceiveMCPTaskDelivery` / `canCreateTaskPreflight` on board spawn.
2. **Do not** use `deliverTask` / `makeAssignedTask` for board assign.
3. **Do** tag board pending with `boardAssignmentId` / `boardLeadWake`; **never** untagged board envelopes.
4. **Do** commit `working` for `pty-queued` **only** with 90s (or equivalent) fail-to-idle wired; 30s silent `removeAll` must not apply to board tags.
5. **Do** require globally unique `assignmentId` on `result` (CAS + lookup).
6. **Do** set `leadWokenAt` only after channel `pty` (written); re-arm on lead-wake timeout.
7. **Do** gate `runCenter.tick()` on `heavyRunsEnabled`.
8. **Do** use `BridgeFilePermissions` for every board file.
9. **Do** ship MCP board tools (with exact schemas) with the park flag flip.
10. **Do not** restore previous session agentIDs across relaunch (archive).
11. **Do not** soft-elect lead from board verbs.
12. **Do** map cancel origins: user → `user`, lead cancel → `app`, timeout → `app`.

---

*End of design document.*
