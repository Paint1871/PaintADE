# Grok Realtime Voice in PaintADE

PaintADE can use the existing Grok Build CLI OAuth session for xAI Realtime
Voice. The long-lived OAuth credentials stay in `~/.grok/auth.json`; PaintADE
does not copy them into `~/Library/Application Support/PaintADE/config.json`.

## Setup

1. Install and log in to the Grok Build CLI once (`grok login --oauth`).
2. Open PaintADE → Settings → Connections and check the Grok-OAuth status.
3. Open Settings → Voice and choose a voice.
4. Click **Start Voice**, use `⌥⌘V`, click the Buddy, or use the Waveform
   control in the lower Command Dock. PaintADE shows the original pixel-art
   Voice Agent in the bottom-right corner and asks for microphone access when
   needed. The Dock control remains visible and shows off, starting, active,
   or error; the speech bubble is hidden in the current surface. `⌥Space`
   remains the Command Center shortcut.

PaintADE receives only a short-lived xAI Realtime client secret and uses it as
the native WebSocket's `Authorization: Bearer` credential. The native macOS
audio engine captures and plays PCM audio; URLSession carries the Realtime
WebSocket events. No local HTTP listener or browser/WebView is involved. The
native client exposes only the capabilities needed by the voice session:

- list open agents;
- present an HTML result preview from the current workspace or a local dev
  server;
- spawn a new Codex, Claude, Gemini, Grok, Qwen, or OpenCode agent as an idle
  card; a first task and `conversation_id` are optional and must be omitted
  unless the user assigned work in the same request — no orchestrator role is
  required; Voice must not invent a welcome, inbox-check, or initialize task;
  dangerous first tasks ask for the same confirmation as peer sends;
- list open browser cards with metadata only (id, title, URL, source and
  local-preview/focus status), focus a card by id/title, and close it with an explicit
  confirmation step — browser page contents are never exposed;
- read the current non-consuming peer snapshot for open agent cards (unread,
  non-terminal messages only; Board compatibility data is excluded);
- read/write shared PaintADE memory;
- send a peer message, with the existing confirmation mode enforced;
- close an agent, with an explicit confirmation step.

The Realtime inbox view follows the current peer contract without consuming an
agent's cursor: it only shows unread, non-terminal `PeerMessage` records whose
stable target ID belongs to an agent card that is currently open. Messages for
closed or replaced cards and Board compatibility data are excluded. An agent's
MCP `paintade_inbox` remains the consuming pull for agent-to-agent mail
(default 20, hard cap 50), while historical bodies are read explicitly with
`paintade_get_message` on the agent/MCP path. The Realtime inbox JSON has no
`body` field. A user or Voice send types the task into the target terminal
and marks that row delivered; an agent-to-agent PTY wake-up never consumes a
message. When a Grok tool returns
`confirmationRequired`, PaintADE waits for a classified user yes/no (spoken
completed turn or typed dock answer). A model `approved: true` is ignored.

Optional first tasks on `paintade_spawn_agent` use the same peer-spawn path as
CLI/MCP (rollback or explicit `partial` on first-message failure). Opening a
card without explicit work stays idle: no PeerMessage and no PTY wake-up.
Voice must not poll inbox, memory, or agent lists at session start. User/Voice
send, dangerous first-task, agent-close and browser-close confirmations share
one 20-second slot and keep the original Command Dock feedback entry. A second
gated action is rejected; agent-to-agent bridge sends remain intentionally
ungated. A connection drop clears pending confirmations and restores normal
TTS.

The configured model defaults to `grok-voice-latest`; the model alias is kept
in PaintADE config so xAI can move the underlying voice snapshot without a
PaintADE update. Voice usage still counts against the limits of the connected
Grok subscription/account.

## Runtime limits

- Outbound audio is back-pressured: only the latest frame is retained when the
  socket stalls (`GrokAudioSendBuffer` capacity 1); control/tool traffic uses a
  separate queue so it is not blocked behind audio.
- Native input first tries macOS Voice Processing/AEC. Some macOS routes change
  the input channel layout when AEC is enabled and cannot start PaintADE's
  mono Realtime chain; PaintADE retries without AEC and keeps a local output
  gate that blocks microphone uploads while the assistant is speaking.
- Handshake and client-secret request timeouts are finite (15s).
- `finishStart` / stop share the same cleanup path (socket, audio, pending
  buffers). Dock, Buddy and TTS-suppression state reset together.

## Usage protection

The Voice Agent has no separate wake/sleep mode. It is started and stopped
from the Buddy, the lower Command Dock, the Voice menu or `⌥⌘V`. Internally, two
minutes without detected speech end the Realtime WebSocket, microphone tap,
and native audio engine by default; the Buddy remains available and Voice can
be started again normally.
The timeout can be changed in `config.json` with
`grokRealtimeIdleTimeoutSec` (`0` disables automatic stopping, maximum `3600`).

## Credential behavior

When the CLI access token is close to expiry, PaintADE uses the OIDC refresh
metadata already present in `auth.json`, updates that same owner-only file via
the restricted atomic writer, and never logs or displays token material. If
the session is missing or invalid, the Settings button starts the Grok CLI
OAuth flow.

## Source reference

The OAuth/session shape is informed by the MIT-licensed
[`pi-spacexai` project](https://github.com/richardanaya/pi-spacexai) and the
current [xAI Speech-to-Speech](https://docs.x.ai/developers/model-capabilities/audio/speech-to-speech)
and [ephemeral-token](https://docs.x.ai/developers/model-capabilities/audio/ephemeral-tokens)
flows. PaintADE's native audio/WebSocket client and tool bridge are implemented
locally and are not a copy of the Pi agent runtime.
