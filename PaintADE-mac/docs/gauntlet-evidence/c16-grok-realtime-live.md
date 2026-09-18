# C16 Grok Realtime live run

Date: 2026-08-11

The current signed debug bundle was copied to an isolated temporary bundle
identifier and support root. Voice was explicitly enabled, TTS was off, and
the existing local Grok OAuth session was selected for native Grok STT/
Realtime. The normal PaintADE defaults and workspace were not used.

Content-free process observations:

- Native controller start requested `grok-voice-latest` with voice `eve`.
- xAI client-secret acquisition completed sufficiently for the native
  WebSocket to open (`protocol=none`).
- The server emitted `session.created`, `conversation.created`, and
  `session.updated`; the session then remained alive through repeated provider
  `ping` events for more than 90 seconds.
- macOS Voice Processing/AEC was attempted and, when that route could not be
  started, the controller retried through the compatible non-AEC audio route
  (`code=0`).
- The run was stopped through the controller lifecycle; the process reported
  `stop requested active=true` and did not leave a provider process behind.

The run intentionally contains no spoken task, transcript, function-call
arguments, OAuth token, account identifier, or user-workspace path. The
remaining audio backpressure, output-gate, tool-batch, timeout, and stop
invariants are covered by the existing RuntimeBoundaryTests and the source
paths in `GrokRealtimeVoice.swift`.
