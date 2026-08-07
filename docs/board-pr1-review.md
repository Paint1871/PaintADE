# Board Orchestration PR1 Review

> **Historischer Review (2026-07-31).** Board-Pfad und damalige Selftest-Zahlen.
> Aktueller Peer-Vertrag und Tests:
> [`docs/current-state.md`](./current-state.md), [`docs/testing.md`](./testing.md).

| Field | Value |
| --- | --- |
| **Reviewer** | Grok Build (code review) |
| **Date** | 2026-07-31 |
| **Scope** | PR1 only — pure `BoardModel` + `BoardCenter` (no bridge wire) |
| **Design** | `docs/lightweight-board-orchestration-design.md` § PR1 |
| **Sources** | `BoardModel.swift`, `BoardCenter.swift`, `PaintADEPaths.swift`, `SelfTest.swift` (Board PR1 block) |
| **Reported SelfTest** | 602 passed, 0 failed |

---

## PR1 Done-when checklist

Design PR1 **Done when**: *SelfTest pins: worker-only result; CAS conflict; deliver metadata required on commitAssignment; `failDelivery` → idle+app origin; archive flag; restricted perms.*

| Criterion | Status | Evidence |
| --- | --- | --- |
| Worker-only result (+ lead/sibling refuse) | **Met** | `BoardCenter.authorizeResult`; SelfTest pins worker / lead / sibling / user |
| CAS conflict on wrong `assignmentId` | **Met** | `commitResult` → `.conflictAssignment`; SelfTest + idle → `.conflictIdle` |
| Deliver metadata required on `commitAssignment` | **Met** | Requires `delivery.ok` and channel `pty` \| `pty-queued`; else `.undelivered` |
| `failDelivery` → idle + `origin=app` | **Met** | Fixed German `deliveryFailText`; SelfTest pins text + origin |
| Archive helpers / flag | **Met (impl)** | `archiveActiveIfAny` sets `meta.archived=true`, optional rename, clears memory |
| Restricted perms 0700/0600 | **Met** | `BridgeFilePermissions` for dirs + atomic file writes; SelfTest pins session dir / meta / BOARD.md |
| No bridge wire | **Met** | No AppDelegate / WindowManager / CLI / MCP changes in PR1 surface |

**Files description extras** (stale, cancel, snapshot ACL, BOARD.md, CAS, ghost-free commit): implemented and largely covered by SelfTest.

---

## What looks solid

### Model (`BoardModel.swift`)

- Enums match design: `BoardError` (plus useful `.noSession`), result status/origin, worker state, lead-wake state.
- German conflict copy matches design table for the core codes (`notFound`, `unauthorized`, `conflictIdle`, `conflictAssignment`, `closed`).
- `boardSpawnProviderIDs` is **separate** from heavy `ProviderDelivery.orchestrableProviderIDs` and includes qwen/grok; `terminal` excluded.
- Assignment envelope and `BoardLeadWake` prompt match design copy (exact `paintade result … <assignmentId>` commands; free-text invisible warning).
- `mintAssignmentID` = `t_` + 12 hex with uniqueness against current + `lastResult` ids.
- `BoardFormatting.workerDataDict` matches collect/board JSON shape (`stale`, null assignment/result, delivery meta).
- `PaintADEPaths.boardsDirectory` = `root/boards` as specified.

### Center (`BoardCenter.swift`)

- In-memory SoT keyed by `agentID`; case-insensitive `nameIndex` for CLI-style resolution.
- **Deliver-then-commit invariant** for pure model: bad/undelivered delivery never writes `working`.
- Reassign retains prior `lastResult` until a new result commits (design contract).
- Cancel: origin restricted to `user` \| `app`; text `Abgebrochen.`; state idle.
- `failDelivery` / `markClosed` use `origin=app` with non-empty German text.
- Snapshot ACL: user + orchestrator → all workers; non-lead agent → own row only; `.none` → unauthorized.
- Stale: `refreshStale` flips `assignment.stale` without inventing results.
- BOARD.md regenerated after successful mutations only (throws exit before persist).
- Disk: `ensureRestrictedDirectory` + `atomicWriteRestricted` for meta, workers, BOARD.md.
- Lead wake: `leadWokenAt` set only on `.written`; cleared on `.none` / `.failed`; left alone on `.queued`.
- `setLead` re-arms wake state (supports re-elect / retry story for PR2).

### SelfTest (PR1 block)

Covers provider list separation, German errors (partial), envelope, session register, commit/undelivered, auth matrix, CAS, empty text, result idle transition, failDelivery, cancel, reassign keeps lastResult, stale, snapshot ACL, collect-by-name, perms, markClosed, archive clears active session.

---

## Issues

### Major (required before APPROVE)

#### M1. `registerWorker` rename path skips name-collision check → `nameIndex` theft

**Where:** `BoardCenter.registerWorker` (update branch when `workersByAgentID[agentID] != nil`)

**Bug:** New registration checks:

```swift
if let existing = nameIndex[name.lowercased()], existing != agentID {
    throw BoardError.invalidArgs
}
```

The **update/rename** branch always does `nameIndex[name.lowercased()] = agentID` with **no** collision guard. If worker A renames (or re-registers) to worker B’s display name:

1. `nameIndex[bName]` now points at A.
2. B remains in `workersByAgentID` but is no longer resolvable by name.
3. `collect` / future assign-by-name target the wrong agent.

