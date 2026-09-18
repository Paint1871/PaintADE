# PaintADE Readiness Assessment — Multi-Agent Orchestration

> **Historische Momentaufnahme (2026-07-31).** Dieses Readiness-Dokument
> bewertet einen früheren Board-/Orchestrierungsstand inkl. damaliger
> Selftest-Zahlen und `heavyRunsEnabled`. Für den aktuellen Peer-first- und
> Realtime-Voice-Vertrag, Capabilities und Tests zuerst
> [`docs/current-state.md`](./current-state.md) und
> [`docs/testing.md`](./testing.md) lesen. Scores und MCP-„board-only“-Aussagen
> unten sind **nicht** die heutige Produktwahrheit.

| Field | Value |
| --- | --- |
| **Date** | 2026-07-31 |
| **Assessor stance** | Skeptical senior engineer (not marketing) |
| **Scope** | MCP stability, lead↔workers board loop, voice, honesty, ops |
| **Method** | Source + design docs (`lightweight-board-orchestration-design.md`, post-ship scan/ideas, PR1–4 reviews); selftest run |
| **Build / tests** | `PaintADE --selftest` **606 passed, 0 failed** · `PaintADEMCP --selftest` **PASS** |
| **Action** | Analysis only — no product code changes |

---

## Executive summary

PaintADE’s **board path is a real product surface**, not a mock: deliver-then-commit assign, board-tagged 90s fail-to-idle, CAS `result`, honest `collect` (`NSNull` when empty), lead cannot forge worker results, MCP facade is board-only and delegates to the capability-scoped `paintade` client, and post-ship hardening (close abandon, deadline-based 90s timer, no silent sendTask fallthrough, relaunch lead rebind, F11 mint-against-existing-ids) has landed in tree. **SelfTest is strong on pure model/ACL; it does not prove AppKit PTY flush reliability under load.** The #1 product failure mode remains **non-MCP workers (Qwen/Grok) free-texting instead of `paintade result`**, so leads see empty collect and may invent work product unless the human overrides. Suitable for a **careful, supervised demo** (Claude/Codex lead + 2–3 workers, human as safety net). **Not ready for unsupervised multi-agent sessions** until report friction, lead wake under busy TUIs, and concurrent-loop stress at ≥6–8 workers are proven live.

---

## Scores (1–10)

| Dimension | Score | One-line rationale |
| --- | --- | --- |
| **MCP concept stability** | **7.0** | Clean board-only facade + selftest pins; dual-mode with `heavyRunsEnabled` still compile-time; provider inject tiers remain uneven |
| **Multi-agent board loop** | **6.5** | Core contract correct after hardening; report path + scale unproven |
| **Voice** | **6.0** | Fusion + board intents exist; cloud STT/TTS + German STT drift; no first-class “spawn worker” orchestration dialect |
| **Honesty / no-hallucination collect** | **8.5** | Strongest area: CAS, ACL, null collect, lead-forge refuse, SelfTest pins |
| **Ops reliability** | **6.5** | F1/F2/F3/F4 landed; AppKit not CI-covered; disk thrash + spawn ceiling edges remain |
| **Overall (supervised demo)** | **6.5** | Ship a scripted room demo |
| **Overall (unsupervised trust)** | **4.0** | Do not leave the lead alone overnight |

---

## 1. MCP concept stability

### What is solid

| Claim | Evidence |
| --- | --- |
| MCP is a **facade only** — no second authority | `PaintADEMCP/main.swift`: every `tools/call` → `invoke` → bundled `paintade` CLI with `--json`; requires non-empty `PAINTADE_AGENT_TOKEN` (exit 77 outside a card) |
| Product tool list is **board-only** | Tools: `paintade_list_agents`, `spawn`, `assign`, `cancel_assignment`, `result`, `collect`, `board`. Heavy names redirect with a loud error (`paintade_next_task`, `spawn_worker`, …) |
| Selftest pins contract | `runSelfTest()`: required board tools present, heavy tools absent, spawn enum = `{claude,codex,gemini,opencode,qwen,grok}`, result requires `status` + `assignment_id` + `text` |
| Token model is tiered correctly | `OrchestratorSupport.PaintADETooling.terminalEnvironment`: provider cards get per-card `PAINTADE_AGENT_TOKEN` / `PAINTADE_TOKEN` (agent secret, **not** user secret); user capability lives only in `session.json` (0600); plain shells get no identity env |
| Orphaned MCP context fails closed | `PAINTADE_SESSION_PID` + `PAINTADE_SESSION_START` liveness; SelfTest “orphaned agent MCP context fails before it can publish a bridge request” |
| Provider MCP inject is honest about tiers | `ProviderDelivery` / `MCPIntegration`: Claude session `--mcp-config`, Codex `-c mcp_servers…`, Gemini workspace lease, OpenCode **user config probe only** (no write) |
| Heavy path parked when `heavyRunsEnabled=false` | `AppConfig.heavyRunsEnabled` default **false**; `AppDelegate` run tick → `boardCenter.refreshStale`; heavy verbs refuse with German redirect to board |

