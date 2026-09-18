# PaintADE Gauntlet Scoreboard

Updated: 2026-08-11T21:31:00+02:00
Loop status: holding
Components total: 22
At/above 95: 22
Below 95: 0
Unscored: 0

## Inventory rules

- Components are cut by one testable product/runtime responsibility, with
  adjacent contracts called out explicitly. UI and backend stay together when
  they form one user-visible contract; otherwise they are separate.
- The inventory covers the native Swift/AppKit app, its bundled CLI/MCP
  facade, persistence, security boundaries, and the documented manual/live
  surfaces. Historical documents are not scored as implementation.
- `docs/gauntlet-loop-racing-game-prompt.md` is explicitly out of scope and is
  never read, changed, or scored. Historical Claim-/Heavy-Run-/Orchestrator
  behavior is out of scope except where the compatibility Board path is still
  reachable and documented.
- A component is PASS only after an audit-only reviewer returns a literal
  `GAUNTLET RESULT` with an integer score of at least 95 and verifies the
  essential paths. No score is inferred from tests, docs, or worker claims.

## Components

| ID | Component | Scope summary | Score | Verdict | Iteration |
|---|---|---|---:|---|---:|
| C01 | App lifecycle, startup restore, onboarding | AppDelegate/main, Onboarding, OnboardingPanel, startup decision and completion | 97 | PASS | 2 |
| C02 | Window lifecycle, agent cards, layout, focus | WindowManager, AgentWindowController, card lifecycle, arrange/focus orchestration | 97 | PASS | 0 |
| C03 | Fullscreen, Canvas, Space binding, overlays | DesktopBackground, CanvasViewport, FullscreenTransition, child-window anchoring and projections | 96 | PASS | 2 |
| C04 | Agent identity, naming, status projection | AgentProtocol, AgentNaming, AgentCardStatus and shared status surfaces | 97 | PASS | 1 |
| C05 | Provider launch, PTY, readiness, exit recovery | AgentTerminalView, ProviderLaunchReadiness, terminal/process lifecycle and startup evidence | 98 | PASS | 2 |
| C06 | Peer messaging, inbox, delivery and memory contract | PeerMessaging state machine, pull semantics, CAS, wake handling and scoped memory | 98 | PASS | 0 |
| C07 | SQLite persistence and layout snapshots | SessionStore, PersistenceCoordinator, schema/migrations, atomic agent/browser/project snapshots | 96 | PASS | 1 |
| C08 | Retention, audit and content-free diagnostics | StorageRetention, AuditLog, SafeLogging, PaintADEPaths and privacy boundaries | 97 | PASS | 0 |
| C09 | Projects, workspace paths and project scoping | ProjectPathPolicy plus project-aware WindowManager/restore and workspace boundaries | 98 | PASS | 0 |
| C10 | Bridge authority, transport and resource limits | BridgeAuthority, BridgeServer, capability tokens, framing, lock, file safety and bounded payloads | 98 | PASS | 0 |
| C11 | CLI and MCP facade contracts | Tools/paintade and PaintADEMCP main, command routing, identity, timeout and exit contracts | 98 | PASS | 1 |
| C12 | Provider MCP capability and workspace leases | MCPIntegration, ProviderDelivery, native/fallback/unavailable matrix and symlink-safe leases | 97 | PASS | 1 |
| C13 | Safety, rewrite and confirmation gates | SafetyGate, TaskRewriter, ConfirmationCoordinator, App-YOLO vs CLI-YOLO scope | 96 | PASS | 0 |
| C14 | Command dock, feedback and command search | CommandBarController, InputDispatch, CommandCenterPopup, DesktopCommand, shortcuts and ingress | 97 | PASS | 1 |
| C15 | Intent parsing and Fusion voice routing | IntentParser/Router, FusionLane, VoiceCoordinator, vocabulary, phonetics and replies | 96 | PASS | 1 |
| C16 | Grok Realtime transport, audio and tools | GrokRealtimeVoice, websocket/session lifecycle, audio generations, tool batching and voice peer tools | 96 | PASS | 1 |
| C17 | Speech configuration, STT and TTS | AppConfig, GrokOAuth/STT, GroqTranscriber, SpeechController/Feedback and TTS providers | 96 | PASS | 1 |
| C18 | Image artifacts and manual/voice image flow | ImageArtifacts store, manifest/file safety, tray, preview, drag/drop and image_id handoff | 97 | PASS | 1 |
| C19 | Browser cards, navigation and HTML previews | BrowserNavigation, BrowserWindowController, URL/workspace policy and preview lifecycle | 97 | PASS | 0 |
| C20 | Settings, activity overview, accessibility and product language | SettingsPanel, ActivityOverviewPanel, WorkspaceActivityOverview, AppLanguage and visible copy | 97 | PASS | 1 |
| C21 | Board compatibility path | BoardCenter, BoardModel, BoardOrchestration and explicit legacy-only boundaries | 96 | PASS | 0 |
| C22 | Selftests, XCTest, CI and bundle contracts | SelfTest, PaintADEMCP selftest, XCTest target, workflow, build_app and bundle lint | 96 | PASS | 0 |

