# Board Post-Ship Ideas (PaintADE)

| Field | Value |
| --- | --- |
| **Status** | Ideas / strategy — not an implementation plan |
| **Date** | 2026-07-31 |
| **Audience** | Lennox (builder) + next product/engineering cuts after PR1–PR4 |
| **Shipped** | Lightweight Board Orchestration: spawn / assign / result / collect / board; PTY envelopes + 90s fail-to-idle; CAS results; `heavyRunsEnabled=false` parks RunCenter/G1–G8 |
| **Design SoT** | `docs/lightweight-board-orchestration-design.md` |
| **Code** | `PaintADE-mac/` (`BoardCenter`, `BoardOrchestration`, `BoardModel`, MCP board tools, Arbeitsübersicht BOARD strip) |

> **Historischer Strategie-Stand (2026-08-04):** Die Board-Ideen bleiben als
> Entscheidungs- und Entwicklungsgeschichte erhalten. Für den aktuellen
> Produktvertrag gilt der Peer-first-Pfad ohne Orchestrator; siehe
> [`docs/current-state.md`](./current-state.md). Empfehlungen zu
> `heavyRunsEnabled` / Mission Mode sind **nicht** reaktivierbar — der
> Heavy-Run-Stack ist entfernt. Die Listen unten sind keine Anweisung für
> neue Agents und dürfen nicht mit dem aktiven MCP-/Voice-Verhalten
> verwechselt werden.

---

## Framing

PR1–PR4 shipped the **right product bet**: a process-scoped file board that any window-capable provider can join, without claim gates or G-gate theology. The honest v1 contract is already good:

1. Lead can spawn+assign Qwen/Grok.
2. MCP workers report via tools; non-MCP via CLI / user override.
3. Collect never invents results.
4. Queued delivery fails to idle in 90s — no ghost `working`.

What is **not** yet productized is the *loop feeling*: lead always knows the verbs, workers always report, voice says the right German sentences, and the canvas shows “who is waiting on whom” without re-heaving RunCenter.

This doc is **opinionated alternatives and spikes**, not a bug hunt.

---

## 1. Vision alternatives

Three coherent directions for the next 1–3 months. Pick **one primary**; keep the others as escape hatches.

### A. Ultra-light board (double down)

**Thesis:** PaintADE is a **room with a board**, not a workflow engine. One session board, five verbs, PTY envelopes for everyone, MCP as a nicer CLI. Heavy runs stay parked indefinitely unless a paying “mission” mode reappears.

| Pros (PaintADE-specific) | Cons |
| --- | --- |
| Matches shipped SoT and selftest surface | Report friction for Qwen/Grok remains the #1 failure mode |
| Minimal mental model for German voice (“spawn Rocky, assign, collect”) | No provenance for “why did this fail three times?” |
| Qwen/Grok first-class without widening MCP delivery matrix | Lead that never flushes wake stays dumb |
| Differs cleanly from Cursor Agents / Claude subagents (desktop room vs nested chat) | Power users will ask for plan graphs anyway |

**When to choose:** Daily multi-card use is the product. Optimize the loop, not the graph.

### B. Hybrid board + parked runs (“casual vs mission”)

**Thesis:** Board is default desk work. Heavy runs re-enter only as **explicit mission mode** (`heavyRunsEnabled` or per-session flag): claim/ack/G-gates for long multi-hour provenance, board for 2–6 card bursts.

| Pros | Cons |
| --- | --- |
| Reuses paid engineering already in tree | Two mental models; briefing must not mix verbs |
| Escape hatch when board feels thin for research releases | Risk of soft-merging state machines (“board-ish runs”) |
| Clear sales/demo story: “desk vs mission” | Doubles UI/voice surface if not gated hard |

**When to choose:** You already feel the pain of “I need audit for this 3-hour research.” Until then, **do not** unpark.

### C. CNVS / MCP-first collaboration plane

**Thesis:** Treat the board as a **small MCP coordination plane** (tools + optional resources for `BOARD.md` / worker JSON). PTY envelopes stay for non-MCP and for human-visible “what just got typed.” MCP leads/workers never need to parse pasted German briefings if `tools/list` is complete and discovery is loud.

Industry signal: MCP is increasingly used as the **shared infrastructure agents reach into**, not agent-to-agent chat. Blackboard + MCP patterns (shared repo of hypotheses/results, agents write/read without pairwise messaging) map almost 1:1 onto PaintADE’s file board. Cross-vendor “rooms” (Claude + Codex + Cursor-class clients on one protocol) are the emerging camp vs pure workflow graphs.

