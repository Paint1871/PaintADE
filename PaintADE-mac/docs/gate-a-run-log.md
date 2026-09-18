# Gate A Run Log

> **Historischer Run-Log + aktuelle Owner-Checkliste.** Die alten Board-/Lead-
> Abschnitte und die 610er Selftest-Zahlen sind Momentaufnahmen vom
> 2026-08-01. Für den aktuellen Vertrag gelten
> [`docs/current-state.md`](./current-state.md) und
> [`docs/testing.md`](./testing.md): **72** Selftest-Checks, **70** XCTest.

> Der aktuelle Gate-A-Owner-Lauf folgt dem **Peer**-Skript aus
> [`docs/first-session.md`](./first-session.md) und
> [`docs/v1-ship-bar.md`](./v1-ship-bar.md): open/spawn → `peer_send` →
> Agent-`peer_inbox` → reply/history → optional preview. Lead/Collect ist
> Compatibility only.

| Field | Value |
| --- | --- |
| **Date** | 2026-08-08 (automated battery refreshed); live 10× still owner |
| **SoT** | `docs/v1-ship-bar.md` §3 Gate A + `docs/first-session.md` |
| **Operator** | Automated hardening + push on `main` |
| **Owner live runs** | **Still open** — use rebuilt `PaintADE.app` + peer script below |

---

## Automated battery (2026-08-08)

| Check | Result |
| --- | --- |
| `swift build` | **PASS** |
| `swift test` | **70 passed, 0 failed** |
| `PaintADE --selftest` | **72 passed, 0 failed** |
| `PaintADEMCP --selftest` | **PASS** (incl. `conversation_id`/`--thread`) |
| Shared ConfirmationCoordinator | **PASS** (Selftest + XCTest) |
| SafetyGate user/voice parity | **PASS** |
| Bundle | rebuild with `./build_app.sh debug` before live runs |
| Live script ×10 (peer path) | **OWNER — not run in this session** |
| Kill agent mid-task / no Groq / dangerous phrase live | **OWNER** |

---

## Also landed same evening (no owner needed)

| Item | Notes |
| --- | --- |
| IntentRouter **circuit breaker** | 3 hard Groq fails → 60s parser-only (SelfTest pins) |
| README docs links | first-session, ship bar, gate-a, audit |
| **Reviewer pass** (subagent) | Verdict was FIX-BEFORE-GATE-A; **F1–F4 fixed** same evening |
| F1 | `dropPendingBoardAssignment` on Fertig / voice result / bridge `result`; timeout speech only if `failDelivery` succeeded |
| F2 | Single speaker: `lastSendTaskFailureMessage` + VoiceCoordinator (no double TTS) |
| F3 | `BoardError.cliMissing` — board path names the CLI |
| F4 | Voice user-result uses `statusGerman` |
| F5 / F6 residual | Stale llama config still wins silently; strip Block/Fail hybrid EN |

## P0 work landed this Gate-A start

| ID | Change | Why |
| --- | --- | --- |
| **P0.1** | Card strip **Fertig** (+ a11y); envelope **USER OVERRIDE** (Fertig / voice); collect hints report paths | Non-MCP report path obvious |
| **P0.1** | `BoardFormatting.statusGerman` for speech/UI | DE product language |
| **P0.2 / P0.4** | Board delivery timeout **speaks** German fail → idle | No silent fail-to-idle |
| **P0.4** | `sendTask` CLI-missing speaks instead of silent `false` | Loud failures |
| **P1.5-ish** | Result reminder = **immediate write only** (no 30s silent-drop queue) | Report path reliability |
| **Docs** | `docs/first-session.md` first 20 minutes | Gate B prep |

---

## Owner Gate A checklist (do this next)

Use `docs/first-session.md`. Tick only when **boring**. Peer path only.

### Script ×10 (mix typed + voice)

| # | Mode | Peer A | Peer B | Inbox pull OK? | Notes |
|---|------|--------|--------|----------------|-------|
| 1 | typed | | | ☐ | spawn → send → peer_inbox |
| 2 | typed | | | ☐ | |
| 3 | voice (Fusion or Realtime) | | | ☐ | |
| 4 | voice | | | ☐ | |
| 5 | typed | | | ☐ | dangerous phrase → confirm |
| 6 | typed | | | ☐ | close mid-task → no ghost |
| 7 | typed | | | ☐ | delegated spawn stays in PaintADE Space |
| 8 | voice | | | ☐ | |
| 9 | typed | | | ☐ | |
| 10 | voice | | | ☐ | |

### One-offs

- [ ] Close worker while `working` → idle + no stuck BOARD strip  
- [ ] Without Groq key: open/focus/send via bar still works  
- [ ] Phrase with `rm`/`löschen` → confirmation, not silent send  
- [ ] Rebuild bundle after this polish: `cd PaintADE-mac && ./build_app.sh`

### Gate A exit

- [ ] 10/10 collect honest after real finish (or Fertig override)  
- [ ] Zero unexplained ghost `working`  
- [ ] Ready for Gate B (5–10 people + first-session doc)

---

## Known residual (do not block Gate A if script passes)

- Double speech possible when `sendTask` and `VoiceCoordinator` both respond on failure  
- OpenCode/Gemini not required for Happy Path  
- Heavy runs stay parked  
- Live multi-hour soak = post–Gate B  

When 10/10 is green, update this log date and mark **Gate A = PASS** in `docs/v1-ship-bar.md` decision log (or a one-line status at top of this file).
