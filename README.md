# PaintADE

PaintADE is a local Agent Desktop Environment for running and controlling
cloud-based CLI agents from one desktop canvas on macOS, Linux, and Windows.

The core idea: keep the LLMs in their existing cloud CLIs, but wrap them in a
native desktop shell with named agent sessions, floating windows, an in-app
dock, an in-app browser, and spoken feedback.

## Repository layout

This repository holds two implementations of the same product:

| Folder | What it is |
| --- | --- |
| [`PaintADE-all/`](./PaintADE-all) | The cross-platform desktop app (Tauri 2 + React 19 + Rust). Shipping path on macOS, Linux and Windows. |
| [`PaintADE-mac/`](./PaintADE-mac) | The original native macOS implementation (Swift/AppKit). Kept as the behavioural reference for the port. |

Branches: `main` carries both projects. The standalone Swift-only state is
preserved on the `mac` branch.

## Product goal

A PaintADE desktop where the user can type things like:

```text
Open a new Codex agent named Rumi.
Tell Rumi to plan the voice-control architecture.
Focus Rumi.
Show all running agents.
```

PaintADE starts or controls the right terminal session, updates the layout,
and reports every step in the command-feedback strip above the dock.

## Stack

**`PaintADE-all/`** — the shipping desktop:

- Desktop shell: Tauri 2
- UI: React 19 + TypeScript + Vite
- Host: Rust control plane with SQLite, file-RPC bridge, and peer lifecycle
- Terminal surface: xterm.js attached to host-owned Unix PTY / Windows ConPTY
  sessions, with a per-card find bar (⌘F / Ctrl+F) over scrollback
- Shared packages: `packages/protocol` and `packages/ui`
- CI: `.github/workflows/desktop.yml` (fmt / clippy / tests on Ubuntu, Windows, macOS) plus a signed release job on `desktop-v*` tags (`tauri-action`, `TAURI_SIGNING_PRIVATE_KEY` secret) — the in-app updater checks GitHub Releases `latest.json`

**`PaintADE-mac/`** — the Swift/AppKit reference:

- Native `NSGlassEffectView` surfaces, real PTYs, Grok Realtime voice, Fusion
  push-to-talk, Buddy sprite, global hotkeys, macOS Spaces integration
- CI: `.github/workflows/macos.yml`

The port design and parity tracking live in
[`PaintADE-all/docs/cross-platform-tauri-port.md`](./PaintADE-all/docs/cross-platform-tauri-port.md)
and [`PaintADE-all/docs/cross-platform-remaining-prs.md`](./PaintADE-all/docs/cross-platform-remaining-prs.md).
Product language is English-only.

## Feature surface

- **Full-screen agent desktop** with custom wallpaper, scrim/gradient/vignette
  and pixel-glass card chrome.
- **Floating agent cards**: freely draggable and resizable, each running a real
  PTY shell; closing asks for confirmation unless disabled in the safety
  settings, and a missing provider CLI is shown quietly in the card title.
  An amber **waiting** badge marks an agent that has gone quiet at a prompt —
  with an OS notification while a task is in flight and the window is
  unfocused. **Ctrl+Tab** cycles keyboard focus across cards (Shift reverses);
  dropping a file onto a card types its quoted path into the terminal without
  executing it.
- **Command dock** at the bottom: the canonical typed-command field, project
  picker, Spotlight-style search trigger, a **+** menu for the provider CLIs
  plus plain terminals and the research browser, and access to safety settings.
- **Command search** via the dock search button or **⌥Space**: fuzzy
  suggestions grow upward from the dock, ↑↓ selects, Tab autocompletes, Return
  opens, Esc closes, ⌘Return sends raw text.
- **Typed + voice input** share one ingress: intent first ("focus Rumi"), then
  provider shortcut, then the LLM router, then chat-fallback to the focused
  agent; German and English phrasings are recognised; the SafetyGate covers
  typed input too.