## Component contracts

### C01 — App lifecycle, startup restore, onboarding

- IN: app bootstrap, screen fallback, saved-workspace restore, versioned
  onboarding, fresh-vs-restore decision, permissions/voice setup and explicit
  completion.
- ADJACENT: WindowManager projections, Settings/Voice state, SessionStore.
- OUT: provider internals after a card is launched.
- Contract: fresh empty state opens English onboarding without auto-spawning;
  interrupted onboarding does not repeat automatically; only allowed setup
  state/session references persist; panels stay in the PaintADE Space and the
  example task uses the durable peer lifecycle.

### C02 — Window lifecycle, agent cards, layout, focus

- IN: agent/browser card creation/close, automatic/manual/new-card arrange,
  focus layout, child-window ownership and terminal-card projection.
- ADJACENT: C03 fullscreen/Space transitions, C04 status, C07 snapshots,
  C09 project filtering.
- OUT: provider command semantics and browser page contents.
- Contract: cards remain stable and visible, arrange jointly with browsers,
  close/error states are honest, focus uses a live primary card and restores
  the prior layout.

### C03 — Fullscreen, Canvas, Space binding, overlays

- IN: background anchor, normal/fullscreen geometry, transition serialization,
  camera identity/default, overlay and child-window reprojection.
- ADJACENT: C02 cards, C14 dock, C20 settings/onboarding.
- OUT: peer delivery and provider process behavior.
- Contract: transitions use confirmed observed mode, coalesce toggles, do not
  persist system moves, never strand overlays on another Space/screen, and
  preserve a valid return frame.

### Reviewer history

- 2026-08-11 — C01 iteration 2: Dalton, 97/100 PASS. Repo-visible fresh
  onboarding, interrupted-relaunch, and browser-restoration captures closed
  the prior evidence gap; complete seven-step click-through remains
  non-blocking.
- 2026-08-11 — C04 iteration 0: Newton, 88/100 FAIL. Durable failed peer
  tasks projected as `TASK · FAILED` instead of the required `TASK · ERROR`.
- 2026-08-11 — C04 iteration 1: Newton, 97/100 PASS. The shared projection
  now maps durable failed peer tasks to `TASK · ERROR`; all four status
  consumers use that projection and the regression suite passes.
- 2026-08-11 — C01 iteration 1: Dalton, 94/100 FAIL. Source and automated
  checks passed, but the live startup/onboarding/restore screenshots were not
  independently inspectable by the reviewer.
- 2026-08-11 — C03 iteration 2: Heisenberg, 96/100 PASS. Deferred restore now
  materializes only after transition completion and settled projection is
  single-pass; live Space verification remains unavailable.
