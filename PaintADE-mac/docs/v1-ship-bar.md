# PaintADE v1 — Ship Bar, Happy Path & Polish Plan

| Field | Value |
| --- | --- |
| **Status** | Release-planning baseline; current implementation SoT: [`docs/current-state.md`](./current-state.md) |
| **Date** | 2026-08-01 |
| **Audience** | Owner (Lennox) + anyone implementing polish |
| **Pricing target** | **Lifetime 25–50 USD** (anchor test: **39 $**, launch promo: **29 $**) |
| **Business model** | One-time license · **BYOK** (user brings CLIs + API keys) · no PaintADE subscription |
| **Related** | `docs/current-state.md`, `docs/first-session.md`, `docs/gate-a-run-log.md`, `docs/mcp-voice-audit-2026-08-01.md`, `docs/readiness-assessment.md`, `README.md` |
| **Gate A** | Automated battery green (selftest **70**, XCTest **67**, MCP, CI); current live 10× script is the direct-peer script in §4 and still owner (`docs/gate-a-run-log.md`) |

This doc is the **cut line**. Features that don’t serve the Happy Path wait. Architecture that doesn’t serve the Happy Path doesn’t expand.

> **Current-state override (2026-08-06):** Older sections in this release plan
> use “Lead”, “Board” and “Orchestrator” because they were written before the
> peer-first collaboration path shipped. The supported default is now direct
> peer messaging, pull inbox, scoped memory and Grok Realtime tools; no agent
> role is required. The explicit Board path remains optional compatibility;
> the former Claim-/Heavy-Run stack is removed and is not reactivatable.
> Hardening from the 2026-08-06 deep-dive (CAS inbox, spawn rollback, SafetyGate
> post-rewrite, bridge lock, capabilities, retention, XCTest/CI) is landed —
> see [`docs/current-state.md`](./current-state.md) and
> [`docs/agent-workplan-deep-dive-2026-08-06.md`](./agent-workplan-deep-dive-2026-08-06.md).

> **Gate-A wording:** The current ship script is peer-first (`peer_spawn` →
> `peer_send` → agent `peer_inbox` → reply/history). The older Lead/Worker/
> Collect checklist in `docs/gate-a-run-log.md` is retained as a historical
> run record and is not the current product path.

---

## 1. One-sentence product

> **PaintADE is a native Mac desktop for your existing agent CLIs** — named windows, direct peer collaboration, optional English voice — **lifetime license, bring your own keys, no extra subscription from us.**

Not: hosted models, multi-tenant cloud, “CNVS but cheaper with everything”, or another monthly AI plan.

### Why this price works

| Model | Problem | Our answer |
| --- | --- | --- |
| ~200 $ lifetime (CNVS-class) | High regret barrier before first good session | **25–50 $** — “try in my workflow” possible |
| Monthly SaaS | Subscription fatigue (Netflix + Spotify + tools…) | **No PaintADE sub** |
| Bundled model usage | You become a COGS company | **BYOK** — Claude/Codex/Groq/… stay the user’s bills |

**Support boundary (required for cheap lifetime):** Mac-only, English-only,
peer product path with optional explicit Board compatibility, best-effort
updates within the major line, no custom provider consulting at 29 $. Docs +
selftest + clear “supported Happy Path” instead.

---

## 2. Where we are (honest)

| Layer | Reality |
| --- | --- |
| **Look & shell** | Looks like a product (glass desktop, bar, windows, board strip). |
| **Core contracts** | Bridge, tokens, SafetyGate, board CAS/collect honesty — solid in code + selftest. |
| **Feel in real use** | Still studio-grade: loop can go quiet (empty collect), providers behave differently, voice sometimes magic / sometimes weird. |

**Ship posture today:** careful **supervised** use / internal demo.  
**Not yet:** unsupervised multi-agent, public “set and forget”, paid strangers without a scripted path.

---

## 3. Ship bar — definition of done

Three gates. Do not skip stages.

### Gate A — Internal “boring happy path” (owner only)

You can run the **Happy Path script (§4) ten times in a row** on a clean morning setup with:

- zero unexplained empty collects after a worker actually finished,  
- zero ghost `working` after close/timeout,  
- voice *or* typed bar for the same five commands,  
  - English errors when something is missing (CLI, key, peer or OAuth session).

**Exit:** short screen recording + checklist log. No public users yet.

### Gate B — Closed test (5–10 people)

Same Happy Path works for **someone who is not you**, with:

- one-page setup (CLIs + optional Groq key),  
- supported provider list in the app or README,  
- known sharp edges labeled (e.g. “Qwen reports via CLI / voice override”),  
- crash-free 30–40 min session under normal use.

**Exit:** feedback form + bug list triaged against this doc only (no feature tourism).

