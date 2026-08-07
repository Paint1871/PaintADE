# Board Orchestration PR2 Review

> **Historischer Review (2026-07-31).** Board-Pfad und damalige Selftest-Zahlen.
> Aktueller Peer-Vertrag und Tests:
> [`docs/current-state.md`](./current-state.md), [`docs/testing.md`](./testing.md).

| Field | Value |
| --- | --- |
| **Reviewer** | Grok Build (code review) |
| **Date** | 2026-07-31 |
| **Scope** | PR2 — vertical product path: bridge/CLI five verbs, spawn/assign always-deliver, park, MCP board tools, lead wake |
| **Design** | `docs/lightweight-board-orchestration-design.md` § PR2 Done-when (~L1180) + hard constraints / checklist |
| **Sources** | `BoardOrchestration.swift`, `BoardCenter.swift`, `BoardModel.swift`, `AgentWindowController.swift`, `WindowManager.swift`, `AppDelegate.swift`, `BridgeServer.swift`, `AppConfig.swift`, `Tools/paintade`, `PaintADEMCP/main.swift` |
| **Build / SelfTest** | `swift build` OK; `PaintADE --selftest` **604 passed, 0 failed**; `PaintADEMCP --selftest` **PASS** |

---

## Verdict: **APPROVE** (post-fix)

Initial review was **REQUEST CHANGES**. Parent agent landed B1–B4; re-verified with `swift build`, **604/0** selftest, MCP board contract. Vertical path is ready for PR3 polish.

### Post-review fixes (2026-07-31)

| ID | Fix |
| --- | --- |
| B1 | `taskRequiresGate` on board assign/spawn–task; user → `dispatchBridgedBoardAssign` (confirm before deliver); agent lead refuse |
| B2 | `assignBoardTask` drops prior `boardAssignmentId` pending before mint/send |
| B3 | `maybeDeliverBoardLeadWake` on lead spawn/assign when state is `.none`/`.failed` |
| B4 | `globalSpawnCeiling` enforced on agent board spawn |

---

## PR2 Done-when checklist

| Criterion | Status | Evidence |
| --- | --- | --- |
| Bridge/CLI five verbs: spawn, assign, result, collect, board | **Met** | `BridgeProtocol.Command` + `AppDelegate.handleBoardRequest`; `Tools/paintade` cases |
| `spawnBoardAgent` (no MCP gate) | **Met** | `BoardOrchestration.spawnBoardAgent` passes `task: nil` into `spawnAgent`; no `canCreateTaskPreflight` / `canReceiveMCPTaskDelivery` on board path |
| `assignBoardTask` board-tagged pending + 90s fail-to-idle | **Mostly met** | `sendBoardInput` tags `boardAssignmentId`; separate `boardPendingTimeoutInterval = 90`; 30s timer filters board tags out of silent `removeAll`; callbacks → `failDelivery` |
| SafetyGate parity for agent lead / user assign | **Not met** | See **B1** |
| `heavyRunsEnabled` default false | **Met** | `AppConfig` property + load default `false` when key absent |
| Guard real `runTickTimer` / skip `tick` when parked | **Met** | `AppDelegate` timer: heavy → `runCenter.tick()`, else `boardCenter.refreshStale()` |
| Refuse `run *` mutators when parked | **Met** | `.run` early unavailable message |
| Alias `agent` / `task` → board when heavy parked | **Met** | `AppDelegate` cases `.agent` / `.task` → `handleBoardRequest` spawn/assign |
| BoardLeadWake written-only `leadWokenAt` + retry | **Partial** | Written path + flush set `leadWokenAt`; queued leaves nil; timeout → `.failed`. Toggle re-arms via `setLead`. Board-verb re-arm missing — **B3** |
| PaintADEMCP board tools + hide heavy | **Met** | Board tools listed; heavy names omitted + loud redirect on call; spawn enum includes qwen/grok; MCP `--selftest` pins |
| `boardSpawnProviderIDs` includes qwen/grok | **Met** | `BoardModel.BoardProviders` + SelfTest + MCP enum |
| E2E matrix (qwen queue, timeout→idle, flush, MCP result, undeliverable, park, lead wake, honest null collect) | **Impl review only** | No AppKit SelfTest pins for pending/timeout/wake; pure model + MCP contract covered |