- 2026-08-11 — C05 iteration 1: Bohr, 80/100 BLOCKED. The signed-bundle
  provider readiness and new-path exit-recovery cycle remain unverified after
  the `exec` handoff change.
- 2026-08-11 — C05 iteration 2: Bohr, 98/100 PASS. Signed-bundle Grok
  readiness, durable peer completion, provider-exit projection, explicit
  missing-CLI handling, and the bounded no-prompt timeout are now evidenced;
  only an independent process-tree census remains non-blocking.
- 2026-08-11 — C12 iteration 0: Newton, 86/100 FAIL; iteration 1: 97/100
  PASS. Gemini/Qwen no longer claim native MCP from a workspace path alone;
  verified config plus workspace is required and the fallback/native matrix is
  covered.
- 2026-08-11 — C09 iteration 0: Heisenberg, 98/100 PASS. Project-path
  validation, workspace inheritance, active-project filtering, global browser
  scope, and PTY cwd boundaries were verified.
- 2026-08-11 — C14 iteration 1: Dalton, 97/100 PASS. Independent live
  evidence verifies dock focus, upward suggestions, Return-to-Settings,
  feedback, Esc close, and Tab completion; raw Cmd-Return and cross-Desktop
  disappearance remain non-blocking gaps.
- 2026-08-11 — C16 iteration 1: Heisenberg, 96/100 PASS. A real isolated
  signed-bundle OAuth/WebSocket session reached the provider handshake,
  exercised the audio-route fallback, stayed live through provider pings, and
  cleaned up synchronously; tool batching and audio-generation invariants are
  independently source/test verified.
- 2026-08-11 — C08 iteration 0: Bohr, 97/100 PASS. Retention intervals,
  audit rotation/permissions, content-free logging, and fail-closed cleanup
  boundaries were verified; only dedicated age/timer-fire coverage is absent.
- 2026-08-11 — C15 iteration 0: Dalton, 88/100 FAIL. Invalid router provider
  output could become a nil provider and let VoiceCoordinator choose the first
  provider; the fix and recheck are pending.
- 2026-08-11 — C18 iteration 0: Heisenberg, 90/100 FAIL. A failed manual
  terminal insertion was reported as a successful image drop; the fix and
  recheck are pending.
- 2026-08-11 — C15 iteration 1: Dalton, 96/100 PASS. Invalid or missing
  provider output now becomes an explicit clarification; parser, safety, and
  output-gate tests pass, with live microphone/network coverage remaining
  non-blocking.
- 2026-08-11 — C18 iteration 1: Heisenberg, 97/100 PASS. Manual image staging
  now reports the actual composer insertion result; artifact safety, voice
  `image_id`, workspace-copy, and regression paths are verified.
- 2026-08-11 — C17 iteration 1: Newton, 96/100 PASS. Isolated live settings
  evidence verifies independent Voice controls, Grok STT, TTS Off, Realtime
  availability, and Text-only disable/restore behavior.
- 2026-08-11 — C19 iteration 0: Heisenberg, 97/100 PASS. Browser URL/local
  preview boundaries, workspace scoping, persistence exclusion, focus/close,
  and global layout integration were source- and test-verified.
- 2026-08-11 — C21 iteration 0: Bohr, 96/100 PASS. Board remains explicit
  compatibility-only behavior with retired Claim/Run/Orchestrator paths absent
  and peer MCP independent.
- 2026-08-11 — C20 iteration 0: Dalton, 93/100 FAIL. Settings and Activity
  UI/accessibility/child-window behavior were source-verified but lacked
  independent signed-app runtime evidence; the evidence/recheck is pending.
- 2026-08-11 — C20 iteration 1: Dalton, 97/100 PASS. Signed-bundle runtime
  evidence verifies Settings → Activity navigation, the labelled overview
  action, the workspace-owned Activity child window, and the honest empty
  state; accessibility and dismissal contracts remain source-verified.
