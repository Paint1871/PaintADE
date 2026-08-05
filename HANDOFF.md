# PaintADE Handoff

## READ FIRST — aktueller Stand (2026-08-05)

Der aktuelle, kompakte Übergabestand steht in
[`docs/current-state.md`](./docs/current-state.md). Dieses Dokument ist die
operative Quelle für Agenten, die jetzt an PaintADE weiterarbeiten.

Die wichtigsten Änderungen gegenüber den älteren Abschnitten dieser Datei:

- Der normale MCP-Vertrag ist **peer-first und rollenneutral**. Kein Agent muss
  zum Orchestrator gemacht werden. `paintade_spawn`/`paintade peer_spawn`,
  `paintade_send`/`peer_send`, Pull-Inbox und scoped Memory bilden den aktuellen
  Kollaborationspfad.
- `paintade_inbox` im MCP-Pfad liest ungelesene Peer-Nachrichten einmalig
  (Standard 20, Maximum 50). Historie wird mit `paintade_get_message` gelesen;
  Wake-ups sind keine Zustellung.
- Der Grok-Realtime-Voice-Agent ist nativ über die vorhandene
  `~/.grok/auth.json`-OAuth-Sitzung angebunden. Er kann Agenten öffnen,
  schließen (mit Confirmation), Nachrichten senden, die Realtime-Inbox samt
  Reports zusammenfassen und Shared Memory lesen/schreiben.
- PaintADEs Fullscreen-Hintergrundfenster ist der Space-Anker für Agent-Karten
  und Buddy. Delegierte Spawns erben den Workspace, damit sie nicht auf dem
  Main-Monitor landen.
- Der alte Orchestrator-/Board-/Heavy-Run-Pfad bleibt als Kompatibilität im
  Code, ist aber nicht die aktuelle MCP-Produktannahme.

Der Arbeitsstand dieser Übergabe liegt auf `main`; der bestätigte Snapshot wird
auf `release` veröffentlicht. Vor einem Commit immer `git status` prüfen.
Aufgabenbezogene Branches sind kurzlebig und werden nach dem Merge entfernt;
die aktuelle untracked Gauntlet-Datei gehört nicht zu dieser Arbeit.

## Context

You are taking over PaintADE, a local Agent Desktop Environment for controlling cloud-based CLI agents from one **native macOS app**.

The product direction and current implementation are captured in:

- `local-agent-desktop-environment-spec.md`
- `docs/architecture.md`
- `docs/mvp-roadmap.md`
- `docs/current-state.md` (aktuelle operative Wahrheit)

Use `docs/current-state.md` and this top section for current behavior. The
chronological audit entries below are historical evidence, not a second source
of truth; their old test counts and queued recommendations must not be treated
as current.

## Important: Stack Pivot

PaintADE was originally scaffolded with Tauri + React. It has been **ported to native Swift** (Mac-only is a firm constraint). The Tauri/React code has been removed from the repo. The native Swift app in `PaintADE-mac/` is now the only implementation.

Reason for the pivot: the product's identity ("a native desktop with real floating windows, terminals, and voice") is best served by native APIs, and the target users are Mac-only.

## Current Repository

- Local path: `/Users/lennox/Documents/PaintADE`
- GitHub repo: `https://github.com/Paint1871/PaintADE`
- Default branch: `main`
- Repo visibility: private

## What Exists Now

The native desktop shell is working (`PaintADE-mac/`, SwiftPM):

