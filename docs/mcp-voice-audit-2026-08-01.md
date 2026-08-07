# PaintADE Audit — MCP Stability & Voice Pipeline

> **Historische Momentaufnahme vom 2026-08-01.** Findings und Testzahlen
> bleiben unverändert als Audit-Spur (inkl. damals offener Punkte zu
> `heavyRunsEnabled` / dual-mode MCP). Viele P1-Hardening-Themen (SafetyGate
> nach Rewrite, Inbox/Wake, Capabilities) sind seither gelandet — siehe
> [`docs/current-state.md`](./current-state.md) und
> [`docs/agent-workplan-deep-dive-2026-08-06.md`](./agent-workplan-deep-dive-2026-08-06.md).
> Für den aktuellen Vertrag siehe
> [`docs/current-state.md`](./current-state.md); insbesondere ist der Peer-Bus
> heute rollenneutral und Grok Realtime bereits implementiert.

| Field | Value |
| --- | --- |
| **Date** | 2026-08-01 |
| **Scope** | MCP stability, voice pipeline, board touchpoints |
| **Method** | Architecture + handoff + post-ship scan, source read, dual selftest |
| **Build / tests (at audit)** | `PaintADE --selftest` **609 passed** · `PaintADEMCP --selftest` **PASS** |
| **Follow-up landed same day** | P0: board-aligned `MCPTaskWakeup`, intent model defaults past llama sunset, MCP `invoke` 30s timeout |

Gauntlet / racing-game artifacts in the tree are out of scope.

---

## Executive summary

PaintADE’s **authority model is mature**: MCP is a stdio facade over the capability-scoped `paintade` client; results and board SoT stay in the app; SafetyGate sits in front of mutative voice/typed paths; collect stays honest (`null` / CAS / lead cannot forge).

Residual risk was concentrated in **contract drift** (workers taught parked heavy tools), **ops hang** (MCP `waitUntilExit` unbounded), and **voice cloud defaults** (Groq llama models sunset **2026-08-16**). Those three were fixed in the same-day follow-up; remaining gaps are provider attach unevenness, rewrite-after-gate consent drift, missing router circuit breaker, and lack of AppKit E2E in CI.

| Dimension | Score | One-line |
| --- | ---: | --- |
| MCP concept / authority | **8.0** | Facade + token tiers; no second write path |
| MCP runtime stability | **6.5** → improved after P0 | Was 5.5 (wakeup mismatch + hang); timeout + board prompt landed |
| Voice architecture | **7.5** | Fusion, parser-first, gate, echo/barge-in |
| Voice runtime | **6.0** → improved after P0 | Was 5.5; model defaults fixed; breaker/rewrite still open |
| Honesty / safety | **8.5** | Collect null, CAS, normalize-or-reject |
| CI proof | **6.5** | Strong pure model; weak live PTY/MCP soak |
| Supervised demo | **6.5–7.0** | Claude/Codex lead + 2–3 workers |
| Unsupervised multi-agent | **4.0** | Do not leave overnight |

---

## 1. MCP stability

### Solid (do not re-litigate)

| Claim | Evidence |
| --- | --- |
| MCP is not a second authority | `PaintADEMCP/main.swift` → `paintade … --json` → bridge → app |
| Card-only | Empty `PAINTADE_AGENT_TOKEN` → exit 77 |
| Board tool surface | `spawn/assign/result/collect/board`; heavy names loud-redirect |
| Contract selftest | Spawn enum includes qwen/grok; `assignment_id` required on result |
| Token tiers | Per-card agent secret vs user `session.json` (0600); identity server-side |
| Claude / Codex inject | Session-local flags; no global config mutation |
| Gemini lease | Workspace `.agents` + recovery record + PID liveness |
| Board assign skips MCP gate | PTY envelope deliver-then-commit works without inject |

### Findings

| ID | Sev | Status | Issue |
| --- | --- | --- | --- |
| **M1** | P0 | **Fixed 2026-08-01** | `MCPTaskWakeup` taught `paintade_next_task` / `paintade_report_task` while MCP lists only board tools. Now board `paintade_result` / collect; SelfTest pins anti-heavy. |
| **M2** | P1 | **Fixed 2026-08-01** | `invoke` used unbounded `waitUntilExit`. Now 30s deadline, terminate, exit 124 + error text. |
| **M3** | P1 | Open | Provider attach uneven: Claude/Codex good; Qwen lease no crash recovery; OpenCode user-config only; Grok no inject |
| **M4** | P1 | Open | Dual-mode: `heavyRunsEnabled` runtime vs compile-time MCP tool list |
| **M5** | P2 | Open | Line-based JSON-RPC (no Content-Length); one process per tool call |
| **M6** | P2 | Open | inject-ready ≠ worker MCP live (honest in tags; UI copy can overclaim) |