### Failure modes (still real)

| Mode | Behavior today | Residual risk |
| --- | --- | --- |
| **MCP binary missing** | `helperURL()` nil → Claude/Codex inject falls back to bare CLI; `canReceiveMCPTaskDelivery` false on heavy path | Board spawn **does not** require MCP (`spawnBoardAgent` never passes initial task through MCP gate). Lead without tools can still use CLI if `paintade` is on PATH |
| **Orphaned children after app quit** | Tokens invalidated next launch (board archived, new registry); liveness should block stale MCP | Same-user process that still holds an old agent token until quit is the documented trust boundary |
| **Tool list board-only while heavy flag true** | MCP still omits heavy tools until code change (`F15` dual-mode) | Operator who flips `heavyRunsEnabled` without rebuilding MCP gets a confusing hybrid |
| **OpenCode/Gemini MCP “live” ≠ proven** | Preflight is inject-ready / lease-present, not “worker called tools” | Board path largely bypasses this (PTY envelopes), so MCP workers are a **convenience**, not a correctness gate |

### Score justification (7.0)

The conceptual model is mature and intentionally simple: **board SoT in files, MCP as nicer CLI, never a second write path for results**. Stability is limited by (a) compile-time tool list vs runtime park flag, (b) provider-specific MCP attach fragility, (c) no runtime capability probe for “what tools can this card actually call.”

---

## 2. Lead orchestrates many workers

### Loop contract (code)

```
Lead elect (crown / voice setLead)
  → setLead + deliverBoardLeadWake (PTY five-verb contract)
  → paintade_spawn / spawnBoardAgent (no MCP preflight)
  → paintade_assign / assignBoardTask (deliver-then-commit)
  → Worker: paintade_result (CAS assignment_id)  OR user override
  → Lead: paintade_collect (read lastResult only)
```

Key files: `BoardOrchestration.swift`, `BoardCenter.swift`, `BoardModel.swift`, `AppDelegate.handleBoardRequest`, `AgentWindowController` pending/timeout.

### PTY envelope reliability

| Mechanism | Status | File |
| --- | --- | --- |
| Deliver-then-commit | **Hold** — undelivered / missing CLI throws before `working` | `assignBoardTask` |
| Board tags on pending | **Hold** — `boardAssignmentId` / `boardLeadWake` | `sendBoardInput` |
| 30s permit timer does not silent-drop board tags | **Hold** | `schedulePendingInputTimeout` filters board tags |
| 90s fail-to-idle | **Hold after F2** — deadline = `enqueuedAt+90`, reschedule only remainder | `scheduleBoardPendingTimeout` |
| Close/abandon | **Hold after F1** — `stopRuntimeResources` → `abandonPendingInputs` → failDelivery | `AgentWindowController` |
| Superseding assign drops prior pending | **Hold** (B2) | `dropPendingBoardAssignment` before mint |
| Flush upgrades `pty-queued` → `pty` | **Hold** | `handleBoardDeliveryFlushed` / `markDeliveryFlushed` |
| Assignment id mint vs envelope | **Hold after F11** — mint with `allAssignmentIDsPublic()`; preferred mismatch fails assign | `assignBoardTask` |

**Unproven in CI:** multi-card busy TUI (OpenCode/Claude splash), concurrent assigns to 8 workers, lead-wake + assign multi-entry under real load. SelfTest does not drive AppKit.

### Non-MCP workers (Qwen / Grok)

| Path | Friction |
| --- | --- |
| Assign | Works: PTY envelope with exact `paintade result …` lines first |
| Report | **High friction** — model must type CLI; free-text is invisible to collect (`REPORT (exact — freitext is invisible to collect)`) |
| Mitigation shipped | Compact envelope; 8-min result reminder (cap 1); voice user override `„Rocky ist fertig: …“` → `commitUserBoardResult` |
| Gap | No card chrome buttons “Done/Blocked/Failed”; reminder itself is **not** board-tagged (`boardAssignmentId: nil`) so 30s permit may drop a queued reminder |