- Full-screen agent desktop: an ambient background window (base + soft glows + faint grid) enters native full-screen as its own Space; agent windows + command bar live in that Space as auxiliary windows. No flicker on 3-finger Space switch.
- Glass treatment: windows and command bar are deliberately low-chrome, translucent dark glass (`NSGlassEffectView` on macOS 26, material fallback below) with a thin rim; `AgentTerminalView` is non-opaque so terminal/window transparency composes over the desktop.
- Freely draggable (title bar) and resizable (bottom-right corner) agent windows with a subtle, VoiceOver-labelled top-right `X` close control; each runs a real PTY shell via SwiftTerm's `LocalProcessTerminalView`. The `X` uses the same confirmation gate as voice/menu close actions; when its provider CLI is absent, the title changes quietly to `cli fehlt` while leaving the shell usable.
- A compact command bar opens the six providers (Codex, Claude, Gemini, Grok, Qwen, OpenCode), plain terminals, projects, and Spotlight; it replaces both the historical icon dock and the temporary agent-chip shelf. Its project, Spotlight, new-window and settings controls are VoiceOver-labelled. The settings gear exposes confirmation modes; explicit **YOLO** persists `confirmMode: "yolo"`, shows a red gear outline, and bypasses today's task/close confirmations after a one-time activation warning.
- Provider CLI auto-launch: opening a provider starts a shell and types the provider's CLI command once the shell is ready (robust to slow `.zshrc`; falls back to a usable shell if the CLI is missing).
- Intentional window arrangement: first launch uses a deterministic layout — one centered window, two side-by-side, one large left + two stacked right for three, 2×2 for four, then a balanced grid. Settings exposes persistent `manual`, `newCards`, and opt-in `automatic` policies; the explicit `Fenster ▸ Fenster automatisch anordnen` command remains available in every mode. **Canvas:** cards now retain canonical world frames, while native windows are a projection through the persisted pan/zoom camera. Scroll over empty desktop space pans cards; pinch magnifies around the workspace center (**28–200%**); the grid follows the same camera; and `Fenster ▸ Canvas zentrieren` (⌘0) resets only navigation while applying the deliberate standard arrangement. Legacy screen-space records migrate losslessly on their next save; world frames adapt to the active display. Saves are debounced during drag/resize.
- **In-app browser:** `BrowserWindowController` is a native `WKWebView` Canvas card, opened from the command-bar `+` menu, `Fenster ▸ Neuer Browser` (⌘B), or Spotlight. It handles HTTP/HTTPS addresses and plain search text, has back/forward/reload gestures, shows load failures, participates in canvas pan/zoom, and persists its URL/title/card geometry without retaining cookies or page content. Browser cards launched by an agent through `paintade` retain only that agent's attribution, never browser contents.
- **Arbeitsübersicht:** the compact `rectangle.3.group` Command-Bar control opens a read-only overview of live agent state, the six most recent local task hand-offs and up to three research cards. It is intentionally a small orientation layer rather than a project-management surface; task source/target/text/state and research attribution are stored in SQLite, while terminal output and web-page contents remain out of persistence.
- Spoken feedback (TTS): opening/closing an agent speaks a short German confirmation via `AVSpeechSynthesizer` (no permissions needed). Restored windows stay silent.
- Agent-control primitives: `focus(name:)`, `sendTask(toName:text:)`, `closeAgent(named:)`, `agents()` on `WindowManager`; a window can write input into its PTY. Names are resolved exact-first, then fuzzy against the *actually open* window names (covers custom names and STT drift); duplicate names get a suffix ("Chase 2") so every window stays addressable.
- Voice input (STT): **push-to-talk by holding the Control key** (0.25 s arm delay, beep confirms, release to send; pressing another key cancels so Ctrl+C keeps working; 60 s safety cap). The Voice menu item (Ctrl+Shift+Cmd+V) toggles a dictation session as an alternative. Transcription runs through **Groq Whisper** (cloud) when a key is configured, with automatic fallback to the on-device `SFSpeechRecognizer` if the network call fails. Distinct spoken error messages for mic-denied / speech-auth-denied / network / nothing-heard. Setup: `PaintADE-mac/VOICE-SETUP.md`. Requires the bundled app + granted mic/speech permissions.
- Spoken feedback (TTS): **Piper** (local, natural) when configured, otherwise `AVSpeechSynthesizer` (de-DE). A Piper runtime failure falls back to the system voice instead of staying silent. All confirmations are German. Persona: butler-light (warm, ≤ 2 sentences — "the butler, not the cook").
- **Natural language + conversation:** the keyword parser (`IntentParser`) understands inflected German verb forms ("sagt", "geben", "reintippen"), polite wrappers ("Kannst du mal …"), recipients anywhere in the sentence ("bei Marshall mal reintippen, dass …"), pronouns ("Sag ihm, er soll …" → focused agent), bare names ("Chase" → focus), cut-off sentences (spoken re-ask), and small talk ("Hallo!" → greeting that teaches the command shape). Name matching is tiered: exact → Levenshtein → Kölner phonetics ("Ski" → Skye). Anything the parser cannot resolve is routed to a **Groq-hosted LLM intent router** (flat JSON contract, normalize-or-reject — hallucinated names can never reach a PTY) which handles novel phrasings and answers conversationally; a one-turn exchange memory + stored cut-off fragments enable two-turn completions.
- **Safety (spec §Sicherheitsmodell, implemented):** `SafetyGate` scans task text before it hits a PTY (`rm`, `git push`, `sudo`, `löschen`, installs, `--force` …) and asks for spoken confirmation ("Das würde «…» in Chases Terminal tippen. Soll ich das wirklich senden?" → "Ja, mach." / "Nein", 20 s TTL); closing an agent always confirms. Negation cancels ("Beende nicht Chase"). `confirmMode` config: dangerous (default) / always / never.
- **Agent awareness (spec §7):** `TerminalRecorder` tees the PTY output (4 KB ring, ANSI-stripped) per window; status answers are real: "Chase arbeitet noch — zuletzt: …", "Skye ist fertig und wartet auf deine Antwort", roll-calls with per-agent state. Optional `awarenessRouting` sends ~200-char output excerpts to the router (off by default); optional `proactiveNotify` volunteers "Chase ist fertig mit der Aufgabe." once per task (off by default).
- **Polish:** barge-in (pressing Control stops the app's speech and drops in-flight router verdicts), self-hearing echo guard (TTS pickup cannot trigger commands), listening indicator pill at the top of the desktop.
- **Task rewrite:** spoken task fragments are reformulated into clean imperatives before hitting the PTY ("über Italien recherchieren" → "Recherchiere über Italien.") via a small Groq model (`qwen/qwen3.6-27b`, owner's choice, preview tier → `openai/gpt-oss-20b` fallback); content-strict prompt, SafetyGate runs on the original, any failure sends the original text; per-target send chains keep task order. Toggle: `taskRewrite`.
- Configuration: `~/Library/Application Support/PaintADE/config.json` (`groqApiKey`, `ttsEngine`, `piperBinary`, `piperModel`, `confirmMode`, `llmRouting`, `intentModel`, `intentModelFallback`, `awarenessRouting`, `proactiveNotify`, `taskRewrite`, `rewriteModel`, `rewriteModelFallback`), loaded by `AppConfig` with a `GROQ_API_KEY` env fallback.
- `.app` bundle: `PaintADE-mac/build_app.sh` assembles a signed `PaintADE.app` with an `Info.plist` carrying the mic/speech usage descriptions (required for STT).
- Headless self-test: `PaintADE --selftest` verifies the parser (incl. the 8 real voice-log utterances), phonetics, SafetyGate, router normalization, echo guard, recorder, fuzzy launcher matching, provider shortcuts, browser navigation/persistence, desktop-command URLs, the orchestration contract (briefing verbs, worker briefing, report format, **task state machine**, **bridge protocol codec + token validation**, **audit log**, **research release**), provider launch readiness + permission modes, SQLite round-trips incl. the **v5 orchestration migration** (stable window ids, task protocol columns, legacy `completed`→`done`), deterministic layouts for 1–9 windows, terminal Return submission, and reversible Canvas world-frame/camera persistence (**307 checks**).

Key files:

- `PaintADE-mac/Package.swift` — SwiftPM manifest (depends on SwiftTerm)
- `PaintADE-mac/build_app.sh` — builds the signed `PaintADE.app` bundle
- `PaintADE-mac/Sources/PaintADE/main.swift` — app bootstrap (+ `--selftest`)
- `PaintADE-mac/Sources/PaintADE/AppDelegate.swift` — window/delegate setup, full-screen, menus, voice wiring
- `PaintADE-mac/Sources/PaintADE/DesktopBackground.swift` — full-screen background window + ambient rendering
- `PaintADE-mac/Sources/PaintADE/CanvasViewport.swift` — persisted camera plus reversible world-frame projection for native cards
- `PaintADE-mac/Sources/PaintADE/BrowserWindowController.swift` — first native `WKWebView` browser canvas card
- `PaintADE-mac/Sources/PaintADE/BrowserNavigation.swift` — safe HTTP/HTTPS address and search resolver
- `PaintADE-mac/Sources/PaintADE/AutoArrangeMode.swift` — persistent/manual/new-card/automatic placement policy
- `PaintADE-mac/Sources/PaintADE/ProviderLaunchReadiness.swift` — pure provider-output gate for queued prompts/tasks
- `PaintADE-mac/Sources/PaintADE/TaskActivity.swift` — durable task hand-off and workspace-overview model
- `PaintADE-mac/Sources/PaintADE/ActivityOverviewPanel.swift` — compact read-only team/task/research overview
- `PaintADE-mac/Sources/PaintADE/OrchestratorSupport.swift` — visible coordinator briefing + PTY environment that exposes the bundled `paintade` client
- `PaintADE-mac/Tools/paintade` — POSIX-sh CLI over the token-protected bridge: 12 verbs, `--json` envelope, exit-code contract 0/1/2
- `PaintADE-mac/Sources/PaintADE/WindowManager.swift` — open/close, automatic window arrangement, persistence, agent-control primitives, project state + flows (create/open/switch/forget, workspace threading)
- `PaintADE-mac/Sources/PaintADE/CommandBarController.swift` — compact bottom command bar (mic state, input field, project/search/+ menus) — replaces DockController
- `PaintADE-mac/Sources/PaintADE/CommandCenterPopup.swift` — compact Spotlight-style launcher (fuzzy search, keyboard nav, stable presentation state, ⌥Space, click-outside/app-switch dismissal)
- `PaintADE-mac/Sources/PaintADE/HotKeyController.swift` — Carbon global hotkey (⌥Space, ⌃⌥⇧K fallback, permission-free)
- `PaintADE-mac/Sources/PaintADE/FuzzyMatcher.swift` — diacritic-folded fuzzy ranking for the launcher
- `PaintADE-mac/Sources/PaintADE/InputDispatch.swift` — InputSource + FeedbackChannel (shared voice/typed seam)
- `PaintADE-mac/Sources/PaintADE/ProviderShortcut.swift` — typed-only exact provider shortcuts ("agy" → Gemini, terminal aliases)
- `PaintADE-mac/Sources/PaintADE/AgentWindowController.swift` — one agent window (chrome + terminal + sendInput)
- `PaintADE-mac/Sources/PaintADE/AgentTerminalView.swift` — terminal that auto-launches the provider CLI
- `PaintADE-mac/Sources/PaintADE/SessionStore.swift` — SQLite persistence for the desktop layout
- `PaintADE-mac/Sources/PaintADE/IntentParser.swift` — natural-language parser: verb tables, two-pass recipient scan, leftmost-connector task slicing, `ParseResult` (intent/smallTalk/incomplete/none); `fuzzyMatch(_:in:)` also used by the window manager
- `PaintADE-mac/Sources/PaintADE/Phonetics.swift` — Kölner Phonetik name resolution ("Ski" → Skye), tiered exact → Levenshtein → phonetic
- `PaintADE-mac/Sources/PaintADE/CannedReplies.swift` — butler-toned replies for small talk + cut-off sentences
- `PaintADE-mac/Sources/PaintADE/SpeechController.swift` — hold-Control push-to-talk capture (session state machine) + STT dispatch (Groq, local fallback)
- `PaintADE-mac/Sources/PaintADE/GroqTranscriber.swift` — cloud STT via Groq's OpenAI-compatible Whisper endpoint (prompt-conditioned)
- `PaintADE-mac/Sources/PaintADE/GroqChat.swift` — Groq chat-completions client for the intent router
- `PaintADE-mac/Sources/PaintADE/IntentRouter.swift` — LLM router: system prompt + flat JSON contract + normalize-or-reject + model fallback
- `PaintADE-mac/Sources/PaintADE/TaskRewriter.swift` — task-fragment → clean imperative before PTY typing (small Groq model, fidelity fallback)
- `PaintADE-mac/Sources/PaintADE/SafetyGate.swift` — dangerous-text classification + yes/no confirmation matching
- `PaintADE-mac/Sources/PaintADE/TerminalRecorder.swift` — per-window PTY output ring buffer + busy/waiting/idle heuristic
- `PaintADE-mac/Sources/PaintADE/ListenIndicator.swift` — floating "🎙 Hört zu …" pill
- `PaintADE-mac/Sources/PaintADE/PiperSpeech.swift` — local neural TTS via the Piper CLI
- `PaintADE-mac/Sources/PaintADE/VoiceCoordinator.swift` — transcript -> (echo guard) -> parser -> router -> (SafetyGate confirmation) -> action -> spoken reply; barge-in; proactive completion watcher
- `PaintADE-mac/Sources/PaintADE/SpeechFeedback.swift` — spoken confirmations (Piper with system-voice fallback), interrupt, `EchoGuard`
- `PaintADE-mac/Sources/PaintADE/AppConfig.swift` — config.json loader (all keys, see above)
- `PaintADE-mac/VOICE-SETUP.md` — Groq + Piper + router + safety setup guide (German)
- `docs/intent-router-llm-design.md` — full router design doc (JSON schema, system prompt, written during the design panel)
- `PaintADE-mac/Sources/PaintADE/BridgeServer.swift` — token-protected request/response bridge (pure `BridgeProtocol` codec + atomic-file transport), session.json capability token
- `PaintADE-mac/Sources/PaintADE/AgentProtocol.swift` — stable agent ids, launch states (created/ready/failed), launch results
- `PaintADE-mac/Sources/PaintADE/TaskActivity.swift` — task records with protocol fields + `TaskTransitions` state table
- `PaintADE-mac/Sources/PaintADE/OrchestratorSupport.swift` — dynamic orchestrator contract + `WorkerBriefing` payload + PTY env (token/agent id injection)
- `PaintADE-mac/Sources/PaintADE/AuditLog.swift` — content-free audit events + append-only jsonl recorder
- `PaintADE-mac/Sources/PaintADE/ResearchRelease.swift` / `ResearchReleasePanel.swift` — explicit user-controlled browser research release
- `PaintADE-mac/Tools/paintade` — POSIX-sh CLI: 12 verbs over the bridge, `--json` envelope, exit-code contract
- `PaintADE-mac/Sources/PaintADE/SelfTest.swift` — headless tests (307 checks)
- `PaintADE-mac/Sources/PaintADE/Theme.swift` — colors, accents, provider definitions, glass helper
- `PaintADE-mac/Sources/PaintADE/Windows.swift` — window/title-bar/resize-handle views

## Verified Commands

```bash
cd PaintADE-mac
swift build                    # compiles (debug)
swift build -c release         # release build
swift run                      # builds + launches the app (enters full-screen)
swift run PaintADE --selftest  # headless protocol/parser/persistence/CLI-integration tests (307 checks)
./build_app.sh                 # builds the signed PaintADE.app bundle (needed for voice input)
./PaintADE.app/Contents/MacOS/PaintADE --selftest  # bundle self-test
open PaintADE.app              # launch the bundle (prompts for mic/speech permission on first dictation)

# CLI against the running app (from any terminal = USER context via
# session.json; inside provider cards the per-card AGENT token is injected):
Tools/paintade agents                      # open agents with ids + states
Tools/paintade agent claude Lead "Aufgabe" --expect "kurzer Bericht"
Tools/paintade task <agent-id> "Aufgabe" --expect "kurzer Bericht"
Tools/paintade tasks                       # task list with states
Tools/paintade status <id>                 # task / agent / research card
Tools/paintade ack <task-id>
Tools/paintade report <task-id> done "Ergebnis" --next "danach prüfen"
Tools/paintade block <task-id> "Grund" --next "Freigabe nötig"
Tools/paintade retry <task-id>             # re-send blocked/failed tasks
Tools/paintade cancel <task-id>
Tools/paintade --json agents               # full response envelope
```

## Known Environment

- macOS 26.5 (arm64)
- Swift 6.3.3 (Apple)
- Xcode 26.6
- SwiftTerm resolved at 1.15.0

## Provider Commands

The command bar launches these CLI commands (edit in `Theme.swift`):

| Provider | Command |
| --- | --- |
| Codex | `codex` |
| Claude | `claude` |
| Gemini | `agy` (intentional — the owner's Gemini CLI alias, *not* a typo) |
| Grok | `grok` |
| Qwen | `qwen` |
| OpenCode | `opencode` |

## Suggested Next Steps

- **Groq model migration (done 2026-08-01):** defaults are now `intentModel: openai/gpt-oss-120b` and `intentModelFallback: openai/gpt-oss-20b` (survives the 2026-08-16 llama sunset). Existing `config.json` values still win if set — clear or update a stale `llama-3.3-70b-versatile` entry before that date.
- **Piper install (owner planned it):** `pip install piper-tts`, download the Thorsten voice (VOICE-SETUP §3), then set `piperBinary`/`piperModel` in config for the natural butler voice.
- **English support** is deferred by decision: STT is pinned to `de-DE` (Groq `language: "de"`), all replies German; the parser understands English phrasings already. Add a language/locale config knob when English becomes a requirement.
- **Global hotkey** that works when PaintADE is not frontmost (needs Accessibility permission) — hold-to-talk currently requires the app to be active; deactivation cancels an in-progress session.
- **nameAliases config** (e.g. `{"ski": "Skye"}`) to pin the owner's personal misrecognitions — the first candidate beyond phonetics.
- **Layout engine:** automatic layouts are implemented; voice layout commands (spec §6, "Mach Chase links groß") are still missing — `parse("Mach Chase links gross")` deliberately returns nil today.
- Wake word; a menu toggle to mute spoken feedback; design polish (background image, glass tuning); local-only telemetry of `.none` results to drive parser/prompt tuning.
- Conversational memory beyond one turn (rolling ≤12 turns + compacted summary) — only if the one-turn `lastExchange` proves insufficient in real use.

## Recent Changes (post-handoff bugfix round)

- **Final review round (commit 66c7b05):** 31 findings from the final adversarial review (4 lenses + per-finding refutation) closed: suspended runs symmetric with paused in the runtime machinery (no wall-clock billing, no watchdog-fail while awaiting resume); run-aware retention (gate evidence never pruned); derived writes respect the transition table; explicit block survives recompute until trail evidence resolves it; G8 enforces the table; `--new` is a consuming cursor; event kinds filter in SQL; `paintade run decisions` returns answer text (user + own orchestrator only); numeric depth ceiling enforced; resume in one façade with relaunch-vs-pause recovery notices; retry re-sends the full briefing; delivery revalidates run membership; priority nudge pierces exhaustion once; Y/n veto breadth; count-aware clustering. Self-test: **395 checks**, all passing; live-verified end-to-end.
- **Multi-agent orchestration round (commits b8f6d2f..f07862a):** PaintADE became an autonomous team workspace on top of the hardened bridge:
  - *Run model:* runs with goal/plan/status/times/synthesis; statuses planning/running/waiting/blocked/paused/suspended + terminals; status is APP-DERIVED from facts (recompute on every mutation; paused/suspended never recomputed); start is user-only, pause/resume user-only, decisions answerable by the user ONLY (anti-self-approval)
  - *Event trail:* append-only run_events (AUTOINCREMENT = --since cursor): task lifecycle, decisions, limit hits, nudges, releases, status flips — content-free pointers; report content via status/tasks under the read ACL
  - *Wire:* one `.run` bridge verb family (start/list/status/events/plan/ask/ask-cancel/decide/complete/failed/blocked/pause/resume/cancel/release-list) + --run/--after/--optional flags; completion gate G1–G8 verifies PROVENANCE not truth (invented source ids refused; empty sections must be visibly claimed; done needs a real result)
  - *Reactivity:* run briefing typed at start (pull contract + exact limits + completion contract); the NudgeGate is the ONLY uninvited typing (news + provably quiet terminal + interval/epoch/hour caps + absolute Y/n veto); exhaustion escalates once to the human; answered decisions arm one priority nudge; any orchestrator bridge request resets the epoch
  - *Limits:* hard, app-enforced in the handler tick (maxActiveRuns=1, workers/parallel/tasks, per-task+total retries binding agents, global spawn ceiling 12, binary in-run depth + numeric global depth, runtime on unpaused seconds, event overflow 1000, stall timeout)
  - *Lifecycle:* coordinator card loss blocks the run (B3) + coordinator-lost audit; re-election rebinds; relaunch suspends actives (paused survives); resume types the recovery notice listing interrupted tasks
  - *Canvas:* Run-Übersicht panel (top-left) with controls/plans/tasks/reports/decisions/releases/synthesis; run edges under the cards (active/blocked/done/research); title badges "R<n>·k"; explicit "Run gruppieren" clustering (non-overlapping zones, camera untouched)
  - *Readiness:* precise provider detail (starting/cli-missing/login-needed/awaiting-input/ready) parallel to the pinned launch states; capability tables per provider pinned against the launched commands
  - *Security docs:* docs/runs.md — authority matrix per verb, honest same-user boundary (no hard isolation claimed), isolation architecture path (sandbox-exec / separate uids / XPC-mediated rights), pause/resume/cancel semantics
  - Self-test: 384 → **395 checks** (run transitions, RunACL matrix, RunCenter behavior, relaunch matrix, nudge gate incl. priority/veto, briefings, geometry/cluster, research association). All phases live-verified end-to-end.
- **Security/protocol hardening round (commits 9218035 → bdb66d9):** four review findings closed, each with tests and live verification:
  - *Finding #1 (critical):* legacy `paintade://` URL commands no longer execute — `URLBridgePolicy` refuses every stateful command (agent/task/browser/focus, no exceptions), audits `url.rejected`, and answers with spoken German pointing at the CLI. Scheme stays registered (anti-squatting), `DesktopCommand.parse` stays pure recognition. The old `dispatchExternalTask` URL sink is deleted. User-visible change: the retired URL path used fuzzy name resolution; the bridge uses exact id-or-name.
  - *Finding #2 (high):* forge-proof capability separation — identity is resolved server-side from the presented secret (`CallerAuthority`: user/agent/none). Provider cards carry per-card AGENT tokens (SHA256-keyed in-memory registry, unrecoverable from server state); the USER capability lives only in `session.json` and in NO env; plain terminals carry no identity vars (user-equivalent). The `mayReportOn` "no identity = full rights" rule is inverted: `.none` denies everything, agents reach only their own tasks unless the registry says orchestrator (app-controlled role), claimed `agentID` is advisory only with `bridge.identity-mismatch` spoof detection. The CLI never falls through to `session.json` in agent context — stripping env vars fails hard instead of escalating. Env labels `PAINTADE_AGENT_ID/NAME` are display-only. Documented residual: a determined same-user process can read `session.json` → user rights (that process already has the user's powers); Keychain/daemon alternatives were evaluated and rejected (prompts/extra install).
  - *Finding #3 (high):* the CLI expresses the full contract — `--expect "<text>"` (agent/task) and `--next "<text>"` (report/block), position-independent, never leaking into task/result text; help, README, HANDOFF, and the orchestrator/worker briefings now show the exact syntax.
  - *Finding #4 (medium):* bridge directories 0700 (explicit chmod defeats any umask), `session.json` and temp files created 0600 via open(2)+fchmod before any content is written, fail-closed when restriction fails (session not published → external calls fail cleanly). No silent ignoring — every failure logs with a SECURITY prefix.
  - Latent bug fixed: on case-insensitive volumes an unbundled run resolved the `paintade` client to the PaintADE app binary itself (`helperDirectory`).
  - Self-test: 256 → **307 checks** (capability authority matrix, ACL inversion = the escalation pin, spoof/revocation/rotation, env tiers, permissions modes, Process-based CLI integration running the real shell client). Verified live against the bundle: plain-card env carries no identity vars, fake tokens refused, user rights intact, --expect/--next persisted, resolved principals in audit.


- **Multi-agent orchestration (commits b8f6d2f → this round):** PaintADE grew from a delegation bridge into an orchestration system, phase by phase (each built, self-tested and committed separately):
  - *Protocol & bridge:* stable UUIDs for agents (persisted with the layout, schema v5) and tasks; agent launch states created/ready/failed observed from the terminal; the fire-and-forget `paintade://` URL calls were replaced by a **token-protected request/response bridge** — atomic files under `~/Library/Application Support/PaintADE/bridge/` (inbox/outbox, tmp+rename), a per-launch 32-byte capability token in a 0600 `session.json`, injected into every spawned PTY (`PAINTADE_TOKEN`, `PAINTADE_AGENT_ID`). The CLI gets real ids/names/states back; exit codes 0/1/2 are contractual. The URL scheme stays registered for compatibility; since the security-hardening round every stateful URL command is REFUSED and audited (`url.rejected`) — unauthenticated `open paintade://…` calls can no longer spawn agents, deliver tasks, open browsers or shift focus (pinned by regression tests). Trust boundary (documented): the user login session — the token stops other users and stale launches, not a malicious same-user process with file access.
  - *Orchestrator/worker contract:* the orchestrator prompt is now a working contract built with the live team (ids included): decompose, delegate with expected outputs, exact-id addressing (unique prefixes from 8 chars), verify before merging, **never invent results**. Agent-to-agent deliveries prepend a `WorkerBriefing` block (task id, parent, expected output, exact ack/report/block commands); human-given tasks stay protocol-noise free. Report format done | blocked | failed + result + next_step; a done without result is refused; ACK/retry (with counter + "Retry N" payload)/cancel are real `TaskTransitions` — the single choke point all transitions pass through.
  - *CLI:* twelve verbs (`agent`, `task`, `agents`, `tasks`, `status`, `ack`, `report`, `block`, `retry`, `cancel`, `browser`, `focus`) with `--json` envelope mode. Note: osascript's JXA `console.log` writes to stderr — the CLI prints via NSFileHandle to stdout explicitly.
  - *Controlled browser research:* cards carry stable research ids (`paintade status <researchID>` works); page content reaches agents only via the explicit user release dialog (paperplane button: target agent, optional validated task reference, editable summary prefilled with public metadata). `ResearchRelease.payload` is the whole content path — no DOM/JS, no cookies.
  - *Security/YOLO:* App-YOLO (`confirmMode`, app confirmations) and provider-YOLO (`agentPermissionMode`, CLI flags for new windows only, Codex badged `YOLO · UNSANDBOXED`) are strictly separate settings; bridge-delivered dangerous tasks still hit the confirmation gate. A content-free **audit trail** (`audit.jsonl`: who/what/target/outcome/time — never task text) logs every bridge call incl. **rejected attempts**, lifecycle events, releases and YOLO toggles; the newest events render in the Arbeitsübersicht, which also shows agent launch states and task reports/blockers.
  - Self-test coverage: 211 → **256 checks** (protocol state machine, bridge codec + token rules, v5 migration, worker briefing, research release, audit log). All phases verified live against the running app (spawn/ids, full ack→block→retry→report lifecycle, invalid-token rejection, research status, audit lines).


- **Desktop Command Center refinement (historical branch `codex/desktop-command-center`, PR #7):**
  - Reduced the visual chrome to match the terminal-first reference: lower glass alpha, a 28pt window title bar, true terminal transparency, a quiet top-right close `X`, and no decorative traffic-light/zoom controls.
  - Replaced the tall command-bar-plus-chip-shelf composition with a 600×34 flat toolbar: mic, typed input, project switcher, Spotlight button, and provider `+` menu. Agent focus remains available in the launcher and through the window title/accent.
  - Rebuilt Spotlight as a compact 560pt key panel (40pt search row, up to six 38pt results, one line per result). It has a low-key selection marker instead of large cards and remains visible independently of an empty/non-empty query.
  - Fixed the `⌥Space` visibility race: it was registered both globally and as a local menu equivalent, so one shortcut press could toggle the launcher twice. Carbon now owns the shortcut; the menu merely displays the registered combination. `isPresented` rather than transient `NSWindow.isVisible` drives the presentation state.
  - Added automatic layout on agent-window open/close plus `Fenster ▸ Fenster automatisch anordnen` for manual reapplication.

- **Audit hardening — follow-up after PR #7:**
  - The title-bar `X` now goes through the existing close-confirmation policy instead of terminating a CLI immediately; custom button controls are labelled for VoiceOver.
  - Spotlight now dismisses predictably on click outside or app switch, while preserving keyboard input inside the panel. Its command bar and all arranged agent windows resolve their screen from the PaintADE workspace, so a multi-monitor setup no longer sends floating UI back to the primary display.
  - Removed the now-dead agent-chip/dock paths and legacy traffic-light theme tokens. The layout algorithm is a pure `WindowLayout` type with self-tests for 1–9 windows; latest verification: `swift build` and `swift run PaintADE --selftest` → **156 passed, 0 failed**.
  - Rebuild the distributable after source changes with `cd PaintADE-mac && ./build_app.sh`; verify the direct executable with `./PaintADE.app/Contents/MacOS/PaintADE`.

- **Interaction polish — post-audit follow-up:**
  - Task delivery now ends in a terminal carriage return (`\r`) rather than a line-feed. This makes a task submitted by voice or the command bar actually execute in interactive CLIs such as Gemini, rather than only appearing in their prompt editor.
  - The bottom command field has a vertically centred text cell. Window title bars use a compact provider dot, typed name/provider hierarchy, and a restrained divider; the CLI-missing state stays prominent without turning the whole title red.

- **Canvas foundation — settings first:**
  - The dock now includes a settings gear with `dangerous` (default), `always`, and `yolo` confirmation modes. Changing it persists to `config.json` and updates `VoiceCoordinator` immediately; leaving YOLO returns to normal confirmation behavior immediately. Future browser and orchestrator tools must route external side effects through the same mode rather than creating a second approval mechanism.

- **Canvas foundation — native-window bridge:**
  - Existing terminal sessions stay as stable native windows while `CanvasViewport` turns them into a shared navigable workspace: every card has a canonical world frame, projected through the camera to the active display. Empty-space scroll pans the team, pinch magnifies around the visible-frame center (**28–200%**), and the low-contrast grid moves/scales in sync. `⌘0` re-centres with a deterministic layout. Legacy display frames and v3 browser records are migrated safely; offset/zoom and world frames persist. Current self-test coverage is **198 passed, 0 failed**.

- **Canvas camera correction:**
  - Opening or closing an agent/browser no longer invokes auto-layout. New cards spawn in the visible canvas center at the current zoom, while first-launch and the explicit arrange command use the deterministic world layout projected through the existing camera. This prevents a far-zoomed overview from snapping back to full-screen card sizes; viewport lower bound is covered by the current **198 passed, 0 failed** self-test.

- **Orchestration bridge — first vertical slice:**
  - The legacy `paintade://` URL entry remains registered but is recognition-only: `DesktopCommand` still parses/validates URLs (pure, tested), while `URLBridgePolicy` refuses every stateful command — the handler audits `url.rejected` and answers with spoken German pointing to the `paintade` CLI. All control traffic goes through the token-protected bridge; the old `dispatchExternalTask` URL sink was removed.

- **Orchestrator role + friendly client:**
  - Every provider shell now inherits the bundled `paintade` executable in `PATH`; it maps `agent`, `task`, `browser`, and `focus` to the local bridge while escaping query values with macOS's built-in JXA. The compact `person.3` button in a non-terminal card's title bar — or `Fenster ▸ Aktuellen Agenten als Orchestrator umschalten` — elects exactly one persisted coordinator. That CLI receives a visible first briefing with concrete command examples and limits, rather than being expected to discover URLs. The role is highlighted in the card title and Spotlight. Plain terminals cannot receive it. The client is executable in both the bundled app and the source tree; its local calls retain a trusted open-card source for the activity overview. Current self-test coverage is **198 passed, 0 failed**. The follow-up is a richer visual task/activity graph.

- **Browser canvas card — first vertical slice (historical baseline; persistence is implemented above):**
  - `BrowserWindowController` wraps a native `WKWebView` in the shared card chrome: address entry, back/forward, reload, page title and a clean close control. It opens from `+`, Spotlight, ⌘B, typed `Browser`, or voice („Öffne einen Browser“); it follows Canvas pan/zoom. The current implementation persists URL/title/geometry plus trusted agent attribution, while intentionally excluding cookies and page content; a future controlled reader/summarizer remains deliberately out of scope.

- **Command Center round — bar + Spotlight launcher + typed pipeline + projects (historical baseline, superseded visually by the refinement above):**
  - Command bar replaces the icon dock (DockController + ListenIndicator deleted): glass capsule (620×44, tint 0.38) with mic status (idle symbol → red dot + 1.4s pulse ring while listening), transcript/input field (placeholder = last transcript, cursor-colored caret, ↑/↓ recall ring of 20), project trigger + "+" provider menu (popping upward), and agent chips above (click = focus, right-click = confirm-gated close, focused chip accented, +N overflow). Panel keys only when the field needs it (becomesKeyOnlyIfNeeded); container hitTest passes through outside capsule/chips.
  - Spotlight launcher (CommandCenterPopup): borderless key-capable panel at 20% screen height, glass tint 0.45, fuzzy search (FuzzyMatcher: diacritic-folded, word-boundary scored) over agents > providers+Terminal > projects > actions; ↑↓/Enter/Esc/Tab, ⌘Enter dispatches raw query, top-pinned resize, scale+fade show, restores the previously frontmost app on dismiss.
  - Global hotkey (HotKeyController): Carbon RegisterEventHotKey via @_silgen_name (macOS 26 SDK removed the declarations; six-arg form with GetEventDispatcherTarget is load-bearing — the 4-arg form segfaults on Tahoe), ⌥Space default with ⌃⌥⇧K fallback, no Accessibility permission needed.
  - Shared dispatch (InputDispatch/VoiceCoordinator): voice AND typed input run one pipeline — pending-gate answer first (typed "ja" confirms), IntentParser, typed-only exact provider shortcuts (ProviderShortcut: "agy"→Gemini via command, terminal aliases), LLM router (Context.source; typed answers are written-for-a-reader), then voice speakBack / typed chat-fallback to lastFocused. TaskRewriter runs only for voice; SafetyGate covers typed input identically; typed negation phrases added ("ja, mach es nicht" → .no).
  - Plain terminals: Provider.command optional, Provider.plainTerminal deliberately OUTSIDE `providers` (parser/STT must not learn "Terminal"); launch fires onLaunchSent unconditionally (no stranded input queue); "Terminal"/"Terminal 2" naming outside the Paw Patrol pool; Fenster ▸ Neues Terminal (⌘T).
  - Projects: SQLite projects/meta tables + windows.workspace column (migration via PRAGMA user_version, idempotent column check; workspace bound NULL never empty); WindowManager project flows (create under ~/Documents/PaintADE-Projekte with case-insensitive conflict suffix, open-existing with symlink-resolved + NFD-normalized paths, switch affects only new windows, forget never touches disk); cwd flows into AgentWindowController.launch with missing-folder fallback to home; status answers name the project.
  - Self-test: 126 checks (was 119) incl. workspace round-trip, migration idempotency, FuzzyMatcher, provider shortcuts, typed negations.
- **Design round — Liquid Glass + wallpaper + Mac dock (historical baseline, superseded visually by the refinement above):**
  - Wallpaper: any photo becomes the desktop (View menu "Hintergrundbild wählen…"/"Hintergrundbild entfernen" or drag & drop). Copied to `~/Library/Application Support/PaintADE/backgrounds/background.<ext>` (only the filename is persisted — panel entitlements don't survive relaunch); decoded off-main (EXIF-aware, pixel-capped) and composited with a baked legibility treatment (flat black 0.42 scrim + 0.55→0.22 bottom-weighted gradient + 0.25 vignette); 0.35s crossfade; re-baked (debounced) on resize/display move; stale config keys auto-cleared; silent gradient fallback + transient note pill on failure. Config: `backgroundImage`, `backgroundScrim` (0.30–0.60).
  - Liquid Glass: `Theme.makeGlass` returns a `GlassSurface` — real `NSGlassEffectView` (cornerRadius/tintColor/contentView) on macOS 26, `.hudWindow/.behindWindow` material below, both with a 1px inner rim (white 0.30 top → 0.10 body) and outer hairline; Reduce Transparency → opaque anthracite. Caller subviews are routed into the glass content (legacy `addSubview` contract preserved). Alphas: card 0.26, dock 0.30, pill 0.50.
  - Windows: corner radius 18, hand-drawn traffic lights (close red → close, amber decorative, green → zoom frame toggle) with hover glyphs + inactive state, provider identity moved from the 8pt dot to accent-tinted title text, terminal readability = well@0.85 + a plain bg@0.6 scrim between glass and terminal (kills scroll shimmer over photos), 0.35s fade-in on open, resize grip white@0.75 with black shadow pass.
  - Dock: capsule shelf (338×74 + 20pt headroom, y = visibleFrame.minY + 8), icons float on glass (no tiles) at 23pt accent-tinted SF Symbols, cosine magnification (R=114pt, peak 1.62, lift + shadow, driven directly from mouseMoved — no per-event animation), hover tooltip label panel (.popUpMenu, 0.4s dwell), 4pt accent running dots with shadow + 0.2s fade. Contracts preserved: `refreshIndicators(openIDs:)`, nonactivating, never activates the app on click.
  - Self-test: 111 checks green (visual changes are not covered by the headless test — verify by eye).
- **Voice overhaul round 3 — five phases (design panel: 3 architects + 3 judges; all decisions owner-approved):**
  - **Phase 0 — natural language, no LLM:** German verb-family trigger tables (sagen/schicken/geben/tippen incl. separable "rein|ein|los + tippen"), two-pass recipient scan (recipients now stand anywhere, incl. before the verb: "bei Marshall mal reintippen", "die Aufgabe geben"), leftmost-connector task slicing ("dass" beats "soll"), cleanup pipeline (leading pronouns/fillers; "zu" only before infinitives so "zu Hause" survives; trailing prepositions only in the between-span so "hör zu"/"fang … an" survive), Kölner phonetics for names ("Ski"→Skye), `ParseResult` with `.incomplete` (cut-off sentences get a re-ask) and `.smallTalk` (butler-toned canned replies; greetings teach the command shape), declarative "gibt" no longer parses as a task.
  - **Phase 1 — SafetyGate (spec §Sicherheitsmodell):** spoken confirmations before dangerous task text and before closing agents; whole-utterance yes/no matching ("James Bond suchen" never confirms); negation guard; `confirmMode` config (dangerous/always/never).
  - **Phase 2 — LLM intent router (conversation layer):** parser misses route to Groq chat (`response_format: json_object`, flat 7-key schema, temperature 0); `normalize` re-resolves targets through fuzzy matching (hallucinated names → spoken clarification, never a PTY write); model fallback chain for the Aug-2026 llama sunset; `llmRouting` kill switch; one-turn `lastExchange` + stored cut-off fragments for two-turn completions.
  - **Phase 3 — agent awareness (spec §7):** `TerminalRecorder` tees `dataReceived` (4 KB ring, ANSI-stripped, grapheme-aware line splitting); busy/waiting/idle heuristic; status answers quote the last output line ("arbeitet noch — zuletzt: …", "wartet auf deine Antwort"); opt-in `awarenessRouting` (output excerpts to the router) and `proactiveNotify` ("Chase ist fertig mit der Aufgabe", once per task).
  - **Phase 4 — polish:** barge-in (Control press interrupts TTS + drops stale routes/confirmations), `EchoGuard` (TTS self-pickup cannot trigger commands), Piper `stopPlayback`, docs + config surface completed.
  - Self-test: 108 checks (was 61), including the 8 real voice-log utterances as goldens.
- **Voice rework round 2 (after real-world testing exposed failures):**
  - Root causes fixed: the ⌃⇧⌘V chord (and any key press) could silently kill a recording and make the keyboard unable to end dictation — the session state machine now strictly separates hold sessions from menu sessions (`SpeechController.Session`: none/preRoll/listening/menu); key/chord cancellation only applies while Control is actually held; menu sessions end via menu item or Esc only.
  - First-word clipping removed: recording now starts *immediately* on Control press (silent pre-roll); the beep/indicator at +0.25 s marks commitment; releases before that are silent no-ops; a 0.3 s tail after release preserves the final syllable.
  - STT accuracy: Groq Whisper gets prompt conditioning (agent names + providers + a German prior-transcript sentence) and `temperature 0`; the Apple fallback sets `taskHint = .confirmation`, `contextualStrings`, `addsPunctuation = false`.
  - Parser: bare names focus ("Chase" → focus Chase), custom/open window names are parseable via `knownNames`, "Schick das gleiche Briefing an Skye" works (forward name scan + between-span task), pronouns address the focused agent ("Sag ihm, er soll …" → `.sendTaskToFocused` + `WindowManager.lastFocused`), more phrasings (Vordergrund, Fokus auf, zeig mir alle, welche Agents laufen, gated "mach"), fixed the live "Bring zum Desktop" → Zuma misfire via stop words.
  - Feedback: parse failures now speak back what was heard; a floating "🎙 Hört zu …" pill shows listening state on the desktop.
  - Self-test: 48 checks (was 31).
  - Hardening round after an adversarial review (28 findings, all fixed): commit (beep/indicator) only once the mic is actually live (no false promises during the first-run permission prompt, which can no longer silently swallow a dictation); session-generation tokens prevent double `installTap` crashes and stale transcripts executing late commands; Esc is swallowed so cancelling dictation does not interrupt a running agent CLI; releasing Control is no longer required to end a session the app can't observe (deactivation cancels); rapid back-to-back dictation across the release tail works; `lastFocused` tracks mouse focus (`windowDidBecomeKey`) and layout restore; parser precision fixes (separable verb prefixes "hör zu"/"fang … an" survive, "er sollte" no longer sliced, whole-word ranges, "Das rockt" no longer focuses Rocky, "Starte Chase" focuses the open window, custom names colliding with command words stay addressable, prompt-echo hallucination filter). Self-test now 61 checks.
- Push-to-talk reworked: hold-Control instead of the four-key toggle (toggle remains as menu fallback); chord/Esc cancel; 60 s recording cap; stop cue; listening state shown in the Voice menu.
- STT: Groq network failures now fall back to on-device recognition; distinct spoken errors (mic/speech-auth/network/no-speech) instead of one generic sentence.
- TTS: Piper runtime failures fall back to the system voice instead of dropping the utterance.
- Name resolution: exact, then fuzzy against the actually open window names (custom names work now); duplicate names are suffixed; with exactly one open agent, a mismatched name falls back to it.
- Parser: provider ids/labels matched as whole words only; "wie ist" status phrasing fixed (was dead code).
- `WindowManager.sendTask` buffers input until the provider CLI launch command has been sent, so an early task can no longer land in the raw login shell.
- `SessionStore`: saves run inside a transaction (a crash mid-save can no longer wipe the layout); failures are logged (`[Store]`) instead of being silent; restored windows are clamped to the minimum size.
- Docs synced: README (shipped features, bundle run path, doc links), VOICE-SETUP (new PTT flow + runtime fallbacks), this handoff.

## Product Decisions Already Made

- Mac-only, native Swift.
- The LLMs remain cloud-based through their existing CLIs.
- The app is the control layer: windows, sessions, layouts, voice, confirmations, local state.
- Multi-agent orchestration stays lightweight at first.
- The first magic moment is voice-controlled named CLI sessions with spoken feedback.
- German-first for voice (STT locale, spoken feedback); English support is deferred.
- `agy` is the intended Gemini CLI command (owner's alias).
- Persona: butler-light (warm, functional, ≤ 2 sentences, no character name).
- Safety: close always confirms; dangerous task text confirms (`confirmMode` default "dangerous").
- LLM routing is ON by default when a Groq key is configured; terminal output stays local unless `awarenessRouting` is opted in.

## Repo Hygiene

Ignored (see `.gitignore`): SwiftPM build artifacts (`.build/`, `.swiftpm/`), `.DS_Store`, local env, app state DBs, IDE files.

## Quality loop — 2026-07-28 (commit `1d0892f`, pushed)

### Changed

- **Canvas/spawn stability:** agent- or agent-opened-browser cards no longer call `activateApp()` while the user is in another app. They stay in the existing PaintADE Space without stealing focus. `WorkspaceFrameResolver` retains the last real workspace frame during AppKit's short nil-screen/full-screen transition; `WindowManager` no longer falls back to `NSScreen.main` for a late spawn.
- **Workspace boundary:** a delegated worker inherits its delegating agent's stored workspace. The currently selected project is used only for user-originated cards.
- **Delivery honesty:** provider banners and command echoes no longer release queued task input. `ProviderLaunchReadiness` requires an interactive CLI prompt; queued task ids fail after 30 seconds as `failed` with an explicit non-delivery reason, rather than being pasted into a shell/banner or left silently assigned. `assigned` now displays as `In Zustellung`; only `ack` is a worker receipt confirmation.
- **Browser artifacts:** the MCP browser tool requires `task_id`; AppDelegate checks the task ACL and persists only its task/run ids on the browser card. `browser_cards` schema is now v7 (`task_id`, `run_id`); no page body/cookies/summary are stored.

### Verification

- Debug: `swift build` ✓
- Selftest: `swift run PaintADE --selftest` ✓ **400 passed, 0 failed**
- Added tests for cached non-primary workspace frames, non-activating agent/browser presentation, workspace inheritance, prompt-vs-banner readiness, and browser task/run persistence.

### Independent review snapshot

Before this loop: A 54, B 41, C 61, D 76, E 58, F 84, G 72. The reviewer confirmed no `NSWorkspace`/Finder/Safari launching in app code, but requested real GUI/provider E2E proof. Scores are not yet re-reviewed after the above fixes; do not claim the >=95 goal is reached.

### Remaining precise next steps

1. Run an actual fresh-bundle, multi-display/deactivation spawn scenario with a real Gemini worker and verify no focus/Space jump.
2. Verify `agy --prompt-interactive` accepts an initial worker briefing in the real logged-in CLI and emits the mandatory `ack` before the 90-second receipt deadline; verify `done`/`failed`/`blocked` also settle that deadline.
3. Re-review the now-bound browser release dialog and MCP behavior, then continue with visual/UX evaluation rather than relying on headless tests.

### Follow-up receipt/artifact hardening (commit `cfe2e71`; focus follow-up `db3b61c`)

- Gemini launch-time tasks now have a separate **90-second receipt deadline**. They settle only on `ack`, `done`, `failed`, `blocked`, or cancellation; otherwise the assigned task becomes `failed` with an explicit non-receipt reason. The worker briefing requests `paintade ack <task-id>` first, and bridge spawn replies say that worker confirmation is still pending.
- A browser card already bound to a task now displays that task id read-only in the release panel. Both the panel path and `releaseResearch` reject a task/run mismatch, so a release cannot detach an artifact from its originating task/run.
- Background worker spawns also preserve `lastFocused`, so a worker that never received visual focus cannot become the target of a later pronoun command or automatic lead selection.
- Verification after this follow-up: `swift build`, `swift run PaintADE --selftest`, and the fresh `PaintADE.app` selftest ✓ **402 passed, 0 failed**.

### Follow-up run-affinity repair (committed in 91dfd30, pushed)

- **Fixed a verified release-path bug:** a browser card retained its `runID`, but the task created when the user released its summary was delivered without that `runID`. The release event itself was therefore in the run while the worker task was not, allowing the result to disappear from the run timeline/completion evidence. `ResearchRelease.deliveryRunID` now derives one value in this strict order: browser-card run → referenced-task run (legacy cards) → current active user run. That same value is passed both to `deliverTask` and `recordRelease`.
- **Acceptance checks:** bound cards beat a conflicting task/active run; legacy cards inherit their referenced task run; an unbound user card can join only the active run. This is pure and deterministic, so it is covered by SelfTest rather than an untestable UI assertion.
- **Verification:** debug build + SelfTest ✓ **405 passed, 0 failed**; release build + freshly assembled `PaintADE.app` SelfTest ✓ **405 passed, 0 failed**; `git diff --check` ✓.

### Independent reviewer snapshot after receipt/focus hardening

Scores: **A 71 · B 72 · C 70 · D 90 · E 58 · F 85 · G 80** — the >=95 target is still far away; these are intentionally strict and include missing real-provider/multi-display proof.

Confirmed improvements: the 90-second native Gemini receipt deadline is settled by `ack`/terminal report/block/cancel; bridge wording no longer claims delivery; background workers preserve `lastFocused`; browser release panel enforces its task/run binding.

Remaining priorities:

1. Add deterministic coverage for the receipt timeout/cancellation state itself, then perform an actual logged-in `agy --prompt-interactive` worker acknowledgement test against a temporary workspace (the installed CLI confirms this session-local launch flag exists).
2. Prove the native multi-display/deactivation spawn flow manually — pure frame/focus tests cannot emulate Spaces/AppKit ownership.
3. Gemini/Antigravity currently discovers PaintADE MCP from the user's pre-existing `~/.gemini/config/mcp_config.json`; do not alter it blindly. Find a documented session/project-scoped provider mechanism or present it as an explicit opt-in setup, not a hidden global dependency.
4. Perform a fresh visual/interactions acceptance pass for canvas, Dock, Spotlight, browser, and Settings before claiming UX polish.

### Follow-up receipt state-machine coverage (committed in 91dfd30, pushed)

- The native-launch receipt deadline now delegates its identity-sensitive state to `InitialTaskReceipt`, a small pure state machine. Only one launch task can be armed; a foreign/late acknowledgement cannot settle it; the exact deadline consumes it once; cancellation clears it before a stale timer can create a false delivery failure.
- This did not make a claim about a real provider. It makes the existing fail-closed behavior deterministic and regression-tested while the logged-in provider E2E remains a separate manual gate.
- Verification: debug build + SelfTest ✓ **410 passed, 0 failed**; release build + fresh `PaintADE.app` SelfTest ✓ **410 passed, 0 failed**; `git diff --check` ✓.

### Workspace-local Gemini MCP lease (committed in 91dfd30, pushed)

- Verified current Antigravity documentation: `agy` discovers workspace MCP definitions at `<workspace>/.agents/mcp_config.json`; it does **not** need a global `~/.gemini` edit. PaintADE now creates a minimal `paintade` stdio definition only while a Gemini card for that workspace is open. It includes the existing per-card token requirement and inherits the token from the PTY environment.
- The lease is reference-counted across cards in one workspace. On the last close it restores a pre-existing config byte-for-byte, or removes only the exact temporary file it created. If another process edits the config meanwhile, PaintADE intentionally leaves it untouched. Existing user-owned `paintade` entries are never overwritten or claimed.
- This removes the app's operational dependency on the previously present global `~/.gemini/config/mcp_config.json`; that file was never modified by this loop.
- Verification: debug build + SelfTest ✓ **414 passed, 0 failed**; release build + fresh `PaintADE.app` SelfTest ✓ **414 passed, 0 failed**; `git diff --check` ✓.

### Workspace MCP security follow-up (committed in 91dfd30, pushed)

- Hardened the workspace lease after independent review: temporary and restored configs retain an existing file's exact POSIX mode (and use 0600 while PaintADE owns the lease); a symbolic-link `.agents` directory or config is refused without touching its target; malformed `mcpServers` is refused rather than silently replaced; and a concurrent user edit always wins at cleanup.
- Crash/force-quit recovery is now explicit. A 0600 lease record stores only the old bytes/mode plus the non-secret owner PID and managed-byte fingerprint. On a later launch, PaintADE rolls back only when that PID is gone **and** the config exactly still matches its own record. Unknown/edited/user-owned files are left intact. The recovery record is removed on ordinary close or after a safe stale recovery.
- Verification: Debug SelfTest ✓ **419 passed, 0 failed**; release build + fresh `PaintADE.app` SelfTest ✓ **419 passed, 0 failed**; includes restrictive-mode, symlink, malformed-config, concurrent-edit, and stale-lease checks. `git diff --check` ✓.

### Workspace MCP availability follow-up (committed in 91dfd30, pushed)

- A Gemini worker's initial task now requires a usable workspace MCP channel before PaintADE passes the native `--prompt-interactive` briefing. If the lease cannot be created and there is no valid user-owned workspace server, the briefing is withheld, the task immediately becomes `failed` with an MCP-specific reason, speech explains the condition, and the card shows `MCP FEHLT` — no 90-second false wait and no raw shell fallthrough.
- A valid pre-existing user `paintade` entry remains usable and fully unowned by PaintADE; malformed/symlinked configurations fail closed. This is the remaining honest boundary: it is not inferred from any global `~/.gemini` configuration.
- Latest independent review before the follow-up scored **A 71 · B 79 · C 75 · D 93 · E 58 · F 82 · G 84**. The work above specifically closes its workspace-MCP lease rights, crash recovery, and invisible-failure findings; another independent score is still required after this final follow-up. Real logged-in Gemini and multi-Space/visual acceptance tests remain manual blockers for a higher claim.
- Verification: Debug SelfTest ✓ **420 passed, 0 failed**; release build + fresh `PaintADE.app` SelfTest ✓ **420 passed, 0 failed**; `git diff --check` ✓.

### Reviewer follow-up: compatible MCP only (committed in 91dfd30, pushed)

- Independent review correctly found that an arbitrary `mcpServers.paintade.command` was too weak to prove worker receipt capability. PaintADE now accepts a retained user-managed workspace entry only when its command resolves to the **current bundled** `paintade-mcp` helper and neither `.agents` nor its config is a symlink. Any other external/missing command stays fail-closed: no initial task prompt is injected and the task reports the MCP availability failure immediately.
- New tests pin both paths: a compatible user entry remains untouched/usable; `/definitely/missing` cannot unlock task delivery. Latest verification: Debug SelfTest ✓ **421 passed, 0 failed**; release build + fresh `PaintADE.app` SelfTest ✓ **421 passed, 0 failed**; `git diff --check` ✓.

### Remaining non-fabricable acceptance work

1. With the freshly built bundle, in a temporary workspace: spawn a logged-in Gemini worker from a real PaintADE run, verify `.agents/mcp_config.json` appears only while the card is alive, the CLI sees the MCP tools, it sends `ack`, then a real `done`/`failed` report reaches the run. This cannot be claimed from string/unit tests.
2. Manually test PaintADE on a second display/Space while another app is foreground: spawn worker, browser card and close card; verify no focus/Space jump, no external browser/Finder, and no wrong-workspace file action.
3. Perform a fresh visual acceptance pass (canvas, Dock, Spotlight, browser, settings). Current reviewer scores remain below goal: A 71, B 82, C 78, D 93, E 58, F 89, G 86 prior to the compatible-command follow-up; do not claim ≥95 yet.

### Workspace overlay anchoring follow-up (committed in 91dfd30, pushed)

- **Observed product failure:** the running fresh bundle could show an empty canvas with no visible Dock. The likely path was not a missing Dock view but a short AppKit `nil` screen during a full-screen/Space transition: Commandbar, Spotlight and both overview panels still used `NSScreen.main` as a fallback, which can place them on the primary display instead of PaintADE's workspace display.
- **Changed:** Commandbar, Command Center (Spotlight), activity overview and run overview now each retain the last valid `workspaceScreen.visibleFrame` through `WorkspaceFrameResolver`. They never fall back to `NSScreen.main`. A first presentation with no valid workspace frame does not order the panel front; after the frame returns it anchors to the correct workspace. `ensureWorkspace` no longer forcibly orders the Commandbar if it could not anchor it.
- **Why:** this keeps every supported overlay with the full-screen canvas rather than creating a misleading blank workspace or stealing a different monitor. It also avoids inventing coordinates on the primary display during a transient system state.
- **Verification:** `swift build` ✓; `swift run PaintADE --selftest` ✓ **421 passed, 0 failed**; `swift build -c release`, freshly assembled `PaintADE.app`, and bundle SelfTest ✓ **421 passed, 0 failed**; `git diff --check` ✓. Existing pure coverage pins `WorkspaceFrameResolver`'s external-display and transient-nil behavior. An independent source review is pending.

### Next precise step

1. Review the overlay anchoring patch independently, then manually exercise the freshly built app across a Space/display transition. The Dock and Spotlight must remain on the PaintADE canvas; if `workspaceScreen` is initially unavailable, they may wait but must never appear on another display.
2. Resume the real logged-in Gemini worker/MCP receipt test in a temporary workspace. The task remains unverified until the real provider acknowledges and reports through its workspace-local MCP.

### MCP inbox delivery redesign (committed in 91dfd30, pushed)

- **Root cause replaced, not papered over:** the old Gemini `--prompt-interactive` path could visibly echo a full worker briefing while opening an empty TUI. All providers now keep the task payload out of the launch command and out of terminal pastes. A card receives only a short, content-free wake-up after the provider-ready gate.
- **Structured worker inbox:** the bundled MCP server now exposes `paintade_next_task`; its capability-scoped worker can pull only its own oldest `assigned` task. The app returns the full structured task (id, task, expected output, source and run binding), records a content-free audit/run claim event, and the worker must then use `paintade_ack_task`. A spawn/assignment response explicitly says that delivery confirmation is still pending.
- **Receipt applies to every task:** every assigned/retried task now has a 90-second acknowledgement deadline, not only Gemini's first task. `ack`, `done`, `failed`, `blocked`, cancellation and queued-provider failure settle the exact timer; a missing receipt becomes an explicit `appDeliveryFailure` instead of an indefinitely assigned task.
- **Provider boundary made explicit:** Claude and Codex use session-local MCP launch injection; Gemini uses the workspace lease; OpenCode is accepted only when the read-only user config names this exact bundled helper. Grok, Qwen and plain terminals are no longer accepted as structured MCP task targets. PaintADE does not edit OpenCode config during launch.
- **Verification so far:** debug build + `swift run PaintADE --selftest` ✓ **440 passed, 0 failed**; release build + fresh app-bundle selftest ✓ **440 passed, 0 failed**; bundled `paintade-mcp --selftest` ✓; `git diff --check` ✓. A new independent review is pending at this handoff point.

### Independent review of the inbox redesign

- Scores: **A 66 · B 69**. This is a meaningful architectural improvement over PTY-delivered task text, but it is **not** Phase-1 complete and must not be committed as a finished delivery package yet.
- P1: `next_task` is currently a read, not a persistent one-time claim. A worker can acknowledge/report an assigned task without first pulling it, and repeated reads emit duplicate `task-claimed` events. Add a persisted, agent-bound claim fact (reset on retry, preserved across relaunch) and require it for ack/report/block.
- P1: later wake-ups can still be written into a busy provider TUI. Replace the direct per-task PTY nudge with an idempotent pending-work indicator plus a provider-safe idle/notification strategy; task content must remain only in MCP.
- P2: apply the capability gate before creating an initial task, re-check it on retry, and strengthen Claude/Codex/OpenCode configuration validation. The current OpenCode probe is deliberately read-only but only checks the expected key/path text.

### Claim follow-up review (committed in 91dfd30, pushed)

- Claim persistence is now schema v9 and survives reopen; `next_task` is idempotent for the target worker; Ack/Report/Block require the persisted target-worker claim; retry clears it. Debug and fresh bundle checks are green at **441/441**, MCP helper green.
- Independent score improved to **A 78 · B 74**, still below the Phase-1 gate. P1 remaining: perform the provider capability gate *before* creating an initial task, and replace the latched PTY wake-up with a reliable busy/idle-safe pending-work mechanism. P2: couple the claim fact and run/audit event for crash recovery; add behavioral claim integration tests, not only persistence coverage.

### Still required before any Phase-1 success claim

1. Run a real temporary-workspace E2E in a freshly launched bundle: a logged-in Gemini or OpenCode lead discovers the MCP tools, spawns two workers, each worker calls `paintade_next_task`, acknowledges and reports, and the lead sees only those real events before synthesis.
2. Exercise a second task/retry while a worker is booting or streaming, then close/relaunch it; ensure no task payload was pasted, stale receipt timers cannot fail a terminal task, and an unacknowledged task recovers honestly.
3. Re-review provider detection against real Claude/Codex/OpenCode/Gemini cards. The OpenCode check currently verifies the exact configured helper path read-only; it is not a substitute for a live client discovery test.

### Independent overlay review follow-up

- The reviewer rechecked the final anchoring path and confirmed all three reported defects are closed: visible Spotlight/activity/run panels now re-anchor immediately and again after 220 ms on screen changes; deferred first presentations retain a cancellable `wantsPresentation` intent; and the artifact panel receives only the resolver-protected workspace frame (no invented 1280×800 origin).
- No remaining `NSScreen.main` fallback was found in the Commandbar, Spotlight, Activity overview, Run overview, or their artifact presentation path. Final verification for this follow-up: Debug and freshly assembled Release bundle SelfTests ✓ **421 passed, 0 failed**.

### Runtime canvas recovery follow-up (committed in 91dfd30, pushed)

- **New live evidence:** a read-only Computer Use screenshot of the still-running bundle showed the cloud canvas with no Dock or cards at all. The earlier transient-nil repair was therefore insufficient: `backgroundWindow.screen` can remain nil on some full-screen Space paths.
- **Changed:** the app now resolves the workspace display from the largest real overlap of `backgroundWindow.frame` and the connected display frames whenever `backgroundWindow.screen` is nil. It returns `nil` for no overlap **and** for an exact tie instead of relying on `NSScreen.screens` order or guessing the primary display. The existing deferred overlay re-anchor then resumes the requested Dock/palette when a concrete workspace is available.
- **Tests/review:** added normal external-display, no-overlap, and exact 50/50 split tests. Debug SelfTest ✓ **424 passed, 0 failed**; Release build + fresh bundle SelfTest ✓ **424 passed, 0 failed**. Independent review confirmed the no-primary-fallback normal path and the equality case are closed with no remaining P1/P2 findings in this fix.
- **Manual gate:** the screenshot belongs to the already-running pre-fix process. Restarting the newly assembled bundle is required before visually confirming the Dock/card recovery; do not claim that visual confirmation until that is done.

### Rounded terminal/browser card elevation follow-up (committed in 91dfd30, pushed)

- **Observed design cause:** the terminal/browser cards had correctly rounded glass content, but the borderless `NSWindow` system shadow still used the rectangular window backing. That is the source of the square outer corners visible around the rounded cards.
- **Changed:** agent and browser cards disable that system shadow and use a shared rounded shadow sibling behind the clipped glass card. The card now has a 14pt transparent exterior inside its own borderless window, giving the custom 10pt/3pt soft shadow room to fade entirely within the backing. The terminal/WebView stay above it and remain clipped by the existing rounded `GlassSurface` mask.
- **Verification/review:** Debug SelfTest ✓ **424 passed, 0 failed**; freshly assembled Release bundle SelfTest ✓ **424 passed, 0 failed**; `git diff --check` ✓. Independent review first caught the rectangular-backing clipping issue, then confirmed the final inset/radius/offset values leave a 1pt margin even on the strongest side and reported no remaining concrete regression.
- **Manual gate:** this visual change also needs a restart of the freshly built bundle for on-screen acceptance; it has not been claimed from the old running process.

### MCP worker receipt tool (committed in 91dfd30, pushed)

- **Fixed a contract gap:** workers using the PaintADE MCP server previously had no `ack` tool, although their task contract required an early receipt. The helper now advertises `paintade_ack_task(task_id)`, which invokes the existing `paintade ack <id> --json` client path. It therefore reaches the same per-card capability token, Bridge authentication, target-agent/orchestrator ACL and task transition as the CLI; no new authority was added.
- **Worker contract:** MCP is named as the preferred receipt path; the CLI command remains only as an explicit fallback when MCP is unavailable. README now records the tool family.
- **Verification:** Debug build and PaintADE SelfTest ✓ **424 passed, 0 failed**; MCP helper contract SelfTest ✓; fresh Release bundle + its MCP resource helper SelfTest ✓; an actual JSON-RPC `tools/list` request against the bundled helper returns `paintade_ack_task` exactly once.
- **Reviewer result:** the production P1 is closed and no ACL escalation was found. The remaining P2 is test depth only: the helper contract/list exposure is deterministic, while an isolated real `Tools/paintade` → temporary bridge integration remains to be implemented; existing App SelfTests separately cover the bridge ACL and task transition.

### Native Agentenmeldungen statt Terminal-Ausschnitten (committed in 91dfd30, pushed)

- **Changed:** Die Run-Übersicht zeigt für bestätigte Agentenmeldungen weiterhin einen kompakten Ausschnitt, öffnet auf ausdrücklichen Klick aber eine rein native, strukturierte Detailansicht mit dem vollständigen Resultat und dem erwarteten Ergebnis. Dieser Klick fokussiert keinen Terminal-Worker, tippt nichts, ändert keinen Task und öffnet keinen Browser.
- **Ehrlichkeit/Persistenz:** `task_activity` ist jetzt Schema **v8** und speichert `result_origin`. Ziel-Agent, Orchestrator, Nutzer, App-Zustellfehler und Abbruch sind getrennt. Nur echte Agentenmeldungen sind in `recentAgentResponses` sichtbar; App-Fehler, Abbrüche und alte Reihen ohne Herkunft bleiben als Taskzustand sichtbar, werden aber nie als Ergebnis ausgegeben. Die Liste ist nach `updatedAt` und danach stabil nach ID sortiert; Retry löscht Resultat, Herkunft und Next-Step.
- **Warum:** Ein einfacher `result != nil`-Filter hätte Zustellfehler oder Abbruchgründe als „bestätigten Bericht“ etikettiert. Die Herkunft ist nun eine dauerhafte, fail-closed Grenze und keine Heuristik aus Text oder State.
- **Tests:** Debug `swift build` ✓; `swift run PaintADE --selftest` ✓ **426 passed, 0 failed**. Release `swift build -c release`, frisch gebautes `PaintADE.app` und Bundle-Selftest ✓ **426 passed, 0 failed**; gebündelter MCP-Helper-Selftest ✓; `git diff --check` ✓. Neue Tests pinnen vollständigen ungekürzten Resulttext, Filter/Sortierung, Ausschluss von App-/Cancel-/Legacy-Texten, Ziel-Agent-vs-Orchestrator-vs-Nutzer-Herkunft und v5→v8-Migration mit nichtleerem Legacy-Resultat.
- **Unabhängiges Review:** Erstes Review fand einen P1 (App-Fehler als Bericht) sowie Sortierungs-/Testlücken; beide wurden behoben. Finaler Re-Review: **keine P1/P2-Findings**. Strenge Snapshot-Scores vor dieser letzten Fehlerkorrektur: A 78 · B 76 · C 77 · D 93 · E 68 · F 89 · G 87. Diese Werte sind weiterhin weit vom >=95-Ziel entfernt und dürfen nicht als Abschluss gelesen werden.
- **Offene Risiken / nächster präziser Schritt:** Auf einem frisch gestarteten Bundle manuell einen langen echten Agentenreport (Markdown, Codeblock, lange Namen) aus der Run-Übersicht öffnen und dabei Multi-Space/Display prüfen. Danach folgt als größter Produktlückenschluss die echte Provider-/MCP-Run-E2E (Lead → Worker → ack/report → Synthese) in einem temporären Workspace; bis dahin keine Erfolgsbehauptung für die reale Providerzustellung.

### Native Task-Statusdetails für problematische Zustände (committed in 91dfd30, pushed)

- **Changed:** Failed-, blocked-, cancelled- und interrupted-Tasks mit einem konkreten Grund öffnen aus der Run-Übersicht jetzt eine read-only native Statusansicht. Der Grund ist schon in der Zeile sichtbar; das Trail-Label behält dabei explizit `Fehler/Blockiert/Abgebrochen/Unterbrochen · Details` statt den Zustand hinter einem generischen Button zu verstecken.
- **Warum:** Der vorangegangene native Report-Weg machte Erfolgsmeldungen gut lesbar, während ein Zustellfehler weiterhin nur über Terminal-Ausgabe nachvollziehbar war. Diese Ansicht nennt bewusst nur den Task-Status und führt keine Erfolgsaussage ein; sie fokussiert keinen Agenten, schreibt keine Eingabe, öffnet keinen Browser und mutiert keinen Zustand.
- **Tests:** Debug `swift build` ✓; `swift run PaintADE --selftest` ✓ **427 passed, 0 failed**. Release + frisch gebautes Bundle-Selftest ✓ **427 passed, 0 failed**; MCP-Helper-Selftest ✓; `git diff --check` ✓. Die reine Statusmatrix pinnt blocked/failed/cancelled/interrupted mit echten Gründen sowie Done und Leer-/Whitespace-Gründe als nicht klickbare Statusdetails.
- **Unabhängiges Review:** Erstes Review fand die verdeckte Statusbezeichnung und die unvollständige Zustandsmatrix (P2); beides wurde behoben. Finaler Re-Review: **keine P1/P2-Findings**. Der strenge Review-Snapshot bleibt A 78 · B 77 · C 77 · D 93 · E 69 · F 89 · G 87; weiterhin weit unter dem >=95-Ziel.
- **Nächster präziser Schritt:** Frisches Bundle manuell mit langem Report und einem absichtlich fehlgeschlagenen/gebremsten Worker auf dem realen Workspace prüfen; danach echte Gemini-MCP-Run-E2E in einem temporären Workspace (Lead → Worker → ack/report → Synthese). Multi-Space- und Display-Gate nicht aus Tests ableiten.

### Run-Übersicht priorisiert handlungsrelevante Arbeit (committed in 91dfd30, pushed)

- **Changed:** Die begrenzte Aufgabenliste der Run-Übersicht hängt nicht länger an der SQLite-/Erstellreihenfolge. `TaskActivity.runOverviewRows` zeigt zuerst blocked/failed/**interrupted** Aufgaben, danach assigned/acknowledged und zuletzt erledigte/abgebrochene Reihen; innerhalb jeder Gruppe gewinnt die neueste Transition, bei Gleichstand die stabile ID.
- **Warum:** Ein neuer Blocker oder eine nach Neustart wiederzustellende unterbrochene Pflichtaufgabe konnte sonst hinter älteren Assignments bzw. acht Live-Tasks verschwinden. Das wäre mit der Recovery- und Completion-Semantik unvereinbar.
- **Tests:** Debug ✓, Release-Bundle ✓, MCP-Helper ✓, `git diff --check` ✓; **429 passed, 0 failed**. Neue Tests pinnen Reihenfolge unabhängig von Persistenzordnung sowie den Grenzfall „acht Live-Tasks plus eine unterbrochene Recovery-Aufgabe“.
- **Unabhängiges Review:** Der Reviewer fand initial den versteckten Interrupted-Fall (P2); nach der Prioritätskorrektur final **keine P1/P2-Findings**. Strenger Snapshot weiterhin A 78 · B 77 · C 77 · D 93 · E 69 · F 90 · G 87 — noch kein Abschluss.
- **Nächster präziser Schritt:** Die echten manuellen Gates bleiben: frisches Bundle in einem temporären Workspace mit real angemeldetem Gemini Lead/Worker testen (MCP-Tool-Discovery, ack, done/failed/block, Synthese) und Multi-Space/zweiten Display testen. Diese Provider-/AppKit-Belege lassen sich nicht ehrlich aus Headless-Selftests ableiten.

### MCP- und Bridge-Liveness für verwaiste Provider (committed in 91dfd30, pushed)

- **Beobachteter Stabilitätsfehler:** Provider-/MCP-Kinder können nach dem Schließen einer Karte oder der App noch weiterleben. Mit dem alten Agent-Token hätten sie eine neue Anfrage in die Inbox gelegt und bis zum Transport-Timeout auf eine nicht mehr laufende App gewartet. Das ist kein Berechtigungs-Bypass, aber eine irreführende, langsame Fehlerform.
- **Geändert:** Jede Provider-PTY erhält jetzt zusätzlich zum scoped Agent-Token eine **nicht geheime** Prozessidentität der gestarteten PaintADE-Sitzung (`pid` + `ps lstart`, fest in `LC_ALL=C`). Der `paintade`-Client prüft diese Identität vor jedem Agenten-Bridge-Request. Stimmen Prozess oder Startzeit nicht, endet der Aufruf vor dem Erstellen einer Inbox-Datei. Der User-Pfad nutzt dieselbe `pid + start`-Prüfung aus `session.json`; ein wiederverwendeter PID kann deshalb nicht mehr als alte Session gelten. Die User-Capability wird im Agent-Pfad weiterhin nie gelesen.
- **Degraded Bridge bleibt korrekt:** Wenn die App `session.json` absichtlich nicht veröffentlichen darf (unter-restriktiver Bridge-Baum), arbeiten gültige Agenten-Tokens mit ihrem PTY-Liveness-Marker weiterhin; Nutzerzugriffe bleiben wie bisher fail-closed. Der Fix ersetzt diese absichtliche Grenze nicht durch einen stillen Fallback.
- **Tests/Verifikation:** `/bin/sh -n PaintADE-mac/Tools/paintade` ✓; Debug-Build + SelfTest ✓ **431 passed, 0 failed**; Release-Build + frisch assembliertes `PaintADE.app` + Bundle-SelfTest ✓ **431 passed, 0 failed**; gebündelter MCP-Helper-SelfTest ✓; `git diff --check` ✓. Neue Integrationstests pinnen: Agent ohne `session.json` bleibt im aktiven degradierten Modus funktional, alte Agent-Identität und alte User-Session erzeugen keine Request-Datei.
- **Unabhängiges Final-Review:** keine P1/P2. Snapshot: **A 89 · B 87 · C 88 · D 94 · E 81 · F 93 · G 92**. Theoretische Restgrenze: `lstart` ist sekundengenau; PID-Reuse innerhalb derselben Sekunde wäre nicht unterscheidbar, wird aber zusätzlich durch die per-Launch Capability-Rotation begrenzt.
- **Nächster präziser Schritt:** Das frisch gebaute Bundle manuell in einem temporären Workspace mit einem real angemeldeten Lead und Worker testen: MCP-Discovery, Spawn, Ack, Report, Synthese sowie App-/Space-Wechsel während des Spawns. Danach die sichtbaren UX-/Canvas-Gates bewerten; sie sind mit E 81 weiterhin der größte Abstand zum Ziel.

### Transparenter Terminal-Inhalt bei voller Textlesbarkeit (committed in 91dfd30, pushed)

- **Geändert:** Die SwiftTerm-Zellfläche nutzt nun den zentralen Token `Theme.terminalTextPlaneAlpha = 0.36` statt einer fest codierten 0.46-Deckkraft. Der einzelne Ink-Layer wird damit sichtbar durchlässiger; `nativeForegroundColor` bleibt ein separater, voll deckender Text-Layer. Wallpaper und Glass können also durchscheinen, ohne dass Code oder Provider-Text ausgewaschen wird.
- **Accessibility:** Bei aktivem „Transparenz reduzieren“ ist die umgebende GlassCard weiterhin vollständig opak (`Theme.bg`); der neue Token erzeugt dort keine irreführende Hintergrundtransparenz.
- **Tests/Verifikation:** Debug + SelfTest ✓ **432 passed, 0 failed**; Release-Build + frisch assembliertes `PaintADE.app` + Bundle-SelfTest ✓ **432 passed, 0 failed**; MCP-Helper-SelfTest ✓; `git diff --check` ✓. Ein Token-Test verhindert den Rückfall auf die alte, dunklere 0.46-Platte.
- **Unabhängiges Review:** keine P1/P2. Snapshot: **A 90 · B 88 · C 88 · D 94 · E 83 · F 93 · G 93**. Sichtbare Akzeptanz (helles Wallpaper, Terminaltext, Browser, Dock) bleibt dennoch ein manueller Frisch-Bundle-Gate; sie wird nicht aus einem Headless-Test behauptet.
- **Nächster präziser Schritt:** Frisches Bundle in einem temporären Workspace mit realem Provider-Lead/Worker testen, danach denselben Workspace während Spawn und Browser-Öffnung über Space/zweites Display bewegen. Parallel eine manuelle visuelle Prüfung der neuen Transparenz auf hellem und dunklem Wallpaper durchführen.

### Statusansicht zeigt den empfohlenen nächsten Schritt (committed in 91dfd30, pushed)

- **Geändert:** Eine native Task-Statusansicht zeigt neben dem ehrlichen Grund nun auch `next_step` als „Empfohlener nächster Schritt“, wenn ein Worker oder der Run diesen konkret gemeldet hat. Damit endet der Nutzer nicht bei „Fehler/Blockiert“, sondern sieht die vorgeschlagene Auflösung direkt in der Canvas-UI.
- **Sicherheits-/Interaktionsgrenze:** Die Empfehlung ist reiner Text. Sie startet keinen Retry, fokussiert kein Terminal, sendet keine Eingabe und mutiert keinen Task. Erfolgreiche, leere oder Whitespace-Status erhalten bewusst keine Empfehlung.
- **Tests/Verifikation:** Debug + SelfTest ✓ **433 passed, 0 failed**; Release-Build + frisches Bundle-SelfTest ✓ **433 passed, 0 failed**; MCP-Helper-SelfTest ✓; `git diff --check` ✓. Der Test pinnt genau die Bindung an echte nicht-erfolgreiche Statusdetails.
- **Unabhängiges Review:** keine P1/P2. Snapshot: **A 91 · B 88 · C 89 · D 94 · E 84 · F 94 · G 94**.
- **Nächster präziser Schritt:** Realen Lead→Worker→Ack/Report/Synthese-Flow im frischen Bundle und temporären Workspace testen; im Fehlerfall muss die neue Statusansicht Grund plus nächste Aktion zeigen. Danach den Multi-Space-/zweiten-Display- und Sichtbarkeits-Gate erneut prüfen.

### OpenCode MCP registration (user configuration, 2026-07-28)

- At the user's request, `~/.config/opencode/opencode.jsonc` now registers the freshly built PaintADE bundle helper as the enabled local `paintade` MCP server. OpenCode 1.18.9 confirms it as **connected** via `opencode mcp list`.
- The config contains only the helper path — never a PaintADE token. It is useful only for OpenCode launched inside a PaintADE agent card, where the scoped `PAINTADE_AGENT_TOKEN` is inherited. A standalone OpenCode session remains intentionally unable to control PaintADE.
- The configured helper path is `/Users/lennox/Documents/PaintADE/PaintADE-mac/PaintADE.app/Contents/Resources/paintade-mcp`; if the app bundle is moved or installed elsewhere, update that one config entry and rerun `opencode mcp list`.

### Quit-/Provider-Prozessbaum-Härtung (lokal, 2026-07-29)

- **Beobachteter Fehler:** SwiftTerm terminiert nur seine Shell-PID. Ein interaktiver Provider und dessen `paintade-mcp`-Kind konnten dadurch nach einem Karten- oder App-Close weiterlaufen; reale alte `agy`-/MCP-Prozesse ohne PaintADE-Mainprozess belegten diesen Pfad.
- **Geändert:** PaintADE beendet vor dem SwiftTerm-Root den echten Shell→Provider→MCP-Prozessbaum child-first. Der Baum wird unmittelbar aus `ps` ermittelt; jede PID trägt `lstart` und wird direkt vor jedem Signal erneut auf dieselbe Startzeit geprüft. Zuerst SIGTERM, nach 350 ms nur für noch identische Kinder SIGKILL. Auch die finale SwiftTerm-Root-Terminierung ist an eine beim `forkpty`-Start gepinnte Root-Startzeit gebunden. Fehlende/stale Identität bedeutet bewusst **kein** Signal, niemals ein Signal an einen eventuell wiederverwendeten PID.
- **Quit-Semantik:** App-Quit bleibt vom manuellen Karten-Close getrennt: Tokens werden widerrufen, Workspace-MCP-Leases freigegeben, offene Tasks als interrupted gespeichert und Kartenlayout/Run für Relaunch-Recovery erhalten. Ein inhaltsfreies `app.shutdown.cleanup`-Audit dokumentiert die angeforderte Bereinigung, ohne einen falschen `agent.closed`/User-Speech-Eintrag zu erzeugen.
- **Tests:** Neue echte Prozess-Tests starten eine Shell mit kooperativem Child, einen SIGTERM-ignorierenden Child (Eskalation) und einen Root-Identity-Mismatch (keine Signalisierung). Debug-SelfTest ✓ **441 passed, 0 failed**; Release + frisch gebautes Bundle ✓ **441 passed, 0 failed**; gebündelter MCP-Helper ✓; `git diff --check` ✓.
- **Unabhängiges Final-Review:** keine P1/P2. Scores: **A 91 · B 91 · C 92 · D 94 · E 84 · F 94 · G 94**. Restgrenzen: `lstart` ist sekundengenau; bei selten nicht lesbarer Startzeit wird fail-closed nicht signalisiert. Reale Quit+angemeldeter Provider+MCP-Abnahme bleibt manuell offen und darf nicht aus den SelfTests abgeleitet werden.
- **Nächster präziser Schritt:** Frischen Bundle-Run in einem temporären Workspace mit einem real angemeldeten Gemini- oder OpenCode-Lead/Worker durchführen: MCP-Tool-Discovery, Spawn, Ack, Report, Synthese, danach Quit während eines aktiven Workers. Prüfen, dass kein Provider/MCP-Kind übrigbleibt und der Relaunch die unterbrochene Arbeit ehrlich zeigt.

### MCP-Inbox-Zustellung und kurzer Run-Start (committed in 91dfd30, pushed; 2026-07-29)

- **Grundlegender Wechsel:** Worker-Aufgaben liegen nun serverseitig in einer capability-gebundenen MCP-Inbox. Die Provider-PTY erhält nie Aufgabentext, Task-ID oder Ergebnisvertrag als Launchargument bzw. als langen eingefügten Terminalblock. Ein Worker zieht seine eigene älteste Aufgabe über `paintade_next_task`, claimt sie dauerhaft und bestätigt sie danach mit `paintade_ack_task`.
- **Fail-closed Zustellung:** Nicht verifizierte Provider-MCP-Pfade werden vor dem Worker-Spawn abgewiesen. Das gilt auch für den Gemini-Ersttask: die Workspace-MCP-Lease wird vor Registrierung, Fenster, Task-Zeile und Task-ID vorbereitet; scheitert sie, entsteht kein scheinbar zugestellter Worker. Retry prüft die aktuelle MCP-Fähigkeit erneut.
- **TUI-Race-Abwehr:** Automatische Hinweise sind statisch und inhaltsfrei. Sie dürfen pro beobachtetem Provider-Prompt höchstens einen Queue-Eintrag senden; ein Start-Prompt kann kein zweites Permit erzeugen. Wiederholte TUI-Footer müssen zusätzlich 750 ms ohne neue Ausgabe stabil bleiben. Jede neue Ausgabe entzieht den Permit; ein stale UI-Callback kann ohne aktuellen Permit nichts in die PTY schreiben und behält den Queue-Kopf statt eine Aufgabe zu verlieren. Der verbleibende Hinweis ist bewusst klein und fordert nur zum passenden MCP-Tool auf.
- **Orchestrator ohne Langvertrag:** Ein neuer Run tippt dem Lead nicht mehr Goal/Team/IDs als mehrzeiligen Terminalvertrag ein. Er erhält einen kurzen Wake-up und lädt das Live-Ziel, Limits, Status, Plan und Readiness mit dem neuen MCP-Tool `paintade_get_run` (`paintade run status`). Damit ist die Run-Wahrheit ein Tool-Ergebnis statt ein alter Prompt-Snapshot.
- **Persistenz/Protokoll:** Schema v9 speichert Task-Claims (`claimed_by_agent_id`, `claimed_at`); `next_task` ist ein eigener Bridge-Befehl. Ack/Report/Block sind weiter an die Zielidentität/den Claim gebunden. Der Run-Trail erhält `task-claimed` nur beim ersten Pull.
- **Verifikation:** Debug `swift build` + `swift run PaintADE --selftest` ✓ **447 passed, 0 failed**; Release-Build, frisch assembliertes Bundle und Bundle-Selftest ✓ **447 passed, 0 failed**; gebündelter MCP-Helper ✓; `git diff --check` ✓. Neue Regressionen pinnen den stale Reihenfolgefall „Prompt → Busy-Ausgabe → alter Ready-Callback“ und doppelte Footer.
- **Unabhängiger Review:** Nach dem zweiten Review sind die zwei P1s geschlossen (doppelter Erstprompt-Flush; Gemini-Preflight nach statt vor Spawn). Ein nachfolgend gefundener stale-callback-Write ist ebenfalls geschlossen und re-reviewt: ohne live Permit kein PTY-Write, bei Ablehnung bleibt der Queue-Kopf erhalten. Offen bleiben P2s: Ein stiller, tatsächlich noch beschäftigter TUI-Zustand ist aus PTY-Text nicht beweisbar; Claim-Persistenz und Audit/Run-Event sind nicht transaktional gekoppelt, User/Lead-Intervention für geclaimte Tasks braucht eine explizitere Produktregel und der echte Provider-E2E-Flow ist noch nicht belegt.
- **Nächster präziser Schritt:** Erst einen echten angemeldeten Lead→Worker→`next_task`→Ack→Report→Synthese-Run im frischen Bundle und temporären Workspace durchführen. Parallel die P2s als eigene, getestete kleine Pakete schließen; keine Behauptung, dass reale Providerzustellung bereits perfekt ist.

### Isolierte Provider-E2E und ehrlicher Run-Wakeup (committed in 91dfd30, pushed; 2026-07-29)

- **Testisolation:** `PaintADEPaths` erlaubt ausschließlich für explizite Testläufe `PAINTADE_APP_SUPPORT_DIR`. Damit liegen SQLite, Bridge, Audit, Config und Wallpaper eines E2E-Laufs in einem eigenen 0700-Root; der normale Pfad bleibt unverändert `~/Library/Application Support/PaintADE`. Die Provider-PTY erbt den zugehörigen Bridge-Pfad, der POSIX-Client priorisiert ihn. Keine User-Config oder Tokens werden für den Test verändert.
- **Reale positive OpenCode-Evidenz:** In einem frisch gestarteten Bundle mit isoliertem Root wurde ein echter angemeldeter OpenCode-Worker via MCP-Inbox gestartet. Er führte nachweisbar `next_task` → `ack` → `report done` aus und lieferte `MCP-E2E-OK`; der Task war anschließend persistent `done`. Das belegt die Worker-Seite, aber **nicht** die vollständige Lead→mehrere Worker→Synthese-Strecke.
- **Run-Wakeup ist jetzt fail-closed:** Ein neuer Run hat einen eigenen `RunWakeupReceipt`. Der kurze Terminal-Nudge zählt nicht als Zustellung. Erst ein authentifiziertes `paintade_get_run`/`paintade run status` des exakt gewählten Lead-Agenten setzt die Quittung. Fehlt die Eingabe-Bereitschaft 30 s oder fehlt die MCP-Quittung 90 s, endet der Run sichtbar als `failed` mit Grund und Run-Event; `.planning` bleibt nie still stehen. Missing-CLI und Card-Close führen denselben Startzustand ebenfalls ehrlich zu Ende.
- **Weitere Zustellhärtung:** Alte OpenCode-Prompt-Chrome wird bei Busy-Ausgabe verworfen; Shortcut-Footer gelten nur als echte jüngste Terminalzeilen, nicht als Modellprosa. Der Nudge-Pump erhöht seinen Cursor/zeichnet `nudge-sent` nur nach einem tatsächlichen PTY-Write; ein Queue-Fall protokolliert `nudge-undelivered` und wird erneut versucht.
- **Realer negativer E2E-Befund (wichtig):** Nach einer erfolgreich abgeschlossenen OpenCode-Testaufgabe wurde ein neuer Run mit diesem ready Lead gestartet. OpenCode nahm den zweiten kurzen Run-Nudge im TUI nicht an. Nach 30 s war der Run korrekt terminal `failed` mit `Orchestrator lead-receipt wurde nicht eingabebereit; MCP-Run-Wakeup nicht zugestellt.` Dies ist eine absichtlich sichtbare Fehlerform, **kein Erfolg**. Der nächste Fehler ist daher die robuste erneute Prompt-Injektion/Provider-Control-Schnittstelle für einen bereits laufenden OpenCode-Lead — nicht die Task-Inbox selbst.
- **Review-Follow-up:** Der erste Re-Review fand zwei weitere P1s, die danach behoben wurden: `nudge-sent` aktualisiert nun ausschließlich den internen `NudgeGate`-Cursor auf die post-write Sequenz (kein Nudge nur wegen des eigenen Audit-Events), **nie** den Lead-`--new`-Cursor; OpenCode-Chrome muss aus strukturierten aktuellen Zeilen stammen und zusätzlich einen sichtbaren DEC-Terminalcursor haben. Kombinierte Modellprosa wie „Ask anything … tab agents …“ reicht nicht mehr. Die reine Testabnahme nach diesem Follow-up ist Debug **458 passed, 0 failed**; Release/Bundletest und finaler Re-Review stehen erneut aus.

### Canvas-Übersicht ohne Terminal-Reflow (committed in 91dfd30, pushed; 2026-07-29)

- **Korrigierte Produktentscheidung:** Der Canvas bleibt ein echter Zoom-Canvas: Beim Herauszoomen wandern Karten räumlich zurück und werden kleiner. Das frühere „Fenster immer gleich groß" war nur ein fehlgeleiteter Versuch, SwiftTerm-Umbruch zu vermeiden und ist nicht die gewünschte UX.
- **Technik:** Eine native `NSWindow` mit PTY kann nicht geometrisch skaliert werden, ohne Zeilen, Cursor, Schrift und TUI neu zu layouten. Deshalb gibt es zwei klar getrennte Ebenen: Bei normaler Nähe bleibt die echte, interaktive Terminal-/Browserkarte sichtbar. Unter 92 % ersetzt `CanvasOverviewProxy` sie durch ein skaliertes, klickbares Snapshot der Karte; das echte Fenster bleibt unverändert und läuft unsichtbar weiter. Das Snapshot wird wie ein Bild skaliert — also ohne Umbruch oder Textverschiebung.
- **Interaktion:** Klick auf eine Miniatur beendet bewusst die Übersicht, setzt den Canvas auf 1×, zentriert die zugehörige Weltkarte und holt das echte Fenster in den Fokus. Falls AppKit keinen Snapshot erzeugen kann, bleibt das Live-Fenster sichtbar statt zu verschwinden. Browserkarten folgen derselben Regel.
- **Tests:** Regressionen pinnen sowohl die stabile Detailprojektion als auch die proportionale Übersicht (`700×420 @ 0,62 → 434×260`). Debug + SelfTest ✓ **460 passed, 0 failed**. Release-/Bundle-Abnahme und die visuelle Prüfung im frisch gestarteten Bundle stehen noch aus.

### Offener visueller Canvas-Blocker (vom Nutzer gemeldet, 2026-07-29)

- Die Snapshot-Übersicht ist technisch gebaut und testbar, aber **visuell nicht abgenommen**: Beim Herauszoomen wirken Karten laut Nutzer transparent; beim Zurückzoomen wirkt der Übergang ebenfalls unstimmig. Der aktuelle hybride Wechsel zwischen Live-NSWindow und Snapshot-Proxy darf daher nicht als fertige Canvas-Lösung behandelt werden.
- **Wichtig:** Vor weiteren Design-Änderungen erst im laufenden Bundle reproduzieren: Zoom-out, Zoom-in, Karte fokussieren, Karten während des Zooms öffnen/schließen. Danach eine einzige klare Darstellungsstrategie wählen und visuell abnehmen — keine weiteren unsichtbaren Architekturwechsel ohne Screenshot-/Interaktionsvergleich.

### Canvas-Übersichts-Nachbesserung (committed in 91dfd30, pushed; 2026-07-29)

- **Beobachtete Ursache:** Die erste Snapshot-Übersicht zeigte eine Live-GlassCard in einem zweiten, ebenfalls transparenten Borderless-Fenster. Dadurch übernahm die Miniatur Alpha aus dem Terminal und wirkte beim Herauszoomen zu durchsichtig. Die Schwelle bei 92 % erzeugte beim Hereinzoomen zusätzlich einen sichtbaren Größen-/Materialsprung; Snapshot-Inhalte froren nach dem ersten Bild ein.
- **Geändert:** Die Übersicht verwendet jetzt dieselbe `Theme.makeGlass`-/`Theme.makeCardShadow`-Geometrie (18 pt, gleicher Außeninset) wie eine Live-Karte, statt einer nahezu opaken Ink-Platte samt Fremdrand. Der Wechsel zurück zur nativen Detailkarte erfolgt erst bei `98.5 %`, sodass die Größenabweichung höchstens 1.5 % beträgt. Sichtbare Agenten-Snapshots werden aus Terminalausgabe und Browser-Snapshots aus Navigation coalesced nach 120 ms aufgefrischt; Close räumt diese Workitems auf.
- **Grenze / keine falsche Abnahme:** Der Hintergrund eines Snapshot enthält weiterhin die Alpha der eingefrorenen Live-Karte und liegt über einer gleichartigen GlassCard. Das kann je nach Wallpaper noch minimal anders/doppelt glasig wirken. Reine Titel-, Fokus- oder native Ladezustandsänderungen invalidieren das Snapshot noch nicht explizit; ein misslungener späterer Refresh lässt das letzte Bild sichtbar, versteckt aber nie die Live-Karte. Diese Punkte sind **P2**, keine behauptete Fertigstellung.
- **Tests:** Debug-SelfTest ✓ **462 passed, 0 failed**; Release-Bundle-SelfTest ✓ **462 passed, 0 failed**; gebündelter MCP-Helper ✓; `git diff --check` ✓. Unabhängiger Re-Review: keine P1, **C 63/100**. Pflicht vor Commit/Design-Abnahme: frisches Bundle bei 1.00 ↔ 0.984 ↔ 0.50 ↔ 1.00 auf hellem und dunklem Wallpaper prüfen, jeweils mit Agenten- und Browserkarte; Screenshot/Video vergleichen. Die gerade laufende Nutzer-Session wurde dafür nicht beendet oder verändert.

### Atomare Worker-Erstzustellung: Review-Follow-up (committed in 91dfd30, pushed; 2026-07-29)

- **Fehlerhypothese und Fix:** Ein OpenCode-/Gemini-Worker kann seinen statischen MCP-Startup-Hinweis schneller ausführen als ein nachträglich persistierter Task sichtbar wird. `spawnAgent` erzeugt den Task jetzt vollständig vor Registry-/Canvas-Registrierung, persistiert Task, Audit, Receipt und Run-Ereignis vor `show()`/PTY-Start und startet erst dann den Provider. Scheitert die Task-Erzeugung (z. B. ein inzwischen unzulässiger Run), wird die ganze Spawn-Anfrage fail-closed abgebrochen — keine sichtbare tasklose Worker-Karte und keine Erfolgsmeldung.
- **Provider-Weg:** OpenCode erhält beim Erstspawn ausschließlich `--prompt <statischer MCP-Hinweis>`, Gemini `--prompt-interactive <statischer MCP-Hinweis>`; der Hinweis enthält weder Tasktext noch ID. Beide installierten Flags wurden lokal per `--help` verifiziert. `opencode mcp list` meldet den gebündelten `paintade-mcp`-Helper als **connected**. Ein zweiter PTY-Nudge wird für diese beiden Provider nicht erzeugt.
- **Failure- und Capability-Hygiene:** Missing-CLI-Tasks laufen nun durch `transitionTask(.failed, actor: .app)` statt eines direkten Sonderpfads; Persistenz, Audit, Run-Event und Recompute bleiben dadurch gemeinsam. Ein vor `show()` abgebrochener Controller gibt zusätzlich Workspace-Lease **und** die noch nie injizierte Agent-Capability frei.
- **Prüfung:** Debug `swift build` + SelfTest ✓ **462 passed, 0 failed**; Release-Bundle + Bundle-SelfTest ✓ **462 passed, 0 failed**; gebündelter MCP-Helper ✓; `git diff --check` ✓. Unabhängiger Re-Review: kein P1; die atomare Reihenfolge und der gemeinsame Failure-Engpass sind bestätigt. Zwischenstand **A 74 / B 83**.
- **Realer isolierter OpenCode-E2E:** Mit einem frischen `PAINTADE_APP_SUPPORT_DIR` und einem ausschließlich temporären Workspace lief ein echter angemeldeter OpenCode-Worker zweimal durch den echten Pfad: Startup-Prompt → `next_task` → Claim → `ack` → `report done`. Beide Aufgaben waren anschließend persistent `done`, mit dem exakten erwarteten Resultat; das Audit zeigte getrennt `task.inbox-read`, `bridge.next_task`, `task.acknowledged`, `bridge.ack`, `task.done`, `bridge.report`. Nach dem Test wurden ausschließlich die über den Isolationsroot identifizierte Test-App und ihre Provider-/MCP-Kinder beendet; keine Testkinder blieben zurück, der Evidenzroot bleibt erhalten.
- **Readiness-Wahrheit:** Ausschließlich ein erfolgreich persistierter, capability-authentifizierter `next_task`-Claim der eigenen Inbox setzt die zugehörige Agent-Karte auf `ready`; generische/fehlerhafte Bridge-Aufrufe tun das nicht. Das ist belastbarer als auf späteres TUI-Prompt-Chrome zu warten.
- **Ehrlich offen:** Die Worker-Startstrecke ist damit real belegt, aber nicht die vollständige Lead→mehrere Worker→Synthese→browsergebundenes Artefakt-E2E. String-Tests beweisen weiterhin nicht Gemini-Discovery; der reale Gemini-Pfad steht separat aus. Canvas bleibt unabhängig visuell offen (C 63/100).

### Worker-Readiness an echte MCP-Inbox-Claims gebunden (committed in 91dfd30, pushed; 2026-07-29)

- **Fehlerhypothese:** Ein Worker konnte seine MCP-Task nachweisbar abschließen, während die Karten-/Status-API weiterhin `created` meldete. Das macht die sichtbare Bereitschaft schwächer als die tatsächliche Protokollspur und ist für Run-Entscheidungen nicht akzeptabel.
- **Geändert:** `ready` wird nicht mehr über einen generischen Bridge-Aufruf abgeleitet. Ausschließlich ein erfolgreich persistierter, auf die eigene Agent-ID gebundener `next_task`-Claim (auch dessen idempotente Wiederholung) markiert die Karte als MCP-bereit. Ein fehlgeschlagener/fremder/generischer Bridge-Aufruf kann diesen Zustand nicht setzen; terminalseitiges `failed` bleibt final.
- **Reale Evidenz:** Frisches Release-Bundle in isoliertem 0700-Root und temporärem Workspace: OpenCode-Worker `phase1-worker` (`C1CAA62C…`) erhielt nur den statischen Startup-Hinweis, führte `next_task` → `ack` → `report done` aus und lieferte exakt `PHASE1_READY_OK`. Danach meldete `paintade status C1CAA62C…` `state: ready`. Der Audit-Trail enthält in Reihenfolge `agent.ready (tool-confirmed)`, `task.inbox-read`, `bridge.next_task`, `task.acknowledged`, `bridge.ack`, `task.done`, `bridge.report`.
- **Tests:** Debug-SelfTest ✓ **464 passed, 0 failed**; Release-Build + frisches Bundle-SelfTest ✓ **464 passed, 0 failed**; MCP-Helper-SelfTest ✓; `git diff --check` ✓. Die zwei neuen Selftests pinnen, dass nur ein timestamped Claim des tatsächlichen Targets Readiness beweist. Der isolierte Root bleibt als lokale Evidenz erhalten, die normale App und globale Provider-Konfiguration wurden nicht verändert.
- **Unabhängiges Review:** Kein P1. Die Scope-Prüfung bestätigt den Worker-Pfad; zwei P2s (sichtbarer Status und fehlende Policy-Regression) wurden durch den frischen selben-Session-E2E inklusive `status == ready` bzw. die neue Policy-Matrix adressiert. Der Review bewertet die Phase weiterhin nur **A 74 / B 79**, weil Multi-Worker/Lead, Browser-Artefakte, Block/Retry/Relaunch und Gemini nicht belegt sind.
- **Noch offen:** Dieser Test beweist einen einzelnen realen OpenCode-Worker, nicht den vollständigen Lead→mehrere Worker→ehrliche Synthese→Browser-Artefakt-Run. Gemini-/OpenCode-Lead-Discovery, Block/Retry und Relaunch müssen weiter als eigene reale E2E-Gates gelten.

### OpenCode-Lead-Wakeup wartet auf echte MCP-Bereitschaft (committed in 91dfd30, pushed; 2026-07-29)

- **Fehlerursache:** OpenCode beantwortet `/global/health`, bevor seine MCP-Server fertig geladen sind. Der alte Run-Wakeup konnte deshalb eine TUI-Nachricht absenden, während `paintade_get_run` im Modell noch nicht verfügbar war. Der sichtbare Effekt war ein 90-Sekunden-Timeout ohne `bridge.run`-Beleg.
- **Geändert:** Jede OpenCode-Karte erhält weiter einen nur lokalen, pro Karte zufälligen Loopback-Port und ein nur im Prozessspeicher gehaltenes Passwort. `OpenCodeTUIControl` wartet jetzt vor genau einem `append-prompt`/`submit-prompt` zusätzlich auf `GET /mcp` mit `paintade.status == connected`. Erst dann wird der inhaltsfreie MCP-Wakeup zugestellt. Ist diese Bedingung nach 25 Sekunden nicht erfüllt, wird der Run ehrlich über den bestehenden Control-Fehlerpfad beendet; es gibt keinen PTY-Enter-Fallback und keinen Retry nach einem bereits akzeptierten Append.
- **Reale isolierte E2E-Evidenz:** Frisches Release-Bundle, 0700-App-Support-Root `/tmp/paintade-control-ready3-root.DZfwAH`, OpenCode-Lead `e2e-control-lead`, Run `C946D068…`. Der Audit-Trail zeigt `agent.ready (tool-confirmed)` und danach authentifizierte `bridge.run`, `bridge.tasks`, `bridge.agents`, `run.task-created`, `run.run-running`, `agent.spawned` und `bridge.agent` aus genau diesem Lead. Der Run ging von `planning` zu `running`; damit ist der entscheidende Lead-Receipt als reale MCP-Spur belegt, nicht aus Terminal-Text abgeleitet.
- **Pause-/Single-Flight-Härtung:** Ein unabhängiger Review fand zunächst eine P1: Pause→sofort Fortsetzen konnte während eines noch laufenden MCP-Polls denselben Prompt zweimal submitten. `runWakeupReceipt` ist jetzt ein echter Single-Flight-Token; jede offene Receipt blockiert jeden zweiten Wakeup. Zusätzlich widerruft `WindowManager.pauseRun` und `cancelRun` den Control-Versuch noch **vor** dem Statuswechsel. `OpenCodeWakeupState` versieht Health-, MCP-, Append- und Submit-Callbacks mit einer gelockten Generation; alte Callbacks dürfen danach weder submitten noch eine neue Receipt beeinflussen. Resume startet nur eine frische Generation.
- **Tests:** Debug SelfTest ✓ **471 passed, 0 failed**; frisches Release-Bundle SelfTest ✓ **471 passed, 0 failed**; gebündelter MCP-Helper ✓; `git diff --check` ✓. Tests pinnen: HTTP-Health allein reicht nicht, ausschließlich `paintade.status == connected` darf den Wakeup freigeben; eine offene Receipt erlaubt genau einen Wakeup; Pause invalidiert einen Poll und Resume erzeugt eine neue Generation.
- **Unabhängiger Final-Review:** Die P1 und die anschließende Pause-P2 sind geschlossen; keine neue P1/P2 im fokussierten OpenCode-Control-Diff. Unvermeidbare Restkante: ein HTTP-`append`, das exakt vor dem Pause-Klick schon beim Server angekommen ist, kann als **nicht abgesendeter** Editorinhalt verbleiben; die Generation verhindert danach `submit`, also keinen Run-Start und keine Doppelzustellung.
- **Ehrlich offen:** Dieser Beleg deckt OpenCode als Lead bis zur strukturierten Delegation ab, aber noch keine vollständige erfolgreiche Multi-Worker-Kette mit Ack/Done/Synthese/Browser-Artefakt.

## Gauntlet — 2026-07-31 (track: Claim-gate ACL vs pull=receipt, CLOSED at `4a0215a`)

### Track card
- **Problem:** After pull=`next_task` became the receipt, `mayAdvanceClaimedTask` returned `false` for every non-agent authority. User and orchestrator report/block/ack were fail-closed with a Conflict that told them to call `next_task`, contradicting `docs/runs.md` (user/orch ✅) and SelfTest “user keeps full rights.”
- **In scope:** Pure `TaskClaimPolicy` (user always report/block, orch always report/block, worker only with verified claim); optional `ack` only after verified target claim (no zombies); pure `TaskInboxPull` selection; SelfTest matrix; `docs/runs.md` claim-gate section.
- **Out of scope:** Live provider E2E; silent-busy TUI; canvas polish; UI label rename “Bestätigt”; transactional claim↔audit coupling; historical HANDOFF archaeology.
- **Definition of 95:** SelfTest pins claim matrix + inbox selection + optional-ack zombie refusal; conflict copy never tells the user to call `next_task` for report/block; docs match code; build/selftest green; Critic ≥95 with no Critical/in-scope High.
- **Dependencies:** none.

### Portfolio (ranked, Critic scan)
1. Claim-gate ACL vs documented intervention (**this track — CLOSED**)
2. Behavioral pull=receipt pins (folded via `TaskInboxPull`)
3. Claude/Codex channel honesty vs OpenCode connected
4. Claim↔audit coupling
5. Subsequent PTY nudge / silent busy
6. Docs ack fossils
7. UI state labels
8. ProviderDelivery façade leftovers

### Changed
- `TaskClaimPolicy.mayAdvance` / `mayOptionalAck` / conflict + already messages in `BridgeAuthority.swift`.
- `AppDelegate`: report/block use `mayAdvance`; optional `ack` uses `mayOptionalAck` only (no acknowledged-without-claim).
- `TaskInboxPull.select` pure inbox decision; `WindowManager.claimNextAssignedTask` mutates only after select.
- SelfTest: user/orch/worker/none claim matrix; partial claim; wrong claimedBy; optional ack refused on unclaimed; pull selection (empty, oldest, reentry, finishReceipt, foreign); user conflict copy free of `next_task`.
- `docs/runs.md`: claim-gate table + split ack row; stall text uses pull/claim.
- `RunCenter` stall comment aligned with pull=receipt.

### Verification
- Baseline: `swift build` ✓; selftest ✓ **502 passed, 0 failed**
- Closing slice: `swift build` ✓; selftest ✓ **520 passed, 0 failed**
- `git diff --check` ✓

### Critic (track score)
**Round 1:** 91/100 — Medium: user/orch bare ack could create acknowledged-without-claim zombie.
**Round 2 (final):** **96/100** — Medium closed; no Critical; no in-scope High.
Arithmetic (final): 100 −2 (top matrix skimmer risk, mitigated) −1 (orch message unpinned) −1 (no bridge-path pin for ack wiring) = 96.

Open Critical/High: **none**

Top residuals (out of track / Low): claim↔audit non-transactional; live multi-worker E2E Manual; future direct `acknowledgeTask` callers must stay gated.

### Status
- [x] track CLOSED at **96/100** — Critic authorized close; commit `4a0215a` pushed to `origin/main`
- Selftest **520 passed, 0 failed**

### Continuation
Next track (then closed below): Claude/Codex MCP channel honesty.

## Gauntlet — 2026-07-31 (track: Claude/Codex MCP channel honesty, CLOSED at `67fc1e4`)

### Track card
- **Problem:** Preflight treated Claude/Codex helper-present as MCP delivery proven; spawn said “wird zugestellt.”
- **In scope:** `ProviderChannelAssessment` capability tiers; `deliveryProof` ladder from task facts; honest bridge copy; SelfTest pins.
- **Out of scope:** Live Claude/Codex E2E; silent-busy; claim↔audit coupling.
- **Definition of 95:** injectReady ≠ worker proven; spawn/assign never “zugestellt”; capabilityTag vs deliveryProof split; Critic ≥95.
- **Dependencies:** none.

### Changed
- `ProviderMCPChannelTier` + pure `assess` with `capabilityTag` (`inject_ready` | `unavailable`) — never delivery state.
- `deliveryProof(for:)`: unclaimed → `inbox_pending_pull`; verified claim → `worker_claimed`; wired in `taskData`, spawn launch data, `next_task`, assign/retry.
- Spawn/assign/retry German copy: Inbox + Worker-Pull, “kein MCP-Live-Beweis”.
- **Card-level refuse** (`assignChannelRefuseMessage` / `retryChannelRefuseMessage`) uses failure polarity only — never inject_ready shortReason (Gemini lease-fail honesty).
- Spawn nil: channel refuse only when preflight false.
- SelfTest: Claude/Codex ±helper, OpenCode config, grok/qwen, copy pins, proof ladder, card-fail ≠ inject_ready pins.

### Verification
- Baseline: selftest ✓ **520 passed, 0 failed**
- Closing: `swift build` ✓; selftest ✓ **532 passed, 0 failed**
- `git diff --check` ✓

### Critic (track score)
**Round 1:** 88/100 — capability conflated with deliveryProof; worker_claimed dead; matrix incomplete.
**Round 2:** **96/100** — no Critical, no in-scope High.
**Skeptic follow-up:** inverted Gemini/Claude card-refuse copy fixed (`assignChannelRefuseMessage` / `cardChannelFailureReason`); claim-gate HANDOFF SHA restored to `4a0215a` only.
Arithmetic (round 2): 100 −2 (bridge wiring unpinned) −1 (legacy delivery names) −1 (terminal unclaimed label) = 96.

### Status
- [x] track CLOSED at **96/100** — Critic authorized close; code `67fc1e4` + skeptic-fix `fd3eac2`
- Selftest **532 passed, 0 failed**

### Continuation decision (next track card — not yet scored)
### Active track (queued): Claim fact vs audit/run-event coupling
- **Problem:** Claim fields and audit/run events are not one choke-point; crash mid-pull can leave acknowledged+claimed without matching trail events (HANDOFF residual).
- **In scope:** Single `recordInboxPull` path or pure reconstruction rules + SelfTest; no live E2E required.
- **Out of scope:** Full multi-worker live synthesis; canvas visual polish.
- **Definition of 95:** Pure reconstruction/order pins; no success path leaves verified claim without acknowledged (or documented recovery); Critic ≥95.
- **Dependencies:** none. **Status:** queued after channel-honesty close.

## Gauntlet — 2026-07-31 (track: Claim fact vs audit/run-event coupling, CLOSED at `c7cc7fd`)

### Track card
- **Problem:** Inbox pull mutated claim in WindowManager; AppDelegate freelanced audit/run events. Crash mid-pull could leave claimed without trail; finishReceipt did not re-signal trail; retry left trail mark set.
- **In scope:** Pure `TaskClaimTrail` (consistency, action, sideEffects payload, clearedForRetry); `claimNextAssignedTask` → PullResult; durable `claimTrailRecordedAt` (schema v10); AppDelegate emit-only-via-sideEffects + mark after emit; SelfTest matrix + source pins.
- **Out of scope:** Full SQLite↔jsonl atomicity; live multi-worker E2E; canvas.
- **Definition of 95:** needsFinishReceipt / recordFirstPull / reentry heal when mark nil / mark blocks double / retry clears mark; Critic ≥95.
- **Dependencies:** none.

### Changed
- `TaskClaimTrail`: Action, PullResult, Consistency, action(for:), sideEffects (full audit + runEventKindRaw), clearedForRetry.
- `claimNextAssignedTask` returns PullResult; trail never freelanced from didClaim bool alone.
- Durable `claimTrailRecordedAt` + SessionStore schema v10; mark after successful emit; reentry heals when mark missing.
- `retryTask` uses `clearedForRetry` (claim + trail mark).
- SelfTest: pure matrix, SQLite mark round-trip, AppDelegate/WM source pins; schema version pin → 10.

### Verification
- Baseline: selftest ✓ **532 passed, 0 failed**
- Closing: `swift build` ✓; selftest ✓ **554 passed, 0 failed**
- `git diff --check` ✓

### Critic (track score)
**Rounds:** 91 → 88 (retry mark High) → 94 → 93 → **95/100** final.
Arithmetic (final): 100 −2 (dual kind residual) −2 (weak contains pins residual) −1 (post-emit mark OOS atomicity) = 95.
Open Critical/High: **none**. Close authorized by Critic.

### Status
- [x] track CLOSED at **95/100** — Critic authorized close; commit `c7cc7fd` pushed
- Selftest **554 passed, 0 failed**

### Continuation decision (next track card — not yet scored)
### Active track (queued): Subsequent PTY nudge vs silent busy TUI
- **Problem:** Claude/Codex/Gemini subsequent wake = PTY + permit; silent busy TUI can still accept keystrokes or false non-receipt (HANDOFF residual).
- **In scope:** Honesty/queue/undelivered audit; pure permit pins; never paste task text; no perfect silent-busy oracle required.
- **Out of scope:** Perfect silence detection; full multi-worker live synthesis.
- **Definition of 95:** Permit/stale-callback matrix green; undelivered nudge audited; OpenCode stays control-only; Critic ≥95.
- **Dependencies:** none. **Status:** queued after claim-trail close.
