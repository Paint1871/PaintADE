# PaintADE Remaining Cross-Platform PRs (Execute Now)

| Field | Value |
| --- | --- |
| **Status** | Implemented in working tree |
| **Date** | 2026-09-16 |
| **Author** | PaintADE engineering |
| **Repo** | `/Users/lennox/Documents/PaintADE` |
| **Accepted architecture** | [`docs/cross-platform-tauri-port.md`](./cross-platform-tauri-port.md) (Status: Accepted) |
| **Canonical product truth** | [`PaintADE-mac/docs/current-state.md`](../../PaintADE-mac/docs/current-state.md), [`AGENTS.md`](../../AGENTS.md) |
| **This document** | Implementable specification for remaining PRs 6, 7, 8, 9a, 9b, 9c, 5b, 10, 11 |

---

## Overview

The accepted Tauri port is not a greenfield product. Schema v12, the file-RPC bridge, SafetyGate, the 20-second confirmation slot, callsigns, the verbatim inbox wake string, and the peer status machine already exist in Rust. PRs 1–5 are **landed in the working tree** (uncommitted on `main`) and PRs 6–9c are now wired through the host and React surface. Windows ConPTY, the ACP v1 transport adapter, and session-only editor cards are included behind their flags.

This document specifies the remaining work so an engineer can implement it without guessing invoke names, confirmation ownership, PTY lifetime (attach vs teardown), spawn rollback, onboarding persistence, browser mediation, ACP `optionId` mapping, or CodeMirror session-only copy.

The implementation pass completed the host/UI paths described here in the
working tree. The detailed sections below remain the contract and test matrix;
they are kept as a design record rather than a claim that every provider has
been live-tested on every operating system.

The Tauri packaging path also builds `paintade` and `paintade-mcp` and bundles
them as app resources. Browser research cards now persist drag/resize changes;
local HTML previews stay session-only and render in a sandboxed in-canvas
preview surface.

**Shipping rule (final, not reopened):** as soon as PRs 1–8 + 9b actually run, Tauri is the only shipping app on macOS, Linux, and Windows. Swift stays in-tree as reference. Do not delete `PaintADE-mac/`. Distinct app-id `PaintADE-Desktop`. Never open Swift’s `sessions.db`. ACP does not replace the peer bus.

The user asked to **implement all remaining PRs in the accepted plan now**, including PR 10 (`acpEnabled`) and PR 11 (`editorCardsEnabled`, session-only, no v12 schema overload). Those two stay behind flags and are not required for the first usable slice, but they are in this program of work.

---

## Background & Motivation

### What already exists (do not re-plan)

| PR | Landed in |
| --- | --- |
| 1 | `apps/desktop/`, `crates/*`, `packages/*`, `Cargo.toml`, `pnpm-workspace.yaml`, `turbo.json`, `.github/workflows/desktop.yml` |
| 2 | `crates/paintade-core` (`store.rs`, `peer.rs`, `safety.rs`, `paths.rs`, `naming.rs`, `project.rs`, `retention.rs`), tests in `crates/paintade-core/tests/contract.rs` |
| 3 | `crates/paintade-bridge` (codec, lock, identity, 2s sweep), `crates/paintade-cli`, `crates/paintade-mcp`. Mutating verbs return `unavailable` |
| 4 | `packages/ui` (`GlassCard`, `CommandDock`, `FeedbackStrip`), `apps/desktop/src/App.tsx` dummy cards |
| 5 | `crates/paintade-pty` portable shell handoff, `apps/desktop/src/{pty.ts,XtermView.tsx,pty_host.rs}`. The host selects Unix PTY or Windows ConPTY. |

Linux data dir is `$XDG_DATA_HOME/paintade-desktop` else `~/.local/share/paintade-desktop`. **Keep that.** There is no wire-compat reason to rename it to `paintade`.

### Pain the remaining PRs close

The historical scaffold was a canvas with dummy cards and renderer-owned PTY
spawns. That baseline has been replaced in the working tree: `DesktopHost`
starts `SessionStore` and `BridgeServer`, mints agent tokens, owns stable card
ids and `PeerMessage` rows, and exposes only attach/write/resize PTY commands.

Swift already has the contracts. Remaining PRs port those contracts onto the landed Rust crates and replace dummy chrome with a host-owned runtime.

---

## Goals & Non-Goals

### Goals

- Make **user `peer_send`** real on both doors (dock `invoke` and user-token file-RPC) through **one** `paintade-core` function, with SafetyGate and a single 20s slot owned by `.bridge`.
- Keep **`pty_write` ungated** (xterm typing is a keyboard).
- Make **spawn / rollback / consuming inbox / agent verbs / capability badges** real (PR 7).
- Ship the **7-step English text-only onboarding** (PR 8) and **project pages + arrange + focus rail** (PR 9b) so the first usable slice runs.
- Implement Settings (PR 9a), local HTML preview + system-browser research cards (PR 9c), Windows ConPTY (PR 5b), ACP v1 behind `acpEnabled` (PR 10), and session-only CodeMirror behind `editorCardsEnabled` (PR 11).
- Preserve schema v12, wake string, CLI argv/JSON, MCP tool names, callsign pool, spawn ceilings 12 / depth 3.

### Non-goals

- Fusion PTT, Buddy, image tray and global hotkeys. Grok Realtime + standalone TTS shipped separately (see below).
- Deleting `PaintADE-mac/`. Opening Swift’s `~/Library/Application Support/PaintADE/sessions.db`. WAL. Schema v13.
- Replacing the peer bus with ACP. Advertising ACP `fs/*` or `terminal/*`.
- Persisting CodeMirror geometry or ACP session ids (would be v13).
- Native MCP **lease writers** (Gemini/Qwen workspace leases as in `MCPIntegration.swift`). PR 7 implements the **capability matrix and read-only probes**; writing provider config files is the later “Native MCP leases” RFC.
- Board compatibility UI. Board verbs stay parser-stable `unavailable`.
- In-canvas live browsing of third-party `http(s)` (X-Frame-Options). v1 uses the system browser.
- Changing the Linux folder name `paintade-desktop` or the project folder name `PaintADE-Projekte`.

---

## Key Decisions

These are **closed**. Do not re-litigate them in remaining PRs.

1. **Tauri ships as soon as PRs 1–8 + 9b run.** Swift stays in-tree as reference. Do not delete it here.
2. **Distinct data root.** macOS `~/Library/Application Support/PaintADE-Desktop`; Linux `paintade-desktop` (keep); Windows `%APPDATA%\PaintADE-Desktop`. Never open Swift `sessions.db`.
3. **Two doors, one core.** Tauri `invoke` and file-RPC call the same `paintade-core` functions. A second send implementation in React or Tauri glue is a defect.
4. **Confirmation owner is `.bridge`** for dock **and** user-token CLI. Intentional remap from Swift’s `.fusion` arm in `VoiceCoordinator.dispatchBridgedPeerSend`. `fusion`/`grok` stay reserved. One slot, 20s, second gated action is `conflict`.
5. **`pty_write` is ungated.** `peer_send_user` is gated. Agent-to-agent send/spawn over the bridge is ungated.
6. **Dangerous user first-task: idle then confirm.** Spawn the card with `task: nil`. Persist the `PeerMessage` and write the body **only after Yes**. A crash before Yes must not leave a `queued` body. If the slot is already armed → `conflict`, nothing spawned.
7. **Host owns identity and PTY lifetime.** From PR 6 on, the WebView must not call `pty_spawn` or `pty_close`, and must not mint tokens. `XtermView` only attaches (listen / `pty_write` / `pty_resize`). Spawn is `agent_spawn`. User-X is host `agent_close` (revoke token, tree-kill, `save_layout` without the card). Hidden project cards keep their PTYs; unmounting the view is not process teardown.
8. **ACP is an adapter, not the bus.** Flag `acpEnabled` (default false). `protocolVersion` integer **1**. User/Voice body → `session/prompt`. Agent-to-agent still inserts a `PeerMessage` and the target still pulls `paintade_inbox`. Dock Yes → `allow_once` (else first allow-like `optionId`). No/expiry → `Cancelled` / reject option.
9. **CodeMirror is session-only.** Flag `editorCardsEnabled` (default false). No `windows.provider` overload. UI copy must say the card will not survive restart. Persistence needs a v13 RFC (out of this program).
10. **v1 browser:** host-mediated local HTML (loopback-only) + system browser for external `http(s)`. Research cards persist URL/title/geometry. No third-party iframe. No extra OS window.
11. **Capability matrix is the Swift function**, not a new invention. Grok never becomes `native-mcp`. Native **lease writers** are not in these PRs.
12. **Onboarding persists navigation only** in `meta` (not UserDefaults, not task text). Interrupted empty-workspace runs do not auto-repeat.
13. **Dummy cards die in PR 6.** `DUMMY_AGENTS` is scaffolding. Host restores `windows` from the store; an empty workspace is an empty canvas plus dock.
14. **Linux folder stays `paintade-desktop`.**
15. **English-only UI.** German SafetyGate words remain invisible input compatibility.

---

## Proposed Design

### 1. Landed baseline (cite, do not rebuild)

**Core (`crates/paintade-core`)** already exports:

- `SessionStore` — schema v12, `BEGIN IMMEDIATE`, `max_connections = 1` + mutex, `save_layout`, `save_peer_message`, `mark_peer_inbox_read`, `after_user_direct_delivery`, `complete_peer_message`, `add_project` / `load_projects`.
- `PeerMessageStatusMachine` — `after_user_direct_delivery`, `after_inbox_pull`, `can_apply_wake_failure`. `INBOX_WAKEUP` is the verbatim wake string.
- `ConfirmationCoordinator` — TTL 20s, owners `Fusion | Grok | Bridge`, `arm` fails if occupied.
- `requires_confirmation_for_user_mutation`, `classify_confirmation`.
- `allocate_callsign`, `GLOBAL_SPAWN_CEILING = 12`, `PEER_SPAWN_DEPTH_CEILING = 3`, `MAX_AGENT_NAME_LENGTH = 80`.
- `PathResolver` — `PaintADE-Desktop` / `paintade-desktop` / `PaintADE-Desktop`.
- `create_project_folder` / `normalized_folder_name`.

**Missing from core (add in remaining PRs, not a schema bump):**

- `get_meta` / `set_meta` on `SessionStore` (table already exists; Swift uses `current_project` and we will store `onboarding.state`).
- `AppConfig` load/save for `$root/config.json`.
- Pure `capability(...)` matrix (`ProviderDelivery.capability`).
- Pure `WindowLayout` / `FocusLayout` / `ProjectWindowScope` / `SpawnWorkspace` / `AutoArrangeMode`.
- `OnboardingState` v2 + `OnboardingStartupPolicy`.
- `BrowserNavigation::{resolve, is_web_url, is_local_web_url, resolve_local_preview}`.

**Bridge (`crates/paintade-bridge/src/dispatch.rs`)** today:

```text
Implemented: agents, user peer_inbox dump, peer_get, memory_read, memory_search
Unavailable: peer_send, peer_spawn, peer_complete, memory_write, preview, browser,
             focus, spawn, assign, result, collect, board
Agent peer_inbox: unavailable (PR 7 consuming pull)
```

**Tauri host (`apps/desktop/src-tauri/src/lib.rs`)** now registers the
host-owned workspace, peer, confirmation, project, preview, and editor
commands. `pty_spawn` and `pty_close` are intentionally absent from the
invoke table; the renderer only attaches to a host-owned session.

