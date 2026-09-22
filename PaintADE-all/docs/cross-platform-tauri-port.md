# PaintADE Cross-Platform Port (macOS + Linux + Windows)

| Field | Value |
| --- | --- |
| **Status** | Accepted |
| **Date** | 2026-09-15 |
| **Author** | PaintADE engineering |
| **Repo** | `/Users/lennox/Documents/PaintADE` |
| **Canonical product truth** | `PaintADE-mac/docs/current-state.md`, `AGENTS.md`, `PaintADE-mac/docs/architecture.md` |
| **Current implementation** | Host-owned Tauri desktop in `apps/desktop/`; Swift remains in `PaintADE-mac/` as reference |
| **Decided stack** | Tauri 2 + Rust native core, React 19 + TypeScript + Vite UI, SQLite via SQLx, CodeMirror 6, xterm.js + real PTYs, ACP v1 as optional provider adapter, pnpm + Turborepo |

---

## Overview

PaintADE is a local Agent Desktop Environment: a fullscreen canvas of floating glass agent cards, each running a real provider CLI in a PTY, plus a peer-first multi-agent message bus owned by the desktop app. It is not a code editor, not an orchestrator, and not a greenfield IDE. The shipping cross-platform binary is one Tauri 2 window (React 19 UI) with a shared Rust control plane; Swift/AppKit stays in-tree as the reference implementation.

The port is a reimplementation of the control plane, not a rewrite of the product. Schema v12, the file-RPC bridge, MCP tool names, CLI argv/JSON, inbox CAS, SafetyGate, the 20-second confirmation slot, callsigns, and the verbatim inbox wake string stay wire-compatible. ACP v1 is an **optional per-card transport adapter** for CLIs that speak it; it must not replace the PaintADE peer bus. The shipping desktop is **text-only** by default. The working tree includes the first slice plus Settings, project/focus/layout controls, local previews, in-app research cards (host-owned child webviews), portable ConPTY, a session-only CodeMirror editor, and the ACP v1 model/adapter; provider-specific ACP selection and Voice remain opt-in follow-up work. Grok Realtime, Fusion PTT, Buddy, global hotkeys, and macOS Spaces are **out of this program** (later RFC).

**First usable slice** (PRs 1–8 + 9b): schema v12 + file-RPC + PTY cards + user send + spawn/inbox + text-only onboarding + project pages. **As soon as that slice actually runs, Tauri is the shipping product on macOS, Linux, and Windows.** `PaintADE-mac/` stays in-tree as a reference/fallback during the port and is frozen as reference once the slice ships. The additional Settings, preview, browser, ConPTY, ACP adapter, and editor work is present behind its safe defaults. Do not delete Swift. See Key Decisions and the PR Plan. Canonical copy of this accepted design: `PaintADE-all/docs/cross-platform-tauri-port.md`.

---

## Background & Motivation

### Current state

The live product is a native macOS app:

- One PaintADE Space / fullscreen canvas (`DesktopBackground.swift`, `CanvasViewport.swift`, `WindowManager.swift`).
- One OS window per agent or browser card (`AgentWindowController.swift`, `BrowserWindowController.swift`), child-windowed onto the canvas.
- Provider CLIs launched into a real PTY via SwiftTerm (`AgentTerminalView.swift`), with `exec` handoff so the provider is the PTY root (`ProviderDelivery.commandForPTY`).
- Durable peer collaboration in SQLite (`SessionStore.swift`, `currentSchemaVersion = 12`).
- A file-RPC bridge under `$root/bridge/` — not a unix socket (`BridgeServer.swift`).
- An MCP stdio facade that only shells out to the capability-gated CLI (`PaintADEMCP/main.swift`).
- A POSIX `sh` + JXA (`osascript`) CLI at `PaintADE-mac/Tools/paintade`.

That CLI and several other seams are Mac-only by construction: JXA JSON, `flock` + `O_NOFOLLOW`, `ps -o lstart=`, AppKit Spaces, and `~/Library/Application Support/PaintADE`. Linux and Windows cannot run the current binary, and a second native rewrite per OS would fork the peer contract.

### Pain points a port must not “simplify away”

1. **Peer is the product path.** Board is compatibility only. ACP is editor↔one-agent. Replacing the bus with ACP would delete agent-to-agent inbox, spawn rollback, memory scopes, and the MCP tool list agents already use.
2. **Delivery is evidence-based.** User/Voice `delivered` is a successful PTY write of the body (`PeerMessageStatusMachine.afterUserDirectDelivery`). Agent-to-agent `delivered` is an inbox pull (`afterInboxPull`). A wake string is a hint, never a receipt.
3. **Fail-closed persistence.** Future schema `> 12` is byte-for-byte untouched. A current-version database missing a required table/column is not repaired with `CREATE TABLE IF NOT EXISTS` (`SessionStore.migrate` / `validateCurrentSchema`).
4. **Identity is looked up, never claimed** (`BridgeAuthorityResolver`). Missing identity grants nothing — it does not fall through to user rights.
5. **Text-only is a real first-run mode**, not a hidden preference. Voice is opt-in.

### Why now

Provider CLIs (Codex, Claude, Gemini/`agy`, Grok, Qwen, OpenCode) already run on Linux and Windows. PaintADE’s value is the canvas + peer control plane around those CLIs. ACP v1 is emerging as a structured editor↔agent transport; PaintADE can speak it as an adapter without abandoning PTY cards. Tauri 2 gives one WebView window, a Rust host that can own PTYs/SQLite/bridge, and a UI stack that can render glass cards as absolutely positioned DOM instead of N OS windows.

---

## Goals & Non-Goals

### Goals

- Ship a usable **text-only** PaintADE desktop on **macOS, Linux, and Windows** from the same Tauri app. As soon as the first usable slice runs, Tauri is the only shipping binary on all three OSes. Do not delete `PaintADE-mac/` in the first PRs; freeze it as reference once the slice ships.
- Preserve **schema v12** and the **bridge / CLI / MCP wire**. Existing provider cards that call `paintade_inbox` / `paintade peer_inbox` must keep working against the Rust app.
- Keep **one OS window**. Cards are DOM surfaces inside that window.
- Keep **real PTY processes** for existing provider cards (Codex, Claude, Gemini/`agy`, Grok, Qwen, OpenCode, plus a plain terminal). Unix: shell + `exec`. Windows: provider binary as ConPTY root (separate PR; not POSIX `exec`).
- Port **SafetyGate** and **ConfirmationCoordinator** with identical rules and tests.
- Grow optional Linux/Windows CI jobs **without breaking or gating** `.github/workflows/macos.yml`. Path filters so Swift-only hotfixes skip desktop.
- Keep ACP v1 and CodeMirror 6 **optional after the first slice** (not in PRs 1–8 + 9b), never as replacements for the peer bus or provider TUIs.

### Non-goals (v1 of the port)

- Voice of any kind in this program (Grok Realtime, Fusion PTT, Buddy, image tray, global hotkeys). Later RFC, not a numbered PR here.
- Recreating macOS Spaces / Mission Control Spaces / per-card `NSWindow` child anchoring.
- Replacing the peer bus with ACP, MCP, or a new “orchestrator”.
- WAL, schema v13 (except a later RFC), or sharing Swift’s `~/Library/Application Support/PaintADE/sessions.db`. Tauri uses a new app-id / data root (`PaintADE-Desktop`).
- Third-party site iframes (`X-Frame-Options` makes them useless); external research cards render via a host-owned child webview instead.
- A hosted/cloud PaintADE, accounts, or a network control plane.
- Electron, a native Iced/GPUI UI, or one OS window per card.
- Deleting `PaintADE-mac/` in the first PRs (it remains in-tree as reference after the slice ships).
- Silently changing the German project folder name `PaintADE-Projekte`.
- Treating ACP or CodeMirror as part of the first usable slice.

---

## Key Decisions

1. **React front, Rust back, Tauri as the desktop shell.** User-requested and technically viable. The WebView is a renderer, not a second authority: SQLite, bridge, PTY, SafetyGate, and spawn/rollback live in Rust.
2. **One Tauri window, cards as absolutely positioned DOM.** Per-card OS windows are the hardest macOS-specific piece (Spaces, child windows, fullscreen serialization). Linux/Windows have no equivalent. One window is the portable canvas.
3. **Shared Rust core. Swift stays until the first usable slice runs, then Tauri is the shipping app on all three OSes.** `crates/paintade-core` is the source of truth for schema, peer, safety, paths, and retention. First PRs do not delete `PaintADE-mac/`. Once PRs 1–8 + 9b actually run, freeze Swift in-tree as reference/fallback — it is no longer the shipping vehicle. There is no “wait for the full parity checklist” before switching Mac users to Tauri.
4. **ACP is an optional provider adapter, not the bus.** Decided: **after PTY+peer, optional flag, not in the first slice.** User/Voice bodies may become `session/prompt` on ACP-backed cards. Agent-to-agent still creates a `PeerMessage` and the target still uses `paintade_inbox` (or the host injects a pull into the ACP session). Confirmation stays PaintADE’s 20s slot. `session/request_permission` is **not** a boolean: dock Yes maps to `allow_once` (else first allow-like `optionId`); No/expiry maps to `Cancelled` / reject option. Pin ACP `protocolVersion` integer **1**. PR 10 stays behind `acpEnabled`.
5. **Raw PTY remains the default card transport, with a per-OS spawn matrix.** Unix (macOS/Linux): `$SHELL` else `/bin/zsh` (Linux else `/bin/bash`), **no `-l`**, then send `exec <command>\n` so the provider becomes PTY root (`ProviderDelivery.commandForPTY`, `AgentWindowController.launch`). Windows: **no POSIX `exec`** — spawn the resolved provider binary as the ConPTY root; plain-terminal cards spawn `powershell.exe` (fallback `cmd.exe`). Unexpected provider exit still maps to `AGENT · ERROR`. Unix PTY and Windows ConPTY are **separate PRs**; do not call PTY parity done until the live provider matrix has been run on ConPTY.
6. **CodeMirror is a later, session-only optional card — not in the first slice.** Sticky notes stay in `paintade.sticky`. Do **not** overload `windows.provider`. Editor cards vanish on restart in this program; that is explicit UI copy, not a fake provider row. PR 11 stays optional behind `editorCardsEnabled`. Persistence needs a v13 RFC.
7. **Linux/Windows v1 is text-only.** `voiceInterfaceEnabled = false`, TTS `off`, no Buddy, no Control-hold-to-talk, no `⌥⌘V`. SafetyGate + ConfirmationCoordinator still run for typed/dock/bridge mutations. Voice is a later RFC, not PR 12 of this plan.
8. **Tauri data root is a new app-id, never Swift’s folder.** Defaults: macOS `~/Library/Application Support/PaintADE-Desktop`; Linux `$XDG_DATA_HOME/paintade-desktop` else `~/.local/share/paintade-desktop`; Windows `%APPDATA%\PaintADE-Desktop`. One root (data + config + bridge + audit). The Rust CLI **must** use this resolver (today’s `Tools/paintade` hardcodes `~/Library/Application Support/PaintADE/bridge`).
9. **Keep `PaintADE-Projekte` as the project folder name on all three OSes.** It is a filesystem identity, not UI copy. UI remains English-only.
10. **Do not enable WAL. Serialize the store.** `SqliteConnectOptions`: `journal_mode(Delete)`, `busy_timeout(2s)`, `create_if_missing(true)` only to create a missing **file** (never as schema repair). Pool `max_connections = 1` **or** an explicit mutex around the store — all mutating Tauri commands and the bridge handler share that one writer. Golden test: a v12 file opened this way still reports `PRAGMA journal_mode=delete` after close.
11. **Do not open Swift’s `sessions.db`.** Tauri never defaults to `~/Library/Application Support/PaintADE`. Two writers on a non-WAL DB is data loss; there is no dual-writer protocol in this program. `PAINTADE_APP_SUPPORT_DIR` remains an explicit override for fixtures, and only when the Swift app is **not** running.
12. **Rewrite `paintade` and `paintade-mcp` in Rust.** Argv/JSON/ACL stay. Exit codes are **0 / 1 / 2 / 124** (timeout). `PAINTADE_BRIDGE_TIMEOUT_SECONDS` is an integer 1–120, else default 30 (out-of-range does **not** clamp to 1 or 120).
13. **Board stays compatibility-only and is not in the first usable slice.** The CLI parser still recognizes Board verbs so wire-compat tests do not treat them as `unknownCommand`; implementation returns `unavailable` until a later PR ports `BoardCenter.swift`.
14. **English-only product surface.** German SafetyGate words and parser aliases remain as invisible input compatibility, same as today. XCTest/Rust tests are the source of truth for SafetyGate, not the regex list in this document.
15. **Two doors, one core.** Tauri `invoke` and file-RPC call the **same** `paintade-core` functions. The single 20s confirmation slot covers dock `peer_send_user` and user-token bridge mutations. Text-only v1 arms owner `.bridge` (intentional remap from today’s `.fusion` arm in `dispatchBridgedPeerSend`); fusion/grok stay reserved. `pty_write` is ungated typing; `peer_send_user` is gated.
16. **Browser surface is in-app.** External `http(s)` research cards render in a host-owned child webview on the single canvas window (`unstable` multiwebview API: `Window::add_child` + `WebviewBuilder`). The card chrome (title, address bar, back/forward/reload, close) stays DOM; the view paints only the content rect. Navigation policy matches `decidePolicyFor`: `on_navigation` admits only http/https (file:, mailto:, custom schemes cancelled), `on_new_window` denies `window.open`/`target=_blank` like the delegate-less WKWebView, and dropped files cannot turn the card into a file reader (`disable_drag_drop_handler`). Remote origins match no IPC capability, so page content cannot reach host commands. A committed `on_page_load` writes the card's stored URL (Swift `currentURL` persistence parity); views hide — never close — when a card unmounts, so state survives focus-mode switches, and they park while modal surfaces (confirmation, project dialog, onboarding, settings) are open. Known multiwebview limits: child views paint above DOM content and stack in creation order (overlapping cards do not re-raise their pages), and page clicks cannot raise the card — the header does that. Session-only local HTML previews keep the sandboxed loopback iframe. No third-party iframe, no extra OS window. Typed addresses still run `BrowserNavigation.resolve` (whitespace → Google search URL stored on the card); an "Open in system browser ↗" escape hatch stays in the toolbar.
17. **First usable slice** = PRs 1–8 + 9b (schema, bridge, Unix PTY, user send, spawn/inbox, text-only onboarding, project pages + arrange + focus). Not in that slice: Settings polish (9a), preview/browser (9c), Windows ConPTY (5b), ACP (10), CodeMirror (11), Voice (later RFC).

