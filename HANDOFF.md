# PaintADE Handoff

## Context

You are taking over PaintADE, a local Agent Desktop Environment for controlling cloud-based CLI agents from one desktop app.

The product direction is already captured in:

- `local-agent-desktop-environment-spec.md`
- `docs/architecture.md`
- `docs/mvp-roadmap.md`

Do not rewrite those docs unless the user asks. Use this handoff as the operational continuation point.

## Current Repository

- Local path: `/Users/lennox/Documents/PaintADE`
- GitHub repo: `https://github.com/Paint1871/PaintADE`
- Default branch: `main`
- Repo visibility: private
- Current branch is clean and tracks `origin/main`

Recent commits:

```text
08d4309 Ignore Tauri generated directory
5cbdeb8 Ignore generated Tauri schemas
0b0ba94 Scaffold Tauri desktop shell
9022b87 Initial PaintADE repo foundation
```

## What Exists Now

The first implementation milestone is complete: a Tauri + React desktop shell.

Implemented files of interest:

- `package.json`: npm scripts and frontend/Tauri dependencies
- `src/App.tsx`: current static ADE shell UI
- `src/styles.css`: main app styling
- `src-tauri/`: minimal Tauri v2 host app
- `public/favicon.svg`: browser favicon
- `src-tauri/icons/icon.png`: temporary Tauri app icon

The UI currently includes:

- left sidebar with app identity
- desktop list
- named agent list with sample agents: Chase, Marshall, Skye
- top search and layout controls
- voice command strip
- main terminal preview pane
- right-side session inspector
- statusbar

This is still a static shell. There is no real PTY terminal runtime yet.

## Verified Commands

These commands were verified successfully:

```bash
npm install
npm run build
cd src-tauri && cargo check
npm run tauri:dev
```

The Vite dev server runs at:

```text
http://127.0.0.1:1420/
```

Browser verification was done with Chrome through Playwright:

- page rendered meaningful content
- no Vite error overlay
- no console errors after favicon fix
- key UI elements visible

## Known Environment

- Node: `v22.11.0`
- npm: `10.9.0`
- Rust/Cargo installed and working
- Vite is pinned to v6 because newer Vite versions require Node `22.12+`
- Tauri v2 is installed through project dependencies

Important: do not casually upgrade Vite to v7/v8 unless Node is upgraded too.

## Open GitHub Issues

Issue #1 is closed:

- `#1 Scaffold desktop shell`

Open issues:

- `#2 Add terminal runtime`
- `#3 Implement voice command loop`
- `#4 Add agent layout controls`
- `#5 Add lightweight agent awareness`
- `#6 Add safety confirmations`

The next best task is Issue #2.

## Recommended Next Step

Continue with:

```text
Issue #2: Add terminal runtime
```

Goal:

- embed a real terminal surface
- start local PTY processes
- stream output into the UI
- send input from the UI into the process
- support named sessions as the local model for future Codex/Claude/Gemini/Grok agents

Suggested implementation direction:

- Add `xterm` and `@xterm/xterm` or the current maintained xterm packages.
- Add a Tauri-side PTY solution.
- Investigate macOS-compatible Rust PTY crates such as `portable-pty`.
- Start with a local shell session before launching cloud agent CLIs.
- Keep the frontend API structured around sessions, not raw terminal panes.

Initial session shape should stay close to:

```ts
interface AgentSession {
  id: string;
  name: string;
  provider: string;
  workspace: string;
  status: "running" | "waiting" | "done" | "error";
  latestTask?: string;
}
```

Do not build voice first. Voice depends on reliable session commands.

## Product Decisions Already Made

- This should be one desktop app.
- The LLMs remain cloud-based through existing CLIs.
- The local app is the control layer: windows, sessions, layouts, voice, confirmations, and local state.
- Multi-agent orchestration should stay lightweight at first.
- The first magic moment is voice-controlled named CLI sessions with spoken feedback.
- Safety confirmations are important, but should come after terminal/session primitives exist.

## UX Direction

Keep the interface dense, calm, and operational.

Avoid:

- landing-page style UI
- decorative oversized hero sections
- vague marketing text
- one-note purple/dark-blue palettes
- card-in-card layouts

Prefer:

- compact controls
- clear status indicators
- stable panel dimensions
- actual working surfaces first
- icon buttons with titles
- layouts that make multiple agents easy to scan

## Repo Hygiene

Ignored/generated:

- `node_modules/`
- `dist/`
- `.vite/`
- `target/`
- `src-tauri/target/`
- `src-tauri/gen/`
- local database files
- local env files except `.env.example`

Keep `src-tauri/Cargo.lock` committed because this is an application, not a Rust library.

## Handoff Prompt

If you are a new model taking over, start here:

```text
You are continuing PaintADE in /Users/lennox/Documents/PaintADE.

Read HANDOFF.md, README.md, docs/architecture.md, docs/mvp-roadmap.md, and skim local-agent-desktop-environment-spec.md only for product context. Do not rewrite the docs unless asked.

The repo is a private GitHub repo at https://github.com/Paint1871/PaintADE. The Tauri + React shell is already scaffolded and verified. Issue #1 is closed. Continue with Issue #2: Add terminal runtime.

First run git status, npm run build, and cargo check in src-tauri. Then implement the terminal runtime in small steps. Start with one local shell PTY session before adding Codex/Claude/Gemini/Grok profiles. Keep the UI aligned with the existing App.tsx/styles.css direction and avoid broad redesigns.
```