**PTY (`crates/paintade-pty`):** Unix `$SHELL` else zsh/bash, no `-l`, and
`exec <command>` after shell output; Windows uses `portable-pty`/ConPTY and
does not send a POSIX `exec`. Both use the 30-second readiness timeout and
provider-specific readiness evidence. `unix_pty_supported()` reports true on
Unix and Windows. A full Windows desktop link still needs a MinGW toolchain
on the build host.

**UI:** The current `CommandDock` is also the search field, with attached
suggestions, confirmation controls, focus rail, projects, browser cards, and
session-only editor cards. `DUMMY_AGENTS` remains only as an unused fixture.

### 2. Host architecture (the missing process)

Introduce a single `DesktopHost` owned by the Tauri `Builder` as `tauri::State`. React is presentation. Rust commits SQLite, mints tokens, writes PTYs, and arms the slot.

```mermaid
flowchart TB
  subgraph ui [WebView]
    Canvas[Glass cards + xterm]
    Dock[CommandDock + SearchPanel + FeedbackStrip]
    Overlays[Onboarding / Settings / Focus rail]
  end

  subgraph host [apps/desktop/src-tauri DesktopHost]
    Cmds[invoke handlers]
    Core[paintade-core send/spawn/safety/store]
    Slot[ConfirmationCoordinator owner Bridge]
    Pty[PtyRegistry]
    Acp[paintade-acp if acpEnabled]
    Bridge[BridgeServer + DispatchContext]
    Cmds --> Core
    Cmds --> Slot
    Cmds --> Pty
    Cmds --> Acp
    Bridge --> Core
    Bridge --> Slot
    Core --> Pty
  end

  subgraph disk [PaintADE-Desktop / paintade-desktop]
    DB[(sessions.db v12)]
    Cfg[config.json]
    BrDir[bridge/]
  end

  ui -->|invoke / events| Cmds
  Core --> DB
  Core --> Cfg
  Bridge --> BrDir
  CLI[paintade CLI / paintade-mcp] --> BrDir
```

**New host files (PR 6, extended later):**

```
apps/desktop/src-tauri/src/
  lib.rs              # Builder, manage(DesktopHost), invoke table
  host.rs             # DesktopHost: store, config, slot, agents, layout debounce
  commands.rs         # thin invoke wrappers
  pty_host.rs         # keep; pty_spawn / pty_close become host-internal, not invoke
  runtime.rs          # AgentRuntime { record, transport: Pty|Acp }
  send.rs             # send_peer_message (the one core path)
  spawn.rs            # spawn_idle in PR 6; first-task + rollback in PR 7
  pending.rs          # PendingAction enum
  capability.rs       # probes wrapping core matrix (PR 7)
  preview.rs          # PR 9c
  acp_host.rs         # PR 10
```

**`DesktopHost` (conceptual):**

```rust
pub struct DesktopHost {
    pub root: PathBuf,
    pub store: Arc<SessionStore>,
    pub config: Mutex<AppConfig>,
    pub confirmation: Mutex<ConfirmationCoordinator>,
    pub pending: Mutex<Option<PendingAction>>,
    pub agents: Mutex<HashMap<String, AgentRuntime>>,
    pub browsers: Mutex<HashMap<String, BrowserRuntime>>,
    pub editors: Mutex<HashMap<String, EditorRuntime>>, // PR 11, RAM only
    pub pty: PtyRegistry,
    pub bridge_registry: Arc<Mutex<BridgeAgentRegistry>>,
    pub user_token: String,           // never sent to WebView
    pub helper_dir: PathBuf,          // bundled paintade + paintade-mcp
    pub current_project_id: Mutex<Option<String>>,
    pub last_focused: Mutex<Option<String>>,
    pub layout_dirty: Mutex<Instant>,
}

pub struct AgentRuntime {
    pub id: String,                   // UUID, stable
    pub name: String,                 // callsign
    pub provider: String,             // codex|claude|gemini|grok|qwen|opencode|terminal
    pub workspace: Option<PathBuf>,
    pub depth: u32,                   // 0 = user-created
    pub source_agent_id: Option<String>,
    pub capability: Capability,
    pub permission: AgentPermissionMode,
    pub transport: CardTransport,     // Pty | Acp
    pub launch: LaunchState,
    pub failure: Option<(FailureKind, String)>,
    pub input_permit: ProviderInputPermit, // PR 5 type; wired in PR 6
    pub pending_input: Option<String>,     // at most one queued user/wake line
}

pub enum CardTransport {
    Pty,
    Acp { session_id: Option<String> }, // runtime only, not SQLite
}
```

**Startup (PR 6):**

1. `PathResolver::from_process().app_support_root()` — never Swift’s folder.
2. `SessionStore::open(sessions_db(&root))`. Fail-closed: UI shows persistence error, no fake empty inbox.
3. Load `config.json` (defaults: `confirmMode=dangerous`, `agentPermissionMode=normal`, `voiceInterfaceEnabled=false`, `acpEnabled=false`, `editorCardsEnabled=false`, `canvasNavigationEnabled=false`, `ttsEngine=off`).
4. Retention tick; schedule 15 minutes.
5. Mint user token; `BridgeServer::start` **before** any inbox/outbox clear (already in `BridgeServer`). Handler calls the same `send_peer_message` / later spawn functions. Use `block_on` on the sweep thread so `Handler` can stay the PR 3 sync `Fn`.
6. Restore `windows` + `browser_cards`. Spawn PTY (or ACP if flagged) per agent row. Do **not** invent welcome tasks (`should_drop_invented_startup_task`).
7. Restore `current_project` from `meta`. Apply `ProjectWindowScope` (hide off-project terminals; PTYs keep running).
8. Emit `workspace_snapshot` to the WebView. Empty store → empty canvas (no `DUMMY_AGENTS`).

**Bundle helpers:** copy `paintade` and `paintade-mcp` next to the Tauri binary (same idea as Swift `PaintADETooling.helperDirectory`). `terminal_environment` already prepends `helper_dir` to `PATH`. PR 6 must pass `helper_dir` and `bridge_dir` into `SpawnRequest` (today `pty_host.rs` leaves them `None`).

**PTY lifetime contract (PR 6 — one place, implement exactly).** Today `XtermView.tsx` both starts and ends the process: mount `invoke`s `pty_spawn`, and effect cleanup calls `ptyClose(agentId)` (including StrictMode remount and a `disposed` race after spawn). That is illegal once the host owns sessions.

- **Public invoke from PR 6:** `pty_write`, `pty_resize`, `pty_platform` only. Unregister `pty_spawn` and `pty_close` from `tauri::generate_handler!`. Host-internal spawn uses `paintade_pty::spawn`; host-internal teardown uses `PtySession::close` / `PtyRegistry::close`. If a lingering frontend still `invoke`s `pty_spawn` or `pty_close`, deny (`unknown` / not registered).
- **`XtermView` attaches only.** It must **not** `pty_spawn` or `pty_close` on mount, unmount, StrictMode remount, card hide, or project-page hide. It listens to `pty://data` / `pty://exit` / `agent://status` for `agent_id`, sends `pty_write` from `term.onData`, and `pty_resize` from fit. Remount of the same `agent_id` attaches to the **existing** host session (empty xterm scrollback is fine; scrollback is session-only).
- **`pty.ts`:** delete or stop exporting `ptySpawn` / `ptyClose`. Keep `ptyWrite`, `ptyResize`, `ptyPlatform`, and the listen helpers.
- **User-X (GlassCard close, PR 6):** invoke `agent_close`. Host: revoke the agent token, tree-kill the PTY (or ACP child), remove the card from the live registry, `save_layout` **without** that `windows` row. Do **not** treat unexpected provider exit as user-close (`AGENT · ERROR` card stays until the user X’s it).
- **App-safety confirmation** for close lands in PR 7 on this **same** `agent_close` path (`PendingAction::Close { agent_id }`). PR 6 is ungated close so restore cannot leave a zombie and the X button has a host path.
- **Hidden cards keep PTYs.** PR 9b project hide and the focus-rail’s non-primary rows may unmount `XtermView` or CSS-hide it. Neither is teardown. The host session, token, and process stay until `agent_close` or process exit.

### 3. Tauri command table

SafetyGate column is for **user-origin** mutations. Agent-origin is ungated. Every mutating command listed as “same core function” must be reachable from the bridge handler without a second implementation.

| Invoke | Bridge `cmd` | Core / host function | SafetyGate / 20s slot | PR |
| --- | --- | --- | --- | --- |
| `peer_send_user` | `peer_send` (user token) | `send_peer_message(User)` | **Yes** if classify/always | 6 |
| — | `peer_send` (agent token) | `send_peer_message(Agent)` | No | 7 |
| `confirm_yes` | — | `confirmation_coordinator.clear` + perform `PendingAction` | consumes the same slot | 6 |
| `confirm_no` | — | clear slot; original row `cancelled` | same slot | 6 |
| `pty_write` | — | `PtySession::write` (xterm typing) | **No** | 5 (keep) |
| `pty_resize` | — | `PtySession::resize` | No | 5 |
| `pty_platform` | — | `unix_pty_supported` / later ConPTY | No | 5 / 5b |
| — (`pty_spawn` / `pty_close`) | — | **Not registered.** Host-internal only | — | 6 (remove) |
| `agent_list` | `agents` | live `AgentSnapshot` vec | No | 6 |
| `agent_focus` | `focus` | set last-focused + optional focus-rail | No | 6 (focus); 9b rail |
| `agent_spawn` | — | `spawn_idle`: user, depth 0, **no first task** | No | **6** |
| `agent_spawn` + `task` | `peer_spawn` (user) | extends PR 6 idle spawn | Dangerous first task: idle then slot | 7 |
| — | `peer_spawn` (agent) | `spawn_agent` + wake; ceilings 12 / depth 3 | No | 7 |
| `agent_close` | — | revoke token, tree-kill, `save_layout` without the card | No in PR 6; app-safety slot in PR 7 on this path | **6** (path); 7 (confirm) |
| `peer_inbox_dump` | `peer_inbox` (user) | `load_peer_messages` non-consuming | No | 3 (exists) |
| — | `peer_inbox` (agent) | `mark_peer_inbox_read` CAS on the size-fitted prefix | No | 7 |
| — | `peer_get` | `load_peer_message` + ACL | No | 3 |
| — | `peer_complete` | `complete_peer_message` CAS | No | 7 |
| `memory_write` | `memory_write` | `save_peer_memory` | user-gated if from dock; agent-origin ungated | 7 |
| `memory_read` / `memory_search` | same | existing dispatch | No | 3 |
| `workspace_snapshot` | — | windows + browsers + projects + config flags | No | 6 |
| `layout_save` | — | `SessionStore::save_layout` (also 400 ms debounce from host) | No | 6 |
| `settings_get` / `settings_set` | — | `AppConfig` | No raw key echo in events | 6 (get); 9a (full UI) |
| `project_create` / `project_select` / `project_open` | — | `create_project_folder` + `add_project` + `set_meta(current_project)` | No | 9b |
| `arrange_now` | — | `WindowLayout::frames` | No | 9b |
| `focus_enter` / `focus_exit` | `focus` already covers enter | `FocusLayout` | No | 9b |
| `preview_open` | `preview` | `open_preview` | No (not a task) | 9c |
| `browser_open` | `browser` | `open_browser` | No | 9c |
| `browser_focus` / `browser_close` | — | research card ops | close may use app-safety slot | 9c |
| `editor_open` / `editor_close` | — | session-only map | No persist | 11 |
| `onboarding_get` / `onboarding_patch` / `onboarding_complete` | — | `OnboardingState` in `meta` | first-task uses `send_peer_message` | 8 |
| `provider_probe` | — | `OnboardingProviderProbe` | No | 8 |

