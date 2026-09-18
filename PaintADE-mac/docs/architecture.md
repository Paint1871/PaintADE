# Architecture Notes

> **Stand:** 2026-08-06. Operative Produktwahrheit und Abnahmekriterien stehen in
> [`docs/current-state.md`](./current-state.md). Dieses Dokument beschreibt die
> Verantwortungsgrenzen der nativen Swift/AppKit-Implementierung.

## System Shape

PaintADE is a local desktop control layer around cloud-based CLI agents.

The app owns:

- windows and layouts
- terminal sessions
- session names and metadata
- voice command interpretation
- spoken confirmations
- local state, logs, audit and retention
- **Peer collaboration** (product default): direct peer messages, durable inbox
  state with transactional pull + SQL-CAS, delivery wakeups, spawn rollback /
  `partial` outcomes, and shared/thread/agent memory in SQLite. No elected
  orchestrator is required; spawn requires only a provider (name/task optional).
- **Provider MCP capability** per card: `native-mcp`, `cli-fallback`, or
  `unavailable` (single matrix in `ProviderDelivery` + docs).
- **Explicit Board compatibility**: file-backed workers + assignments under
  `boards/<session>/`, PTY envelopes with 90s fail-to-idle, CAS results. It is
  separate from the Peer bus and is not exposed through the MCP peer tool list.
- The former Claim-/Heavy-Run-/Orchestrator stack was removed; there is no
  `heavyRunsEnabled` switch or opt-in restore path.

The cloud CLIs own:

- model intelligence
- coding and reasoning behavior
- provider-specific authentication
- provider-specific tool permissions

## Main Components

### Desktop Shell

The desktop shell renders the workspace, agent panes, status bar, desktop switcher, and command surfaces.

It supports:

- focused agent view (temporary spotlight + focus rail)
- arrangement policies (manual / new-card / automatic) for agent and browser cards
- project desktops as separate canvas pages with live PTYs preserved
- shared Canvas world frames; camera navigation exists but is **frozen by default**
- agent list and session status indicators (including MCP capability on the title)

### Terminal Runtime

The terminal runtime owns PTY processes for each agent.

Responsibilities:

- start a CLI only in an existing workspace directory (deleted workspaces fail closed; no silent `$HOME` fallback when a workspace is set)
- stream PTY output into the native SwiftTerm terminal surface
- write user or voice-generated input into the PTY
- capture process identity for tree termination; fall back to direct-child cleanup when identity is missing
- detect process exit and bounded provider-launch timeouts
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
- latest peer activity
- recent terminal output
- layout position

### Voice Pipelines

PaintADE has two separate voice paths. They share the app authority and
confirmation gates, but they are not the same transport:

#### Fusion Voice

The short command/dictation pipeline has four stages:

1. Capture audio (push-to-talk).
2. Transcribe speech to text through the selected input engine: Auto,
   Grok STT via the existing OAuth session, Groq Whisper, or on-device macOS.
   Grok and Groq cloud failures fall back to the next available path.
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
voice by default. Its input transcription requests xAIs native
`grok-transcribe` path. It is started/stopped with `⌥⌘V` or the Pixel-Buddy and
uses native macOS audio plus a WebSocket; no browser/WebView is part of the
current voice transport. Its app tools remain app-owned and gated: list/spawn agents,
present previews, inspect/focus/close browser cards by metadata, send peer
messages, list stored image metadata and explicitly send an image reference,
confirmed close, unread peer summary, and scoped memory read/write. A manual
image drop into a terminal is only staged text and never enters the Peer bus.
It is role-neutral: no orchestrator needs to be elected.

While Realtime is active, normal TTS confirmations are suppressed to prevent
two voices speaking at once. Audio is back-pressured (latest frame only),
control traffic is separate, and handshake/request timeouts are finite. Stop
and connection failure share cleanup (including pending confirmations and TTS
suppression). `qwen3.5-omni-flash-realtime` is not the current implementation.

Fusion intent example:

```json
{
  "action": "send_task",
  "target": "Rumi",
  "text": "Plan the voice-control architecture."
}
```

### Safety Layer

The safety layer decides whether an action needs confirmation. It is a
classifier, **not** a shell sandbox: provider CLI rights remain a separate
boundary.

- After an optional Voice task rewrite, SafetyGate classifies the **exact final
  text** that would be sent (and the original). Harmless source + dangerous
  rewrite requires a new confirmation that quotes the final text.
- Typed, Fusion and Realtime confirmation paths share the same rules.
- Require confirmation for dangerous task patterns (e.g. `rm`, package installs,
  `git push` / force, process kill / agent close in default modes).

Normal diagnostics are content-free (`PaintADELog`); raw transcripts/tasks/model
bodies are only available with the local `PAINTADE_DEBUG_DIAGNOSTICS=1` switch.

### Orchestration Layer

PaintADE coordinates multiple agents through a stable peer protocol, not fuzzy conventions:

