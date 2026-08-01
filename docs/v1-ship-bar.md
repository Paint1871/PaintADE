# PaintADE v1 — Ship Bar, Happy Path & Polish Plan

| Field | Value |
| --- | --- |
| **Status** | Product SoT for “good enough to test → ship” |
| **Date** | 2026-08-01 |
| **Audience** | Owner (Lennox) + anyone implementing polish |
| **Pricing target** | **Lifetime 25–50 USD** (anchor test: **39 $**, launch promo: **29 $**) |
| **Business model** | One-time license · **BYOK** (user brings CLIs + API keys) · no PaintADE subscription |
| **Related** | `docs/first-session.md`, `docs/gate-a-run-log.md`, `docs/mcp-voice-audit-2026-08-01.md`, `docs/readiness-assessment.md`, `README.md` |
| **Gate A** | In progress — automated selftest green; live 10× script = owner (`docs/gate-a-run-log.md`) |

This doc is the **cut line**. Features that don’t serve the Happy Path wait. Architecture that doesn’t serve the Happy Path doesn’t expand.

---

## 1. One-sentence product

> **PaintADE is a native Mac desktop for your existing agent CLIs** — named windows, board loop, optional German voice — **lifetime license, bring your own keys, no extra subscription from us.**

Not: hosted models, multi-tenant cloud, “CNVS but cheaper with everything”, or another monthly AI plan.

### Why this price works

| Model | Problem | Our answer |
| --- | --- | --- |
| ~200 $ lifetime (CNVS-class) | High regret barrier before first good session | **25–50 $** — “try in my workflow” possible |
| Monthly SaaS | Subscription fatigue (Netflix + Spotify + tools…) | **No PaintADE sub** |
| Bundled model usage | You become a COGS company | **BYOK** — Claude/Codex/Groq/… stay the user’s bills |

**Support boundary (required for cheap lifetime):** Mac-only, German-first, board product path only, best-effort updates within the major line, no custom provider consulting at 29 $. Docs + selftest + clear “supported Happy Path” instead.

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
- German errors when something is missing (CLI, key, lead).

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

## 4. Happy Path v1 (the only supported story)

**Duration:** 15–25 minutes.  
**Language:** German UI/voice.  
**Orchestration:** lightweight **board** only (`heavyRunsEnabled: false` — do not unpark heavy for v1).

### Supported cast

| Role | Provider | Why |
| --- | --- | --- |
| **Lead** | **Claude or Codex** | MCP board tools + session inject reliable enough |
| **Worker A** | Same family or the other of {Claude, Codex} | Report via `paintade_result` / CLI |
| **Worker B (optional)** | **Qwen or Grok** | First-class board spawn; report friction **expected** — user override allowed |

Out of Happy Path for v1 polish priority: Gemini/OpenCode as *required* lead, 6+ workers, browser research releases, heavy runs.

### Script (must be boring)

```text
1. Open PaintADE.app (signed bundle if using voice).
2. Open Lead (Claude or Codex) → crown = Orchestrator → Lead-Briefing visible/spoken.
3. Open Worker A (Codex/Claude) and optional Worker B (Qwen).
4. Assign short, SAFE task to Worker A
   (no rm/sudo/git push — avoid SafetyGate noise in demos).
5. Worker finishes and reports
   - MCP/CLI: paintade result done <id> "…"
   - or user voice: „<Name> ist fertig: <Kurzfassung>“
6. Lead / user: collect → real text on board (or honest “noch nichts”).
7. Second assign only after collect shows a result (or cancel).
8. Voice or bar: focus, status, send one more small task.
9. Close one worker with confirmation; board marks closed cleanly.
```

### Voice / bar phrases that must work (DE)

| Intent | Example |
| --- | --- |
| Open | „Öffne Codex als Chase“ / bar `+` |
| Focus | „Fokussiere Chase“ |
| Send / assign | „Sag Chase, er soll die README in drei Punkten zusammenfassen“ |
| Status | „Was macht Chase?“ / „Wer ist da?“ |
| Lead | „Mach Chase zum Lead“ |
| Collect | „Was hat Rocky gemeldet?“ |
| User result | „Rocky ist fertig: Kurzfassung …“ |
| Confirm gate | „Ja, mach.“ / „Nein.“ |

Typed command bar must do the **same job** if mic/keys fail (voice is power feature, not sole path).

### BYOK checklist (setup, not product features)

| Need | Required for | Optional |
| --- | --- | --- |
| At least one of: `claude`, `codex` on PATH | Happy Path lead | — |
| PaintADE.app from `build_app.sh` | Mic permissions | `swift run` without voice |
| Groq API key | Good STT + intent router | On-device STT + system TTS |
| DashScope key | Nice Qwen TTS | Piper / system voice |
| Project folder | Nice | Home dir default |

---

## 5. In scope / out of scope for v1

### In scope (polish only if it serves Happy Path)