**Events (allowlist).** No tokens, no API keys, no `session.json`. Max payload 64 KiB (`MAX_EVENT_PAYLOAD` already in `paintade-pty`).

| Event | Payload |
| --- | --- |
| `pty://data` | `{ agent_id, data: base64 }` (exists) |
| `pty://exit` | `{ agent_id, exit_code }` (exists) |
| `agent://status` | `StatusSnapshot` + capability + task projection |
| `peer://message` | ids, names, status, optional preview ≤72 chars (`AgentTaskStatus.preview`) |
| `feedback://update` | `{ id, state, detail, targetName, peerMessageID }` — **not** the typed input |
| `confirm://ask` | `{ handle, owner: "bridge", quotedFinalText, targetName, expiresAt }` |
| `layout://changed` | content-free |
| `workspace://snapshot` | full presentation snapshot after restore / spawn / project switch |
| `acp://update` | `{ agent_id, chunks }` (PR 10, no secrets) |

**Feedback states** (port `CommandFeedbackState.label`):

`CHECKING | CONFIRMATION | QUEUED | DELIVERING | DELIVERED | WORKING | COMPLETE | FAILED | CANCELLED | EXPIRED`

Cap **40** entries in React. Never persist or audit input text. Yes/No/expiry update the **original** row (`CommandFeedbackCenter` identity is the entry id). CLI-originated confirmation still creates a dock row (source label `CLI`) so the user can answer.

**CSP:** keep `default-src 'self'; connect-src ipc: http://ipc.localhost`. PR 9c adds an explicit loopback preview origin (see §9c), never `*`.

### 4. The one send path

Port `WindowManager.sendPeerMessage` (`PaintADE-mac/Sources/PaintADE/WindowManager.swift` around line 2202) onto `send.rs`.

```rust
pub enum MessageOrigin {
    User,
    Agent { id: String, name: String },
}

pub enum SendOutcome {
    Stored(PeerMessage),                 // persist + terminal write attempted
    ConfirmationRequired {
        handle: ConfirmationHandle,
        quoted: String,
        target_name: String,
    },
}

pub async fn send_peer_message(
    host: &DesktopHost,
    target: &str,                        // id or name
    body: &str,
    conversation_id: Option<&str>,
    reply_to: Option<&str>,
    origin: MessageOrigin,
    feedback_id: Option<String>,         // dock entry; None for CLI
) -> Result<SendOutcome, PeerError>
```

**Rules (must match Swift):**

1. `authority == None` → `Unauthorized`.
2. Resolve target by id or case-insensitive name among **open** cards. Missing → `NotFound` (“Agent is not open.” / bridge `notFound`).
3. Plain terminal (`provider == "terminal"` / `isPlainShell`) → `InvalidArgs("The peer target must be an agent card, not a plain terminal.")`.
4. `clean(body, 12_000)`; conversation_id ≤ 160; reply_to ≤ 160. Empty/oversize → `invalidArgs`.
5. `is_self_send` → `InvalidArgs("You cannot send a peer message to yourself. The text already in this terminal is your work — do that.")`. User origin is never self-send (`sender_agent_id = None`).
6. **User origin + `requires_confirmation_for_user_mutation(text, confirmMode, bypasses)`:**
   - If slot occupied → `Conflict("Another safety confirmation is pending — nothing was sent.")`. **Do not insert.**
   - Else `arm(ConfirmationOwner::Bridge, now, on_expired)` → `PendingAction::Send { target_id, target_name, body, conversation_id, reply_to, feedback_id }`. Emit `confirm://ask` quoting the **final** text with « » (`\u{AB}` / `\u{BB}`) as Swift does. Return `ConfirmationRequired`. **Do not insert.**
7. Else insert `PeerMessage` (`id = "msg_" + UUID`, `sender_name = "user"` or agent name, `status = queued`).
8. Persistence false → `PeerError::Persistence`. Do not write the PTY.
9. Terminal write:
   - User: `terminal_text(..., DirectBody)` = the body, then Return `\r` (`TerminalInput.submitting`).
   - Agent: `INBOX_WAKEUP` exactly:  
     `PaintADE: New peer message in the inbox. Use paintade_inbox or paintade peer_inbox and reply directly.`
   - ACP-backed card (PR 10): `session/prompt` with the same string. `delivered` is RPC accept, not `stopReason`.
10. Successful **user** write → `store.after_user_direct_delivery(id, now)` (`delivered` + `delivered_at` + `inbox_read_at`). That is `DELIVERED`.
11. Agent-to-agent: PTY/ACP write is **not** a receipt. Status stays `queued` until the consuming inbox pull. Wake failure may only annotate a still-queued unread row (`can_apply_wake_failure`); message `WAKE_FAILURE_MESSAGE`.
12. **Input permit (already landed, do not document as missing).** `ProviderInputPermit` lives in `crates/paintade-pty/src/readiness.rs` (PR 5; one consumable permit per observed prompt). PR 5 did not yet attach it to a live session — PR 6 must. Put a `ProviderInputPermit` plus at most **one** `pending_input: Option<String>` on `AgentRuntime` (or `PtySession`). The PTY read loop updates the permit via `observe_prompt` / `observe_output` using existing `has_interactive_prompt` / `ProviderPromptEvidence`. User-body write **must** `consume()` then write body + `\r`; if `consume()` is false, store that one pending line and flush on the next `observe_prompt`. Do **not** fall back to “write when `LaunchState::Ready`” — Ready is not a prompt permit, and a silent thinking stretch can look idle. `pty_write` from xterm typing stays ungated and does not consume the permit. **PR 7** ports `PeerWakeForcePolicy` (`PeerMessaging.swift`) for **agent** wake only: force-send when `hasProviderLaunched && activity != .busy && (isReadyForInput || activity == .waiting)`; never during busy silent thinking. The permit path is always preferred; force is the wake fallback, not the user-body path.

**`confirm_yes` / `confirm_no`:**

- Must match `pending.handle`. Mismatch → `conflict`.
- Yes: `clear(handle)` then perform the `PendingAction` (insert + write). Update the original feedback row. `activate` is available if async prep needs a fresh 20s; PR 6 send does not need rewrite, so arm TTL is enough.
- No: `clear`; feedback `CANCELLED` / “Okay, I won’t do that.”
- Expiry callback: `EXPIRED` on the original row; pending dropped; no insert.
- Typed dock `yes`/`no` while a slot is armed: `classify_confirmation` **first**, same as `VoiceCoordinator.dispatch`. Unclear text **must not** fall through into a PTY (`SafetyGate.classifyConfirmation` “I will do it tomorrow” is unclear). Do not create a second history row for the answer (`AppDelegate.submitCommand`).

**Question copy (English):**

`This would send «{final}» as a peer message to {name}. Should I send it?`

Dock shows **Yes** / **No** on that row. 20s remaining may be displayed; expiry is authoritative in Rust.

### 5. Search UX (PR 6)

Port `CommandCenterPopup` + `CommandBarController` onto the existing dock. The dock field remains the **only** text field. Suggestions are a DOM panel, not a second window.

**Chrome**

- Panel attached to `.pa-dock-wrap`, grows **upward**, width **594** (dock width in `CommandDock.tsx`), clipped to the workspace frame.
- Header: empty query → `COMMAND SEARCH`; non-empty → `SUGGESTIONS`.
- Max **6** visible rows (height 46px); rank up to 50.
- Footer: `Return open · ⌘Return send · Esc close`. On Linux/Windows the footer reads `Ctrl+Return send`. If more than 6 matches: `{n} shown · keep typing to narrow · Return open · ⌘/Ctrl+Return send`.
- Empty matches: `No matching command`.

**Keys** (must match Swift)

| Key | Behavior |
| --- | --- |
| Dock search button | focus the field and show the panel |
| `⌥Space` (macOS) / `Alt+Space` (Linux/Windows) | **in-app only**, not a global hotkey: focus the field |
| `Return` | if panel open and a row selected → execute that action (focus agent, open provider, settings, …). If nothing selected → same as raw send |
| `Tab` | autocomplete: replace the field with the selected **title** (`CommandCenterPopup.autocomplete`) |
| `⌘Return` / `Ctrl+Return` | hide panel, send **raw** text via `peer_send_user` to last-focused **agent** (not a plain terminal) |
| `Esc` | hide panel, clear/blur field, return keyboard focus to the last agent **without** entering spotlight focus mode |
| `↑` / `↓` | move selection; do not steal OS history until the panel is closed (Swift uses history only when navigate returns false) |

**Default catalog** (same kinds as `PopupResult.Kind`): agents, actions, projects, providers.

- Agents: `{name}` / `{provider} · {capability} · {AGENT/TASK line}` / hint `↵ focus`.
- Actions: `Settings`, `Open browser` (no-op until 9c; hide or disable with subtitle “Coming in preview PR” until 9c), `New project…` / `Open project…` (no-op until 9b except we can still list them as disabled), `Arrange windows now` (no-op until 9b). PR 6 must include **Settings** (opens empty overlay or a stub that 9a fills) and **Open {provider}** / **Open Terminal**.
- Providers: `Open Codex` … `Open Terminal`.
- Mission Control / Notes / Sticky: **not** in PR 6. Add Notes/Sticky when 9a Activity / PR 11 land. Do not advertise Voice.

**Ranking:** port `FuzzyMatcher` (fold case/diacritic/width, greedy subsequence, match +16, gap penalties, word-boundary and consecutive bonuses, first-char ×2). Empty query score 0 (show default list). Put a small TS port in `packages/ui` or `apps/desktop/src/search.ts` with golden cases from `FuzzyMatcher.swift`.

**Raw send target:** `last_focused` agent card. If none, or last focused is a terminal, `peer_send_user` returns `notFound` / invalidArgs and the feedback row goes `FAILED` (“Agent is not open.” / “The peer target must be an agent card…”). Do **not** invent an orchestrator.

PR 6 does **not** port the full `IntentParser` (voice RFC). A tiny prefix is allowed: `Tell {Name}: {rest}` / `{Name}: {rest}` routes to that agent (onboarding uses `Tell {agent}: {sampleTask}` in Swift). If the name does not resolve, fail the row; do not type into a random PTY.

### 6. PR 6 — Dock send + SafetyGate + 20s confirmation

**Replace dummy cards.** Delete `DUMMY_AGENTS` as the live source of truth (`apps/desktop/src/dummyAgents.ts` may remain as a Story-like fixture, not mounted). `App.tsx` renders `workspace_snapshot`.

**`+` button:** opens a **plain terminal** (current `openTerminal` behavior) via `agent_spawn { provider: "terminal" }` so the host owns the id. Terminals cannot be `peer_send` targets. `provider: "terminal"` is **UI-only**; the bridge still rejects it as `invalidArgs` (“Provider is missing or unknown.”) when PR 7 wires `peer_spawn`.