---

## Proposed Design

### 1. Product that must be preserved

PaintADE remains:

- A **local** desktop control layer around cloud/local coding CLIs.
- A **fullscreen canvas** of glass cards (agents, browsers, later editors/notes).
- **Peer-first and role-neutral.** No agent is automatically Orchestrator. Spawn requires only `provider`; `name` and `task` are optional. Idle open is idle — no invented welcome, inbox check, or initialize task (`PeerMessaging.shouldDropInventedStartupTask`).
- **Not a code editor.** CodeMirror is additive.
- **English-only UI.** Menus, onboarding, cards, command feedback, confirmations.
- **Text-only as the real default.** New installs hide microphone/Grok chrome.

Visible card projection stays the current vocabulary (`AgentCardStatus.swift`):

- `AGENT · STARTING` / `AGENT · READY` / `AGENT · ERROR` (launch / process)
- `PEER CHANNEL · ERROR` when MCP capability is `unavailable` — **not** folded into `AGENT · ERROR` (capability failure is distinct from launch failure)
- `TASK · CREATED` / `DELIVERED` / `IN PROGRESS` / `COMPLETE` / `ERROR`
- Concrete failures: `CLI missing`, `Workspace unavailable`, `Provider startup not confirmed`, `Provider exited`, `Peer channel unavailable`, `Persistence error`

`queued` is shown as `CREATED`. Unexpected provider exit remains a visible `AGENT · ERROR` card; it is never projected as user-close or successful delivery.

Callsigns stay the pool in `Theme.swift` (`namePool`): Piko, Keno, Tavi, Rumi, Zeno, Nemi, Lumo, Bimo, Arlo, Nova, Cleo, Otis, Piper, Atlas, Rowan, Vega, Pixel, Sable, Echo, Hazel, Jasper, Willow, Clover, Indigo. Numbered variants (`Keno 2`) only after the whole pool is taken (`AgentNaming.nextAvailable`). Stable agent IDs remain UUIDs independent of display names.

Providers and launch binaries stay:

| `providerID` | Label | Command |
| --- | --- | --- |
| `codex` | Codex | `codex` |
| `claude` | Claude | `claude` |
| `gemini` | Gemini | **`agy`** (not `gemini`) |
| `grok` | Grok | `grok` |
| `qwen` | Qwen | `qwen` |
| `opencode` | OpenCode | `opencode` |
| plain terminal | Terminal | none |

Capability matrix is unchanged (`ProviderDelivery.capability`): `native-mcp` | `cli-fallback` | `unavailable`. Grok and unknown providers never become `native-mcp`.

### 2. Target architecture

```mermaid
flowchart TB
  subgraph ui [Tauri WebView - React 19]
    Canvas[Fullscreen canvas]
    Cards[Absolute-positioned cards]
    Dock[Command dock + search + feedback]
    Settings[Settings overlay]
    Onboard[Onboarding overlay]
    MC[Mission Control overlay]
    Xterm[xterm.js PTY views]
    CM[CodeMirror 6 editor cards]
    Canvas --> Cards
    Cards --> Xterm
    Cards --> CM
  end

  subgraph host [Rust host - Tauri commands + background tasks]
    Shell[apps/desktop]
    Core[paintade-core]
    Pty[paintade-pty]
    Bridge[paintade-bridge]
    Acp[paintade-acp]
    Safety[SafetyGate + ConfirmationCoordinator]
    Shell --> Core
    Shell --> Pty
    Shell --> Bridge
    Shell --> Acp
    Shell --> Safety
  end

  subgraph disk [User-local disk]
    DB[(sessions.db schema v12)]
    BridgeDir[bridge/ inbox outbox session.json instance.lock]
    Projects[Documents/PaintADE-Projekte]
    Audit[audit.jsonl]
  end

  subgraph agents [Provider processes]
    PTYProc[PTY CLI TUI]
    ACPProc[ACP JSON-RPC stdio]
    MCP[paintade-mcp stdio]
  end

  ui -->|invoke / events| host
  Core --> DB
  Core --> Projects
  Core --> Audit
  Bridge --> BridgeDir
  Pty --> PTYProc
  Acp --> ACPProc
  PTYProc --> MCP
  ACPProc -->|session/new mcpServers| MCP
  MCP --> BridgeDir
  CLI[paintade CLI] --> BridgeDir
```

**Authority rule:** the WebView may never be the source of truth for identity, inbox cursors, schema migration, or confirmation. React holds presentation state. Rust commits SQLite, mints tokens, and writes PTYs.

### 3. Monorepo layout

Keep `PaintADE-mac/` at the repo root. Add a JS + Cargo workspace beside it.

```
PaintADE/
  PaintADE-mac/                  # existing Swift app — stays
  apps/
    desktop/                     # Tauri 2 + React 19 + Vite
      src/                       # React UI
      src-tauri/                 # Tauri host, thin glue
  crates/
    paintade-core/               # paths, sqlite v12, peer, safety, retention, naming, projects
    paintade-pty/                # portable-pty, env, exec handoff, readiness, tree kill
    paintade-bridge/             # file RPC server + lock + codec
    paintade-acp/                # ACP v1 client adapter
    paintade-cli/                # argv/JSON compatible rewrite of Tools/paintade
    paintade-mcp/                # stdio facade, same tool list + initialize.instructions
  packages/
    ui/                          # shared React primitives (glass, type, dock)
    protocol/                    # TS types generated from core JSON schemas / rust ts-rs
  Cargo.toml                     # workspace
  pnpm-workspace.yaml
  turbo.json
  package.json
  .github/workflows/
    macos.yml                    # existing Swift CI — unchanged contract
    desktop.yml                  # Linux + Windows + macOS Tauri/Rust/pnpm
```

**Why this split**

- `paintade-core` is usable from CLI, MCP, bridge, and the Tauri host without pulling WebView or PTY.
- `paintade-pty` isolates ConPTY / Unix PTY differences.
- `paintade-bridge` can be integration-tested with the CLI against golden JSON without a UI.
- `packages/protocol` stops React from inventing field names (`inbox_read_at` vs `inboxReadAt`).

**Tooling versions (pin in lockfiles, not here):** pnpm workspace, Turborepo pipelines `lint` / `typecheck` / `test` / `build`, Cargo workspace with `crate-type = ["lib"]` for all crates except `paintade-cli`, `paintade-mcp`, and the Tauri binary.

### 4. Platform paths

| Kind | macOS | Linux | Windows |
| --- | --- | --- | --- |
| App root (default) | `~/Library/Application Support/PaintADE-Desktop` | `$XDG_DATA_HOME/paintade-desktop` or `~/.local/share/paintade-desktop` | `%APPDATA%\PaintADE-Desktop` |
| Override | `PAINTADE_APP_SUPPORT_DIR` must be **absolute** | same | absolute, including drive-root |
| Bridge | `$root/bridge/` | same | `$root\bridge\` |
| DB | `$root/sessions.db` | same | same |
| Config | `$root/config.json` | same | same |
| Audit | `$root/audit.jsonl` | same | same |
| Images | `$root/image-artifacts/` | same | same |
| Boards | `$root/boards/` | same | same |
| Projects | `~/Documents/PaintADE-Projekte/<one-component>` | `~/Documents/PaintADE-Projekte/<one-component>` (XDG user-dirs `XDG_DOCUMENTS_DIR` if set) | `%USERPROFILE%\Documents\PaintADE-Projekte\<one-component>` |
| Grok OAuth | **Whatever the Grok CLI uses** (today macOS `~/.grok/auth.json`). Never copy into PaintADE config. Linux/Windows path is provider-owned and **not verified** in this design. | same rule | same rule |

**Why a new root.** Swift’s on-disk identity is `~/Library/Application Support/PaintADE`. Tauri must **not** open that `sessions.db`. App-id `PaintADE-Desktop` keeps layout, peer DB, bridge token, audit, images, MCP leases, and config under one folder (same isolation as `PAINTADE_APP_SUPPORT_DIR`). Linux uses lowercase `paintade-desktop` (XDG). The Swift folder remains untouched so a frozen reference binary can still run against its own data.

**`PAINTADE_APP_SUPPORT_DIR` rules (port of `PaintADEPaths.resolvedRoot`):**

- Unix: non-empty and `starts_with('/')`. Relative paths are ignored (fall back to default).
- Windows: non-empty and either `^[A-Za-z]:[\\/]` or UNC `^[\\/]{2}`. A lone `\` or `/` is **not** accepted as “drive root of current working directory”. The drive-root form `D:\paintade-isolated` is valid. Relative `.\foo` is ignored.

**`PAINTADE_BRIDGE_DIR`** remains a further override for the CLI/MCP, as in `Tools/paintade`. Resolution order (PR 3 tests):

1. `PAINTADE_BRIDGE_DIR` if set and absolute (same absolute rules as the app-support override).
2. Else `PAINTADE_APP_SUPPORT_DIR` + `/bridge` (or `\bridge`).
3. Else platform default (`…/PaintADE-Desktop/bridge`, `…/paintade-desktop/bridge`, `%APPDATA%\PaintADE-Desktop\bridge`).

No env → platform default. Do **not** hardcode `~/Library/Application Support/PaintADE/bridge`.

**Permissions (Unix)** — port `BridgeFilePermissions`: dirs `0700`, files `0600`, `O_NOFOLLOW` on the final component. Refuse symlink inbox/outbox/db/artifact-dir. Mode-enforcement failure: **do not publish `session.json`**; agent tokens may still be injected (agent-only fallback).

**Permissions (Windows)** — do not fake POSIX modes. Tests assert ACL + “not a reparse point”, not `0700`.

| Concern | Spec |
| --- | --- |
| Create | `SECURITY_ATTRIBUTES` at create: owner = current user SID. DACL: one ACE, current user `GENERIC_ALL`. **No** Everyone, **no** `BUILTIN\Users`. Administrators is **not** granted; if verification sees any ACE other than the owner, treat as enforcement failure. |
| Inheritance | On `bridge/`, `inbox/`, `outbox/`: `CONTAINER_INHERIT_ACE \| OBJECT_INHERIT_ACE` so children inherit the owner-only DACL. |
| Reparse | `CreateFile` with `FILE_FLAG_OPEN_REPARSE_POINT`; refuse if `FILE_ATTRIBUTE_REPARSE_POINT` (junctions, symlinks, mount points). Do not follow. |
| Lock | `CreateFile` `instance.lock`, then `LockFileEx(LOCKFILE_EXCLUSIVE_LOCK \| LOCKFILE_FAIL_IMMEDIATELY)` on byte range 0:1. **Keep the HANDLE open for process lifetime.** Second process fails **before** any inbox/outbox clear. `fs4::try_lock_exclusive` is an acceptable implementation only if it maps to that API and holds the handle. |
| Fail-closed | If ACL verification is uncertain: do not publish `session.json`; still serve in-memory agent tokens (matches Swift mode-enforcement). |
| Tests | Not a reparse point; DACL has no Everyone/Users ACE; second process fails before inbox wipe. |

**Project path policy** ports `ProjectPathPolicy.swift` unchanged: single component, max 120, reject `.` `..` empty separators control characters, replace `:` with `-`, do not follow base or leaf symlinks, real path must stay under base, empty newly created folder is deleted on later failure. Conflict suffix `Name 2` with `maxConflictAttempts = 10_000`.

### 5. Persistence (`paintade-core`)

Port `SessionStore.swift` behavior, not a new model.

**Engine settings (serialized store)**

Swift uses one `sqlite3*` handle and a serialized path. The port must not grow an in-process dual-writer.

```rust
// Required SqliteConnectOptions — not SQLx defaults (pool is multi-conn; busy_timeout default is 5s).
SqliteConnectOptions::new()
    .filename(path)
    .create_if_missing(true) // missing FILE only; never schema repair
    .journal_mode(SqliteJournalMode::Delete)
    .busy_timeout(Duration::from_millis(2_000));