- Board loop reliability: assign → report → collect → cancel  
- Lead wake after elect + after relaunch  
- Clear German copy when CLI missing, MCP missing, assign queued/timeout  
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
| English-first voice | DE is the product language now |
| Wake word / global PTT when app backgrounded | Needs Accessibility story |
| Hosted models or PaintADE API credits | Breaks BYOK / lifetime economics |
| Windows/Linux | Mac-only is the identity |
| Soft-elect lead / invent collect results | Honesty is the brand |
| Matching every CNVS feature | Different product; cheaper means narrower |
| Perfect MCP for every provider | Dual-path: tools where they work, PTY + override elsewhere |

---

## 6. Polish backlog (priority order)

Only pull from this list. New ideas go to a parking lot, not into the sprint.

### P0 — Happy Path reliability (Gate A blockers)

| ID | Work | Done when |
| --- | --- | --- |
| P0.1 | Report path for supported cast: MCP `paintade_result` works; Qwen/Grok has **one** obvious path (CLI line in envelope **or** voice user-result **or** tiny card action) | 10/10 script runs show collect text after real finish |
| P0.2 | No ghost `working`: close / 90s timeout / cancel all leave idle + visible reason | Manual close mid-queue never leaves stuck strip |
| P0.3 | Lead wake reliable on elect + relaunch | Crown → briefing without re-debug |
| P0.4 | Loud failures: missing CLI, missing helper, assign undelivered | User never stares at silence |
| P0.5 | Stale local config: document intent models / no silent llama if user file pins dead model | Fresh + existing configs both route or say why not |

### P1 — Feel “not weird” (Gate B)

| ID | Work | Done when |
| --- | --- | --- |
| P1.1 | First-session card: 5 steps, supported providers, BYOK | Tester needs no Discord call |
| P1.2 | Voice: circuit breaker / degrade to parser-only on Groq fail | No death spiral of “passt zu keinem Befehl” |
| P1.3 | SafetyGate vs rewrite: no consent drift (re-gate or rewrite-before-gate) | Confirmed text ≈ typed text |
| P1.4 | BOARD strip labels consistent DE | No random EN tokens in UI strip |
| P1.5 | Reminder / envelope not silently dropped | Open assignment gets a fair chance to report |

### P2 — Nice for paid v1 (Gate C polish)

| ID | Work |
| --- | --- |
| P2.1 | License / purchase flow (even manual at first) |
| P2.2 | Limitations page + “supported Happy Path” in app About |
| P2.3 | Optional mute TTS / quieter butler |
| P2.4 | nameAliases for personal STT mishearings |
| P2.5 | Card chrome Done/Blocked for non-MCP workers |

### Parking lot (explicitly not now)

- Mission mode / unpark heavy  
- Multi-board UI, plan graphs  
- Realtime duplex voice  
- Soft mandatory collect-before-reassign server gate (revisit after Gate B if leads still loop)  
- Marketing site beyond a single landing page  

---

## 7. Test protocol (repeatable)

### Daily smoke (10 min)

1. Launch bundle.  
2. Lead + one worker.  
3. One assign → one result → one collect.  
4. One voice focus + one status.  
5. Quit cleanly.

### Gate A battery (before any external tester)

- [ ] Script §4 × **10** (mix voice and typed)  
- [ ] Once: kill worker card while `working` → idle + no ghost  
- [ ] Once: no Groq key → still open/focus/send via parser + typed  
- [ ] Once: dangerous phrase → confirmation, not silent send  
- [ ] `PaintADE --selftest` + `PaintADEMCP --selftest` green  

### Feedback questions (Gate B)

1. Did you finish the script without help?  
2. Where did you get stuck (minute + screenshot)?  
3. Would you pay **29 / 39 / 49 $** lifetime for *this* Happy Path?  
4. What felt “broken” vs “missing feature”?  

Only “broken” items can jump the queue ahead of §6.

---

## 8. Positioning copy (draft)

**Headline:** Your agent CLIs. One Mac desktop. Lifetime.

**Sub:** PaintADE is a local agent room — floating terminals, a simple board loop, optional German voice. You bring Claude, Codex, and your API keys. We don’t add another subscription.

**Price line:** Lifetime license · 29–39 USD early · BYOK.

**Not for:** people who want hosted agents, Windows, or hands-off 12-agent swarms.

---

## 9. Decision log

| Decision | Choice | Rationale |
| --- | --- | --- |
| Price | Lifetime 25–50 $, test 39 / promo 29 | Low barrier; no sub fatigue; matches BYOK tool not studio suite |
| v1 orchestration | Board only | One mental model; heavy stays parked |
| v1 lead | Claude or Codex | MCP attach + tools credible |
| Voice | Power feature, bar parity required | Mic/keys optional; product still usable |
| Scope discipline | Happy Path only | Affordable lifetime cannot fund infinite surface |

---

## 10. Immediate next actions (engineering order)

1. Run Gate A battery once; file only P0 breaks.  
2. Implement **P0.1 → P0.4** until 10/10 script is boring.  
3. Write one-page **First Session** (or tighten README “first 20 minutes”) for Gate B.  
4. Invite 5 testers with the script + feedback form.  
5. Freeze features; fix broken only for 2 weeks → Gate C prep.

When in doubt: **if it doesn’t make the §4 script more boringly reliable, it doesn’t ship in v1.**