- **Peer bus:** agents address one another by stable ids or names; messages persist independently of the current PTY delivery attempt and expose `queued → delivered → processing → complete|failed`. User and Voice tasks are typed into the target terminal; that write is delivery. Agent-to-agent still uses a PTY inbox wake-up as a hint: the receiving agent calls `paintade_inbox` or `paintade peer_inbox`, which returns unread messages once (default 20, hard cap 50) inside a SQLite transaction, advances status with SQL compare-and-swap, and records `inbox_read_at`. A late wake failure may only annotate still-unread `queued` messages. Historical messages are fetched explicitly with `paintade_get_message`. Agents can answer with a direct message using `reply_to`.
- **Spawn:** only `provider` is required. Optional first task is a normal peer message; on persistence failure the new card is rolled back, or an explicit `partial` outcome with stable agent id is returned if layout cleanup cannot be saved.
- **Voice entry:** user voice messages take `sendPeerMessageFromUser` and are typed into the target terminal, with the Buddy shooting-star as the visible hand-off. The explicit Board compatibility path remains separate. Grok Realtime inbox is a non-consuming unread snapshot for open cards only.
- **Cross-agent memory:** `shared` memory is workspace-wide, `thread` memory is keyed by `conversation_id`, and `agent` memory is private to its owner. The app enforces scope access; the agents do not need a coordinator to share context. Terminal peer messages older than 90 days and memory older than 180 days are pruned; non-terminal messages are retained.
- **Ids:** every agent card and every peer message carries a stable UUID beside its display name. Agent ids persist with the window layout; addressing between agents uses exact ids, while name resolution remains only as a human/voice fallback.
- **Launch states:** cards report `created` → `ready`/`failed` as observed from the terminal (best effort — the provider CLI's "command not found" is a real failure signal; queued input is dropped there). Capability state is reported separately on the card.
- **Board lifecycle:** the explicit Board compatibility path uses its own
  assignment/result records and is not part of the PeerMessage lifecycle.

### Local Bridge

The `paintade` CLI talks to the running app over a token-protected request/response protocol:

- **Single instance:** one live PaintADE process owns the bridge directory via `flock` on `instance.lock`. A second instance fails closed before clearing inbox/outbox/session files. Ordered stop removes `session.json`; orphaned artifacts expire after a short TTL. CLI/MCP calls use a finite timeout.
- **Transport:** atomic files under `~/Library/Application Support/PaintADE/bridge/` — the CLI writes `inbox/<id>.req.json` (tmp + rename), the app answers `outbox/<id>.res.json`, the CLI polls. Requests execute at-most-once (unlink before handling), responses publish via rename so a poller never sees partial writes.
- **Capabilities:** identity is decided server-side from the presented secret, never claimed. Two classes (32 random bytes each, constant-time compared, SHA256-keyed in an in-memory per-launch registry): a USER capability published only in a 0600 `session.json` (plain terminals and external shells authenticate as the user), and per-card AGENT tokens injected only into provider PTYs (`PAINTADE_AGENT_TOKEN`; `PAINTADE_TOKEN` carries the same value — never the user token). `PAINTADE_AGENT_ID`/`_NAME` are display-only labels; mismatches against the resolved identity are audited (`bridge.identity-mismatch`). Missing/unknown identity grants *nothing* — the CLI fails instead of falling through to user rights in agent context. Peer ACL: agents may send messages, read their own inbox, complete messages addressed to them, and use shared/thread memory; the explicit Board ACL remains lead-bound for compatibility.
- **Trust boundary:** the user login session. 0700 dirs / 0600 files stop other accounts and casual browsing; a determined same-user process can still read `session.json` and thereby act as the user — documented limitation, not a solvable gap without a privileged helper.
- **Authority:** the app validates providers, resolves ids, applies the confirmation gate to dangerous tasks, and returns real ids/names/states. The legacy `paintade://` URL scheme stays registered for compatibility, but **every stateful URL command is refused and audited** (`url.rejected`) — a URL is unauthenticated input any process can send, so agent spawns, task delivery, browser opens and focus changes exist exclusively behind the capability bridge (`URLBridgePolicy`).

### Browser and Preview Boundary

Browser cards are private workspace surfaces. Agents may open HTTP/HTTPS
cards or a relative HTML preview in their workspace; local file previews are
temporary, while regular browser-card URL/title/geometry state may persist.
Page content is never sent to Voice or the Peer bus.

### Persistence

- SQLite schema setup and `busy_timeout` are fail-closed; a broken store does not
  pretend empty defaults.
- Layout saves are transactional; failures surface once as content-free UI
  feedback and audit. Debounce timing is owned by `PersistenceCoordinator`.
- New project folders are single validated components under
  `~/Documents/PaintADE-Projekte` (`ProjectPathPolicy`); real paths must stay
  under the base.
- Image artifacts live in a `0700` directory with `0600` files; workspace copies
  are never cleaned by app retention.

### Audit Trail

Every external action is logged compactly to `audit.jsonl`: bridge calls
(including rejected attempts), lifecycle events, peer delivery outcomes, Board
compatibility events, and YOLO toggles. Fields are who/what/target/outcome/time
plus non-sensitive detail — never message text, results, or page content. The
file rotates at 1 MiB or 30 days and keeps two owner-only archives.

## First Implementation Principle

Keep peer collaboration explicit.

The app owns identity, lifecycle, transport and trust boundaries; the agents own the work. Multi-agent coordination is real but protocol-bound: stable ids, durable message state, scoped memory, and an audit trail. Anything the app cannot verify stays "open", never "done".