This is the **#1 session-killer** for mixed-provider rooms (see `board-post-ship-ideas.md` P1).

### Lead wake reliability (relaunch)

| Event | Behavior |
| --- | --- |
| Crown on | `setLead` + `deliverBoardLeadWake` |
| Relaunch with persisted `orchestratorName` | **F3 fixed**: `rebindBoardLeadAfterRestore()` → `setLead` + wake |
| Wake attempts | Cap 3/session (`leadWakeAttempts`); German speech on cap/fail |
| `leadWokenAt` | Only on `.written` (not queue) — SelfTest pin |

Residual: if lead TUI never becomes input-safe, wake stays `queued`→`failed` after 90s; user must re-toggle crown. Qwen/Grok **as lead** still depend on reading/executing pasted German+CLI briefing — weaker than Claude with MCP tools list.

### Concurrent assigns / races / CAS

| Concern | Assessment |
| --- | --- |
| Bridge serialization | Request files handled on **main queue** (`BridgeServer.handleRequestFile`) — no multi-threaded BoardCenter mutation |
| CAS on result | `commitResult` requires `working` + exact `assignmentId`; wrong id → `conflictAssignment` |
| Lead cannot forge | `authorizeResult`: orchestrator → unauthorized; sibling → unauthorized; own worker / user only |
| Rapid re-assign | Prior assignment pending dropped; new id committed — correct but can confuse a slow worker still typing old id |
| True distributed CAS | N/A — single process SoT; file writes are best-effort atomic restricted |

### Scale: 3 vs 8 vs 12 workers

| Workers | Expected behavior | What breaks |
| --- | --- | --- |
| **3** | Comfortable demo | Report friction still possible on Qwen; lead collect discipline |
| **8** | Usable if lead is MCP-capable and workers report | Disk: every mutation rescans workers dir + regenerates BOARD.md (`persistWorker`); UI overview rebuild thrash; lead context overflow (model invents) |
| **12** | Hard ceiling for **agent-initiated** board spawn (`globalSpawnCeiling = 12`, counts `depth > 0`) | User can still open more via UI; canvas noise; 12× 90s timers; unread results; stale flags at 15 min default (`boardStaleAfterSec`) without human attention |

Ceiling enforces spawn pressure, not “healthy loop.” At 12 concurrent `working` rows, honesty of collect is fine; **lead cognitive failure** is not.

---

## 3. Voice setup quality

### Stack

| Stage | Implementation |
| --- | --- |
| STT | Groq Whisper + `SFSpeechRecognizer` fallback (`SpeechController`) |
| Route | Keyword `IntentParser` first → LLM `IntentRouter` (Fusion lanes) |
| Act | `VoiceCoordinator` + `SafetyGate` only |
| TTS | Qwen TTS → Piper → system (`SpeechFeedback` / `QwenTTS`) |

Docs: `PaintADE-mac/VOICE-SETUP.md`, `docs/architecture.md` Fusion section.

### Board-related intents (`IntentParser.parseBoardIntent`)

| Intent | Examples | Handler |
| --- | --- | --- |
| `boardStatus` | „Board status“, „wer arbeitet“ | `speakBoardStatus` |
| `boardCollect` | „collect Rocky“, „was hat Rocky gemeldet“ | `speakBoardCollect` (honest null) |
| `boardUserResult` | „Rocky ist fertig: …“ | `commitUserBoardResult` |
| `setLead` | „mach Chase zum Lead“ | `toggleOrchestrator` (re-arm wake) |

**Missing / weak for orchestration-by-voice:** no dedicated “spawn Qwen named Rocky and assign …” compound verb; relies on `open` + `sendTask` path. When lead elected + board-capable target, `sendTask` → board assign (**F4**: no silent PTY fallthrough).

### SafetyGate + board assign

- CLI/bridge assign: `taskRequiresGate` → agent lead **refused** for dangerous tasks; user gets confirm via `dispatchBridgedBoardAssign` (`AppDelegate` B1).
- Voice `sendTask`: gate quotes text; confirm → `sendTask` → board assign if lead elected.
- Residual: confirmMode `yolo` / `never` removes the human brake — fine for power users, dangerous for unsupervised multi-agent.

### German UX reliability