| Pros | Cons |
| --- | --- |
| Claude/Codex/Gemini/OpenCode path becomes nearly frictionless | Qwen/Grok still need PTY or a local shim |
| Aligns with Claude managed multiagent / subagent tool-result return shape | Dual-write complexity if MCP *and* PTY both commit |
| `paintade board` as MCP resource = free observability for tool-using leads | Over-investing MCP can reintroduce “orchestrable only” classism |

**When to choose:** Lead is usually Claude/Codex and workers are mixed. Prefer dual-path **tools for those who have them, envelopes for the rest** — not “MCP only.”

### Recommended default

**A as product identity, with C’s MCP polish on the same board SoT, and B only as a hard-gated opt-in.** Do not design a fourth stack.

---

## 2. Product improvements (prioritized)

### P0 — Make the loop obvious in under 30 seconds

| Idea | Why | PaintADE hook |
| --- | --- | --- |
| **Lead wake reliability UX** | Badge-only orchestrator was the original pain; `leadWakeState` exists but user still cannot see “queued / written / failed” | Title-bar micro-state or one spoken line: „Lead-Briefing zugestellt.“ / „noch in Warteschlange.“ / „fehlgeschlagen — Krone nochmal.“ |
| **Arbeitsübersicht BOARD as primary orientation** | PR4 strip exists; still secondary to old task list | When `!heavyRunsEnabled`, BOARD is **first** section; stale workers pulse; tap row focuses card |
| **Collect nudge** | Contract is soft “collect before reassign”; leads ignore it | On assign while previous `lastResult` unread by lead (session flag), speak once: „Rocky hat gemeldet — erst collect.“ Optional soft server flag `unreadResult` without G-gates |

### P1 — Kill worker report friction (esp. non-MCP)

This is the **product-critical** hole. MCP workers call `paintade_result`. Qwen/Grok must type CLI. Reality: they free-text in the TUI; collect stays empty.

| Idea | Notes |
| --- | --- |
| **One-key user override from UI** | “Als Ergebnis markieren” on focused worker with open assignment → user-origin result from selected terminal snippet or short dialog. Already allowed via CLI; needs **German voice + button**. |
| **Result receipt strip on card** | After assign, card chrome shows `t_…` + three buttons Done/Blocked/Failed that paste the exact `paintade result …` line (or call bridge as user). Worker still *can* do it; human unblocks the loop in 2s. |
| **Envelope shrinking** | Long German envelopes train models to chat, not execute. Lead with the exact command line; put prose below. Experiment: English-only machine block + German human line. |
| **Post-assign “reminder ping”** | After N minutes working + no result, re-type **only** the result command lines (not full task). Not scraping — a second envelope. Cap 1. |

### P2 — German voice-first board verbs

Voice already assigns via `sendTask` → board path when session/lead exists. Missing: **orchestration language**, not only “sag Rocky …”.

| Utterance class | Intent |
| --- | --- |
| „Mach Chase zum Lead“ / „Chase führt“ | Toggle orchestrator + lead wake |
| „Spawn Qwen Rocky“ / „Öffne Rocky mit Qwen“ | `spawn` |
| „Gib Rocky die Aufgabe …“ | assign (exists) |
| „Was hat Rocky gemeldet?“ / „Collect Rocky“ | collect + speak `lastResult` |
| „Board-Status“ / „Wer arbeitet?“ | board snapshot → TTS summary of working/stale/idle |
| „Rocky ist fertig: …“ (user override) | result origin user |

Keep butler-light: ≤2 sentences. Prefer **status answers that name origin** (“Rocky meldet done — Worker” vs “du hast es markiert”).

### P3 — Discoverability of board verbs

| Surface | Idea |
| --- | --- |
| First lead wake | Already has verb list — also write a one-line **cheat sheet** file in session dir `boards/<id>/CHEAT.md` agents can `cat` |
| Command bar / Spotlight | Entries: “Board anzeigen”, “Lead setzen”, provider+spawn shortcuts |
| MCP `tools/list` descriptions | Lead with the loop sentence already in MCP; keep heavy tools **hidden** when parked (not just erroring) |
| Settings | One paragraph “Board-Orchestrierung” with 5 verbs; link to design doc optional |

### P4 — Stale / delivery honesty in UI

Board model has `stale`, `delivery.channel`, app-origin failed texts. Surface them:

- Arbeitsübersicht: `stale` vs `Eingabe wartet` vs `Zustellung fehlgeschlagen`
- Spoken status: distinguish “noch am arbeiten” vs “Aufgabe kam nicht an”

Without this, users blame the model when the PTY queue timed out.

---

## 3. Technical alternatives

### 3.1 Delivery: PTY vs MCP vs dual-write