- 2026-08-11 — C11 iteration 1: Newton, 98/100 PASS. A fresh isolated
  signed-bundle run verifies user CLI access, authenticated MCP stdio
  initialize/tools calls, structured results, HTTPS preview forwarding, and
  an agent-scoped send → inbox → complete lifecycle; malformed/timeout live
  failures remain source/test-verified.
- 2026-08-11 — C22 iteration 0: Bohr, 96/100 PASS. Build, 93 XCTest cases,
  both selftests, debug bundle assembly, Info.plist/resource/helper lint, and
  codesign verification pass; exhaustive asset-resource assertions and CI
  codesign enforcement remain non-blocking gaps.

### C04 — Agent identity, naming, status projection

- IN: stable IDs, callsign allocation, lifecycle/task status projection,
  errors/tooltips/accessibility and shared status consumers.
- ADJACENT: C05 readiness/exit, C06 durable peer evidence, C02 card chrome.
- OUT: layout geometry and provider launch command construction.
- Contract: free base callsigns precede numbered variants; `DELIVERED` means
  inbox pull; unexpected exits remain visible as `AGENT · ERROR`; all status
  surfaces use one projection.

### C05 — Provider launch, PTY, readiness, exit recovery

- IN: provider command launch, workspace/process identity, readiness evidence,
  input queue, PTY wake, exit/error classification and cleanup.
- ADJACENT: C04 status, C06 peer wake/delivery, C09 workspace, C12 capability.
- OUT: user-facing command search and voice parsing.
- Contract: missing CLI/workspace/startup is explicit; wake is not delivery;
  provider exit is not close/success; process termination is bounded and
  identity-checked.

### C06 — Peer messaging, inbox, delivery and memory contract

- IN: PeerMessage lifecycle, transactional consuming pull, user dump,
  history lookup, CAS, wake annotations, completion and scoped memory.
- ADJACENT: C05 wake, C07 SQLite, C10 bridge identity, C16 voice tools.
- OUT: Board JSON compatibility messages.
- Contract: only an identity-bound agent pull consumes; batches are atomic;
  late wake cannot regress read/processing/terminal states; no false delivery
  or empty-on-error facade.

### C07 — SQLite persistence and layout snapshots

- IN: schema versioning/migrations, fail-closed init/query, durable layout,
  peers/projects, debounced saves and atomic agent+browser snapshots.
- ADJACENT: C06 messages, C08 retention, C09 projects, C02 layout.
- OUT: audit rotation and non-SQLite artifact files.
- Contract: unsupported/failing schema stays safe; query failure is visible,
  not an empty default; layout snapshot is transactional and errors reach UI.

### C08 — Retention, audit and content-free diagnostics

- IN: audit rotation/permissions, retention intervals, cleanup scheduling,
  SafeLogging and path permissions.
- ADJACENT: C07 store, C10 bridge files, C18 image permissions.
- OUT: durable peer/Board body storage itself.
- Contract: logs/audit never contain task/transcript/model/HTTP body content;
  audit is bounded with two archives; only terminal/expired data is pruned;
  owner-only permissions are enforced.

### C09 — Projects, workspace paths and project scoping

- IN: single-component project names, symlink/traversal boundaries, project
  creation cleanup, workspace inheritance and active-project filtering.
- ADJACENT: C02 layout, C07 persistence, C05 PTY cwd, C19 local preview paths.
- OUT: generic URL navigation and provider capability probing.
- Contract: projects remain under the validated base; symlinks/control chars
  are rejected; new terminals use current project; delegated spawns inherit
  source workspace; inactive project terminals stay hidden but alive.

### C10 — Bridge authority, transport and resource limits

- IN: token-derived authority, user/agent scopes, single-instance lock,
  owner-only/O_NOFOLLOW files, bounded request/response framing and cleanup.
- ADJACENT: C06 peer operations, C11 CLI/MCP, C08 audit, C12 leases.
- OUT: external provider server behavior.
- Contract: missing/wrong identity cannot gain user rights; symlink/file inbox
  paths fail closed; oversized input/output is rejected before unsafe growth;
  second instance and timeouts are explicit.