SqlitePoolOptions::new().max_connections(1)
// plus a Mutex around SessionStore if any extra connections exist
```

- Runtime queries (not compile-time `query!`) so tests can open golden v12 files without a `DATABASE_URL` build step.
- Writes use `BEGIN IMMEDIATE` … `COMMIT` / `ROLLBACK`.
- All mutating Tauri commands **and** the bridge handler share this serialized store. Overlapping `saveLayout` and inbox CAS must not interleave.
- Golden test: open a v12 fixture with these options, close, reopen read-only, `PRAGMA journal_mode` is `delete`.
- `PRAGMA user_version` is the schema version. `currentSchemaVersion = 12`.
- `version > 12`: fail closed, **zero bytes written** (do not migrate, do not prune, do not `CREATE TABLE`).
- `version == 12`: `validateCurrentSchema()`; on missing table/column fail closed — **do not** repair.
- `CREATE TABLE IF NOT EXISTS` is legal **only** inside the `user_version < 12` migration transaction (as Swift does). It is **forbidden** when `user_version >= 12`.
- DB path must be a regular file (not a symlink / reparse point). chmod/ACL `0600` after open; failure closes the store.
- `is_operational == false` is reported as persistence, never as empty inbox/memory (`PeerMessagingStoreOutcome`).

**Migration ladder** — exact Swift `SessionStore.migrate` versions. **Versions 6–10 do not exist** as sequential migrations. After v5 (`windows.id`) the next step is `if version < 11`. Do **not** invent Claim/Run migrations. Leftover Claim/Run tables are neither created, read, nor deleted.

All of the following runs in **one** `BEGIN IMMEDIATE` transaction when `version < 12`. The four `CREATE TABLE IF NOT EXISTS` for `windows` / `projects` / `meta` / `browser_cards` run at the start of that transaction (idempotent for old files).

| From | Step | `user_version` after |
| --- | --- | --- |
| 0 | `ALTER TABLE windows ADD COLUMN workspace TEXT` if missing | 1 |
| < 2 | no-op (browser_cards already created above) | 2 |
| < 3 | `ALTER TABLE browser_cards ADD COLUMN source_name TEXT` if missing | 3 |
| < 4 | add nullable `world_x/y/width/height` on `windows` and `browser_cards` | 4 |
| < 5 | `ALTER TABLE windows ADD COLUMN id TEXT` if missing | 5 |
| < 11 | `CREATE TABLE IF NOT EXISTS peer_messages` + two indexes; `CREATE TABLE IF NOT EXISTS peer_memory` + one index | 11 |
| < 12 | `ALTER TABLE peer_messages ADD COLUMN inbox_read_at REAL` if missing | 12 |

PR 2 golden files (byte-for-byte assertions):

- Historic: v0, v1, v2, v3, v4, v5, v11 — each migrates to v12 and keeps user rows.
- Current: valid v12 — opens, **no** `CREATE TABLE`, retention may run.
- Corrupt current: v12 with a required column missing — `initializationError`, file **byte-for-byte untouched**.
- Future: v13 — fail closed, **zero bytes written**.

**Required v12 shape** (from `SessionStore.validateCurrentSchema` — **tables and columns only**; indexes are created during migrate and are **not** validated):

`windows(sort_order, provider, name, x, y, width, height, workspace, world_x, world_y, world_width, world_height, id)`

`projects(id, name, path, sort_order)`

`meta(key, value)`

`browser_cards(id, url, title, source_name, x, y, width, height, world_x, world_y, world_width, world_height, sort_order)`

`peer_messages(id, sender_agent_id, sender_name, target_agent_id, target_name, body, conversation_id, reply_to_id, status, created_at, delivered_at, inbox_read_at, completed_at, error)`

`peer_memory(id, scope, scope_id, memory_key, value, author_agent_id, author_name, created_at, updated_at)` UNIQUE `(scope, scope_id, memory_key)`

Indexes created in migrate, **not** required by `validateCurrentSchema`: `idx_peer_messages_target_status_created`, `idx_peer_messages_sender_created`, `idx_peer_memory_scope_updated`.

Timestamps are `REAL` Unix seconds, same as Swift `timeIntervalSince1970`.

**Layout save** is one transaction that replaces **both** `windows` and `browser_cards` (`SessionStore.saveLayout`). Failure rolls back and preserves the previous layout. Debounce 400 ms (`PersistenceCoordinator` default). Layout errors surface as content-free UI feedback + audit, never as a silent skip.

**Retention** (`StorageRetention.swift`):

| Store | Policy |
| --- | --- |
| `audit.jsonl` | rotate at 1 MiB or 30 days, keep 2 owner-only archives |
| `peer_messages` | delete where `created_at` older than 90 days **and** `status IN ('complete','failed')` only |
| `peer_memory` | delete where `updated_at` older than 180 days |
| Tick | on open/migrate and every 15 minutes |
| Non-terminal messages | retained even if old |
| Workspace copies / Board JSON | not auto-deleted |
| Image artifacts | dir `0700`, files `0600`; not pruned by this tick |

**Session-only (never in SQLite):** command feedback, PTY scrollback, confirmation slot, local HTML previews, onboarding task text, **CodeMirror editor cards** (until a v13 RFC).

**Onboarding navigation state** may persist (`OnboardingState.currentVersion = 2`): status/step/provider/permission/voiceChoice/agentID/sampleMessageID — no input text.

**Reserved shared-memory keys** (`WorkspaceDesk.swift`): `paintade.progress`, `paintade.sticky`, `paintade.pins`, scope id `workspace`. These do not add MCP verbs.

### 6. Peer contract (`paintade-core`)

Port `PeerMessaging.swift` as the single status machine.

**Statuses:** `queued → delivered → processing → complete|failed`.

Rules from `PeerMessageStatusMachine`:

- From `queued`, the **only** legal advance is inbox pull or user-direct delivery. A generic `allowsTransition(queued → *)` is `false` except those two dedicated helpers.
- `delivered` → `processing` | `complete` | `failed`.
- `processing` → `complete` | `failed`.
- Terminal states do not reopen. Retry = new message.
- Wake failure may only annotate a still-`queued` row with `inbox_read_at IS NULL` (`canApplyWakeFailure`). Late wake must not reset read/in-flight/terminal rows to `queued`.

**User/Voice delivery** (`terminalDelivery(userOriginated: true)` → `.directBody`):

1. Insert `PeerMessage` (`sender_agent_id = NULL`, `sender_name = "user"`).
2. Write **the body** into the target PTY (or `session/prompt` on ACP-backed cards).
3. On successful write, `afterUserDirectDelivery`: `status=delivered`, `delivered_at=now`, `inbox_read_at=now`, `error=nil`. This is `DELIVERED`. The agent must not be asked to `paintade_inbox` the same text.

**Agent-to-agent delivery** (`.inboxWake`):

1. Insert `PeerMessage`.
2. Write the **verbatim** wake string into the target PTY (or inject it as an ACP prompt — see ACP section). The string is:

   `PaintADE: New peer message in the inbox. Use paintade_inbox or paintade peer_inbox and reply directly.`

3. `DELIVERED` happens only when the target pulls. Wake is not a receipt.

**Inbox pull** (`SessionStore.pullPeerInbox`):

- Default limit 20, hard cap 50.
- Unread (`inbox_read_at IS NULL`) and non-terminal only.
- Entire batch in one `BEGIN IMMEDIATE`; each row SQL-CAS: `WHERE id=? AND status=? AND inbox_read_at IS NULL`. Any miss rolls back the batch.
- `afterInboxPull`: set `inbox_read_at`; if `queued`, also `delivered` + `delivered_at`.
- User CLI `peer_inbox` is a **non-consuming workspace dump**. Voice (when it exists) is metadata-only and non-consuming, filtered to open agent IDs, **no `body`**.
- Query failure ≠ empty. `peer_get` maps query errors to persistence, not `notFound`. Complete CAS miss is `conflict`, idempotent if already at the requested terminal status.

**Limits:** body ≤ 12_000; memory value ≤ 20_000; key ≤ 160; conversation id ≤ 160; optional spawn `name` ≤ 80; `reply_to` ≤ 160.

**Self-send forbidden** (`PeerMessaging.isSelfSend`): agent ID match or case-insensitive name match. User/Voice addressing an open card is never self-send.

**Spawn ceilings** (unchanged wire — `AppDelegate.globalSpawnCeiling` / `peerSpawnDepthCeiling`; CLI/MCP return `conflict`):

| Limit | Value | Applies to |
| --- | --- | --- |
| Global agent-driven cards | **12** | Count of live cards with `depth > 0`. User-created (`depth = 0`) cards are **not** counted. |
| Peer spawn depth | **3** | Agent-to-agent chain; server derives depth from the live registry (`spawner.depth + 1`). User spawns stay depth 0. |
| Optional `name` | 80 | `invalidArgs` if over |
| `conversation_id` | 160 | `invalidArgs` if over |

Different numbers would be an open product question, not a silent change.

**Spawn** (`WindowManager.spawnAgent` / `spawnAgentWithInitialPeerMessage` + `AppDelegate.handlePeerRequest`):

- Only `provider` required.
- Optional name from callsign pool; optional first task.
- **Dangerous user/voice first task:** open an **idle** card (`task: nil`), arm the shared 20s confirmation slot (same as `peer_send`). Persist the `PeerMessage` and write the body **only after Yes**. A crash before Yes must not leave a `queued` body that a later process could deliver. If the slot is already armed → `conflict`, nothing spawned. If confirmation cannot be requested after idle spawn → card stays idle, response `unavailable`, task not sent.
- Harmless user/voice first task: persist + direct body write (no extra slot).
- Agent-to-agent first task: persist + wake, **ungated**.
- Persistence failure of an **already approved** (or ungated) first message: rollback the new card. If rollback itself cannot be saved: explicit `partial` with stable agent ID + retry hint (`AgentPeerSpawnOutcome.rolledBack`).
- Delegated spawn inherits **source workspace**, not the currently selected project (`SpawnWorkspace.resolve`).
- User-originated cards use the current project workspace.
- Invented startup tasks are dropped (`shouldDropInventedStartupTask` matches wake text / “opening this card is not a task” / “paintade peer workspace”).

**Git worktree isolation (opt-in):** a spawn flagged `worktree` runs the agent in its own checkout instead of the project root — `paintade-core::worktree::prepare` resolves the main repository (following linked worktrees via `git worktree list --porcelain` + `--git-common-dir`), creates `<main repo>/.paintade/worktrees/<callsign-slug>` on branch `paintade/<callsign-slug>` starting at the **source workspace's HEAD**, and adds `/.paintade/` to `.git/info/exclude`. All git calls are explicit argv vectors bounded at 15 s (no shell); the callsign slug is `[a-z0-9-]` so the path can never leave the managed directory. Occupied branch/dir slots take `-2`, `-3`, … suffixes; a stale slot is never clobbered. Non-repo workspaces, repos without commits, and any git failure fail the spawn closed with a readable error. Entry points: dock prefix `wt:`/`worktree:`/`iso:` (e.g. `wt:codex: fix the tests`; a bare `wt: codex`/`wt: shell` opens the card isolated with no task), `agent_spawn` arg `worktree`, bridge `peer_spawn` arg `worktree:"true"`, CLI `paintade peer_spawn … --worktree`, MCP `paintade_spawn` arg `worktree:true`. The path convention is self-describing — `worktree::scope_path` (host `ProjectWindowScope`) and `scopeWorkspacePath` (webview `agentVisibleInProject`) strip `/.paintade/worktrees/<slug>` before the project compare, so a worktree card stays on its parent project page and shows a `wt <slug>` chrome chip. Cleanup runs through the dock (`wt: clean`, `worktree: clean`, `iso: clean`, "clean worktrees", or the command-search "Clean worktrees" action) → `worktree_prune` → `paintade_core::worktree::prune`. It removes only managed checkouts under `.paintade/worktrees/` whose branch is `paintade/<slug>` — workspaces backing an open card are skipped, `git worktree remove` itself refuses dirty or locked checkouts (fail-closed, never `--force`), and the branch is deleted with `git branch -d` only, so an unmerged tip keeps its branch. Foreign worktrees outside the managed directory are never touched, and a final `git worktree prune` clears stale admin metadata. The feedback line reports `removed` slugs and `kept` ones with a reason ("open card", "dirty or locked", "not managed"). Cards closing does not delete checkouts. Landing work runs through the dock (`wt: merge`, `wt: merge <slug>`, `worktree: merge`, "merge worktree <name>", or the command-search "Merge worktree" action) → `worktree_merge` → `paintade_core::worktree::merge`: `git merge --no-edit paintade/<slug>` into the main checkout's current branch (no tty exists behind the dock), with `merge --abort` restoring the pre-merge tree on any conflict or dirty-overlap refusal. A `MERGE_HEAD` probe runs first — a user's own in-progress merge makes the command refuse outright rather than letting that abort discard someone else's merge state. After a clean merge the managed checkout is removed unless it backs a live card ("open card") or is dirty/locked, and the now-merged branch is dropped via `-d`. A bare `wt: merge` resolves to the only managed candidate; several candidates return their names for the user to pick.

**Memory scopes:** `shared` | `thread` | `agent`. App enforces access; agents do not need a coordinator.

### 7. Bridge, CLI, MCP (`paintade-bridge`, `paintade-cli`, `paintade-mcp`)

The transport is **atomic files**, not a socket. This is load-bearing: provider MCP children and external shells already speak it. Changing it would break every live card.

```
$root/bridge/
  instance.lock     # exclusive, non-blocking
  session.json      # USER capability only, 0600, {v, token, pid, start}
  inbox/<id>.req.json
  outbox/<id>.res.json