| Mode | Behavior | Verdict |
| --- | --- | --- |
| **PTY-only (v1)** | Everyone gets envelope | Correct baseline; keeps providers equal |
| **MCP-prefer** | If worker MCP-capable, call tool/inbox instead of (or before) PTY | Faster for Claude/Codex; **risk** of re-splitting providers unless fallback is automatic |
| **Dual-write** | Commit once; deliver MCP *and* PTY | Highest chance worker notices; noisy terminals; need single assignmentId |
| **MCP assign tool only for lead** | Lead never needs wake paste if tools always present | Good for MCP leads; Qwen lead still needs wake |

**Opinion:** Next step is **MCP-prefer with PTY fallback for the same `assignmentId`**, not dual-write by default. Dual-write as optional debug flag. Keep **one commit** after first successful delivery channel.

Align with industry: Claude multiagent and OpenHands subagents return **structured tool results to the parent** — PaintADE’s `collect` is the desktop analogue of “tool result.” Prefer tool paths when the provider speaks MCP; keep PTY as the universal bus.

### 3.2 Result ingestion without scraping

Auto-scraping terminal → result was correctly **non-goal**. Alternatives that preserve honesty:

| Approach | How | Risk |
| --- | --- | --- |
| **A. Structured end marker** | Worker instructed to print `PAINTADE_RESULT_BEGIN … END` with assignmentId; app watches recorder for marker → offer **confirm** or auto-CAS if strict schema | Soft scraping; false positives if models invent markers without CLI |
| **B. Side-channel file drop** | `~/…/boards/<session>/inbox/<assignmentId>.json` written by worker script or `paintade result` already | CLI is already this; teach wrappers |
| **C. Provider plugins** | Per-CLI hooks (Claude hook / Codex notify) call bridge | High leverage for 1–2 providers; maintenance |
| **D. User-labeled paste** | Selection → result (UI) | Honest, German-native, ships fast |
| **E. Watch `BOARD.md` is wrong** | Generated after mutation only | Do not reverse |

**Opinion:** Ship **D** this week; spike **A** with **confirm-before-CAS** (never silent invent). Skip full scraping. **C** only if Claude+Codex dominate your real sessions.

### 3.3 Multi-board / project-scoped boards later

v1: one active board per process; archive on launch.

| Evolution | Shape |
| --- | --- |
| **Project-scoped board** | `boards/<projectId-or-path-hash>/` live while project open; archive on project switch |
| **Named boards** | User “neues Board: Research-X”; still one active |
| **Nested boards** | No — that is RunCenter with a new hat |

**Gate:** Only after single-board loop is boringly reliable. Project binding should reuse workspace path already in WindowManager, not invent multi-tenant isolation.

### 3.4 Observability without re-heaving G-gates

Steal the **audit spine**, refuse the **gate machine**:

| Keep light | Do not bring back |
| --- | --- |
| Append-only `board.*` audit events (already directionally present) | G1–G8 completion |
| Session `revision` + optional `events.jsonl` (assign/result/timeout) | Claim/pull receipts |
| UI: delivery channel, origin, stale age | Stall nudge pumps every 5s with run plan |
| Optional “Board-Trace” panel: last 20 events, content-capped | Full run plan editor |

Factory-style **validator role** (orchestrator / workers / validators with contracts) is interesting **product-later**: a third card that only reviews `lastResult` text. Implement as **briefing convention + optional second assign**, not a new gate engine.

---

## 4. Competitive / industry learnings (steal lightly)

| Source | What they do well | Steal for PaintADE (lightly) |
| --- | --- | --- |
| **Claude Code subagents / Agent tool** | Isolated context; parent gets **final message as tool result**; specialization over one mega-agent | `collect` ≡ tool result. Keep worker context in **their** card. Do not paste full worker transcripts into lead. |
| **Claude managed multiagent** | Parallelization, specialization, escalation; coordinator config separate | Board already is specialization by provider card. Add **escalation** as assign to stronger provider with prior `lastResult` in envelope. |
| **Cursor 3 Agents panel** | Parallel agents visible in one pane; local/cloud/worktree scope | Arbeitsübersicht + canvas **is** your Agents panel — lean into it. Don’t rebuild IDE chat tabs. Worktree isolation is a **later** project-desktop story, not board v2. |
| **CrewAI** | Role-Task-Crew mental model; Flows wrap autonomy in deterministic edges | Roles = display names + optional sticky “role line” in worker JSON (researcher/reviewer). Avoid full flow DAGs. |
| **AutoGen** | Conversation as coordination | Anti-pattern for PaintADE: agent chat-spam. Prefer board writes over free multi-agent dialogue. |
| **OpenHands** | Delegation as a **tool**; honest note that single generalists often win | Don’t force multi-agent. Voice path “nur Chase” must stay first-class. Multi-agent is optional fan-out. |
| **Blackboard + MCP essays** | Shared store; no pairwise messaging | You already did this with files. Double down: board is the product, not agent bus chat. |
| **“Rooms vs workflows”** | Rooms = flexible messy work; workflows = known pipelines | PaintADE = **room with a thin board protocol**. Heavy runs = workflow mode later. |
| **Factory three-role missions** | Validators + contracts | Optional review worker; contracts = assignmentId + non-empty result + origin ≠ lead forge |