**Search “Open Codex” etc.:** `agent_spawn { provider }` with **no `task`** (idle card). This is the PR 6 invoke. Bridge `peer_spawn` stays `unavailable` until PR 7. PR 7 **extends** this same `agent_spawn` with optional first-task / idle-then-confirm / ceilings; it does not introduce the command.

**`XtermView` / `pty.ts` (required PR 6 edits):** strip `ptySpawn` / `ptyClose`. Mount only attaches; cleanup only disposes the xterm instance and unsubscribes events. GlassCard `onClose` calls `agent_close`, not a React-only `filter` of local state.

Minimum PR 6 spawn (`spawn_idle`: user, depth 0, **no first task** — reject a `task` argument if the frontend sends one):

- Callsign from `allocate_callsign`.
- UUID id.
- Workspace = current project path or `None` (no-project page → `$HOME` cwd).
- Mint agent token via `BridgeAgentRegistry::register`; inject on PTY env (`PAINTADE_TOKEN` + `PAINTADE_AGENT_TOKEN`).
- `SpawnRequest.helper_dir` / `bridge_dir` / `session_pid` / `session_start` set from host.
- Save layout (400 ms debounce, `LAYOUT_SAVE_DEBOUNCE_MS`).
- Unexpected provider exit → visible `AGENT · ERROR`, never user-close.

**PR 6 user-X (`agent_close`):** host close is the only teardown. Sequence: revoke token → identity-pinned tree-kill → drop `AgentRuntime` → `save_layout` without that card. React then drops the card from the snapshot. A React-only remove (filter state, leave `windows` row) is a defect (restore zombie). `pty_close` is not a substitute (kills the process, leaves the row). App-safety confirmation is **not** in PR 6; PR 7 wraps this path.

**Bridge user `peer_send`:** replace the `Command::PeerSend` arm in `dispatch.rs`. Agent token still `unavailable` until PR 7.

CLI golden messages (keep Swift wording):

- Gated: `"Safety confirmation requested — the peer message is created only after approval."` (`ok: true` in Swift returns ok with that message and `data: nil` — match that).
- Slot busy: `error: conflict`, `"Another safety confirmation is pending — nothing was sent."`
- Arm failed: `unavailable`, `"The safety confirmation could not be requested."`

**Tests (required):**

- Harmless user send: insert + PTY write body + `after_user_direct_delivery` → `delivered` and `inbox_read_at` set.
- Dangerous user send: **zero** `peer_messages` rows until Yes.
- Dock arms slot → CLI `peer_send` is `conflict`; CLI arms → dock `peer_send_user` is `conflict`.
- `pty_write` during a pending confirmation still succeeds (ungated typing).
- Expiry at 20s: no insert, feedback `expired`, slot free.
- `classify_confirmation("I will do it tomorrow")` is unclear and does not confirm.
- Tokens never appear in `workspace_snapshot` or events (string-scan test).
- `pty_spawn` and `pty_close` are **not** in the Tauri invoke table.
- `XtermView` unmount / StrictMode remount does not tree-kill: host session still accepts `pty_write` for that `agent_id`.
- User-X: `windows` row gone after `save_layout`; token revoked; PTY gone. Unexpected exit leaves the card.

**Shooting-star:** CSS from dock to target card (or later focus-rail row). Presentation only; `delivered` remains the PTY write.

### 7. PR 7 — Spawn/rollback, wake, consuming inbox, agent verbs, capability

**Bridge verbs that become real:**

| cmd | User token | Agent token |
| --- | --- | --- |
| `peer_spawn` | idle / harmless first-task / dangerous idle-then-confirm | ungated persist+wake; ceilings |
| `peer_send` | already PR 6 | ungated persist+wake |
| `peer_inbox` | dump (exists) | **consuming** `mark_peer_inbox_read` |
| `peer_complete` | allowed (workspace) | only messages addressed **to** the agent |
| `memory_write` | allowed | shared/thread + own agent scope |
| `focus` | focus agent | same if we want; Swift allows user. Implement user; agent may focus as well |

Board verbs stay `unavailable`.

**Spawn (`spawn_agent`)** — port `WindowManager.spawnAgent` + `spawnAgentWithInitialPeerMessage` + `AppDelegate.handlePeerRequest` `.peerSpawn`. PR 6 already shipped user idle spawn (`agent_spawn` / `spawn_idle`, depth 0, no task). PR 7 **extends** that function with optional `task`, idle-then-confirm, agent-origin, ceilings, and bridge `peer_spawn`. Do not add a second spawn implementation.

```rust
pub struct SpawnRequestArgs {
    pub provider: String,              // required
    pub requested_name: Option<String>, // ≤80
    pub task: Option<String>,          // ≤12_000
    pub conversation_id: Option<String>, // ≤160
    pub origin: MessageOrigin,
}

pub struct AgentLaunchResult {
    pub agent_id: String,
    pub name: String,
    pub provider_id: String,
    pub state: LaunchState,
    pub capability: Capability,
}

pub struct AgentPeerSpawnOutcome {
    pub launch: AgentLaunchResult,
    pub message: Option<PeerMessage>,
    pub initial_message_error: Option<PeerError>,
    pub rolled_back: bool,
}
```

**Provider ids:** `codex|claude|gemini|grok|qwen|opencode`. Gemini launches **`agy`**. Unknown / empty / `terminal` as `peer_spawn` provider → `invalidArgs` `"Provider is missing or unknown."` (plain terminal is a UI-only spawn).

**Ceilings (agent origin only):**

- Live cards with `depth > 0` ≥ 12 → `conflict` `"The global spawn limit has been reached."`
- `spawner.depth + 1 > 3` → `conflict` `"The peer spawn depth limit has been exceeded."`
- User origin: depth 0, not counted.

**Workspace:** `SpawnWorkspace::resolve(source_workspace, current_project)` — delegated spawn keeps the **source** workspace, not the selected project.

**Invented tasks:** `should_drop_invented_startup_task` → treat as no task.

**Dangerous user first-task sequence:**

```mermaid
sequenceDiagram
  participant CLI as Dock/CLI user
  participant Host as DesktopHost
  participant Slot as ConfirmationCoordinator
  participant DB as sessions.db
  participant PTY as provider PTY

  CLI->>Host: peer_spawn provider + dangerous task
  alt slot occupied
    Host-->>CLI: conflict, nothing spawned
  else slot free
    Host->>Host: spawn idle card (task nil)
    Host->>Slot: arm Bridge
    alt arm failed
      Host-->>CLI: unavailable, card stays idle, task not sent
    else armed
      Host-->>CLI: starting, confirmation requested
      Note over DB: no PeerMessage row yet
      alt Yes
        Slot->>Host: confirm_yes
        Host->>DB: INSERT queued
        Host->>PTY: write body + CR
        Host->>DB: after_user_direct_delivery
      else No or 20s expiry
        Note over DB: still no row; card remains idle
      end
    end
  end
```

**Harmless user first-task:** persist + direct body write (no extra slot).

**Agent-to-agent first-task:** persist + wake, ungated.

**Rollback** (port `rollbackSpawn` ~line 1036): if an already-approved / ungated first message fails to persist:

1. Remove the card from the live set.
2. `save_layout` **without** the card.
3. If layout save fails: put the card back → `rolledBack=false`, `partial=true`, `retryAgentID=id`, message `"The agent is partially set up; send the message to its agent ID instead of spawning again."`
4. If layout save succeeds: tree-kill PTY, revoke token → `rolledBack=true`, `"The spawn was rolled back because the initial peer message could not be stored."`

**Wake string test:** byte-for-byte equality with `INBOX_WAKEUP`.

**Consuming inbox:** agent `peer_inbox` loads the unread candidates, keeps the longest prefix that still fits the bridge response budget, then calls `SessionStore::mark_peer_inbox_read` with exactly those ids. Default limit 20, cap 50. The batch commits in `BEGIN IMMEDIATE`; each row CAS `WHERE id=? AND status=? AND inbox_read_at IS NULL`; a CAS miss skips that row instead of failing the batch. Rows that do not fit the response stay unread for the next pull — the response note says so. Query failure ≠ empty.

**Capability matrix** (port `ProviderDelivery.capability`):

```rust
pub enum Capability { NativeMcp, CliFallback, Unavailable } // "native-mcp" | "cli-fallback" | "unavailable"

pub fn capability(
    provider_id: &str,
    workspace: Option<&str>,
    helper_available: bool,
    cli_fallback_available: bool,
    native_configured: Option<bool>,
) -> Capability
```

| Provider | Native when | Else |
| --- | --- | --- |
| `claude`, `codex` | `helper_available` | cli-fallback / unavailable |
| `opencode` | `native_configured == Some(true)` (structured JSON/JSONC `paintade` server pointing at helper) | cli-fallback |
| `gemini`, `qwen` | workspace non-empty **and** `native_configured == Some(true)` | cli-fallback (even with a workspace) |
| `grok` and unknown | never native | cli-fallback if CLI helper exists, else unavailable |

`helper_available` = bundled `paintade-mcp` exists. `cli_fallback_available` = bundled `paintade` exists.

**Read-only probes (no lease writes):**

- OpenCode: parse `opencode.json` / `opencode.jsonc` (user config locations) for a structured `paintade` MCP server whose command is the helper. Omitted probe ⇒ not native (Swift: “omitted probe must be treated as unverified”).
- Gemini/Qwen: if a compatible project config **already exists**, `native_configured = true`. Do **not** create `.gemini` / Qwen lease files in this PR.

Card chrome: capability badge always visible. `unavailable` → `PEER CHANNEL · ERROR` **not** folded into `AGENT · ERROR` (`AgentCardStatus.primary`). Guidance strings from `capabilityGuidance`.

**Permission flags** (session-scoped, new windows only — `Theme.launchConfiguration`):

| provider | Auto | YOLO |
| --- | --- | --- |
| claude | `--permission-mode auto` | `--dangerously-skip-permissions` |
| grok | `--permission-mode auto` | `--always-approve` |
| opencode | `--auto` | `--auto` (deny rules remain) |
| codex | none (badge `auto?`) | `--dangerously-bypass-approvals-and-sandbox` |
| gemini | none | `--dangerously-skip-permissions` |
| qwen | none | `--approval-mode=yolo` |

`confirmMode` (app safety) is **not** derived from `agentPermissionMode`.

**`agent_close` confirmation (same path as PR 6):** default `confirmMode` (`dangerous`/`always`) asks via the 20s slot (`PendingAction::Close { agent_id }`) **before** the PR 6 teardown sequence. YOLO/never bypasses and runs that sequence immediately. Unexpected exit is not close.

**Agent wake write:** use `ProviderInputPermit` first; if empty, `PeerWakeForcePolicy.shouldForceWake` (ready or waiting, never `.busy`). User-body writes stay on the PR 6 permit + one queued line; they do not gain force-send.

**MCP stdio:** mutating tools now succeed against the live Tauri process. `initialize.instructions` already matches Swift (`crates/paintade-mcp` `INITIALIZE_INSTRUCTIONS`) — do not tell providers to poll at startup.

### 8. PR 8 — 7-step English text-only onboarding

Port `Onboarding.swift` / `OnboardingPanel.swift` / `OnboardingStartupPolicy`. Persist in **`meta` key `onboarding.state`**, JSON, version **2**. Not UserDefaults (not portable). Not task text.

