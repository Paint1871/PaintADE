# Board Orchestration — Post-Ship Code Scan

> **Historischer Code-Scan (2026-07-31).** Er bewertet den Board-
> Kompatibilitätspfad und damalige Selftest-Zahlen (~604) und ist kein
> aktuelles Produkt-Handoff. Der aktuelle Peer-/Voice-Stand, Hardening und die
> heutigen Tests stehen in [`docs/current-state.md`](./current-state.md) und
> [`docs/testing.md`](./testing.md).

| Field | Value |
| --- | --- |
| **Date** | 2026-07-31 |
| **Scope** | Lightweight Board Orchestration stack + integrations |
| **Method** | Design hard constraints + PR1–4 reviews, full source read/grep, `swift build` + dual selftest |
| **Build / tests** | `swift build` OK · `PaintADE --selftest` **604 passed, 0 failed** · `PaintADEMCP --selftest` **PASS** |
| **Action** | Analysis baseline; **hardening landed 2026-07-31** (F1–F16+ product spikes) |

---

## Executive summary

Board Orchestration is a coherent, shippable product path: deliver-then-commit, board-tagged PTY receipts with a separate 90s timer, CAS results, park via `heavyRunsEnabled`, SafetyGate parity on CLI assign, MCP board surface, and an Arbeitsübersicht BOARD strip. The PR1 majors (name collision, worker filename disambiguation) and PR2 blockers (B1–B4) appear landed and match code. SelfTest covers the pure model thoroughly; it does **not** exercise the AppKit pending/timeout/flush reliability contract that the design treats as the anti-ghost core.

No **P0** “product permanently wrong / security hole” was found under the same-user trust model. Residual risk concentrates in: (1) **reliability edges** around close/abandon and multi-entry 90s reschedule stretch; (2) **relaunch consistency** where the orchestrator badge/capability is restored without rebinding board `leadAgentID` or delivering BoardLeadWake; (3) **voice `sendTask` silent fallthrough** to MCP/PTY when board assign throws; (4) **coverage gap** on the tagged-pending path; (5) **park incompleteness** for heavy `cancel`/`retry` and missing board audit signals. Disk thrash is acceptable for small worker counts but `persistWorker` rescans/decodes every worker file on each mutation. German product copy is strong on bridge errors; the BOARD UI strip mixes English state tokens with one German label.

Overall: **green to keep shipping**, with a focused 1–2 week hardening pass on reliability + relaunch lead rebind + fallthrough + tests — not a redesign.

---

## Prioritized findings

