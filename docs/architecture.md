# Architecture Notes

## System Shape

PaintADE should be a local desktop control layer around cloud-based CLI agents.

The app owns:

- windows and layouts
- terminal sessions
- session names and metadata
- voice command interpretation
- spoken confirmations
- local state and logs
- **Peer collaboration** (product default): direct peer messages, durable inbox state, delivery wakeups, and shared/thread/agent memory in SQLite. No elected orchestrator is required.
- **Legacy board orchestration** (compatibility path): file-backed workers + assignments under `boards/<session>/`, PTY envelopes with 90s fail-to-idle, CAS results — see `docs/lightweight-board-orchestration-design.md`
- **Heavy runs** (parked by default via `heavyRunsEnabled: false`): RunCenter, claim/ack, G1–G8 — code retained for opt-in restore

The cloud CLIs own:

- model intelligence
- coding and reasoning behavior
- provider-specific authentication
- provider-specific tool permissions

## Main Components

### Desktop Shell

The desktop shell renders the workspace, agent panes, status bar, desktop switcher, and command surfaces.

It should support:

- focused agent view
- split layouts
- grid layouts
- project desktops
- agent list
- session status indicators

### Terminal Runtime

The terminal runtime owns PTY processes for each agent.

Responsibilities:

- start a CLI in a workspace
- stream output into xterm.js
- write user or voice-generated input into the PTY
- detect process exit
- store recent output for summaries and status

### Session Registry

The session registry is the app's lightweight awareness layer.

Each session should track:

- id
- display name
- provider
- workspace path
- current desktop
- process status
- latest task
- recent terminal output
- layout position

### Voice Pipelines

PaintADE has two separate voice paths. They share the app authority and
confirmation gates, but they are not the same transport:

#### Fusion Voice

The short command/dictation pipeline has four stages:

1. Capture audio (push-to-talk).
2. Transcribe speech to text (Groq Whisper, on-device fallback).
3. Route into a **Fusion lane** — command / dictate / converse / clarify  
   (keyword parser first, LLM intent router on miss).
4. Execute only through app tools + SafetyGate, then speak through the
   configured TTS cascade (Grok TTS, Qwen, Piper, system fallback).

Lanes:

- **command** — structured desktop control (`focus`, `open`, `send_task`, …)
- **dictate** — raw text into an agent terminal (still gated)
- **converse** — questions / smalltalk; `status` / `show_all` run as real tools
- **clarify** — short spoken follow-up

The command router produces structured intents instead of blindly typing
recognized text into terminals.

#### Grok Realtime Voice

Grok Realtime is the native voice-to-voice path. It uses the existing OAuth
session in `~/.grok/auth.json`, the `grok-voice-latest` model alias and `eve`
voice by default. It is started/stopped with `⌥⌘V` or the Pixel-Buddy and uses
native macOS audio plus a WebSocket; no browser/WebView is part of the current
path. Its mutating tools remain app-owned and gated: list/spawn agents, send
peer work, confirmed close, reports/messages/open-task summary, and scoped
memory read/write. It is role-neutral: no orchestrator needs to be elected.

While Realtime is active, normal TTS confirmations are suppressed to prevent
two voices speaking at once. `qwen3.5-omni-flash-realtime` is not the current
implementation.

Fusion intent example:

```json
{
  "action": "send_task",
  "target": "Rumi",
  "text": "Plan the voice-control architecture."
}
```

### Safety Layer

The safety layer decides whether an action needs confirmation.

Require confirmation for:

- deleting files
- killing processes
- running arbitrary shell commands outside an agent session
- package installs
- git push or release actions
- exposing secrets
- sending large tasks to many agents at once

### Orchestration Layer

PaintADE coordinates multiple agents through a stable peer protocol, not fuzzy conventions:

