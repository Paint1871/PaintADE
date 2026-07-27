# PaintADE Productization Contract

This document is the implementation guardrail for the productization pass.
It deliberately freezes new platform features until the primary experience is
reliable, observable and pleasant.

## Hero Flow

1. The user gives one outcome-oriented goal in the Command Bar or by voice.
2. A visible lead agent accepts it and turns it into bounded worker work.
3. Workers appear on the canvas with a concrete assignment and expected
   result.
4. The user can understand each card at a glance: **startet, zustellung,
   arbeitet, wartet, ergebnis bereit, braucht Hilfe, CLI fehlt**.
5. The lead receives real reports, not inferred success, and presents a
   concise result. Browser research remains an explicit user-release path.

## Product Rules

- The Canvas is the stage for current work, not a general desktop.
- The Command Bar is the one primary entry point. Secondary controls are
  progressive disclosure.
- A task is never visually successful before an actual `done` report.
- Delivery, acknowledgement, blockers and failure must be visible without
  reading a terminal.
- MCP and the bridge are implementation details. They may appear in audit or
  diagnostics, not in normal task language.
- For Gemini, spawning a worker with its first task is the reliable main path
  (`--prompt-interactive` + MCP). Existing interactive cards remain a marked
  fallback until the provider exposes a native inbox.

## Non-goals During This Pass

- No new provider integration before the Gemini flow is repeatably solid.
- No new canvas metaphor, browser automation, memory system or autonomous
  background work.
- No completion state based only on terminal output, model prose or an
  unverified claim.

## Completion Gate

The pass is not complete until five end-to-end scenarios work without manual
terminal rescue: one-agent work, two-worker delegation, blocker/retry,
browser-release, and the same start via voice. Each scenario must make its
current state and next human decision apparent from the UI.