```

**Codec** (`BridgeProtocol`, version `1`) — do not bump for additive verbs:

Request (decoded **after** a bounded owner-only no-follow read, max **128 KiB**):

```json
{
  "v": 1,
  "id": "req-charset-alphanum-dash-underscore-max-64",
  "token": "64-hex",
  "agentID": "optional-display-only-max-160",
  "cmd": "peer_send",
  "args": { "at most 32 keys, key<=80, value<=20000 chars" },
  "json": false
}
```

Invalid charset in `id` is malformed **before** any filesystem write of a response (the id becomes a filename).

Response max **512 KiB**; payload budget **480 KiB** during JSON generation. List responses (`agents`, `peer_inbox`, `memory_read`, `memory_search`) truncate to the longest item prefix that fits the budget instead of producing an unencodable response, and the agent `peer_inbox` pull marks read only the rows it actually returns. Other oversize/invalid payloads → `ok:false`, `error:"unavailable"`. Envelope:

```json
{ "v": 1, "id": "...", "ok": true, "message": "...", "error": "unauthorized", "data": {} }
```

Commands (product path): `agents`, `preview`, `browser`, `focus`, `peer_spawn`, `peer_send`, `peer_inbox`, `peer_get`, `peer_complete`, `memory_write`, `memory_read`, `memory_search`.

Board compatibility (parser-stable, implementation may lag): `spawn`, `assign`, `result`, `collect`, `board`.

Error codes: `malformed`, `unauthorized`, `unknownCommand`, `invalidArgs`, `notFound`, `conflict`, `unavailable`.

**Exactly-once:** unlink the request after a safe open, then handle. Responses publish via tmp+rename so pollers never see partial writes. Ordered stop removes `session.json`. Exclusive lock is acquired **before** any inbox/outbox clear (`start()` order in `BridgeServer`).

**Watch loop** (port `BridgeServer`: vnode **plus** 2s timer; correctness does not depend on vnode):

- **Required:** 2.0s sweep timer (`Timer.scheduledTimer(withTimeInterval: 2.0)`). This is the only path PR 3 must implement on every OS. The sweep also deletes inbox/outbox/tmp artifacts older than **TTL = 120s** (`artifactRetention`).
- **Optional:** native dir-watch for promptness — Linux `inotify`, Windows `ReadDirectoryChangesW`, macOS vnode/`kqueue`. Coalescing or missed events are OK because the 2s sweep will pick them up. Do not busy-loop.

**Lock:**

- Unix: `open(O_RDWR|O_CREAT|O_NOFOLLOW)` then `flock(LOCK_EX|LOCK_NB)`; keep fd for process lifetime.
- Windows: see §4 `LockFileEx(EXCLUSIVE|FAIL_IMMEDIATELY)` and hold the `HANDLE`.

**Identity** (`BridgeAuthority.swift`):

- Token is 64 lowercase hex, 32 random bytes, constant-time compare (`BridgeProtocol.tokenMatches`).
- USER token lives **only** in `session.json`. Never injected into provider PTYs.
- AGENT token minted per card, stored SHA-256 keyed in memory, injected as `PAINTADE_AGENT_TOKEN` **and** `PAINTADE_TOKEN` (same value). Revoked on close. Rotated every launch.
- `PAINTADE_AGENT_ID` / `PAINTADE_AGENT_NAME` are display-only. Mismatch is audited (`bridge.identity-mismatch`) and does not change rights.
- Missing/unknown token → `CallerAuthority::None` → nothing. Agent context **must not** read `session.json` (CLI already implements this).
- ACL: agents may send, read **their** inbox, complete messages addressed to them, use shared/thread memory (and their own agent memory). Users may dump the workspace inbox without moving an agent cursor.

**PTY / ACP env** (port `PaintADETooling.terminalEnvironment`):

```
TERM=xterm-256color
TMPDIR=<host TMPDIR>          # required for interactive Codex on macOS; keep on all OSes
PATH=<bundled helper dir>:$PATH
PAINTADE_DESKTOP_PROTOCOL=1
PAINTADE_BRIDGE_DIR=<bridge>
PAINTADE_TOKEN=<agent token>              # provider cards only
PAINTADE_AGENT_TOKEN=<agent token>        # same value
PAINTADE_AGENT_ID=<uuid>                  # display
PAINTADE_AGENT_NAME=<callsign>            # display
PAINTADE_SESSION_PID=<pid>                # liveness, not a credential
PAINTADE_SESSION_START=<canonical start>  # same string as session.json "start"
```

User token is never in this map.

**Portable process identity** (used for `session.json`, env, CLI liveness, and tree kill). The string in env **must equal** `session.json.start`. CLI/MCP treat pid+start mismatch as stale (exit **1**); when `PAINTADE_AGENT_TOKEN` is set they **must not** fall back to `session.json`.

| OS | Identity | Canonical `start` string |
| --- | --- | --- |
| macOS | `/bin/ps -p PID -o lstart=` with `LC_ALL=C` (same as Swift `ProcessTreeTermination.startTime`) | exact `ps` text, trimmed |
| Linux | Prefer `ps -p PID -o lstart=` `LC_ALL=C` if present; else `/proc/<pid>/stat` field 22 (starttime ticks) | `ps` text, or `proc-starttime:<decimal ticks>` |
| Windows | `OpenProcess` + `GetProcessTimes` creation `FILETIME` | unsigned decimal 64-bit (100-ns since 1601-01-01 UTC). Equality compare only — do not round-trip through RFC3339. |

Tree snapshot for kill:

- Unix: `ps -axo pid=,ppid=,lstart=` `LC_ALL=C`, child-first (port `descendantPIDs` then reverse).
- Windows: Toolhelp32 snapshot (`Process32First`/`Next`) for pid/ppid; creation FILETIME per pid for identity. **Also** assign each ConPTY root to a Win32 Job Object at spawn (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`) so descendants cannot leak if the snapshot races.

**Kill matrix** (port `ProcessTreeTermination.terminateDescendants`):

| OS | Sequence |
| --- | --- |
| Unix | If identity missing: kill only if pid is a **direct child** of PaintADE; else refuse. Else: child-first `SIGTERM`, wait **0.35s** polling 20ms, `SIGKILL` survivors. Re-check pid+start **immediately before every signal**. |
| Windows | If identity missing: refuse unless the pid is a direct child (Toolhelp `th32ParentProcessID` == PaintADE pid). Else: `GenerateConsoleCtrlEvent` to the console group if we created it; then `TerminateJobObject` / `TerminateProcess` on still-identical pids after 0.35s. Re-check FILETIME before each terminate. |

PR 3: fake pid/start liveness tests (no real processes). PTY PRs: real tree-kill tests.

**CLI rewrite** (`paintade-cli`):

- Same argv as `PaintADE-mac/Tools/paintade` (usage block is the contract).
- Timeout: `PAINTADE_BRIDGE_TIMEOUT_SECONDS` if it is an **integer 1–120**, else **30**. Non-numeric, empty, `<1`, or `>120` all fall back to 30 (do not clamp).
- Exit codes (golden tests in PR 3, also `RuntimeBoundaryTests` / MCP mapping): **0** success, **1** app/auth/stale-session, **2** usage, **124** timeout (`Tools/paintade` `exit 124`; MCP returns 124 when the child times out).
- `umask 077` / Windows owner-only create.
- No JXA. `serde_json` only.
- Path resolver tests: no env → platform default bridge; `PAINTADE_APP_SUPPORT_DIR` → `$root/bridge`; `PAINTADE_BRIDGE_DIR` wins.
- Agent liveness: if `PAINTADE_AGENT_TOKEN` is set, require live `PAINTADE_SESSION_PID`+`START`; do not fall back to `session.json`.

**MCP rewrite** (`paintade-mcp`):

- Preferred protocol `2026-07-28`; also `2025-11-25`, `2025-06-18`.
- Bounded newline reader, 128 KiB, drain oversized lines (`BoundedLineReader`).
- Tools (exact names): `paintade_list_agents`, `paintade_preview`, `paintade_spawn`, `paintade_send`, `paintade_inbox`, `paintade_get_message`, `paintade_complete_message`, `paintade_memory_write`, `paintade_memory_read`, `paintade_memory_search`.
- **No Board tools.** Selftest already forbids `paintade_assign` / run verbs.
- `initialize.instructions` must stay capability text and **must not** tell the provider to poll tools at startup. Port the current string in `PaintADEMCP.initializeInstructions` (idle until user task or wake; own the user task; spawn only parts; never self-send).
- Every tool call is a CLI/bridge invocation with the presented agent token. MCP is not a second authority.

**Preview** (`BrowserNavigation.swift`): exactly one `http`/`https` URL or a relative `.html`/`.htm` path inside the caller workspace. Local previews are session-only (not persisted as `browser_cards`). From a local preview, only loopback http(s). No DOM extraction, no custom schemes. Top-level local navigation stays HTML/HTM.

User-typed research addresses use `BrowserNavigation.resolve` (`src/browserNav.ts`): explicit `http`/`https` kept; whitespace queries become `https://www.google.com/search?q=…`; schemeless hostnames become `https://<host>`. Non-web schemes are rejected. Display is in-app (Key Decision 16); the resolve/persist rules still match Swift.

### 8. PTY runtime (`paintade-pty` + xterm.js)

**Host:** `portable_pty`. One session per agent card. **Spawn is per-OS** — do not copy the macOS `exec` sentence onto Windows.

**Spawn matrix**

| OS | Provider card | Plain terminal | Unexpected CLI exit |
| --- | --- | --- | --- |
| macOS | `executable = $SHELL` else `/bin/zsh`, **no `-l`**, cwd = workspace. After **any** shell output, send `exec <command>\n` (`commandForPTY`). | same shell, no exec | provider is PTY root after `exec` → `AGENT · ERROR` |
| Linux | `executable = $SHELL` else `/bin/bash`, **no `-l`**, then same `exec` handoff | same | same |
| Windows | **No wrapper shell, no `exec`.** Resolve the provider binary (`OnboardingProviderProbe` + `PATHEXT`) and spawn it as the ConPTY root. | spawn `powershell.exe`, fallback `cmd.exe` | ConPTY root **is** the provider → `AGENT · ERROR` on process exit |

If a workspace is set and missing/unreadable/unwritable/symlink: **fail closed** (`workspace-unavailable`). Only the **nil-workspace** (no-project) page may use `$HOME` / user profile, matching `AgentWindowController.launch`.

**`ProviderLaunchReadiness` state machine** (port the enum, not the “wait for a prompt” prose):

```
unconfigured
  configure(command) → waitingForShell  (needsProvider = command nonempty)
waitingForShell
  receivedOutput(any bytes, including empty-after-decode):
    if needsProvider → waitingToSendProvider, event .sendProviderCommand
    else → ready, event .ready
waitingToSendProvider
  receivedOutput → .none  (ignored until host sends)
  providerCommandDidSend() → waitingForProviderOutput (clear echo buffer)
waitingForProviderOutput
  strip ANSI; accumulate last 4 KiB; skip command echo once;
  hasInteractivePrompt(buffer) → ready
ready / unconfigured → .none
```

Launch timeout 30s from `beginProviderLaunchTimeout` (armed immediately after spawn, including the shell phase).

Grok READY: a recent line contains **both** `grok build` and `[stable]`. Port the other chrome detectors from `hasInteractivePrompt` (Codex `/skills` / `openai codex`, Claude `shift+tab to cycle`, Qwen composer hint, OpenCode `ask anything` + `tab agents` + `ctrl+p` + `commands`, Antigravity `agy` banner, generic line-end `>` / `›` / `❯`). Tests from `ProviderReadinessTests` are the source of truth.

Missing CLI (`isMissingProviderCommandOutput`) — all three phrases, plus the command token:

- `command not found` AND token
- `<token>: not found`
- `no such file or directory` AND token

Automatic input: one permit per observed prompt (`ProviderInputPermit`). User/Voice body write uses programmatic write (payload then Return `\r`, `TerminalInput.submitting`). Peer wake may `forceSendInput` only under `PeerWakeForcePolicy` (ready or waiting; never during `.busy` silent thinking).

Tree kill: §7 kill matrix. Identity captured right after spawn (`captureRootProcessIdentity`).