### C11 — CLI and MCP facade contracts

- IN: CLI verbs/envelopes/exit codes, MCP tool list, stdio framing and bridge
  forwarding for peer/workspace/preview operations.
- ADJACENT: C10 authority/limits, C06 peer semantics, C21 Board compatibility.
- OUT: native UI command routing and provider-specific MCP config.
- Contract: peer-first names are canonical; provider is the only required spawn
  field; task/name/thread forwarding is bounded and honest; MCP is a facade,
  not a second store or orchestrator.

### C12 — Provider MCP capability and workspace leases

- IN: native/fallback/unavailable matrix, OpenCode structural JSON/JSONC probe,
  Claude/Codex helper setup, Gemini/Qwen lease/recovery and cleanup.
- ADJACENT: C05 launch, C09 workspace, C10 bridge files, C04 card capability.
- OUT: provider model quality and external auth UI.
- Contract: native status is asserted only after structural evidence; leases
  are symlink-safe/crash-recoverable and scoped to the workspace; failures do
  not masquerade as native capability.

### C13 — Safety, rewrite and confirmation gates

- IN: final-text classification, rewrite-aware send/spawn/close gates,
  shared one-slot 20-second confirmation and YOLO separation.
- ADJACENT: C15 Fusion, C16 Grok tools, C10 bridge mutation, C14 feedback.
- OUT: provider sandbox guarantees.
- Contract: the actually sent text is gated after rewrite; dangerous user/voice
  operations require confirmation unless explicit App-YOLO; second gated
  actions cannot replace the first; expiry/cancel update the original entry.

### C14 — Command dock, feedback and command search

- IN: typed/voice ingress, dock field, search suggestions, keyboard contract,
  feedback state machine, panels, shortcuts and active workspace framing.
- ADJACENT: C13 confirmation, C15 Fusion, C02/C03 window ownership.
- OUT: actual peer persistence and provider execution.
- Contract: one feedback entry per command; search and raw command share one
  field; Return/Tab/Cmd-Return/Esc have documented behavior; dock/feedback are
  PaintADE child windows, not stationary floating leftovers.

### C15 — Intent parsing and Fusion voice routing

- IN: transcript parsing, recipient/task slicing, fuzzy/phonetic names,
  LLM normalization, Fusion state machine, echo/barge-in and spoken replies.
- ADJACENT: C13 safety/rewrite, C14 feedback, C17 STT/TTS.
- OUT: Grok websocket transport and provider-specific process flags.
- Contract: English visible path routes send/focus/close/smalltalk/incomplete
  safely; ambiguous/incomplete input does not invent a task; final action goes
  through shared ingress and gate.

### C16 — Grok Realtime transport, audio and tools

- IN: OAuth websocket lifecycle, bounded audio/control flow, generations,
  output gate, AEC fallback, tool batching, preview/browser/agent/peer tools.
- ADJACENT: C13 confirmation, C14 feedback, C06 peer bus, C17 speech.
- OUT: Fusion parser and non-Grok providers.
- Contract: stale audio cannot enter a live engine; stop synchronously clears
  buffers/taps; transport errors are visible; multi-call responses produce one
  continuation; tools use the peer contract and stable confirmation targets.

### C17 — Speech configuration, STT and TTS

- IN: text-only defaults, independent voice/STT/TTS settings, OAuth/Groq/local
  STT, Piper/Qwen/Grok/system TTS, mic lifecycle and fallback behavior.
- ADJACENT: C15 Fusion, C16 Realtime, C20 Settings, C13 confirmation.
- OUT: peer delivery and browser presentation.
- Contract: Voice is opt-in; `Off` is valid; key entry does not silently switch
  cloud modes; STT choices remain distinct; real runtime state matches controls.

### C18 — Image artifacts and manual/voice image flow