| ID | Sev | Area | File:line | Problem | Suggested fix |
| --- | --- | --- | --- | --- | --- |
| F1 | **P1** | Reliability / close | `AgentWindowController.swift:638–666`, `1048–1069`; `WindowManager.swift:676–681` | `close()` / `stopRuntimeResources()` cancel initial/run receipts but **do not** `abandonPendingInputs()` or cancel `boardPendingTimeout` / `pendingInputTimeout`. Design §5 and PR2 m5 require abandon → board-fail open assignment ids. Mitigated today because `remove` calls `markClosed` (fails open assignment), and timeout work items use `[weak self]`. Residual: delayed failDelivery if markClosed skipped, stray flushes against a dying PTY, timers outliving intent. | In `stopRuntimeResources` (or `close` before terminate): cancel both timers, call `abandonPendingInputs()` (or public wrapper). Keep `markClosed` as SoT fail path. SelfTest / manual: assign queued → close card → idle + closed, no pending timer. |
| F2 | **P1** | Reliability / timeout | `AgentWindowController.swift:996–1030` | `scheduleBoardPendingTimeout` always arms **+90s from now**. On partial expire or “no expired yet but board tags remain”, reschedule adds another full 90s. Multi-entry (lead-wake + assign, or rapid re-queue) can stretch fail-to-idle to **~180s+**, violating “90s receipt” spirit and extending ghost-`working` window. | Fire at `min(enqueuedAt)+90` (deadline-based), or reschedule with `max(0, 90 - age)`. Prefer one work item keyed by earliest board entry. |
| F3 | **P1** | Relaunch / lead consistency | `WindowManager.swift:620–626`, `1286–1293`, `1557–1578`; `BoardOrchestration.swift:192–211` | On restore, `orchestratorName` re-badges the card and `agentCapabilities.register(..., isOrchestrator: true)`, so **ACL treats the card as lead**. Board session is archived at launch (`archiveActiveIfAny`); `meta.leadAgentID` stays nil and **BoardLeadWake is never delivered** until title-bar toggle. Voice `sendTask` treats `isOrchestrator` as lead elected and assigns without wake. Lead CLI works; Qwen/Grok lead may stay “badge only” after relaunch. PR4 m4 residual, product-visible. | On card restore or `ensureBoardSession`, if exactly one `isOrchestrator` live card exists, `setLead` + `deliverBoardLeadWake`. Or clear restored orchestrator until user re-toggles (stricter). Prefer rebind + wake so product matches badge. |
| F4 | **P1** | Voice / double path | `WindowManager.swift:1560–1578` | Board assign is attempted in a `do/catch` that **swallows errors** and falls through to MCP `deliverTask` / PTY paste. For board-capable providers (esp. qwen/grok), a refuse (`undelivered`, `closed`, rare race) can become an **untagged PTY line** with no board receipt — collect stays empty while the TUI saw free text. | On board-capable + lead path: do **not** fall through. Return `false` and surface German error (speech / status). Optional: only fall through for non-board-capable providers. |
| F5 | **P1** | Test coverage | `SelfTest.swift` board block ~3230–3510; PR2 m1 | Green 604 tests pin model/CAS/perms/archive/rename. **No** pins for: board-tagged pending surviving 30s drop, 90s → `failDelivery`, flush upgrade `pty-queued`→`pty`, `leadWokenAt` only on written, `heavyRunsEnabled` default false, superseding assign drops prior pending, park refuse message strings, sendTask board path. Regression of the anti-ghost contract would not fail CI. | Extract timeout scheduling into a testable helper or inject clock/work-item; add pure unit tests for “filter 30s keep board tags” and “expire board → failDelivery callbacks”. Pin `AppConfig` load without key → `heavyRunsEnabled == false`. Pin `setLeadWakeState(.queued)` leaves `leadWokenAt == nil`. |
| F6 | **P1** | UX / stale visibility | `AppDelegate.swift:158–162`; `BoardCenter.swift:422–439`; `BoardOrchestration.swift` | `refreshStale` runs every 5s when parked and rewrites disk when flags flip, but **does not** call `onActivityChanged`. Open Arbeitsübersicht can show non-stale until unrelated activity. Mutations (assign/result/timeout) do notify (PR4 polish). | If `refreshStale` changed anything, call `windowManager.notifyBoardActivityChanged()` from the timer path (or return `Bool changed` and notify in AppDelegate). |
| F7 | **P2** | Park incompleteness | `AppDelegate.swift:934–993` vs `729–737`, `822–831`, `855–863`, `1041–1048` | Heavy `next-task` / `ack` / `report` / `block` / `run *` refused when parked. **`cancel` / `retry` still hit `TaskActivity`**. Low risk if board path never creates heavy rows; residual if old rows or mixed mode. PR2 m6 / PR3 m2. | When `!heavyRunsEnabled`, refuse cancel/retry with same German “geparkt → paintade assign --cancel / board” redirect. |
| F8 | **P2** | Observability | Design audit table vs code | Design lists `board.spawn`, `board.assign`, `board.result`, `board.collect`, `board.cancel`, `board.stale`, `board.closed`, `board.lead-wake` (no bodies). **No** `audit.record` with those actions found on the board path. Debugging multi-agent loops is harder; EREIGNISSE strip stays heavy-era only. | Emit audit on successful board mutations (detail = channel / assignmentId only — never task body). |
| F9 | **P2** | Lead wake policy | `BoardOrchestration.swift:176–211`; design L200 | Retry cap **3/session** and audit `board.lead-wake` not implemented. Toggle re-arms via `setLead` unlimited; verb re-arm (B3) exists. Spam risk low; silence after repeated queue fails still possible without user-visible count. | Track `leadWakeAttempts` on meta; stop after 3; audit each attempt. |
| F10 | **P2** | Timeout hygiene | `AgentWindowController.swift:996–1030` | Same as F2 detail: single shared timer is correct for one entry; multi-entry is the stretch case. Also no SelfTest of key construction for expire set. | See F2. |
| F11 | **P2** | ID remint race | `BoardOrchestration.swift:124–143`; `BoardCenter.swift:193–202` | Provisional id is minted with empty `existing`, then `commitAssignment` may remint if preferred collides with open/lastResult ids. Envelope already embeds provisional id → worker CAS fails until re-assign. Astronomically rare (12 hex UUID) but high impact. | Mint with `allAssignmentIDs()` (or pass set into mint); if preferred rejected, drop pending + resend or fail assign before commit. |
| F12 | **P2** | Config drift | Design L983; `AppConfig.swift`; `BoardCenter.defaultStaleAfter` | Design documents `boardStaleAfterSec`; runtime hardcodes 900s. Operators cannot tune without rebuild. PR3 m3. | Wire optional config key clamped e.g. 60…86400; pass into `refreshStale(staleAfter:)`. |
| F13 | **P2** | German UX consistency | `ActivityOverviewPanel.swift:250–268` vs `BoardError.germanMessage` | BOARD strip trailing labels: `working` / `idle` / `stale` / **`geschlossen`**. Bridge messages are German. Mixed language in one strip. | Use `arbeitet` / `idle` or `bereit` / `stale`/`hängend` / `geschlossen` consistently (or all English machine tokens with German tooltips). |
| F14 | **P2** | Disk / perf | `BoardCenter.swift:517–536`, `490–495` | Every mutation: `bumpRevision`→meta write, worker write, BOARD.md write. `persistWorker` **lists workers dir and decodes every JSON** to drop stale name files. Fine for ≤10 workers; noisy for thrashing assign loops. | Cache path by agentID; only scan on rename. Optionally coalesce BOARD.md with short debounce (careful: CLI may read mid-loop). |
| F15 | **P2** | Dual-mode MCP | `PaintADEMCP/main.swift:7–11`, `96–105` | MCP tool list is **compile-time board-only**. Enabling `heavyRunsEnabled` restores bridge heavy verbs but MCP still redirects heavy tool names and omits them from `tools/list` until code change. Docs acknowledge rebuild; easy to forget. | Runtime branch tools list on a small bridge “capabilities” probe, or document loud operator checklist next to the flag. |
| F16 | **P2** | sendTask double notify | `BoardOrchestration.swift:144`; `WindowManager.swift:1573` | Successful voice board assign fires `onActivityChanged` twice. Harmless extra rebuild. | Drop redundant call in `sendTask` after `assignBoardTask`. |
| F17 | **P3** | SelfTest dead code | `SelfTest.swift:3418–3423` | Local mutate of worker/assignment copy never written back (PR1 m6). Real stale pin uses `staleAfter: 0`. | Delete dead block. |
| F18 | **P3** | Docs meta drift | `lightweight-board-orchestration-design.md` L5 | Status still “Ready for implementation” after PR1–4 ship. | Update status to “Shipped (PR1–4); see post-ship scan”. |
| F19 | **P3** | German SelfTest partial | `SelfTest.swift:3238–3241` | Pins `contains` for three errors; not exact five design strings (`closed`, `unauthorized` omitted). PR3 m1. | Exact equality pins for design table. |
| F20 | **P3** | Archive folder name | `BoardCenter.swift:69` | Archive dir uses `sessionID.prefix(8)`; design example uses fuller id. Collision only if two sessions share prefix in same second stamp. | Use full session id in folder name. |
| F21 | **P3** | commandBar run hook | `AppDelegate.swift:187` area / PR3 m5 | `onOpenRunOverview` gated but no command-bar menu item when parked — dead UI hook. Defense in depth is fine. | Remove hook or add menu only when heavy enabled (already Settings path). |