| Strength | Weakness |
| --- | --- |
| German error strings on `BoardError` | BOARD UI strip may still mix EN state tokens (historical F13) |
| Voice feedback German | STT mishears names (Qwen→Quinn mitigated by phonetics/prompt) |
| Lead wake / timeout speech | Cloud keys required for good STT+TTS; without keys, system fallbacks degrade demo feel |
| Collect honesty spoken | Orchestration commands longer than “focus Chase” often miss parser → LLM router (latency, hallucination risk on status if misrouted — status tools claimed non-invented) |

### Score justification (6.0)

Voice is **good for command desk** (focus, open, send, lead, collect, user result). It is **not** a reliable multi-agent mission control yet: spawn/loop language incomplete, STT noise, cloud dependency, and SafetyGate single pending slot can block concurrent gated assigns.

---

## 4. Honesty / no-hallucination collect

### Why this scores high (8.5)

| Guarantee | Evidence |
| --- | --- |
| Collect returns only stored row | `BoardCenter.collect` → worker; JSON via `workerDataDict` |
| Missing result is **null**, not empty success | `lastResult: NSNull()` when absent (`BoardModel.swift`) |
| Lead cannot write worker origin | `authorizeResult` throws for orchestrator |
| CAS | Wrong `assignmentId` → conflict; SelfTest pins |
| Fail/cancel labeled origins | `origin: app|user|worker` in result |
| Voice collect never invents | `speakBoardCollect`: “kein Ergebnis auf dem Board” / “arbeitet noch” |
| MCP instructions | `initialize.instructions`: “Never invent collect results” |

### Residual honesty risk (product, not API)

The **API is honest**. The **lead model** can still narrate fake worker output after empty collect. Mitigation is briefing discipline + human watching Arbeitsübersicht — not enforced programmatically. No “require non-null collect before reassign” hard server gate (soft briefing only).

---

## 5. Ops reliability

### Landed hardening (relative to post-ship scan)

| ID | Topic | Code status (2026-07-31 tree) |
| --- | --- | --- |
| F1 | Close abandon pending | **Fixed** — `abandonPendingInputs` in `stopRuntimeResources` |
| F2 | Deadline 90s | **Fixed** — earliest `enqueuedAt+90` |
| F3 | Relaunch lead rebind | **Fixed** — `rebindBoardLeadAfterRestore` |
| F4 | sendTask fallthrough | **Fixed** — board error spoken, return false |
| F6 | refreshStale UI notify | **Fixed** — AppDelegate notifies when stale flips |
| F7 | Park cancel/retry | **Fixed** — heavy cancel/retry refuse + German redirect |
| F8 | Board audit | **Partially fixed** — `auditBoard` on assign/cancel/result/timeout/wake |
| F9 | Lead wake cap 3 | **Fixed** |
| F11 | Mint against existing ids | **Fixed** + preferred mismatch fails assign |
| F12 | boardStaleAfterSec | **Fixed** — config wired into refreshStale |

### Still weak

- **No AppKit E2E in CI** for pending/timeout/flush (scan F5 residual).
- **Reminder not board-tagged** — can be 30s-dropped.
- **Disk thrash** on high mutation rate (full worker dir decode each persist).
- **Dual-mode MCP** still rebuild-dependent if heavy unparked.
- **Same-user trust model** — documented, not multi-tenant isolation.

### Score justification (6.5)

Ops posture improved substantially post-ship. Remaining risk is **live multi-agent reliability**, not missing core fail-to-idle design.

---

## Top 5 risks that will bite in a real session this week

1. **Empty collect after “successful” work (Qwen/Grok / any worker that chat-answers)**  
   Worker prints a beautiful summary; board stays `working` or idle-with-null; lead invents or re-assigns blindly.  
   *Mitigation today:* user voice override; assign `--cancel`; watch BOARD strip.

2. **Lead ignores collect and chains assigns**  
   Soft contract only. Concurrent superseding assign drops old pending; worker CAS fails on old id.  
   *Mitigation:* human enforces “collect before reassign”; cancel stuck rows.

3. **Busy TUI → envelope queued → 90s fail-to-idle mid-demo**  
   Looks like “assign worked” (`pty-queued`) then assignment fails with app origin. Demo narrative collapses.  
   *Mitigation:* wait for ready prompt; prefer Claude/Codex leads with MCP; avoid flood-spawn.