### Gate C — Paid v1 ship (lifetime)

Gate B stable for ≥2 weeks of small fixes, plus:

- payment + license delivery path chosen (even if manual at first),  
- “what you buy” copy matches Happy Path (no overclaim on 12-agent swarms),  
- known limitations page,  
- uninstall / data location documented.

**Unsupervised overnight multi-agent is not Gate C.** That is a later trust bar (see readiness assessment).

---

## 4. Happy Path v1 (the supported default story)

**Duration:** 15–25 minutes.  
**Language:** English UI/voice.
**Collaboration:** direct **peer** path by default; `paintade_send`, pull
`paintade_inbox`, `paintade_get_message` and scoped memory. The legacy Board
path is only for explicit compatibility tests.

### Supported cast

| Role | Provider | Why |
| --- | --- | --- |
| **Peer A** | Any installed provider CLI | Opens as a named PaintADE card |
| **Peer B** | Any second installed provider CLI | Receives a normal text task via the peer bus |
| **Voice peer** | Grok Realtime (optional) | Lists, spawns, sends, closes and shows the non-consuming peer inbox honestly |

Out of Happy Path for v1 polish priority: 6+ worker swarms, page-content
handoffs and the removed heavy-run path.

### Script (must be boring)

```text
1. Open PaintADE.app (signed bundle if using voice).
2. Open Peer A and Peer B from the in-app dock; no crown or Orchestrator briefing.
3. Send Peer B a short, SAFE task through the command bar or `paintade_send`
   (no rm/sudo/git push — avoid SafetyGate noise in demos).
4. Peer B reads `paintade_inbox`, works, and replies with `paintade_send`.
5. The user or Grok Realtime asks for new peer messages or agent status; only
   verifiable states are shown.
6. Read history with `paintade_get_message`; do not use broad inbox polling.
7. Send a follow-up or close a peer with confirmation.
```

### Voice / bar phrases that must work (EN)

| Intent | Example |
| --- | --- |
| Open | “Open Codex as Rumi” / bar `+` |
| Focus | “Focus Rumi” |
| Send | “Tell Rumi to summarize the README in three points” |
| Status | “What is Rumi doing?” / “Who is here?” |
| Summary | “What did the agents do?” |
| Close | “Close Rumi” |
| Confirm gate | “Yes, do it.” / “No.” |

Typed command bar must do the **same job** if mic/keys fail (voice is power feature, not sole path).

### BYOK checklist (setup, not product features)

| Need | Required for | Optional |
| --- | --- | --- |
| At least one provider CLI on PATH | Peer session | — |
| PaintADE.app from `build_app.sh` | Mic permissions | `swift run` without voice |
| Groq API key | Good STT + intent router | On-device STT |
| DashScope key | Nice Qwen TTS | Piper / system voice |
| Speech output | Explicitly selected engine | `Off` / visual feedback only |
| Project folder | Nice | Home dir default |

---

## 5. In scope / out of scope for v1

### In scope (polish only if it serves Happy Path)

- Peer loop reliability: spawn → send → inbox → reply → history
- Clear English copy when CLI, MCP bridge or OAuth is missing
- Voice + typed parity for §4 phrases  
- SafetyGate defaults (`dangerous`) — no silent shell danger  
- Arbeitsübersicht BOARD strip readable during the script  
- One setup doc path (VOICE-SETUP + short “first session”)  
- Bundle build that non-you can open  

### Explicitly out of scope (do not build for v1)

| Item | Why deferred |
| --- | --- |
| Heavy runs / G1–G8 / claim inbox as product | Second mental model; park stays |
| 8–12 worker swarms | Cognitive + report failure, not a demo |
| English-only voice | English is the product language now |
| Wake word / global PTT when app backgrounded | Needs Accessibility story |
| Hosted models or PaintADE API credits | Breaks BYOK / lifetime economics |
| Windows/Linux | Mac-only is the identity |
| Required orchestrator role / invent summaries | Peer autonomy and honesty are the brand |
| Matching every CNVS feature | Different product; cheaper means narrower |
| Perfect MCP for every provider | Dual-path: tools where they work, PTY + override elsewhere |

---

## 6. Polish backlog (priority order)

Only pull from this list. New ideas go to a parking lot, not into the sprint.

### P0 — Happy Path reliability (Gate A blockers)

| ID | Work | Done when |
| --- | --- | --- |
| P0.1 | Peer report path: `paintade_send` / `paintade_inbox` / `paintade_get_message` stay honest across providers | 10/10 scripts show the real reply or a clear pending state |
| P0.2 | No ghost peer work: close / timeout / failure leave an explicit state | Manual close mid-task never leaves an unexplained active peer |
| P0.3 | Workspace anchoring survives delegated spawn and relaunch | New cards stay in the PaintADE Space |
| P0.4 | Loud failures: missing CLI, missing bridge, missing OAuth or undelivered peer message | User never stares at silence |
| P0.5 | Stale local config: document intent models / no silent llama if user file pins dead model | Fresh + existing configs both route or say why not |

