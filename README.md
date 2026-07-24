# PaintADE

PaintADE is a local Agent Desktop Environment for running and controlling cloud-based CLI agents from one native macOS app.

The core idea: keep the LLMs in their existing cloud CLIs, but wrap them in a native desktop shell with named agent sessions, floating windows, a dock, voice commands, and spoken feedback.

## Product Goal

A native Mac app where the user can say things like:

```text
Open a new Codex agent named Chase.
Tell Chase to plan the voice-control architecture.
Focus Chase.
Show all running agents.
```

PaintADE starts or controls the right terminal session, updates the layout, and confirms the action through audio feedback.

## Stack

- Desktop shell: native macOS (AppKit windows)
- Terminal surface: [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) (native terminal emulator + PTY)
- Language: Swift (SwiftPM)
- Local state: SQLite (planned)
- Speech-to-text: `SFSpeechRecognizer` (planned)
- Text-to-speech: `AVSpeechSynthesizer` (planned)

Mac-only by design.

## Current State

The native desktop is working:

- Full-screen agent desktop with an ambient background (its own Space, no flicker on Space switch)
- Freely draggable + resizable agent windows, each running a real PTY shell
- A dock to open agents (Codex, Claude, Gemini, Grok, Qwen, OpenCode)
- Clicking a provider opens a terminal that auto-launches that provider's CLI

The Swift app lives in `PaintADE-mac/`.

## Run

```bash
cd PaintADE-mac
swift run
```

## Docs

- [Product Spec](./local-agent-desktop-environment-spec.md)
- [Architecture Notes](./docs/architecture.md)
- [MVP Roadmap](./docs/mvp-roadmap.md)