**Concrete fix** (`BoardCenter.registerWorker`, update branch, before mutating `w.name`):

```swift
if oldName.lowercased() != name.lowercased(),
   let existing = nameIndex[name.lowercased()],
   existing != agentID {
    throw BoardError.invalidArgs
}
```

**SelfTest pin (recommended):** register Rocky + Chase; re-`registerWorker` Rocky as `"Chase"` → expect `.invalidArgs`; Chase still resolves to Chase’s agentID.

---

#### M2. On-disk worker filename is only sanitized display name → silent JSON overwrite

**Where:** `BoardFormatting.sanitizedFileName` + `BoardCenter.persistWorker`

**Bug:** Design uses sanitized display name for human browsing. Implementation maps non-alphanumerics to `_`. Canvas `uniqueName` produces `"Rocky 2"` (space + digit), which sanitizes to `Rocky_2` — the **same file** as a worker literally named `Rocky_2`. Persist for one worker overwrites the other’s JSON. Cleanup only deletes files with the **same** `agentID`, so the victim’s file is not restored.

In-memory SoT stays correct for the process, but disk (and any future `loadFromDiskIfPresent`) is wrong; BOARD.md lists both while only one file remains.

**Concrete fix** (preferred — stable, collision-free, still human-browsable):

In `BoardFormatting` / `persistWorker`:

```swift
static func workerFileName(name: String, agentID: String) -> String {
    let base = sanitizedFileName(name)
    let id = agentID
        .replacingOccurrences(of: "-", with: "")
        .lowercased()
    // Short stable suffix; full agentID also fine if you prefer zero ambiguity.
    return "\(base)_\(id.prefix(8)).json"
}
```

Use that in `persistWorker` for the target file name (keep existing “remove other files for this agentID” cleanup).

**SelfTest pin:** two workers `"Rocky 2"` and `"Rocky_2"` (different agentIDs) → two distinct files under `workers/`; both decode to the correct `agentID`.

---

### Minor (not blocking PR1 Done-when; fix soon or in PR2)

| ID | Issue | Notes |
| --- | --- | --- |
| m1 | `loadFromDiskIfPresent()` missing from `BoardCenter` | Listed in design complete API; PR1 Done-when only needs archive helpers, and `archiveActiveIfAny` already reads meta from disk. Add before any restore path; v1 still archives only. |
| m2 | No public **delivery-flush upgrade** helper | Design flush path sets `assignment.delivery.channel` from `pty-queued` → `pty`. Not in BoardCenter API sketch; PR2 will need e.g. `markDeliveryFlushed(assignmentId:)` or equivalent. Not PR1 scope. |
| m3 | SelfTest does not assert **revision** increments | Files row mentions revision; Done-when does not require it. Easy pin: capture `revision` before/after `commitAssignment`. |
| m4 | SelfTest archive only checks `!hasActiveSession` | Does not open archived meta on disk for `archived == true`. Implementation sets the flag; strengthen test optionally. |
| m5 | SelfTest `setLead` check only asserts `sessionID != nil` | Does not assert `leadName` / `leadAgentID` on snapshot/meta. |
| m6 | Dead / no-op block in SelfTest (~L3418–3423) | Mutates a local `BoardWorker` copy without writing back; real stale coverage is `staleAfter: 0`. Delete dead code. |
| m7 | Worker JSON mode not explicitly asserted | `atomicWriteRestricted` implies 0600; optional pin for `workers/*.json`. |
| m8 | `collect` has no ACL parameter | Matches design API; **bridge (PR2)** must refuse worker collect of sibling rows (snapshot already filters). |
| m9 | `commitResult` does not re-check authority | Intentional split (`authorizeResult` then `commitResult`). PR2 must always call both for the result verb. |
| m10 | Superseded-id late `result` while still `working` not explicitly tested | Code path returns `.conflictAssignment`; worth one SelfTest line for CAS completeness. |
| m11 | Archive rename uses `sessionID.prefix(8)` | Design example uses full id; low collision risk; optional use full session id in folder name. |

---

## Out of scope (correctly deferred to PR2+)

- Bridge/CLI/MCP verbs, `spawnBoardAgent`, `assignBoardTask`, pending tags, 90s board timeout callbacks
- SafetyGate, spawn ceiling, heavy park (`heavyRunsEnabled`), lead wake **delivery**
- `markDeliveryFlushed` wire from `flushNextPendingInputIfSafe`
- Voice / UI

No bridge wire found in PR1 artifacts — good.

---

## Required fixes (summary)

1. **`BoardCenter.registerWorker`** — on rename/update, refuse name already owned by another `agentID` (throw `.invalidArgs`); add SelfTest.
2. **`BoardCenter.persistWorker` / `BoardFormatting`** — disambiguate worker filenames with stable `agentID` (or equivalent) so `"X 2"` and `"X_2"` cannot share one JSON file; add SelfTest.

After those two land (and SelfTest still green): PR1 meets design Done-when with production-safe name/disk invariants.

---

## Verdict: NEEDS_FIX

**Required fixes:**

1. `BoardCenter.registerWorker` — name collision check on update/rename path (file+function above).
2. `BoardCenter.persistWorker` + `BoardFormatting` worker filename — include stable agentID disambiguation (file+function above).

Not APPROVE until M1 and M2 are fixed.