---

## What's solid (do not re-litigate)

| Area | Evidence |
| --- | --- |
| **Deliver-then-commit** | `assignBoardTask` sends/queues then `commitAssignment`; undelivered/missing CLI throws before working (`BoardOrchestration.swift:127–143`; `BoardCenter.swift:187–189`) |
| **Board tags + 30s isolation** | `PendingInput.boardAssignmentId` / `boardLeadWake`; 30s timer only drops non-board entries (`AgentWindowController.swift:968–980`) |
| **90s fail-to-idle wire** | Callbacks set in `makeController` → `failDelivery` / lead-wake failed (`WindowManager.swift:575–582`; `BoardOrchestration.swift:213–221`) |
| **Superseding assign drops pending** | B2: `dropPendingBoardAssignment(old.id)` before mint (`BoardOrchestration.swift:118–122`) |
| **SafetyGate on board assign** | B1: `taskRequiresGate` + user confirm / agent refuse (`AppDelegate.swift:1090–1210`; `VoiceCoordinator.dispatchBridgedBoardAssign`) |
| **Spawn ceiling** | B4: agent board spawn respects `globalSpawnCeiling` (`AppDelegate.swift:1068–1079`) |
| **Lead wake written-only `leadWokenAt`** | `setLeadWakeState` sets time only on `.written` (`BoardCenter.swift:109–120`); verb re-arm B3 (`maybeDeliverBoardLeadWake`) |
| **No soft-elect on verbs** | `mayBoardLead` requires user or `isOrchestrator`; spawn/assign never call `setLead` except toggle |
| **CAS + lead cannot forge result** | `authorizeResult` + `commitResult` (`BoardCenter.swift:450–468`, `292–339`); SelfTest pins |
| **Honest collect null** | `workerDataDict` uses `NSNull()` for missing result (`BoardModel.swift:277–286`) |
| **Provider split** | `boardSpawnProviderIDs` includes qwen/grok; not widening heavy orchestrable (`BoardModel.swift:139–147`) |
| **Park tick / run mutators** | Timer branches; `run` refused; aliases agent/task (`AppDelegate.swift:158–162`, `520–521`, `625–626`, `1041–1048`) |
| **Archive on launch** | `WindowManager.init` → `archiveActiveIfAny` (`WindowManager.swift:219–221`) |
| **Restricted perms** | SelfTest 0700/0600; `BridgeFilePermissions` on meta/workers/BOARD.md |
| **Name/disk collision fixes** | Rename refuse + `workerFileName` agentID suffix; SelfTest pins |
| **Cancel path E2E** | CLI `--cancel` → drop pending → idle + `Abgebrochen.` |
| **MCP board contract** | Tools present; heavy omitted; spawn enum = board list; result requires `assignment_id` |
| **Bridge identity** | Token resolved server-side on main queue; board verbs share same ACL shell |
| **PR1–4 review blockers** | B1–B4 and PR1 M1/M2 verified present in source |