**Differentiation to protect:** native macOS multi-window desktop + German voice + **provider-agnostic PTY board**. Cursor/Claude win nested coding agents; PaintADE wins **several real CLIs on one glass desk**.

---

## 5. Recommended next experiments (1–3 days each)

Ranked by **leverage for a German-speaking builder living in multi-card sessions**.

| Rank | Spike | Days | Success signal |
| --- | --- | --- | --- |
| **1** | **User-origin result from UI + voice** (“Rocky ist fertig: …”) | 1–2 | Non-MCP worker loop completable without typing CLI; collect shows origin user |
| **2** | **Lead wake visibility + one-shot re-wake affordance** | 1 | You always know whether Chase got the five verbs; failed → crown retry works |
| **3** | **MCP-prefer assign** (same assignmentId, PTY fallback) | 2–3 | Claude worker receives assign without relying on paste; Qwen still envelopes |
| **4** | **Board-first Arbeitsübersicht + stale/delivery labels** | 1–2 | Glance tells working vs delivery-fail vs unread result |
| **5** | **Voice board status / collect intents** (German) | 1–2 | „Board-Status“ and „Was hat Rocky?“ speak real SoT |
| **6** | **Result command re-ping once** after long working | 1 | Reduces empty collects without scraping |
| **7** | **Structured marker + confirm-before-CAS** (optional) | 2–3 | Measure false-positive rate offline on recorded PTY logs before enabling |
| **8** | **Project-scoped board binding** | 2 | Only if (1–5) green; board archives with project switch |

Spike rules: no RunCenter unpark; no multi-board UI; no G-gates; keep CAS and fail-to-idle sacred.

---

## 6. Anti-goals (do not build next)

Protect complexity budget. Explicitly **not** next:

1. **Unparking heavy runs by default** or dual-writing board + TaskActivity “for compatibility.”
2. **Kanban / dependency graphs / nested boards** — project management cosplay.
3. **Automatic terminal scraping → silent `done`** — will poison trust; collect must stay honest.
4. **Soft-elect lead** via first board verb — title-bar (or explicit voice elect) stays the gate.
5. **Agent-to-agent free chat bus** (AutoGen-style) as core coordination — board writes only.
6. **Widening `orchestrableProviderIDs`** to “fix” heavy MCP path for Qwen/Grok — keep board list separate.
7. **Per-provider delivery matrices** with special OpenCode/Gemini hacks beyond readiness flush — v1 equality was intentional.
8. **Multi-tenant / cross-user isolation** — still single-user trust model.
9. **Restoring archived board auth across token re-mint** without a deliberate rebind UX.
10. **Validator gate engines, mission planners, swarm schedulers** — role briefings yes; frameworks no.
11. **Rebuilding Cursor Composer / cloud background agents** inside PaintADE — stay local desktop.
12. **Deleting RunCenter** — park is fine; deletion is a later spring-cleaning decision.

---

## 7. Opinionated north star (one paragraph)

PaintADE should feel like **a German-speaking control room for real CLI agents**: crown a lead, spawn mixed providers onto one file board, assign with delivery receipts, collect only what was really written, and talk to the board by voice. Stay a **room with a board**, not a graph framework. Steal Claude’s “result returns to parent,” Cursor’s “all agents visible,” and MCP blackboard patterns — implement them as **thin desktop seams** on the board you already shipped.

---

## Appendix: map of shipped surfaces (for idea anchoring)

| Concern | Where it lives today |
| --- | --- |
| SoT workers / CAS / stale | `BoardCenter` + `boards/<session>/` |
| Spawn/assign/collect orchestration | `BoardOrchestration` / `WindowManager` |
| PTY tags + 90s fail | `AgentWindowController` pending board tags |
| Lead wake copy | `BoardModel` / `BoardFormatting` lead wake prompt |
| MCP tools | `PaintADEMCP` `paintade_{spawn,assign,result,collect,board}` |
| Overview strip | `ActivityOverviewPanel` BOARD section |
| Voice → assign | `sendTask` board path when parked + session/lead |
| Park switch | `AppConfig.heavyRunsEnabled` |

When proposing features, attach them to a row above or justify a new row carefully.
