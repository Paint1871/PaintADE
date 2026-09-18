# @paintade/desktop

Tauri 2 + React 19 canvas shell for PaintADE on macOS, Linux, and Windows.

The single-window desktop owns the workspace snapshot, SQLite state, bridge,
agent identities, peer delivery, and provider sessions. Glass cards attach to
host-owned Unix PTY or Windows ConPTY sessions through xterm.js
(`paintade-pty` + `portable-pty`). The default experience is English and
text-only; Voice, ACP transport selection, and editor cards are opt-in or
platform follow-ups described in the port docs.

`tauri build` runs `prepare:tauri` first. It builds the Rust `paintade` and
`paintade-mcp` helpers and bundles them under the app resources so provider
cards can use the token-protected peer bridge after installation.

`PaintADE-mac/` remains in-tree as the Swift/AppKit reference implementation;
the Tauri desktop is the cross-platform shipping path. See
`docs/cross-platform-tauri-port.md` and `docs/current-state.md`.

## Run

From the repo root:

```sh
pnpm --filter @paintade/desktop tauri dev
```

Or from this package:

```sh
pnpm tauri dev
```

Typecheck from the repo root:

```sh
pnpm typecheck
```
