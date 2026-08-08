# Gate A Run Log

> **Historischer Run-Log.** Die Testzahlen und der damalige Board-/Lead-Kontext
> sind eine Momentaufnahme vom 2026-08-01 (damals u. a. **610** Selftest-Checks
> mit anderer Testmatrix). Für den aktuellen Vertrag und die aktuelle
> Selftest-Aussage (**70** Peer-/Workspace-Checks + XCTest) gilt
> [`docs/current-state.md`](./current-state.md) und
> [`docs/testing.md`](./testing.md).

> Der unten erhaltene Lead/Worker/Collect-Abschnitt ist historische Evidenz.
> Der aktuelle Gate-A-Owner-Lauf folgt dem Peer-Skript aus
> [`docs/v1-ship-bar.md`](./v1-ship-bar.md): `peer_spawn` → `peer_send` →
> Agent-`peer_inbox` → Peer-Antwort/History.

| Field | Value |
| --- | --- |
| **Date** | 2026-08-01 |
| **SoT** | `docs/v1-ship-bar.md` §3 Gate A + §4 Happy Path |
| **Operator** | Automated agent + code polish (live 10× CLI room still needs owner) |
| **Owner live runs** | **Deferred to next day** (2026-08-01 evening) — use rebuilt `PaintADE.app` + `docs/first-session.md` |

---

## Automated battery (this session)

| Check | Result |
| --- | --- |
| `swift build` | **PASS** |
| `PaintADE --selftest` | **610 passed, 0 failed** |
| `PaintADEMCP --selftest` | **PASS** |
| CLIs on machine | `claude`, `codex`, `qwen`, `grok` present |
| Bundle | `PaintADE-mac/PaintADE.app` present |
| Live script ×10 (Claude lead + worker) | **OWNER — not run in this session** (needs interactive TUIs + human confirm) |
| Kill worker while working | **OWNER** |
| No Groq key path | **OWNER** (parser/typed) |
| Dangerous phrase → gate | Covered by SelfTest SafetyGate suite; **OWNER** live confirm |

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

Use `docs/first-session.md`. Tick only when **boring**.

### Script ×10 (mix typed + voice)

| # | Mode | Lead | Worker | Collect OK? | Notes |
|---|------|------|--------|-------------|-------|
| 1 | typed | | | ☐ | |
| 2 | typed | | | ☐ | |
| 3 | voice | | | ☐ | |
| 4 | voice | | | ☐ | |
| 5 | typed | | | ☐ | |
| 6 | voice + Fertig button | | | ☐ | Qwen/Grok if available |
| 7 | typed | | | ☐ | |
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