4. **Dangerous-task SafetyGate blocks agent lead**  
   Lead agent spawn/assign of gated text refused unless YOLO / user confirms. Multi-agent research that touches shell/network triggers this.  
   *Mitigation:* user-driven assign for gated work; set confirmMode deliberately.

5. **Scale + cognitive failure at ≥6–8 workers**  
   Ceiling 12 is spawn math, not loop health. Disk/UI noise + model context loss → invented results despite honest collect API.  
   *Mitigation:* demo at 2–3 workers; never unsupervised swarm.

**Honorable mention:** missing/incorrect Groq/DashScope keys → brittle German voice; OpenCode MCP config not pointing at bundled helper → lead without tools (CLI still works if PATH has `paintade`).

---

## What works well enough today for a careful demo

Script a **supervised room** (20–40 minutes):

1. Open Claude or Codex as lead → crown **Orchestrator** → hear/see lead wake (`leadWakeState` written).
2. `paintade spawn qwen Rocky` (or UI open) + `paintade spawn codex Chase`.
3. Lead `assign` short, **safe** tasks (no SafetyGate trip).
4. For MCP workers: expect `paintade_result` tools; for Qwen: **be ready** to say „Rocky ist fertig: &lt;summary&gt;“ or paste CLI.
5. Lead `collect Rocky` / voice „was hat Rocky gemeldet“ — show null honesty if empty.
6. Follow-up assign only after real result.
7. Keep Arbeitsübersicht visible; do not hide failures.

Do **not** demo: 12-agent swarm, unattended overnight research, heavy G1–G8 path (parked), YOLO + shell-destructive tasks.

---

## Hard prerequisites before “trust it unsupervised”

| # | Prerequisite | Why |
| --- | --- | --- |
| 1 | **Worker report reliability ≥90%** for chosen provider mix (MCP tools or one-key UI result) without human paste | Empty collect is fatal unsupervised |
| 2 | **Live multi-hour soak** at 4–6 workers: assign/collect/reassign with zero ghost `working` and zero invented lead claims under observation | SelfTest ≠ AppKit |
| 3 | **Hard or soft gate: no re-assign while lastResult null and still working** (or mandatory collect ack) | Stops lead loops on silence |
| 4 | **Operator runbook**: confirmMode, keys, which providers are MCP vs CLI-report, cancel path, crown re-arm | Voice/STT alone insufficient |
| 5 | **Audit + overview always on** for board events (bodies still redacted) | Post-incident forensics |
| 6 | Explicit decision: **never unpark heavy** in same session as board without dual-mode MCP rebuild checklist | Hybrid confusion |

Until 1–3 are true, treat unsupervised use as **reckless**.

---

## Evidence index (primary paths)

| Area | Paths |
| --- | --- |
| MCP facade | `PaintADE-mac/Sources/PaintADEMCP/main.swift` |
| MCP inject / leases | `MCPIntegration.swift`, `ProviderDelivery.swift` |
| Tokens / PATH | `OrchestratorSupport.swift`, `BridgeServer.swift` (`session.json`, `BridgeFilePermissions`) |
| Board SoT | `BoardCenter.swift`, `BoardModel.swift` |
| Assign/wake/collect voice | `BoardOrchestration.swift`, `WindowManager.sendTask`, `toggleOrchestrator` |
| Bridge verbs | `AppDelegate.handleBoardRequest` |
| PTY pending/timeout | `AgentWindowController.swift` |
| Voice | `VoiceCoordinator.swift`, `IntentParser.swift`, `SpeechController.swift`, `SafetyGate.swift` |
| Design / prior scans | `docs/lightweight-board-orchestration-design.md`, `docs/board-post-ship-code-scan.md`, `docs/board-post-ship-ideas.md`, `docs/runs.md` |

---

## Verdict

| Use case | Ready? |
| --- | --- |
| Careful multi-agent **demo** (2–3 workers, human in loop) | **Yes**, with script |
| Daily **supervised** desk orchestration | **Conditional** — MCP lead + user override for non-MCP |
| Unsupervised multi-agent overnight | **No** |
| Marketing claim “agents fully orchestrate each other” | **No** — oversells report path |

**Overall readiness for “real multi-agent orchestration” this week: 6.5/10 supervised, 4/10 unsupervised.** The board architecture is the right bet and the honesty layer is real; the remaining gap is **closing the worker→board write loop under model non-compliance and proving PTY delivery at modest scale**, not inventing another orchestration framework.

---

*End of readiness assessment. Analysis only.*