---

## Blocking issues (must fix before PR3)

### B1. SafetyGate parity not implemented on board assign

**Where:** `AppDelegate.handleBoardRequest` assign branch  
`/Users/lennox/Documents/PaintADE/PaintADE-mac/Sources/PaintADE/AppDelegate.swift` ~1099–1111

**Design:** assign algorithm step 4 + § SafetyGate on board assign:

- `dangerous` → if classify hits → **no deliver, no working write**; queue user confirmation like `dispatchBridgedTask` (or conflict if confirmation pending)
- `always` → always confirm before deliver+commit
- `yolo` / `never` → skip via `bypassesConfirmations`

**What shipped:**

```swift
if SafetyGate.classify(taskText: text, expectedOutput: nil) != nil,
   !config.bypassesConfirmations,
   case .user = authority {
    // empty body — user CLI proceeds without gate
}
if case .agent = authority,
   !config.bypassesConfirmations,
   SafetyGate.classify(taskText: text, expectedOutput: nil) != nil {
    return bridgeResponse(... conflict: "Gefährliche Aufgabe …")
}
```

| Authority / mode | Expected | Actual |
| --- | --- | --- |
| User + dangerous | Confirm (voice) before deliver+commit | **Delivers and commits** |
| User + `confirmMode=always` | Confirm always | **No gate** |
| Agent lead + dangerous | Refuse or confirm path | Refuse — OK as simplified parity |
| Agent lead + `always` (safe text) | Confirm | **No gate** |

`taskRequiresGate` (L1887–1890) is the correct predicate and is **not** used on the board path. Spawn `--task` sugar goes through the same assign path → same hole.

**Fix direction:** For board assign (and spawn-with-task), call `taskRequiresGate(text)`:

- User: mirror heavy `task` — if gate required, `voice?.dispatchBridgedTask` (or a board-specific confirm that runs `assignBoardTask` on yes) and return “Sicherheitsabfrage …”; never deliver/commit first.
- Agent lead: keep refuse-on-dangerous **or** same confirm path; also refuse when `confirmMode == "always"` unless YOLO.
- Ensure `gatePending` / conflict if another confirmation is already pending.

Hard constraint #16; listed in PR2 description.

---

### B2. Superseding assign does not drop prior board-tagged pending

**Where:** `WindowManager.assignBoardTask`  
`/Users/lennox/Documents/PaintADE/PaintADE-mac/Sources/PaintADE/BoardOrchestration.swift` ~85–144  
Cancel path correctly calls `dropPendingBoardAssignment` (~158); reassign does not.

**Design** (§ Delivery cancel/reassign):  
> `assign --cancel` **or superseding assign**: drop pending for `boardAssignmentId`, then board cancel/supersede.

**Bug scenario:**

1. Assign A while card not ready → `pty-queued`, pending tagged with A, state `working`.
2. Assign B to same worker (recovery overwrite) → pending appends B; `commitAssignment` overwrites SoT to B.
3. FIFO flush types **envelope A** (stale `assignmentId`) while board shows **B**.
4. Timeout on A calls `failDelivery(A)` → no matching assignment (now B) → swallowed; B may still be working.

Outcome: wrong envelope in the PTY, CAS confusion for the worker, violates “never untagged / never silent-drop board tags” spirit for the superseded id.

**Fix direction:** Before minting/sending a new assign for a controller that already has a board assignment:

```swift
if let old = boardCenter.worker(agentID: agentID)?.assignment {
    controller.dropPendingBoardAssignment(old.id)
}
// then mint provisionalId, sendBoardInput, commitAssignment
```

Optional: also drop any other board-tagged assignment entries for that controller. Cancel path already correct.

---

### B3. Lead wake: missing “first spawn/assign by elected lead” re-arm

