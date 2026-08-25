# PaintADE

PaintADE is a local Agent Desktop Environment for running and controlling cloud-based CLI agents from one native macOS app.

The core idea: keep the LLMs in their existing cloud CLIs, but wrap them in a native desktop shell with named agent sessions, floating windows, an in-app dock, voice commands, and spoken feedback.

For the current implementation and contributor handoff, read [`docs/current-state.md`](./docs/current-state.md) first.

## Product Goal

A native Mac app where the user can say things like:

```text
Open a new Codex agent named Rumi.
Tell Rumi to plan the voice-control architecture.
Focus Rumi.
Show all running agents.
```

PaintADE starts or controls the right terminal session, updates the layout, and confirms the action through audio feedback.

## Stack

- Desktop shell: native macOS (AppKit windows)
- Terminal surface: [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) (native terminal emulator + PTY)
- Language: Swift (SwiftPM)
- Local state: SQLite (system library, no extra dependency)
- Speech-to-text: Groq Whisper (cloud, optional) with on-device `SFSpeechRecognizer` fallback
- Text-to-speech: configurable **Grok TTS** (xAI OAuth, same voice id as Realtime), Qwen TTS, [Piper](https://github.com/rhasspy/piper), or `AVSpeechSynthesizer` fallbacks
- Voice coordinator: **Fusion** lanes (command / dictate / converse / clarify) — parser first, LLM router second, SafetyGate always
- Voice setup: see [VOICE-SETUP.md](./PaintADE-mac/VOICE-SETUP.md)

Mac-only by design. The current product language is English-only for commands, UI copy, and spoken feedback.

## Current State

The native desktop is working:

- Full-screen agent desktop in its own Space (no flicker on Space switch) with a **custom wallpaper**: pick any photo via View ▸ **Choose wallpaper…** or Settings; dropping an image onto the canvas now routes it into the Buddy's pixel-art image inventory instead. A baked scrim/gradient/vignette keeps glass and text readable over any wallpaper, with the ambient gradient as fallback
- **Image reference flow**: drag images onto the PaintADE canvas, let the Buddy hold one or several pixel-glass thumbnails, click the held thumbnail to expand the upward tray, double-click a thumbnail for an in-app preview, then drag an image into an agent terminal. The manual drop only copies the image into that workspace and inserts a non-submitting reference so the user can write the prompt; it does not create a PeerMessage or wake the agent. An explicit Grok Voice request can list stored images and send one by stable `image_id` together with a PeerMessage. Each thumbnail has a delete control that removes the stored artifact.
- **Liquid Glass** surfaces (Tahoe-style): real `NSGlassEffectView` on macOS 26 (material-based fallback below), restrained translucent dark glass with a thin rim — agent windows, the command bar, and the listening pill
- Freely draggable + resizable agent windows with a subtle top-right close control (rather than prominent traffic lights), each running a real PTY shell; closing asks for confirmation unless disabled in the safety settings, and a missing provider CLI is shown quietly in that window's title
- **Command bar** at the bottom (replaces the old icon dock): a compact, flat glass toolbar with mic status, the canonical typed-command field, project dropdown, Spotlight trigger, a "+" menu for the six CLIs plus plain terminals, and a gear menu for safety settings. **YOLO** is an explicit opt-in mode that automatically accepts the app's current task/close confirmations.
- **Integrated Spotlight-style launcher** via the dock search button or **⌥Space** (no extra permissions): the same command field stays focused while compact fuzzy suggestions grow upward from the dock. ↑↓ selects, Tab autocompletes, Enter opens the selected result, Esc closes, and ⌘Enter sends the raw text through the normal command ingress. It closes on click outside or app switch; selected actions use the same ephemeral command feedback.
- **Typed input** shares the voice pipeline: Enter dispatches smart — intent first ("focus Rumi"), then provider shortcut ("codex" → Codex CLI, "agy" → Gemini), then the LLM router, then chat-fallback to the focused agent; the SafetyGate covers typed input too
- **Projects**: a project is a folder — new ones land in `~/Documents/PaintADE-Projekte/<name>` (or open any existing folder); project switching keeps each project's live terminal cards/PTYs on its own page, new agent windows start inside the current project, and each window remembers its own folder across relaunches
- **First-run onboarding**: an empty workspace opens a versioned guided flow instead of creating default agents automatically; it checks provider CLIs, lets the user choose a project, starts one agent, and sends a fixed first PeerMessage with durable status feedback. Existing layouts restore directly; the flow can be reopened from **View → Open onboarding again…**
- **Plain terminals**: first-class windows with a bare shell (Fenster ▸ Neues Terminal, or type "terminal")
- **Two voice paths:** Fusion push-to-talk uses **hold Control** and release-to-send; native Grok Realtime Voice starts/stops with **⌥⌘V** or the Pixel-Buddy. Barge-in stops normal TTS; while Realtime is active, normal PaintADE confirmations are suppressed so two voices do not overlap.
- Natural English voice commands — polite wrappers ("Tell Rumi to …"), recipients anywhere in the sentence, pronouns ("Tell them to …"), bare names ("Rumi" → focus), with tiered fuzzy name matching and compatibility aliases for existing German transcripts
- Conversation layer: what the keyword parser can't resolve goes to a Groq-hosted LLM intent router — novel phrasings work, greetings get a spoken answer ("Hello!" → "Rumi and Keno are open — what can I do for you?"), and cut-off sentences can be finished in the next turn
- Safety: dangerous task text (`rm`, `git push`, `sudo`, …) and closing agents ask for spoken confirmation first ("Yes, do it." / "No") — see the safety model in the spec
- Agent awareness: real status answers from terminal activity ("Rumi is still working — latest: …", "Keno is done and waiting for your reply")
- Spoken English confirmations for every action (butler-toned, ≤ 2 sentences)
- **Canvas arrangement policy:** Settings ▸ `Workspace` offers `Manual` (default), `New cards only` (only the incoming agent or browser gets a layout slot), and `Automatic` (reflows agent and browser cards on open/close/restore). The explicit `Window ▸ Arrange windows automatically` command always remains available. Every policy preserves the current Canvas camera.
- **Canvas navigation:** the canonical world-frame/camera implementation remains in the codebase, but navigation is **frozen by default** (`canvasNavigationEnabled=false`) while the current desktop uses the plain 1:1 arrangement surface. Scroll/pinch are therefore no-ops unless the local config explicitly enables the feature; the explicit arrange command remains available.
- **In-app research browser:** open it from `+`, `Window ▸ New browser`, Command search, typed `Browser`, or voice ("Open a browser"); it has an address bar, search handling, back/forward, reload and native web gestures, and moves/zooms with the Canvas. URL, title and card geometry persist across relaunches; regular browser navigation accepts HTTP/HTTPS only. Relative `.html`/`.htm` files are available through the separately scoped, temporary `paintade_preview` path. A browser launched through an agent's local client is visibly and persistently attributed to that agent, without saving cookies or page contents.
- **Multi-agent collaboration (peer product path):** agents are equal peers. No agent must be elected as orchestrator, and no large orchestration manual is injected. Every provider card gets the `paintade` client in `PATH` over the **token-protected bridge**. Voice messages now enter the same peer bus as agent messages. Peer messages persist as `queued → delivered → processing → complete|failed`; a wake-up only signals availability, while `paintade_inbox` returns unread messages once (default 20, hard cap 50) in a SQLite transaction with SQL-CAS, and history is addressed with `paintade_get_message`. Shared, thread-scoped and agent-scoped memory persist in SQLite (schema v12). Delegated spawns inherit the PaintADE workspace anchor so new cards stay in the PaintADE Space.
  - Peer CLI: `paintade peer_spawn <provider> [name] [--task "…"] [--thread <conversation_id>]` · `paintade peer_send <name-or-id> "…"` · `paintade peer_inbox` · `paintade peer_get <message-id>` · `paintade peer_complete <message-id> <processing|complete|failed>` · `paintade memory_write/read/search`
  - MCP peer tools: `paintade_list_agents`, `paintade_spawn`, `paintade_send`, `paintade_inbox`, `paintade_get_message`, `paintade_complete_message`, `paintade_memory_write`, `paintade_memory_read`, `paintade_memory_search`.
  - Explicit Board compatibility remains available through `spawn`, `assign`, `result`, `collect`, and `board`; it is separate from Peer/MCP messages and is not advertised by the MCP server.
  - **Capability model:** provider agent cards authenticate with per-card tokens (`PAINTADE_AGENT_TOKEN`) and may send peer messages, read their own inbox, complete messages addressed to them, and use shared/thread memory. Plain terminals and external shells authenticate as the real user via the per-launch capability in `session.json`. A claimed agent id is advisory only (mismatches are audited as `bridge.identity-mismatch`); an absent identity grants *nothing* — stripping env vars makes calls fail instead of escalating. Documented boundary: the user login session — 0700/0600 keep other accounts and casual browsing out, a determined same-user process can still read `session.json` (that process has the user's powers anyway)
  - **Provider MCP capability:** cards show `native-mcp`, `cli-fallback`, or `unavailable` in their title. Claude/Codex/OpenCode use the native helper when available; Gemini/Qwen require a workspace lease for native MCP; other providers use the protected CLI fallback when available. The complete matrix is in [`docs/current-state.md`](./docs/current-state.md).
  - Peer messages use their own durable lifecycle; Board assignments, when used, remain an explicit compatibility path and are not Peer messages.
- **Controlled browser previews:** agents open HTTP/HTTPS browser cards or relative HTML previews in their workspace. PaintADE does not expose page contents to Voice, inject them into Peer messages, or persist them as research releases.
  - **Grok Realtime tools:** the native Voice Agent can list/spawn agents without an orchestrator, present HTML previews, inspect/focus/close browser cards by metadata, close agents with a confirmation step, send peer messages, read the non-consuming unread peer snapshot for currently open cards, and read/write shared memory. Dangerous voice sends and optional first tasks use the shared confirmation slot; Board compatibility data is not part of that inbox view.
  - **Two separate YOLO settings:** *App YOLO* (`App safety`) skips PaintADE's own task/close confirmations; *CLI YOLO* (`Agent rights`) applies provider permission flags to new windows only — session-scoped, never written into provider configs, and Codex is loudly badged `YOLO · UNSANDBOXED`. User-originated external delegation stays gate-protected by default; internal agent-to-agent peer messages use their separate capability path
- **Audit trail:** external actions (bridge calls, rejected attempts, spawns/failures, peer delivery, Board compatibility, YOLO toggles) are logged compactly — who/what/outcome/time, never message text, transcript, model output, HTTP body or page content — to `~/Library/Application Support/PaintADE/audit.jsonl`. The file rotates at 1 MiB or 30 days and keeps two owner-only archives; see [Test- und Privacy-Runbook](./docs/testing.md)
- **Mission Control:** View ▸ **Mission Control…**, command search, **+**, or Settings ▸ `Activity` opens a movable two-tab map with a close button: Team (agents and browser cards) and Notes (shared workspace notes). Notes persist after terminals close; add and delete are visible, the body expands on click. The sticky note remains its own panel. Sending that note types it into the focused agent terminal on the same user path as the command dock; it does not become an inbox wake-up. Message bodies and web-page content do not enter the persisted overview.
- Session persistence: the desktop layout (open windows incl. stable agent ids, positions, sizes) and peer state are saved to SQLite (schema v12) and restored on launch. Terminal peer messages older than 90 days and memory entries older than 180 days are retained only according to the documented cleanup policy; active/non-terminal messages are not removed
- Bridge single-instance lock, fail-closed SQLite, transactional peer inbox with SQL-CAS, spawn rollback/`partial` on first-message failure, project-path policy under `~/Documents/PaintADE-Projekte`, content-free logs (`PAINTADE_DEBUG_DIAGNOSTICS=1` local only), and documented retention (audit / peer / memory / image permissions)
- SafetyGate re-classifies the **final** text after an optional Voice rewrite; a rewrite is not a shell sandbox
  - The former Claim-/Heavy-Run-/Orchestrator stack is removed. Headless verification: `swift test` (**93 XCTest cases**), `swift run PaintADE --selftest` (**75** current-contract checks), `swift run PaintADEMCP --selftest`; CI in `.github/workflows/macos.yml`. Live provider/OAuth/mic remain manual (`docs/testing.md`)

The Swift app lives in `PaintADE-mac/`.

## Run

```bash
cd PaintADE-mac
swift build
swift test
swift run PaintADE --selftest
swift run PaintADEMCP --selftest
```

For voice control (microphone + speech recognition permissions), launch the signed
bundle instead — `swift run` cannot request those permissions:

```bash
cd PaintADE-mac
./build_app.sh debug
open PaintADE.app
```

## Docs

- **[Current State](./docs/current-state.md)** — canonical current implementation and agent handoff
- **[First session / happy path](./docs/first-session.md)** — peer-first entry path
- **[Test- und Privacy-Runbook](./docs/testing.md)** — XCTest, CI, Selftests, Retention
- **[v1 Ship Bar](./docs/v1-ship-bar.md)** — Lifetime 25–50 $, Gate A/B/C, Scope
- [Architecture Notes](./docs/architecture.md)
- [Voice Setup](./PaintADE-mac/VOICE-SETUP.md)
- [Grok Realtime Voice](./docs/grok-realtime-voice.md)
- [Handoff](./HANDOFF.md) — operational state for contributors (`READ FIRST` is current; later sections may be historical)
- [Product Spec](./local-agent-desktop-environment-spec.md) (historical sketch — not the running contract)
- [Gate A Run Log](./docs/gate-a-run-log.md) — historisches Protokoll der 10×-Live-Lauf-Planung
- [Historische Runs: Autorisierung, Grenzen, Isolation](./docs/runs.md) (German)
- [MVP Roadmap (historical)](./docs/mvp-roadmap.md)
- [MCP / Voice Audit (historical)](./docs/mcp-voice-audit-2026-08-01.md)