- IN: artifact manifest/store, permissions, thumbnail/tray/preview, drag/drop,
  safe workspace copy and explicit `image_id` peer send.
- ADJACENT: C09 workspace, C06 peer bodies, C16 voice tools, C20 UI.
- OUT: general browser navigation and provider image interpretation.
- Contract: manual drop only prepares a non-sending composer reference; only an
  explicit voice send creates a PeerMessage; names/symlinks/size/count limits
  are enforced and absolute PaintADE paths do not persist in bodies.

### C19 — Browser cards, navigation and HTML previews

- IN: WKWebView card lifecycle, HTTP(S) navigation, relative HTML/HTM previews,
  workspace validation, attribution and temporary/local persistence rules.
- ADJACENT: C02/C03 layout and Space, C09 workspace, C16 preview tools.
- OUT: page DOM/content extraction and web research semantics.
- Contract: exactly one allowed URL/path is accepted; custom/file schemes and
  traversal are rejected; local previews are temporary; Voice sees metadata,
  never page content.

### C20 — Settings, activity overview, accessibility and product language

- IN: Settings navigation/status rows, Activity overview, VoiceOver labels,
  English surface, menu/dock access and dismiss/reopen behavior.
- ADJACENT: C01 onboarding, C03 window anchoring, C14 feedback, C17 config.
- OUT: underlying persistence and provider network calls.
- Contract: Overview is default; scopes are distinct; status is live; activity
  is read-only and closes safely; visible product copy is English-only and
  accessible.

### C21 — Board compatibility path

- IN: explicit Board commands/model/JSON/UI, result/delivery/close CAS and
  bounded legacy wake behavior.
- ADJACENT: C06 peer path and C11 CLI routing.
- OUT: Peer/MCP happy path and removed orchestration stack.
- Contract: Board remains optional compatibility, cannot masquerade as peer;
  rejected/late/terminal transitions do not create false queued/done state.

### C22 — Selftests, XCTest, CI and bundle contracts

- IN: package/build script, both selftests, XCTest coverage, CI workflow,
  bundle/helper/Info.plist lint and documented command contracts.
- ADJACENT: every implementation component; C17/C03 live checks remain manual.
- OUT: external provider/OAuth/microphone behavior not reproducible headlessly.
- Contract: required commands build and run; tests cover current contracts;
  CI remains aligned with the docs and does not leak secrets or touch the
  excluded racing-game artifact.

## Active work

- current component: C03 — Fullscreen, Canvas, Space binding, overlays
- current goal: make didEnter/didExit use one serialized, coalesced settled
  projection path, then obtain the required C03 recheck
- last reviewer summary: C03 iteration 0 → 90/100 FAIL; the reviewer found
  multiple card/proxy/overlay reprojection passes during one AppKit transition.

## Backlog (prioritized)

1. C07 — fail-closed SQLite and atomic layout persistence (active fix).
2. C05 — provider readiness, PTY identity and exit/error projection.
3. C01/C02/C03 — startup/onboarding and Space-bound window lifecycle.
4. C12/C11 — provider capability plus CLI/MCP contract.
5. C14/C15/C16/C17 — command/voice surfaces and realtime lifecycle.
6. C09/C18/C19 — workspace, image and browser boundaries.
7. C04/C20/C21/C22 — status, settings/accessibility, Board compatibility and
    verification maintenance.

## History (append-only, kurz)

- [2026-08-11T10:17:08+02:00] Bootstrap: clean `main`, no prior scoreboard;
  created 22-component inventory; all scores unscored.
- [2026-08-11T10:18:05+02:00] C06 iteration 0 reviewer spawned for baseline
  audit; score remains unscored until a GAUNTLET RESULT is returned.
- [2026-08-11T10:24:12+02:00] C10 iteration 0 reviewer spawned in parallel for
  bridge authority/limits baseline; both scores remain unscored.