**Where:** `deliverBoardLeadWake` only from `toggleOrchestrator`  
`WindowManager.swift` ~1286–1290  
`BoardOrchestration.deliverBoardLeadWake` ~168–180  
`handleBoardRequest` spawn/assign: **no wake call**

**Design triggers (v1):**

1. User toggles orchestrator **on** while heavy parked — **implemented**.
2. First `spawn`/`assign` by an **already elected** lead if wake has not been **written** — **missing**.

**Retry contract:** on timeout → `leadWakeState = failed`, `leadWokenAt` stays nil; re-arm on toggle off→on **or next lead board verb**. Toggle path works (`setLead` resets wake to `.none`). Board verbs never call `deliverBoardLeadWake` → Qwen/Grok lead can stay silent after a failed first wake until the user toggles the crown again.

**Fix direction:** At start of lead-authorized spawn/assign (and optionally collect/board), if `heavyRunsEnabled == false`, lead is set, and `leadWakeState` is `.none` or `.failed` (not `.queued` / `.written`), call `deliverBoardLeadWake` on the lead controller. Cap retries at 3/session (audit `board.lead-wake`) per design — currently uncapped on toggle too.

**Not blocking for “toggle sets written/queued + leadWokenAt only after write”** — that path is correct:

- Immediate write → `.written` + `leadWokenAt`
- Queue → `.queued`, `leadWokenAt` nil
- Flush → `.written` + `leadWokenAt`
- Timeout → `.failed`, `leadWokenAt` nil (`BoardCenter.setLeadWakeState`)

---

### B4. Agent board spawn ignores `globalSpawnCeiling` (12)

**Where:** `AppDelegate.handleBoardRequest` `.spawn` ~1052–1082  
Heavy `.agent` path enforces ceiling at ~555–559; board path does not.

**Design** (§ Spawn / assign ACL):  
> Global spawn ceiling — **Yes** — reuse `AppDelegate.globalSpawnCeiling` (12) for **agent-initiated** board spawns.

**Risk:** Lead MCP loop can open unlimited cards on the board path (product default).

**Fix direction:** Same check as heavy path when `authority` is `.agent` before `spawnBoardAgent`.

---

## Non-blocking / minor

| ID | Issue | Notes |
| --- | --- | --- |
| m1 | No PR2 SelfTest pins for pending tags / 90s fail-to-idle / leadWokenAt timing / park aliases | PR1 board block + MCP selftest green; AppKit pending path untested. Add pure or injectable pins before PR3 if possible. |
| m2 | Board audit events (`board.spawn`, `board.assign`, …) not emitted | Design audit table; product works without them; add when polishing. |
| m3 | Retry cap (3) on lead-wake not implemented | Design retry paragraph; toggle re-arm unlimited. |
| m4 | Board timeout reschedule can exceed ~90s when multiple board entries share one timer | Single-entry happy path is 90s; multi-entry may stretch. Prefer per-entry deadline or fire at `min(enqueuedAt)+90`. |
| m5 | `close()` does not call `abandonPendingInputs` / cancel board timers | `markClosed` still fails open assignment; weak timeout work items no-op if deallocated. Prefer explicit abandon on close for design §5. |
| m6 | Heavy `cancel` / `retry` not refused when parked | Park checklist names next-task/ack/report/run; cancel/retry still hit heavy task rows. Low risk if no heavy rows created while parked. |
| m7 | User SafetyGate empty `if` is dead code | Remove when B1 lands. |
| m8 | `docs/runs.md` not updated for board-as-default | Listed in PR2 files row; PR3 docs ok if intentional deferral. |
| m9 | Run overview menu still present when parked | Explicitly PR3 Done-when. |
| m10 | `assignBoardTask` treats all `!written` as `pty-queued` without `hasPendingBoardAssignment` assert | `enqueueOrSend` always appends on fail today; design’s explicit check would harden against future send path changes. |
| m11 | Preferred-id collision remints on commit after envelope already used provisional id | Astronomically rare (UUID); if remint, PTY text and SoT diverge. |
| m12 | PR1 M1 rename collision | Fixed: collision check runs before insert/update (`BoardCenter.registerWorker` L131–134). |
| m13 | PR1 M2 worker filename collision | Fixed: `workerFileName` includes agentID suffix. |