**Frontend:** xterm.js (`@xterm/xterm`) + fit + `@xterm/addon-search` + `@xterm/addon-web-links` (http/https URLs in scrollback open a research card); optional `screenReaderMode` mirrors the buffer into an aria-live region for VoiceOver/NVDA (Settings → Workspace → Accessibility); webgl renderer was evaluated and rejected (it rasterises default-bg cells opaque, breaking the transparent card glass — canvas renderer only). `TERM=xterm-256color`. PTY bytes stream **host → WebView via Tauri events** (`pty://data`), not `invoke` polling. Writes and resizes are `invoke` (`pty_write`, `pty_resize`). Do not persist scrollback. `⌘F` (macOS) / `Ctrl+F` opens a per-card find bar over the focused terminal — incremental search with match decorations, `Enter`/`Shift+Enter` or the ↑/↓ buttons cycle hits, `Esc` or × closes and returns focus; the keystroke is eaten by `attachCustomKeyEventHandler` so it never reaches the shell (where Ctrl+F is readline's forward-char). `⌘=`/`⌘+` zooms the terminal font up (8–24 px, default 12), `⌘−` zooms out and `⌘0` resets — a live xterm option plus a refit, so the PTY's cols/rows follow the new cell metrics without remounting the session. The zoom level is global across cards and session-only.

Unix PTY is PR 5. Windows ConPTY is PR 5b. Fake provider binary in CI; live ConPTY matrix is manual and **required** before claiming Windows PTY parity.

**PATH probe** (onboarding, no shell): port `OnboardingProviderProbe` — split PATH, refuse commands containing `/` or control chars, search helper dir + inherited PATH + platform fallbacks.

- macOS fallback: `/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`
- Linux fallback: `$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin`
- Windows: process PATH + `%USERPROFILE%\AppData\Local\Programs` common bins if present; use `PATHEXT`.

**MCP capability setup** (later PRs, but designed now): Claude/Codex session-local helper; OpenCode read-only JSON/JSONC structured `paintade` server; Gemini/Qwen workspace lease with recovery file + process identity, symlink-safe. Without a verified native path, capability is `cli-fallback` or `unavailable` — never a fake `native-mcp`.

**Windows ConPTY risk (High):** full-screen TUIs (Codex, Claude, OpenCode) are the product surface. This is a **fidelity** risk, not a spawn-model gap — spawn is specified above. Mitigation: live matrix per provider before “PTY parity”; CI uses a fake process that prints Grok/Codex chrome fixtures from `ProviderReadinessTests`.

### 9. ACP v1 adapter (`paintade-acp`) — optional after PTY+peer, not in the first slice

ACP ([protocol v1 overview](https://agentclientprotocol.com/protocol/v1/overview)) is JSON-RPC 2.0 between a **Client** (PaintADE) and one **Agent** subprocess:

- Client → Agent: `initialize`, `authenticate?`, `session/new` (or `session/load`), `session/prompt`, `session/cancel`
- Agent → Client: `session/update` notifications; Client methods `session/request_permission`, optional `fs/*`, `terminal/*`

This is **editor ↔ one agent**. It cannot address a sibling PaintADE card, persist an inbox, or spawn a peer. Therefore:

```mermaid
sequenceDiagram
  participant User as User/Dock
  participant Host as paintade-core
  participant Card as Card transport
  participant Peer as peer_messages
  participant Agent as Provider

  alt User or Voice task
    User->>Host: send body to target
    Host->>Peer: INSERT queued sender_agent_id=NULL
    alt PTY card
      Host->>Card: PTY write body
      Card->>Agent: TUI input
    else ACP card
      Host->>Card: session/prompt text
      Card->>Agent: JSON-RPC
    end
    Host->>Peer: delivered + inbox_read_at
  else Agent-to-agent
    Agent->>Host: paintade_send via MCP/bridge
    Host->>Peer: INSERT queued sender=agent
    alt PTY target
      Host->>Card: PTY write wake string
    else ACP target
      Host->>Card: session/prompt with wake string
    end
    Note over Agent: target still pulls paintade_inbox
    Agent->>Host: paintade_inbox CAS batch
    Host->>Peer: delivered + inbox_read_at
  end
```

**Placement rules**

- A card has `transport: pty | acp`. Default is `pty` for the six current providers.
- ACP is used only when the resolved binary is known/configured to speak ACP (explicit provider setting or a tiny handshake probe that does **not** block PTY launch on failure).
- `session/new` **must** pass the bundled `paintade-mcp` in `mcpServers` with the card’s agent token env, so ACP agents still get `paintade_spawn` / `paintade_send` / `paintade_inbox`. Peer remains the control plane.
- User/Voice body → `session/prompt` with `ContentBlock::Text`. `delivered` is recorded when the RPC is accepted (request sent and not immediately errored), analogous to a successful PTY write — not when the turn’s `stopReason` arrives. Turn completion may later drive `TASK · IN PROGRESS` / `COMPLETE` if the agent also calls `paintade_complete_message`; PaintADE must not invent `complete` from `end_turn` alone (the peer contract says only proven delivery/execution).
- Agent-to-agent: still a `PeerMessage`. Host writes the wake string via `session/prompt` **or** the agent can be instructed by that prompt to `paintade_inbox`. Do not auto-inject inbox bodies into ACP context (bodies stay behind `paintade_get_message` except for the user-direct path).
- `session/request_permission` is **not** a boolean Yes/No. The client must return an `optionId`. Mapping onto the 20s dock slot:
  - Dock **Yes** → the agent’s `allow_once` option if present, else the first option whose id contains `allow` (case-insensitive), else the first non-reject option. If none exist, fail the RPC (do not invent an id).
  - Dock **No** or **expiry** → JSON-RPC `Cancelled` outcome if the schema/result shape allows it, else `reject_once` / first reject-like `optionId`.
  - A second permission request while the slot is armed is **refused** (cancel/error the new request; do not replace the pending one).
  - An agent-supplied `approved: true` is not a user yes (same rule as Grok `paintade_confirm_*`).
- Pin `protocolVersion` to integer **1** in `paintade-acp` (`initialize` params). Do not follow unversioned “ACP v2 session-setup” pages for this crate.
- Optional `fs/read_text_file` / `fs/write_text_file` / `terminal/*`: advertise only if we can scope them to the card workspace. This program: **do not advertise fs/terminal**; let the agent use its own tools + PaintADE MCP. Advertising client fs too early creates a second filesystem authority next to the provider CLI.
- Card UI for ACP-backed agents: the glass card still exists. Show an ACP transcript pane (from `session/update` chunks) **inside the card**. Do not replace the canvas with an IDE. If the same binary also has a TUI, PTY remains preferred.

**Do not** put ACP session ids into `peer_messages`. If we later persist ACP session ids, that is a schema v13 conversation — out of scope.

### 10. UI mapping (React 19 inside one Tauri window)

**Window:** exactly one. Fullscreen (Tauri `setFullscreen`). Chrome is per-OS: macOS keeps its overlay titlebar + traffic lights (`titleBarStyle: Overlay`, `hiddenTitle`); on Windows/Linux the host strips decorations in `setup` (`set_decorations(false)`) because the native bar renders white and the Win32/GTK menu row ignores dark mode — a 30px DOM titlebar (`TitleBar.tsx`: `data-tauri-drag-region` drag/double-click-maximize + min/max/close buttons) takes over, gated on `window.isDecorated()` so it only renders where chrome was actually removed. Menu accelerators stay bound (the accelerator table hangs off the HWND, not the drawn menu row), and every menu action also has an in-app path (dock, `⌥Space` search, Settings). Browser-card child webviews still paint above DOM (Key Decision 16), so a card dragged under the strip can cover it — recoverable by dragging the card away or auto-arrange. No per-card `WebviewWindow`. Research cards render their page in a host-owned **child webview** on that window (Key Decision 16) — a child view of the window, not an extra OS window. Overlays (settings, onboarding, mission control, command search) are DOM layers, not extra OS windows, and browser views park while modal overlays are open. This also removes the Swift problem of child windows leaking onto the macOS desktop after a Space change.

**Canvas:** a full-viewport world. Cards are `position: absolute` with world frames (`world_x/y/width/height`). Camera pan/zoom exists in the data model but is **frozen by default** (`canvasNavigationEnabled = false` in `AppConfig`) — identity projection, gestures no-op — matching current behavior.

**Glass:** CSS (`backdrop-filter`, translucent fill, 1px highlight). Wallpaper from `$root/backgrounds/` (filename only, never an absolute path in config). Light/dark via `config.appearance`.

**Card types**

| Type | Surface | Persist |
| --- | --- | --- |
| Agent (PTY) | header + xterm.js | `windows` |
| Agent (ACP) | header + transcript (optional; flagged PR) | `windows` (same table; transport is runtime, not a column) |
| Browser | Card chrome (title/URL/source, address bar, back/forward/reload) + host-owned child webview for external `http(s)` (Key Decision 16). **Local HTML:** host-mediated bytes rendered in a sandboxed iframe whose document is served by Rust (loopback-only navigation). No third-party iframe. No extra OS window. | `browser_cards` except local previews (session-only) |
| Editor/Notes | CodeMirror 6 | **Session-only** until a v13 RFC. Sticky text remains `paintade.sticky`. Geometry is not stuffed into `windows.provider`. UI must say the editor card will not survive restart. |

**Header** (always visible): callsign · provider · capability · permission mode · `AGENT · …` and/or `PEER CHANNEL · ERROR` · `TASK · …`. Full error as tooltip / aria. Do not fold capability-unavailable into `AGENT · ERROR`.

**Auto-arrange** (`AutoArrangeMode`): `manual` (default), `newCards`, `automatic`. Agent and browser cards share slots. Explicit “Arrange windows now” always available.

**Project pages** (`ProjectWindowScope`): switching project hides terminal cards whose workspace ≠ current project path; PTYs keep running. Cards with `workspace = NULL` belong only to the no-project page. Browser cards stay global research cards. User-created terminals join the current project; delegated spawns keep the source workspace. Managed git worktrees (`<repo>/.paintade/worktrees/<slug>`) compare against the repo root — a worktree card stays visible on its parent project page.

**Per-card diff chip:** a 10 s host sweep runs bounded `git status --porcelain`/`diff --numstat HEAD` per agent workspace (provider-agnostic; workspaces outside a repo stay absent) and emits `agent://diff` on change only. `agent_diffs` re-seeds the map after a webview reload. The card header shows `±<files> +<added> −<removed>` — worktree-isolated agents read as their own isolated changesets. Clicking the chip fetches the real `git diff --no-color HEAD` plus the untracked-file list (`agent_diff_text`, capped at 256 KiB with a truncation marker) and shows it in a modal sheet — the number stays a whisper, the content is one click away.

**Card context menu:** right-click on a card's chrome opens a small menu — Focus, Reveal workspace (workspace cards only), Export transcript… (provider cards only), Restart, Close. Every entry calls the same helper the dock verb uses, so the confirmation gate behaves identically. The menu closes on click, right-click or Esc, and browser views park while it is open (like every modal surface).

**Agent restart:** `restart <name>` in the dock or the context-menu entry respawns the card's provider in place — same provider, name, workspace and frame under the stable agent id (an `AGENT · ERROR` card otherwise dead-ends). The session itself is new: scrollback and OSC progress do not carry over and no first task is re-sent. A worktree card keeps its worktree checkout — the workspace path is already the isolated dir, so `worktree` is not re-applied.

**Transcript export:** `export <name>` or the context menu opens the OS save dialog; the host then writes the card's terminal scrollback with ANSI sequences stripped (`paintade_pty::strip_ansi` — CSI/OSC/DCS/APC/PM/SOS plus C1 forms, UTF-8 preserved) to the picked path. Session text leaves the app only through this explicit user act; the scrollback itself stays unpersisted as before.

**Agent rename:** `rename <name> to <new>` (also `rename <name> <new>` / German `nenne …`) changes a live card's display name. The persisted layout updates first (a failed save restores the old name), then the bridge identity swaps its name while keeping its token — peer addressing resolves at send time, so peers learn the new name on their next send. Duplicates and empty names are rejected.

**Broadcast:** `all: <body>` (also `broadcast:`/`alle:`/`everyone:`/`all the agents:`) fans one user task out to every open provider card — plain shell terminals are skipped. A dangerous body arms the shared 20 s confirmation slot **once** for the whole fanout (`PendingAction::Broadcast`), never once per card; per-card delivery failures collect into an honest report instead of aborting halfway.

**Focus rail:** temporary spotlight. Primary card large on the left (live xterm or browser). Others on the right as a scrollable name/status list **without** terminal snapshots, grouped by provider with a labelled section header per group (alphabetical, accent dot + count); research cards form a trailing `Research` group. A `waiting` tag marks provider cards silent at a prompt — the same projection as the card header and attention inbox, so plain shells never badge. Click swaps the primary. `Esc` from search does **not** enter focus mode. Exit restores previous layout.

**Command dock** (bottom of the single window):

- Typed input always available in text-only mode.
- Search button + in-window `Alt+Space` (Linux/Windows) / `⌥Space` (macOS, in-app — **not** a global hotkey in v1) focuses the field.
- Suggestions grow **upward**, attached to the dock, clipped to the workspace frame.
- `Return` opens the selected result; `Tab` autocompletes; `⌘/Ctrl+Return` sends raw text; `Esc` closes suggestions and returns focus to the last agent **without** entering spotlight.
- Dispatch order (`VoiceCoordinator` parity): a pending confirmation owns the line first; then the bilingual (DE/EN) `IntentParser` port in `src/intent.ts` — send-task ("Gib Pico die Aufgabe zu …", "Tell X to …"), open/focus/close/show-all/arrange/browser intents, worktree clean/merge, broadcast (`all:`), restart, rename and export, and bare names, with fuzzy + Kölner-phonetic name matching and negation cancelling actionable intents; then the `send|ask|tell Name: body` structured form; then a bare provider word (`ProviderShortcut`); finally unmatched text goes to the focused agent — or the only open one — as a task. Named sends that do not resolve fail with the open-agent list instead of typing into a random PTY. A colon ends the command spec: every intent reads its triggers only before the first colon, so `Keno: close the ticket` delegates the body as a task instead of closing Keno — and `close <name>: task` delegates like `focus <name>: task` does. The same tiered name resolution also runs at dispatch — `src/intent.ts` exports `phoneticsResolve` for `App.tsx` focus/send/tell-form lookups — and `paintade-core::phonetics` mirrors it host-side. `resolve_target` carries full `controller(named:)` parity (exact id → unique id prefix ≥ 8 chars → exact name → edit distance that refuses ties) for peer sends, CLI and Tauri commands; `voice_resolve_agent` adds the unique Kölner-code tier on top, so the Realtime tools rescue a Germanized callsign ("Kino" → Keno) against the open cards. Contextual phrases ("ihn", "it", "den Browser") never enter fuzzy/phonetic matching — `resolve_agent`/`resolve_browser` fall back to the focused or sole card for them (`GrokVoiceCloseTarget`/`GrokVoiceBrowserCloseTarget` parity), while `paintade_focus_agent`/`paintade_send` reject them outright.
- Session-only `CommandFeedbackEntry` (`InputDispatch.swift`): states `CHECKING / CONFIRMATION / QUEUED / DELIVERING / DELIVERED / WORKING / COMPLETE / FAILED / CANCELLED / EXPIRED`. Cap 40 entries. Never persisted or audited. Yes/No and expiry update the **original** row.

**Settings:** starts on Overview; six flat pages — **Overview**, **Voice & connections** (provider CLIs, Grok OAuth, voice/TTS/voice-picker/idle-timeout controls), **Workspace** (wallpaper, dimming, arrangement, editor cards, feedback strip, now-playing chip), **Safety** (agent rights and app confirmations as clearly separate scopes on one page), **Shortcuts**, **Activity**. `⌘,` / `Ctrl+,`. Re-open returns to Overview. App safety and Agent rights remain separate (`confirmMode` vs `agentPermissionMode`). Settings use compact rows — label plus segmented control or toggle. Overview is a live dashboard — interaction mode, speech output, provider PATH count, confirmations, and agent rights all derive from the current config — and states that Realtime runs over the Grok CLI OAuth session with no generic API-key transport. Overview also carries the **Updates** row (`tauri-plugin-updater` → `releases/latest/download/latest.json` on GitHub Releases): check → download/install → restart, with a status line for checking/current/failed/installed. A quiet check also runs ~30s after launch; an available update lands in the row as a ready-to-install state rather than a modal. Release signing is CI-only: a `desktop-v*` tag runs `tauri-action` with `TAURI_SIGNING_PRIVATE_KEY` from repo secrets into a draft release — the key never enters the repository and local dev builds need no signing material. The Voice page's push-to-talk key is set with a press-to-capture field (keydown → canonical accelerator, Esc cancels, bare modifiers don't commit; bare presses only bind F-keys — anything else needs Ctrl/Alt/⌘ so the global hotkey cannot swallow ordinary typing) — no accelerator syntax to guess. Workspace also holds the Accessibility toggle (`screenReaderMode`) and a completion-chime toggle (a two-tone WebAudio beep on terminal task transitions, unfocused windows only).

**Now-playing chip:** an ambient pill in the canvas corner showing the current track with artwork, position and duration (`media_now_playing`, `nowPlayingEnabled`, default on). macOS asks Spotify/Music via AppleScript under a 4s timeout (Spotify also returns `artwork url`; Music keeps artwork as bytes and reports none); Linux asks MPRIS via `playerctl` including `mpris:artUrl`; Windows probes GSMTC via a bounded `powershell -Command` shim (WinRT `AsTask` reflection — playback status, timeline and media properties; artwork is a stream reference, not a URL, so Windows reports none). Stopped/trackless players return `null`, which hides the chip — paused tracks stay visible so the controls can resume them. While enabled, a host-side watcher (`media_watch`) probes adaptively — 2s playing, 3s paused, 8s idle — and pushes `media://now-playing` only on change; the webview interpolates the progress bar between events instead of polling. Hover or keyboard focus grows the pill into a mini-player: previous/play-pause/next plus a drag-to-scrub progress bar (click, pointer scrub with live preview and release-commit, `←`/`→` ±5s, `Home`/`End`) with `role="slider"` ARIA values (`media_control` — fixed `osascript` verbs under an `is running` guard on macOS, `playerctl -p` argv on Linux, fixed GSMTC verbs on Windows; the player name and seek position pass an allowlist, so nothing from the webview reaches a shell, PowerShell or AppleScript string). Narrow windows drop the player tag instead of hiding the chip. Clicking the artwork opens the player app (`media_open_player`: `open -a` on macOS, MPRIS `Raise` on Linux, no-op elsewhere). The macOS/Windows probes live as real files in `src-tauri/scripts/` and are `include_str!`'d — CI executes them on matching runners (the Music AppleScript on every macos-14 run; the Spotify one only where the app is installed, since `tell` blocks compile against the target's dictionary — a Mac without Spotify can't compile it, which is also why the probes are split per player; PowerShell runs against the real GSMTC session manager on windows-latest). No credentials, no network — the probe is local process state only; the only remote fetch is the artwork image itself (`img-src https: file:` in the CSP).

**Onboarding:** 7 English steps (`OnboardingStep`): Orientation, Provider (read-only PATH check), Workspace, Permissions (`Normal` / `Auto` / `CLI-YOLO` with extra confirm), Optional voice (**Text only default**; Enable Voice disabled or “coming later” on Linux/Windows), First task (real PeerMessage + PTY write), Ready. Interrupted run does not auto-repeat; “Open onboarding again…” is explicit. Existing workspace restore skips onboarding. Version 2 navigation state only.

**Mission Control:** Team + Notes. Draggable overlay, close button, Esc / click-outside. Notes: shared memory, readable titles, add field, delete; body expands on click. No pin UI, no related-notes in command feedback, no sticky tab in this overlay. Sticky remains its own panel (CodeMirror later).

**Text-only chrome:** no mic, no Buddy, no waveform, no `⌥⌘V`. Dock is fully typed.

**Shooting-star hand-off** (keep even without Buddy): origin is the command dock; destination is the card (or focus-rail row). Presentation only; `delivered` is still the PTY/ACP write.

**CodeMirror 6 (optional PR 11, decided later / session-only):** new card type for a workspace file or the sticky note. Language modes as needed. Never injected into a provider TUI. Opening a file is workspace-relative and host-mediated. **Session-only** in this program; do not overload `windows` or `browser_cards`. A v13 RFC is required before editor geometry persists.

### 11. Safety and confirmation (must be identical)

Port `SafetyGate.swift` and `ConfirmationCoordinator.swift`. **Rust tests ported from XCTest are the source of truth**; the pattern list below is documentation, not an implementation shortcut.

**SafetyGate** is a classifier, not a sandbox:

- Patterns (case-insensitive, as in `SafetyGate.swift`): `rm`, `rmdir`, `mkfs`, `dd if=`, `sudo`, `chmod`, `chown`, `git push`, `--force`, `force push`, `npm (i|install)`, `pip3? install`, `brew install`, `cargo install`, `löschen`/`lösch`, `delete`, `format`, `drop database`, `shutdown`, `reboot`.
- `requiresConfirmation(original, final, confirmationMode, bypassesConfirmations)`: bypass only when `bypassesConfirmations`; else `confirmationMode == "always"` OR classify(original) OR classify(final). A harmless source + dangerous rewrite still gates and quotes the **final** text.
- `requiresConfirmationForUserMutation` is the un-rewritten wrapper used by dock and bridge.
- Agent-to-agent peer texts over the bridge remain **ungated**.
- App-YOLO (`confirmMode`: `dangerous` | `always` | `never`/`yolo`) is **not** provider YOLO (`agentPermissionMode`: `normal` | `automatic` | `yolo`). Never derive one from the other.
- Confirmation utterance classifier: whole-utterance only; German and English yes/no words/phrases; fillers `{please, just, really, then}`; “I will do it tomorrow” is unclear.

**ConfirmationCoordinator:** one pending slot, TTL **20s**, owners `fusion | grok | bridge`. Text-only v1 arms **`.bridge`** for dock **and** user-token CLI mutations. That is an **intentional remap** from today’s Swift path, which arms `.fusion` via `VoiceCoordinator.dispatchBridgedPeerSend` for bridged user sends. It must still be the **same** slot: a second gated action from either door is `conflict` / rejected. `fusion`/`grok` remain reserved for a later Voice RFC. `arm` fails if occupied. Expiry updates the original feedback row to `expired`. `activate` refreshes TTL after async prep.

### 12. Voice (out of this program)

Text-only peer desktop. Voice is a **later RFC**, not a numbered PR here.

Grok Realtime + standalone TTS have since shipped (dock mic, `⌥⌘V`, `voice_*` commands, `voice:*` events). A configurable global **push-to-talk** key (`voice_ptt_enabled`/`voice_ptt_key`, default `F6`, `tauri-plugin-global-shortcut` + `voice_ptt_bind`) starts a Realtime session while held and stops it on release — press/release reach the webview as `voice:ptt` bools and run the identical start/stop path as the dock toggle, so PTT can never bypass the confirmation slot.

Still out of this program: Buddy, image tray, image inputs, non-Grok transports, macOS Spaces.

Voice reuses the same Rust SafetyGate, confirmation slot, PeerMessage paths, and command feedback. Do not grow a second send path in React.

Grok credentials stay wherever the **Grok CLI** stores them; PaintADE never copies them. Do not assume `~/.grok/auth.json` exists on Linux.

### 13. Host ↔ UI IPC — two doors, one core

Tauri 2 capabilities are **allowlists**, not “the frontend is trusted”. The WebView `invoke` path and the file-RPC path **must call the same `paintade-core` functions**. A second send implementation in Tauri glue is a defect.

**Commands → core (SafetyGate column is for user-origin mutations; agent-origin is ungated):**

| Tauri command | Bridge `cmd` | Core function | SafetyGate / 20s slot |
| --- | --- | --- | --- |
| `peer_send_user` | `peer_send` (user token) | `send_peer_message(user_origin)` | **Yes** if classify/always |
| — | `peer_send` (agent token) | `send_peer_message(agent_origin)` | No |
| `agent_spawn` | `peer_spawn` (user token) | `spawn_agent` + optional first task | Dangerous first task: idle then slot |
| — | `peer_spawn` (agent token) | `spawn_agent` + wake | No; ceilings 12 / depth 3 |
| `confirm_yes` / `confirm_no` | — | `confirmation_coordinator` | Clears the **same** slot |
| `pty_write` | — | PTY write | **No** (ungated typing, like a real keyboard) |
| `pty_resize` | — | PTY resize | No |
| `agent_list` | `agents` | `list_agents` | No |
| `agent_focus` | `focus` | `focus_agent` | No |
| `preview_open` | `preview` / `browser` | `open_preview` / `open_browser` | No (not a task) |
| `peer_inbox_dump` | `peer_inbox` (user) | `load_peer_messages` non-consuming | No |
| — | `peer_inbox` (agent) | `mark_peer_inbox_read` CAS on the size-fitted prefix | No |
| — | `peer_get` / `peer_complete` | get / complete CAS | No |
| `memory_*` | `memory_read/search` (PR 3); write in PR 6/7 | memory fns | write is user-gated if ever from dock |
| `workspace_snapshot` / `layout_save` | — | store snapshot / `save_layout` | No |
| `settings_get` / `settings_set` | — | config | No raw key echo in events |
| `project_create` / `project_select` | — | project policy | No |
| `agent_close` | — | close + revoke token | App-safety confirm in default mode |

PR 3 implements codec, lock, identity, and **non-mutating** verbs only (`agents`, user `peer_inbox` dump, `peer_get`, `memory_read`, `memory_search`). User `peer_send` / dangerous `peer_spawn` / `memory_write` / `peer_complete` return `unavailable` until PR 6/7 wire the slot. Agent-to-agent send/spawn land with PR 7.

**Events (allowlist).** No tokens, no API keys, no `session.json`. `peer://message` **may** include a truncated body (≤72 chars, same as `AgentTaskStatus.preview`) for card chrome; full body is not required in the WebView (agent `peer_get` stays on the bridge). Max event payload 64 KiB; drop/truncate rather than stall the PTY stream.

| Event | Payload (content-free except noted) |
| --- | --- |
| `pty://data` | agent_id, bytes (terminal; not audited) |
| `pty://exit` | agent_id, exit code |
| `agent://status` | AgentCardStatus projection |
| `agent://activity` | agent_id, `busy`/`waiting`/`idle` — emitted by a 3s host sweep on transitions only; `waiting` means quiet output with a prompt-like last line. The `agent_activities` command returns the current map so a (re)loading webview seeds badges for already-waiting agents |
| `agent://notify` | agent_id, title, body — agent-raised notification parsed from `OSC 9`/`OSC 777 notify` escapes in the PTY stream (`OscScanner` in `paintade-pty`, tapped in `forward_events` — the bytes still reach xterm). Fields are sanitized (control chars stripped, 200-char cap). Feeds the attention inbox; OS notification only while unfocused |
| `agent://progress` | agent_id, state, progress — `OSC 9;4` (ConEmu/Windows Terminal) progress reports from the same scanner. `state`: 0 hidden, 1 normal, 2 error, 3 indeterminate, 4 warning; `progress` is 0-100 when determinate. The card renders a 3 px bottom-edge strip (accent/red/amber; indeterminate pulses; `role="progressbar"`). The registry keeps the last report per agent — `agent_progress` re-seeds after a webview reload, and exit/respawn/state-0 clear it |
| `peer://message` | ids, names, status, optional truncated preview, `user_origin`, `terminal_transition` (only on the emit that first lands the row on a terminal state) |
| `feedback://update` | CommandFeedbackEntry (session-only input text stays in UI state, not audit) |
| `confirm://ask` | handle id, quoted **final** task text, target name, `ttl_secs` |
| `layout://changed` | content-free |
| `media://now-playing` | `NowPlayingInfo \| null` — player, artist, title, playing, position/duration secs, artwork URL; emitted by the watcher only on change |
| `voice:ptt` | bool — global hold-to-talk key pressed/released (no audio, no transcript) |
| `voice:state` / `voice:transcript` / `voice:error` / `voice:tts` / `voice:tts-stop` | Realtime session state, transcript lines, error string, TTS clip id+base64 audio, stop signal |

The WebView cannot: read `session.json` or tokens; mint USER tokens; mark inbox rows read; open arbitrary files; spawn processes except through spawn/preview commands.

PR 6 tests: second gated action from CLI is `conflict` while a dock confirmation is armed, and vice versa.

CSP: `default-src 'self'; connect-src ipc: http://ipc.localhost; frame-src 'self' http://127.0.0.1:*; img-src 'self' data: https: file:` (album artwork is the only remote image); `media-src 'self' blob:` (TTS playback); `script-src 'self'` — no remote script or unsafe-eval anywhere.

### 14. Coexistence with Swift

- Keep `PaintADE-mac/` compiling during the port; `macos.yml` stays the merge gate for that tree.
- Do not delete Swift in the first PRs. Once the first usable slice (PRs 1–8 + 9b) **actually runs**, freeze `PaintADE-mac/` as in-tree **reference/fallback**. Tauri is then the shipping product on macOS, Linux, and Windows.
- Bundle Rust CLI/MCP in the **Tauri** app. Do not replace the Swift bundle helpers until that freeze.
- Default Tauri data dir is **`PaintADE-Desktop`** (see §4). Never open `~/Library/Application Support/PaintADE/sessions.db`.
- `PAINTADE_APP_SUPPORT_DIR` is a fixture/override hatch and must not be used to point Tauri at the Swift root while Swift is running.
- Golden tests: export Swift selftest JSON fixtures (request/response, schema file, wake string) and assert Rust equality.

There is **no dual-writer protocol** in this program. Swift’s `instance.lock` covers the bridge only, not layout saves, and the store has no WAL.

Inside one Tauri process the store is still serialized (`max_connections = 1` and/or mutex). That matches Swift’s single `sqlite3*` handle so inbox CAS and `saveLayout` cannot interleave.

---

## API / Interface Changes

### Unchanged (wire)

- Bridge v1 JSON, filenames, token shape, ACL, limits.
- MCP tool names, spawn-optional-name, `conversation_id` / `--thread`.
- CLI argv for peer + workspace verbs.
- Wake string, callsign pool, schema v12 columns.
- `PAINTADE_*` env var names.

### New (in-process, not on the peer wire)

- Tauri IPC commands listed above.
- Card `transport: pty | acp` (runtime, not a SQLite column in v12).
- CodeMirror card type (**session-only**; not a v12 table; v13 RFC before persistence).
- Platform path resolver + Windows absolute-path rule.
- Confirmation owner `.bridge` for dock+CLI (intentional remap; same slot).

### CLI/MCP binaries

| Today | Port |
| --- | --- |
| `PaintADE-mac/Tools/paintade` (sh+JXA) | `crates/paintade-cli` |
| `PaintADEMCP` Swift stdio | `crates/paintade-mcp` |

Argv/JSON stay; exit codes **0/1/2/124**. Implementation language changes. Bundled helper PATH still prepends the directory containing `paintade` and `paintade-mcp`.

### ACP (new, optional)

PaintADE acts as ACP **Client**. No ACP types leak into `peer_messages` or MCP tools.

---

## Data Model Changes

**None for v12.** The port reads and writes the existing schema.

Forbidden in this design:

- Adding WAL.
- Adding `transport`, ACP session id, or editor-card tables without a versioned migration (that would be v13+, fail-closed for old builds).
- Overloading `windows.provider` for editor cards.
- `CREATE TABLE IF NOT EXISTS` when `user_version >= 12`.
- Persisting command feedback, PTY scrollback, local HTML previews, or CodeMirror editor geometry.

Editor cards in PR 11 are **session-only**. If ACP session resume or editor persistence becomes a product need, open a separate **schema v13 RFC**. Until then ACP `session/new` every card start is acceptable (agents already lose PTY TUI state on restart today).

---

## Alternatives Considered

### 1. Keep Swift on macOS; write separate Linux/Windows apps

**Idea:** AppKit stays the Mac product; GTK/WinUI/Electron clones appear elsewhere.

**Pros:** Zero risk to the shipping Mac app; each OS can feel native.

**Cons:** Three peer implementations. Schema, CAS, wake string, and SafetyGate **will** drift (they already take careful tests in one codebase). The current CLI cannot be reused (JXA). Cost is N× every protocol change.

**Verdict:** Rejected. One shared Rust core. After the first usable slice runs, Tauri is the shipping app on all three OSes; Swift remains in-tree as reference, not as a second product.

### 2. Electron instead of Tauri

**Idea:** Electron + Node for PTY (`node-pty`) + better-sqlite3.

**Pros:** Mature xterm.js ecosystem; huge talent pool; `node-pty` is proven.

**Cons:** 150–200+ MB runtime; two GC heaps; Node is a weaker place to implement `O_NOFOLLOW`, owner-only ACLs, and bounded JSON writers; easier to accidentally put authority in the renderer. PaintADE’s threat model is “same-user process can already read `session.json`” — we should not widen that with a large Node surface. Tauri’s Rust host matches `paintade-core` directly.

**Verdict:** Rejected. xterm.js still runs in the Tauri WebView; PTY stays in Rust (`portable-pty`).

### 3. Iced / GPUI / native Rust UI instead of React

**Idea:** Pure Rust UI, no WebView.

**Pros:** One language; no Chromium/WebView quirks; smaller.

**Cons:** xterm.js is the practical way to render Codex/Claude/OpenCode TUIs (alt-screen, 256 color, mouse). Reimplementing that in GPUI/Iced is a product-year. CodeMirror 6 is similarly web-native. PaintADE’s glass canvas is layout-heavy; React is adequate if it is not the authority. Hiring/iteration speed for overlay UI (dock search, settings, onboarding) favors React.

**Verdict:** Rejected for v1. Revisit only if WebView TUI fidelity fails (see ConPTY risk).

### 4. Replace the peer bus with ACP-only

**Idea:** Each card is an ACP session; agents talk via the host forwarding prompts.

**Pros:** Standard protocol; structured tool calls; permission API.

**Cons:** ACP is **one client ↔ one agent**. It has no multi-agent inbox, no SQL-CAS pull, no spawn rollback/`partial`, no shared/thread/agent memory, no `paintade_inbox` for existing provider prompts. PaintADE agents already learn “on wake, pull inbox”. Replacing that is a product fork, not a port. Confirmation, ACL, and user-direct PTY typing would have to be reinvented inside ACP, badly.

**Verdict:** Rejected. ACP is an adapter. Peer stays the control plane. MCP `paintade_*` tools remain how agents reach siblings.

### 5. One OS window per card (mirror AppKit)

**Idea:** Tauri `WebviewWindow` per agent, like `AgentWindowController`.

**Pros:** Closer to the current Mac implementation; OS-level stacking.

**Cons:** Linux window managers and Windows will not keep a “PaintADE space”. Child windows leak to the desktop (the Swift app already fights this). Fullscreen serialization across N windows is the most fragile Swift code (`FullscreenTransition.swift`). The user-requested UI is **one** fullscreen canvas of floating cards — DOM `position:absolute` is the direct model.

**Verdict:** Rejected. One window is a portability feature, not a downgrade.

**Why Tauri + React + shared Rust core + ACP-as-adapter wins:** one control-plane implementation (the part that must not drift), one canvas model that actually works on Linux/Windows, web terminal/editor components that already speak the TUIs we host, and ACP as a future transport without deleting PTY or peer.

---

## Security & Privacy Considerations

**Trust boundary (unchanged):** the user login session. `0700`/`0600` (or Windows owner ACL) stop other accounts and casual browsing. A determined same-user process can read `session.json` and act as the user. Documented limitation; no privileged helper in v1.

**Threats and mitigations**

| Threat | Sev | Mitigation |
| --- | --- | --- |
| Renderer XSS reads tokens | High | Tokens never enter the WebView. CSP. Tauri allowlist. |
| Bridge request symlink / oversized read | High | `O_NOFOLLOW` / reparse refuse, 128 KiB, unlink-before-handle, inbox/outbox must be real directories |
| Second instance wipes the live bridge | High | Exclusive `instance.lock` before any cleanup |
| SQLite future-schema clobber | High | version >12: zero writes |
| v12 corruption repaired into empty workspace | High | no IF NOT EXISTS repair |
| Identity claimed by `agentID` env | High | server lookup by token hash only; missing → none |
| Agent CLI falls back to user token | High | CLI refuses `session.json` when agent env is expected |
| Path traversal via request id | High | charset `[A-Za-z0-9_-]`, id is the filename |
| Preview as local-file reader | Med | relative HTML/HTM inside workspace; loopback-only from local preview; external http(s) confined to a child webview that admits only web URLs and matches no IPC capability |
| Project folder escape | Med | `ProjectPathPolicy` port, no symlink follow |
| Dangerous user task auto-runs | Med | idle spawn then 20s slot; persist+write only after Yes; agent-to-agent remains ungated |
| Persist-before-confirm crash delivers queued body | High | do not insert PeerMessage until Yes on dangerous user first-task |
| In-process SQLite dual-writer | High | max_connections=1 + mutex; DELETE journal |
| Renderer XSS marks inbox read / mints user token | High | those operations do not exist as Tauri commands; tokens never in WebView |
| Logs leak bodies | Med | content-free logs; `PAINTADE_DEBUG_DIAGNOSTICS=1` local only; peer bodies are durable **on purpose** in SQLite |
| Two writers (Swift + Tauri) | High | separate `PaintADE-Desktop` root; never open Swift `sessions.db`; override only when Swift is not running |
| ACP fs advertised too broadly | Med | do not advertise fs/terminal in v1 adapter |
| Image artifacts | Med | 25 MiB / 1 MiB manifest / 256 entries; later PR (Voice/Buddy deferred) |

**Secrets:** Groq/DashScope keys stay in `config.json` with owner-only mode (same as today) or OS keychain in a later hardening PR. Never in peer bodies, logs, audit, or Tauri events. Grok credentials stay wherever the Grok CLI stores them; never copied.

**Audit:** compact, content-free (`action`, `source`, `target`, `outcome`, `detail` tokens like `launch-failed`). Rotate 1 MiB / 30d / 2 archives.

---

## Observability

**Logs:** port `SafeLogging` / `PaintADELog.event` — fields are enums/counts/ids, never task text. Levels: info for lifecycle, warn for persistence/bridge permission failures, error for fail-closed init.

**Metrics (local, no telemetry backend in v1):**

- Bridge: request count, timeout, unauthorized, oversize drop
- PTY: launch time, ready vs timeout vs missing CLI, unexpected exit
- Peer: send, inbox pull batch size, CAS miss, rollback/partial spawn
- SQLite: busy, migration fail, retention deleted counts
- Confirmation: arm reject (slot busy), expire

**UI:** same content-free feedback as today. Persistence failure is visible once, not a toast storm. Provider exit stays on the card.

**Alerting:** none networked. Selftest + CI are the alarms.

**Latency targets (local, SSD):**

| Path | Target |
| --- | --- |
| Layout save transaction | < 50 ms typical; 400 ms debounce |
| Bridge round-trip same machine | < 100 ms typical; CLI timeout 30 s |
| Inbox pull CAS (≤50 rows) | < 20 ms |
| PTY byte echo to xterm | < 30 ms |
| User send → PTY write start | < 50 ms after confirmation (if any) |
| ACP `session/prompt` accept | < 100 ms after handshake |

**Storage (order of magnitude):** layout + projects < 1 MB; peer bodies 12 kB × message count; 90-day terminal retention; memory 180 days; images up to 256 × 25 MiB worst case (~6.4 GB) if Voice/Buddy later lands — v1 text-only should stay well under 100 MB plus wallpaper.

---

## Rollout Plan

**Feature flags** (config.json, default-safe):

- `canvasNavigationEnabled`: false
- `voiceInterfaceEnabled`: false (and Voice is not in this program)
- `acpEnabled`: false (optional PR 10, after PTY+peer)
- `editorCardsEnabled`: false (optional PR 11, session-only)
- `confirmMode`: `dangerous`
- `agentPermissionMode`: `normal`

**First usable slice** = PRs **1–8 + 9b**:

schema v12 + file-RPC (non-mutating then mutating with slot) + Unix PTY + dock user send + spawn/inbox + text-only onboarding + project pages + arrange + focus rail.

That slice is the shipping product on **macOS, Linux, and Windows** (Windows ConPTY follows as PR 5b; until then Windows may ship the same UI with Unix-style PTY skipped or degraded — do not hold Mac/Linux ship for ConPTY). Settings polish, Mission Control, preview/browser, ACP, CodeMirror, and Voice are not required to switch Mac users off Swift.

**Stages**

1. **Library:** core + bridge codec/lock + non-mutating CLI. Golden tests vs Swift fixtures.
2. **Shell:** Tauri canvas chrome, dock chrome, no providers.
3. **Unix PTY:** xterm + `exec` handoff on macOS/Linux.
4. **Peer:** confirmation slot, user send, spawn/inbox (mutating bridge verbs).
5. **Onboarding + project pages.**
6. **After the slice:** 9a Settings, 9c preview/browser, 5b Windows ConPTY.
7. **Optional:** ACP (`acpEnabled`), CodeMirror session-only (`editorCardsEnabled`).
8. **Not this program:** Voice RFC.

**Shipping binary (decided):** As soon as the first usable slice **actually runs**, Tauri is the only shipping app on macOS, Linux, and Windows. Do not wait for Settings, Mission Control, preview cards, Windows ConPTY, ACP, CodeMirror, Voice, or a longer parity checklist. Swift is then frozen in-tree as reference/fallback, not shipped.

**Slice-acceptance checks** (this is what “the canvas works” means — not a reason to keep shipping Swift):

- Schema v12 open + migrate + fail-closed on the **PaintADE-Desktop** root
- Bridge lock + CLI + MCP selftest green
- Unix PTY ready detection for Codex, Claude, Grok (`grok build`+`[stable]`), Qwen, OpenCode, `agy`
- User send delivered = PTY write; agent send delivered = inbox pull
- Spawn rollback/partial
- SafetyGate + 20s slot tests
- Onboarding 7-step text-only
- Project pages hide terminals, keep PTYs
- No Voice required

**Rollback:** Users keep the previous Tauri bundle. Schema remains v12 on the Tauri root, so rolling back a Tauri build does not strand Tauri data. Swift’s `~/Library/Application Support/PaintADE` is never written by Tauri, so a frozen Swift reference binary still opens its own DB. **Do not bump schema** in this program of work.

**CI:**

- Keep `.github/workflows/macos.yml` **unchanged** (swift build / `swift test` / both `--selftest` / `build_app.sh debug`). That remains the **merge gate for `PaintADE-mac/**`**.
- Optional sibling `.github/workflows/desktop.yml`:
  - **Not a required GitHub check** until it is green on all three OSes for a boring interval. Prefer `continue-on-error` on the first scaffold PR.
  - **Path filters:** run only when `apps/`, `crates/`, `packages/`, `Cargo.toml`, `Cargo.lock`, `pnpm-workspace.yaml`, `package.json`, `pnpm-lock.yaml`, `turbo.json`, or `apps/desktop/**` change. Swift-only hotfixes must not wait on WebKitGTK or Windows GNU.
  - Pin Node, pnpm, and Rust toolchain versions in the workflow.
  - Jobs: `ubuntu-latest` (`cargo test --workspace`, clippy, `pnpm test`; Tauri build only when deps are documented), `windows-latest` (`cargo test`, `pnpm test`), optional `macos-14` desktop job **in addition to** Swift, not instead. Do not add steps to `macos.yml`.
- Do not run Swift on Linux/Windows.
- Do not require live provider OAuth in CI.

---

## Resolved product decisions

These were open questions; they are now **final**.

1. **Shipping binary.** Tauri becomes the only app on all three OSes as soon as the first usable slice (PRs 1–8 + 9b) actually runs. Not “Swift until a full parity checklist.” `PaintADE-mac/` may remain in-tree as reference/fallback during the port; freeze it as reference once the slice ships. Do not delete Swift in the first PRs.
2. **CodeMirror.** Later, session-only optional PR 11 — not in the first slice. No v12 schema overload.
3. **ACP adapter.** After PTY+peer, optional behind `acpEnabled` (PR 10). `protocolVersion` 1. Not a replacement for the peer bus. Not in the first slice.
4. **`sessions.db`.** New app-id / separate data root (`PaintADE-Desktop`). Do not open Swift’s `~/Library/Application Support/PaintADE/sessions.db` by default. `PAINTADE_APP_SUPPORT_DIR` is an explicit override only when Swift is not running.

Follow-ups (not blocking the first usable slice): Board compatibility UI; Windows `desktop.ini` alias for `PaintADE-Projekte`; ACP `fs`/`terminal`; Voice RFC.

---

## References

- `docs/cross-platform-tauri-port.md` — this accepted design (in-repo copy)
- `PaintADE-mac/docs/current-state.md` — current Swift product and protocol truth until the slice ships
- `AGENTS.md` — map of the repo tree
- `PaintADE-mac/docs/architecture.md` — control-plane vs provider CLI
- `PaintADE-mac/docs/first-session.md` — peer-first happy path
- `PaintADE-mac/docs/testing.md` — selftest / XCTest / CI
- `PaintADE-mac/Sources/PaintADE/SessionStore.swift` — schema v12, fail-closed migrate, layout transaction, inbox CAS
- `PaintADE-mac/Sources/PaintADE/PeerMessaging.swift` — status machine, wake string, limits
- `PaintADE-mac/Sources/PaintADE/BridgeServer.swift` / `BridgeAuthority.swift` — file RPC, lock, identity
- `PaintADE-mac/Sources/PaintADE/SafetyGate.swift` / `ConfirmationCoordinator.swift`
- `PaintADE-mac/Sources/PaintADE/ProviderDelivery.swift` / `ProviderLaunchReadiness.swift` / `AgentTerminalView.swift`
- `PaintADE-mac/Sources/PaintADE/WindowManager.swift` — spawn, rollback, project scope, arrange
- `PaintADE-mac/Sources/PaintADE/AgentWindowController.swift` — `$SHELL` launch (no `-l`), `ProcessTreeTermination`
- `PaintADE-mac/Sources/PaintADE/AppDelegate.swift` — spawn ceilings 12 / depth 3, idle-then-confirm first task
- `PaintADE-mac/Sources/PaintADE/AgentCardStatus.swift` — `PEER CHANNEL · ERROR`
- `PaintADE-mac/Sources/PaintADE/BrowserNavigation.swift` — resolve / Google query / local preview
- `PaintADE-mac/Sources/PaintADE/PaintADEPaths.swift` / `ProjectPathPolicy.swift` / `StorageRetention.swift`
- `PaintADE-mac/Sources/PaintADEMCP/main.swift` / `Tools/paintade`
- `PaintADE-mac/Tests/PaintADETests/SafetyGateTests.swift`, `PeerMessagingTests.swift`, `RuntimeBoundaryTests.swift`
- ACP v1: https://agentclientprotocol.com/protocol/v1/overview and prompt-turn
- XDG Base Directory spec (Linux data root)

---

## Risks (summary)

| Risk | Sev | Mitigation |
| --- | --- | --- |
| ConPTY/xterm.js cannot host Codex/Claude TUIs faithfully | High | Separate Windows spawn model (binary as root); fake-chrome CI; live matrix before Windows PTY parity; Swift remains in-tree reference, not the Mac ship vehicle after the Unix slice runs |
| Accidental schema bump or WAL | High | Golden historic DBs; explicit DELETE journal; `max_connections=1`; `journal_mode=delete` after close |
| Wake string or inbox semantics drift | High | Byte-for-byte string test; CAS tests ported from Swift |
| Two writers on one DB | High | Distinct default app-id; documented override |
| ACP treated as the bus by a future PR | High | This document + `acpEnabled` flag + no ACP columns in v12 |
| Tauri WebView glass/perf with many xterms | Med | Cap visible terminals; hide (do not destroy) off-project xterms; WebGL addon |
| Windows ACL/reparse/lock incomplete | Med | Fail closed: no `session.json`; tests for DACL + reparse + second-process lock |
| Scope creep (Voice, Buddy, Spaces, ACP, editor) | Med | First usable slice = 1–8+9b; Voice is a later RFC; ACP/CodeMirror optional |

---

## PR Plan

Each PR is independently reviewable and mergeable. Do not delete Swift in any of these PRs.

**First usable slice (Linux/macOS Tauri):** PRs 1–8 + 9b.

**Optional after the slice:** 9a, 9c, 5b, 10 (`acpEnabled`), 11 (`editorCardsEnabled`, session-only).

**Not this program:** Voice (later RFC).

### PR 1 — Monorepo scaffold

- **PR title:** `chore: add pnpm/turborepo + Cargo workspace beside PaintADE-mac`
- **Files/components affected:** `package.json`, `pnpm-workspace.yaml`, `turbo.json`, `Cargo.toml`, `apps/desktop/` (empty Tauri 2 + React 19 + Vite hello-window), `crates/*` crate stubs, optional `.github/workflows/desktop.yml` (fmt/clippy/pnpm install only, **not required**, path-filtered, `continue-on-error`), `docs/cross-platform-tauri-port.md`
- **Dependencies:** none
- **Description:** Workspace layout, license/headers, `pnpm` + `cargo` build of an empty Tauri window with app-id `PaintADE-Desktop`. No schema, no peer. Do not delete Swift. Existing `macos.yml` **unchanged** and still the merge gate for `PaintADE-mac/**` until the slice ships. Pin Node/pnpm/Rust versions if desktop.yml is added.

### PR 2 — `paintade-core` schema v12 + pure policy tests

- **PR title:** `feat(core): schema v12 store, paths, safety, retention, naming`
- **Files/components affected:** `crates/paintade-core/**`, golden `sessions.db` fixtures at v0, v1, v2, v3, v4, v5, v11, v12, v12-missing-column, v13
- **Dependencies:** PR 1
- **Description:** SQLite open/migrate/validate/fail-closed; `journal_mode=DELETE`; `busy_timeout=2s`; `max_connections=1` (or mutex); `BEGIN IMMEDIATE`; layout replace of windows+browsers; peer insert/CAS/inbox pull; retention SQL; path resolver including Windows drive-root; SafetyGate **tests win over regex list**; callsign pool; spawn ceilings 12 / depth 3 as constants. Golden: `journal_mode=delete` after close; v12 missing column byte-for-byte untouched; v13 zero writes. Versions 6–10 are not sequential migrations.

### PR 3 — Bridge codec + lock + non-mutating CLI/MCP

- **PR title:** `feat(bridge): file-RPC codec, lock, identity, read-only verbs`
- **Files/components affected:** `crates/paintade-bridge/**`, `crates/paintade-cli/**`, `crates/paintade-mcp/**`, golden request/response JSON
- **Dependencies:** PR 2
- **Description:** inbox/outbox/session.json/`instance.lock` (Unix flock / Windows `LockFileEx` hold-handle). 2s sweep **required**, native dir-watch optional, TTL 120s. Lock before inbox clear. CLI argv parser for all verbs including Board. **Implemented now:** `agents`, user `peer_inbox` dump, `peer_get`, `memory_read`, `memory_search`. **Return `unavailable`:** user `peer_send`, `peer_spawn`, `memory_write`, `peer_complete`, Board, `preview`/`browser` until later PRs. Exit codes 0/1/2/124. Timeout env integer 1–120 else 30. Path tests: no env → platform default; `PAINTADE_APP_SUPPORT_DIR` → `$root/bridge`; `PAINTADE_BRIDGE_DIR` wins. Fake pid/start liveness tests. MCP tool list + bounded reader + initialize.instructions; mutating tools still hit `unavailable` via CLI.

### PR 4 — Tauri shell + canvas chrome (no PTY)

- **PR title:** `feat(desktop): single-window canvas, glass cards, dock chrome`
- **Files/components affected:** `apps/desktop/src/**`, `apps/desktop/src-tauri/**`, `packages/ui/**`
- **Dependencies:** PR 1 (UI), PR 2 (snapshot types)
- **Description:** One fullscreen window. Wallpaper + glass dummy cards with drag/resize in world coordinates. Command dock chrome with session-only dummy state. English strings. Text-only. Distinct macOS app-id (`PaintADE-Desktop`). No provider processes. No extra webview panel (v1 browser is system-browser later).

### PR 5 — Unix PTY (macOS/Linux)

- **PR title:** `feat(pty): xterm cards with Unix shell+exec and provider readiness`
- **Files/components affected:** `crates/paintade-pty/**` (Unix), `apps/desktop` xterm integration, readiness fixtures from `ProviderReadinessTests`
- **Dependencies:** PR 4, PR 2
- **Description:** `$SHELL` else zsh/bash, **no `-l`**. Any shell output → send `exec <command>`. `ProviderLaunchReadiness` state machine as specified. TMPDIR/PATH helper/PaintADE env. Grok READY = `grok build` + `[stable]`. 30s timeout. Missing-CLI three phrases. Identity-pinned SIGTERM/0.35s/SIGKILL. Fake provider binary in tests. Windows is **not** in this PR.

### PR 5b — Windows ConPTY (after Unix PTY; not in first Linux slice)

- **PR title:** `feat(pty): Windows ConPTY spawns provider as root`
- **Files/components affected:** `crates/paintade-pty` Windows backend, Job Object, FILETIME identity, tree-kill tests
- **Dependencies:** PR 5
- **Description:** Spawn resolved provider binary as ConPTY root (no `cmd` wrapper, no `exec`). Plain terminal → `powershell.exe` else `cmd.exe`. Job object at spawn. Live provider matrix required before claiming Windows PTY parity.

### PR 6 — Command dock + user peer send + confirmation

- **PR title:** `feat(desktop): dock send path, SafetyGate, 20s confirmation slot`
- **Files/components affected:** `apps/desktop` dock/search, `crates/paintade-core` send path, Tauri commands, `ConfirmationCoordinator` (owner `.bridge` for dock+CLI)
- **Dependencies:** PR 3, PR 5
- **Description:** Two doors, one core. Typed send creates `PeerMessage`, writes body to PTY, marks delivered+inbox_read_at. Search grows up; Return/Tab/Ctrl-Return/Esc as specified. User-token bridge `peer_send` becomes real and shares the slot. Tests: second gated action from CLI is `conflict` while dock confirmation is armed, and vice versa. `pty_write` remains ungated.

### PR 7 — Peer spawn, agent-to-agent, inbox CAS end-to-end

- **PR title:** `feat(peer): spawn/rollback, wake string, consuming inbox pull`
- **Files/components affected:** spawn in host + UI, bridge mutating agent verbs, MCP live against the Tauri process
- **Dependencies:** PR 6
- **Description:** `peer_spawn` only provider required; callsigns; ceilings 12 / depth 3 / name 80 / conversation_id 160. Dangerous **user** first task: idle card → same 20s slot → persist+write only after Yes. Agent-to-agent: persist+wake, ungated. Rollback vs partial. Wake string byte-for-byte. `paintade_inbox` consuming CAS; user CLI dump non-consuming. Capability badge with current matrix.

### PR 8 — English 7-step onboarding (text-only)

- **PR title:** `feat(desktop): versioned text-only onboarding`
- **Files/components affected:** `apps/desktop` onboarding overlay, `OnboardingState` v2 in core/meta
- **Dependencies:** PR 7
- **Description:** Empty workspace → 7 steps; PATH probe without a shell; permissions Normal/Auto/CLI-YOLO; voice step is Text only (Enable Voice disabled). Example task is a real PeerMessage. Restore skips onboarding. No auto-repeat on interrupt.

### PR 9a — Settings (after the usable slice)

- **PR title:** `feat(desktop): Settings Overview and SETUP/WORKSPACE/APP groups`
- **Files/components affected:** settings overlay
- **Dependencies:** PR 8
- **Description:** Overview + Connections + Voice (deferred copy) + Agent rights + Workspace + Shortcuts + App safety + Activity. App safety vs Agent rights stay separate. Not required for the first usable slice.

### PR 9b — Projects + arrange + focus rail (in the first usable slice)

- **PR title:** `feat(desktop): project pages, auto-arrange, focus rail`
- **Files/components affected:** project create under `PaintADE-Projekte`, `ProjectWindowScope`, `AutoArrangeMode`, focus rail
- **Dependencies:** PR 8
- **Description:** Project switch hides terminals and keeps PTYs. Auto-arrange for agent cards. Focus rail without terminal snapshots. This PR **is** part of the first usable slice.

### PR 9c — Preview / browser cards (after host-surface decision — decided here)

- **PR title:** `feat(desktop): local HTML preview and system-browser research cards`
- **Files/components affected:** preview host, `browser_cards` persist, `BrowserNavigation.resolve`
- **Dependencies:** PR 9b
- **Description:** Local `.html`/`.htm` via host-mediated sandboxed iframe (loopback-only). External `http(s)` persist as research cards and open in the **system browser**. Whitespace queries → Google search URL. No third-party iframe. No extra OS window.

### PR 10 — ACP v1 adapter (optional after PTY+peer)

- **PR title:** `feat(acp): optional ACP client adapter beside PTY cards`
- **Files/components affected:** `crates/paintade-acp/**`, card transport switch
- **Dependencies:** PR 7, PR 5
- **Description:** Behind `acpEnabled`. Pin `protocolVersion = 1`. `session/new` includes paintade-mcp. `session/prompt` ↔ user send. `session/request_permission` → `allow_once` / reject `optionId` mapping. Do not advertise fs/terminal. No schema change. Fake ACP agent in tests.

### PR 11 — CodeMirror 6 editor/notes card (optional, session-only, not in first slice)

- **PR title:** `feat(desktop): session-only CodeMirror workspace/notes card`
- **Files/components affected:** `apps/desktop` editor card, sticky panel
- **Dependencies:** PR 9b
- **Description:** Behind `editorCardsEnabled`. Does not replace xterm. Sticky still `paintade.sticky`. **Session-only**; UI states it will not survive restart. Do not write `windows.provider`. Persistence requires a v13 RFC. Within a card the header title is a switcher — click to type a different workspace-relative path; a dirty dot in the header shows unsaved state and switching/closing with unsaved content asks first.

### Later RFC (not a PR in this program)

- Voice (Fusion / Grok Realtime / Buddy / global hotkeys)
- Native MCP leases (`MCPIntegration.swift` port)
- Image artifacts / drag-drop
- Board compatibility UI/verbs beyond `unavailable`
- Schema v13 for ACP session resume and/or editor geometry (not sharing Swift’s `sessions.db`)
- In-canvas live webview (if v1 system-browser fallback is later rejected)
