# Board Orchestration PR4 Review

> **Historischer Review (2026-07-31).** Board-Pfad und damalige Selftest-Zahlen.
> Aktueller Peer-Vertrag und Tests:
> [`docs/current-state.md`](./current-state.md), [`docs/testing.md`](./testing.md).

| Field | Value |
| --- | --- |
| **Reviewer** | Grok Build (code review) |
| **Date** | 2026-07-31 |
| **Scope** | PR4 — Optional UI strip + voice board write |
| **Design** | `docs/lightweight-board-orchestration-design.md` § PR4 Done-when (~L1207–1215) |
| **Sources** | `ActivityOverviewPanel.swift`, `WindowManager.sendTask`, `AppDelegate` boardSnapshotProvider wiring, `VoiceCoordinator` voice → `sendTask` path, `BoardOrchestration.assignBoardTask` |
| **Build / SelfTest** | `swift build` OK; `PaintADE --selftest` **604 passed, 0 failed**; `PaintADEMCP --selftest` **PASS** |

---

## VERDICT: **APPROVE** (post-minor polish)

Parent landed non-blocking polish after APPROVE:
- **m1** — `onActivityChanged` after assign/cancel/timeout/result/auto-register
- **m2** — voice `sendTask` board path requires **lead elected** only (not bare session)

PR4 product Done-when is met: Arbeitsübersicht shows a BOARD strip with worker state, and voice/typed `sendTask` writes board assignments (visible via `paintade board` / collect) when heavy runs are parked and a lead or active board session exists. Safety stays user authority; no soft-elect on this path. No blocking issues. Minor polish items below are non-blocking.

---

## PR4 Done-when checklist

| Criterion | Status | Evidence |
| --- | --- | --- |
| Arbeitsübersicht BOARD section | **Met** | `ActivityOverviewPanel.rebuild`: when `boardSnapshotProvider` returns workers, section label `BOARD` (+ optional ` · lead <name>`), up to 8 worker rows |
| Overview shows worker state | **Met** | `makeBoardWorkerRow`: trailing `idle` / `working` / `stale` / `geschlossen` (closed); assignment text or lastResult detail |
| voice `sendTask` → board assign when lead elected | **Met** (slightly broader) | `WindowManager.sendTask`: if `!heavyRunsEnabled` and board-capable provider and (`leadElected` **or** `hasActiveSession`) → `assignBoardTask(..., authority: .user)` |
| Voice assign visible on `paintade board` | **Met** | Board path uses same `commitAssignment` SoT as CLI/MCP assign; collect/board see working + assignment |
| Files: ActivityOverviewPanel, WindowManager.sendTask, voice wiring | **Met** | Panel + AppDelegate provider wiring; voice stays `sendWithGate` → `send` → `sendTask` (no parallel voice-only board API) |

### Design Done-when (one-liner)

| Phrase | Status |
| --- | --- |
| Overview shows worker state | **Met** |
| voice assign visible on `paintade board` | **Met** |

---

## Explicit verification items

| # | Item | Status | Notes |
| --- | --- | --- | --- |
| 1 | `ActivityOverviewPanel` has `boardSnapshotProvider` + BOARD section with worker state (idle/working/stale/closed) | **Met** | `boardSnapshotProvider: (() -> BoardSnapshot?)?` (L24); BOARD section L129–140; states in `makeBoardWorkerRow` L250–288 (`closed` → geschlossen, `isStale` → stale, else working/idle) |
| 2 | AppDelegate wires `boardSnapshotProvider` from `boardCenter.snapshot` | **Met** | L309–313: nil when no active session; else `try? boardCenter.snapshot(for: .user)` |
| 3 | `WindowManager.sendTask` when `!heavyRunsEnabled` and lead/session: `assignBoardTask` for board-capable providers | **Met** | L1557–1576; `BoardProviders.isBoardCapable`; lead = `meta.leadAgentID` or any `isOrchestrator` record; also gates on `hasActiveSession` |
| 4 | Safety: still user authority; does not soft-elect lead | **Met** | Always `authority: .user`. No `setLead` / `toggleOrchestrator` from sendTask. `maybeDeliverBoardLeadWake` is separate (lead already elected). Soft-elect remains locked off for board verbs; heavy `startRun` auto-lead is out of board product path when parked |
| 5 | Build + selftest green | **Met** | 604/0 PaintADE; MCP board contract PASS |

