# PaintADE

PaintADE is a local Agent Desktop Environment for running and controlling cloud-based CLI agents from one desktop app.

The core idea is simple: keep the LLMs in their existing cloud CLIs, but wrap them in a local desktop shell with named agent sessions, clean layouts, voice commands, and spoken feedback.

## Product Goal

Build a local app where the user can say things like:

```text
Open a new Codex agent named Chase.
Tell Chase to plan the voice-control architecture.
Focus Chase.
Show all running agents.
```

PaintADE then starts or controls the right terminal session, updates the layout, and confirms the action through audio feedback.

## Initial Scope

The first version should focus on the product moment:

- start named CLI agents
- send tasks to an agent by voice
- focus and arrange agent windows
- answer simple status questions
- speak short confirmations back to the user
- keep local session state

The initial implementation will not try to build a full autonomous multi-agent planner. The first orchestrator is the local voice-control layer plus a lightweight session model.

## Planned Stack

- Desktop shell: Tauri
- UI: React or Svelte
- Terminal surface: xterm.js
- Process runtime: PTY bridge
- Local state: SQLite
- Speech-to-text: Parakeet or Whisper.cpp
- Text-to-speech: system TTS first, better local TTS later

## Docs

- [Product Spec](./local-agent-desktop-environment-spec.md)
- [Architecture Notes](./docs/architecture.md)
- [MVP Roadmap](./docs/mvp-roadmap.md)