### Product loop (board)

```
Lead elect → lead wake (BoardFormatting.leadWakePrompt)
  → spawn / assign (PTY envelope + CAS assignment_id)
  → worker: paintade_result | user voice override
  → lead: paintade_collect (never invents)
```

#1 session killer remains **non-MCP workers (Qwen/Grok) free-texting** instead of `paintade result` — collect stays empty; human override or CLI is required.

---

## 2. Voice pipeline

### Stack

| Stage | Implementation |
| --- | --- |
| Capture | Hold-Control pre-roll + menu dictation (`SpeechController`) |
| STT | Groq Whisper → on-device `SFSpeechRecognizer` |
| Route | `IntentParser` → Fusion `IntentRouter` (Groq) |
| Act | `VoiceCoordinator` + `SafetyGate` only |
| TTS | Qwen → Piper → system (`SpeechFeedback`) |

### Solid

- Parser-first offline fast path  
- Normalize-or-reject names (hallucinated targets never hit PTY)  
- Unclear confirm **clears** pending (fail-closed)  
- Barge-in + `routeGeneration` / transcript generation drop stales  
- Board intents: lead, collect, status, user result  
- F4: voice board assign errors spoken — no silent PTY fallthrough  

### Findings

| ID | Sev | Status | Issue |
| --- | --- | --- | --- |
| **V1** | P0 | **Fixed 2026-08-01** | Defaults were `llama-3.3-70b-versatile` (sunset 2026-08-16). Now `openai/gpt-oss-120b` / fallback `openai/gpt-oss-20b`. **Existing config.json still overrides** — update local file if it pins llama. |
| **V2** | P1 | Open | SafetyGate classifies original; `TaskRewriter` runs after “yes” → consent drift |
| **V3** | P1 | Open | Design’s circuit breaker + LRU cache not implemented |
| **V4** | P1 | Open | Single pending confirmation slot (correct race safety, multi-agent friction) |
| **V5** | P2 | Open | Hold-to-talk only while app frontmost |
| **V6** | P2 | Open | No first-class voice “spawn + assign” compound |
| **V7** | P2 | Open | Cloud key / STT quality dependency |

---

## 3. Post-ship board hardening (already landed before this audit)

F1 close abandon, F2 deadline 90s, F3 relaunch lead rebind, F4 sendTask fallthrough, F6–F9/F11/F12 largely fixed — see `docs/board-post-ship-code-scan.md` and `docs/readiness-assessment.md`.

---

## 4. Demo green path

1. Claude or Codex lead + crown (lead wake written).  
2. One MCP worker + optional Qwen with voice user-result safety net.  
3. Short **safe** assigns (avoid SafetyGate).  
4. Collect and show null honesty if empty.  
5. Keep Arbeitsübersicht open.  
6. Groq key set; no stale llama in `config.json`.

Do **not** demo: 12-agent swarm, unsupervised overnight, heavy G-gates unparked without MCP rebuild.

---

## 5. Next engineering cuts (after P0)

1. Router circuit breaker (N fails → parser-only cooldown).  
2. Rewrite consent (rewrite-before-gate or re-gate on material change).  
3. Qwen lease recovery parity with Gemini.  
4. OpenCode setup UX when helper missing.  
5. Live soak 4–6 workers (not SelfTest).  
6. Optional card chrome Done/Blocked for non-MCP workers.

---

## 6. Evidence index

| Area | Paths |
| --- | --- |
| MCP facade | `PaintADE-mac/Sources/PaintADEMCP/main.swift` |
| Inject / leases | `MCPIntegration.swift`, `ProviderDelivery.swift` |
| Wakeups | `AgentWindowController.swift` (`MCPTaskWakeup`, `MCPRunWakeup`) |
| Board envelopes | `BoardModel.swift` (`BoardFormatting`) |
| Voice | `VoiceCoordinator`, `SpeechController`, `IntentRouter`, `SafetyGate`, `SpeechFeedback` |
| Config | `AppConfig.swift`, `VOICE-SETUP.md` |
| Prior readiness | `docs/readiness-assessment.md` |