### P1 — Feel “not weird” (Gate B)

| ID | Work | Done when |
| --- | --- | --- |
| P1.1 | First-session card: 5 steps, supported providers, BYOK | Tester needs no Discord call |
| P1.2 | Voice: circuit breaker / degrade to parser-only on Groq fail | No death spiral of “passt zu keinem Befehl” |
| P1.3 | SafetyGate vs rewrite: no consent drift (re-gate or rewrite-before-gate) | **Landed 2026-08-06** — final text re-gated + quoted in confirmation (`SafetyGate.requiresConfirmation`, XCTest) |
| P1.4 | Peer inbox and Realtime summary labels consistent DE | No random EN tokens in the user-facing summary |
| P1.5 | Wake-up is never mistaken for delivery | **Landed** — wake ≠ delivery; transactional pull + CAS; docs/selftest pin the contract |
| P1.6 | Settings orientation: Overview, cost paths, honest provider boundaries, compact Activity | **Landed 2026-08-09** — Overview, `⌘,`/View entry, Voice state guards and inline Activity summary |

### P2 — Nice for paid v1 (Gate C polish)

| ID | Work |
| --- | --- |
| P2.1 | License / purchase flow (even manual at first) |
| P2.2 | Limitations page + “supported Happy Path” in app About |
| P2.3 | Optional mute TTS / quieter butler | **Landed 2026-08-09** — `Off` TTS and text-only Voice controls |
| P2.4 | nameAliases for personal STT mishearings |
| P2.5 | Card chrome Done/Blocked for non-MCP workers |

### Parking lot (explicitly not now)

- Mission mode / unpark heavy  
- Multi-board UI, plan graphs  
- Alternative Omni-based realtime voice (Grok Realtime is the active implementation)
- Soft mandatory collect-before-reassign server gate (revisit after Gate B if leads still loop)  
- Marketing site beyond a single landing page  

---

## 7. Test protocol (repeatable)

### Daily smoke (10 min)

1. Launch bundle.  
2. Peer A + Peer B.
3. One send → one inbox pull → one reply/history read.
4. One voice focus + one status or Realtime summary.
5. Quit cleanly.

### Gate A battery (before any external tester)

- [ ] Script §4 × **10** (mix voice and typed) — **owner live**
- [ ] Once: kill worker card while `working` → idle + no ghost
- [ ] Once: no Groq key → still open/focus/send via parser + typed
- [ ] Once: dangerous phrase → confirmation, not silent send
- [x] `swift test` (67) + `PaintADE --selftest` (70) + `PaintADEMCP --selftest` green (automated 2026-08-08; re-run before release)

### Feedback questions (Gate B)

1. Did you finish the script without help?  
2. Where did you get stuck (minute + screenshot)?  
3. Would you pay **29 / 39 / 49 $** lifetime for *this* Happy Path?  
4. What felt “broken” vs “missing feature”?  

Only “broken” items can jump the queue ahead of §6.

---

## 8. Positioning copy (draft)

**Headline:** Your agent CLIs. One Mac desktop. Lifetime.

**Sub:** PaintADE is a local agent room — floating terminals, direct peer collaboration, optional English voice. You bring Claude, Codex, and your API keys. We don’t add another subscription.

**Price line:** Lifetime license · 29–39 USD early · BYOK.

**Not for:** people who want hosted agents, Windows, or hands-off 12-agent swarms.

---

## 9. Decision log

| Decision | Choice | Rationale |
| --- | --- | --- |
| Price | Lifetime 25–50 $, test 39 / promo 29 | Low barrier; no sub fatigue; matches BYOK tool not studio suite |
| v1 collaboration | Peer-first | Direct messaging; Board/Run remains optional compatibility |
| v1 peer | Any installed provider CLI | MCP/CLI capability bridge with honest delivery |
| Voice | Power feature, bar parity required | Mic/keys optional; product still usable |
| Scope discipline | Happy Path only | Affordable lifetime cannot fund infinite surface |

---

## 10. Immediate next actions (engineering order)

1. Run the peer Gate A battery once; file only P0 breaks.
2. Implement **P0.1 → P0.4** until the peer script is boring.
3. Write one-page **First Session** (or tighten README “first 20 minutes”) for Gate B.  
4. Invite 5 testers with the script + feedback form.  
5. Freeze features; fix broken only for 2 weeks → Gate C prep.

When in doubt: **if it doesn’t make the §4 script more boringly reliable, it doesn’t ship in v1.**
