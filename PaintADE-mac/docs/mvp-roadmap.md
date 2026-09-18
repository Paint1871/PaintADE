# MVP Roadmap (historical)

> Diese Roadmap beschreibt die ursprüngliche Tauri-/React-Planung. Sie ist
> abgeschlossen bzw. überholt und keine Bauanleitung für den aktuellen Stand.
> PaintADE läuft heute nativ mit Swift/AppKit und dem peer-first-Vertrag; siehe
> [`docs/current-state.md`](./current-state.md) und
> [`docs/first-session.md`](./first-session.md).

## Phase 0: Repository Foundation

- Create the GitHub repository.
- Add product spec and architecture notes.
- Decide the initial desktop stack.
- Track the first implementation milestones.

## Phase 1: Desktop Shell Skeleton

- Scaffold the Tauri app.
- Render a basic workspace shell.
- Add an agent list and empty terminal area.
- Add local app settings.

## Phase 2: Terminal Runtime

- Embed xterm.js.
- Start a local shell through a PTY.
- Add CLI profiles for Codex, Claude, Gemini, Grok, and OpenCode.
- Create, name, focus, and stop sessions.

## Phase 3: Voice Command Loop

- Add push-to-talk recording.
- Add local speech-to-text.
- Parse simple commands into structured intents.
- Add system TTS confirmations.

## Phase 4: Agent Controls

- Send tasks to named agents.
- Focus named agents.
- Arrange one, two, or many agent panes.
- Store session state in SQLite.

## Phase 5: Lightweight Awareness

- Track latest task per agent.
- Keep recent terminal output.
- Detect waiting, running, failed, and completed-ish states.
- Answer basic status questions through voice.

## Phase 6: Daily-Use Polish

- Add layout presets.
- Add project desktops.
- Add keyboard shortcuts.
- Improve error states and confirmations.
- Add basic onboarding and configuration.

## First Milestone

The first milestone is complete when this works:

```text
User: Open a new Codex agent named Chase.
App: Opens a terminal session named Chase.
User: Tell Chase to plan the architecture.
App: Sends the task to Chase and says it did so.
User: Focus Chase.
App: Brings Chase to the main pane and confirms it.
```