```json
{
  "version": 2,
  "status": "unseen|inProgress|completed|skipped",
  "step": "welcome|provider|workspace|permissions|voice|firstTask|finish",
  "selectedProviderID": "codex",
  "selectedPermissionMode": "normal",
  "voiceChoice": "undecided|connect|later",
  "agentID": null,
  "sampleMessageID": null,
  "updatedAt": 1710000000.0
}
```

`updatedAt` is Unix seconds (`SessionStore` convention). Decode missing fields to safe defaults (`OnboardingState.init(from:)`).

**Startup (`OnboardingStartupPolicy.decide`):**

| workspace restore | state.status | decision |
| --- | --- | --- |
| unavailable | * | hide; persistence error |
| restored | * | restore workspace; if unseen/inProgress → `skipped` (`migrateExistingWorkspace`) |
| empty | unseen | **present** |
| empty | inProgress / completed / skipped | **do not auto-repeat** |

Explicit “Open onboarding again…” (View menu + search action) calls `reset()` then `show(force: true)`.

**Steps (titles from `OnboardingStep.title`):**

1. **Orientation** — canvas, peers, text-only default. Primary: Get started.
2. **Provider** — read-only PATH probe (`OnboardingProviderProbe`). Refuse commands containing `/` or control chars. Search helper dir + `PATH` + platform fallbacks:
   - macOS: `/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`
   - Linux: `$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin`
   - Windows (also used by 5b): process `PATH` + `%USERPROFILE%\AppData\Local\Programs\...` + `PATHEXT`
   Show CLI found / CLI not on PATH and capability label (`MCP + CLI` / `CLI fallback` / `No peer channel`). Cannot continue without an installed provider (or Skip).
3. **Workspace** — Default page, New project, Open project (project APIs may be stubbed until 9b; if 8 lands first, New/Open can no-op with “Projects land in the next PR” **or** land 8 after 9b as the accepted plan already sequences 8 then 9b). Prefer implementing `project_create`/`project_select` in 9b and letting step 3 call them; until then Default page is enough to continue.
4. **Permissions** — Normal / Auto / CLI-YOLO. YOLO needs an extra in-panel confirm. Writes `agentPermissionMode` for **new** windows.
5. **Optional voice** — **Text only** (maps to `voiceChoice=later`, `voiceInterfaceEnabled=false`). **Enable Voice** (`voiceChoice=connect`, `voiceInterfaceEnabled=true`) is available when the Grok OAuth session is connected; without it the option explains that the Grok CLI sign-in is required first. User must still pick a side (`undecided` blocks Continue — Swift: “Choose Voice or Text only before starting the agent.”).
6. **First task** — `agent_spawn` selected provider, idle, depth 0. Wait until `AGENT · READY`. Button **Send example task** sends the **real** sample via `send_peer_message(User)`:

   `Inspect the current PaintADE workspace and name three important files.`

   Store `sampleMessageID` only (not the body). If the sample is dangerous under `always` mode, the shared slot applies; default `dangerous` leaves this sample ungated.
7. **Ready** — Return to workspace → `completed`.

Skip marks `skipped`. Back is allowed. Panel is a modal DOM overlay over the canvas, English-only. No mic permission prompt.

**Tests:** `OnboardingStep.totalSteps == 7`; interrupted empty workspace does not present on second `decide`; restored workspace skips; meta JSON never contains the sample task string; sample send creates a `PeerMessage` with that body.

### 9. PR 9a — Settings Overview + SETUP / WORKSPACE / APP

DOM overlay, child of the single window. `⌘,` / `Ctrl+,`. Re-open returns to **Overview**. Dock settings button opens it.

**Nav groups** (port `SettingsCategory`):

| Group | Pages |
| --- | --- |
| SETUP | Overview, Connections, Voice |
| WORKSPACE | Agent rights, Workspace |
| APP | Shortcuts, App safety, Activity |

**Overview** (required copy themes from Swift Overview):

- Current mode: Text only (Voice later).
- Provider PATH summary from the same probe.
- TTS/provider cost: PaintADE has no subscription; provider CLIs may. TTS is `Off`.
- Explicit: **GPT / API-key Realtime is not wired.**
- App safety vs Agent rights are different scopes.

**Connections:** Grok OAuth is **read-only status** “managed by the Grok CLI; PaintADE does not copy tokens.” Do not auto-switch TTS when a key is saved (`AppConfig` rule).

**Voice:** shipped controls — Text only vs Voice controls (`voiceInterfaceEnabled`), TTS engine (`off`/`grok`), Grok voice (`ara|eve|leo|rex|sal`), live OAuth/Realtime status. `grokRealtimeModel` defaults to `grok-voice-latest`. Fusion PTT, Buddy and image tray remain absent — `paintade_list_images` answers honestly that image artifacts are unsupported.

**Agent rights:** Normal / Auto / CLI-YOLO. Callout: “New windows only.”

**Workspace:** wallpaper filename from `$root/backgrounds/` (filename only), scrim, `AutoArrangeMode` (`manual` default, `newCards`, `automatic`). Arrangement control can be wired here even if 9b owns the algorithm.

**Shortcuts:** in-app only. Text-only: Command search (`⌥Space` / `Alt+Space`), Settings (`⌘,` / `Ctrl+,`). No `⌥⌘V`.

**App safety:** `confirmMode` `dangerous` | `always` | `yolo` (`never` still loads from disk as bypass). Callout: “PaintADE confirmations only. Agent rights are configured separately.”

**Activity:** read-only snapshot of open agents, last peer statuses, persistence health. Not a second inbox. Mission Control overlay (Team + Notes, Esc/click-outside) may live here as a sibling entry later; if timeboxed, the Settings page is enough for 9a. Do **not** add pin UI or related-notes in command feedback.

Each page shows a compact live status row (Swift `statusTuple` pattern).

**`settings_set`:** persist `config.json` owner-only. Never echo API keys in events (`settings://changed` is content-free flags).

### 10. PR 9b — Projects + arrange + focus rail (in the first usable slice)

**Projects**

- Base: `PathResolver.projects_base()` → `~/Documents/PaintADE-Projekte` (Linux: `XDG_DOCUMENTS_DIR` if absolute). Folder name stays German on disk; UI says “Projects”.
- Create: `normalized_folder_name` + `create_project_folder` (already in core). Then `SessionStore::add_project`. Conflict suffix `Name 2`, `MAX_CONFLICT_ATTEMPTS = 10_000`.
- Current project: `meta.current_project` (port `SessionStore.setCurrentProject`). Nil = Default page (`(Standard)` / `(Default)` label).
- **Scope** (`ProjectWindowScope.isVisible`): selected project hides terminal cards whose workspace ≠ current path; `workspace = NULL` cards are visible **only** on the Default page. Browser cards (9c) stay global. **PTYs of hidden cards keep running** (PR 6 lifetime: hide/unmount of `XtermView` is not `agent_close`). Prefer CSS-hide of off-project cards so the xterm stays attached; if React unmounts the view, remount attaches to the existing session (no spawn). User-created terminals join the current project workspace; delegated spawns keep source workspace.
- Switch restores previous frames (already in `windows.world_*`).

**Auto-arrange** (`AutoArrangeMode`):

- `manual` (default): cascade near center; never a layout slot.
- `newCards`: only the new agent/browser gets the next `WindowLayout` slot.
- `automatic`: reflow all agent **and** browser cards on open/close/restore.
- Command **Arrange windows now** always available (`arrange_now`), all modes.

Port `WindowLayout.frames(count:canvas:gap:)` exactly (1 centered, 2 pair, 3 primary+stack, 4 quad, else sqrt grid). Canvas is the WebView world rect. `MIN_CARD_SIZE` is already `{ width: 380, height: 260 }` in `packages/ui`.

**Focus rail** (`FocusLayout`):

- Temporary spotlight. Primary card large left (live xterm, later browser). Right rail: scrollable **name + status only**, no terminal snapshots. Browser rows beneath with a section separator. Click swaps primary. Swapping the primary may unmount the previous `XtermView`; that must **not** close the PTY (PR 6 attach-only contract).
- `Esc` from search does **not** enter focus. `focus_exit` / search action “Show all agents” restores previous world frames.
- Rail width: `min(320, max(236, usable.width * 0.22))`, capped so it cannot become a second terminal wall.

**Tests:** port SelfTest cases — project scope hide/show; focus primary wider than rail; arrange count 1..=8 deterministic. Hide/focus-swap of a card must leave the host PTY session alive (`pty_write` still succeeds for that `agent_id`).

### 11. PR 9c — Local HTML preview + system-browser research cards

Port `BrowserNavigation.swift` into `crates/paintade-core/src/browser.rs` (pure) and host `preview.rs`.

**`resolve(input)`:**

1. Trim. Empty → None.
2. If parsed URL has a scheme: keep only `http`/`https` with non-empty host; else reject (no `file:`, `javascript:`, `paintade:`).
3. If whitespace in the text → `https://www.google.com/search?q=...`.
4. Else `https://{text}` if it is a web URL.

**`resolve_local_preview(relative, workspace)`:**

- Reject empty, absolute (`/` or `~` or Windows drive), `..` segments.
- Do not follow a leaf symlink out of workspace; real path must stay under the real workspace root.
- File must exist, not be a directory, extension `html`/`htm` (case-insensitive).

**`preview` bridge args:** exactly one of `url` (http/https) or `path` (relative html). Title ≤ 160. Agent uses its workspace; user uses current project workspace. Error: `"Preview requires exactly one http/https URL or a relative HTML path."`

**Display (Key Decision 16):**

```mermaid
flowchart LR
  Preview[paintade_preview / preview_open]
  Preview -->|relative html/htm| HostHTTP[Rust loopback file server]
  HostHTTP --> Iframe[sandboxed iframe in card]
  Preview -->|http/https remote| Card[Research card chrome]
  Card --> Open[tauri-plugin-opener system browser]
  Typed[typed address resolve] --> Card
```

- **Local HTML:** session-only (not a `browser_cards` row). Host serves bytes on `127.0.0.1` with a random port and a per-preview capability token in the path. Iframe `sandbox="allow-scripts allow-same-origin"` is **not** enough by itself — navigation from that document must stay loopback (`is_local_web_url`: `localhost`, `127.0.0.1`, `::1`, `0.0.0.0`). Top-level local navigation stays HTML/HTM. No DOM extraction.
- **External http(s):** persist `browser_cards` (id, url, title, source_name, geometry). Card shows title/URL/source. Button **Open in browser** uses `tauri_plugin_opener` (already a dependency, `opener:default` in `capabilities/default.json`). `paintade_preview` of a remote URL also opens the system browser and keeps the card.
- **No** third-party iframe. **No** extra OS window.

From a local preview, only loopback http(s). CSP: add `frame-src http://127.0.0.1:*` (or the exact allocated origin), never `*`.

**Tests:** Google query for whitespace; reject `file:`; relative `../` fails; loopback allowed; remote URL persisted and opener invoked in a fake.

### 12. PR 5b — Windows ConPTY

Unix PTY stays as-is. This PR is the Windows backend of `crates/paintade-pty`.

**Spawn matrix (accepted, implement exactly):**

