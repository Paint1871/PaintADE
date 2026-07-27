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

### Voice Pipeline

The voice pipeline has four stages:

1. Capture audio.
2. Transcribe speech to text.
3. Convert text into a structured command.
4. Execute the command and speak a short result.

The command router should produce structured intents instead of blindly typing recognized text into terminals.

Example:

```json
{
  "action": "send_task",
  "target": "Chase",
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

PaintADE coordinates multiple agents through a stable protocol, not fuzzy conventions:

- **Ids:** every agent card and every task carries a stable UUID beside its display name. Agent ids persist with the window layout (SQLite schema v5); addressing between agents uses exact ids (unique prefixes from 8 characters), name resolution remains only as a human/voice fallback.
- **Launch states:** cards report `created` → `ready`/`failed` as observed from the terminal (best effort — the provider CLI's "command not found" is a real failure signal; queued input is dropped there).
- **Task lifecycle:** one transition table (`TaskTransitions`) governs everything: `assigned` → `acknowledged` → `done | blocked | failed`, with `retry` (re-delivery + counter) and `cancel`. `done` without a result text is refused — the orchestrator cannot report success it did not observe.
- **Contracts:** the elected orchestrator receives a working contract built with the live team (decompose, delegate with expected outputs, verify before merging, never invent results). Agent-to-agent deliveries prepend a worker briefing: task id, parent, expected output, and the exact `paintade ack/report/block` commands.

### Local Bridge

The `paintade` CLI talks to the running app over a token-protected request/response protocol:

- **Transport:** atomic files under `~/Library/Application Support/PaintADE/bridge/` — the CLI writes `inbox/<id>.req.json` (tmp + rename), the app answers `outbox/<id>.res.json`, the CLI polls. Requests execute at-most-once (unlink before handling), responses publish via rename so a poller never sees partial writes.
- **Capabilities:** identity is decided server-side from the presented secret, never claimed. Two classes (32 random bytes each, constant-time compared, SHA256-keyed in an in-memory per-launch registry): a USER capability published only in a 0600 `session.json` (plain terminals and external shells authenticate as the user), and per-card AGENT tokens injected only into provider PTYs (`PAINTADE_AGENT_TOKEN`; `PAINTADE_TOKEN` carries the same value — never the user token). `PAINTADE_AGENT_ID`/`_NAME` are display-only labels; mismatches against the resolved identity are audited (`bridge.identity-mismatch`). Missing/unknown identity grants *nothing* — the CLI fails instead of falling through to user rights in agent context. ACL: users keep full rights, agents reach only their own tasks unless the registry marks them orchestrator (app-controlled role).
- **Trust boundary:** the user login session. 0700 dirs / 0600 files stop other accounts and casual browsing; a determined same-user process can still read `session.json` and thereby act as the user — documented limitation, not a solvable gap without a privileged helper.
- **Authority:** the app validates providers, resolves ids, applies the confirmation gate to dangerous tasks, and returns real ids/names/states. The legacy `paintade://` URL scheme stays registered for compatibility, but **every stateful URL command is refused and audited** (`url.rejected`) — a URL is unauthenticated input any process can send, so agent spawns, task delivery, browser opens and focus changes exist exclusively behind the capability bridge (`URLBridgePolicy`).

### Gemini MCP Facade

Gemini cards additionally receive a local stdio MCP server, `paintade-mcp`. It
is a structured facade over the same `paintade` bridge client — not a second
control plane and not a direct terminal-writing back door. Its tools cover
agent/task lifecycle, run events, browser opening and focus. The server is
registered under `~/.gemini/config/mcp_config.json` by the signed app bundle.

- The registration sets `PAINTADE_MCP_REQUIRE_AGENT_TOKEN=1`. Calls without
  the per-card token fail closed, so a standalone Gemini process cannot use
  `session.json` as ambient desktop authority.
- Tool calls inherit the card token, enter the existing BridgeServer, ACL,
  SafetyGate and audit trail, and return the bridge JSON envelope as MCP tool
  content. MCP therefore changes the *interface for the model*, not the trust
  boundary.
- New Gemini workers use `agy --prompt-interactive <briefing>` at launch.
  This avoids dropping the first assignment into a terminal while its TUI is
  still rendering. Assignments to already-running provider processes remain
  interactive until a provider exposes a native task-inbox API.

### Browser Research Boundary

Research cards are private and user-controlled. Agents may open cards and read their status, but page content flows to agents only through an explicit release dialog (target agent, optional task reference, user-edited summary). `ResearchRelease.payload` is the entire content path — no DOM access, no JS evaluation, no persisted page contents.

### Audit Trail

Every external action is logged compactly to `audit.jsonl`: bridge calls (including rejected attempts), lifecycle events, task transitions, research releases, YOLO toggles. Fields are who/what/target/outcome/time plus non-sensitive detail — never task text, results, or page content.

## First Implementation Principle

Keep orchestration explicit.

The app owns identity, lifecycle, transport and trust boundaries; the agents own the work. Multi-agent coordination is real but protocol-bound: stable ids, a strict task state machine, visible contracts, explicit user releases, and an audit trail. Anything the app cannot verify stays "open", never "done".
