# Board Orchestration PR3 Review

> **Historischer Review (2026-07-31).** Board-Pfad und damalige Selftest-Zahlen.
> Aktueller Peer-Vertrag und Tests:
> [`docs/current-state.md`](./current-state.md), [`docs/testing.md`](./testing.md).

| Field | Value |
| --- | --- |
| **Reviewer** | Grok Build (code review) |
| **Date** | 2026-07-31 |
| **Scope** | PR3 — hardening: conflict messages, `assign --cancel`, stale timer, hide Run overview, legacy next-task messaging, SelfTest German pins, docs |
| **Design** | `docs/lightweight-board-orchestration-design.md` § PR3 Done-when (~L1198) |
| **Sources** | `AppDelegate.swift`, `SettingsPanel.swift`, `BoardModel.swift`, `BoardCenter.swift`, `BoardOrchestration.swift`, `Tools/paintade`, `PaintADEMCP/main.swift`, `SelfTest.swift`, `docs/runs.md`, `docs/architecture.md`, `README.md` |
| **Build / SelfTest** | `swift build` OK; `PaintADE --selftest` **604 passed, 0 failed**; `PaintADEMCP --selftest` **PASS** |

---

## Verdict: **APPROVE**

All PR3 Done-when criteria are met. Cancel clears working; stale is refreshed on the 5s parked timer; Run-Übersicht is hidden and gated when dormant. Docs and German conflict pins are in place. No blocking issues.

---

## PR3 Done-when checklist

| Criterion | Status | Evidence |
| --- | --- | --- |
| Polish conflict messages | **Met** | `BoardError.germanMessage` matches design table (§ Conflict messages German): `conflictIdle`, `conflictAssignment`, `closed`, `unauthorized`, `notFound` (+ extras `invalidArgs`, `undelivered`, `gatePending`, `noSession`) |
| `assign --cancel` | **Met** | CLI `paintade assign <name> --cancel` → bridge `cancel=1`; `AppDelegate` assign branch; `WindowManager.cancelBoardAssignment` drops pending then `BoardCenter.cancelAssignment`; origin user→`user`, lead→`app` |
| Cancel clears working | **Met** | `cancelAssignment`: `state=.idle`, `assignment=nil`, `lastResult` failed text `"Abgebrochen."`; SelfTest pin `cancelAssignment idles with user origin` |
| `refreshStale` on 5s timer when heavy tick skipped | **Met** | `AppDelegate` `runTickTimer`: `heavyRunsEnabled` → `runCenter.tick()`, else `boardCenter.refreshStale()` |
| Stale appears on board after threshold | **Met** | `BoardCenter.refreshStale` sets `assignment.stale=true` when age ≥ `defaultStaleAfter` (15m); SelfTest `refreshStale marks assignment stale` with `staleAfter: 0`; BOARD.md / worker JSON regenerate on change |
| Hide Run overview when dormant | **Met** | `SettingsPanel` only adds „Run-Übersicht“ when `heavyRunsEnabledProvider() == true` (rebuilt on every `show()`); `AppDelegate` gates `commandBar` / `settingsPanel` `onOpenRunOverview`; activity refresh skips `runOverviewPanel` when parked |
| Legacy `next-task` messaging | **Met** | Parked refuse with German redirects: `next-task`, `ack`, `report`, `block`, `run *` (and aliases agent/task → board) |
| SelfTest conflict German strings | **Met** | Pin `German board errors match design copy` (notFound / conflictIdle / conflictAssignment contains checks) |
| Docs: board product default | **Met** | `docs/runs.md` § Product default; `README.md` board product path + cancel; `docs/architecture.md` board vs heavy park note |

### Design Done-when (one-liner)

| Phrase | Status |
| --- | --- |
| Cancel clears working | **Met** |
| Stale appears on board after threshold | **Met** |
| No run panel when dormant | **Met** |

---

## Checklist items (explicit review ask)