---

## Test run (this scan)

```text
cd PaintADE-mac && swift build
# success

.build/debug/PaintADE --selftest
# 604 passed, 0 failed
# Board block: providers, German errors (partial), envelope, CAS, failDelivery,
# cancel, stale, snapshot ACL, perms, markClosed, archive, rename, filenames

.build/debug/PaintADEMCP --selftest
# PASS  MCP paintade_spawn provider enum (includes qwen/grok)
# PASS  MCP paintade_result assignment_id contract
# PASS  MCP board tool contract
```

**Coverage gaps (tests pass ≠ path proven):** AppKit pending queue, 90s board timer, flush upgrade, close abandon, voice sendTask board branch, park message strings, lead wake after relaunch, audit emission, multi-entry timeout stretch.

---

## Suggested fix order (1–2 week mini-roadmap)

No redesign. Small sequential PRs:

### Week 1 — reliability & product honesty

1. **F1** Close/shutdown: abandon board pending + cancel timers in `stopRuntimeResources`.  
2. **F2** Deadline-based board timer (true ~90s fail-to-idle).  
3. **F4** `sendTask` board path: no silent fallthrough for board-capable targets.  
4. **F3** Relaunch: rebind `setLead` + lead wake when restored orchestrator exists (or force re-toggle policy — pick one and document).  
5. **F5** Minimal SelfTest pins: `heavyRunsEnabled` default; leadWokenAt queued vs written; if feasible, pure list filter for “30s keeps board tags” / expire helper.

### Week 2 — park polish & observability

6. **F7** Park heavy `cancel`/`retry`.  
7. **F6** Notify UI when `refreshStale` flips flags.  
8. **F8** Board audit events (no bodies).  
9. **F9** Lead-wake retry cap 3 + audit.  
10. **F13** German (or consistent) BOARD strip labels.  
11. Optional: **F11** mint against existing ids; **F12** `boardStaleAfterSec`; **F14** persistWorker scan only on rename; **F15** MCP dual-mode note or flag-driven tools.

### Explicitly out of scope here

- Deleting heavy RunCenter / G1–G8  
- Multi-board UI, terminal scraping  
- Soft-elect policy change  
- Full E2E AppKit automation harness (nice later)

---

## Residual risk matrix (design hard constraints)

| Hard constraint | Status after scan |
| --- | --- |
| No MCP gate on board spawn | **Hold** |
| Deliver-then-commit; pty \| pty-queued only | **Hold** |
| Board-tagged pending; 30s must not silent-drop board tags | **Hold** (code path) |
| 90s fail-to-idle | **Mostly hold** — multi-entry stretch F2 |
| `leadWokenAt` only after written | **Hold** |
| No soft-elect via verbs | **Hold** |
| SafetyGate parity | **Hold** (B1) |
| Collect never synthesizes | **Hold** |
| Park real tick / run mutators | **Hold** for listed verbs; cancel/retry gap F7 |
| BridgeFilePermissions | **Hold** |
| Archive on launch | **Hold** |

---

## Cross-references

| Doc | Role |
| --- | --- |
| `docs/lightweight-board-orchestration-design.md` | Hard constraints, algorithms |
| `docs/board-pr1-review.md` … `board-pr4-review.md` | Prior findings; several minors remain (F1/F2/F5/F7…) |
| `docs/runs.md` | Product default + verb ACL (accurate) |

---

*End of post-ship code scan. Analysis only — no code changes beyond this report.*