---

## Voice wiring detail

```
IntentParser/Router .sendTask
  → VoiceCoordinator.sendWithGate (SafetyGate / confirmMode)
    → send (optional TaskRewriter for voice)
      → WindowManager.sendTask
         → [board path] assignBoardTask envelope + commit
         → else MCP deliverTask / PTY fallback
```

- Confirmed voice path and bridged heavy `dispatchBridgedTask` both end in `sendTask` after gate (or YOLO).
- Bridge CLI board assign still uses `dispatchBridgedBoardAssign` / direct `assignBoardTask` (PR2 B1) — unchanged and correct.
- Voice does **not** invent board results; only assigns.

---

## Safety notes

| Concern | Assessment |
| --- | --- |
| Soft-elect lead | **Not present.** sendTask never elects. Design open Q #5 still holds. |
| User authority | **Held.** Board write uses `.user` (session capability model), not agent-as-lead forging. |
| SafetyGate on voice | **Held for voice/typed.** Gate runs *before* `sendTask`. Board CLI assign keeps its own gate (PR2 B1). |
| Ghost working | Unchanged PR2 contract (tagged pending + 90s fail-to-idle); voice uses same `assignBoardTask`. |

---

## Non-blocking findings

| ID | Severity | Finding |
| --- | --- | --- |
| m1 | Minor | **Live BOARD strip refresh.** `assignBoardTask` / board bridge handlers do not call `onActivityChanged`. Arbeitsübersicht refreshes on card/run activity and on open (`show` → `rebuild`), but a visible panel may lag until the next unrelated activity event (or re-open). `refreshStale` every 5s also does not refresh the UI. Optional: fire `onActivityChanged` after successful board mutations. |
| m2 | Minor | **Condition slightly broader than design wording.** Design PR4 text: “when lead elected”; voice table preferred “if orchestrator elected.” Implementation also board-writes when `hasActiveSession` without a lead (user ACL already allows CLI assign without lead). Done-when still satisfied; not a soft-elect. |
| m3 | Minor | **No SelfTest pin for PR4.** No unit pin that “sendTask under parked + session commits board working” or that board snapshot shapes match the strip. Pre-existing board model tests cover SoT; UI/wiring is code-reviewed only. |
| m4 | Nit | **Restored orchestrator name vs board lead.** After relaunch, `orchestratorName` can re-badge a card as orchestrator while board session is new/archived and `meta.leadAgentID` is unset until toggle. sendTask still board-assigns as user; BOARD header may omit `· lead …` until re-toggle. Pre-existing park/session archive interaction, not introduced solely by strip UI. |
| m5 | Nit | **Silent fallthrough on assign error.** On `assignBoardTask` throw, sendTask falls through to MCP/PTY. Reasonable recovery; could double-surface intent as raw PTY text after a partial failure (rare). |

No blockers; no parent fix required for approval.

---

## Out of scope (confirmed not PR4)

- Multi-board UI, terminal scraping, deleting heavy run code
- Soft-elect policy change
- New MCP tools (shipped PR2)

---

## Summary

| Area | Result |
| --- | --- |
| BOARD UI strip | Present with idle/working/stale/closed |
| AppDelegate wiring | `snapshot(for: .user)` when session active |
| Voice → board assign | Via `sendTask` + `assignBoardTask` under park |
| Soft-elect / user ACL | Safe |
| Build / tests | Green |

**Ship PR4 as-is.** Optional m1 (activity refresh on board mutate) is the only UX polish worth considering soon if the overview is left open during voice assigns.