| # | Item | Status | Notes |
| --- | --- | --- | --- |
| 1 | AppDelegate: cancel response; run tick → refreshStale; park refuses next-task/ack/report/block/run | **Met** | Cancel success message `"Board-Aufgabe abgebrochen — Worker ist idle."` + data state idle. Tick branch L157–163. Park refuses L724–731, 817–825, 850–858, 896–904, 1035–1044 |
| 2 | SettingsPanel: Run-Übersicht hidden when `heavyRunsEnabled` false | **Met** | L541–551; provider wired from AppDelegate |
| 3 | AppDelegate gates `onOpenRunOverview` | **Met** | Both commandBar and settingsPanel closures return early when parked |
| 4 | docs/runs.md board default; README + architecture board notes | **Met** | Product default section + verb ACL; README multi-agent board bullets; architecture system shape |
| 5 | `BoardError.germanMessage` SelfTest pins | **Met** | See above; not full exact-string equality for all five design rows |

---

## Blocking issues

**None.**

---

## Non-blocking / minor

| ID | Issue | Severity | Notes |
| --- | --- | --- | --- |
| m1 | German SelfTest pins are partial (`contains`) and omit `closed` / `unauthorized` exact fixtures | Minor | Design lists five pinned strings; current pin covers three partial phrases. Expand to exact equality for all five if hardening tests. |
| m2 | Heavy `cancel` / `retry` still not refused when parked | Minor | Carry-over from PR2 m6. Park checklist names next-task/ack/report/run; task-id cancel/retry still hit heavy `TaskActivity` rows. Low risk while board path does not create heavy rows. |
| m3 | `boardStaleAfterSec` config key from design not wired | Minor | Design config JSON shows the key; runtime uses `BoardCenter.defaultStaleAfter` (900s) only. Acceptable for v1; wire if operators need tune without rebuild. |
| m4 | No SelfTest for parked refuse message strings (`next-task` / `run` German copy) | Minor | Behavioral wiring is clear in AppDelegate; pure unit pins would prevent regressions if messages drift. |
| m5 | `commandBar.onOpenRunOverview` remains a dead UI hook | Cosmetic | No command-bar menu item shows Run-Übersicht; only Settings rebuild path. Gate on the callback is correct defense in depth. |
| m6 | MCP optional `paintade_cancel_assignment` present | FYI / good | Design marks cancel tool as optional sugar; implemented and routes to `assign --cancel`. |

---

## What's verified green

### Build & tests

```text
cd PaintADE-mac && swift build          # success
.build/debug/PaintADE --selftest        # 604 passed, 0 failed
.build/debug/PaintADEMCP --selftest     # PASS (spawn enum, result contract, board tools)
```

Board SelfTest block includes: providers, German errors, envelope, CAS, cancel idle, refreshStale, archive, perms, markClosed.

### Cancel path (end-to-end)

| Layer | Behavior |
| --- | --- |
| CLI | `Tools/paintade` assign `--cancel` → `cancel=1` |
| Bridge | `AppDelegate` assign + cancel flag before text required |
| WM | `cancelBoardAssignment`: ACL, resolve, `dropPendingBoardAssignment`, origin map |
| Board | `cancelAssignment`: idle + lastResult failed `"Abgebrochen."` |
| MCP | `paintade_cancel_assignment` → same CLI |

### Park surface (PR3-relevant)

| Surface | When `heavyRunsEnabled == false` |
| --- | --- |
| Tick | `refreshStale()` only |
| next-task / ack / report / block / run | German unavailable |
| agent / task | Alias → board spawn / assign |
| Settings „Run-Übersicht“ | Not built |
| Open run panel | Guard no-op |
| Panel refresh | Skipped |

### Docs

- `/Users/lennox/Documents/PaintADE/docs/runs.md` — Product default: Board Orchestration
- `/Users/lennox/Documents/PaintADE/README.md` — board verbs including `--cancel`
- `/Users/lennox/Documents/PaintADE/docs/architecture.md` — board default + heavy parked

---

## Recommendation

**Ship PR3 as-is.** Product Done-when is complete; remaining items are optional test/docs hardening (m1–m4) and can follow in PR4 or a small cleanup if desired. No parent fixes required for approval.