| Card | Windows spawn |
| --- | --- |
| Provider | Resolve binary (`OnboardingProviderProbe` + `PATHEXT`). Spawn it as **ConPTY root**. No `cmd.exe` wrapper, no POSIX `exec`. |
| Plain terminal | `powershell.exe`, fallback `cmd.exe` |
| Unexpected exit | ConPTY root **is** the provider → `AGENT · ERROR` |

**Job Object:** at spawn, assign the root to a Win32 Job with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` so descendants cannot leak if Toolhelp snapshots race.

**Identity:** `OpenProcess` + `GetProcessTimes` creation `FILETIME` → unsigned decimal 64-bit (100-ns since 1601-01-01 UTC). Equality only; do not round-trip RFC3339. `session.json.start` must equal `PAINTADE_SESSION_START`.

**Tree kill:** if identity missing, refuse unless Toolhelp `th32ParentProcessID == PaintADE pid`. Else `GenerateConsoleCtrlEvent` to the console group if we created it; after 0.35s `TerminateJobObject` / `TerminateProcess` on still-identical pids. Re-check FILETIME before each terminate.

**Fix Unix-only gaps that would break Windows cards:**

- `workspace.rs` `is_readable_writable` currently returns `false` on non-Unix — implement a Windows writable-directory check (create/delete a probe file or `GetFileAttributes` + ACL). Nil workspace cwd is `%USERPROFILE%`, not `HOME`.
- `default_path` / probe: `PATH` + `PATHEXT` (`.EXE;.CMD;.BAT;.COM`).
- Permissions: owner-only ACL as specified in the accepted doc (no Everyone / `BUILTIN\Users`). Tests assert “not a reparse point”, not `0700`.

**`pty_platform`:** `supported: true` on Windows after this PR; `os: "windows"`.

**CI:** fake process that prints Codex/Grok chrome fixtures (`ProviderReadinessTests`). **Live ConPTY matrix is manual and required** before claiming Windows PTY parity (Codex, Claude, `agy`, Grok, Qwen, OpenCode, powershell). Do not hold Mac/Linux ship for that matrix.

**High risk:** full-screen TUI fidelity. Mitigation is the live matrix, not a spawn-model change.

### 13. PR 10 — ACP v1 adapter (`acpEnabled`)

`crates/paintade-acp` is a stub (`name()` / `version()` only). Implement a JSON-RPC 2.0 **client** over the agent subprocess stdio.

**Pin `protocolVersion` to integer `1`** in `initialize` params. Do not follow unversioned “ACP v2” pages.

**When used:** `config.acpEnabled == true` **and** the provider is configured/known to speak ACP (explicit setting or a non-blocking handshake). Default transport remains PTY for the six CLIs. Handshake failure must not block PTY launch.

**`session/new` must include** bundled `paintade-mcp` in `mcpServers` with that card’s agent token env (`PAINTADE_TOKEN` / `PAINTADE_AGENT_TOKEN` / id / name / bridge dir). ACP agents still `paintade_spawn` / `paintade_send` / `paintade_inbox`. Peer remains the bus.

**Do not advertise** `fs/*` or `terminal/*`.

**Delivery mapping**

| PaintADE event | ACP |
| --- | --- |
| User/Voice body | `session/prompt` `{ prompt: [{ type: "text", text }] }`. `delivered` = request sent without immediate JSON-RPC error. Do **not** invent `complete` from `end_turn`. |
| Agent-to-agent | Insert `PeerMessage`; `session/prompt` with `INBOX_WAKEUP`. Target still pulls `paintade_inbox`. Do not auto-inject bodies. |
| Cancel | `session/cancel` |

**`session/request_permission` is not a boolean.** Client must return an `optionId`.

```mermaid
flowchart TD
  Req[session/request_permission] --> Slot{20s slot free?}
  Slot -->|no| Refuse[Cancel/error the NEW request. Do not replace pending]
  Slot -->|yes| Arm[arm Bridge - same slot as dock/CLI]
  Arm --> UI[confirm://ask shows tool title + quoted target]
  UI --> Yes[Dock Yes]
  UI --> No[Dock No]
  UI --> Exp[20s expiry]
  Yes --> Allow["optionId = allow_once if present else first id containing allow (ci) else first non-reject option. If none: fail RPC, do not invent"]
  No --> Reject["JSON-RPC Cancelled if the result shape allows it else reject_once / first reject-like optionId"]
  Exp --> Reject
```

`PermissionOptionKind` hints (`allow_once`, `allow_always`, `reject_once`, `reject_always`) help matching; ids are authoritative. Agent-supplied `approved: true` is **not** a user Yes.

**UI:** glass card stays. Show an ACP transcript pane from `session/update` chunks **inside** the card. Do not replace the canvas with an IDE. If the same binary also has a TUI, PTY remains preferred.

**No schema change.** ACP session ids are RAM on `AgentRuntime`. Do not put them in `peer_messages`.

**Tests:** fake ACP agent process. Prompt accept → `delivered`. Permission Yes maps `allow_once`. Second permission while armed is refused. `fs` capabilities are absent from `initialize` client caps.

### 14. PR 11 — Session-only CodeMirror (`editorCardsEnabled`)

Flag default **false**. When true, search action **Editor** / **Sticky note** opens a card.

**Stack:** CodeMirror 6 (`@codemirror/view`, `state`, `commands`, language packs as needed) inside `GlassCard`. Host-mediated file open: workspace-relative path, same “no `..` / stays under workspace” rules as local preview. Bytes via invoke `editor_read` / `editor_write` (write is a workspace file mutation; **not** a peer task; still refuse symlink escape). Sticky text continues to use reserved memory key `paintade.sticky` / scope `workspace` — that **is** durable. The **card geometry** is not.

**Forbidden:** inserting a row into `windows` with `provider = "editor"`. Inserting into `browser_cards`. Schema v13.

**Required UI copy** (visible on the card, English):

> Session only — this editor card will not come back after you restart PaintADE. Sticky text is saved; the window is not.

On restore, editor cards are gone. Sticky content is still in `peer_memory` and can be reopened as a new session card.

Never inject CodeMirror into a provider TUI. xterm remains the agent surface.

**Tests:** with flag false, `editor_open` returns `unavailable`. With flag true, restart (new host) has zero editor cards; `paintade.sticky` still loads.

---

## API / Interface Changes

### Unchanged (wire)

Bridge v1, MCP tool names, CLI argv, wake string, callsign pool, schema v12, `PAINTADE_*` env names, exit codes 0/1/2/124, timeout env integer 1–120 else 30.

### New (in-process)

- Invoke table in §3. PR 6 **drops** public `pty_spawn` / `pty_close`; adds `agent_spawn` (idle) and `agent_close`.
- `CardTransport` runtime enum.
- Confirmation owner `.bridge` for dock+CLI.
- `config.json` flags: `acpEnabled`, `editorCardsEnabled` (plus existing `voiceInterfaceEnabled=false`, `canvasNavigationEnabled=false`).
- Loopback preview origin for CSP.
- `meta.onboarding.state`, `meta.current_project` (the latter already used by Swift; core must grow get/set).

### Bridge dispatch migration

PR 6: `peer_send` user; host `agent_spawn` idle / `agent_close` (no bridge spawn yet). PR 7: `peer_spawn`, agent `peer_send` / `peer_inbox` / `peer_complete`, `memory_write`, `focus`; `agent_spawn` grows optional `task`. PR 9c: `preview`, `browser`. Board stays `unavailable`.

### `packages/protocol` additions

Export TS types matching host JSON: `CommandFeedbackState`, `ConfirmationAsk`, `WorkspaceSnapshot`, `AgentRecord`, `Capability`, `OnboardingState`, `BrowserCard`, `EditorCard` (session-only). Do not invent camelCase that disagrees with bridge payloads (`inboxReadAt` on the wire, `inbox_read_at` in Rust/SQL).

---

## Data Model Changes

**None for v12.** Remaining PRs read/write existing tables.

Add **store methods**, not columns:

- `get_meta(key) -> Option<String>`
- `set_meta(key, value)` / `delete_meta(key)` in `BEGIN IMMEDIATE`
- Used for `current_project` and `onboarding.state`

Forbidden: WAL, `transport` column, ACP session table, editor table, `CREATE TABLE IF NOT EXISTS` when `user_version >= 12`, persisting feedback / PTY scrollback / local HTML / editor geometry.

---

## Alternatives Considered

### 1. Keep WebView `pty_spawn` / `pty_close` and only add `peer_send_user` on top

**Pros:** smaller PR 6. **Cons:** the renderer still invents ids; tokens stay `None`; StrictMode unmount tree-kills restored sessions; project hide cannot keep PTYs; CLI agents cannot address cards; confirmation cannot be shared. **Verdict:** rejected. Host owns spawn **and** teardown from PR 6. `XtermView` is attach-only.

### 2. Block the CLI for 20s until the user answers

**Pros:** simpler CLI UX. **Cons:** Swift returns immediately with “confirmation requested”; MCP/CLI timeouts are 30s and must not sit on a human. **Verdict:** rejected. Match Swift: return now, create the row only after Yes.

### 3. Persist editor cards by stuffing `windows.provider = "editor"`

**Pros:** instant restore. **Cons:** pollutes v12; old Swift reference would try to launch a provider named `editor`; accepted architecture forbids it. **Verdict:** rejected. Session-only + v13 RFC later.

### 4. iframe arbitrary https research cards

**Pros:** in-canvas browsing. **Cons:** X-Frame-Options, cookie jar in the PaintADE WebView, XSS against the dock. **Verdict:** rejected. System browser + local loopback preview.

(The accepted document already rejected Electron, ACP-as-bus, per-card OS windows, and dual-writer SQLite. Those stay rejected.)

---

## Security & Privacy Considerations

Trust boundary remains the user login session.

| Threat | Sev | Mitigation |
| --- | --- | --- |
| Renderer XSS reads tokens | High | Tokens never in WebView; allowlist; CSP |
| WebView calls `pty_spawn` / `pty_close` / mints USER token | High | Unregister both; no invoke to mint/read `session.json`; `XtermView` attach-only |
| Persist-before-confirm crash delivers queued body | High | Dangerous user first-task and gated send insert **only after Yes** |
| Second gated action replaces the first | High | `arm` fails if occupied; CLI/dock share `.bridge` |
| Inbox cursor moved from the UI | High | No Tauri command for consuming pull; only agent-token bridge |
| Local preview as file reader | Med | Relative HTML/HTM, workspace-bound, loopback-only nav |
| ACP fs advertised | Med | Do not advertise |
| Two writers Swift+Tauri | High | Distinct `PaintADE-Desktop` root |
| Logs leak bodies | Med | content-free logs; peer bodies durable in SQLite on purpose |
| Windows reparse / Everyone ACL | High | refuse reparse; owner ACE only; no `session.json` on enforcement failure |

Secrets stay in `config.json` (owner-only) or the Grok CLI’s own store. Never in peer bodies, audit, or events.

---

## Observability

Port content-free `PaintADELog.event` into host logs (`action`, `source`, `target`, `outcome`, `detail` tokens: `launch-failed`, `layout-save-failed`, `confirm-busy`, `spawn-partial`).

Local counters (no telemetry backend): bridge unauthorized/oversize, PTY ready vs timeout vs missing CLI, CAS miss, spawn rollback/partial, confirmation arm-reject/expire.

Latency targets unchanged from the accepted doc (send → PTY write start < 50 ms after confirmation; inbox CAS < 20 ms; bridge RTT < 100 ms typical).

UI: persistence failure visible once; provider exit stays on the card as `AGENT · ERROR`.

---

## Rollout Plan

**Flags (config.json, default-safe):**

```json
{
  "canvasNavigationEnabled": false,
  "voiceInterfaceEnabled": false,
  "acpEnabled": false,
  "editorCardsEnabled": false,
  "confirmMode": "dangerous",
  "agentPermissionMode": "normal",
  "ttsEngine": "off",
  "autoArrangeMode": "manual",
  "feedbackStripEnabled": true
}
```

**First usable slice = PRs 1–8 + 9b** (1–5 already landed). That slice is
the shipping product on macOS/Linux/Windows. The working tree also includes
the portable PTY/ConPTY path from PR 5b; live provider coverage on Windows
still belongs in release validation.

**Order:** 6 → 7 → 8 → 9b → 9a / 9c / 5b (9a and 9c after the slice; 9a may start in parallel with 9b after 8). 10 after 7+5. 11 after 9b.

**Rollback:** previous Tauri bundle; schema stays v12 on the Tauri root. Swift reference still opens its own DB.

**CI:** `macos.yml` unchanged. `desktop.yml` stays optional/`continue-on-error` until boring-green. Add host/core tests to `cargo test --workspace`. Do not require live provider OAuth.

**Slice-acceptance checks:**

- v12 open on `PaintADE-Desktop` / `paintade-desktop`
- Bridge lock + CLI + MCP against the **running** Tauri process
- User send `delivered` = PTY write; agent send `delivered` = inbox pull
- Dock↔CLI confirmation conflict
- Spawn rollback/partial + idle-then-confirm (no queued row before Yes)
- Wake string byte-for-byte
- Onboarding 7-step text-only, nav-only persist
- Project pages hide terminals, keep PTYs
- No Voice required

---

## Open Questions

None that block remaining PRs. Shipping binary, shared-db, ACP-as-bus, CodeMirror persistence, and Linux folder name are **closed**.

Follow-ups (not this program): Voice RFC; native MCP lease writers; Board UI; schema v13 for editor geometry / ACP resume; in-canvas live webview.

---

## References

- [`docs/cross-platform-tauri-port.md`](./cross-platform-tauri-port.md) — accepted architecture
- [`PaintADE-mac/docs/current-state.md`](../../PaintADE-mac/docs/current-state.md) — Swift product/protocol truth until the slice ships
- [`PaintADE-mac/docs/first-session.md`](../../PaintADE-mac/docs/first-session.md) — 7-step onboarding happy path
- [`PaintADE-mac/docs/testing.md`](../../PaintADE-mac/docs/testing.md)
- Landed crates: `crates/paintade-core/src/{lib,store,peer,safety,paths,naming,project}.rs`, `crates/paintade-bridge/src/{dispatch,server,identity,codec}.rs`, `crates/paintade-pty/src/{session,command,env,readiness,process,workspace}.rs`, `crates/paintade-cli/src/lib.rs`, `crates/paintade-mcp/src/lib.rs`
- Landed UI: `apps/desktop/src/{App.tsx,pty.ts,XtermView.tsx,dummyAgents.ts}`, `apps/desktop/src-tauri/src/{lib.rs,pty_host.rs}`, `packages/ui/src/{CommandDock,FeedbackStrip,GlassCard,theme}.tsx`
- Swift contracts: `InputDispatch.swift`, `CommandBarController.swift`, `CommandCenterPopup.swift`, `WindowManager.swift` (`spawnAgent`, `rollbackSpawn`, `sendPeerMessage`, `ProjectWindowScope`, `FocusLayout`, `WindowLayout`), `AppDelegate.swift` (`handlePeerRequest`), `Onboarding.swift`, `SettingsPanel.swift`, `ProviderDelivery.swift`, `BrowserNavigation.swift`, `ConfirmationCoordinator.swift`, `VoiceCoordinator.dispatchBridgedPeerSend`, `AgentCardStatus.swift`, `Theme.swift` (`launchConfiguration`, `AgentPermissionMode`)
- ACP v1: https://agentclientprotocol.com/protocol/v1/overview

---

## Risks

| Risk | Sev | Mitigation |
| --- | --- | --- |
| Host rewrite in PR 6 is large (store+bridge+spawn idle+send) | Med | Keep spawn-with-task and agent inbox in PR 7; PR 6 idle spawn + user send only |
| ConPTY TUI fidelity | High | Separate PR; live matrix; Mac/Linux ship without it |
| Confirmation owner remap (`.fusion` → `.bridge`) surprises Swift readers | Low | Documented; Swift is reference, not the ship vehicle |
| OpenCode/Gemini native probe false positives | Med | omitted probe ≠ native; no lease writes |
| WebView still calling `pty_spawn` / `pty_close` after PR 6 | Med | unregister both; `XtermView` must not invoke them on unmount |
| Hidden/unmounted `XtermView` tree-kills a live card | High | attach-only view; teardown is only `agent_close` |
| CodeMirror users expecting restore | Low | mandatory session-only copy; flag off by default |
| ACP treated as the bus | High | flag + no schema + inbox still required |

---

## PR Plan

PRs 1–5 are **already landed (working tree)** and are not work to do:

- PR 1 — pnpm/turborepo/Cargo/Tauri scaffold
- PR 2 — `paintade-core` schema v12, peer CAS, SafetyGate, paths, naming, projects, retention
- PR 3 — file-RPC, lock, identity; read-only verbs; mutating verbs `unavailable`
- PR 4 — canvas chrome, GlassCard, CommandDock, FeedbackStrip, dummy agents
- PR 5 — portable Unix PTY / Windows ConPTY + xterm

---

### PR 6 — Command dock + user peer send + confirmation

- **PR title:** `feat(desktop): dock send path, SafetyGate, 20s confirmation slot`
- **Files/components affected:**
  - `apps/desktop/src-tauri/src/{lib.rs,host.rs,commands.rs,send.rs,spawn.rs,pending.rs,pty_host.rs}`
  - `apps/desktop/src/{App.tsx,XtermView.tsx,pty.ts,search.ts,Feedback.tsx,ConfirmRow.tsx}` — stop mounting `DUMMY_AGENTS`; `XtermView` attach-only (no `pty_spawn` / `pty_close`)
  - `packages/ui` — search panel growing up from `CommandDock`; Yes/No on `FeedbackStrip`
  - `packages/protocol` — feedback/confirm/snapshot types
  - `crates/paintade-bridge/src/dispatch.rs` — user `peer_send` becomes real
  - `crates/paintade-core/src/store.rs` — `get_meta`/`set_meta` (needed for layout restore / later PRs)
  - `crates/paintade-core/src/config.rs` — `AppConfig` load/save
  - Tests: `crates/paintade-core`, bridge dispatch, host confirmation conflict, unmount does not kill PTY
- **Dependencies:** PR 3, PR 5 (landed)
- **Description:** Host owns `SessionStore`, `ConfirmationCoordinator` (owner `.bridge`), `BridgeServer`, idle `agent_spawn` (user, depth 0, no first task), and `agent_close` (revoke token, tree-kill, `save_layout` without the card). `XtermView` only listens/`pty_write`/`pty_resize`. Unregister public `pty_spawn` / `pty_close`. Two doors, one `send_peer_message`. User-body write uses existing `ProviderInputPermit` plus one queued line per card. Typed/⌘Return send creates a `PeerMessage` and writes the body to the PTY only when ungated; dangerous text arms the 20s slot and inserts **nothing** until Yes. Search grows up; Return / Tab / ⌘-or-Ctrl-Return / Esc as specified. User-token CLI `peer_send` shares the slot (`conflict` if busy). `pty_write` remains ungated. Tokens never enter the WebView. Dummy cards go away.

---

### PR 7 — Peer spawn, agent-to-agent, inbox CAS, capability

- **PR title:** `feat(peer): spawn/rollback, wake string, consuming inbox pull`
- **Files/components affected:**
  - `apps/desktop/src-tauri/src/spawn.rs`, `capability.rs`, `host.rs`
  - `crates/paintade-bridge/src/dispatch.rs` — `peer_spawn`, agent `peer_send`/`peer_inbox`/`peer_complete`, `memory_write`, `focus`
  - `crates/paintade-core` — `capability()` pure function
  - `packages/ui` `GlassCard` — `PEER CHANNEL · ERROR` vs `AGENT · ERROR`; capability badge
  - MCP live against the Tauri process (`crates/paintade-mcp` unchanged tools)
  - Tests: wake string byte-for-byte, ceilings 12/3, rollback vs partial, idle-then-confirm leaves no queued row, CAS pull, OpenCode omitted probe is not native
- **Dependencies:** PR 6
- **Description:** Extends PR 6 `agent_spawn` — does not add a second spawn door. Bridge `peer_spawn` requires only provider; callsigns; optional name/task/thread. Dangerous **user** first task: idle card → same 20s slot → persist+write only after Yes. Agent-to-agent: persist+wake, ungated (`PeerWakeForcePolicy` + existing permit). Ceilings 12 / depth 3. Rollback vs partial. Consuming `paintade_inbox`; user CLI dump stays non-consuming. Capability matrix matching `ProviderDelivery.capability` (no lease writers). Permission flags for new windows only. App-safety confirm wraps the PR 6 `agent_close` path.

---

### PR 8 — English 7-step onboarding (text-only)

- **PR title:** `feat(desktop): versioned text-only onboarding`
- **Files/components affected:**
  - `apps/desktop/src/Onboarding.tsx` overlay
  - `crates/paintade-core/src/onboarding.rs` — state v2 + startup policy
  - `SessionStore` meta `onboarding.state`
  - PATH probe (Unix now; Windows PATHEXT used again in 5b)
  - Tests from `OnboardingTests.swift`
- **Dependencies:** PR 7
- **Description:** Empty unseen workspace → 7 English steps (Orientation, Provider, Workspace, Permissions, Optional voice, First task, Ready). Voice step is Text only; Enable Voice disabled. Example task is a real `PeerMessage` (`Inspect the current PaintADE workspace and name three important files.`). Persist nav-only. Interrupted run does not auto-repeat. Restored workspace skips. “Open onboarding again…” is explicit.

---

### PR 9a — Settings Overview and SETUP/WORKSPACE/APP groups

- **PR title:** `feat(desktop): Settings Overview and SETUP/WORKSPACE/APP groups`
- **Files/components affected:** `apps/desktop/src/Settings.tsx`, `settings_get`/`settings_set`, `packages/ui` overlay chrome
- **Dependencies:** PR 8
- **Description:** Overview + Connections + Voice (deferred copy) + Agent rights + Workspace + Shortcuts + App safety + Activity. App safety vs Agent rights stay separate. `⌘,` / `Ctrl+,` re-opens on Overview. Not required for the first usable slice. No Voice controls enabled.

---

### PR 9b — Projects + auto-arrange + focus rail (first usable slice)

- **PR title:** `feat(desktop): project pages, auto-arrange, focus rail`
- **Files/components affected:**
  - `crates/paintade-core/src/layout.rs` — `WindowLayout`, `FocusLayout`, `ProjectWindowScope`, `AutoArrangeMode`
  - host `project_create` / `project_select` / `arrange_now` / `focus_enter` / `focus_exit`
  - `apps/desktop/src/{FocusRail.tsx,App.tsx}`
  - `meta.current_project`
- **Dependencies:** PR 8
- **Description:** Projects under `PaintADE-Projekte`. Switch hides terminals and keeps PTYs. Auto-arrange modes `manual` / `newCards` / `automatic`; Arrange now always works. Focus rail without terminal snapshots; Esc from search does not enter focus. **Part of the first usable slice.**

---

### PR 9c — Local HTML preview and system-browser research cards

- **PR title:** `feat(desktop): local HTML preview and system-browser research cards`
- **Files/components affected:**
  - `crates/paintade-core/src/browser.rs`
  - `apps/desktop/src-tauri/src/preview.rs` (loopback server)
  - `crates/paintade-bridge` `preview` / `browser`
  - `apps/desktop/src/BrowserCard.tsx`
  - CSP `frame-src` loopback only
  - `tauri-plugin-opener` (already present)
- **Dependencies:** PR 9b
- **Description:** `BrowserNavigation.resolve` (whitespace → Google). Local `.html`/`.htm` via host-mediated sandboxed iframe (loopback-only). External `http(s)` persist as `browser_cards` and open in the system browser. No third-party iframe. No extra OS window. Local previews are session-only.

---

### PR 5b — Windows ConPTY (provider as root, Job Object)

- **PR title:** `feat(pty): Windows ConPTY spawns provider as root`
- **Files/components affected:**
  - `crates/paintade-pty` Windows backend (`session.rs`, `process.rs`, `workspace.rs`, `env.rs`)
  - Job Object + FILETIME identity + PATHEXT probe
  - `apps/desktop/src-tauri/src/pty_host.rs` — `pty_platform.supported = true` on Windows
  - Tests: `windows_stub.rs` replaced with spawn/kill tests using a fake binary
- **Dependencies:** PR 5 (landed); can parallel remaining UI PRs
- **Description:** Implemented in `paintade-pty`: the resolved provider binary is
  the ConPTY root (no `cmd` wrapper, no `exec`), plain terminals use
  `COMSPEC`, and a Job Object uses `KILL_ON_JOB_CLOSE`. Windows cwd and
  writability use `USERPROFILE`. A live provider matrix is still release
  validation before claiming provider-level Windows parity.

---

### PR 10 — ACP v1 adapter (optional, `acpEnabled`)

- **PR title:** `feat(acp): optional ACP client adapter beside PTY cards`
- **Files/components affected:**
  - `crates/paintade-acp/**` (real client: initialize, session/new, session/prompt, session/cancel, request_permission)
  - `apps/desktop/src-tauri/src/acp_host.rs`
  - card transcript pane in `apps/desktop/src/AcpTranscript.tsx`
  - fake ACP agent in tests
- **Dependencies:** PR 7, PR 5
- **Description:** Behind `acpEnabled` (default false). Pin `protocolVersion = 1`. `session/new` includes `paintade-mcp`. User send → `session/prompt`; agent-to-agent still `PeerMessage` + wake + inbox pull. `session/request_permission` maps dock Yes → `allow_once` (else first allow-like `optionId`); No/expiry → `Cancelled` / reject option. Second permission while the slot is armed is refused. Do not advertise fs/terminal. No schema change.

---

### PR 11 — Session-only CodeMirror workspace/notes card

- **PR title:** `feat(desktop): session-only CodeMirror workspace/notes card`
- **Files/components affected:**
  - `apps/desktop` editor card, CodeMirror 6 deps
  - host `editor_open` / `editor_read` / `editor_write` / `editor_close` (RAM map)
  - sticky via `paintade.sticky` (already reserved)
- **Dependencies:** PR 9b
- **Description:** Behind `editorCardsEnabled` (default false). Does not replace xterm. **Session-only**; card copy states it will not survive restart. Do not write `windows.provider`. Sticky text remains durable memory; geometry does not. Persistence requires a v13 RFC (out of this program).

### PR 12 — Grok voice (OAuth, TTS, Realtime) — shipped

- **Status:** implemented in `apps/desktop/src-tauri/src/voice/`.
- **OAuth (`oauth.rs`):** `GrokOAuthStore` port — reads the Grok CLI's `~/.grok/auth.json`, refreshes the bearer via OIDC discovery + token endpoint, rewrites the file through `atomic_write_restricted` (0600). No token is copied into `config.json` or exposed to the webview.
- **TTS (`tts.rs`):** `POST https://api.x.ai/v1/tts` → MP3 → `voice:tts` event; the webview plays the blob. Generation counter invalidates in-flight speech on barge-in (`voice:tts-stop`). Host triggers: confirmation armed ("… needs your attention") and agent closed ("… closed"), gated by `ttsEngine=grok` and suspended while Realtime runs.
- **Audio (`audio.rs`):** `cpal` mic → mono downmix → linear resample to 24 kHz s16le; speaker queue resamples wire PCM to the device rate. `buffered_ms` backs the delayed `response.create`.
- **Realtime (`realtime.rs`):** `client_secrets` (300 s) → `wss://api.x.ai/v1/realtime?model=…` with the ephemeral token in the Authorization header; `session.update` carries `grok-transcribe`, server VAD, 24 kHz PCM in/out and the 18 `paintade_*` tools with the Swift instructions minus the image-tray sentences (unsupported here). Audio devices open only after `session.updated` confirms the sent `session.update` was applied (`session.created` alone only proves the socket is live). `GrokToolBatchTracker` port batches tool outputs into one `response.create`; tool dispatch runs on a serial worker queue (Swift `toolQueue` parity) and the delayed continuation as tasks off the receive loop. The output gate drops mic frames while assistant audio is scheduled and re-opens after playback drain, on barge-in, or on cancel. Completed user utterances resolve a pending confirmation through the same shared slot (`confirm_answer`).
- **Tools (`tools.rs`):** dispatch into the same host methods as typed commands (`send_user`, `voice_spawn`, `close_agent`, `close_browser`, `focus_*`, `preview`, store-backed inbox/memory). Confirm tools may only cancel — `approved: true` is refused. `paintade_list_images` reports image artifacts as unsupported.
- **Manager (`manager.rs`):** one OAuth store, at most one session, standalone-TTS gate. The session's `active` flag is per-generation inside the slot, so a dying task's epilogue can never clear a newer session's liveness. TTS and session tasks spawn on the host runtime handle — never ambient `tokio::spawn` — so bridge-dispatch callers (current-thread `block_on`) cannot freeze or panic the speech path. Commands: `voice_status`, `voice_start`, `voice_stop`, `voice_speak`.
- **Frontend:** mic button in the dock (visible when `voiceInterfaceEnabled`), state label + speaking pulse, transcripts and errors in the existing feedback strip (`source=VOICE`), hidden `<audio>` playback for TTS clips. Settings → Voice controls all of it live.
- **Push-to-talk:** `tauri-plugin-global-shortcut` registers a configurable accelerator (`voicePttEnabled`/`voicePttKey`, default `F6`, Settings → Voice); while held the webview receives `voice:ptt` `true` and starts the same Realtime session the dock toggle would — release stops it. `voice_ptt_bind` keeps track of exactly the registered shortcut, re-binding unregisters it first, and an invalid or OS-taken accelerator returns an error string instead of breaking startup. PTT owns only sessions it started: releasing the key never kills a dock-started session.
- **Caveats:** no Buddy, no image tray, no image inputs, Grok-only transport. Onboarding offers Enable Voice only when OAuth is connected. `NSMicrophoneUsageDescription` set via `Info.plist`; CSP gained `media-src 'self' blob:`.

### Post-parity additions — attention surface and dock reach (shipped)

Beyond the parity spec, the dock and attention surface gained a small set of
additions that reuse existing plumbing only — no new trust boundaries.

- **OS notifications for attention events** (`tauri-plugin-notification`,
  `notification:default` + `core:window:allow-is-focused` for the focus
  check): fires only while the window is unfocused — a
  pending safety confirmation, a user/voice task reaching a terminal state
  (`peer://message` with `user_origin`), or an unexpected provider exit.
  With TTS `off` this is the only out-of-band attention signal; the OS
  permission prompt is the gate. The window title gains a `•` marker while
  a confirmation is pending or any card reads `AGENT · ERROR`.
- **Spoken task outcomes** (`host.rs::task_terminal_phrase`): a peer row
  reaching `complete`/`failed` with `sender_agent_id = NULL` announces
  «X completed the task» / «X could not complete the task» through the
  existing `voice_notify` path — the walk-away case standalone TTS exists
  for. Agent-internal peer chatter stays silent. The announce is
  exactly-once: `emit_peer_message` carries the row's prior status and
  marks `terminal_transition` only when the status genuinely changed to
  terminal. `complete_peer_message` reports `applied` — whether the
  caller's guarded write ran — so an idempotent same-status retry **and**
  a concurrent `peer_complete` that converges through the CAS-miss path
  both re-emit the row silently instead of double-announcing, and the
  store treats the retry as a no-op instead of clobbering `error`.
- **Spawn with a first task from the dock:** `codex: fix the tests` or
  `open grok named Rex: review the diff` parses as `open` with `task` and
  flows through the existing `SpawnArgs.task` → `spawn_card` path — a
  dangerous first task arms the same 20s confirmation slot like any user
  send. Previously `provider: task` dead-ended in "No open agent named …".
  A terminal head (`shell:`, `terminal:`, …) carries the task too, but a
  plain terminal has no peer inbox — the host refuses `terminal` + task
  upfront instead of spawning and rolling back, and the dock types the
  text into the shell as literal input (no ⏎) so the user reviews and
  runs it. `open <open agent>: task` and `focus <agent>: task` delegate
  the task as a send — an already-open card is never silently re-spawned
  and the task text is never dropped. A bare `Codex: task` with an open
  card literally named "Codex" delegates too — `Name: body` addresses the
  open card like any other name; spawning that provider uses
  `open codex: task` or a bare `codex`. A word that heads a command
  elsewhere stays task content inside the colon body — `codex: remember
  the tests` delegates the text instead of storing a note. Every parser
  reads its triggers from the spec before the colon only, so
  `Keno: close the ticket` sends the task rather than closing Keno,
  `Keno: check the browser console` does not open a research card, and
  `Keno: arrange the fixtures` / `Keno: show all the logs` never fire
  the canvas commands. `close <agent>: task` delegates like
  `focus <agent>: task` does — the safer read wins and the task text is
  never dropped.
- **Reveal workspace:** `reveal <agent>` / `open <agent> folder` /
  `zeig <agent> ordner` opens the card's workspace in the system file
  manager. The `reveal_workspace` command resolves the path from the
  host's own card record and calls the opener plugin Rust-side, so the
  webview needs no `open_path` permission for an arbitrary location.
  The resolved workspace path also shows on the card header tooltip.
- **`edit <file>` dock intent:** opens a workspace file in an editor card
  (`editor_open` resolves and validates the path host-side); a bare
  trigger or pure filler opens an untitled card.
- **`remember: …` / `remember key = value`:** writes a user-authored
  shared-memory entry through the same `voice_memory_write` path voice
  uses — agents read it via `paintade_memory_read`. German alias `merke`.
- **Confirmation countdown:** the safety card counts down the TTL the
  host armed (`ConfirmationQuestion.ttl_secs`, today
  `ConfirmationCoordinator::DEFAULT_TTL_SECS`) as a shrinking bar plus
  "expires in Ns" — the slot no longer expires without explanation, and
  the displayed lifetime cannot drift from the real one.