- **Command feedback strip**: a session-only status line above the dock tracks
  routing → confirmation → delivery → work → completion per command; the
  history expands on click, closes on Esc or click-outside, and can be hidden
  entirely in Settings.
- **Grok voice**: Realtime speech through the Grok CLI's OAuth session —
  spoken commands drive the same bridge dispatch as typed input (spawn,
  assign, focus, previews, memory, peer messages) and share the single 20 s
  confirmation slot; a standalone TTS engine speaks short status lines such
  as "Rumi needs your attention" while Realtime is off. A configurable global
  **push-to-talk** key (default F6, Settings → Voice — press-to-capture
  field, no accelerator syntax to type) runs the same
  start/stop path — hold anywhere to talk, release to stop. Microphone
  capture and tokens stay in the native host; the webview only sees
  transcripts and playback blobs.
- **Now-playing mini-player**: an ambient pill in the canvas corner shows the
  current track (Spotify/Music on macOS, any MPRIS player on Linux, GSMTC on
  Windows) with album artwork — clicking it opens the player app; hover or
  focus expands it into previous / play-pause / next plus a scrub-able seek
  bar. The host pushes changes on an adaptive cadence — track switches appear
  near-instantly. An opt-in **agenda chip** (Settings → Workspace) shows
  the next calendar event — EventKit via `osascript` on macOS, `khal` on
  Linux — at the same ambient cadence.
- **Terminal find**: ⌘F (Ctrl+F on Linux/Windows) opens a per-card search bar
  over the scrollback — incremental highlights, Enter/Shift+Enter or the
  buttons cycle matches, Esc returns focus to the shell. HTTP/HTTPS URLs in
  terminal output are clickable and open as research cards; an optional
  screen-reader mode (Settings → Workspace → Accessibility) mirrors the
  buffer for assistive tech.
- **Editor cards** (optional, `editorCardsEnabled`): session-only CodeMirror
  cards over workspace files — click the header title to switch files, a dot
  marks unsaved changes, and switching or closing dirty asks first. They
  intentionally do not persist across restarts.
- **Signed auto-updates**: a quiet check runs ~30s after launch and manual
  checks live in Settings → Overview → Updates — download and install in
  place with a status line; release builds are signed in CI — the private
  key never enters the repository. A subtle completion chime (Settings →
  Workspace) sounds when a task finishes while the window is unfocused.
- **Projects**: a project is a folder under `~/Documents/PaintADE-Projekte/<name>`;
  switching keeps each project's live terminal cards on its own page.
- **Focus mode**: one enlarged card with a right-side rail of the remaining
  agents and browsers; the overview shows every card at once.
- **Overview / arrange policies**: `Manual`, `New cards only`, or `Automatic`
  reflow for agent and browser cards, plus the explicit arrange command.
- **In-app research browser**: HTTP/HTTPS cards with address bar, search,
  back/forward, reload; URL, title and geometry persist. Local `.html`/`.htm`
  previews run in a sandboxed, token-gated loopback iframe.
- **Multi-agent collaboration (peer product path)**: equal peers, no forced
  orchestrator. Every provider card gets the `paintade` client in `PATH` over
  the token-protected bridge. Peer messages persist as
  `queued → delivered → processing → complete|failed`; `paintade_inbox` returns
  unread messages once in a SQLite transaction with SQL-CAS. Shared,
  thread-scoped and agent-scoped memory persist in SQLite.
  - Peer CLI: `paintade peer_spawn <provider> [name] [--task "…"] [--thread <id>]`
    · `paintade peer_send <name-or-id> "…"` · `paintade peer_inbox` ·
    `paintade peer_get <id>` · `paintade peer_complete <id> <status>` ·
    `paintade memory_write/read/search`
  - MCP peer tools: `paintade_list_agents`, `paintade_spawn`, `paintade_send`,
    `paintade_inbox`, `paintade_get_message`, `paintade_complete_message`,
    `paintade_memory_write`, `paintade_memory_read`, `paintade_memory_search`.
  - Board compatibility (`spawn`, `assign`, `result`, `collect`, `board`) is a
    separate legacy path, not advertised by the MCP server.
  - **Capability model:** cards authenticate with per-card tokens
    (`PAINTADE_AGENT_TOKEN`); a claimed agent id is advisory only, an absent
    identity grants nothing.
