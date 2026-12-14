<div align="center">

<img src="./PaintADE-all/apps/desktop/src-tauri/icons/icon.png" width="84" alt="PaintADE icon" />

# PaintADE

**A local Agent Desktop Environment for running and orchestrating cloud CLI coding agents from one native desktop canvas.**

![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20Linux%20%7C%20Windows-0ea5e9?style=flat-square)
![Stack](https://img.shields.io/badge/desktop-Tauri%202%20%C2%B7%20Rust%20%C2%B7%20React%2019-f59e0b?style=flat-square)
![Swift Reference](https://img.shields.io/badge/macOS%20reference-Swift%20%C2%B7%20AppKit-fa7343?style=flat-square)
![License](https://img.shields.io/badge/license-MIT-22c55e?style=flat-square)
![Status](https://img.shields.io/badge/status-Open--Sourced%20%C2%B7%20As--Is-64748b?style=flat-square)

<br />

<img src="./PaintADE-mac/docs/images/8c937e41-Bildschirmfoto-2026-08-05-um-18-01-45.png" alt="PaintADE desktop canvas showing floating glass agent cards, bottom command dock, and Pixel-Buddy on the Pixel Observatory wallpaper" width="100%" />

<sub>Floating glass agent cards, unified command dock, and Pixel-Buddy on the Pixel Observatory wallpaper.</sub>

</div>

> [!NOTE]
> **Project Status — Open-Sourced As-Is:** PaintADE started as an ambitious desktop and SaaS product. Since I have moved on to other projects and no longer actively maintain it, I am open-sourcing the full codebase under the [MIT License](./LICENSE) as-is. Feel free to explore, fork, learn from the architecture, or build something new on top of it.

---

## What is PaintADE?

Most AI coding tools force you to choose between juggling scattered terminal tabs or locking yourself into a single vendor's cloud IDE. **PaintADE** takes a different approach: keep your LLMs inside their existing cloud CLIs, and wrap them in a local-first, native desktop environment.

Every agent runs in a real host-owned PTY inside a draggable, resizable glass card on a persistent workspace canvas. You can spawn named agents, assign tasks by typing or speaking, let agents collaborate as equal peers over MCP and SQLite, preview HTML or web research right next to your terminals, and keep everything organized per project.

From the bottom command dock (or via voice), you can drive the workspace with natural commands in English or German:

```text
Open a new Codex agent named Rumi.
worktree: open claude
Tell Rumi to plan the voice-control architecture.
Focus Rumi.
Show all running agents.
```

PaintADE routes the intent, updates the layout, dispatches the task to the right session with a visual trail, and reports progress in the command-feedback strip above the dock.

---

## Supported Agent Providers

PaintADE supports **7 CLI agent providers** out of the box, alongside plain terminal shells and in-app research browser cards:

| Provider | CLI | Notes |
| --- | --- | --- |
| **Claude Code** | `claude` | Per-card MCP session config + permission mode flags |
| **OpenAI Codex** | `codex` | Native MCP integration + permission mode flags |
| **Gemini CLI** | `gemini` | Project/workspace MCP support + permission flags |
| **Grok CLI** | `grok` | CLI agent + shared OAuth session for Realtime voice/STT |
| **Qwen Code** | `qwen` | Workspace MCP integration + permission flags |
| **OpenCode** | `opencode` | Native MCP helper integration + auto mode |
| **Devin CLI** | `devin` | Workspace MCP config + permission modes |
| **Plain Terminal** | `terminal` | Standard interactive shell card on the canvas |

Each card tracks its own capability level (`native-mcp`, `cli-fallback`), lifecycle status, and startup permission mode (`normal`, `auto`, or `yolo`). Missing provider CLIs are surfaced quietly in the card header instead of crashing the canvas.

---

## Key Features

### Desktop Canvas & Floating Agent Cards
- **Pixel-glass workspace**: Full-screen canvas with built-in pixel-art wallpapers (`Arcade City`, `Circuit Garden`, `Pixel Observatory`, `Terminal Forest`), configurable scrim/gradient/vignette, and floating cards.
- **Real host-owned terminals**: `xterm.js` attached to Unix PTY / Windows ConPTY sessions with per-card scrollback search (`⌘F` / `Ctrl+F`), clickable HTTP/HTTPS links, file drag-and-drop path quoting, and optional screen-reader buffer mirroring.
- **Focus & Overview modes**: Enlarge a single active card with a side rail of remaining agents and browsers, or switch to Overview with `Manual`, `New cards only`, or `Automatic` arrange policies. Cycle focus with `Ctrl+Tab` / `Ctrl+Shift+Tab`.
- **Live attention & feedback signals**: Amber `waiting` badge when an agent settles at a prompt, OS notifications and an optional completion chime when tasks finish in the background, and a comet dispatch trail animating task hand-offs to target cards.
- **Project pages & isolated git worktrees**: Projects map to folders under `~/Documents/PaintADE-Projekte/<name>` — switching projects preserves each project's live cards on its own page. Prefix commands with `worktree:` to spawn an agent in an isolated git worktree.
- **Session editor cards**: Optional CodeMirror cards (`editorCardsEnabled`) for quick inline file edits with dirty-state tracking.

### Unified Command Dock & Search
- **Single command ingress**: Typed input and voice transcripts pass through one unified routing pipeline: direct intent parsing (e.g. `focus Rumi`), provider shortcuts (`claude: review the diff`), LLM router, and chat fallback to the focused agent (English and German phrasings supported).
- **Spotlight-style command search**: Triggered from the dock or `⌥Space` — fuzzy suggestions grow upward from the dock with `↑`/`↓` selection, `Tab` autocomplete, `Return` execute, `Esc` dismiss, and `⌘Return` raw send.
- **Command feedback strip**: Session-only live strip above the dock tracking `routing → confirmation → delivery → work → completion`, expandable on click and toggleable in Settings.

### Multi-Provider Voice & Dictation
- **Configurable backends per capability**:
  - **Realtime conversational voice**: `grok` or `openai`
  - **Hold-to-dictate STT**: `grok`, `openai`, or `groq` (Groq Whisper)
  - **Standalone status TTS**: `off`, `grok`, or `openai`
- **Global push-to-talk / hold-key**: Configurable global hotkey (default `F6`, including lone right-hand modifier hold keys) with a press-to-capture settings field — hold anywhere to speak, release to dispatch.
- **Host-isolated credentials & audio**: Microphone capture and OAuth/API tokens remain strictly in the native Rust host; the webview only receives transcripts and audio playback blobs.

### Local-First Multi-Agent Peer Collaboration (MCP + CLI)
- **Equal-peer model**: No forced central orchestrator. Every provider card receives the `paintade` CLI in `PATH` and communicates over a token-protected local bridge (`PAINTADE_AGENT_TOKEN` per-card capability model).
- **Transactional SQLite inbox**: Peer messages follow `queued → delivered → processing → complete|failed`, with atomic unread reads (`SQL-CAS`) and shared, thread-scoped, or agent-scoped persistent memory.
- **Peer CLI**:
  `paintade peer_spawn <provider> [name] [--task "…"] [--thread <id>]` · `paintade peer_send <name-or-id> "…"` · `paintade peer_inbox` · `paintade peer_get <id>` · `paintade peer_complete <id> <status>` · `paintade memory_write` / `memory_read` / `memory_search`
- **MCP tools** (`paintade-mcp`):
  `paintade_list_agents`, `paintade_spawn`, `paintade_send`, `paintade_inbox`, `paintade_get_message`, `paintade_complete_message`, `paintade_memory_write`, `paintade_memory_read`, `paintade_memory_search`, `paintade_browser`

### In-App Research Browser & Ambient Extras
- **Research browser cards**: Persistent HTTP/HTTPS browser cards with address bar, search, back/forward, and reload; local `.html`/`.htm` previews run inside a sandboxed, token-gated loopback iframe.
- **Now-playing mini-player**: Ambient canvas corner pill displaying the active track and album art (Spotify/Apple Music on macOS, MPRIS on Linux, GSMTC on Windows) with hover/focus transport controls and scrub bar.
- **Agenda chip & auto-updater**: Opt-in next-calendar-event chip (`osascript`/EventKit on macOS, `khal` on Linux) and signed GitHub Releases auto-updater (`tauri-action` / `latest.json`).

### Safety & Persistence
- **Single 20-second confirmation slot**: Dangerous tasks (`rm`, `git push`, `sudo`, etc.) and card-close prompts share one guarded confirmation slot across typed and voice input.
- **Split YOLO controls**: Separate *App YOLO* (skip PaintADE's confirmation prompts) and *CLI YOLO* (pass provider auto-approve flags to newly spawned sessions only).
- **Durable SQLite state**: Layout, peer messages (90-day retention), and memory (180-day retention) persist in SQLite alongside content-free audit logs.

### macOS Swift Reference Extras (`PaintADE-mac`)
- Native `NSGlassEffectView` window surfaces, Fusion hold-Control push-to-talk, animated Pixel-Buddy sprite, macOS Spaces anchoring, and Mission Control overlay.

---

## Architecture & Repository Layout

```mermaid
flowchart LR
    UI["Desktop UI<br/>(React 19 + xterm.js + CodeMirror)"] <-->|Tauri IPC & Events| Host["Native Host (Rust / Tauri 2)<br/>paintade-core · paintade-pty<br/>paintade-bridge · paintade-acp · Voice"]
    Host <-->|Unix PTY / ConPTY| CLIs["Cloud Agent CLIs<br/>(claude · codex · gemini · grok · qwen · opencode · devin)"]
    Host <-->|Transactions & Retention| DB[("SQLite<br/>Layout · Peer Inbox · Memory")]
    CLIs <-->|MCP / Token-Gated CLI| Tools["paintade-mcp & paintade-cli"]
    Tools <-->|File-RPC Bridge| Host
```

This repository holds two implementations of the product:

| Path | Description |
| --- | --- |
| [`PaintADE-all/`](./PaintADE-all) | **Cross-platform desktop app** (macOS, Linux, Windows) — Tauri 2 + React 19 + TypeScript + Rust workspace (`apps/desktop`, 6 Rust crates: `paintade-core`, `paintade-pty`, `paintade-bridge`, `paintade-acp`, `paintade-cli`, `paintade-mcp`, plus shared packages `packages/protocol` and `packages/ui`). |
| [`PaintADE-mac/`](./PaintADE-mac) | **Original native macOS implementation** (Swift / AppKit) — kept as the behavioral reference for the cross-platform port. The standalone Swift-only history is also preserved on the `mac` branch. |

---

## Getting Started

### Cross-Platform App (`PaintADE-all/`)

Requires Node.js, `pnpm` (`10.9.0`), and a Rust toolchain (`1.89+`, plus Tauri system dependencies for your OS).

```bash
cd PaintADE-all
pnpm install
pnpm --filter @paintade/desktop tauri dev
```

Verification & CI checks:

```bash
cd PaintADE-all
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
pnpm typecheck
pnpm --filter @paintade/desktop test
pnpm --filter @paintade/desktop build
```

A WebDriver end-to-end smoke test drives the compiled binary — see [`PaintADE-all/docs/desktop-testing.md`](./PaintADE-all/docs/desktop-testing.md) for setup and platform notes.

**Voice (optional):** Sign in to the Grok CLI once (`grok` → OAuth), or configure OpenAI / Groq keys in **Settings → Voice**. PaintADE reuses `~/.grok/auth.json` read-only and refreshes tokens in place — see [`PaintADE-mac/VOICE-SETUP.md`](./PaintADE-mac/VOICE-SETUP.md).

### macOS Swift Reference (`PaintADE-mac/`)

```bash
cd PaintADE-mac
swift build
swift test
swift run PaintADE --selftest
swift run PaintADEMCP --selftest
```

For voice control (microphone and speech recognition permissions), build and launch the signed app bundle instead (`swift run` cannot request macOS privacy permissions):

```bash
cd PaintADE-mac
./build_app.sh debug
open PaintADE.app
```

---

## Documentation

**Cross-platform (`PaintADE-all/docs/`)**
- [Tauri Port Design](./PaintADE-all/docs/cross-platform-tauri-port.md) — accepted cross-platform architecture
- [Remaining PRs / Parity Tracking](./PaintADE-all/docs/cross-platform-remaining-prs.md) — parity checklist against Swift reference
- [Desktop Testing & Validation](./PaintADE-all/docs/desktop-testing.md) — E2E smoke test, Windows runbook, platform limits

**Swift Reference (`PaintADE-mac/docs/`)**
- [Current State](./PaintADE-mac/docs/current-state.md) — canonical product truth and agent handoff
- [First Session / Happy Path](./PaintADE-mac/docs/first-session.md)
- [Test & Privacy Runbook](./PaintADE-mac/docs/testing.md) — XCTest, CI, selftests, retention
- [Architecture Notes](./PaintADE-mac/docs/architecture.md)
- [Voice Setup](./PaintADE-mac/VOICE-SETUP.md) & [Grok Realtime Voice](./PaintADE-mac/docs/grok-realtime-voice.md)
- [Handoff](./PaintADE-mac/HANDOFF.md) — operational notes
- [Product Spec](./PaintADE-mac/local-agent-desktop-environment-spec.md) — original design sketch
- [v1 Ship Bar](./PaintADE-mac/docs/v1-ship-bar.md)
- [Historische Runs: Autorisierung, Grenzen, Isolation](./PaintADE-mac/docs/runs.md) *(German)*

---

## License

Released under the [MIT License](./LICENSE).
