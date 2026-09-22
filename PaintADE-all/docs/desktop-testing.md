# PaintADE Desktop — testing & validation

What CI proves on every push, what it structurally cannot, and how to run the
deeper checks by hand.

## Layers

| Layer | Where | What it covers |
| --- | --- | --- |
| Rust unit/contract tests | `cargo test --workspace` (~310 tests) | Config validation, schema v12, inbox CAS, SafetyGate, readiness/activity heuristics, spawn rollback, audit retention, media-control argv safety |
| Frontend tests | `pnpm test` (turbo → vitest, CI `desktop` job) | Intent parsing, card ordering, focus layout, search, NowPlayingChip behaviour, worktree path scoping |
| Typecheck / lints | `pnpm typecheck`, `cargo clippy -D warnings`, `cargo fmt --check` | Whole workspace, all three OS legs |
| Probe-script smoke | CI `desktop` job | `scripts/now-playing-music.applescript` executes on every macos-14 run (Music.app's dictionary is always present — the Spotify probe only compiles where Spotify is installed, so it runs gated), `scripts/now-playing.ps1` executes on windows-latest (real GSMTC session manager, no session = clean exit), `playerctl` format parse on Ubuntu |
| WebDriver E2E | CI `e2e` job (Ubuntu) | The real built binary boots under xvfb, the dock renders, a typed `terminal` command spawns a real PTY and a card appears |

## Running the E2E smoke locally

Needs a debug binary, `tauri-driver`, and the platform WebDriver:

```bash
cd PaintADE-all
pnpm install
pnpm --filter @paintade/desktop build          # frontend dist (embedded at build)
cargo build -p paintade-desktop --release --features custom-protocol
# custom-protocol is required: is_dev() keys off the tauri feature, not
# the profile — without it the binary serves devUrl and finds no vite.
cargo install tauri-driver --locked            # once
# Linux: apt install webkit2gtk-driver xvfb    → xvfb-run -a pnpm --filter @paintade/desktop e2e
# Windows: msedgedriver on PATH                → pnpm --filter @paintade/desktop e2e
# (no macOS — tauri-driver cannot drive WKWebView; SafariDriver only
#  automates Safari itself, not embedded webviews)
```

Override locations with `PAINTADE_APP=/path/to/binary` and
`TAURI_DRIVER=/path/to/tauri-driver`.

The smoke asserts: window boots → `.pa-dock-field` present → onboarding
dismissed → `terminal` typed + Return → `.pa-card` appears with a live
status line. It uses a plain shell card deliberately — no provider CLI has
to exist on the machine.

## Git worktree isolation (manual check)

Worktree spawns are covered by `cargo test -p paintade-core worktree` (real
git repos under `tempfile`) plus intent/scope unit tests. For an interactive
pass on any platform:

1. Select a project that is a git repo with at least one commit.
2. Dock → `wt:codex: list the repo files` (or `worktree:`/`iso:`) → the card
   spawns in `<repo>/.paintade/worktrees/<callsign>` on branch
   `paintade/<callsign>`, the header shows a `wt <callsign>` chip, and the
   card stays visible on the project page.
3. `git -C <repo> worktree list` shows the checkout; `git status` in the
   main checkout stays clean (`.git/info/exclude` covers `/.paintade/`).
4. From inside that agent, `paintade_spawn` with `worktree: true` (MCP) or
   `paintade peer_spawn codex --worktree` (CLI) creates a sibling worktree
   branching off the *source* worktree's HEAD.
5. A worktree spawn on the projectless page or a non-repo folder fails
   with a readable "not a git repository"-style error — no card left.
6. Closing a card keeps the checkout. Dock → `wt: clean` (or "clean
   worktrees" / the "Clean worktrees" command-search action) prunes stale
   checkouts: clean ones disappear with their merged branches, while a
   dirty checkout and the one a still-open card lives in stay untouched
   and are listed as "kept" in the feedback line.
6b. Let an agent commit work in its worktree → dock `wt: merge <slug>`
   lands it on the main checkout ("Merged N commits from <slug>.") and
   removes the checkout + branch; running it while the card is open merges
   but reports "kept: open card". A conflicting edit in the main checkout
   aborts the merge and restores the tree — branch and worktree survive.
   With the user's own merge still in progress in the main checkout,
   `wt: merge` refuses ("a merge is already in progress") and leaves
   MERGE_HEAD plus any staged resolution untouched.
7. Change a file in any agent's workspace → the card header gains a
   `±<files> +<added> −<removed>` chip within ~10 s (the diff sweep);
   `git checkout .` removes it on the next sweep.
7b. Click the `±` chip → a modal sheet shows the real `git diff HEAD`
   output plus the untracked-file list; a clean workspace reports
   "No changes". Esc or clicking the backdrop closes it.
8. `printf '\e]9;4;1;40\a'` in a card → a 3px progress strip appears at
   its bottom edge (~40%, accent). `printf '\e]9;4;3;0\a'` pulses
   indeterminate, `printf '\e]9;4;2;80\a'` renders red, and
   `printf '\e]9;4;0;0\a'` clears it. A webview reload keeps the last
   state (the `agent_progress` seed).

## Card actions, broadcast and zoom (manual check)

1. Right-click a card **header** → the menu offers Focus / Reveal
   workspace / Export transcript… / Restart / Close (entries hide when
   they do not apply: no workspace, plain shell). Esc, click or
   right-click outside closes it. A right-click *inside* the terminal
   keeps its own meaning (selection copy, TUI mouse reporting) and does
   not open the card menu.
2. **Restart**: kill a provider inside its card (or use the menu) → the
   `AGENT · ERROR` card respawns in place with the same name, workspace
   and frame. A worktree card keeps its worktree. Scrollback is new —
   the old session text is gone. Restart destroys the live session, so
   under `dangerous`/`always` it arms the shared confirmation like a
   close — No or the 20s timeout leaves the card untouched.
3. **Rename**: dock → `rename Keno to Foxtrot` → the card header and
   peer addressing use the new name immediately; a duplicate name fails
   with "already in use". `rename Keno to a fox` drops the article, and
   a typo'd old name fails the row instead of typing into a terminal.
4. **Export**: dock → `export Keno` or the menu → save dialog → the file
   contains the terminal text with ANSI sequences stripped (readable
   UTF-8, no escape bytes).
5. **Broadcast**: dock → `all: report your status` → every open provider
   card gets the task; a shell card does not. `all: rm -rf /` arms the
   shared confirmation once for the batch — No cancels all, a second
   gated command meanwhile reports the slot as busy, and when the 20s
   question times out every card returns to `TASK · IDLE`.
6. **Zoom**: `⌘=`/`⌘+` grows the terminal font, `⌘−` shrinks, `⌘0`
   resets to 12 — works while a terminal holds focus too (the keys are
   intercepted before the PTY sees them). The terminal refits
   (cols/rows follow) and new cards pick the current zoom up.
7. Dock → `wt:`-free negations still work: `don't broadcast: x` and
   `don't restart keno` cancel instead of acting.

## Windows real-hardware runbook

CI validates compilation, shared-crate behaviour and the GSMTC script on a
headless runner. It does **not** prove interactive ConPTY fidelity or a real
media session. Once per release-cadence (or after touching `command.rs`,
`pty_host.rs` Windows paths, or `scripts/now-playing.ps1`), run on a real
Windows machine:

1. `pnpm --filter @paintade/desktop tauri dev` (or install a release build).
2. Dock → `terminal` → a cmd/PowerShell card spawns; type `dir`, confirm
   output renders and the prompt sits correctly.
3. Spawn a provider card (Codex/Claude if installed) — confirm the TUI
   paints, accepts input, and resizes cleanly (ConPTY reflow check).
4. Play music in Spotify/any GSMTC app → the now-playing chip shows
   player/status/position within ~2s; pause → chip stays, controls resume.
   Windows artwork is `None` by design (GSMTC exposes a stream, not a URL)
   — the equalizer fallback should render.
5. `media_control`: click ◀ ▶ ⏯ and scrub — GSMTC verbs should act on the
   live session.
6. Push-to-talk (if configured) and the waiting badge: start a provider
   task that ends in a permission prompt → the card shows `waiting` and an
   unfocused window raises a notification.
7. Drag a file from Explorer onto a card → the quoted path is typed, not
   executed.
8. Window chrome: the white native title bar is gone — a 30px DOM titlebar
   sits at the top. Drag it to move/un-snap the window, double-click toggles
   maximize, –/▢/× minimize/maximize/close. Menu accelerators still fire
   without a visible menu row: `Ctrl+T` spawns a terminal, `Ctrl+,` opens
   Settings, `Ctrl+B` a research card.

`cargo test -p paintade-desktop` runs on Windows too: `build.rs` embeds the
Common-Controls v6 manifest through the linker so every binary of the package
— test harnesses included — loads `comctl32` v6 (`rfd` imports
`TaskDialogIndirect`, which v5 does not export).

## Known platform limits

- **Notification action buttons** (approve/deny inside the OS notification):
  `tauri-plugin-notification`'s action API is mobile-only on current
  releases. Desktop confirmations stay in-app — the confirmation strip is
  the single path, which also keeps the shared 20s coordinator as the only
  gate. Do not fake per-action notifications.
- **GSMTC artwork**: Windows reports no artwork URL (stream reference only);
  the chip renders the animated-bars fallback.
- **Music.app artwork**: bytes, not a URL — same fallback.