- **Peer bus:** agents address one another by stable ids or names; messages persist independently of the current PTY delivery attempt and expose `queued → delivered → processing → complete|failed`. A PTY/control wake-up is only a hint and never consumes the message. The receiving agent calls the MCP tool `paintade_inbox` or the CLI command `paintade peer_inbox`; that call returns unread messages once (default 20, hard cap 50) and records `inbox_read_at`. Historical messages are fetched explicitly with `paintade_get_message`. Agents can answer with a direct message using `reply_to`.
- **Voice entry:** user voice messages take the same peer path through `sendPeerMessageFromUser`; legacy bridge/task calls remain isolated so an agent capability can never be confused with user voice authority.
- **Cross-agent memory:** `shared` memory is workspace-wide, `thread` memory is keyed by `conversation_id`, and `agent` memory is private to its owner. The app enforces scope access; the agents do not need a coordinator to share context.

- **Ids:** every agent card and every task carries a stable UUID beside its display name. Agent ids persist with the window layout (SQLite schema v5); addressing between agents uses exact ids (unique prefixes from 8 characters), name resolution remains only as a human/voice fallback.
- **Launch states:** cards report `created` → `ready`/`failed` as observed from the terminal (best effort — the provider CLI's "command not found" is a real failure signal; queued input is dropped there).
- **Legacy task lifecycle:** the board transition table (`TaskTransitions`) still governs old assignment flows: `assigned` → `acknowledged` → `done | blocked | failed`, with `retry` and `cancel`. It is not the peer product contract.

### Local Bridge

The `paintade` CLI talks to the running app over a token-protected request/response protocol:

- **Transport:** atomic files under `~/Library/Application Support/PaintADE/bridge/` — the CLI writes `inbox/<id>.req.json` (tmp + rename), the app answers `outbox/<id>.res.json`, the CLI polls. Requests execute at-most-once (unlink before handling), responses publish via rename so a poller never sees partial writes.
- **Capabilities:** identity is decided server-side from the presented secret, never claimed. Two classes (32 random bytes each, constant-time compared, SHA256-keyed in an in-memory per-launch registry): a USER capability published only in a 0600 `session.json` (plain terminals and external shells authenticate as the user), and per-card AGENT tokens injected only into provider PTYs (`PAINTADE_AGENT_TOKEN`; `PAINTADE_TOKEN` carries the same value — never the user token). `PAINTADE_AGENT_ID`/`_NAME` are display-only labels; mismatches against the resolved identity are audited (`bridge.identity-mismatch`). Missing/unknown identity grants *nothing* — the CLI fails instead of falling through to user rights in agent context. Peer ACL: agents may send messages, read their own inbox, complete messages addressed to them, and use shared/thread memory; the legacy board ACL remains lead-bound for compatibility.
- **Trust boundary:** the user login session. 0700 dirs / 0600 files stop other accounts and casual browsing; a determined same-user process can still read `session.json` and thereby act as the user — documented limitation, not a solvable gap without a privileged helper.
- **Authority:** the app validates providers, resolves ids, applies the confirmation gate to dangerous tasks, and returns real ids/names/states. The legacy `paintade://` URL scheme stays registered for compatibility, but **every stateful URL command is refused and audited** (`url.rejected`) — a URL is unauthenticated input any process can send, so agent spawns, task delivery, browser opens and focus changes exist exclusively behind the capability bridge (`URLBridgePolicy`).

### Browser Research Boundary

Research cards are private and user-controlled. Agents may open cards and read their status, but page content flows to agents only through an explicit release dialog (target agent, optional task reference, user-edited summary). `ResearchRelease.payload` is the entire content path — no DOM access, no JS evaluation, no persisted page contents.

### Audit Trail

Every external action is logged compactly to `audit.jsonl`: bridge calls (including rejected attempts), lifecycle events, task transitions, research releases, YOLO toggles. Fields are who/what/target/outcome/time plus non-sensitive detail — never task text, results, or page content.

## First Implementation Principle

Keep peer collaboration explicit.

The app owns identity, lifecycle, transport and trust boundaries; the agents own the work. Multi-agent coordination is real but protocol-bound: stable ids, durable message state, scoped memory, explicit user releases, and an audit trail. Anything the app cannot verify stays "open", never "done".