- [2026-08-11T10:33:42+02:00] C06/C10 reviewer workers were shut down after
  remaining in `running` without a result; local build/tests/selftests passed,
  but no score was inferred. Fresh concise reviewer audit required.
- [2026-08-11T10:35:03+02:00] Fresh C06 iteration 0 reviewer spawned without
  inherited context to avoid the previous reviewer hang; score remains
  unscored until its exact result.
- [2026-08-11T10:38:14+02:00] That reviewer also remained running without a
  result and was replaced by bounded reviewer Dalton (C06 iteration 0);
  unscored state preserved.
- [2026-08-11T10:43:51+02:00] C06 iteration 0 → 98/100 PASS from independent
  reviewer; no blocking findings. Non-blocking: docs/testing.md test count
  stale (84 vs 85), plus recommended memory-query failure injection and live
  CLI dump-vs-agent-pull coverage.
- [2026-08-11T10:44:35+02:00] C10 iteration 0 reviewer spawned for baseline;
  score remains unscored until the exact GAUNTLET RESULT.
- [2026-08-11T10:47:10+02:00] C10 iteration 0 → 98/100 PASS from independent
  reviewer; no blocking findings. Non-blocking: live cross-process/CLI
  adversarial coverage is not exercised.
- [2026-08-11T10:47:55+02:00] C13 iteration 0 reviewer spawned for baseline;
  score remains unscored until the exact GAUNTLET RESULT.
- [2026-08-11T10:53:08+02:00] C13 iteration 0 → 96/100 PASS from independent
  reviewer; no blocking findings. Non-blocking: docs/testing.md count drift
  and additional cross-owner/integration coverage recommendations.
- [2026-08-11T10:53:52+02:00] C07 iteration 0 reviewer spawned for baseline;
  score remains unscored until the exact GAUNTLET RESULT.
- [2026-08-11T11:00:21+02:00] C07 iteration 0 → 82/100 FAIL from independent
  reviewer. Blocking C07-001: current-schema databases with missing active
  tables are recreated by migrate(), producing an empty operational state;
  exact repair and regression-test conditions recorded in the reviewer result.
- [2026-08-11T11:03:12+02:00] C07 worker fix applied and verified locally;
  same reviewer recheck requested for iteration 1. Score remains 82 until the
  new GAUNTLET RESULT.
- [2026-08-11T11:08:26+02:00] C07 iteration 1 → 96/100 PASS from the same
  independent reviewer; C07-001 resolved. Non-blocking: stale docs/testing.md
  XCTest count (84 vs 86), optional lock-contention test.
- [2026-08-11T11:08:58+02:00] C05 iteration 0 reviewer spawned for baseline;
  score remains unscored until the exact GAUNTLET RESULT.
- [2026-08-11T11:16:44+02:00] C05 iteration 0 → 90/100 BLOCKED from
  independent reviewer. No code defect was claimed; required live signed-bundle
  provider/PTY/readiness/exit evidence is missing. Active verification task.
- [2026-08-11T12:06:30+02:00] C01 iteration 0 → 93/100 FAIL from independent
  reviewer. Blocking C01-B01: live signed-app startup/onboarding/restore and
  explicit reopen behavior were not exercised; source/tests were otherwise
  strong.
- [2026-08-11T12:06:30+02:00] C02 iteration 0 → 97/100 PASS from independent
  reviewer. No blocking findings; live AppKit Space/fullscreen interaction
  remains a non-blocking unverified check.
- [2026-08-11T12:06:30+02:00] C03 iteration 0 → 90/100 FAIL from independent
  reviewer. Blocking C03-1: didEnter/didExit can reproject cards, proxies and
  overlays multiple times before transition completion; repair and recheck
  required.
- [2026-08-11T12:06:30+02:00] C05 iteration 1 → 80/100 BLOCKED from independent
  reviewer. The static exec handoff is plausible, but signed-bundle provider
  readiness, peer wake, and new-path exit/error/cleanup evidence remain absent.