- **Safety**: dangerous task text (`rm`, `git push`, `sudo`, …) and closing
  cards share a single 20-second confirmation slot; a second gated action is
  declined, expiry cancels. Two separate YOLO settings: *App YOLO* skips
  PaintADE's own confirmations; *CLI YOLO* applies provider permission flags
  to new sessions only.
- **Persistence**: layout, peer state and memory live in SQLite; terminal peer
  messages older than 90 days and memory older than 180 days follow the
  documented retention policy; audit logging is content-free.
- **Swift-only extras** (`PaintADE-mac`): Fusion push-to-talk (hold Control),
  Pixel-Buddy with image inventory, macOS Spaces anchoring, Mission Control
  overlay. (The Tauri port has its own configurable push-to-talk hotkey.)

## Run

**Cross-platform app** (macOS / Linux / Windows):

```bash
cd PaintADE-all
pnpm install
pnpm --filter @paintade/desktop tauri dev
```

Checks mirror CI:

```bash
cd PaintADE-all
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
pnpm typecheck
pnpm --filter @paintade/desktop test
pnpm --filter @paintade/desktop build
```

A WebDriver end-to-end smoke drives the real binary (boots, dock renders,
`terminal` spawns a card) — see
[`PaintADE-all/docs/desktop-testing.md`](./PaintADE-all/docs/desktop-testing.md)
for setup and the Windows hardware runbook.

Voice (optional): sign in to the Grok CLI once (`grok` → OAuth), then pick
**Settings → Voice → Voice controls**. PaintADE reuses `~/.grok/auth.json`
read-only and refreshes it in place — see
[`PaintADE-mac/VOICE-SETUP.md`](./PaintADE-mac/VOICE-SETUP.md) for the CLI
sign-in. The mic button appears in the dock while voice controls are on.

**Swift reference** (macOS only):

```bash
cd PaintADE-mac
swift build
swift test
swift run PaintADE --selftest
swift run PaintADEMCP --selftest
```

For voice control (microphone + speech recognition permissions), launch the
signed bundle instead — `swift run` cannot request those permissions:

```bash
cd PaintADE-mac
./build_app.sh debug
open PaintADE.app
```

## Docs

**Cross-platform (`PaintADE-all/docs/`)**

- [Tauri port design](./PaintADE-all/docs/cross-platform-tauri-port.md) — accepted architecture
- [Remaining PRs / parity tracking](./PaintADE-all/docs/cross-platform-remaining-prs.md)
- [Desktop testing & validation](./PaintADE-all/docs/desktop-testing.md) — E2E smoke, Windows hardware runbook, known platform limits

**Swift reference (`PaintADE-mac/docs/`)**

- [Current State](./PaintADE-mac/docs/current-state.md) — canonical product truth and agent handoff
- [First session / happy path](./PaintADE-mac/docs/first-session.md)
- [Test- und Privacy-Runbook](./PaintADE-mac/docs/testing.md) — XCTest, CI, Selftests, Retention
- [Architecture Notes](./PaintADE-mac/docs/architecture.md)
- [Voice Setup](./PaintADE-mac/VOICE-SETUP.md)
- [Grok Realtime Voice](./PaintADE-mac/docs/grok-realtime-voice.md)
- [Handoff](./PaintADE-mac/HANDOFF.md) — operational state (`READ FIRST` is current; later sections may be historical)
- [Product Spec](./PaintADE-mac/local-agent-desktop-environment-spec.md) (historical sketch — not the running contract)
- [v1 Ship Bar](./PaintADE-mac/docs/v1-ship-bar.md)
- [Historische Runs: Autorisierung, Grenzen, Isolation](./PaintADE-mac/docs/runs.md) (German)