---

## What's verified green

### Build & tests

- `cd PaintADE-mac && swift build` — success  
- `.build/debug/PaintADE --selftest` — **604 passed, 0 failed** (includes Board PR1 block: providers, CAS, failDelivery, perms, markClosed, archive, …)  
- `.build/debug/PaintADEMCP --selftest` — board tools present, heavy tools absent from list, spawn enum = `{claude,codex,gemini,opencode,qwen,grok}`, `paintade_result` requires `status`/`assignment_id`/`text`

### Hard constraints that hold

| Constraint | Evidence |
| --- | --- |
| No MCP gate on board spawn | `spawnBoardAgent` → `spawnAgent(..., task: nil)` only; assign is separate PTY envelope |
| No `deliverTask` / `makeAssignedTask` on board assign | `sendBoardInput` + `commitAssignment` only |
| Board envelopes tagged | `PendingInput.boardAssignmentId` / `boardLeadWake` |
| 30s silent drop does not clear board tags | `schedulePendingInputTimeout` `removeAll` keeps board-tagged lines |
| 90s board receipt → fail-to-idle `origin=app` | `onBoardAssignmentTimedOut` → `failDelivery`; text `Eingabe nicht rechtzeitig zugestellt.` |
| Provider missing / undeliverable → no working | `isProviderMissing` throws `.undelivered` before commit |
| Deliver-then-commit | send/queue first, then `commitAssignment` with delivery meta |
| `leadWokenAt` only after write | `setLeadWakeState`: written sets; queued leaves; failed/none clears |
| No soft-elect | Lead only via `toggleOrchestrator` → `setLead`; verbs check `isOrchestrator` / user |
| Cancel origins | user → `.user`, lead → `.app` |
| Lead cannot forge result | `authorizeResult` throws for orchestrator |
| Collect honest null | `workerDataDict` sets `lastResult: NSNull()` when absent |
| Archive on launch | `WindowManager.init` → `boardCenter.archiveActiveIfAny()` |
| Park tick / run mutators | Timer + `.run` guard |
| Alias agent/task | When `!heavyRunsEnabled` |
| MCP board surface | Tools + selftest; heavy call → redirect error |
| BridgeFilePermissions on board IO | Unchanged from PR1; refreshStale on 5s timer when parked (bonus vs PR3) |
| Callback wiring | `makeController` sets `onBoardAssignmentTimedOut`, `onBoardLeadWakeTimedOut`, `onBoardDeliveryFlushed` |
| markClosed on card remove | Fails open assignment with app origin |

### CLI / wire

- `paintade spawn|assign|result|collect|board` + `--task` / `--cancel`  
- `assignmentId` globally unique lookup; no `--target` on result  
- Result accepts `assignmentId` / `assignment_id`  

---

## Required fixes (summary for parent agent)

1. **B1** — Wire `taskRequiresGate` + user confirm (or equivalent) on board assign / spawn-with-task; no deliver/commit when gate pending.  
2. **B2** — On superseding assign, `dropPendingBoardAssignment(old.id)` before new envelope.  
3. **B3** — Re-arm lead wake from lead spawn/assign when state is `.none`/`.failed` (and not already `.queued`/`.written`).  
4. **B4** — Enforce `globalSpawnCeiling` on agent-initiated board spawn.

After B1–B4: **APPROVE** for PR2 vertical path; m1 SelfTest pins strongly recommended in the same fix pass if feasible.

---

## Suggested SelfTest additions (non-blocking but high value)

- `failDelivery` already pinned; add: simulated pending tag list → timeout callback ids → idle + app origin (even if via a test double for `PendingInput`).  
- `setLeadWakeState(.queued)` leaves `leadWokenAt == nil`; `.written` sets it.  
- `heavyRunsEnabled` default false pin in AppConfig load fixture if not already.  
- Superseding assign drops prior pending id (unit on controller if pending is made testable, or document manual E2E).

---

*End of PR2 review.*
