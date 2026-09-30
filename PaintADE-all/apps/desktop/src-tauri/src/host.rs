//! Host-owned desktop runtime.
//!
//! The WebView is deliberately a view of this state.  It never creates agent
//! identities, opens provider processes, or owns their lifetime.

use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use base64::Engine as _;
use paintade_bridge::{
    atomic_write_restricted, audit_shape, dispatch, ensure_restricted_directory,
    fitting_prefix_len, AgentSnapshot as BridgeAgentSnapshot, AuditEvent, AuditRecorder,
    BridgeAgentRegistry, BridgeServer, CallerAuthority, DispatchContext, ErrorCode,
    ProcessLiveness, Request, Response, StartError, SystemLiveness, MAXIMUM_RESPONSE_PAYLOAD_BYTES,
};
use paintade_core::{
    adopt_project_folder, allocate_callsign, capability, clean, create_project_folder,
    permission_flags, remove_newly_created_project_folder, requires_confirmation_for_user_mutation,
    unique_display_name, AppConfig, ConfirmationCoordinator, ConfirmationOwner, MessageOrigin,
    MessageTarget, OnboardingState, PathResolver, PeerError, PeerMemoryEntry, PeerMemoryScope,
    PeerMessage, PeerMessageQuery, PeerMessageStatus, PeerStoreOutcome, Project, SessionStore,
    StoreError, StoredBrowser, StoredWindow, MAX_AGENT_NAME_LENGTH,
};
use paintade_pty::{provider_command, SpawnRequest, StatusSnapshot};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tauri::webview::{NewWindowResponse, PageLoadEvent, WebviewBuilder};
use tauri::{AppHandle, Emitter, LogicalPosition, LogicalSize, Manager, State, Url, Webview};
use tauri_plugin_opener::OpenerExt;
use tokio::runtime::{Builder as RuntimeBuilder, Runtime};
use uuid::Uuid;

use crate::pty_host::{spawn_host_with_status, PtyRegistry};

const EVENT_SNAPSHOT: &str = "workspace://snapshot";
const EVENT_CONFIRMATION: &str = "confirm://ask";
const EVENT_PREVIEW: &str = "preview://opened";
const EVENT_PEER_MESSAGE: &str = "peer://message";
const EVENT_MENU: &str = "menu://action";
const EVENT_AGENT_ACTIVITY: &str = "agent://activity";
const EVENT_AGENT_DIFF: &str = "agent://diff";
const CONFIG_FILE: &str = "config.json";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorldFrame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Default for WorldFrame {
    fn default() -> Self {
        Self {
            x: 80.0,
            y: 70.0,
            width: 440.0,
            height: 280.0,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentCard {
    pub id: String,
    pub name: String,
    pub provider: String,
    pub capability: String,
    pub permission: String,
    pub lifecycle: String,
    pub detail: String,
    pub task_status: String,
    pub task_detail: String,
    pub workspace: Option<String>,
    pub frame: WorldFrame,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkspaceSnapshot {
    pub agents: Vec<AgentCard>,
    pub browsers: Vec<StoredBrowser>,
    pub editors: Vec<EditorCard>,
    pub projects: Vec<paintade_core::Project>,
    pub current_project: Option<String>,
    pub current_project_path: Option<String>,
    pub focused_agent: Option<String>,
    pub focused_browser: Option<String>,
    pub persistence_ok: bool,
    pub pty_supported: bool,
    /// Monotonic per host; the renderer drops a snapshot older than one it
    /// already applied.
    #[serde(default)]
    pub revision: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EditorCard {
    pub id: String,
    pub path: Option<String>,
    pub title: String,
    pub content: String,
    pub frame: WorldFrame,
}

/// `agent://activity` payload — emitted on transitions only, so a card
/// going quiet at a prompt surfaces exactly once.
#[derive(Debug, Clone, Serialize)]
pub struct AgentActivityEvent {
    pub agent_id: String,
    pub activity: paintade_pty::AgentActivity,
}

/// `agent://diff` payload — per-card git dirty state, emitted on change.
/// `files` includes untracked paths; `added`/`removed` are line counts vs
/// HEAD (0 on unborn HEAD or non-repo workspaces, which stay absent from
/// the sweep's map entirely).
#[derive(Debug, Clone, Serialize)]
pub struct AgentDiffEvent {
    pub agent_id: String,
    #[serde(flatten)]
    pub diff: paintade_core::DiffSummary,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConfirmationQuestion {
    pub handle: String,
    pub text: String,
    pub target: Option<String>,
    /// The armed slot's lifetime — the UI counts down the real TTL instead
    /// of mirroring `ConfirmationCoordinator::DEFAULT_TTL_SECS` by hand.
    pub ttl_secs: f64,
}

/// Slim wire view of a peer row for the `peer://message` event. The command
/// feedback model only needs identity, target and lifecycle state.
#[derive(Debug, Clone, Serialize)]
pub struct PeerMessagePayload {
    pub id: String,
    pub target_name: String,
    pub status: String,
    pub error: Option<String>,
    /// `sender_agent_id.is_none()` — the row came from a user/voice task,
    /// not agent-internal peer chatter. The webview needs the distinction
    /// to decide which transitions deserve an attention signal.
    pub user_origin: bool,
    /// `true` only on the emit that first lands the row on a terminal
    /// state — the webview's attention-notification trigger. An
    /// idempotent `peer_complete` retry re-emits with `false`, so a
    /// repeat can never double-announce.
    pub terminal_transition: bool,
}

impl From<&PeerMessage> for PeerMessagePayload {
    fn from(message: &PeerMessage) -> Self {
        Self {
            id: message.id.clone(),
            target_name: message.target_name.clone(),
            status: message.status.as_str().into(),
            error: message.error.clone(),
            user_origin: message.sender_agent_id.is_none(),
            terminal_transition: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CommandResult {
    pub status: String,
    pub message: String,
    pub message_id: Option<String>,
    pub confirmation: Option<ConfirmationQuestion>,
}

/// Where a spawned card binds on the project pages. `CurrentPage` reads the
/// currently selected project (or the projectless default page) — only new
/// user-facing spawns use it. `Exact` keeps the recorded scope verbatim so a
/// restored card or a delegated spawn cannot silently re-bind to whichever
/// page happens to be selected; `Exact(None)` is the default page.
enum WorkspaceBinding {
    CurrentPage,
    Exact(Option<String>),
}

#[derive(Debug, Clone, Deserialize)]
pub struct PreviewArgs {
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub path: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct PreviewResult {
    pub kind: String,
    pub id: String,
    pub url: String,
    pub title: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProviderProbeRow {
    pub id: String,
    pub label: String,
    pub command: String,
    pub installed: bool,
    pub path: Option<String>,
    pub capability: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct EditorOpenArgs {
    #[serde(default)]
    pub path: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
}

// `args` payloads arrive verbatim — Tauri renames only the command's own
// parameter names, so nested structs need `camelCase` to match the JS call
// site (`{ args: { editorId, ... } }`).
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EditorWriteArgs {
    pub editor_id: String,
    pub content: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EditorLoadArgs {
    pub editor_id: String,
    pub path: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct SpawnArgs {
    pub provider: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub task: Option<String>,
    /// Launch the agent in an isolated git worktree on branch
    /// `paintade/<callsign>` instead of the project workspace itself.
    #[serde(default)]
    pub worktree: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct SendArgs {
    pub target: String,
    pub text: String,
    #[serde(default)]
    pub conversation_id: Option<String>,
    #[serde(default)]
    pub reply_to: Option<String>,
}

#[derive(Debug, Clone)]
struct AgentRuntime {
    card: AgentCard,
    depth: u32,
    /// Identifies the spawn this row belongs to — a restart reuses the
    /// card id, so late events from the replaced session are matched
    /// against this counter and discarded instead of corrupting the new
    /// spawn's card or revoking its freshly minted bridge token.
    spawn_seq: u64,
    /// Key of the workspace MCP lease this card holds (Gemini `.agents` /
    /// Qwen `.qwen`). Released on provider exit and when the card closes.
    mcp_lease: Option<String>,
}

/// Per-process spawn counter — orders the live-map row against PTY
/// callbacks still arriving from a session replaced under a reused id.
static NEXT_SPAWN_SEQ: AtomicU64 = AtomicU64::new(1);

/// What the MCP wiring actually produced for one launch — lets capability
/// reporting downgrade honestly when session args or a lease failed.
struct McpOutcome<'a> {
    helper: Option<&'a Path>,
    session_args: Option<&'a [String]>,
    lease_acquired: bool,
}

#[derive(Debug, Clone)]
enum PendingAction {
    Send {
        message: Box<PeerMessage>,
    },
    Close {
        agent_id: String,
    },
    CloseBrowser {
        browser_id: String,
    },
    /// One armed slot for an `all:` fanout — yes/no answers every card.
    Broadcast {
        messages: Vec<PeerMessage>,
    },
    /// `restart <name>` gated like a close — it kills the live session.
    Restart {
        agent_id: String,
    },
}

/// The outcome of `restart_gate`: either a confirmation question was armed
/// (the `CommandResult` already carries it), or the restart may proceed
/// ungated with the resolved agent id.
enum RestartGate {
    Armed(CommandResult),
    Proceed(String),
}

/// `AgentPeerSpawnOutcome` parity: the card launched, but the optional first
/// peer task has its own lifecycle — callers must see whether the card is
/// still open (`Partial`) or was durably removed (`RolledBack`).
struct SpawnOutcome {
    /// The card as it was published — kept even after a rollback so the
    /// failure report can name the stable agent id.
    card: AgentCard,
    task: SpawnTaskState,
}

enum SpawnTaskState {
    /// No usable first task — the card idles like a task-less spawn.
    Idle,
    /// Ungated first task persisted and handed to the provider terminal.
    Sent(Box<PeerMessage>),
    /// A dangerous user task is parked in the shared confirmation slot and
    /// is only persisted after approval.
    AwaitingConfirmation,
    /// Persist/deliver of the first task failed and the card was durably
    /// removed (`rolledBack: true` on the wire).
    RolledBack(PeerError),
    /// Persist/deliver failed AND the removal itself could not be saved —
    /// the card stays open and its stable id is the retry handle
    /// (`retryAgentID` on the wire).
    Partial(PeerError),
    /// A gated task could not be armed: the card stays open and idle and the
    /// task text was never persisted (Swift `state:"idle"` failure shape).
    ConfirmationUnavailable(PeerError),
}

/// A spawn that never produced a live card — the request itself failed.
enum SpawnError {
    /// Peer-domain rejection (unknown provider, pending confirmation, spawn
    /// ceilings) — mapped onto the bridge error taxonomy by the caller.
    Peer(PeerError),
    /// PTY/provider launch failure after the card was already removed.
    Launch(String),
}

/// Which half of a layout write failed — keeps a caller-side rejection
/// ("card is not open") distinct from a store failure.
enum LayoutWriteError {
    Update(String),
    Store(StoreError),
}

/// Session-only editor card plus the workspace it was opened against. Saves
/// re-validate the relative path against this captured root so a later
/// project switch cannot redirect a write into another folder.
#[derive(Debug, Clone)]
struct EditorRuntime {
    card: EditorCard,
    workspace: Option<PathBuf>,
}

/// Drive a store future to completion from synchronous host code.
///
/// `Runtime::block_on` panics when the calling thread already drives any
/// Tokio runtime — the bridge dispatch, for example, blocks the sweep thread
/// on its own runtime and then reaches these helpers. In that case the future
/// is handed to the host runtime and awaited on a plain OS thread instead.
fn host_block_on<F>(runtime: &Runtime, fut: F) -> F::Output
where
    F: std::future::Future + Send,
    F::Output: Send,
{
    if tokio::runtime::Handle::try_current().is_ok() {
        let handle = runtime.handle().clone();
        std::thread::scope(|scope| {
            scope
                .spawn(|| handle.block_on(fut))
                .join()
                .expect("host store task panicked")
        })
    } else {
        runtime.block_on(fut)
    }
}

struct HostInner {
    root: PathBuf,
    store: Arc<SessionStore>,
    runtime: Runtime,
    config: Mutex<AppConfig>,
    confirmation: Mutex<ConfirmationCoordinator>,
    pending: Mutex<Option<(String, PendingAction)>>,
    agents: Mutex<HashMap<String, AgentRuntime>>,
    editors: Mutex<HashMap<String, EditorRuntime>>,
    local_previews: Mutex<Vec<StoredBrowser>>,
    /// Write-through copies of the persisted card lists so `snapshot()` —
    /// the UI's hot path, emitted on every mutation — never queues behind
    /// the serialized store. `write_layout` refreshes the browser cache on
    /// every committed write and project mutations refresh theirs; a
    /// wedged store degrades the snapshot to last-known instead of
    /// blocking the caller.
    projects_cache: Mutex<Vec<Project>>,
    browsers_cache: Mutex<Vec<StoredBrowser>>,
    /// Browser-card drags the WebView already shows but that have not been
    /// persisted yet — SQLite stays canonical for research cards, so a
    /// debounced drag overlays the newest frame until the save lands.
    pending_browser_frames: Mutex<HashMap<String, WorldFrame>>,
    /// Live child webviews rendering persisted research cards in-app
    /// (WKWebView-card parity). Keyed by card id; a view is hidden — never
    /// closed — when its card unmounts so page state survives focus-mode
    /// switches. Session-only local previews keep their sandboxed iframe
    /// and never enter this map.
    browser_views: Mutex<HashMap<String, Webview>>,
    pty: Arc<PtyRegistry>,
    bridge_registry: Arc<Mutex<BridgeAgentRegistry>>,
    bridge: Mutex<Option<BridgeServer>>,
    app: Mutex<Option<AppHandle>>,
    user_token: String,
    current_project: Mutex<Option<String>>,
    focused_agent: Mutex<Option<String>>,
    focused_browser: Mutex<Option<String>>,
    /// Voice runtime: shared Grok OAuth store, at most one Realtime session
    /// and the standalone-TTS path for non-realtime status speech.
    voice: crate::voice::manager::VoiceManager,
    /// Last viewport size reported by the frontend; used for arrange/cascade
    /// geometry so the host lays out against the real canvas like Swift's
    /// `workspaceVisibleFrame()`.
    viewport: Mutex<(f64, f64)>,
    layout_revision: AtomicU64,
    /// Serializes every `store.save_layout` call: writers snapshot the maps
    /// while holding it, so the last committer always wrote the newest state
    /// and a debounced save that read the map before a removal can never
    /// commit a stale card row after the removal write.
    layout_write: std::sync::Mutex<()>,
    /// Latest per-card git dirty state, written by the diff sweep. Kept
    /// host-side so `agent_diffs` can re-seed the webview after a reload —
    /// `agent://diff` alone only covers transitions.
    diffs: Mutex<HashMap<String, paintade_core::DiffSummary>>,
    /// Refcounted `.agents/mcp_config.json` leases held by live Gemini cards.
    mcp_leases: crate::mcp::WorkspaceLeases,
    /// Content-free durable audit trail (`AuditRecorder` ↔ `AuditLog.swift`).
    audit: Arc<AuditRecorder>,
    /// `persistenceFailureReported` parity — layout-save failures audit once
    /// per failure streak, not once per debounced retry.
    layout_failure_reported: std::sync::atomic::AtomicBool,
}

#[derive(Clone)]
pub struct DesktopHost {
    inner: Arc<HostInner>,
}

impl DesktopHost {
    pub fn new() -> Result<Self, String> {
        let resolver = PathResolver::from_process();
        let root = resolver.app_support_root();
        if !ensure_restricted_directory(&root) {
            return Err("PaintADE data directory is unavailable.".to_string());
        }
        let runtime = RuntimeBuilder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .map_err(|_| "PaintADE runtime could not start.".to_string())?;
        let store =
            Arc::new(runtime.block_on(SessionStore::open(paintade_core::sessions_db(&root))));
        if let Err(error) = runtime.block_on(store.prune_expired_data(paintade_core::unix_now())) {
            eprintln!("[store] startup retention sweep failed: {error:?}");
        }
        let retention_store = Arc::clone(&store);
        runtime.spawn(async move {
            let mut ticker = tokio::time::interval(std::time::Duration::from_secs(15 * 60));
            loop {
                ticker.tick().await;
                if let Err(error) = retention_store
                    .prune_expired_data(paintade_core::unix_now())
                    .await
                {
                    eprintln!("[store] retention sweep failed: {error:?}");
                }
            }
        });
        let config = load_config(&root);
        let initial_projects = runtime.block_on(store.load_projects()).unwrap_or_default();
        let stored_current_project = runtime
            .block_on(store.get_meta("current_project"))
            .ok()
            .flatten();
        let current_project = stored_current_project
            .clone()
            .filter(|id| initial_projects.iter().any(|project| project.id == *id));
        if stored_current_project.is_some() && current_project.is_none() {
            let _ = runtime.block_on(store.delete_meta("current_project"));
        }
        let initial_browsers = runtime.block_on(store.load_browsers()).unwrap_or_default();
        let audit = Arc::new(AuditRecorder::new(paintade_core::audit_log(&root)));
        {
            // The store dying mid-session must name its error — the audit
            // line is the only durable place the fatal kind is recorded.
            let audit = Arc::clone(&audit);
            runtime.block_on(store.set_on_fatal(Arc::new(move |error| {
                audit.record(AuditEvent::new(
                    "persistence.store_dead",
                    "app",
                    "store",
                    "error",
                    match error {
                        StoreError::Query => "query",
                        StoreError::Transaction => "transaction",
                        StoreError::Wedged => "wedged",
                        _ => "store",
                    },
                ));
            })));
        }
        // Voice tasks spawn on the host runtime explicitly — bridge dispatch
        // runs on a separate current-thread runtime where an ambient
        // `tokio::spawn` would freeze as soon as the dispatch `block_on`
        // returns.
        let voice_runtime = runtime.handle().clone();
        let voice_root = root.clone();
        let inner = Arc::new(HostInner {
            root,
            store,
            runtime,
            config: Mutex::new(config),
            confirmation: Mutex::new(ConfirmationCoordinator::new()),
            pending: Mutex::new(None),
            agents: Mutex::new(HashMap::new()),
            editors: Mutex::new(HashMap::new()),
            local_previews: Mutex::new(Vec::new()),
            projects_cache: Mutex::new(initial_projects),
            browsers_cache: Mutex::new(initial_browsers),
            pty: Arc::new(PtyRegistry::new()),
            bridge_registry: Arc::new(Mutex::new(BridgeAgentRegistry::new())),
            bridge: Mutex::new(None),
            app: Mutex::new(None),
            user_token: paintade_bridge::make_token(),
            current_project: Mutex::new(current_project),
            focused_agent: Mutex::new(None),
            focused_browser: Mutex::new(None),
            viewport: Mutex::new((1200.0, 760.0)),
            layout_revision: AtomicU64::new(0),
            layout_write: std::sync::Mutex::new(()),
            diffs: Mutex::new(HashMap::new()),
            pending_browser_frames: Mutex::new(HashMap::new()),
            browser_views: Mutex::new(HashMap::new()),
            mcp_leases: crate::mcp::WorkspaceLeases::default(),
            voice: crate::voice::manager::VoiceManager::new(voice_runtime, voice_root),
            audit,
            layout_failure_reported: std::sync::atomic::AtomicBool::new(false),
        });
        Ok(Self { inner })
    }

    pub fn initialize(&self, app: AppHandle) -> Result<(), String> {
        *self.inner.app.lock().unwrap_or_else(|e| e.into_inner()) = Some(app.clone());
        self.install_menu(&app)?;
        self.start_bridge()?;
        self.start_activity_monitor(&app);
        self.start_diff_monitor(&app);
        self.restore_windows();
        self.emit_snapshot(&app);
        Ok(())
    }

    /// Periodic activity sweep — `agent://activity` emits only on
    /// transitions so a quiet workspace costs nothing. A closed session
    /// reports `idle` once so the frontend can drop its badge.
    fn start_activity_monitor(&self, app: &AppHandle) {
        let inner = Arc::clone(&self.inner);
        let app = app.clone();
        std::thread::spawn(move || {
            let mut last: HashMap<String, paintade_pty::AgentActivity> = HashMap::new();
            loop {
                std::thread::sleep(std::time::Duration::from_secs(3));
                let current: HashMap<String, paintade_pty::AgentActivity> =
                    inner.pty.activities().into_iter().collect();
                for (id, activity) in &current {
                    if last.get(id) != Some(activity) {
                        let _ = app.emit(
                            EVENT_AGENT_ACTIVITY,
                            AgentActivityEvent {
                                agent_id: id.clone(),
                                activity: *activity,
                            },
                        );
                    }
                }
                for id in last.keys() {
                    if !current.contains_key(id) {
                        let _ = app.emit(
                            EVENT_AGENT_ACTIVITY,
                            AgentActivityEvent {
                                agent_id: id.clone(),
                                activity: paintade_pty::AgentActivity::Idle,
                            },
                        );
                    }
                }
                last = current;
            }
        });
    }

    /// Periodic git-dirty sweep — `agent://diff` emits only on change so a
    /// quiet repo costs nothing. Workspaces that are not inside a work
    /// tree stay absent from the map entirely; a closed card or a
    /// workspace leaving the repo emits one zeroed summary so the
    /// frontend drops the chip. Each probe is individually bounded, so a
    /// wedged filesystem can never stall the sweep for longer than one
    /// card's timeout.
    fn start_diff_monitor(&self, app: &AppHandle) {
        let inner = Arc::clone(&self.inner);
        let app = app.clone();
        std::thread::spawn(move || loop {
            std::thread::sleep(std::time::Duration::from_secs(10));
            let workspaces: Vec<(String, String)> = inner
                .agents
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .filter_map(|(id, agent)| agent.card.workspace.clone().map(|ws| (id.clone(), ws)))
                .collect();
            let mut current: HashMap<String, paintade_core::DiffSummary> = HashMap::new();
            for (id, workspace) in workspaces {
                if let Some(diff) = paintade_core::diff_summary(Path::new(&workspace)) {
                    current.insert(id, diff);
                }
            }
            {
                let mut diffs = inner.diffs.lock().unwrap_or_else(|e| e.into_inner());
                for (id, diff) in &current {
                    if diffs.get(id) != Some(diff) {
                        let _ = app.emit(
                            EVENT_AGENT_DIFF,
                            AgentDiffEvent {
                                agent_id: id.clone(),
                                diff: *diff,
                            },
                        );
                    }
                }
                for id in diffs.keys() {
                    if !current.contains_key(id) {
                        let _ = app.emit(
                            EVENT_AGENT_DIFF,
                            AgentDiffEvent {
                                agent_id: id.clone(),
                                diff: paintade_core::DiffSummary::default(),
                            },
                        );
                    }
                }
                *diffs = current;
            }
        });
    }

    /// Short status phrase through standalone TTS — the non-realtime
    /// speech path (`SpeechFeedback` parity). No-op when TTS is off or a
    /// Realtime session owns the conversation; never blocks the caller.
    fn voice_notify(&self, phrase: String) {
        let config = self
            .inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let Some(provider) = crate::voice::tts::TtsProvider::from_engine(&config.tts_engine) else {
            return;
        };
        let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        else {
            return;
        };
        self.inner
            .voice
            .speak(&app, phrase, provider, config.tts_voice().to_string());
    }

    /// Compact content-free audit line — who did what to whom, when, with
    /// which outcome. Never task text or page content.
    fn audit(&self, action: &str, source: &str, target: &str, outcome: &str, detail: &str) {
        self.inner
            .audit
            .record(AuditEvent::new(action, source, target, outcome, detail));
    }

    fn start_bridge(&self) -> Result<(), String> {
        let inner = Arc::clone(&self.inner);
        let context = DispatchContext::new(Arc::clone(&inner.store));
        // BridgeServer invokes a synchronous handler from its sweep thread.
        // Keep the async bridge dispatch on its own runtime: dispatch paths
        // also call the host's synchronous helpers, which in turn use the
        // host runtime for short SQLite operations. Re-entering that runtime
        // from one of its worker threads would panic in Tokio.
        let bridge_runtime = Arc::new(
            RuntimeBuilder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| "PaintADE bridge runtime could not start.".to_string())?,
        );
        let handler = Arc::new(
            move |request: Request, authority: CallerAuthority| -> Response {
                let inner = Arc::clone(&inner);
                let host = DesktopHost {
                    inner: Arc::clone(&inner),
                };
                bridge_runtime.block_on(host.dispatch_bridge(request, authority, context.clone()))
            },
        );
        let mut server = BridgeServer::new(
            paintade_core::bridge_dir(&self.inner.root),
            self.inner.user_token.clone(),
            Arc::clone(&self.inner.bridge_registry),
            handler,
        );
        // Rejected requests never reach the handler — audit them here like
        // `server.onRejected` does on macOS.
        let audit = Arc::clone(&self.inner.audit);
        server.set_on_rejected(Arc::new(move |request: &Request, code: ErrorCode| {
            audit.record(AuditEvent::new(
                "bridge.rejected",
                "extern",
                audit_shape(
                    request
                        .args
                        .get("to")
                        .or_else(|| request.args.get("name"))
                        .or_else(|| request.args.get("id"))
                        .map(String::as_str),
                ),
                format!("error:{}", code.as_str()),
                &request.cmd,
            ));
        }));
        let audit = Arc::clone(&self.inner.audit);
        server.set_on_permissions_failure(Arc::new(move |reason| {
            audit.record(AuditEvent::new(
                "security.permissions",
                "app",
                "",
                "error:chmod",
                reason,
            ));
        }));
        let audit = Arc::clone(&self.inner.audit);
        // Serialized sweep: one stuck handler delays every queued request —
        // surface the verb + timings so a client-side "Bridge busy" timeout
        // has a matching server-side record.
        server.set_on_slow(Arc::new(move |command, elapsed, queued| {
            audit.record(AuditEvent::new(
                "bridge.slow",
                "extern",
                "",
                "slow",
                format!(
                    "cmd={command} handler={}ms queued={}ms",
                    elapsed.as_millis(),
                    queued.as_millis()
                ),
            ));
        }));
        if let Err(error) = server.start() {
            let (outcome, detail) = match error {
                StartError::AlreadyRunning => ("error:single-instance", "single-instance-lock"),
                StartError::Directory => ("error:directory", "bridge-directory"),
                StartError::SymlinkInboxOrOutbox => ("error:symlink", "inbox-outbox"),
                StartError::Watch => ("error:watch", "sweep-unavailable"),
            };
            self.audit("bridge.start", "app", "", outcome, detail);
            return Err(error.as_str().to_string());
        }
        *self.inner.bridge.lock().unwrap_or_else(|e| e.into_inner()) = Some(server);
        Ok(())
    }

    /// Native application menu, mirroring the Swift main menu (Voice and
    /// Mission Control stay out of the cross-platform slice).
    fn install_menu(&self, app: &AppHandle) -> Result<(), String> {
        let menu = self.build_menu(app).map_err(|error| error.to_string())?;
        app.set_menu(menu).map_err(|error| error.to_string())?;
        let host = self.clone();
        app.on_menu_event(move |app, event| {
            host.handle_menu_event(app, event.id().0.as_str());
        });
        Ok(())
    }

    /// The Project submenu mirrors the registered project list, so the whole
    /// menu is rebuilt whenever project state changes.
    fn refresh_menu(&self) {
        let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        else {
            return;
        };
        // Menu ops are AppKit objects on macOS and commands now run on the
        // async runtime — always rebuild on the main thread.
        let host = self.clone();
        let target = app.clone();
        let _ = app.run_on_main_thread(move || {
            if let Ok(menu) = host.build_menu(&target) {
                let _ = target.set_menu(menu);
            }
        });
    }

    fn build_menu(&self, app: &AppHandle) -> Result<tauri::menu::Menu<tauri::Wry>, tauri::Error> {
        use tauri::menu::{
            CheckMenuItemBuilder, MenuBuilder, MenuItemBuilder, PredefinedMenuItem, SubmenuBuilder,
        };

        let item = |id: &str, text: &str| MenuItemBuilder::with_id(id, text).build(app);

        let app_menu = SubmenuBuilder::new(app, "PaintADE")
            .item(&PredefinedMenuItem::quit(app, Some("Quit PaintADE"))?)
            .build()?;

        // A custom menu bar suppresses the system Edit menu on macOS —
        // without these predefined items ⌘C/⌘V/⌘A never reach the webview
        // (WKWebView implements the selectors itself; it just needs the
        // key equivalent routed through a menu item).
        let edit_menu = SubmenuBuilder::new(app, "Edit")
            .item(&PredefinedMenuItem::undo(app, None)?)
            .item(&PredefinedMenuItem::redo(app, None)?)
            .separator()
            .item(&PredefinedMenuItem::cut(app, None)?)
            .item(&PredefinedMenuItem::copy(app, None)?)
            .item(&PredefinedMenuItem::paste(app, None)?)
            .item(&PredefinedMenuItem::select_all(app, None)?)
            .build()?;

        let mut wallpaper_menu = SubmenuBuilder::new(app, "Pixel wallpaper");
        for (id, name) in [
            ("observatory", "Pixel Observatory"),
            ("arcade-city", "Arcade City"),
            ("circuit-garden", "Circuit Garden"),
            ("terminal-forest", "Terminal Forest"),
        ] {
            wallpaper_menu = wallpaper_menu.item(&item(&format!("wallpaper:{id}"), name)?);
        }
        let view_menu = SubmenuBuilder::new(app, "View")
            .item(
                &MenuItemBuilder::with_id("fullscreen", "Toggle Full Screen")
                    // ⌃⌘F is the macOS convention; `Cmd` would map to the
                    // Win key elsewhere — F11 is the Windows/Linux one.
                    .accelerator(if cfg!(target_os = "macos") {
                        "Ctrl+Cmd+F"
                    } else {
                        "F11"
                    })
                    .build(app)?,
            )
            .item(&item("command-search", "Command search (⌥Space)")?)
            .item(
                // ⌥⌘V matches the Swift global-hotkey muscle memory, scoped
                // in-app; the webview owns the start/stop decision.
                &MenuItemBuilder::with_id("voice-toggle", "Toggle voice")
                    .accelerator("CmdOrCtrl+Alt+V")
                    .build(app)?,
            )
            .item(
                &MenuItemBuilder::with_id("settings", "Settings…")
                    .accelerator("CmdOrCtrl+,")
                    .build(app)?,
            )
            .item(&item("onboarding", "Open onboarding again…")?)
            .separator()
            .item(&item("choose-wallpaper", "Choose wallpaper…")?)
            .item(
                &MenuItemBuilder::with_id("remove-wallpaper", "Remove wallpaper")
                    // Unset renders the bundled default, so removal stays
                    // available until an explicit "none" was chosen.
                    .enabled(
                        self.inner
                            .config
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .wallpaper
                            .as_deref()
                            != Some("none"),
                    )
                    .build(app)?,
            )
            .separator()
            .item(&wallpaper_menu.build()?)
            .build()?;

        let window_menu = SubmenuBuilder::new(app, "Window")
            .item(
                &MenuItemBuilder::with_id("new-terminal", "New terminal")
                    .accelerator("CmdOrCtrl+T")
                    .build(app)?,
            )
            .item(
                &MenuItemBuilder::with_id("new-browser", "New browser")
                    .accelerator("CmdOrCtrl+B")
                    .build(app)?,
            )
            .separator()
            .item(&item("exit-focus", "Exit focus mode")?)
            .item(&item("arrange", "Arrange windows automatically")?)
            .build()?;

        let current = self
            .inner
            .current_project
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let mut project_menu = SubmenuBuilder::new(app, "Project").item(
            &CheckMenuItemBuilder::with_id("project:", "(Default)")
                .checked(current.is_none())
                .build(app)?,
        );
        for project in self.projects().unwrap_or_default() {
            project_menu = project_menu.item(
                &CheckMenuItemBuilder::with_id(format!("project:{}", project.id), &project.name)
                    .checked(current.as_deref() == Some(project.id.as_str()))
                    .build(app)?,
            );
        }
        project_menu = project_menu
            .separator()
            .item(&item("new-project", "New project…")?)
            .item(&item("open-project", "Open project…")?);
        if current.is_some() {
            project_menu = project_menu
                .separator()
                .item(&item("forget-project", "Remove current project from list")?);
        }

        MenuBuilder::new(app)
            .items(&[
                &app_menu,
                &edit_menu,
                &view_menu,
                &window_menu,
                &project_menu.build()?,
            ])
            .build()
    }

    /// "Choose wallpaper…" imports an image into the data root, mirroring the
    /// Swift copy-into-app-support behavior. The config only stores the
    /// `custom` marker; bytes never leave the machine.
    pub fn import_wallpaper(&self, path: &str) -> Result<String, String> {
        let source = Path::new(path.trim());
        let ext = validate_wallpaper_source(source)?;
        const MAX_WALLPAPER_BYTES: u64 = 24 * 1024 * 1024;
        let mut data = Vec::new();
        std::fs::File::open(source)
            .and_then(|file| {
                std::io::Read::read_to_end(
                    &mut std::io::Read::take(file, MAX_WALLPAPER_BYTES + 1),
                    &mut data,
                )
            })
            .map_err(|_| "The image could not be read.".to_string())?;
        if data.is_empty() || data.len() as u64 > MAX_WALLPAPER_BYTES {
            return Err("The image is empty or too large.".into());
        }
        for old in ["png", "jpg", "jpeg", "webp", "gif"] {
            let _ = std::fs::remove_file(self.inner.root.join(format!("custom-wallpaper.{old}")));
        }
        if !paintade_bridge::write_restricted(
            &data,
            &self.inner.root.join(format!("custom-wallpaper.{ext}")),
        ) {
            return Err("The wallpaper could not be stored.".to_string());
        }
        Ok("custom".into())
    }

    /// The webview renders custom wallpapers through a data URL so the asset
    /// protocol stays disabled (CSP already allows `img-src data:`).
    pub fn wallpaper_data(&self) -> Option<String> {
        for (ext, mime) in [
            ("png", "image/png"),
            ("jpg", "image/jpeg"),
            ("jpeg", "image/jpeg"),
            ("webp", "image/webp"),
            ("gif", "image/gif"),
        ] {
            let path = self.inner.root.join(format!("custom-wallpaper.{ext}"));
            if let Ok(data) = std::fs::read(&path) {
                return Some(format!(
                    "data:{mime};base64,{}",
                    base64::engine::general_purpose::STANDARD.encode(&data)
                ));
            }
        }
        None
    }

    /// Menu events arrive on the main thread; heavy handlers (PTY spawn,
    /// store-backed project work) move to a worker so a slow provider or a
    /// full PTY input queue cannot freeze the event loop.
    fn handle_menu_event(&self, app: &AppHandle, id: &str) {
        let host = self.clone();
        let app = app.clone();
        let id = id.to_string();
        std::thread::spawn(move || match id.as_str() {
            "fullscreen" => {
                let target = app.clone();
                let _ = app.run_on_main_thread(move || {
                    if let Some(window) = target.get_webview_window("main") {
                        if let Ok(fullscreen) = window.is_fullscreen() {
                            let _ = window.set_fullscreen(!fullscreen);
                        }
                    }
                });
            }
            "new-terminal" => {
                if host
                    .spawn_card(
                        app.clone(),
                        "terminal".into(),
                        None,
                        None,
                        None,
                        None,
                        None,
                        false,
                    )
                    .is_ok()
                {
                    host.emit_snapshot(&app);
                }
            }
            "new-browser" => {
                let _ = host.preview(
                    &app,
                    PreviewArgs {
                        url: Some("https://www.google.com".into()),
                        path: None,
                        title: None,
                    },
                    None,
                    None,
                );
            }
            "exit-focus" => host.exit_focus(),
            "arrange" => {
                let _ = host.arrange_now();
            }
            "forget-project" => {
                let current = host
                    .inner
                    .current_project
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone();
                if let Some(current) = current {
                    let _ = host.forget_project(&current);
                }
            }
            _ => {
                if let Some(project_id) = id.strip_prefix("project:") {
                    let _ = host.select_project(project_id);
                } else {
                    // UI-driven actions (overlays, dialogs, wallpaper) belong
                    // to the webview and arrive as a lightweight action event.
                    let _ = app.emit(EVENT_MENU, id);
                }
            }
        });
    }

    fn restore_windows(&self) {
        // A failed load must not silently look like an empty workspace —
        // `persistence_ok` already reports the store's health to the UI.
        let rows = match host_block_on(&self.inner.runtime, self.inner.store.load_windows()) {
            Ok(rows) => rows,
            Err(_) => {
                self.audit(
                    "persistence.layout_load_failed",
                    "app",
                    "workspace",
                    "error",
                    "store",
                );
                Vec::new()
            }
        };
        let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        else {
            return;
        };
        for row in rows {
            // Legacy/temporary plain terminals restore as live shells —
            // `spawn_card` passes `terminal` through without a provider argv.
            let id = row.id.clone().unwrap_or_else(|| Uuid::new_v4().to_string());
            // `WorkspaceBinding::Exact` keeps the stored page verbatim: a card
            // saved on the projectless default page must not re-bind to the
            // project that happens to be selected when the app relaunches.
            let _ = self.spawn_card_with_context(
                app.clone(),
                row.provider_id,
                Some(row.name),
                None,
                None,
                Some(id),
                Some(WorldFrame {
                    x: row.x,
                    y: row.y,
                    width: row.width,
                    height: row.height,
                }),
                WorkspaceBinding::Exact(row.workspace),
                false,
                0,
                MessageOrigin::User,
            );
        }
    }

    /// Restore every managed workspace MCP config on application exit —
    /// graceful-quit parity with per-card lease release.
    pub fn release_mcp_leases(&self) {
        self.inner.mcp_leases.release_all();
        // `shutdownForAppTermination` parity — one content-free line.
        let cards = self
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .len();
        self.audit(
            "app.shutdown.cleanup",
            "app",
            &format!("cards:{cards}"),
            "requested",
            "",
        );
    }

    pub fn snapshot(&self) -> WorkspaceSnapshot {
        static SNAPSHOT_REVISION: AtomicU64 = AtomicU64::new(0);
        let revision = SNAPSHOT_REVISION.fetch_add(1, Ordering::SeqCst) + 1;
        self.expire_confirmation();
        let agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
        let cards = agents.values().map(|agent| agent.card.clone()).collect();
        let editors = self
            .inner
            .editors
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .map(|runtime| runtime.card.clone())
            .collect();
        // Persisted rows come from the write-through caches — the snapshot
        // is emitted on every mutation and must never queue behind the
        // serialized store (a wedged acquire otherwise blocked every emit
        // for tens of seconds and the UI kept showing already-closed cards).
        // The caches are authoritative while the store is healthy and
        // last-known-good while it is not; `persistence_ok` reports the
        // degraded state via the mutex-free health flag.
        let mut browsers = self
            .inner
            .browsers_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        self.apply_pending_browser_frames(&mut browsers);
        browsers.extend(
            self.inner
                .local_previews
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .cloned(),
        );
        let projects = self
            .inner
            .projects_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let current_project = self
            .inner
            .current_project
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let current_project_path = current_project.as_ref().and_then(|id| {
            projects
                .iter()
                .find(|project| &project.id == id)
                .map(|project| project.path.clone())
        });
        WorkspaceSnapshot {
            agents: cards,
            browsers,
            editors,
            projects,
            current_project,
            current_project_path,
            focused_agent: self
                .inner
                .focused_agent
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone(),
            focused_browser: self
                .inner
                .focused_browser
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone(),
            persistence_ok: self.inner.store.is_operational_now(),
            pty_supported: paintade_pty::unix_pty_supported(),
            revision,
        }
    }

    fn emit_snapshot(&self, app: &AppHandle) {
        let _ = app.emit(EVENT_SNAPSHOT, self.snapshot());
    }

    /// Spoken line for a peer row reaching a terminal state, or `None`
    /// while the transition stays silent. Only user/voice tasks announce —
    /// agent-internal peer chatter must never read as product speech.
    /// `SpeechFeedback` parity: a status phrase for work the user delegated
    /// and walked away from.
    fn task_terminal_phrase(message: &PeerMessage) -> Option<String> {
        if message.sender_agent_id.is_some() {
            return None;
        }
        match message.status {
            PeerMessageStatus::Complete => {
                Some(format!("{} completed the task", message.target_name))
            }
            PeerMessageStatus::Failed => Some(format!(
                "{} could not complete the task",
                message.target_name
            )),
            _ => None,
        }
    }

    /// The phrase for the emit that first lands a peer row on a terminal
    /// state. `prior` is the status the caller observed before its write:
    /// a same-status `peer_complete` retry re-emits with `prior == status`,
    /// and plain re-broadcasts pass `None` — neither may double the spoken
    /// line or the OS notification.
    fn announced_phrase(prior: Option<PeerMessageStatus>, message: &PeerMessage) -> Option<String> {
        if prior.is_some_and(|prior| prior != message.status) {
            Self::task_terminal_phrase(message)
        } else {
            None
        }
    }

    fn emit_peer_message(&self, message: &PeerMessage, prior: Option<PeerMessageStatus>) {
        // `terminal_transition` marks the single emit that first lands the
        // row on a terminal state; the phrase and the webview's attention
        // notification both key off it.
        let phrase = Self::announced_phrase(prior, message);
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
        {
            let mut payload = PeerMessagePayload::from(message);
            payload.terminal_transition = phrase.is_some();
            let _ = app.emit(EVENT_PEER_MESSAGE, payload);
        }
        if let Some(phrase) = phrase {
            self.voice_notify(phrase);
        }
    }

    /// The 20-second slot expires visibly even when nothing else runs — the
    /// lazy `expire_confirmation` only fires on the next mutation otherwise.
    fn schedule_confirmation_expiry(&self) {
        let inner = Arc::clone(&self.inner);
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_secs_f64(
                paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS + 0.25,
            ));
            DesktopHost { inner }.expire_confirmation();
        });
    }

    fn expire_confirmation(&self) {
        let expired = self
            .inner
            .confirmation
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .expire(paintade_core::unix_now());
        if expired {
            if let Some((handle, action)) = self
                .inner
                .pending
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .take()
            {
                match &action {
                    PendingAction::Send { message } => {
                        self.project_task_status(
                            &message.target_agent_id,
                            "TASK · IDLE",
                            "No task assigned",
                        );
                    }
                    PendingAction::Broadcast { messages } => {
                        for message in messages {
                            self.project_task_status(
                                &message.target_agent_id,
                                "TASK · IDLE",
                                "No task assigned",
                            );
                        }
                    }
                    _ => {}
                }
                if let Some(app) = self
                    .inner
                    .app
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone()
                {
                    let _ = app.emit("confirm://expired", handle);
                }
            }
        }
    }

    /// Swift `arrangedWorldFrames` canvas: visible frame minus `layoutMargin`
    /// (32) on the sides/top and `layoutBottomInset` above the dock. Our dock
    /// plus feedback chrome occupies ~88px, so the bottom inset is 88.
    fn arrange_canvas(&self) -> paintade_core::Rect {
        let (vw, vh) = *self
            .inner
            .viewport
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        paintade_core::Rect {
            x: 32.0,
            y: 32.0,
            width: (vw - 64.0).max(380.0),
            height: (vh - 88.0 - 32.0).max(260.0),
        }
    }

    pub fn set_viewport(&self, width: f64, height: f64) {
        if width.is_finite() && height.is_finite() && width >= 200.0 && height >= 200.0 {
            *self
                .inner
                .viewport
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = (width, height);
        }
    }

    /// Manual-arrange spawn frame: Swift `spawnCanvasFrame` cascades new cards
    /// around the visible center (`step = (index % 5) * 18`), it does not
    /// anchor them at the canvas corner.
    fn next_frame(&self) -> WorldFrame {
        let count = self
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .len();
        let (vw, vh) = *self
            .inner
            .viewport
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let step = (count % 5) as f64 * 18.0;
        let width = WorldFrame::default().width.max(380.0);
        let height = WorldFrame::default().height.max(260.0);
        WorldFrame {
            x: vw / 2.0 - width / 2.0 + step,
            y: vh / 2.0 - height / 2.0 - step,
            width,
            height,
        }
    }

    fn next_card_frame(&self, browser: bool) -> WorldFrame {
        let current_workspace = self.current_workspace();
        let agent_count = self
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .filter(|agent| {
                paintade_core::ProjectWindowScope::is_visible(
                    agent.card.workspace.as_deref(),
                    current_workspace.as_deref(),
                )
            })
            .count();
        let browser_count = self
            .all_browsers()
            .map(|cards| cards.len())
            .unwrap_or_default();
        let old_count = agent_count + browser_count;
        let (agents, browsers) = if browser {
            (agent_count, browser_count.saturating_add(1))
        } else {
            (agent_count.saturating_add(1), browser_count)
        };
        paintade_core::WindowLayout::frames(agents, browsers, self.arrange_canvas(), 20.0)
            .get(old_count)
            .copied()
            .map(|frame| WorldFrame {
                x: frame.x,
                y: frame.y,
                width: frame.width,
                height: frame.height,
            })
            .unwrap_or_else(|| self.next_frame())
    }

    /// AutoArrangeMode parity: `manual` cascades near the center, `newCards`
    /// takes the next layout slot, `automatic` reflows everything anyway.
    fn new_card_frame(&self, browser: bool) -> WorldFrame {
        if self
            .inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .auto_arrange_mode
            == "manual"
        {
            self.next_frame()
        } else {
            self.next_card_frame(browser)
        }
    }

    /// Persisted research cards plus session-only local previews. Save paths
    /// must keep using `store.load_browsers()` so previews never reach
    /// SQLite. Queued drag positions are overlaid so a mid-drag snapshot
    /// cannot flicker back to the last persisted frame.
    fn all_browsers(&self) -> Result<Vec<StoredBrowser>, String> {
        let mut browsers = host_block_on(&self.inner.runtime, self.inner.store.load_browsers())
            .map_err(|_| "Browser cards could not be loaded.".to_string())?;
        self.apply_pending_browser_frames(&mut browsers);
        browsers.extend(
            self.inner
                .local_previews
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .cloned(),
        );
        Ok(browsers)
    }

    fn current_workspace(&self) -> Option<String> {
        let id = self
            .inner
            .current_project
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()?;
        host_block_on(&self.inner.runtime, self.inner.store.load_projects())
            .ok()?
            .into_iter()
            .find(|project| project.id == id)
            .map(|project| project.path)
    }

    /// `WorkspaceBinding::Exact(None)` must stay `None` — falling through to
    /// `current_workspace` is the bug that re-bound restored default-page
    /// cards and delegated spawns to the selected project page.
    fn bound_workspace(&self, binding: WorkspaceBinding) -> Option<String> {
        match binding {
            WorkspaceBinding::CurrentPage => self.current_workspace(),
            WorkspaceBinding::Exact(workspace) => workspace,
        }
    }

    /// `prepareWorkspaceMCP` parity: `outcome` carries what the launch
    /// actually produced so a failed config write or refused lease downgrades
    /// the card honestly instead of claiming `native-mcp`.
    fn provider_capability(
        &self,
        app: Option<&AppHandle>,
        provider: &str,
        workspace: Option<&str>,
        outcome: Option<McpOutcome<'_>>,
    ) -> &'static str {
        let executable = |name: &str| {
            let bundled = self.inner.root.join("bin").join(name);
            if bundled.is_file() {
                return true;
            }
            if helper_search_dirs(app)
                .iter()
                .any(|directory| helper_binary_exists(directory, name))
            {
                return true;
            }
            std::env::var_os("PATH")
                .into_iter()
                .flat_map(|path| std::env::split_paths(&path).collect::<Vec<_>>())
                .map(|path| path.join(name))
                .any(|path| path.is_file())
        };
        let helper = match &outcome {
            Some(outcome) => outcome.helper.map(Path::to_path_buf),
            None => crate::mcp::find_helper(app, &self.inner.root),
        };
        let cli = executable("paintade");
        let native = match (&outcome, provider) {
            (Some(outcome), "gemini" | "qwen" | "devin") if outcome.lease_acquired => Some(true),
            _ => probe_native_config(provider, workspace, helper.as_deref()),
        };
        // For claude/codex "native" means the session args landed on the
        // launch command — not merely that a helper binary exists.
        let helper_ok = match (&outcome, provider) {
            (Some(outcome), "claude" | "codex") => {
                helper.is_some() && outcome.session_args.is_some()
            }
            _ => helper.is_some(),
        };
        capability(provider, workspace, helper_ok, cli, native)
    }

    /// User-facing spawn (dock, plus menu, onboarding, restore): collapses
    /// the structured outcome into the card or a readable error. A `Partial`
    /// or confirmation-unavailable spawn still leaves a live card behind —
    /// the error text names the stable retry handle like the bridge does.
    #[allow(clippy::too_many_arguments)]
    fn spawn_card(
        &self,
        app: AppHandle,
        provider: String,
        requested_name: Option<String>,
        task: Option<String>,
        conversation_id: Option<String>,
        forced_id: Option<String>,
        forced_frame: Option<WorldFrame>,
        worktree: bool,
    ) -> Result<AgentCard, String> {
        let outcome = self
            .spawn_card_with_context(
                app,
                provider,
                requested_name,
                task,
                conversation_id,
                forced_id,
                forced_frame,
                WorkspaceBinding::CurrentPage,
                worktree,
                0,
                MessageOrigin::User,
            )
            .map_err(|error| match error {
                SpawnError::Peer(error) => peer_error_text(error),
                SpawnError::Launch(detail) => detail,
            })?;
        match outcome.task {
            SpawnTaskState::Idle
            | SpawnTaskState::Sent(_)
            | SpawnTaskState::AwaitingConfirmation => Ok(outcome.card),
            SpawnTaskState::RolledBack(_) => Err(
                "The spawn was rolled back because the initial peer message could not be stored."
                    .into(),
            ),
            SpawnTaskState::Partial(_) => Err(format!(
                "The agent is partially set up; send the message to agent ID {} instead of spawning again.",
                outcome.card.id
            )),
            SpawnTaskState::ConfirmationUnavailable(_) => Err(format!(
                "{} is starting, but the safety confirmation could not be requested; the initial task was not sent.",
                outcome.card.name
            )),
        }
    }

    /// `spawnAgentWithInitialPeerMessage` parity: returns the structured
    /// outcome so callers can see the launch record even when the initial
    /// peer task failed or had to be rolled back.
    #[allow(clippy::too_many_arguments)]
    fn spawn_card_with_context(
        &self,
        app: AppHandle,
        provider: String,
        requested_name: Option<String>,
        task: Option<String>,
        conversation_id: Option<String>,
        forced_id: Option<String>,
        forced_frame: Option<WorldFrame>,
        workspace_binding: WorkspaceBinding,
        worktree: bool,
        depth: u32,
        origin: MessageOrigin,
    ) -> Result<SpawnOutcome, SpawnError> {
        let provider_id = provider.trim().to_ascii_lowercase();
        if provider_id != "terminal" && provider_command(&provider_id).is_none() {
            return Err(SpawnError::Peer(PeerError::InvalidArgs(
                "Provider is missing or unknown.".into(),
            )));
        }
        // A plain terminal has no peer inbox — `prepare_message` rejects it
        // by design, which used to surface as a spawn-then-rollback. Refuse
        // honestly before the card exists; the dock types the text into the
        // shell directly instead.
        if provider_id == "terminal"
            && task
                .as_deref()
                .is_some_and(|text| !paintade_core::should_drop_invented_startup_task(text))
        {
            return Err(SpawnError::Peer(PeerError::InvalidArgs(
                "A plain terminal cannot take a first task — it is typed into the shell instead."
                    .into(),
            )));
        }
        if matches!(&origin, MessageOrigin::User)
            && task
                .as_deref()
                .is_some_and(|text| !paintade_core::should_drop_invented_startup_task(text))
        {
            let config = self
                .inner
                .config
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone();
            let gated = task.as_deref().is_some_and(|text| {
                requires_confirmation_for_user_mutation(
                    text,
                    &config.confirm_mode,
                    config.bypasses(),
                )
            });
            if gated
                && self
                    .inner
                    .confirmation
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .has_pending()
            {
                return Err(SpawnError::Peer(PeerError::Conflict(
                    "Another safety confirmation is pending — nothing was spawned.".into(),
                )));
            }
        }
        let workspace = self.bound_workspace(workspace_binding);
        let taken: Vec<String> = self
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .map(|a| a.card.name.clone())
            .collect();
        // `uniqueName(base)` parity: a requested name still goes through the
        // numbered-uniqueness fallback — duplicate display names would make
        // name-based peer targeting (`resolve_target`) ambiguous.
        let name = spawn_display_name(requested_name.as_deref(), &taken);
        // Worktree isolation: the card runs in its own checkout on branch
        // `paintade/<callsign>` under `<repo>/.paintade/worktrees/<callsign>`.
        // This must happen after naming (the resolved name is the branch
        // slug) and before the MCP lease (the lease writes its config into
        // the worktree, not the main checkout).
        let workspace = if worktree {
            match workspace.as_deref() {
                Some(path) => Some(
                    paintade_core::prepare_worktree(Path::new(path), &name)
                        .map(|p| p.to_string_lossy().to_string())
                        .map_err(|detail| {
                            SpawnError::Launch(format!("Worktree setup failed: {detail}"))
                        })?,
                ),
                None => {
                    return Err(SpawnError::Launch(
                        "Worktree spawns need a project workspace — the projectless page has no repository."
                            .into(),
                    ));
                }
            }
        } else {
            workspace
        };
        // Session-local MCP wiring — `PaintADEMCPSession.command` parity.
        // Antigravity additionally discovers `.agents/mcp_config.json` in the
        // workspace; the lease must land before the capability probe can see
        // the managed entry.
        let mcp_helper = crate::mcp::find_helper(Some(&app), &self.inner.root);
        // Gemini (`.agents/mcp_config.json`) and Qwen (`.qwen/settings.json`)
        // load project-scope MCP from the workspace; the lease must land
        // before the capability probe can see the managed entry.
        let lease_kind = match provider_id.as_str() {
            "gemini" => Some(crate::mcp::LeaseKind::Gemini),
            "qwen" => Some(crate::mcp::LeaseKind::Qwen),
            "devin" => Some(crate::mcp::LeaseKind::Devin),
            _ => None,
        };
        let mcp_lease = lease_kind.and_then(|kind| {
            workspace
                .as_deref()
                .zip(mcp_helper.as_deref())
                .and_then(|(workspace, helper)| {
                    self.inner.mcp_leases.acquire(
                        kind,
                        Path::new(workspace),
                        helper,
                        &paintade_bridge::SystemLiveness,
                    )
                })
        });
        let id = forced_id.unwrap_or_else(|| Uuid::new_v4().to_string());
        let spawn_seq = NEXT_SPAWN_SEQ.fetch_add(1, Ordering::Relaxed);
        let permission = self
            .inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .agent_permission_mode
            .clone();
        // The env-file path is fixed before the token exists: only the
        // (non-secret) path reaches provider argv, the file is filled after
        // `register` mints the card's identity.
        let mcp_env_file = crate::mcp::env_file(&self.inner.root, &id);
        let mcp_args = mcp_helper.as_deref().and_then(|helper| {
            crate::mcp::session_args(&provider_id, helper, &self.inner.root, &mcp_env_file)
        });
        // One structured argv drives both launch paths: Unix types the
        // shell-quoted display line after `exec`, Windows spawns the argv
        // directly as the ConPTY root — nothing reparses a command string.
        let launch_argv = provider_command(&provider_id).map(|command| {
            let mut argv = Vec::with_capacity(
                1 + permission_flags(&provider_id, &permission).len()
                    + mcp_args.as_ref().map_or(0, Vec::len),
            );
            argv.push(command.to_string());
            argv.extend(
                permission_flags(&provider_id, &permission)
                    .iter()
                    .map(|flag| (*flag).to_string()),
            );
            if let Some(args) = &mcp_args {
                argv.extend(args.iter().cloned());
            }
            argv
        });
        let launch_command = launch_argv.as_deref().map(paintade_pty::shell_join);
        let card_capability: String = if provider_id == "terminal" {
            "cli-fallback".into()
        } else {
            self.provider_capability(
                Some(&app),
                &provider_id,
                workspace.as_deref(),
                Some(McpOutcome {
                    helper: mcp_helper.as_deref(),
                    session_args: mcp_args.as_deref(),
                    lease_acquired: mcp_lease.is_some(),
                }),
            )
            .into()
        };
        let card = AgentCard {
            id: id.clone(),
            name: name.clone(),
            provider: provider_id.clone(),
            capability: card_capability.clone(),
            permission,
            lifecycle: "AGENT · STARTING".into(),
            detail: "Preparing provider".into(),
            task_status: if task.is_some() {
                "TASK · CREATED".into()
            } else {
                "TASK · IDLE".into()
            },
            task_detail: task
                .as_deref()
                .map(|_| "Task is waiting for provider readiness".to_string())
                .unwrap_or_else(|| "No task assigned".into()),
            workspace: workspace.clone(),
            frame: forced_frame.unwrap_or_else(|| self.new_card_frame(false)),
        };
        // Bridge identity is provider-only: a plain terminal is just a shell
        // and must not be able to speak on the peer bus (TerminalEnvRequest
        // keeps PAINTADE_* identity vars off `agent_token: None` sessions).
        let token = if provider_id == "terminal" {
            None
        } else {
            let mut registry = self
                .inner
                .bridge_registry
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            Some(registry.register(&id, &name, false))
        };
        // Bridge identity for the provider env — sourced from the same
        // liveness implementation that writes session.json and that the
        // CLI's `is_live` recomputes, so `PAINTADE_SESSION_START` equals
        // `session.json.start` byte-for-byte on every OS.
        let (session_pid, session_start) = SystemLiveness
            .current()
            .map(|identity| (Some(identity.pid), Some(identity.start)))
            .unwrap_or((None, None));
        // Provider CLIs hand MCP children a scrubbed environment, so the
        // card identity also lives in a restricted env file the stdio server
        // reads via the `--env-file` arg composed into `mcp_args`.
        if let Some(token) = &token {
            let mut entries: Vec<(String, String)> = vec![
                ("PAINTADE_TOKEN".into(), token.clone()),
                ("PAINTADE_AGENT_TOKEN".into(), token.clone()),
                ("PAINTADE_AGENT_ID".into(), id.clone()),
                ("PAINTADE_AGENT_NAME".into(), name.clone()),
                (
                    "PAINTADE_BRIDGE_DIR".into(),
                    paintade_core::bridge_dir(&self.inner.root)
                        .display()
                        .to_string(),
                ),
                ("PAINTADE_DESKTOP_PROTOCOL".into(), "1".into()),
            ];
            if let Some(pid) = session_pid {
                entries.push(("PAINTADE_SESSION_PID".into(), pid.to_string()));
            }
            if let Some(start) = &session_start {
                entries.push(("PAINTADE_SESSION_START".into(), start.clone()));
            }
            if !crate::mcp::write_env_file(&mcp_env_file, &entries) {
                self.audit(
                    "provider.mcp",
                    &name,
                    &provider_id,
                    "env-file",
                    "write-failed",
                );
            }
        }
        let helper_dir = helper_search_dirs(Some(&app))
            .into_iter()
            .find(|directory| helper_binary_exists(directory, "paintade"));
        let request = SpawnRequest {
            agent_id: id.clone(),
            agent_name: Some(name.clone()),
            command: launch_command,
            command_argv: launch_argv,
            provider_label: Some(provider_id.clone()),
            workspace: workspace.map(PathBuf::from),
            agent_token: token.clone(),
            helper_dir,
            bridge_dir: Some(paintade_core::bridge_dir(&self.inner.root)),
            session_pid,
            session_start,
            ..SpawnRequest::default()
        };
        let status_inner = Arc::clone(&self.inner);
        let status_app = app.clone();
        let on_status = Arc::new(move |status: StatusSnapshot| {
            let mut agents = status_inner
                .agents
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            // A restart reuses the card id — a status still arriving from
            // the replaced session belongs to the dead spawn and must not
            // touch the new card's lifecycle or revoke its token.
            let stale = agents
                .get(&status.agent_id)
                .is_some_and(|agent| agent.spawn_seq != spawn_seq);
            if let Some(agent) = agents
                .get_mut(&status.agent_id)
                .filter(|agent| agent.spawn_seq == spawn_seq)
            {
                agent.card.lifecycle = status.title.clone();
                agent.card.detail = status.detail.clone();
                if status.launch_state == paintade_pty::LaunchState::Failed
                    && agent.card.task_status != "TASK · IDLE"
                {
                    agent.card.task_status = "TASK · ERROR".into();
                    agent.card.task_detail = status.detail.clone();
                }
            }
            drop(agents);
            // A failed launch leaves the card as an error tombstone while
            // the surviving shell still holds the provider's env — its
            // bridge token must die with the session, same as on exit.
            if !stale && status.launch_state == paintade_pty::LaunchState::Failed {
                status_inner
                    .bridge_registry
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .revoke(&status.agent_id);
            }
            let _ = status_app.emit(
                EVENT_SNAPSHOT,
                DesktopHost {
                    inner: Arc::clone(&status_inner),
                }
                .snapshot(),
            );
        });
        // Publish the card before the provider thread can report READY.  The
        // first status event is allowed to race the spawn call, so inserting
        // afterwards would strand a card in STARTING forever. The global
        // delegated-spawn ceiling is re-checked under the insert lock — the
        // `peer_spawn_slot` check raced a concurrent delegated spawn.
        {
            let mut agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            if depth > 0 {
                let delegated = agents.values().filter(|agent| agent.depth > 0).count() as u32;
                if delegated >= paintade_core::GLOBAL_SPAWN_CEILING {
                    drop(agents);
                    if let Some(lease) = mcp_lease {
                        self.inner.mcp_leases.release(&lease);
                    }
                    self.inner
                        .bridge_registry
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .revoke(&id);
                    crate::mcp::remove_card_files(&self.inner.root, &id);
                    return Err(SpawnError::Peer(PeerError::Conflict(
                        "The global spawn limit has been reached.".into(),
                    )));
                }
            }
            agents.insert(
                id.clone(),
                AgentRuntime {
                    card: card.clone(),
                    depth,
                    spawn_seq,
                    mcp_lease: mcp_lease.clone(),
                },
            );
        }
        let exit_inner = Arc::clone(&self.inner);
        let exit_id = id.clone();
        let on_exit = Arc::new(move |code: Option<i32>| {
            // A user-close removes the agent row before the PTY stops, so a
            // miss here means the exit was intentional — never surface it.
            let mut agents = exit_inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            let Some(agent) = agents.get_mut(&exit_id) else {
                return;
            };
            // A restart reuses the card id — an exit still arriving from
            // the replaced session belongs to the dead spawn and must not
            // mark the new card failed or revoke its token.
            if agent.spawn_seq != spawn_seq {
                return;
            }
            // The provider is gone; its workspace lease must not outlive it
            // even though the error tombstone card stays visible.
            let lease = agent.mcp_lease.take();
            agent.card.lifecycle = paintade_pty::LaunchState::Failed.title().into();
            agent.card.detail = match code {
                Some(code) => format!(
                    "{} (code {code})",
                    paintade_pty::FailureKind::ProcessExited.default_reason()
                ),
                None => paintade_pty::FailureKind::ProcessExited
                    .default_reason()
                    .to_string(),
            };
            if agent.card.task_status != "TASK · IDLE" {
                agent.card.task_status = "TASK · ERROR".into();
                agent.card.task_detail = agent.card.detail.clone();
            }
            let exit_name = agent.card.name.clone();
            let exit_provider = agent.card.provider.clone();
            drop(agents);
            exit_inner.audit.record(AuditEvent::new(
                "agent.failed",
                &exit_name,
                &exit_name,
                "failed",
                &exit_provider,
            ));
            if let Some(lease) = lease {
                exit_inner.mcp_leases.release(&lease);
            }
            // The provider is gone — its bridge token must die with it, or a
            // leftover token could keep dispatching as a dead agent.
            exit_inner
                .bridge_registry
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .revoke(&exit_id);
            if let Some(app) = exit_inner
                .app
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone()
            {
                let _ = DesktopHost {
                    inner: Arc::clone(&exit_inner),
                }
                .save_layout();
                let _ = app.emit(
                    EVENT_SNAPSHOT,
                    DesktopHost {
                        inner: Arc::clone(&exit_inner),
                    }
                    .snapshot(),
                );
            }
        });
        if let Err(error) =
            spawn_host_with_status(app, &self.inner.pty, request, on_status, on_exit)
        {
            self.inner
                .agents
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&id);
            if let Some(lease) = mcp_lease {
                self.inner.mcp_leases.release(&lease);
            }
            self.inner
                .bridge_registry
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .revoke(&id);
            crate::mcp::remove_card_files(&self.inner.root, &id);
            // Persist the card-free layout now — a queued debounced save that
            // snapshotted the map while the card was present could otherwise
            // commit a stale row afterwards and resurrect a dead card on the
            // next launch. A failed removal write is retried once so a
            // transient busy commit cannot strand the row either.
            if self.save_layout().is_err() {
                let _ = self.save_layout_now();
            }
            self.audit(
                "agent.failed",
                &name,
                &name,
                "failed",
                if error.to_lowercase().contains("workspace") {
                    "workspace-unavailable"
                } else {
                    "launch-failed"
                },
            );
            return Err(SpawnError::Launch(error));
        }
        let layout_persisted = self.save_layout().is_ok();
        self.auto_arrange();
        // Swift `speech.speak` parity on launch — gated by `tts_engine`
        // inside `voice_notify`, silent while Realtime owns the channel.
        self.voice_notify(if layout_persisted {
            format!("{name} is starting.")
        } else {
            format!("{name} is starting, but its layout could not be saved.")
        });
        let spawn_source = match &origin {
            MessageOrigin::Agent { name, .. } => name.clone(),
            MessageOrigin::User => "user".to_string(),
        };
        self.audit(
            "agent.spawned",
            &spawn_source,
            &name,
            "created",
            &provider_id,
        );
        // `provider.mcp` fallback parity: a managed wiring path was expected
        // (session argv or workspace lease) but the card landed below
        // `native-mcp` — the audit line documents why the agent has no MCP.
        if matches!(
            provider_id.as_str(),
            "claude" | "codex" | "gemini" | "qwen" | "devin"
        ) && card_capability != "native-mcp"
        {
            self.audit(
                "provider.mcp",
                &name,
                &provider_id,
                "fallback",
                "mcp-unavailable",
            );
        }
        let Some(task) =
            task.filter(|text| !paintade_core::should_drop_invented_startup_task(text))
        else {
            return Ok(SpawnOutcome {
                card,
                task: SpawnTaskState::Idle,
            });
        };
        let target = MessageTarget {
            id: &id,
            name: &name,
            provider: &provider_id,
        };
        let message = match paintade_core::prepare_message(
            target,
            &task,
            conversation_id.as_deref(),
            None,
            &origin,
        ) {
            Ok(message) => message,
            Err(error) => {
                return Ok(SpawnOutcome {
                    card,
                    task: self.rollback_spawn_task(&id, &name, error),
                });
            }
        };
        let gated = matches!(&origin, MessageOrigin::User) && {
            let config = self.inner.config.lock().unwrap_or_else(|e| e.into_inner());
            requires_confirmation_for_user_mutation(
                &message.body,
                &config.confirm_mode,
                config.bypasses(),
            )
        };
        if gated {
            return match self.arm_send(message) {
                Ok(_) => Ok(SpawnOutcome {
                    card,
                    task: SpawnTaskState::AwaitingConfirmation,
                }),
                // `dispatchBridgedPeerSend` parity: the confirmation could
                // not be requested — the card stays open and idle and the
                // task text is never persisted, so the caller retries
                // against the stable agent id instead of spawning again.
                Err(error) => Ok(SpawnOutcome {
                    card,
                    task: SpawnTaskState::ConfirmationUnavailable(error),
                }),
            };
        }
        match self.deliver_message(message) {
            Ok(message) => Ok(SpawnOutcome {
                card,
                task: SpawnTaskState::Sent(Box::new(message)),
            }),
            Err(error) => Ok(SpawnOutcome {
                card,
                task: self.rollback_spawn_task(&id, &name, error),
            }),
        }
    }

    /// `rollbackSpawn` parity: the card leaves the live map, the layout write
    /// without it lands first, and only then is the session torn down — a
    /// failed save restores the card so the caller-facing `partial` still
    /// names a live agent with a stable id (`retryAgentID`).
    fn rollback_spawn_task(&self, id: &str, name: &str, error: PeerError) -> SpawnTaskState {
        let state = if self.close_agent_now(id).is_ok() {
            SpawnTaskState::RolledBack(error)
        } else {
            SpawnTaskState::Partial(error)
        };
        self.audit(
            "agent.spawn_rollback",
            "app",
            name,
            if matches!(state, SpawnTaskState::RolledBack(_)) {
                "rolled-back"
            } else {
                "partial"
            },
            "initial-peer-message",
        );
        state
    }

    /// Persist the live card set now. Returns the result so close and
    /// rollback paths can refuse the operation instead of pretending the
    /// removed card was durably removed.
    fn save_layout(&self) -> Result<(), String> {
        self.inner.layout_revision.fetch_add(1, Ordering::SeqCst);
        self.save_layout_now()
    }

    fn save_layout_now(&self) -> Result<(), String> {
        match self.write_layout(|_| Ok(())) {
            Ok(()) => {
                self.inner
                    .layout_failure_reported
                    .store(false, Ordering::SeqCst);
                Ok(())
            }
            Err(LayoutWriteError::Update(message)) => Err(message),
            Err(LayoutWriteError::Store(store_error)) => {
                // `persistenceFailureReported` parity: a persistently broken
                // store leaves one audit line per failure streak, not one
                // per debounce.
                if !self
                    .inner
                    .layout_failure_reported
                    .swap(true, Ordering::SeqCst)
                {
                    self.audit(
                        "persistence.layout_save_failed",
                        "app",
                        "workspace",
                        "error",
                        match store_error {
                            StoreError::Query => "query",
                            StoreError::Transaction => "transaction",
                            StoreError::Wedged => "wedged",
                            _ => "store",
                        },
                    );
                }
                Err("Layout could not be saved.".into())
            }
        }
    }

    /// The single serialized layout writer: holds the write lock, snapshots
    /// the agent windows and the persisted browser rows (queued drags
    /// overlaid), applies `update`, and commits in one store transaction.
    /// Queued drag frames are cleared on success and restored on failure so
    /// a debounced retry cannot lose them. Previews never reach this list —
    /// `load_browsers` is persisted rows only.
    fn write_layout(
        &self,
        update: impl FnOnce(&mut Vec<StoredBrowser>) -> Result<(), String>,
    ) -> Result<(), LayoutWriteError> {
        let _write = self
            .inner
            .layout_write
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let windows =
            windows_snapshot(&self.inner.agents.lock().unwrap_or_else(|e| e.into_inner()));
        let pending = self.take_pending_browser_frames();
        let mut browsers =
            match host_block_on(&self.inner.runtime, self.inner.store.load_browsers()) {
                Ok(browsers) => browsers,
                Err(error) => {
                    self.restore_pending_browser_frames(pending);
                    return Err(LayoutWriteError::Store(error));
                }
            };
        Self::overlay_browser_frames(&mut browsers, &pending);
        if let Err(error) = update(&mut browsers) {
            self.restore_pending_browser_frames(pending);
            return Err(LayoutWriteError::Update(error));
        }
        match host_block_on(
            &self.inner.runtime,
            self.inner.store.save_layout(&windows, &browsers),
        ) {
            Ok(()) => {
                self.clear_applied_browser_frames(&pending);
                // The committed list is the authoritative persisted set —
                // keep the snapshot cache write-through so emits stay
                // memory-only even while a later store call is stalled.
                *self
                    .inner
                    .browsers_cache
                    .lock()
                    .unwrap_or_else(|e| e.into_inner()) = browsers;
                Ok(())
            }
            Err(error) => {
                self.restore_pending_browser_frames(pending);
                Err(LayoutWriteError::Store(error))
            }
        }
    }

    /// Drags the WebView already shows but that are not persisted yet. Taken
    /// by a write and restored when the write fails; frames that arrive
    /// while the save is in flight stay queued because they were never part
    /// of the taken set.
    fn take_pending_browser_frames(&self) -> HashMap<String, WorldFrame> {
        std::mem::take(
            &mut *self
                .inner
                .pending_browser_frames
                .lock()
                .unwrap_or_else(|e| e.into_inner()),
        )
    }

    fn restore_pending_browser_frames(&self, frames: HashMap<String, WorldFrame>) {
        let mut pending = self
            .inner
            .pending_browser_frames
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        for (id, frame) in frames {
            pending.entry(id).or_insert(frame);
        }
    }

    /// After a successful save the applied frames are durable — drop them,
    /// but keep entries a mid-save drag refreshed with a newer position.
    fn clear_applied_browser_frames(&self, applied: &HashMap<String, WorldFrame>) {
        self.inner
            .pending_browser_frames
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|id, frame| applied.get(id) != Some(frame));
    }

    fn overlay_browser_frames(
        browsers: &mut [StoredBrowser],
        pending: &HashMap<String, WorldFrame>,
    ) {
        for browser in browsers.iter_mut() {
            if let Some(frame) = pending.get(&browser.id) {
                browser.x = frame.x;
                browser.y = frame.y;
                browser.width = frame.width;
                browser.height = frame.height;
            }
        }
    }

    /// Read-side overlay so snapshots and frame math see the same queued
    /// drag positions the next write will persist.
    fn apply_pending_browser_frames(&self, browsers: &mut [StoredBrowser]) {
        let pending = self
            .inner
            .pending_browser_frames
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        Self::overlay_browser_frames(browsers, &pending);
    }

    fn schedule_layout_save(&self) {
        let revision = self.inner.layout_revision.fetch_add(1, Ordering::SeqCst) + 1;
        let host = self.clone();
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(
                paintade_core::LAYOUT_SAVE_DEBOUNCE_MS,
            ));
            if host.inner.layout_revision.load(Ordering::SeqCst) == revision {
                let _ = host.save_layout_now();
            }
        });
    }

    /// `WindowManager.controller(named:)` parity — the shared target resolver
    /// for peer sends, bridge/CLI commands and Tauri commands: exact stable
    /// id first (peers address each other by id), then a UNIQUE id prefix of
    /// ≥ 8 chars (prefix comfort, never a guessing back door — an ambiguous
    /// prefix matches nothing), then the display name — exact, then an
    /// edit-distance rescue that refuses ties instead of guessing.
    fn resolve_target(&self, target: &str) -> Result<AgentCard, PeerError> {
        let needle = target.trim();
        let agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(agent) = agents.values().find(|agent| agent.card.id == needle) {
            return Ok(agent.card.clone());
        }
        if needle.chars().count() >= 8 {
            let lower = needle.to_lowercase();
            let mut prefixes = agents
                .values()
                .filter(|agent| agent.card.id.to_lowercase().starts_with(&lower));
            match (prefixes.next(), prefixes.next()) {
                (Some(only), None) => return Ok(only.card.clone()),
                (Some(_), Some(_)) => return Err(PeerError::NotFound),
                _ => {}
            }
        }
        if let Some(agent) = agents
            .values()
            .find(|agent| paintade_core::display_names_equal(&agent.card.name, needle))
        {
            return Ok(agent.card.clone());
        }
        let pool: Vec<String> = agents
            .values()
            .map(|agent| agent.card.name.clone())
            .collect();
        let resolved =
            paintade_core::fuzzy_match_unique(needle, &pool).ok_or(PeerError::NotFound)?;
        agents
            .values()
            .find(|agent| agent.card.name == resolved)
            .map(|agent| agent.card.clone())
            .ok_or(PeerError::NotFound)
    }

    fn project_task_status(&self, agent_id: &str, status: &str, detail: &str) {
        let changed = {
            let mut agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            let Some(agent) = agents.get_mut(agent_id) else {
                return;
            };
            agent.card.task_status = status.to_string();
            agent.card.task_detail = detail.to_string();
            true
        };
        if changed {
            if let Some(app) = self
                .inner
                .app
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone()
            {
                self.emit_snapshot(&app);
            }
        }
    }

    /// Reserves a delegated spawn slot for `sender`: returns the inherited
    /// workspace and the child depth once the global and per-chain ceilings
    /// pass. Kept app-free so the limits stay unit-testable. The global
    /// ceiling is re-checked under the insert lock in `spawn_card_with_context`
    /// so two racing delegated spawns cannot both win.
    fn peer_spawn_slot(
        &self,
        sender: &paintade_bridge::AgentIdentity,
    ) -> Result<(Option<String>, u32), PeerError> {
        let agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
        let source = agents.get(&sender.agent_id).ok_or(PeerError::NotFound)?;
        let delegated = agents.values().filter(|agent| agent.depth > 0).count() as u32;
        if delegated >= paintade_core::GLOBAL_SPAWN_CEILING {
            return Err(PeerError::Conflict(
                "The global spawn limit has been reached.".into(),
            ));
        }
        let depth = source.depth.saturating_add(1);
        if depth > paintade_core::PEER_SPAWN_DEPTH_CEILING {
            return Err(PeerError::Conflict(
                "The peer spawn depth limit has been exceeded.".into(),
            ));
        }
        Ok((source.card.workspace.clone(), depth))
    }

    #[allow(clippy::too_many_arguments)]
    fn spawn_from_agent(
        &self,
        app: AppHandle,
        sender: &paintade_bridge::AgentIdentity,
        provider: String,
        requested_name: Option<String>,
        task: Option<String>,
        conversation_id: Option<String>,
        worktree: bool,
    ) -> Result<SpawnOutcome, SpawnError> {
        let (source_workspace, depth) = self.peer_spawn_slot(sender).map_err(SpawnError::Peer)?;
        let provider_id = provider.trim().to_ascii_lowercase();
        if provider_id.is_empty()
            || provider_id == "terminal"
            || provider_command(&provider_id).is_none()
        {
            return Err(SpawnError::Peer(PeerError::InvalidArgs(
                "Provider is missing or unknown.".into(),
            )));
        }
        self.spawn_card_with_context(
            app,
            provider_id,
            requested_name,
            task,
            conversation_id,
            None,
            None,
            WorkspaceBinding::Exact(source_workspace),
            worktree,
            depth,
            MessageOrigin::Agent {
                id: sender.agent_id.clone(),
                name: sender.name.clone(),
            },
        )
    }

    fn deliver_message(&self, message: PeerMessage) -> Result<PeerMessage, PeerError> {
        if !host_block_on(
            &self.inner.runtime,
            self.inner.store.save_peer_message(&message),
        ) {
            return Err(PeerError::Persistence);
        }
        self.project_task_status(
            &message.target_agent_id,
            "TASK · CREATED",
            "Task saved; waiting for provider delivery",
        );
        let payload = if message.sender_agent_id.is_none() {
            format!("{}\r", message.body)
        } else {
            format!("{}\r", paintade_core::INBOX_WAKEUP)
        };
        if message.sender_agent_id.is_none() {
            // When the provider is busy the body waits in the session's
            // bounded pending queue; the flush callback marks the durable row
            // delivered at the moment the bytes actually reach the terminal.
            let inner = self.inner.clone();
            let flushed_id = message.id.clone();
            let flushed_target = message.target_agent_id.clone();
            let outcome = match self.inner.pty.deliver_programmatic(
                &message.target_agent_id,
                payload.as_bytes(),
                Some(&message.id),
                paintade_pty::ProgrammaticInput::UserTask,
                Some(Box::new(move |delivered| {
                    let host = DesktopHost { inner };
                    // `handlePeerDeliveryReceipt` parity: `true` marks the
                    // user row delivered+read; `false` (timeout/reject) keeps
                    // it queued with the wake-failure note — a late callback
                    // must never move a read or terminal row backwards.
                    let updated = if delivered {
                        host_block_on(
                            &host.inner.runtime,
                            host.inner
                                .store
                                .after_user_direct_delivery(&flushed_id, paintade_core::unix_now()),
                        )
                        .ok()
                    } else {
                        host_block_on(
                            &host.inner.runtime,
                            host.inner.store.apply_wake_failure(&flushed_id),
                        )
                        .ok()
                        .flatten()
                    };
                    if let Some(updated) = updated {
                        if delivered {
                            host.project_task_status(
                                &flushed_target,
                                "TASK · DELIVERED",
                                "User task written to the provider terminal",
                            );
                        }
                        // Both update paths only return a row they actually
                        // applied to a still-queued message — a raced
                        // read/terminal row yields `None` and never reaches
                        // this emit, so `Queued` is the statically known prior.
                        host.emit_peer_message(&updated, Some(PeerMessageStatus::Queued));
                    }
                })),
            ) {
                Ok(outcome) => outcome,
                Err(_) => {
                    self.project_task_status(
                        &message.target_agent_id,
                        "TASK · ERROR",
                        "Provider terminal could not accept the task",
                    );
                    return Err(PeerError::Delivery(
                        "The provider terminal could not accept the task.",
                    ));
                }
            };
            if outcome == paintade_pty::ProgrammaticOutcome::Failed {
                self.project_task_status(
                    &message.target_agent_id,
                    "TASK · ERROR",
                    "Provider terminal could not accept the task",
                );
                return Err(PeerError::Delivery(
                    "The provider terminal could not accept the task.",
                ));
            }
            // `Written` handed the body to the session writer thread — the
            // flush callback marks the durable row `delivered` once the bytes
            // reach the PTY. `Queued` keeps the row queued until the next
            // observed prompt really writes the body. Either way the tail
            // reload returns the current row.
        } else {
            // Agent wake-ups share the programmatic delivery policy: prompt
            // permit first, peer force window when the TUI never re-arms it,
            // otherwise the bounded queue retries at the next observed prompt.
            // The PTY write is only an inbox pointer — `true` does not mark
            // the row delivered; the consuming `peer_inbox` pull does.
            let inner = self.inner.clone();
            let flushed_id = message.id.clone();
            let wake = self.inner.pty.deliver_programmatic(
                &message.target_agent_id,
                payload.as_bytes(),
                Some(&message.id),
                paintade_pty::ProgrammaticInput::PeerWake,
                Some(Box::new(move |delivered| {
                    let host = DesktopHost { inner };
                    if delivered {
                        if let Ok(Some(current)) = host_block_on(
                            &host.inner.runtime,
                            host.inner.store.load_peer_message(&flushed_id),
                        ) {
                            // Re-broadcast of current state, not a
                            // transition — `None` keeps a raced terminal
                            // row from re-announcing.
                            host.emit_peer_message(&current, None);
                        }
                    } else if let Ok(Some(updated)) = host_block_on(
                        &host.inner.runtime,
                        host.inner.store.apply_wake_failure(&flushed_id),
                    ) {
                        host.emit_peer_message(&updated, Some(PeerMessageStatus::Queued));
                    }
                })),
            );
            if matches!(wake, Err(_) | Ok(paintade_pty::ProgrammaticOutcome::Failed)) {
                self.project_task_status(
                    &message.target_agent_id,
                    "TASK · ERROR",
                    "Provider terminal could not receive the peer wake-up",
                );
                return Err(PeerError::Delivery(
                    "The provider terminal could not receive the peer wake-up.",
                ));
            }
        }
        host_block_on(
            &self.inner.runtime,
            self.inner.store.load_peer_message(&message.id),
        )
        .map_err(|e| {
            eprintln!("[peer] reload failed: {e:?}");
            PeerError::Persistence
        })
        .and_then(|m| m.ok_or(PeerError::Persistence))
        .inspect(|loaded| self.emit_peer_message(loaded, None))
    }

    fn arm_send(&self, message: PeerMessage) -> Result<CommandResult, PeerError> {
        let mut slot = self
            .inner
            .confirmation
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if slot.has_pending() {
            return Err(PeerError::Conflict(
                "Another safety confirmation is pending — nothing was sent.".into(),
            ));
        }
        let handle = slot
            .arm(ConfirmationOwner::Bridge, paintade_core::unix_now(), None)
            .ok_or(PeerError::Persistence)?;
        let handle_text = handle.id.to_string();
        self.inner
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .replace((
                handle_text.clone(),
                PendingAction::Send {
                    message: Box::new(message.clone()),
                },
            ));
        drop(slot);
        self.schedule_confirmation_expiry();
        self.project_task_status(
            &message.target_agent_id,
            "TASK · CREATED",
            "Task is waiting for safety confirmation",
        );
        let question = format!(
            "This would send «{}» as a peer message to {}. Should I send it?",
            message.body, message.target_name
        );
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            let _ = app.emit(
                EVENT_CONFIRMATION,
                ConfirmationQuestion {
                    handle: handle_text.clone(),
                    text: question.clone(),
                    target: Some(message.target_name.clone()),
                    ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
                },
            );
        }
        self.voice_notify(format!("{} needs your attention", message.target_name));
        Ok(CommandResult {
            status: "confirmation".into(),
            message: question.clone(),
            message_id: None,
            confirmation: Some(ConfirmationQuestion {
                handle: handle_text,
                text: question,
                target: Some(message.target_name),
                ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
            }),
        })
    }

    pub fn send_user(&self, args: SendArgs) -> Result<CommandResult, PeerError> {
        self.expire_confirmation();
        let card = self.resolve_target(&args.target)?;
        if card.provider == "terminal" {
            return Err(PeerError::InvalidArgs(
                "The peer target must be an agent card, not a plain terminal.".into(),
            ));
        }
        let origin = MessageOrigin::User;
        let message = paintade_core::prepare_message(
            MessageTarget {
                id: &card.id,
                name: &card.name,
                provider: &card.provider,
            },
            &args.text,
            args.conversation_id.as_deref(),
            args.reply_to.as_deref(),
            &origin,
        )?;
        let config = self
            .inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if requires_confirmation_for_user_mutation(
            &message.body,
            &config.confirm_mode,
            config.bypasses(),
        ) {
            return self.arm_send(message);
        }
        let delivered = self.deliver_message(message.clone())?;
        Ok(CommandResult {
            status: delivered.status.as_str().into(),
            // A queued body has not reached the terminal yet — the feedback
            // line must not claim delivery it hasn't made.
            message: delivery_result_text(&delivered.status).into(),
            message_id: Some(delivered.id),
            confirmation: None,
        })
    }

    pub fn confirm(&self, handle: &str, yes: bool) -> Result<CommandResult, String> {
        self.expire_confirmation();
        let pending = {
            let mut guard = self.inner.pending.lock().unwrap_or_else(|e| e.into_inner());
            if guard.as_ref().is_some_and(|(value, _)| value == handle) {
                guard.take().map(|(_, action)| action)
            } else {
                None
            }
        };
        if pending.is_none() {
            return Err("Confirmation is no longer pending.".into());
        }
        let uuid =
            Uuid::parse_str(handle).map_err(|_| "Invalid confirmation handle.".to_string())?;
        let _ = self
            .inner
            .confirmation
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear(Some(paintade_core::ConfirmationHandle {
                id: uuid,
                owner: ConfirmationOwner::Bridge,
            }));
        if !yes {
            if let Some(PendingAction::Send { message }) = pending.as_ref() {
                self.project_task_status(
                    &message.target_agent_id,
                    "TASK · IDLE",
                    "No task assigned",
                );
            }
            if let Some(PendingAction::Broadcast { messages }) = pending.as_ref() {
                for message in messages {
                    self.project_task_status(
                        &message.target_agent_id,
                        "TASK · IDLE",
                        "No task assigned",
                    );
                }
            }
            return Ok(CommandResult {
                status: "cancelled".into(),
                message: "Okay, I won't do that.".into(),
                message_id: None,
                confirmation: None,
            });
        }
        match pending {
            Some(PendingAction::Send { message }) => self
                .deliver_message(*message)
                .map(|message| CommandResult {
                    status: message.status.as_str().into(),
                    message: delivery_result_text(&message.status).into(),
                    message_id: Some(message.id),
                    confirmation: None,
                })
                .map_err(peer_error_text),
            Some(PendingAction::Close { agent_id }) => self.close_agent_now(&agent_id).map(|_| {
                self.audit("agent.closed", "user", &agent_id, "ok", "");
                CommandResult {
                    status: "closed".into(),
                    message: "Agent closed.".into(),
                    message_id: None,
                    confirmation: None,
                }
            }),
            Some(PendingAction::Broadcast { messages }) => {
                let (delivered, failed) = self.deliver_broadcast(messages);
                Ok(CommandResult {
                    status: if failed.is_empty() {
                        "delivered".into()
                    } else {
                        "partial".into()
                    },
                    message: broadcast_report(delivered, &failed),
                    message_id: None,
                    confirmation: None,
                })
            }
            Some(PendingAction::CloseBrowser { browser_id }) => {
                self.close_browser_now(&browser_id).map(|_| CommandResult {
                    status: "closed".into(),
                    message: "Browser closed.".into(),
                    message_id: None,
                    confirmation: None,
                })
            }
            Some(PendingAction::Restart { agent_id }) => {
                let app = self
                    .inner
                    .app
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone()
                    .ok_or_else(|| {
                        "The restart could not be completed — the app is not ready.".to_string()
                    })?;
                self.restart_agent_now(&app, &agent_id)
            }
            None => Err("Confirmation is no longer pending.".into()),
        }
    }

    /// Typed answer to the armed confirmation. Ambiguous text cancels the
    /// gate without executing — it must never fall through into a PTY
    /// (VoiceCoordinator dispatch step 1).
    pub fn confirm_answer(&self, text: &str) -> Result<CommandResult, String> {
        self.expire_confirmation();
        let handle = self
            .inner
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .map(|(value, _)| value.clone());
        let Some(handle) = handle else {
            return Err("Confirmation is no longer pending.".into());
        };
        match paintade_core::classify_confirmation(text) {
            paintade_core::Confirmation::Yes => self.confirm(&handle, true),
            paintade_core::Confirmation::No => self.confirm(&handle, false),
            paintade_core::Confirmation::Unclear => {
                self.confirm(&handle, false).map(|result| CommandResult {
                    status: "cancelled".into(),
                    message: "That was not a clear yes or no — nothing was executed for safety. Please say what you want again.".into(),
                    ..result
                })
            }
        }
    }

    pub fn close_agent(&self, id: &str) -> Result<CommandResult, String> {
        self.expire_confirmation();
        let card = self.resolve_target(id).map_err(peer_error_text)?;
        let config = self
            .inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if !config.bypasses() && matches!(config.confirm_mode.as_str(), "dangerous" | "always") {
            let mut slot = self
                .inner
                .confirmation
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if slot.has_pending() {
                return Err("Another safety confirmation is pending — nothing was closed.".into());
            }
            let handle = slot
                .arm(ConfirmationOwner::Bridge, paintade_core::unix_now(), None)
                .ok_or_else(|| "The safety confirmation could not be requested.".to_string())?;
            let handle_text = handle.id.to_string();
            drop(slot);
            let question = format!(
                "This would close the {} agent. Should I close it?",
                card.name
            );
            self.inner
                .pending
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .replace((
                    handle_text.clone(),
                    PendingAction::Close {
                        agent_id: card.id.clone(),
                    },
                ));
            self.schedule_confirmation_expiry();
            if let Some(app) = self
                .inner
                .app
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone()
            {
                let _ = app.emit(
                    EVENT_CONFIRMATION,
                    ConfirmationQuestion {
                        handle: handle_text.clone(),
                        text: question.clone(),
                        target: Some(card.name.clone()),
                        ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
                    },
                );
            }
            self.voice_notify(format!("{} needs your attention", card.name));
            return Ok(CommandResult {
                status: "confirmation".into(),
                message: question.clone(),
                message_id: None,
                confirmation: Some(ConfirmationQuestion {
                    handle: handle_text,
                    text: question,
                    target: Some(card.name),
                    ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
                }),
            });
        }
        self.close_agent_now(&card.id)?;
        self.audit("agent.closed", "user", &card.name, "ok", "");
        Ok(CommandResult {
            status: "closed".into(),
            message: "Agent closed.".into(),
            message_id: None,
            confirmation: None,
        })
    }

    fn close_agent_now(&self, id: &str) -> Result<(), String> {
        self.close_agent_inner(id, true)
    }

    /// `announce` suppresses the "{name} closed" voice line on the restart
    /// path — a respawn announces its own outcome, not a close.
    fn close_agent_inner(&self, id: &str, announce: bool) -> Result<(), String> {
        // Persist-first (`rollbackSpawn` parity): the card leaves the live
        // map, the layout write without it lands, and only then is the
        // session torn down — a failed save restores the card so the caller
        // still sees a live agent instead of a zombie on next launch.
        //
        // A missing id is not an error: the only callers that reach this
        // point already resolved the card moments ago (armed close, restart,
        // or a direct close on a resolved target), so a miss means a racing
        // close beat us to the removal — the state the caller asked for is
        // already true. Returning `Agent is not open` here produced a false
        // FAILED on every duplicate close while the snapshot was stalled.
        let Some(runtime) = self
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(id)
        else {
            return Ok(());
        };
        let closed_name = runtime.card.name.clone();
        if self.save_layout().is_err() {
            self.inner
                .agents
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(id.to_string(), runtime);
            return Err("The agent could not be closed safely — the layout save failed.".into());
        }
        let _ = runtime.depth;
        if let Some(lease) = runtime.mcp_lease {
            self.inner.mcp_leases.release(&lease);
        }
        {
            let mut registry = self
                .inner
                .bridge_registry
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            registry.revoke(id);
        }
        crate::mcp::remove_card_files(&self.inner.root, id);
        self.inner.pty.close(id);
        if self
            .inner
            .focused_agent
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_deref()
            == Some(id)
        {
            *self
                .inner
                .focused_agent
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = None;
        }
        self.auto_arrange();
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        if announce {
            self.voice_notify(format!("{closed_name} closed"));
        }
        Ok(())
    }

    /// `restart <name>` / the card context menu — an `AGENT · ERROR` card
    /// (or any card) respawns with the same provider, name, workspace and
    /// frame, reusing its stable agent id. The card disappears and returns
    /// in place; the session itself is new — the scrollback is gone and
    /// no first task is re-sent (the original text is not retained).
    /// Restart is close + respawn, so it is confirmation-gated exactly
    /// like `close_agent` — an armed slot asks once, never per action.
    pub fn restart_agent(&self, app: &AppHandle, id: &str) -> Result<CommandResult, String> {
        match self.restart_gate(id)? {
            RestartGate::Armed(result) => Ok(result),
            RestartGate::Proceed(agent_id) => self.restart_agent_now(app, &agent_id),
        }
    }

    /// The gating half of `restart_agent`, kept AppHandle-free so the
    /// confirmation contract is unit-testable: resolves the target, arms
    /// the shared slot under `dangerous`/`always` (or rejects while a
    /// confirmation is pending) and otherwise clears the way for
    /// `restart_agent_now`.
    fn restart_gate(&self, id: &str) -> Result<RestartGate, String> {
        self.expire_confirmation();
        let card = self.resolve_target(id).map_err(peer_error_text)?;
        let config = self
            .inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if config.bypasses() || !matches!(config.confirm_mode.as_str(), "dangerous" | "always") {
            return Ok(RestartGate::Proceed(card.id));
        }
        let mut slot = self
            .inner
            .confirmation
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if slot.has_pending() {
            return Err("Another safety confirmation is pending — nothing was restarted.".into());
        }
        let handle = slot
            .arm(ConfirmationOwner::Bridge, paintade_core::unix_now(), None)
            .ok_or_else(|| "The safety confirmation could not be requested.".to_string())?;
        let handle_text = handle.id.to_string();
        drop(slot);
        let question = format!(
            "This would restart the {} agent — its terminal session is replaced. Should I restart it?",
            card.name
        );
        self.inner
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .replace((
                handle_text.clone(),
                PendingAction::Restart {
                    agent_id: card.id.clone(),
                },
            ));
        self.schedule_confirmation_expiry();
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            let _ = app.emit(
                EVENT_CONFIRMATION,
                ConfirmationQuestion {
                    handle: handle_text.clone(),
                    text: question.clone(),
                    target: Some(card.name.clone()),
                    ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
                },
            );
        }
        self.voice_notify(format!("{} needs your attention", card.name));
        Ok(RestartGate::Armed(CommandResult {
            status: "confirmation".into(),
            message: question.clone(),
            message_id: None,
            confirmation: Some(ConfirmationQuestion {
                handle: handle_text,
                text: question,
                target: Some(card.name),
                ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
            }),
        }))
    }

    /// The ungated half of `restart_agent` — also the confirm-yes path
    /// for an armed `PendingAction::Restart`.
    fn restart_agent_now(&self, app: &AppHandle, id: &str) -> Result<CommandResult, String> {
        let card = self.resolve_target(id).map_err(peer_error_text)?;
        let provider = card.provider.clone();
        let name = card.name.clone();
        let workspace = card.workspace.clone();
        let frame = card.frame;
        // A delegated agent keeps its spawn depth across the respawn —
        // resetting it would let a deep chain regrow past the ceiling.
        let depth = self
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&card.id)
            .map(|agent| agent.depth)
            .unwrap_or(0);
        self.close_agent_inner(&card.id, false)?;
        self.spawn_card_with_context(
            app.clone(),
            provider,
            Some(name.clone()),
            None,
            None,
            Some(card.id.clone()),
            Some(frame),
            // The workspace is already the (possibly worktree) checkout
            // — `worktree` must not re-prepare it into a second layer.
            WorkspaceBinding::Exact(workspace),
            false,
            depth,
            MessageOrigin::User,
        )
        .map_err(|error| {
            let detail = match error {
                SpawnError::Peer(error) => peer_error_text(error),
                SpawnError::Launch(detail) => detail,
            };
            // The close already committed; surface the partial state honestly.
            self.audit("agent.restart_failed", "user", &name, "error", &detail);
            detail
        })?;
        self.audit("agent.restarted", "user", &name, "ok", "");
        self.voice_notify(format!("{name} restarted"));
        Ok(CommandResult {
            status: "restarted".into(),
            message: format!("{name} restarted — a new session is starting."),
            message_id: None,
            confirmation: None,
        })
    }

    /// `all: <body>` — a user task fanned out to every open provider card.
    /// Plain terminals are skipped (a shell cannot act on a task). The
    /// shared confirmation slot arms once for the whole fanout, never
    /// once per agent.
    pub fn broadcast_user(&self, text: &str) -> Result<CommandResult, PeerError> {
        self.expire_confirmation();
        let targets: Vec<AgentCard> = self
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .filter(|agent| agent.card.provider != "terminal")
            .map(|agent| agent.card.clone())
            .collect();
        if targets.is_empty() {
            return Err(PeerError::NotFound);
        }
        let origin = MessageOrigin::User;
        let mut messages = Vec::with_capacity(targets.len());
        for card in &targets {
            messages.push(paintade_core::prepare_message(
                MessageTarget {
                    id: &card.id,
                    name: &card.name,
                    provider: &card.provider,
                },
                text,
                None,
                None,
                &origin,
            )?);
        }
        let config = self
            .inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if requires_confirmation_for_user_mutation(text, &config.confirm_mode, config.bypasses()) {
            return self.arm_broadcast(messages, text);
        }
        let (delivered, failed) = self.deliver_broadcast(messages);
        Ok(CommandResult {
            status: if failed.is_empty() {
                "delivered".into()
            } else {
                "partial".into()
            },
            message: broadcast_report(delivered, &failed),
            message_id: None,
            confirmation: None,
        })
    }

    /// Delivers each message; per-card failures are collected, not fatal —
    /// a broadcast must not abort halfway because one provider's terminal
    /// rejected the write.
    fn deliver_broadcast(&self, messages: Vec<PeerMessage>) -> (usize, Vec<String>) {
        let mut delivered = 0usize;
        let mut failed = Vec::new();
        for message in messages {
            let name = message.target_name.clone();
            match self.deliver_message(message) {
                Ok(_) => delivered += 1,
                Err(_) => failed.push(name),
            }
        }
        (delivered, failed)
    }

    /// `arm_send` parity for the fanout: one armed slot carries the whole
    /// batch so a yes/no answers every card at once.
    fn arm_broadcast(
        &self,
        messages: Vec<PeerMessage>,
        text: &str,
    ) -> Result<CommandResult, PeerError> {
        let mut slot = self
            .inner
            .confirmation
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if slot.has_pending() {
            return Err(PeerError::Conflict(
                "Another safety confirmation is pending — nothing was sent.".into(),
            ));
        }
        let handle = slot
            .arm(ConfirmationOwner::Bridge, paintade_core::unix_now(), None)
            .ok_or(PeerError::Persistence)?;
        let handle_text = handle.id.to_string();
        self.inner
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .replace((
                handle_text.clone(),
                PendingAction::Broadcast {
                    messages: messages.clone(),
                },
            ));
        drop(slot);
        self.schedule_confirmation_expiry();
        for message in &messages {
            self.project_task_status(
                &message.target_agent_id,
                "TASK · CREATED",
                "Task is waiting for safety confirmation",
            );
        }
        let question = format!(
            "This would send «{}» to {} agents. Should I send it?",
            text,
            messages.len()
        );
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            let _ = app.emit(
                EVENT_CONFIRMATION,
                ConfirmationQuestion {
                    handle: handle_text.clone(),
                    text: question.clone(),
                    target: None,
                    ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
                },
            );
        }
        self.voice_notify("Broadcast needs your attention".to_string());
        Ok(CommandResult {
            status: "confirmation".into(),
            message: question.clone(),
            message_id: None,
            confirmation: Some(ConfirmationQuestion {
                handle: handle_text,
                text: question,
                target: None,
                ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
            }),
        })
    }

    /// `rename <name> to <new>` — display-name change on a live card.
    /// Peer addressing resolves at send time, so the rename takes effect
    /// immediately for user sends and agent inbox targeting alike; the
    /// bridge identity keeps its token and only swaps the name.
    pub fn rename_agent(&self, id: &str, name: &str) -> Result<CommandResult, String> {
        let name = name.trim();
        if name.is_empty() || name.chars().count() > paintade_core::MAX_AGENT_NAME_LENGTH {
            return Err(format!(
                "The name must be 1-{} characters.",
                paintade_core::MAX_AGENT_NAME_LENGTH
            ));
        }
        // `resolve_target` accepts an id or a display name — the map ops
        // below must key on the resolved id, not the caller's string.
        let card = self.resolve_target(id).map_err(peer_error_text)?;
        let previous = {
            let mut agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            if agents.values().any(|agent| {
                agent.card.id != card.id
                    && paintade_core::display_names_equal(&agent.card.name, name)
            }) {
                return Err(format!("{name} is already in use by another card."));
            }
            let Some(agent) = agents.get_mut(&card.id) else {
                return Err("Agent is not open.".to_string());
            };
            let previous = agent.card.name.clone();
            agent.card.name = name.to_string();
            previous
        };
        if self.save_layout().is_err() {
            // The persist-first rule applies to renames too: restore the
            // in-memory name so map and store never diverge.
            if let Some(agent) = self
                .inner
                .agents
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get_mut(&card.id)
            {
                agent.card.name = previous;
            }
            return Err("The rename could not be saved safely.".to_string());
        }
        self.inner
            .bridge_registry
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .rename(&card.id, name);
        self.audit("agent.renamed", "user", name, "ok", "");
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        Ok(CommandResult {
            status: "renamed".into(),
            message: format!("Renamed to {name}."),
            message_id: None,
            confirmation: None,
        })
    }

    pub fn projects(&self) -> Result<Vec<Project>, String> {
        let projects = host_block_on(&self.inner.runtime, self.inner.store.load_projects())
            .map_err(|_| "Projects could not be loaded.".to_string())?;
        *self
            .inner
            .projects_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = projects.clone();
        Ok(projects)
    }

    pub fn create_project(&self, name: &str) -> Result<Project, String> {
        let base = PathResolver::from_process().projects_base();
        let (folder_name, path) = create_project_folder(&base, name).map_err(|error| {
            self.audit(
                "project.create_failed",
                "user",
                "",
                "rejected",
                error.audit_detail(),
            );
            error.feedback_message().to_string()
        })?;
        let project = Project {
            id: Uuid::new_v4().to_string(),
            name: folder_name,
            path: path.to_string_lossy().into_owned(),
        };
        if !host_block_on(&self.inner.runtime, self.inner.store.add_project(&project)) {
            remove_newly_created_project_folder(&path);
            self.audit(
                "project.create_failed",
                "user",
                "",
                "persistence",
                "project-registry",
            );
            return Err("The project could not be registered safely.".into());
        }
        self.inner
            .projects_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(project.clone());
        self.select_project(&project.id)?;
        Ok(project)
    }

    /// Adopt an existing folder as a project (Onboarding "Open project…"),
    /// mirroring the macOS `adoptProjectFolder`: canonicalize, validate,
    /// dedupe by path, then select.
    pub fn adopt_project(&self, path: &str) -> Result<Project, String> {
        let (name, resolved) = adopt_project_folder(Path::new(path)).map_err(|error| {
            self.audit(
                "project.open_failed",
                "user",
                "",
                "rejected",
                error.audit_detail(),
            );
            error.feedback_message().to_string()
        })?;
        let resolved_string = resolved.to_string_lossy().into_owned();
        if let Some(existing) = self
            .projects()?
            .into_iter()
            .find(|project| project.path.eq_ignore_ascii_case(&resolved_string))
        {
            self.select_project(&existing.id)?;
            return Ok(existing);
        }
        let project = Project {
            id: Uuid::new_v4().to_string(),
            name,
            path: resolved_string,
        };
        if !host_block_on(&self.inner.runtime, self.inner.store.add_project(&project)) {
            self.audit(
                "project.open_failed",
                "user",
                "",
                "persistence",
                "project-registry",
            );
            return Err("The project could not be registered safely.".into());
        }
        self.inner
            .projects_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(project.clone());
        self.select_project(&project.id)?;
        Ok(project)
    }

    /// Forget a registered project without touching its folder on disk —
    /// mirrors `WindowManager.forgetProject` ("Remove … from list").
    pub fn forget_project(&self, id: &str) -> Result<(), String> {
        let projects = self.projects()?;
        if !projects.iter().any(|project| project.id == id) {
            return Err("Project is not available.".into());
        }
        if !host_block_on(&self.inner.runtime, self.inner.store.remove_project(id)) {
            return Err("The project could not be removed safely.".into());
        }
        self.inner
            .projects_cache
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|project| project.id != id);
        if self
            .inner
            .current_project
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_deref()
            == Some(id)
        {
            *self
                .inner
                .current_project
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = None;
            // Forgetting the current page exits focus mode so a hidden,
            // project-scoped card cannot keep the spotlight (Swift parity).
            *self
                .inner
                .focused_agent
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = None;
            *self
                .inner
                .focused_browser
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = None;
        }
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        self.refresh_menu();
        Ok(())
    }

    pub fn select_project(&self, id: &str) -> Result<(), String> {
        let projects = self.projects()?;
        if !id.is_empty() && !projects.iter().any(|project| project.id == id) {
            return Err("Project is not available.".into());
        }
        if id.is_empty() {
            host_block_on(
                &self.inner.runtime,
                self.inner.store.delete_meta("current_project"),
            )
            .map_err(|_| "Project selection could not be saved.".to_string())?;
            *self
                .inner
                .current_project
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = None;
        } else {
            host_block_on(
                &self.inner.runtime,
                self.inner.store.set_meta("current_project", id),
            )
            .map_err(|_| "Project selection could not be saved.".to_string())?;
            *self
                .inner
                .current_project
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = Some(id.to_string());
        }
        *self
            .inner
            .focused_agent
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        *self
            .inner
            .focused_browser
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        self.auto_arrange();
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        // Swift `applyProject` parity: only a real project page announces
        // itself — switching back to the default page stays silent.
        if let Some(project) = projects.iter().find(|project| project.id == id) {
            self.voice_notify(format!(
                "Project {} active. This project's terminals are open.",
                project.name
            ));
        }
        self.refresh_menu();
        Ok(())
    }

    /// Swift `arrangeWindows`: internal auto-layout is a no-op while focus
    /// mode is active; only the explicit command exits focus first.
    fn auto_arrange(&self) {
        if self
            .inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .auto_arrange_mode
            != "automatic"
        {
            return;
        }
        if self
            .inner
            .focused_agent
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
            || self
                .inner
                .focused_browser
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .is_some()
        {
            return;
        }
        let _ = self.reflow();
    }

    pub fn arrange_now(&self) -> Result<(), String> {
        // Swift `arrangeWindowsNow` exits focus mode before reflowing.
        *self
            .inner
            .focused_agent
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        *self
            .inner
            .focused_browser
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        self.reflow()
    }

    fn reflow(&self) -> Result<(), String> {
        let current_workspace = self.current_workspace();
        let agent_count = self
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .filter(|agent| {
                paintade_core::ProjectWindowScope::is_visible(
                    agent.card.workspace.as_deref(),
                    current_workspace.as_deref(),
                )
            })
            .count();
        let mut browsers = self.all_browsers()?;
        let frames = paintade_core::WindowLayout::frames(
            agent_count,
            browsers.len(),
            self.arrange_canvas(),
            20.0,
        );
        {
            let mut agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            for (agent, frame) in agents
                .values_mut()
                .filter(|agent| {
                    paintade_core::ProjectWindowScope::is_visible(
                        agent.card.workspace.as_deref(),
                        current_workspace.as_deref(),
                    )
                })
                .zip(frames.iter().copied())
            {
                agent.card.frame = WorldFrame {
                    x: frame.x,
                    y: frame.y,
                    width: frame.width,
                    height: frame.height,
                };
            }
        }
        for (browser, frame) in browsers
            .iter_mut()
            .zip(frames.into_iter().skip(agent_count))
        {
            browser.x = frame.x;
            browser.y = frame.y;
            browser.width = frame.width;
            browser.height = frame.height;
        }
        {
            let mut previews = self
                .inner
                .local_previews
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            for preview in previews.iter_mut() {
                if let Some(updated) = browsers.iter().find(|b| b.id == preview.id) {
                    *preview = updated.clone();
                }
            }
        }
        let persisted: Vec<StoredBrowser> = browsers
            .into_iter()
            .filter(|browser| !browser.is_local_preview)
            .collect();
        // Reflow assigns fresh frames to every card, so the persisted list is
        // authoritative — replacing the whole vector also supersedes queued
        // drag positions.
        self.write_layout(|browsers| {
            *browsers = persisted;
            Ok(())
        })
        .map_err(|_| "Layout could not be saved.".to_string())?;
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        Ok(())
    }

    // Voice-surface helpers — the Realtime tool layer shares the same host
    // internals as typed commands and MCP so gates stay identical.

    /// `Phonetics.resolve` parity for the voice surface: exact id/name first,
    /// then Levenshtein, then a unique Kölner-code match — STT Germanizes the
    /// English callsigns ("Kino" for Keno). The peer path stays exact; only
    /// the user-facing resolver rescues misheard names.
    pub(crate) fn voice_resolve_agent(&self, target: &str) -> Option<AgentCard> {
        if let Ok(card) = self.resolve_target(target) {
            return Some(card);
        }
        let agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
        let pool: Vec<String> = agents
            .values()
            .map(|agent| agent.card.name.clone())
            .collect();
        let resolved = paintade_core::phonetics_resolve(target, &pool)?;
        agents
            .values()
            .find(|agent| agent.card.name == resolved)
            .map(|agent| agent.card.clone())
    }

    /// `GrokConfirmationGate` parity: completed user utterances may only
    /// resolve the shared slot while a confirmation is actually armed.
    pub(crate) fn voice_confirmation_pending(&self) -> bool {
        self.inner
            .confirmation
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .has_pending()
    }

    /// `spawn_card` with the structured outcome kept: voice must report
    /// `confirmationRequired` when a gated first task was parked, which the
    /// flattened `agent_spawn` command cannot see.
    pub(crate) fn voice_spawn(
        &self,
        app: &AppHandle,
        provider: String,
        name: Option<String>,
        task: Option<String>,
        conversation_id: Option<String>,
    ) -> Result<(AgentCard, bool), String> {
        let outcome = self
            .spawn_card_with_context(
                app.clone(),
                provider,
                name,
                task,
                conversation_id,
                None,
                None,
                WorkspaceBinding::CurrentPage,
                false,
                0,
                MessageOrigin::User,
            )
            .map_err(|error| match error {
                SpawnError::Peer(error) => peer_error_text(error),
                SpawnError::Launch(detail) => detail,
            })?;
        match outcome.task {
            SpawnTaskState::Idle | SpawnTaskState::Sent(_) => Ok((outcome.card, false)),
            SpawnTaskState::AwaitingConfirmation => Ok((outcome.card, true)),
            SpawnTaskState::RolledBack(_) => Err(
                "The spawn was rolled back because the initial peer message could not be stored."
                    .into(),
            ),
            SpawnTaskState::Partial(_) => Err(format!(
                "The agent is partially set up; send the message to agent ID {} instead of spawning again.",
                outcome.card.id
            )),
            SpawnTaskState::ConfirmationUnavailable(_) => Err(format!(
                "{} is starting, but the safety confirmation could not be requested; the initial task was not sent.",
                outcome.card.name
            )),
        }
    }

    /// Non-consuming unread-metadata dump for the voice inbox tool — mirrors
    /// the user-CLI surface: open-agent targets only, never bodies, and no
    /// inbox cursor moves (agents must pull their own inbox).
    pub(crate) async fn voice_unread_peer_messages(&self, limit: usize) -> Vec<PeerMessage> {
        let target_ids: Vec<String> = self
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .map(|agent| agent.card.id.clone())
            .collect();
        if target_ids.is_empty() {
            return Vec::new();
        }
        let store = self.inner.store.clone();
        let query = PeerMessageQuery {
            target_agent_ids: Some(target_ids),
            limit: Some(limit as i32),
            unread_only: true,
            newest_first: true,
            ..PeerMessageQuery::default()
        };
        self.inner
            .runtime
            .spawn(async move { store.load_peer_messages(&query).await })
            .await
            .ok()
            .and_then(|result| result.ok())
            .unwrap_or_default()
    }

    /// Shared-memory read for the voice tool — same surface contract as the
    /// bridge: reserved `paintade.*` keys (sticky/progress/pins) stay hidden
    /// so the model sees user notes, not UI machinery.
    pub(crate) async fn voice_memory_read(
        &self,
        query: Option<String>,
        limit: i32,
    ) -> Vec<PeerMemoryEntry> {
        let store = self.inner.store.clone();
        self.inner
            .runtime
            .spawn(async move {
                store
                    .query_peer_memory(&paintade_core::PeerMemoryQuery {
                        scope: Some(PeerMemoryScope::Shared),
                        query,
                        limit: Some(limit),
                        // Reserved keys must not consume the limit before
                        // the post-filter drops them.
                        exclude_reserved: true,
                        ..paintade_core::PeerMemoryQuery::default()
                    })
                    .await
            })
            .await
            .ok()
            .and_then(|result| result.ok())
            .unwrap_or_default()
            .into_iter()
            .filter(|entry| !paintade_core::is_reserved_memory_key(&entry.key))
            .collect()
    }

    /// Shared-scope write with `"user"` authorship — same shape the bridge
    /// produces for `CallerAuthority::User`, since voice acts on the user's
    /// behalf inside the same gates.
    pub(crate) async fn voice_memory_write(
        &self,
        key: String,
        value: String,
    ) -> Result<PeerMemoryEntry, String> {
        let now = paintade_core::unix_now();
        let entry = PeerMemoryEntry {
            id: format!("mem_{}", Uuid::new_v4()),
            scope: PeerMemoryScope::Shared,
            scope_id: paintade_core::SHARED_MEMORY_SCOPE_ID.to_string(),
            key,
            value,
            author_agent_id: None,
            author_name: "user".to_string(),
            created_at: now,
            updated_at: now,
        };
        let store = self.inner.store.clone();
        let saved = self
            .inner
            .runtime
            .spawn({
                let entry = entry.clone();
                async move { store.save_peer_memory(&entry).await }
            })
            .await
            .map_err(|_| "Peer state could not be stored.".to_string())?;
        if saved {
            Ok(entry)
        } else {
            Err("Peer state could not be stored.".to_string())
        }
    }

    pub fn focus_agent(&self, id: &str) -> Result<(), PeerError> {
        let card = self.resolve_target(id)?;
        *self
            .inner
            .focused_agent
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = Some(card.id);
        *self
            .inner
            .focused_browser
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        Ok(())
    }

    pub fn focus_browser(&self, id: &str) -> Result<(), PeerError> {
        let browsers = self.all_browsers().map_err(|_| PeerError::Persistence)?;
        if !browsers.iter().any(|browser| browser.id == id) {
            return Err(PeerError::NotFound);
        }
        *self
            .inner
            .focused_browser
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = Some(id.to_string());
        *self
            .inner
            .focused_agent
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        Ok(())
    }

    pub fn exit_focus(&self) {
        *self
            .inner
            .focused_agent
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        *self
            .inner
            .focused_browser
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
    }

    /// `reveal <agent>` / `open <agent> folder` — the workspace path comes
    /// from the host's own card record, so the webview never needs the
    /// broad `open_path` permission for an arbitrary filesystem location.
    pub fn reveal_workspace(&self, app: &AppHandle, id: &str) -> Result<(), String> {
        let card = self.resolve_target(id).map_err(peer_error_text)?;
        let Some(workspace) = card.workspace else {
            return Err(format!("{} has no workspace folder to reveal.", card.name));
        };
        app.opener()
            .open_path(workspace, None::<String>)
            .map_err(|err| format!("The workspace folder could not be opened: {err}"))
    }

    pub fn close_browser(&self, id: &str) -> Result<CommandResult, String> {
        self.expire_confirmation();
        let browser = self
            .all_browsers()?
            .into_iter()
            .find(|browser| browser.id == id)
            .ok_or_else(|| "Browser card is not open.".to_string())?;
        let config = self
            .inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if !config.bypasses() && matches!(config.confirm_mode.as_str(), "dangerous" | "always") {
            let mut slot = self
                .inner
                .confirmation
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if slot.has_pending() {
                return Err("Another safety confirmation is pending — nothing was closed.".into());
            }
            let handle = slot
                .arm(ConfirmationOwner::Bridge, paintade_core::unix_now(), None)
                .ok_or_else(|| "The safety confirmation could not be requested.".to_string())?;
            let handle_text = handle.id.to_string();
            drop(slot);
            let question = format!(
                "This would close the research card {}. Should I close it?",
                browser.title
            );
            self.inner
                .pending
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .replace((
                    handle_text.clone(),
                    PendingAction::CloseBrowser {
                        browser_id: browser.id,
                    },
                ));
            self.schedule_confirmation_expiry();
            if let Some(app) = self
                .inner
                .app
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone()
            {
                let _ = app.emit(
                    EVENT_CONFIRMATION,
                    ConfirmationQuestion {
                        handle: handle_text.clone(),
                        text: question.clone(),
                        target: Some(browser.title.clone()),
                        ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
                    },
                );
            }
            self.voice_notify(format!("{} needs your attention", browser.title));
            return Ok(CommandResult {
                status: "confirmation".into(),
                message: question.clone(),
                message_id: None,
                confirmation: Some(ConfirmationQuestion {
                    handle: handle_text,
                    text: question,
                    target: Some(browser.title),
                    ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
                }),
            });
        }
        self.close_browser_now(id)?;
        Ok(CommandResult {
            status: "closed".into(),
            message: "Browser closed.".into(),
            message_id: None,
            confirmation: None,
        })
    }

    fn close_browser_now(&self, id: &str) -> Result<(), String> {
        // Session-only previews are RAM-only: drop and done. Persisted cards
        // go through the serialized writer — a failed save leaves the card
        // untouched instead of resurrecting a zombie on next launch.
        let removed_preview = {
            let mut previews = self
                .inner
                .local_previews
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let before = previews.len();
            previews.retain(|browser| browser.id != id);
            previews.len() != before
        };
        if !removed_preview {
            self.write_layout(|browsers| {
                let before = browsers.len();
                browsers.retain(|browser| browser.id != id);
                if browsers.len() == before {
                    return Err("Browser card is not open.".to_string());
                }
                Ok(())
            })
            .map_err(|error| match error {
                LayoutWriteError::Update(message) => message,
                LayoutWriteError::Store(_) => {
                    "Browser card could not be closed safely.".to_string()
                }
            })?;
            self.inner
                .pending_browser_frames
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(id);
        }
        // The card's page view goes with it — previews never attach one.
        self.close_browser_view(id);
        if self
            .inner
            .focused_browser
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_deref()
            == Some(id)
        {
            *self
                .inner
                .focused_browser
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = None;
        }
        self.auto_arrange();
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        Ok(())
    }

    pub fn editor_open(&self, args: EditorOpenArgs) -> Result<EditorCard, String> {
        if !self.editor_cards_allowed() {
            return Err("Editor cards are disabled in Settings.".into());
        }
        // File-backed editors need a real project workspace — falling back
        // to $HOME would let the editor surface (and overwrite) arbitrary
        // existing files like `~/.zshrc` or `~/.ssh/config`. Untitled cards
        // stay workspace-free and live in memory only.
        let workspace = self.current_workspace();
        if args.path.is_some() && workspace.is_none() {
            return Err("Editor files require an active project workspace.".into());
        }
        let path = args
            .path
            .as_deref()
            .map(|raw| resolve_editor_path(Path::new(workspace.as_deref().unwrap()), raw));
        let (relative, content, title, editor_root) = match path {
            Some(Ok((root, path))) => {
                let content = fs::read_to_string(&path)
                    .map_err(|_| "The editor file could not be read.".to_string())?;
                let relative = path
                    .strip_prefix(&root)
                    .ok()
                    .map(|value| value.to_string_lossy().replace('\\', "/"));
                let title = args.title.clone().or_else(|| {
                    path.file_name()
                        .and_then(|name| name.to_str())
                        .map(str::to_owned)
                });
                (relative, content, title, Some(root))
            }
            Some(Err(error)) => return Err(error),
            None => (None, String::new(), args.title.clone(), None),
        };
        let editor = EditorCard {
            id: format!("editor_{}", Uuid::new_v4()),
            path: relative,
            title: clean(title.as_deref(), 160).unwrap_or_else(|| "Untitled editor".into()),
            content,
            frame: self.next_frame(),
        };
        self.inner
            .editors
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                editor.id.clone(),
                EditorRuntime {
                    card: editor.clone(),
                    workspace: editor_root,
                },
            );
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        Ok(editor)
    }

    fn editor_cards_allowed(&self) -> bool {
        self.inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .editor_cards_enabled
    }

    pub fn editor_write(&self, args: EditorWriteArgs) -> Result<(), String> {
        if !self.editor_cards_allowed() {
            return Err("Editor cards are disabled in Settings.".into());
        }
        if args.content.len() > 2 * 1024 * 1024 {
            return Err("The editor document is too large.".into());
        }
        let mut editors = self.inner.editors.lock().unwrap_or_else(|e| e.into_inner());
        let editor = editors
            .get_mut(&args.editor_id)
            .ok_or_else(|| "Editor card is not open.".to_string())?;
        let Some(relative) = editor.card.path.clone() else {
            editor.card.content = args.content;
            return Ok(());
        };
        // Re-validate against the workspace captured at open — the current
        // project may have changed since the card was opened.
        let Some(root) = editor.workspace.clone() else {
            return Err("The editor workspace is unavailable.".to_string());
        };
        let (_, path) = resolve_editor_path(&root, &relative)?;
        fs::write(&path, args.content.as_bytes())
            .map_err(|_| "The editor file could not be written.".to_string())?;
        editor.card.content = args.content;
        Ok(())
    }

    /// Retarget an open editor card onto another workspace file. The card
    /// keeps its frame and id — only the backing file (and title) swap.
    /// Untitled cards bind to the current workspace on first load.
    pub fn editor_load(&self, args: EditorLoadArgs) -> Result<EditorCard, String> {
        if !self.editor_cards_allowed() {
            return Err("Editor cards are disabled in Settings.".into());
        }
        let mut editors = self.inner.editors.lock().unwrap_or_else(|e| e.into_inner());
        let editor = editors
            .get_mut(&args.editor_id)
            .ok_or_else(|| "Editor card is not open.".to_string())?;
        let root = match editor.workspace.clone() {
            Some(root) => root,
            None => self
                .current_workspace()
                .map(PathBuf::from)
                .ok_or_else(|| "Editor files require an active project workspace.".to_string())?,
        };
        let (root, path) = resolve_editor_path(&root, &args.path)?;
        let content = fs::read_to_string(&path)
            .map_err(|_| "The editor file could not be read.".to_string())?;
        if content.len() > 2 * 1024 * 1024 {
            return Err("The editor document is too large.".into());
        }
        let relative = path
            .strip_prefix(&root)
            .ok()
            .map(|value| value.to_string_lossy().replace('\\', "/"));
        editor.card.path = relative;
        editor.card.title = path
            .file_name()
            .and_then(|name| name.to_str())
            .map(str::to_owned)
            .and_then(|name| clean(Some(name.as_str()), 160))
            .unwrap_or_else(|| "Untitled editor".into());
        editor.card.content = content;
        editor.workspace = Some(root);
        let card = editor.card.clone();
        drop(editors);
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        Ok(card)
    }

    pub fn editor_close(&self, id: &str) -> Result<(), String> {
        if !self.editor_cards_allowed() {
            return Err("Editor cards are disabled in Settings.".into());
        }
        self.inner
            .editors
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(id)
            .map(|_| ())
            .ok_or_else(|| "Editor card is not open.".to_string())?;
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
        Ok(())
    }

    /// Session-only editor frames still come from the host so the card joins
    /// the same drag/arrange model as agent and research cards.
    pub fn update_editor_frame(&self, id: &str, frame: WorldFrame) -> Result<(), String> {
        if !self.editor_cards_allowed() {
            return Err("Editor cards are disabled in Settings.".into());
        }
        if !frame.x.is_finite()
            || !frame.y.is_finite()
            || !frame.width.is_finite()
            || !frame.height.is_finite()
            || frame.width < 320.0
            || frame.height < 220.0
        {
            return Err("Layout frame is invalid.".into());
        }
        let mut editors = self.inner.editors.lock().unwrap_or_else(|e| e.into_inner());
        let Some(editor) = editors.get_mut(id) else {
            return Err("Editor card is not open.".into());
        };
        editor.card.frame = frame;
        Ok(())
    }

    /// The in-memory move lands immediately; the SQLite write is debounced
    /// (`PersistenceCoordinator.scheduleSave` parity) so pointermove drags
    /// do not drive a full layout transaction per event. Agent frames match
    /// the frontend `MIN_CARD_SIZE` floor.
    pub fn update_frame(&self, id: &str, frame: WorldFrame) -> Result<(), String> {
        if !frame.x.is_finite()
            || !frame.y.is_finite()
            || !frame.width.is_finite()
            || !frame.height.is_finite()
            || frame.width < 380.0
            || frame.height < 260.0
        {
            return Err("Layout frame is invalid.".into());
        }
        let mut agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
        // A stale id is a no-op, same as `update_browser_frame`: an unmounting
        // card can emit a final frame update after its map entry is already
        // gone, and that must not surface as a user-visible failure.
        let Some(agent) = agents.get_mut(id) else {
            return Ok(());
        };
        agent.card.frame = frame;
        drop(agents);
        self.schedule_layout_save();
        Ok(())
    }

    /// Same debounce as `update_frame`: session-only previews update in
    /// memory and never persist; research cards queue the frame for the next
    /// scheduled layout write instead of loading+rewriting `browser_cards`
    /// on every pointermove.
    pub fn update_browser_frame(&self, id: &str, frame: WorldFrame) -> Result<(), String> {
        if !frame.x.is_finite()
            || !frame.y.is_finite()
            || !frame.width.is_finite()
            || !frame.height.is_finite()
            || frame.width < 220.0
            || frame.height < 140.0
        {
            return Err("Layout frame is invalid.".into());
        }
        {
            let mut previews = self
                .inner
                .local_previews
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if let Some(preview) = previews.iter_mut().find(|browser| browser.id == id) {
                preview.x = frame.x;
                preview.y = frame.y;
                preview.width = frame.width;
                preview.height = frame.height;
                return Ok(());
            }
        }
        // A stale id is a no-op: the queued frame is dropped by the next
        // save or by `close_browser_now` because it never matches a row.
        self.inner
            .pending_browser_frames
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id.to_string(), frame);
        self.schedule_layout_save();
        Ok(())
    }

    /// The main webview's origin (`tauri://localhost`, `http://tauri.localhost`
    /// or the dev-server URL). A remote page that reaches it — by direct
    /// navigation or a redirect that skips `on_navigation` — would come back
    /// with local IPC privileges, so every browser-page gate compares against
    /// it. `None` (lookup failure) keeps the other checks active.
    fn app_origin(&self, app: &AppHandle) -> Option<String> {
        app.get_webview("main")
            .and_then(|webview| webview.url().ok())
            .map(|url| url.origin().ascii_serialization())
    }

    /// Attach-or-move the in-app page view for a persisted research card
    /// (WKWebView-card parity). `frame` is the card's content rect in
    /// logical window coordinates — the frontend owns the chrome offsets.
    /// The view is created lazily on first mount and only ever loads
    /// http/https pages; remote origins match no IPC capability, so page
    /// content cannot reach host commands.
    pub fn browser_view_sync(
        &self,
        app: &AppHandle,
        browser_id: &str,
        frame: WorldFrame,
    ) -> Result<(), String> {
        if !frame.x.is_finite()
            || !frame.y.is_finite()
            || !frame.width.is_finite()
            || !frame.height.is_finite()
        {
            return Err("Browser view frame is invalid.".into());
        }
        // A collapsed content area keeps its view but stays hidden — the
        // card's minimum size should prevent this, so treat it as a hide.
        if frame.width < 8.0 || frame.height < 8.0 {
            return self.browser_view_hide(browser_id);
        }
        if let Some(view) = self
            .inner
            .browser_views
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(browser_id)
            .cloned()
        {
            view.set_position(LogicalPosition::new(frame.x, frame.y))
                .map_err(|_| "Browser view could not be moved.".to_string())?;
            view.set_size(LogicalSize::new(frame.width, frame.height))
                .map_err(|_| "Browser view could not be resized.".to_string())?;
            let _ = view.show();
            return Ok(());
        }
        // First attach: only a persisted external research card may get a
        // view — local previews stay in the sandboxed iframe, and a stale
        // or forged id has no card to render.
        let browsers = self.all_browsers()?;
        let Some(card) = browsers
            .iter()
            .find(|card| card.id == browser_id && !card.is_local_preview)
        else {
            return Err("Browser card is not open.".into());
        };
        let url = Url::parse(&card.url).map_err(|_| "The stored page is invalid.".to_string())?;
        let app_origin = self.app_origin(app);
        if !browser_page_allowed(&url, app_origin.as_deref()) {
            return Err("Only http/https addresses are allowed.".into());
        }
        let window = app
            .get_window("main")
            .ok_or_else(|| "The main window is unavailable.".to_string())?;
        let host = self.clone();
        let card_id = browser_id.to_string();
        let nav_origin = app_origin.clone();
        let load_origin = app_origin.clone();
        let view = window
            .add_child(
                WebviewBuilder::new(
                    format!("browser-{browser_id}"),
                    tauri::WebviewUrl::External(url),
                )
                // decidePolicyFor parity: web URLs only — file:, mailto:,
                // custom schemes and the app's own origin never leave the
                // card. `about:blank` stays reachable so a redirect that
                // slipped past this delegate can still be blanked below.
                .on_navigation(move |url| {
                    url.as_str() == "about:blank"
                        || browser_page_allowed(url, nav_origin.as_deref())
                })
                // window.open/target=_blank is denied, like the reference
                // WKWebView without a createWebView delegate.
                .on_new_window(|_, _| NewWindowResponse::Deny)
                // Redirects bypass `decidePolicyForNavigationAction`, so a
                // committed navigation is re-checked here and blanked when
                // it lands somewhere the navigation gate would have refused.
                // A committed page load becomes the card's stored URL
                // (`currentURL` persistence parity); the write is handed to
                // a thread so the webview callback never blocks on the
                // layout writer.
                .on_page_load(move |view, payload| {
                    let url = payload.url();
                    match payload.event() {
                        PageLoadEvent::Started => {
                            if url.as_str() != "about:blank"
                                && !browser_page_allowed(url, load_origin.as_deref())
                            {
                                let _ = view.navigate(Url::parse("about:blank").unwrap());
                            }
                        }
                        PageLoadEvent::Finished => {
                            if browser_page_allowed(url, load_origin.as_deref()) {
                                let host = host.clone();
                                let card_id = card_id.clone();
                                let url = url.as_str().to_string();
                                std::thread::spawn(move || host.note_browser_url(&card_id, &url));
                            }
                        }
                    }
                })
                // A dropped file must not turn the card into a file reader.
                .disable_drag_drop_handler(),
                LogicalPosition::new(frame.x, frame.y),
                LogicalSize::new(frame.width, frame.height),
            )
            .map_err(|_| "The in-app browser could not be opened.".to_string())?;
        self.inner
            .browser_views
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(browser_id.to_string(), view);
        // A close that raced the attach missed the map — verify the card is
        // still open and tear the orphaned view down rather than leaving a
        // floating page behind. A store hiccup closes conservatively; the
        // next card render re-attaches once the read succeeds.
        let still_open = self
            .all_browsers()
            .map(|browsers| {
                browsers
                    .iter()
                    .any(|card| card.id == browser_id && !card.is_local_preview)
            })
            .unwrap_or(false);
        if !still_open {
            self.close_browser_view(browser_id);
            return Err("Browser card is not open.".into());
        }
        Ok(())
    }

    /// Card unmounted (focus-mode switch, modal overlay) — the view hides,
    /// never closes, so navigation state survives (window-hide parity).
    pub fn browser_view_hide(&self, browser_id: &str) -> Result<(), String> {
        if let Some(view) = self
            .inner
            .browser_views
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(browser_id)
            .cloned()
        {
            let _ = view.hide();
        }
        Ok(())
    }

    /// Address-bar navigation: validated http/https only. The committed
    /// URL is persisted by the page-load hook, so this stays a thin
    /// navigation call like `webView.load(URLRequest(url:))`.
    pub fn browser_view_navigate(
        &self,
        app: &AppHandle,
        browser_id: &str,
        url: &str,
    ) -> Result<(), String> {
        let trimmed = url.trim();
        let parsed = Url::parse(trimmed)
            .map_err(|_| "Only http/https addresses are allowed.".to_string())?;
        if !browser_page_allowed(&parsed, self.app_origin(app).as_deref()) {
            return Err("Only http/https addresses are allowed.".into());
        }
        let view = self
            .inner
            .browser_views
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(browser_id)
            .cloned()
            .ok_or_else(|| "Browser view is not open.".to_string())?;
        view.navigate(parsed)
            .map_err(|_| "The page could not be opened.".to_string())
    }

    /// `goBack`/`goForward` parity — history is the page view's own state.
    pub fn browser_view_history(&self, browser_id: &str, delta: i32) -> Result<(), String> {
        let view = self
            .inner
            .browser_views
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(browser_id)
            .cloned()
            .ok_or_else(|| "Browser view is not open.".to_string())?;
        let script = match delta {
            -1 => "history.back()",
            1 => "history.forward()",
            _ => return Err("Unknown browser history action.".into()),
        };
        view.eval(script)
            .map_err(|_| "History navigation failed.".to_string())
    }

    /// `reloadPage` parity.
    pub fn browser_view_reload(&self, browser_id: &str) -> Result<(), String> {
        let view = self
            .inner
            .browser_views
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(browser_id)
            .cloned()
            .ok_or_else(|| "Browser view is not open.".to_string())?;
        view.reload()
            .map_err(|_| "The page could not be reloaded.".to_string())
    }

    /// A committed navigation becomes the card's stored URL so it reopens
    /// where it was left (`currentURL` persistence parity). No-change and
    /// closed cards abort the write instead of churning the layout store.
    fn note_browser_url(&self, browser_id: &str, url: &str) {
        if !paintade_core::is_web_url(url) {
            return;
        }
        let url = url.to_string();
        let id = browser_id.to_string();
        if self
            .write_layout(
                move |browsers| match browsers.iter_mut().find(|card| card.id == id) {
                    Some(card) if card.url != url => {
                        card.url = url;
                        Ok(())
                    }
                    Some(_) => Err("Browser card already points there.".into()),
                    None => Err("Browser card is not open.".into()),
                },
            )
            .is_ok()
        {
            if let Some(app) = self
                .inner
                .app
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone()
            {
                self.emit_snapshot(&app);
            }
        }
    }

    /// Card removal tears the view down; hiding is the transient path.
    fn close_browser_view(&self, browser_id: &str) {
        if let Some(view) = self
            .inner
            .browser_views
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(browser_id)
        {
            let _ = view.close();
        }
    }

    /// App exit drops every child view explicitly — the window teardown
    /// would reap them anyway, but close() keeps the map honest if an
    /// Exit ever fires while the window still lives.
    pub fn close_all_browser_views(&self) {
        let views = std::mem::take(
            &mut *self
                .inner
                .browser_views
                .lock()
                .unwrap_or_else(|e| e.into_inner()),
        );
        for (_, view) in views {
            let _ = view.close();
        }
    }

    pub fn preview(
        &self,
        app: &AppHandle,
        args: PreviewArgs,
        workspace: Option<String>,
        source_name: Option<String>,
    ) -> Result<PreviewResult, String> {
        if args.url.is_some() == args.path.is_some() {
            return Err(
                "Preview requires exactly one http/https URL or a relative HTML path.".into(),
            );
        }
        if let Some(raw_url) = args.url {
            // Bridge parity with the Swift reference: `preview` accepts only
            // an already-valid http/https URL — no search coercion, no
            // scheme inference. Bare names like `out.html` are errors here,
            // not silent `https://out.html` navigations. The card renders
            // the page in-app via its own child webview.
            let trimmed = raw_url.trim();
            let parsed = Url::parse(trimmed).ok();
            if !parsed
                .as_ref()
                .map(|url| browser_page_allowed(url, self.app_origin(app).as_deref()))
                .unwrap_or(false)
            {
                return Err(
                    "Preview requires exactly one http/https URL or a relative HTML path.".into(),
                );
            }
            let url = trimmed.to_string();
            let title = clean(args.title.as_deref(), 160).unwrap_or_else(|| url.clone());
            let id = self.open_browser_card(app, &url, &title, source_name.as_deref())?;
            return Ok(PreviewResult {
                kind: "browser".into(),
                id,
                url,
                title,
            });
        }
        let relative = args
            .path
            .ok_or_else(|| "Preview path is missing.".to_string())?;
        let workspace = preview_workspace(workspace, self.current_workspace())?;
        let local = paintade_core::resolve_local_preview(&relative, Path::new(&workspace))
            .ok_or_else(|| {
                "Preview path must be a local HTML file inside the workspace.".to_string()
            })?;
        let token = Uuid::new_v4().simple().to_string();
        let url = serve_local_preview(local.file_path, token.clone())
            .map_err(|_| "Local preview could not be started.".to_string())?;
        let title = clean(args.title.as_deref(), 160).unwrap_or(relative);
        let frame = self.new_card_frame(true);
        let id = format!("preview_{}", Uuid::new_v4());
        self.inner
            .local_previews
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(StoredBrowser {
                id: id.clone(),
                url: url.clone(),
                title: title.clone(),
                source_name: source_name.clone(),
                x: frame.x,
                y: frame.y,
                width: frame.width,
                height: frame.height,
                world_x: None,
                world_y: None,
                world_width: None,
                world_height: None,
                is_local_preview: true,
            });
        self.auto_arrange();
        let result = PreviewResult {
            kind: "local".into(),
            id,
            url,
            title,
        };
        let _ = app.emit(EVENT_PREVIEW, result.clone());
        self.emit_snapshot(app);
        Ok(result)
    }

    /// Persisted research card (Swift `WindowManager.openBrowser`): validated
    /// web URL, fresh layout slot, transactional layout save, live snapshot.
    fn open_browser_card(
        &self,
        app: &AppHandle,
        url: &str,
        title: &str,
        source_name: Option<&str>,
    ) -> Result<String, String> {
        let id = format!("browser_{}", Uuid::new_v4());
        let frame = self.new_card_frame(true);
        let url_owned = url.to_string();
        let title_owned = title.to_string();
        let source_owned = source_name.map(str::to_string);
        self.write_layout(|browsers| {
            browsers.push(StoredBrowser {
                id: id.clone(),
                url: url_owned.clone(),
                title: title_owned.clone(),
                source_name: source_owned.clone(),
                x: frame.x,
                y: frame.y,
                width: frame.width,
                height: frame.height,
                world_x: None,
                world_y: None,
                world_width: None,
                world_height: None,
                is_local_preview: false,
            });
            Ok(())
        })
        .map_err(|_| "Browser card could not be saved.".to_string())?;
        self.auto_arrange();
        self.emit_snapshot(app);
        Ok(id)
    }

    /// Bridge ingress funnel — every parsed+authenticated request is audited
    /// with the RESOLVED principal (never the client-claimed agent_id), like
    /// `AppDelegate`'s `server.onRequest` wrapper on macOS.
    async fn dispatch_bridge(
        &self,
        request: Request,
        authority: CallerAuthority,
        context: DispatchContext,
    ) -> Response {
        self.expire_confirmation();
        // The token resolver is the source of truth. A claimed agent id only
        // detects a spoofing attempt; it never drives authorization.
        if let CallerAuthority::Agent(identity) = &authority {
            if let Some(claimed) = request
                .agent_id
                .as_deref()
                .map(str::trim)
                .filter(|value| !value.is_empty())
            {
                if claimed != identity.agent_id {
                    self.audit(
                        "bridge.identity-mismatch",
                        &identity.name,
                        &identity.agent_id,
                        "spoof-attempt",
                        "claimed-agent-id-mismatch",
                    );
                }
            }
            // A capability-authenticated MCP/CLI call from a card is stronger
            // evidence of readiness than terminal chrome (Swift
            // `markProviderReadyByMCP` parity) — only an actual live provider
            // could have discovered and executed the bundled helper.
            self.note_agent_ready_by_bridge(&identity.agent_id);
        }
        let action = format!("bridge.{}", request.cmd);
        let target = audit_shape(
            request
                .args
                .get("to")
                .or_else(|| request.args.get("name"))
                .or_else(|| request.args.get("id"))
                .map(String::as_str),
        );
        let source = authority.audit_name().to_string();
        let response = self
            .handle_bridge_request(request, authority, context)
            .await;
        let outcome = if response.ok {
            "ok".to_string()
        } else {
            format!(
                "error:{}",
                response
                    .error
                    .map(|code| code.as_str())
                    .unwrap_or("unknown")
            )
        };
        self.audit(&action, &source, &target, &outcome, "");
        response
    }

    /// Marks a still-starting card READY on first authenticated bridge call
    /// from its provider. `card.lifecycle` is display-only; the PTY status
    /// stream remains the authority for launch progress and failure.
    fn note_agent_ready_by_bridge(&self, agent_id: &str) {
        let mut agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
        let Some(agent) = agents.get_mut(agent_id) else {
            return;
        };
        if agent.card.provider == "terminal" {
            return;
        }
        if agent.card.lifecycle != paintade_pty::LaunchState::Created.title() {
            return;
        }
        agent.card.lifecycle = paintade_pty::LaunchState::Ready.title().into();
        agent.card.detail = "Provider is live (bridge evidence)".into();
        let name = agent.card.name.clone();
        let id = agent.card.id.clone();
        drop(agents);
        self.audit("agent.ready", &name, &id, "mcp", "tool-confirmed");
        if let Some(app) = self
            .inner
            .app
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            self.emit_snapshot(&app);
        }
    }

    async fn handle_bridge_request(
        &self,
        request: Request,
        authority: CallerAuthority,
        context: DispatchContext,
    ) -> Response {
        let command = request.command();
        match command {
            Some(paintade_bridge::Command::PeerSend) => {
                let target = request
                    .args
                    .get("to")
                    .or_else(|| request.args.get("target"))
                    .cloned()
                    .unwrap_or_default();
                let text = request
                    .args
                    .get("text")
                    .or_else(|| request.args.get("message"))
                    .cloned()
                    .unwrap_or_default();
                let result = match authority {
                    CallerAuthority::User => self.send_user(SendArgs {
                        target,
                        text,
                        conversation_id: request.args.get("conversation_id").cloned(),
                        reply_to: request.args.get("reply_to").cloned(),
                    }),
                    CallerAuthority::Agent(identity) => self.send_agent(
                        &identity.agent_id,
                        &identity.name,
                        &target,
                        &text,
                        request.args.get("conversation_id").map(String::as_str),
                        request.args.get("reply_to").map(String::as_str),
                    ),
                    CallerAuthority::None => Err(PeerError::Unauthorized),
                };
                match result {
                    Ok(value) if value.status == "confirmation" => Response::ok(
                        request.id,
                        Some("Safety confirmation requested — the peer message is created only after approval.".into()),
                        None,
                    ),
                    Ok(value) => Response::ok(
                        request.id,
                        Some(value.message),
                        value
                            .message_id
                            .map(|id| serde_json::json!({"messageID": id})),
                    ),
                    Err(error) => {
                        eprintln!("[peer] send failed: {error:?}");
                        peer_response(request.id, error)
                    }
                }
            }
            Some(paintade_bridge::Command::PeerInbox)
                if matches!(authority, CallerAuthority::Agent(_)) =>
            {
                if let CallerAuthority::Agent(identity) = authority {
                    self.agent_inbox(request, &identity.agent_id).await
                } else {
                    Response::unauthorized(request.id)
                }
            }
            Some(paintade_bridge::Command::PeerSpawn) => {
                let Some(app) = self
                    .inner
                    .app
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone()
                else {
                    return Response::unavailable(request.id, "The desktop host is not ready.");
                };
                let provider = request.args.get("provider").cloned().unwrap_or_default();
                // `validOptionalArg` parity: present-but-uncleanable spawn
                // args are rejected before a card exists — they must not
                // spawn a card and then roll it back.
                let task_raw = request.args.get("task").cloned();
                let name_raw = request.args.get("name").cloned();
                let conv_raw = request.args.get("conversation_id").cloned();
                let task = clean(task_raw.as_deref(), paintade_core::MAX_MESSAGE_LENGTH);
                let name = clean(name_raw.as_deref(), MAX_AGENT_NAME_LENGTH);
                let conversation_id = clean(
                    conv_raw.as_deref(),
                    paintade_core::MAX_CONVERSATION_ID_LENGTH,
                );
                // `worktree` is an explicit opt-in flag ("true"/"1"); a
                // delegated spawn keeps its source workspace unless the
                // caller asks for isolation.
                let worktree = request
                    .args
                    .get("worktree")
                    .is_some_and(|value| matches!(value.trim(), "true" | "1"));
                if (task_raw.is_some() && task.is_none())
                    || (name_raw.is_some() && name.is_none())
                    || (conv_raw.is_some() && conversation_id.is_none())
                {
                    return Response::fail(
                        request.id,
                        ErrorCode::InvalidArgs,
                        "Spawn optional arguments are invalid.",
                        None,
                    );
                }
                if provider.trim().eq_ignore_ascii_case("terminal") {
                    return Response::fail(
                        request.id,
                        ErrorCode::InvalidArgs,
                        "Provider is missing or unknown.",
                        None,
                    );
                }
                let result = match &authority {
                    CallerAuthority::User => self.spawn_card_with_context(
                        app.clone(),
                        provider,
                        name,
                        task,
                        conversation_id,
                        None,
                        None,
                        WorkspaceBinding::CurrentPage,
                        worktree,
                        0,
                        MessageOrigin::User,
                    ),
                    CallerAuthority::Agent(identity) => self.spawn_from_agent(
                        app.clone(),
                        identity,
                        provider,
                        name,
                        task,
                        conversation_id,
                        worktree,
                    ),
                    CallerAuthority::None => Err(SpawnError::Peer(PeerError::Unauthorized)),
                };
                // Every outcome that touched the live map refreshes the
                // snapshot — a rolled-back card disappears, a partial one
                // stays visible.
                if !matches!(result, Err(SpawnError::Peer(_))) {
                    self.emit_snapshot(&app);
                }
                match result {
                    Ok(outcome) => {
                        let mut data = agent_launch_data(&outcome.card);
                        match outcome.task {
                            SpawnTaskState::Idle => Response::ok(
                                request.id,
                                Some(format!("{} is starting.", outcome.card.name)),
                                Some(data),
                            ),
                            SpawnTaskState::Sent(message) => {
                                data["message"] = paintade_bridge::message_object(&message);
                                Response::ok(
                                    request.id,
                                    Some(format!(
                                        "{} is starting — peer delivery readiness is pending.",
                                        outcome.card.name
                                    )),
                                    Some(data),
                                )
                            }
                            SpawnTaskState::AwaitingConfirmation => Response::ok(
                                request.id,
                                Some(format!(
                                    "{} is starting — safety confirmation requested; the initial task is created only after approval.",
                                    outcome.card.name
                                )),
                                Some(data),
                            ),
                            SpawnTaskState::ConfirmationUnavailable(error) => {
                                data["state"] = "idle".into();
                                data["initialMessageError"] = peer_error_code(&error).into();
                                Response::fail(
                                    request.id,
                                    ErrorCode::Unavailable,
                                    format!(
                                        "{} is starting, but the safety confirmation could not be requested; the initial task was not sent.",
                                        outcome.card.name
                                    ),
                                    Some(data),
                                )
                            }
                            ref state @ (SpawnTaskState::RolledBack(_) | SpawnTaskState::Partial(_)) => {
                                let (rolled_back, error) = match state {
                                    SpawnTaskState::RolledBack(error) => (true, error),
                                    SpawnTaskState::Partial(error) => (false, error),
                                    _ => unreachable!(),
                                };
                                data["partial"] = (!rolled_back).into();
                                data["rolledBack"] = rolled_back.into();
                                data["initialMessageError"] = peer_error_code(error).into();
                                if !rolled_back {
                                    data["retryAgentID"] = outcome.card.id.clone().into();
                                }
                                Response::fail(
                                    request.id,
                                    if matches!(error, PeerError::NotFound) {
                                        ErrorCode::NotFound
                                    } else {
                                        ErrorCode::Unavailable
                                    },
                                    if rolled_back {
                                        "The spawn was rolled back because the initial peer message could not be stored.".to_string()
                                    } else {
                                        "The agent is partially set up; send the message to its agent ID instead of spawning again.".to_string()
                                    },
                                    Some(data),
                                )
                            }
                        }
                    }
                    Err(SpawnError::Peer(error)) => peer_response(request.id, error),
                    Err(SpawnError::Launch(_)) => Response::fail(
                        request.id,
                        ErrorCode::Unavailable,
                        "The agent could not be started.",
                        None,
                    ),
                }
            }
            Some(paintade_bridge::Command::PeerComplete) => {
                if matches!(authority, CallerAuthority::None) {
                    return Response::unauthorized(request.id);
                }
                self.complete_message(&request, &authority).await
            }
            Some(paintade_bridge::Command::MemoryWrite) => {
                self.write_memory(&request, &authority).await
            }
            Some(paintade_bridge::Command::Preview) => {
                let Some(app) = self
                    .inner
                    .app
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone()
                else {
                    return Response::unavailable(request.id, "The desktop host is not ready.");
                };
                let (workspace, source_name) = match &authority {
                    CallerAuthority::Agent(identity) => {
                        let agents = self.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
                        let card = agents.get(&identity.agent_id);
                        (
                            card.and_then(|agent| agent.card.workspace.clone()),
                            card.map(|agent| agent.card.name.clone()),
                        )
                    }
                    CallerAuthority::User => (self.current_workspace(), None),
                    CallerAuthority::None => return Response::unauthorized(request.id),
                };
                let result = self.preview(
                    &app,
                    PreviewArgs {
                        url: request.args.get("url").cloned(),
                        path: request.args.get("path").cloned(),
                        title: request.args.get("title").cloned(),
                    },
                    workspace,
                    source_name,
                );
                match result {
                    Ok(value) => Response::ok(
                        request.id,
                        Some("Preview opened.".into()),
                        serde_json::to_value(value).ok(),
                    ),
                    Err(error) => Response::fail(request.id, ErrorCode::InvalidArgs, error, None),
                }
            }
            Some(paintade_bridge::Command::Focus) => {
                if matches!(authority, CallerAuthority::None) {
                    return Response::unauthorized(request.id);
                }
                // Swift reads `name` first, then `id` — the CLI sends `name`.
                let target = request
                    .args
                    .get("name")
                    .or_else(|| request.args.get("id"))
                    .or_else(|| request.args.get("target"))
                    .map(|value| value.trim().to_string())
                    .unwrap_or_default();
                if target.is_empty() || target.eq_ignore_ascii_case("exit") {
                    self.exit_focus();
                    return Response::ok(request.id, Some("Focus cleared.".into()), None);
                }
                match self.resolve_target(&target) {
                    Ok(card) => {
                        return match self.focus_agent(&card.id) {
                            Ok(()) => Response::ok(
                                request.id,
                                Some(format!("{} is focused.", card.name)),
                                None,
                            ),
                            Err(error) => peer_response(request.id, error),
                        };
                    }
                    // A store failure is not proof the card is missing.
                    Err(PeerError::Persistence) => {
                        return Response::unavailable(
                            request.id,
                            "The workspace could not be loaded.",
                        );
                    }
                    Err(_) => {}
                }
                // A store failure is not proof the card is missing — report
                // it as persistence, not `notFound`.
                let browsers = match self.all_browsers() {
                    Ok(browsers) => browsers,
                    Err(_) => {
                        return Response::unavailable(
                            request.id,
                            "Browser cards could not be loaded.",
                        )
                    }
                };
                match browsers.into_iter().find(|browser| {
                    browser.id == target
                        || paintade_core::display_names_equal(&browser.title, &target)
                }) {
                    Some(browser) => match self.focus_browser(&browser.id) {
                        Ok(()) => Response::ok(
                            request.id,
                            Some(format!("{} is focused.", browser.title)),
                            None,
                        ),
                        Err(error) => peer_response(request.id, error),
                    },
                    None => Response::fail(
                        request.id,
                        ErrorCode::NotFound,
                        format!("No agent or browser card named {target} was found."),
                        None,
                    ),
                }
            }
            Some(paintade_bridge::Command::Browser) => {
                if matches!(authority, CallerAuthority::None) {
                    return Response::unauthorized(request.id);
                }
                if !request.args.contains_key("action") {
                    // Swift contract: `browser` opens a research card — strict
                    // http/https validation (no search coercion on the bridge),
                    // google.com default, source attribution for agent callers.
                    let Some(app) = self
                        .inner
                        .app
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .clone()
                    else {
                        return Response::unavailable(request.id, "The desktop host is not ready.");
                    };
                    let raw = request
                        .args
                        .get("url")
                        .map(|value| value.trim())
                        .filter(|value| !value.is_empty());
                    let url = match raw {
                        Some(value)
                            if Url::parse(value)
                                .map(|url| {
                                    browser_page_allowed(&url, self.app_origin(&app).as_deref())
                                })
                                .unwrap_or(false) =>
                        {
                            value.to_string()
                        }
                        Some(_) => {
                            return Response::fail(
                                request.id,
                                ErrorCode::InvalidArgs,
                                "Only http/https addresses are allowed.",
                                None,
                            );
                        }
                        None => "https://www.google.com".to_string(),
                    };
                    let source_name = match &authority {
                        CallerAuthority::Agent(identity) => self
                            .inner
                            .agents
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .get(&identity.agent_id)
                            .map(|agent| agent.card.name.clone()),
                        _ => None,
                    };
                    // The card renders the page in-app via its child
                    // webview — same path as `preview` with a remote URL.
                    let title = request
                        .args
                        .get("title")
                        .and_then(|value| clean(Some(value.as_str()), 160))
                        .unwrap_or_else(|| url.clone());
                    return match self.open_browser_card(&app, &url, &title, source_name.as_deref())
                    {
                        Ok(id) => Response::ok(
                            request.id,
                            Some("Browser card opened.".into()),
                            Some(serde_json::json!({ "browserID": id, "url": url })),
                        ),
                        Err(error) => {
                            Response::fail(request.id, ErrorCode::Unavailable, error, None)
                        }
                    };
                }
                let action = request
                    .args
                    .get("action")
                    .map(String::as_str)
                    .unwrap_or("list");
                match action {
                    "list" => match self.all_browsers() {
                        Ok(browsers) => Response::ok(
                            request.id,
                            Some(format!("{} browser card(s) open.", browsers.len())),
                            serde_json::to_value(browsers).ok(),
                        ),
                        Err(_) => {
                            Response::unavailable(request.id, "Browser cards could not be loaded.")
                        }
                    },
                    "focus" => {
                        let target = request
                            .args
                            .get("id")
                            .or_else(|| request.args.get("target"))
                            .cloned()
                            .unwrap_or_default();
                        match self.focus_browser(&target) {
                            Ok(()) => {
                                Response::ok(request.id, Some("Browser focused.".into()), None)
                            }
                            Err(error) => peer_response(request.id, error),
                        }
                    }
                    "close" => {
                        let target = request
                            .args
                            .get("id")
                            .or_else(|| request.args.get("target"))
                            .cloned()
                            .unwrap_or_default();
                        match self.close_browser(&target) {
                            Ok(value) if value.status == "confirmation" => Response::fail(
                                request.id,
                                ErrorCode::Conflict,
                                value.message,
                                serde_json::to_value(value.confirmation).ok(),
                            ),
                            Ok(value) => Response::ok(request.id, Some(value.message), None),
                            Err(error) => {
                                let code = if error.contains("confirmation")
                                    || error.contains("pending")
                                {
                                    ErrorCode::Conflict
                                } else {
                                    ErrorCode::NotFound
                                };
                                Response::fail(request.id, code, error, None)
                            }
                        }
                    }
                    _ => Response::fail(
                        request.id,
                        ErrorCode::InvalidArgs,
                        "Browser action is invalid.",
                        None,
                    ),
                }
            }
            _ => {
                let snapshots = self.bridge_snapshots();
                context.set_agents(snapshots);
                dispatch(&request, authority, &context).await
            }
        }
    }

    fn bridge_snapshots(&self) -> Vec<BridgeAgentSnapshot> {
        self.inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            // Plain terminals are not peer agents — they carry no bridge
            // identity and cannot be send targets.
            .filter(|agent| agent.card.provider != "terminal")
            .map(|agent| BridgeAgentSnapshot {
                id: agent.card.id.clone(),
                name: agent.card.name.clone(),
                provider: agent.card.provider.clone(),
                state: agent.card.lifecycle.clone(),
                capability: agent.card.capability.clone(),
                orchestrator: false,
                workspace: agent.card.workspace.clone(),
                failure_kind: None,
                failure_reason: None,
            })
            .collect()
    }

    fn send_agent(
        &self,
        sender_id: &str,
        sender_name: &str,
        target: &str,
        body: &str,
        thread: Option<&str>,
        reply: Option<&str>,
    ) -> Result<CommandResult, PeerError> {
        let card = self.resolve_target(target)?;
        if card.provider == "terminal" {
            return Err(PeerError::InvalidArgs(
                "The peer target must be an agent card.".into(),
            ));
        }
        let message = paintade_core::prepare_message(
            MessageTarget {
                id: &card.id,
                name: &card.name,
                provider: &card.provider,
            },
            body,
            thread,
            reply,
            &MessageOrigin::Agent {
                id: sender_id.into(),
                name: sender_name.into(),
            },
        )?;
        let delivered = self.deliver_message(message)?;
        Ok(CommandResult {
            status: delivered.status.as_str().into(),
            message: "Peer message queued.".into(),
            message_id: Some(delivered.id),
            confirmation: None,
        })
    }

    /// `WindowManager.completePeerMessage` parity: the user may complete any
    /// workspace message; an agent may only complete a message addressed to
    /// it, and only after the consuming `peer_inbox` pull marked it read.
    async fn complete_message(&self, request: &Request, authority: &CallerAuthority) -> Response {
        let status = match request.args.get("status").map(String::as_str) {
            Some("processing") => PeerMessageStatus::Processing,
            Some("complete") => PeerMessageStatus::Complete,
            Some("failed") => PeerMessageStatus::Failed,
            _ => {
                return Response::fail(
                    request.id.clone(),
                    ErrorCode::InvalidArgs,
                    "status must be processing, complete, or failed.",
                    None,
                )
            }
        };
        let Some(message_id) = request
            .args
            .get("id")
            .or_else(|| request.args.get("message_id"))
        else {
            return Response::fail(
                request.id.clone(),
                ErrorCode::InvalidArgs,
                "message_id is missing.",
                None,
            );
        };
        // A query failure is a persistence error, never `notFound` —
        // `PeerStoreOutcome::load_miss` keeps the two outcomes distinct.
        let message = match self.inner.store.load_peer_message(message_id).await {
            Ok(Some(message)) => message,
            Ok(None) => {
                return match PeerStoreOutcome::load_miss(self.inner.store.is_operational().await) {
                    PeerError::NotFound => Response::fail(
                        request.id.clone(),
                        ErrorCode::NotFound,
                        "Agent or message not found.",
                        None,
                    ),
                    _ => {
                        Response::unavailable(request.id.clone(), "Peer state could not be stored.")
                    }
                }
            }
            Err(_) => {
                return Response::unavailable(request.id.clone(), "Peer state could not be stored.")
            }
        };
        if let CallerAuthority::Agent(identity) = authority {
            if message.target_agent_id != identity.agent_id {
                return Response::fail(
                    request.id.clone(),
                    ErrorCode::Unauthorized,
                    "Permission denied.",
                    None,
                );
            }
            if message.inbox_read_at.is_none() {
                return Response::fail(
                    request.id.clone(),
                    ErrorCode::Conflict,
                    "Read paintade_inbox first — only the inbox pull accepts the message.",
                    None,
                );
            }
        }
        match self
            .inner
            .store
            .complete_peer_message(
                message_id,
                status,
                message.status,
                request.args.get("error").map(String::as_str),
                paintade_core::unix_now(),
            )
            .await
        {
            Ok(outcome) => {
                let updated = outcome.message;
                let (status, detail) = match updated.status {
                    PeerMessageStatus::Complete => ("TASK · COMPLETE", "Peer task completed"),
                    PeerMessageStatus::Failed => ("TASK · ERROR", "Peer task failed"),
                    _ => ("TASK · IN PROGRESS", "Peer task is in progress"),
                };
                self.project_task_status(&updated.target_agent_id, status, detail);
                // Only a call whose guarded write actually ran may pass its
                // observed prior status: a converged CAS miss means a
                // concurrent completer already landed the transition, so
                // this row is re-broadcast silently (`prior = None`)
                // instead of double-announcing with the stale load.
                self.emit_peer_message(
                    &updated,
                    if outcome.applied {
                        Some(message.status)
                    } else {
                        None
                    },
                );
                Response::ok(
                    request.id.clone(),
                    Some(format!("Message is {}.", updated.status.as_str())),
                    Some(paintade_bridge::message_object(&updated)),
                )
            }
            Err(PeerError::Conflict(text)) => {
                Response::fail(request.id.clone(), ErrorCode::Conflict, text, None)
            }
            Err(PeerError::NotFound) => Response::fail(
                request.id.clone(),
                ErrorCode::NotFound,
                "Agent or message not found.",
                None,
            ),
            Err(_) => Response::unavailable(request.id.clone(), "Peer state could not be stored."),
        }
    }

    async fn write_memory(&self, request: &Request, authority: &CallerAuthority) -> Response {
        // validOptionalArg parity: a present-but-uncleanable scope id is
        // rejected, and `scope_id`/`conversation_id` may not disagree — the
        // host is the trust boundary, MCP validation is only a hint.
        let scope_id = clean(
            request.args.get("scope_id").map(String::as_str),
            paintade_core::MAX_CONVERSATION_ID_LENGTH,
        );
        if request.args.contains_key("scope_id") && scope_id.is_none() {
            return Response::fail(
                request.id.clone(),
                ErrorCode::InvalidArgs,
                "Memory scope ids are invalid.",
                None,
            );
        }
        let conversation_id = clean(
            request.args.get("conversation_id").map(String::as_str),
            paintade_core::MAX_CONVERSATION_ID_LENGTH,
        );
        if request.args.contains_key("conversation_id") && conversation_id.is_none() {
            return Response::fail(
                request.id.clone(),
                ErrorCode::InvalidArgs,
                "Memory scope ids are invalid.",
                None,
            );
        }
        if let (Some(scope_id), Some(conversation_id)) = (&scope_id, &conversation_id) {
            if scope_id != conversation_id {
                return Response::fail(
                    request.id.clone(),
                    ErrorCode::InvalidArgs,
                    "scope_id and conversation_id cannot differ.",
                    None,
                );
            }
        }
        let requested_scope_id = scope_id.or(conversation_id);
        let scope = clean(request.args.get("scope").map(String::as_str), 20)
            .as_deref()
            .and_then(PeerMemoryScope::from_sql);
        let key = clean(
            request.args.get("key").map(String::as_str),
            paintade_core::MAX_KEY_LENGTH,
        );
        let value = clean(
            request.args.get("value").map(String::as_str),
            paintade_core::MAX_MEMORY_VALUE_LENGTH,
        );
        let (Some(scope), Some(key), Some(value)) = (scope, key, value) else {
            return Response::fail(
                request.id.clone(),
                ErrorCode::InvalidArgs,
                "scope, key, and value are required.",
                None,
            );
        };
        let (author_id, author_name) = match authority {
            CallerAuthority::User => (None, "user".to_string()),
            CallerAuthority::Agent(identity) => {
                (Some(identity.agent_id.clone()), identity.name.clone())
            }
            CallerAuthority::None => return Response::unauthorized(request.id.clone()),
        };
        // Scope-id resolution mirrors writePeerMemory: shared is pinned to
        // "workspace", thread requires a conversation id, and agent memory is
        // always filed under the writing agent's own id — an agent omitting
        // scope_id still lands in its own scope.
        let scope_id = match scope {
            PeerMemoryScope::Shared => paintade_core::SHARED_MEMORY_SCOPE_ID.to_string(),
            PeerMemoryScope::Thread => match requested_scope_id {
                Some(id) => id,
                None => {
                    return Response::fail(
                        request.id.clone(),
                        ErrorCode::InvalidArgs,
                        "Thread memory requires a conversation_id.",
                        None,
                    )
                }
            },
            PeerMemoryScope::Agent => match authority {
                CallerAuthority::Agent(identity) => {
                    if let Some(requested) = &requested_scope_id {
                        if requested != &identity.agent_id {
                            return Response::fail(
                                request.id.clone(),
                                ErrorCode::Unauthorized,
                                "Agents may write only their own agent memory.",
                                None,
                            );
                        }
                    }
                    identity.agent_id.clone()
                }
                CallerAuthority::User => match requested_scope_id {
                    Some(id) => id,
                    None => {
                        return Response::fail(
                            request.id.clone(),
                            ErrorCode::InvalidArgs,
                            "Agent memory requires an agent_id.",
                            None,
                        )
                    }
                },
                CallerAuthority::None => unreachable!("unauthorized returned above"),
            },
        };
        let now = paintade_core::unix_now();
        let entry = PeerMemoryEntry {
            id: format!("mem_{}", Uuid::new_v4()),
            scope,
            scope_id,
            key,
            value,
            author_agent_id: author_id,
            author_name,
            created_at: now,
            updated_at: now,
        };
        if self.inner.store.save_peer_memory(&entry).await {
            Response::ok(
                request.id.clone(),
                Some("Memory stored.".into()),
                Some(paintade_bridge::memory_object(&entry)),
            )
        } else {
            Response::unavailable(request.id.clone(), "Peer state could not be stored.")
        }
    }

    async fn agent_inbox(&self, request: Request, id: &str) -> Response {
        let limit = request
            .args
            .get("limit")
            .and_then(|v| v.parse().ok())
            .unwrap_or(20)
            .clamp(1, 50);
        // Read before consuming: only the prefix that fits the wire budget
        // is marked read. A pull that marked everything first would lose the
        // remainder the moment the response exceeded the bridge size limit.
        let candidates = match self
            .inner
            .store
            .load_peer_messages(&PeerMessageQuery {
                target_agent_id: Some(id.to_string()),
                limit: Some(limit),
                unread_only: true,
                non_terminal_only: true,
                // Agent pulls only consume peer rows — a queued user task
                // belongs to the terminal-delivery path, and listing it here
                // would let the pull mark it read before the body is written.
                agent_origin_only: true,
                ..PeerMessageQuery::default()
            })
            .await
        {
            Ok(messages) => messages,
            Err(_) => return Response::unavailable(request.id, "Peer state could not be stored."),
        };
        let mut objects: Vec<Value> = candidates
            .iter()
            .map(paintade_bridge::message_object)
            .collect();
        objects.truncate(fitting_prefix_len(&objects, MAXIMUM_RESPONSE_PAYLOAD_BYTES));
        if objects.is_empty() && !candidates.is_empty() {
            // Unreachable at current limits (a max-size message is ~72 KiB
            // escaped); if the bounds ever change this must fail closed —
            // consuming rows that cannot be encoded would lose them.
            return Response::unavailable(
                request.id,
                "The inbox response exceeds the bridge size limit.",
            );
        }
        let ids: Vec<String> = candidates[..objects.len()]
            .iter()
            .map(|message| message.id.clone())
            .collect();
        let pulled = match self.inner.store.mark_peer_inbox_read(id, &ids).await {
            Ok(messages) => messages,
            Err(_) => return Response::unavailable(request.id, "Peer state could not be stored."),
        };
        if !pulled.is_empty() {
            self.project_task_status(
                id,
                "TASK · DELIVERED",
                "Peer task is available in the inbox",
            );
            for message in &pulled {
                // Pulled rows are delivered at most — never terminal — so
                // this emit is a plain status update, not an announce.
                self.emit_peer_message(message, None);
            }
        }
        // Peek one unread row so a remainder — budget-truncated or beyond
        // `limit` — is reported. On a failed peek, hint anyway: a needless
        // extra pull is cheaper than a silently stalled backlog.
        let more_remain = match self
            .inner
            .store
            .load_peer_messages(&PeerMessageQuery {
                target_agent_id: Some(id.to_string()),
                limit: Some(1),
                unread_only: true,
                non_terminal_only: true,
                agent_origin_only: true,
                ..PeerMessageQuery::default()
            })
            .await
        {
            Ok(messages) => !messages.is_empty(),
            Err(_) => true,
        };
        let message = if more_remain {
            format!(
                "{} peer message(s); more remain in the inbox — call peer_inbox again.",
                pulled.len()
            )
        } else {
            format!("{} peer message(s).", pulled.len())
        };
        Response::ok(
            request.id,
            Some(message),
            Some(Value::Array(
                pulled.iter().map(paintade_bridge::message_object).collect(),
            )),
        )
    }
}

/// Validates `raw` as a relative path inside `workspace` and returns the
/// canonical workspace root together with the canonical file path, so callers
/// can re-resolve against the captured root instead of a moved selection.
/// Validate a renderer-supplied wallpaper path and return its normalized
/// extension. The renderer picks the path, so symlinks and non-files are
/// rejected up front: the import must not copy an unrelated target into the
/// data root.
fn validate_wallpaper_source(source: &Path) -> Result<String, String> {
    let metadata = std::fs::symlink_metadata(source)
        .map_err(|_| "The image could not be read.".to_string())?;
    if metadata.file_type().is_symlink() || !metadata.is_file() {
        return Err("Choose a PNG, JPEG, WebP or GIF image.".into());
    }
    let ext = source
        .extension()
        .and_then(|value| value.to_str())
        .map(|value| value.to_ascii_lowercase())
        .unwrap_or_default();
    if matches!(ext.as_str(), "png" | "jpg" | "jpeg" | "webp" | "gif") {
        Ok(ext)
    } else {
        Err("Choose a PNG, JPEG, WebP or GIF image.".into())
    }
}

fn resolve_editor_path(workspace: &Path, raw: &str) -> Result<(PathBuf, PathBuf), String> {
    let value = raw.trim();
    if value.is_empty()
        || value.starts_with('/')
        || value.starts_with('~')
        || value.as_bytes().get(1).is_some_and(|byte| *byte == b':')
        || value.chars().any(char::is_control)
    {
        return Err("Editor paths must be relative to the workspace.".into());
    }
    let relative = Path::new(value);
    if relative
        .components()
        .any(|component| matches!(component, std::path::Component::ParentDir))
    {
        return Err("Editor paths may not leave the workspace.".into());
    }
    let root = fs::canonicalize(workspace)
        .map_err(|_| "The editor workspace is unavailable.".to_string())?;
    if !root.is_dir() {
        return Err("The editor workspace is unavailable.".into());
    }
    let candidate = root.join(relative);
    let real = fs::canonicalize(&candidate)
        .map_err(|_| "The editor file could not be found.".to_string())?;
    if !real.starts_with(&root) || !real.is_file() {
        return Err("The editor file must stay inside the workspace.".into());
    }
    Ok((root, real))
}

pub(crate) fn helper_search_dirs(app: Option<&AppHandle>) -> Vec<PathBuf> {
    let mut directories = Vec::new();
    let mut add = |path: PathBuf| {
        if path.is_dir() && !directories.iter().any(|existing| existing == &path) {
            directories.push(path);
        }
    };
    if let Some(app) = app {
        if let Ok(resource) = app.path().resource_dir() {
            add(resource.join("bin"));
            add(resource.join("resources").join("bin"));
            add(resource);
        }
    }
    if let Ok(executable) = std::env::current_exe() {
        if let Some(parent) = executable.parent() {
            add(parent.to_path_buf());
            add(parent.join("bin"));
        }
    }
    let manifest = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let repo = manifest
        .parent()
        .and_then(Path::parent)
        .and_then(Path::parent)
        .map(Path::to_path_buf);
    if let Some(repo) = repo {
        add(repo.join("target/debug"));
        add(repo.join("target/release"));
    }
    directories
}

pub(crate) fn helper_binary_exists(directory: &Path, name: &str) -> bool {
    let path = directory.join(name);
    path.is_file() || (cfg!(windows) && directory.join(format!("{name}.exe")).is_file())
}

/// Read-only PATH lookup for one provider CLI. Bundled/helper directories are
/// searched first, then the process `PATH`, then the platform fallback path —
/// Finder-launched apps often receive a minimal `PATH`.
fn provider_executable_path(command: &str, extra_dirs: &[PathBuf]) -> Option<PathBuf> {
    if command.is_empty()
        || command.contains('/')
        || command.contains('\\')
        || command.chars().any(char::is_control)
    {
        return None;
    }
    let mut directories: Vec<PathBuf> = extra_dirs.to_vec();
    if let Some(path) = std::env::var_os("PATH") {
        directories.extend(std::env::split_paths(&path));
    }
    directories.extend(std::env::split_paths(&paintade_pty::default_path()));
    for directory in directories {
        let directory = if directory.as_os_str().is_empty() {
            PathBuf::from(".")
        } else {
            directory
        };
        if let Some(found) = provider_executable_in(&directory, command) {
            return Some(found);
        }
    }
    None
}

#[cfg(not(windows))]
fn provider_executable_in(directory: &Path, command: &str) -> Option<PathBuf> {
    use std::os::unix::fs::PermissionsExt;
    let path = directory.join(command);
    let executable = path
        .metadata()
        .map(|metadata| metadata.is_file() && metadata.permissions().mode() & 0o111 != 0)
        .unwrap_or(false);
    if executable {
        Some(fs::canonicalize(&path).unwrap_or(path))
    } else {
        None
    }
}

#[cfg(windows)]
fn provider_executable_in(directory: &Path, command: &str) -> Option<PathBuf> {
    let pathext = std::env::var("PATHEXT").unwrap_or_else(|_| ".EXE;.CMD;.BAT;.COM".to_string());
    let mut names = vec![command.to_string()];
    let lowered = command.to_ascii_lowercase();
    for extension in pathext
        .split(';')
        .map(str::trim)
        .filter(|extension| !extension.is_empty())
    {
        let extension = if extension.starts_with('.') {
            extension.to_string()
        } else {
            format!(".{extension}")
        };
        if !lowered.ends_with(&extension.to_ascii_lowercase()) {
            names.push(format!("{command}{extension}"));
        }
    }
    names
        .into_iter()
        .map(|name| directory.join(name))
        .find(|path| path.is_file())
        .map(|path| fs::canonicalize(&path).unwrap_or(path))
}

/// `isMCPConfigured` parity: `native` is only true when a config file
/// registers a `paintade` server whose command resolves to THIS bundled
/// helper — a foreign `paintade` string is not evidence of a peer channel.
fn probe_native_config(
    provider: &str,
    workspace: Option<&str>,
    helper: Option<&Path>,
) -> Option<bool> {
    let Some(helper) = helper else {
        return Some(false);
    };
    let workspace = workspace.filter(|path| !path.is_empty());
    match provider {
        // Antigravity's workspace discovery file is the only verified gemini
        // surface; the lease writes exactly this location. A symlinked
        // `.agents` directory is refused like the lease itself.
        "gemini" => Some(workspace.is_some_and(|workspace| {
            let directory = Path::new(workspace).join(".agents");
            paintade_bridge::is_non_symlink_directory(&directory)
                && crate::mcp::config_points_at_helper(&directory.join("mcp_config.json"), helper)
        })),
        // Qwen Code project scope.
        "qwen" => Some(workspace.is_some_and(|workspace| {
            let directory = Path::new(workspace).join(".qwen");
            paintade_bridge::is_non_symlink_directory(&directory)
                && crate::mcp::config_points_at_helper(&directory.join("settings.json"), helper)
        })),
        // Devin CLI project scope — `.devin/mcp_config.json` next to the
        // workspace root, same merge-and-restore semantics as the lease.
        "devin" => Some(workspace.is_some_and(|workspace| {
            let directory = Path::new(workspace).join(".devin");
            paintade_bridge::is_non_symlink_directory(&directory)
                && crate::mcp::config_points_at_helper(&directory.join("mcp_config.json"), helper)
        })),
        // OpenCode has no session flag; the probe checks project files and
        // the user-level `$XDG_CONFIG_HOME/opencode` (or `~/.config`) files.
        "opencode" => {
            let mut candidates: Vec<PathBuf> = workspace
                .map(|workspace| {
                    vec![
                        Path::new(workspace).join("opencode.json"),
                        Path::new(workspace).join("opencode.jsonc"),
                    ]
                })
                .unwrap_or_default();
            let config_root = std::env::var_os("XDG_CONFIG_HOME")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .or_else(|| {
                    std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" })
                        .map(|home| PathBuf::from(home).join(".config"))
                });
            if let Some(config_root) = config_root {
                candidates.push(config_root.join("opencode").join("opencode.jsonc"));
                candidates.push(config_root.join("opencode").join("opencode.json"));
            }
            Some(
                candidates
                    .iter()
                    .any(|path| crate::mcp::jsonc_points_at_helper(path, helper)),
            )
        }
        _ => Some(false),
    }
}

/// Whether `url` may live inside a research card's page view: http/https
/// with a host, never the app's own origin (a remote page reaching
/// `tauri.localhost` or the dev URL would return with local IPC privileges)
/// and never `ipc.localhost` (the Windows IPC channel origin). Redirects
/// that skip `on_navigation` are re-checked against this on page-load.
fn browser_page_allowed(url: &Url, app_origin: Option<&str>) -> bool {
    paintade_core::is_web_url(url.as_str())
        && url.host_str() != Some("ipc.localhost")
        && app_origin
            .map(|origin| url.origin().ascii_serialization() != origin)
            .unwrap_or(true)
}

fn load_config(root: &Path) -> AppConfig {
    let path = root.join(CONFIG_FILE);
    paintade_bridge::read_restricted(&path, 64 * 1024, false)
        .and_then(|data| String::from_utf8(data).ok())
        .and_then(|data| serde_json::from_str::<AppConfig>(&data).ok())
        .filter(|config| config.validate())
        .map(AppConfig::normalized)
        .unwrap_or_default()
}

/// Swift `launchPreview` parity: a local preview resolves only inside the
/// caller's workspace or the active project. With neither present there is
/// no safe root — the request fails closed rather than widening the
/// readable scope to every `.html`/`.htm` under `$HOME` (a bridge caller
/// gets the token-gated URL back and could fetch those files directly).
fn preview_workspace(
    caller_workspace: Option<String>,
    current_workspace: Option<String>,
) -> Result<String, String> {
    caller_workspace.or(current_workspace).ok_or_else(|| {
        "The HTML preview must point to an existing .html/.htm file in the workspace.".to_string()
    })
}

fn serve_local_preview(file: PathBuf, token: String) -> std::io::Result<String> {
    let listener = TcpListener::bind(("127.0.0.1", 0))?;
    listener.set_nonblocking(true)?;
    let port = listener.local_addr()?.port();
    let thread_token = token.clone();
    std::thread::Builder::new()
        .name("paintade-preview".into())
        .spawn(move || {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10 * 60);
            while std::time::Instant::now() < deadline {
                match listener.accept() {
                    Ok((stream, _)) => {
                        let _ = serve_preview_connection(stream, &file, &thread_token);
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(std::time::Duration::from_millis(40));
                    }
                    Err(_) => break,
                }
            }
        })
        .map(|_| ())?;
    Ok(format!(
        "http://127.0.0.1:{port}/paintade-preview/{token}/index.html"
    ))
}

fn serve_preview_connection(
    mut stream: TcpStream,
    file: &Path,
    token: &str,
) -> std::io::Result<()> {
    // A connected-but-silent client must not park the accept loop for the
    // server's whole 10-minute lifetime.
    stream.set_read_timeout(Some(std::time::Duration::from_secs(10)))?;
    let mut request = [0u8; 4096];
    let size = stream.read(&mut request)?;
    let header = String::from_utf8_lossy(&request[..size]);
    let path = header
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .unwrap_or("");
    let expected = format!("/paintade-preview/{token}/index.html");
    let (status, bytes) = if path == expected {
        match fs::read(file) {
            Ok(bytes) => ("200 OK", bytes),
            Err(_) => ("404 Not Found", Vec::new()),
        }
    } else {
        ("404 Not Found", Vec::new())
    };
    // Swift loads previews via WKWebView file URLs with no CSP; the loopback
    // server keeps the token-gated origin but allows the inline style/script/
    // data-URL content local HTML files actually ship with. `connect-src`
    // and `frame-src` stay `'self'` — a preview must not become a script
    // context that can reach unrelated loopback services.
    let response = format!("HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Security-Policy: default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; frame-src 'self'; connect-src 'self'\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", bytes.len());
    stream.write_all(response.as_bytes())?;
    stream.write_all(&bytes)
}

/// `uniqueName(base)` parity: a requested name still goes through the
/// numbered-uniqueness fallback — duplicate display names would make
/// name-based peer targeting (`resolve_target`) ambiguous.
fn spawn_display_name(requested: Option<&str>, taken: &[String]) -> String {
    let (generated, _) = allocate_callsign(taken, 0);
    match clean(requested, MAX_AGENT_NAME_LENGTH) {
        Some(requested) => unique_display_name(&requested, taken),
        None => generated,
    }
}

/// The persisted `windows` projection of the live agent map — built under
/// the layout write lock so a snapshot can never be older than the write it
/// feeds.
fn windows_snapshot(agents: &HashMap<String, AgentRuntime>) -> Vec<StoredWindow> {
    agents
        .values()
        .map(|agent| StoredWindow {
            provider_id: agent.card.provider.clone(),
            name: agent.card.name.clone(),
            x: agent.card.frame.x,
            y: agent.card.frame.y,
            width: agent.card.frame.width,
            height: agent.card.frame.height,
            workspace: agent.card.workspace.clone(),
            world_x: None,
            world_y: None,
            world_width: None,
            world_height: None,
            id: Some(agent.card.id.clone()),
        })
        .collect()
}

/// `all:` fanout result line — counts plus the names that rejected the
/// write, so a partial broadcast is honest instead of silently dropped.
fn broadcast_report(delivered: usize, failed: &[String]) -> String {
    let base = format!(
        "Broadcast delivered to {delivered} agent{}.",
        if delivered == 1 { "" } else { "s" }
    );
    if failed.is_empty() {
        base
    } else {
        format!("{base} Failed: {}.", failed.join(", "))
    }
}

/// Feedback text for a finished `deliver_message` — `Queued` means the body
/// is still waiting for a provider prompt, not that it was written.
fn delivery_result_text(status: &PeerMessageStatus) -> &'static str {
    if *status == PeerMessageStatus::Queued {
        "Peer message queued for the next provider prompt."
    } else {
        "Peer message delivered."
    }
}

fn peer_error_text(error: PeerError) -> String {
    match error {
        PeerError::Unauthorized => "Permission denied.".into(),
        PeerError::InvalidArgs(text) => text,
        PeerError::NotFound => "Agent is not open.".into(),
        PeerError::Conflict(text) => text,
        PeerError::Persistence => "Peer state could not be stored.".into(),
        PeerError::Delivery(text) => text.into(),
    }
}

/// `peerErrorCode` parity — the kebab-case wire label carried in
/// `initialMessageError`.
fn peer_error_code(error: &PeerError) -> &'static str {
    match error {
        PeerError::Unauthorized => "unauthorized",
        PeerError::InvalidArgs(_) => "invalid-args",
        PeerError::NotFound => "not-found",
        PeerError::Conflict(_) => "conflict",
        PeerError::Persistence => "persistence",
        PeerError::Delivery(_) => "unavailable",
    }
}

/// `agentLaunchData` parity — the launch record inside a `peer_spawn`
/// response data object.
fn agent_launch_data(card: &AgentCard) -> Value {
    let state = match card.lifecycle.as_str() {
        "AGENT · READY" => "ready",
        "AGENT · ERROR" => "failed",
        _ => "created",
    };
    serde_json::json!({
        "agentID": card.id,
        "name": card.name,
        "provider": card.provider,
        "state": state,
        "capability": card.capability,
    })
}

fn peer_response(id: String, error: PeerError) -> Response {
    let code = match error {
        PeerError::Unauthorized => ErrorCode::Unauthorized,
        PeerError::InvalidArgs(_) => ErrorCode::InvalidArgs,
        PeerError::NotFound => ErrorCode::NotFound,
        PeerError::Conflict(_) => ErrorCode::Conflict,
        PeerError::Persistence | PeerError::Delivery(_) => ErrorCode::Unavailable,
    };
    Response::fail(id, code, peer_error_text(error), None)
}

#[tauri::command]
pub async fn workspace_snapshot(host: State<'_, DesktopHost>) -> Result<WorkspaceSnapshot, String> {
    Ok(host.snapshot())
}

#[tauri::command]
pub async fn agent_spawn(
    app: AppHandle,
    host: State<'_, DesktopHost>,
    args: SpawnArgs,
) -> Result<AgentCard, String> {
    let card = host.spawn_card(
        app.clone(),
        args.provider,
        args.name,
        args.task,
        None,
        None,
        None,
        args.worktree,
    )?;
    if let Some(handle) = host
        .inner
        .app
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
    {
        host.emit_snapshot(&handle);
    }
    Ok(card)
}

#[tauri::command]
pub async fn agent_close(
    host: State<'_, DesktopHost>,
    agent_id: String,
) -> Result<CommandResult, String> {
    host.close_agent(&agent_id)
}

#[tauri::command]
pub async fn peer_send_user(
    host: State<'_, DesktopHost>,
    args: SendArgs,
) -> Result<CommandResult, String> {
    host.send_user(args).map_err(peer_error_text)
}

#[tauri::command]
pub async fn confirm_yes(
    host: State<'_, DesktopHost>,
    handle: String,
) -> Result<CommandResult, String> {
    host.confirm(&handle, true)
}

#[tauri::command]
pub async fn confirm_no(
    host: State<'_, DesktopHost>,
    handle: String,
) -> Result<CommandResult, String> {
    host.confirm(&handle, false)
}

#[tauri::command]
pub async fn confirm_answer(
    host: State<'_, DesktopHost>,
    text: String,
) -> Result<CommandResult, String> {
    host.confirm_answer(&text)
}

#[tauri::command]
pub fn voice_status(host: State<'_, DesktopHost>) -> Value {
    use crate::voice::oauth::ConnectionState;
    let state = host.inner.voice.oauth_state();
    let kind = match &state {
        ConnectionState::Connected { .. } => "connected",
        ConnectionState::Missing => "missing",
        ConnectionState::Expired => "expired",
        ConnectionState::Invalid => "invalid",
    };
    // Key presence only — the key itself never leaves the host.
    let keys = &host.inner.voice.keys;
    serde_json::json!({
        "oauth": kind,
        "detail": state.label(),
        "realtime": host.inner.voice.realtime_running(),
        "keys": crate::voice::keys::KeyProvider::ALL
            .iter()
            .map(|provider| (provider.id().to_string(), Value::Bool(keys.has(*provider))))
            .collect::<serde_json::Map<String, Value>>(),
    })
}

/// Store an API key for a key-based voice provider. Write-only: nothing
/// ever returns the key to the webview, only `voice_status` presence flags.
#[tauri::command]
pub fn voice_key_set(
    host: State<'_, DesktopHost>,
    provider: String,
    key: String,
) -> Result<(), String> {
    let provider = crate::voice::keys::KeyProvider::parse(&provider)
        .ok_or_else(|| "Unknown voice provider.".to_string())?;
    host.inner.voice.keys.set(provider, &key)?;
    host.audit("voice.key_saved", "user", provider.id(), "ok", "");
    Ok(())
}

#[tauri::command]
pub fn voice_key_clear(host: State<'_, DesktopHost>, provider: String) -> Result<(), String> {
    let provider = crate::voice::keys::KeyProvider::parse(&provider)
        .ok_or_else(|| "Unknown voice provider.".to_string())?;
    host.inner.voice.keys.clear(provider)?;
    host.audit("voice.key_removed", "user", provider.id(), "ok", "");
    Ok(())
}

#[tauri::command]
pub async fn voice_start(app: AppHandle, host: State<'_, DesktopHost>) -> Result<(), String> {
    let config = host
        .inner
        .config
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    if !config.voice_interface_enabled {
        return Err("Voice is disabled — enable it in Settings → Voice.".into());
    }
    let owned = DesktopHost {
        inner: Arc::clone(&host.inner),
    };
    use crate::voice::realtime::RealtimeProvider;
    let provider =
        RealtimeProvider::parse(&config.realtime_provider).unwrap_or(RealtimeProvider::Grok);
    let (model, voice) = match provider {
        RealtimeProvider::Grok => (config.grok_realtime_model, config.grok_realtime_voice),
        RealtimeProvider::OpenAi => (config.openai_realtime_model, config.openai_voice),
    };
    host.inner.voice.start_realtime(
        app,
        owned,
        provider,
        model,
        voice,
        config.grok_realtime_idle_timeout_sec,
    )
}

#[tauri::command]
pub fn voice_stop(app: AppHandle, host: State<'_, DesktopHost>) {
    host.inner.voice.stop_realtime(&app);
}

/// Dictation hold start — the mic records until `voice_dictate_stop`.
/// Refuses while a Realtime session owns the microphone, same gate as
/// `voice_start` so the two voice surfaces never run concurrently.
#[tauri::command]
pub fn voice_dictate_start(host: State<'_, DesktopHost>) -> Result<(), String> {
    let config = host
        .inner
        .config
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    if !config.voice_interface_enabled {
        return Err("Voice is disabled — enable it in Settings → Voice.".into());
    }
    host.inner.voice.start_dictation()
}

/// Dictation hold release — stops the mic, uploads the clip to the chosen
/// STT backend (`sttProvider`) and returns the transcript for the webview to run through the dock intent
/// path. A release without a matching press is an empty string, not an
/// error, so a stale `voice:dictate` event cannot fail loudly.
#[tauri::command]
pub async fn voice_dictate_stop(host: State<'_, DesktopHost>) -> Result<String, String> {
    let Some(pcm) = host.inner.voice.take_dictation() else {
        return Ok(String::new());
    };
    // Keyterm bias: the recognizer's weakest spot is exactly the vocabulary
    // a dictate command needs — open agent names first, then the callsign
    // pool and provider labels (SpeechVocabulary.grokSTTKeyTerms parity).
    let mut terms: Vec<String> = {
        let agents = host.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
        agents
            .values()
            .map(|agent| agent.card.name.clone())
            .collect()
    };
    terms.extend(paintade_core::NAME_POOL.iter().map(|name| name.to_string()));
    terms.extend(
        [
            "Codex", "Claude", "Gemini", "Grok", "Qwen", "OpenCode", "Devin", "PaintADE",
        ]
        .iter()
        .map(|label| label.to_string()),
    );
    let mut seen = std::collections::HashSet::new();
    terms.retain(|term| seen.insert(term.to_lowercase()));
    let provider = host
        .inner
        .config
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .stt_provider
        .clone();
    host.inner
        .voice
        .transcribe_dictation(&provider, &pcm, &terms)
        .await
        .map_err(|error| error.to_string())
}

#[tauri::command]
pub async fn voice_speak(
    app: AppHandle,
    host: State<'_, DesktopHost>,
    text: String,
) -> Result<(), String> {
    let config = host
        .inner
        .config
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    let Some(provider) = crate::voice::tts::TtsProvider::from_engine(&config.tts_engine) else {
        return Err("Text-to-speech is off — set a TTS engine in Settings → Voice.".into());
    };
    if provider == crate::voice::tts::TtsProvider::OpenAi
        && !host
            .inner
            .voice
            .keys
            .has(crate::voice::keys::KeyProvider::OpenAi)
    {
        return Err(crate::voice::keys::missing_key_message(
            crate::voice::keys::KeyProvider::OpenAi,
        ));
    }
    host.inner
        .voice
        .speak(&app, text, provider, config.tts_voice().to_string());
    Ok(())
}

/// Shared-memory write from the typed dock (`remember: …`) — the same
/// user-authored shared scope voice and the bridge produce, so agents read
/// it through `paintade_memory_read` regardless of which surface wrote it.
#[tauri::command]
pub async fn memory_write(
    host: State<'_, DesktopHost>,
    key: String,
    value: String,
) -> Result<(), String> {
    // Same limits the bridge and voice paths enforce — the dock surface is
    // not a way to smuggle an oversized entry into shared memory.
    let key = paintade_core::clean(Some(key.as_str()), paintade_core::MAX_KEY_LENGTH);
    let value = paintade_core::clean(Some(value.as_str()), paintade_core::MAX_MEMORY_VALUE_LENGTH);
    let (Some(key), Some(value)) = (key, value) else {
        return Err(
            "Remember needs a non-empty key and value within the shared-memory limits.".into(),
        );
    };
    host.voice_memory_write(key, value).await.map(|_| ())
}

#[tauri::command]
pub fn pty_write(
    host: State<'_, DesktopHost>,
    agent_id: String,
    data: String,
) -> Result<(), String> {
    host.inner.pty.write(&agent_id, data.as_bytes())
}

/// Current busy/waiting/idle per live session. `agent://activity` only
/// emits on transitions, so a webview that (re)loaded after an agent went
/// quiet at a prompt would never learn about it — the frontend seeds its
/// badge map from this once on mount.
#[tauri::command]
pub fn agent_activities(
    host: State<'_, DesktopHost>,
) -> HashMap<String, paintade_pty::AgentActivity> {
    host.inner.pty.activities().into_iter().collect()
}

/// Current per-card git dirty state — `agent://diff` only carries
/// transitions, so the webview re-seeds from the sweep's map after a
/// reload instead of waiting up to 10 s for the next change.
#[tauri::command]
pub fn agent_diffs(host: State<'_, DesktopHost>) -> HashMap<String, paintade_core::DiffSummary> {
    host.inner
        .diffs
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
}

/// Last `OSC 9;4` progress per agent — `agent://progress` only carries
/// updates, so the webview re-seeds from the registry's map after a reload.
#[tauri::command]
pub fn agent_progress(
    host: State<'_, DesktopHost>,
) -> HashMap<String, crate::pty_host::AgentProgressPayload> {
    host.inner.pty.progress_snapshot()
}

/// `wt: clean` / "clean worktrees" — removes managed checkouts that are
/// clean and not hosting a live card. `git worktree remove` refuses dirty
/// or locked checkouts on its own, so the command cannot destroy work;
/// `git branch -d` likewise keeps unmerged agent branches.
#[tauri::command]
pub fn worktree_prune(host: State<'_, DesktopHost>) -> Result<paintade_core::PruneReport, String> {
    let workspace = host.current_workspace().ok_or_else(|| {
        "No project workspace is selected — the projectless page has no repository.".to_string()
    })?;
    let live: Vec<PathBuf> = host
        .inner
        .agents
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .values()
        .filter_map(|agent| agent.card.workspace.clone().map(PathBuf::from))
        .collect();
    paintade_core::prune_worktrees(Path::new(&workspace), &live)
}

/// `wt: merge` / "merge worktree" — lands `paintade/<slug>` on the main
/// checkout's current branch, then removes the checkout and branch when
/// nothing keeps them. A conflict aborts the merge with the tree restored;
/// a checkout hosting a live card is merged but kept.
#[tauri::command]
pub fn worktree_merge(
    host: State<'_, DesktopHost>,
    slug: Option<String>,
) -> Result<paintade_core::MergeReport, String> {
    let workspace = host.current_workspace().ok_or_else(|| {
        "No project workspace is selected — the projectless page has no repository.".to_string()
    })?;
    let live: Vec<PathBuf> = host
        .inner
        .agents
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .values()
        .filter_map(|agent| agent.card.workspace.clone().map(PathBuf::from))
        .collect();
    paintade_core::merge_worktree(Path::new(&workspace), slug.as_deref(), &live)
}

/// `±` chip click — the actual `git diff HEAD` of the card's workspace
/// (plus untracked paths the diff itself cannot show). Bounded probes;
/// a workspace outside a repo reports as "no changes".
#[tauri::command]
pub fn agent_diff_text(host: State<'_, DesktopHost>, agent_id: String) -> Result<String, String> {
    let card = host.resolve_target(&agent_id).map_err(peer_error_text)?;
    let workspace = card
        .workspace
        .ok_or_else(|| "The card has no workspace to diff.".to_string())?;
    paintade_core::diff_text(Path::new(&workspace))
        .ok_or_else(|| "The workspace is not inside a git repository.".to_string())
}

/// `restart <name>` / context menu — respawns the card's provider in the
/// same workspace and frame, reusing the agent id. Restart kills the live
/// session, so it is confirmation-gated like a close — the result may be
/// a question instead of the respawn. See `restart_agent`.
#[tauri::command]
pub async fn agent_restart(
    app: AppHandle,
    host: State<'_, DesktopHost>,
    agent_id: String,
) -> Result<CommandResult, String> {
    host.restart_agent(&app, &agent_id)
}

/// `all: <body>` — fans a user task out to every open provider card under
/// one shared confirmation slot.
#[tauri::command]
pub async fn peer_broadcast(
    host: State<'_, DesktopHost>,
    text: String,
) -> Result<CommandResult, String> {
    host.broadcast_user(&text).map_err(peer_error_text)
}

/// `rename <name> to <new>` — display-name change; the bridge identity
/// keeps its token, peer addressing picks the new name up at send time.
#[tauri::command]
pub fn agent_rename(
    host: State<'_, DesktopHost>,
    agent_id: String,
    name: String,
) -> Result<CommandResult, String> {
    host.rename_agent(&agent_id, &name)
}

/// "export <name>" / context menu — writes the card's terminal scrollback
/// (ANSI sequences stripped) to the path the user picked in the save
/// dialog. Session data leaves the app only through this explicit act.
#[tauri::command]
pub fn export_transcript(
    host: State<'_, DesktopHost>,
    agent_id: String,
    path: String,
) -> Result<(), String> {
    let card = host.resolve_target(&agent_id).map_err(peer_error_text)?;
    let snapshot = host.inner.pty.scrollback_snapshot(&card.id);
    // The wire payload is base64 — decode before stripping, or the file
    // would literally contain the encoding.
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(&snapshot.data)
        .map_err(|_| "The transcript could not be decoded.".to_string())?;
    let text = paintade_pty::strip_ansi(&String::from_utf8_lossy(&bytes));
    write_transcript_file(Path::new(path.trim()), &text)
}

/// The renderer supplies the path, so only an absolute path to a new or
/// existing regular file is accepted — never a symlink or device.
fn write_transcript_file(path: &Path, text: &str) -> Result<(), String> {
    let fail = || "The transcript could not be written.".to_string();
    if !path.is_absolute() || path.file_name().is_none() {
        return Err(fail());
    }
    match std::fs::symlink_metadata(path) {
        Ok(meta) if !meta.is_file() => return Err(fail()),
        Ok(_) | Err(_) => {}
    }
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(false);
    let mut file = options.open(path).map_err(|_| fail())?;
    if !file.metadata().map(|m| m.is_file()).unwrap_or(false) {
        return Err(fail());
    }
    file.set_len(0).map_err(|_| fail())?;
    std::io::Write::write_all(&mut file, text.as_bytes()).map_err(|_| fail())
}

#[tauri::command]
pub fn pty_resize(
    host: State<'_, DesktopHost>,
    agent_id: String,
    cols: u16,
    rows: u16,
) -> Result<(), String> {
    host.inner.pty.resize(&agent_id, cols, rows)
}

#[tauri::command]
pub async fn pty_scrollback(
    host: State<'_, DesktopHost>,
    agent_id: String,
) -> Result<crate::pty_host::PtyScrollbackPayload, String> {
    Ok(host.inner.pty.scrollback_snapshot(&agent_id))
}

#[tauri::command]
pub fn pty_platform() -> crate::pty_host::PtyPlatform {
    crate::pty_host::PtyPlatform {
        supported: paintade_pty::unix_pty_supported(),
        os: if cfg!(target_os = "macos") {
            "macos"
        } else if cfg!(windows) {
            "windows"
        } else {
            "linux"
        },
    }
}

#[tauri::command]
pub fn config_get(host: State<'_, DesktopHost>) -> AppConfig {
    host.inner
        .config
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
}

#[tauri::command]
pub async fn config_set(
    app: AppHandle,
    host: State<'_, DesktopHost>,
    config: AppConfig,
) -> Result<(), String> {
    // Legacy "never" spellings surface as the explicit UI choice (yolo) —
    // a silent no-confirmation state must never hide behind a different name.
    let config = config.normalized();
    if !config.validate() {
        return Err("Settings are invalid or unavailable in this build.".into());
    }
    let data = serde_json::to_vec_pretty(&config)
        .map_err(|_| "Settings could not be encoded.".to_string())?;
    let path = host.inner.root.join(CONFIG_FILE);
    // Disk write and in-memory swap share one critical section so two
    // overlapping saves cannot leave the file and the live config apart.
    let previous = {
        let mut guard = host.inner.config.lock().unwrap_or_else(|e| e.into_inner());
        if !atomic_write_restricted(&data, &path) {
            return Err("Settings could not be saved.".to_string());
        }
        std::mem::replace(&mut *guard, config.clone())
    };
    // Safety-scope changes are audited like `yolo.app`/`yolo.provider`.
    if previous.confirm_mode != config.confirm_mode {
        host.audit(
            "yolo.app",
            "user",
            "",
            &config.confirm_mode,
            "App confirmations",
        );
    }
    if previous.agent_permission_mode != config.agent_permission_mode {
        host.audit(
            "yolo.provider",
            "user",
            "",
            &config.agent_permission_mode,
            "CLI permissions for new windows",
        );
    }
    // Switching the voice surface off must not leave an invisible microphone
    // running; turning TTS off cancels an in-flight spoken line.
    // A live session keeps its backend until it ends; switching the
    // Realtime provider ends it so the next start really uses the new one.
    if (!config.voice_interface_enabled || previous.realtime_provider != config.realtime_provider)
        && host.inner.voice.realtime_running()
    {
        host.inner.voice.stop_realtime(&app);
    }
    if previous.tts_engine != config.tts_engine {
        host.inner.voice.stop_speaking(&app);
    }
    // The menu carries wallpaper-dependent state (Remove wallpaper enabled).
    host.refresh_menu();
    Ok(())
}

#[tauri::command]
pub async fn onboarding_state(host: State<'_, DesktopHost>) -> Result<Option<Value>, String> {
    Ok(host_block_on(
        &host.inner.runtime,
        host.inner.store.get_meta("onboarding.state"),
    )
    .ok()
    .flatten()
    .and_then(|value| serde_json::from_str(&value).ok()))
}

#[tauri::command]
pub async fn onboarding_set(host: State<'_, DesktopHost>, state: Value) -> Result<(), String> {
    let state: OnboardingState = serde_json::from_value(state)
        .map_err(|_| "Onboarding state is invalid or contains task text.".to_string())?;
    let provider_valid = state
        .selected_provider_id
        .as_deref()
        .map(|provider| {
            matches!(
                provider,
                "codex" | "claude" | "gemini" | "grok" | "qwen" | "opencode" | "devin"
            )
        })
        .unwrap_or(true);
    let id_valid = |value: Option<&String>| {
        value
            .map(|value| {
                value.len() <= 160
                    && !value.chars().any(char::is_control)
                    && !value.chars().any(char::is_whitespace)
            })
            .unwrap_or(true)
    };
    if state.version != 2
        || !provider_valid
        || !matches!(
            state.selected_permission_mode.as_str(),
            "normal" | "auto" | "automatic" | "yolo"
        )
        || !id_valid(state.agent_id.as_ref())
        || !id_valid(state.sample_message_id.as_ref())
    {
        return Err("Onboarding state is invalid or contains task text.".to_string());
    }
    let encoded = serde_json::to_string(&state)
        .map_err(|_| "Onboarding state could not be encoded.".to_string())?;
    host_block_on(
        &host.inner.runtime,
        host.inner.store.set_meta("onboarding.state", &encoded),
    )
    .map_err(|_| "Onboarding state could not be saved.".to_string())?;
    if matches!(
        state.selected_permission_mode.as_str(),
        "normal" | "auto" | "automatic" | "yolo"
    ) {
        let mode = state.selected_permission_mode.as_str();
        // One critical section for read-modify-write, so a concurrent
        // `config_set` is never overwritten by a stale clone.
        let mut guard = host.inner.config.lock().unwrap_or_else(|e| e.into_inner());
        let mut config = guard.clone();
        config.agent_permission_mode = mode.to_string();
        let data = serde_json::to_vec_pretty(&config)
            .map_err(|_| "Settings could not be encoded.".to_string())?;
        if !atomic_write_restricted(&data, &host.inner.root.join(CONFIG_FILE)) {
            return Err("Settings could not be saved.".to_string());
        }
        *guard = config;
    }
    Ok(())
}

#[tauri::command]
pub async fn project_list(
    host: State<'_, DesktopHost>,
) -> Result<Vec<paintade_core::Project>, String> {
    host.projects()
}

#[tauri::command]
pub async fn project_create(
    host: State<'_, DesktopHost>,
    name: String,
) -> Result<paintade_core::Project, String> {
    host.create_project(&name)
}

#[tauri::command]
pub async fn project_select(host: State<'_, DesktopHost>, id: String) -> Result<(), String> {
    host.select_project(&id)
}

#[tauri::command]
pub async fn project_open(
    host: State<'_, DesktopHost>,
    path: String,
) -> Result<paintade_core::Project, String> {
    host.adopt_project(&path)
}

#[tauri::command]
pub async fn project_forget(host: State<'_, DesktopHost>, id: String) -> Result<(), String> {
    host.forget_project(&id)
}

#[tauri::command]
pub async fn arrange_now(host: State<'_, DesktopHost>) -> Result<(), String> {
    host.arrange_now()
}

#[tauri::command]
pub async fn canvas_viewport(
    host: State<'_, DesktopHost>,
    width: f64,
    height: f64,
) -> Result<(), String> {
    host.set_viewport(width, height);
    Ok(())
}

#[tauri::command]
pub async fn layout_update(
    host: State<'_, DesktopHost>,
    agent_id: String,
    frame: WorldFrame,
) -> Result<(), String> {
    host.update_frame(&agent_id, frame)
}

#[tauri::command]
pub async fn browser_layout_update(
    host: State<'_, DesktopHost>,
    browser_id: String,
    frame: WorldFrame,
) -> Result<(), String> {
    host.update_browser_frame(&browser_id, frame)
}

#[tauri::command]
pub async fn focus_agent(host: State<'_, DesktopHost>, agent_id: String) -> Result<(), String> {
    host.focus_agent(&agent_id).map_err(peer_error_text)
}

#[tauri::command]
pub async fn focus_browser(host: State<'_, DesktopHost>, browser_id: String) -> Result<(), String> {
    host.focus_browser(&browser_id).map_err(peer_error_text)
}

#[tauri::command]
pub async fn exit_focus(host: State<'_, DesktopHost>) -> Result<(), String> {
    host.exit_focus();
    Ok(())
}

#[tauri::command]
pub async fn reveal_workspace(
    app: AppHandle,
    host: State<'_, DesktopHost>,
    agent_id: String,
) -> Result<(), String> {
    host.reveal_workspace(&app, &agent_id)
}

#[tauri::command]
pub async fn close_browser(
    host: State<'_, DesktopHost>,
    browser_id: String,
) -> Result<CommandResult, String> {
    host.close_browser(&browser_id)
}

#[tauri::command]
pub async fn editor_open(
    host: State<'_, DesktopHost>,
    args: EditorOpenArgs,
) -> Result<EditorCard, String> {
    host.editor_open(args)
}

#[tauri::command]
pub async fn editor_write(
    host: State<'_, DesktopHost>,
    args: EditorWriteArgs,
) -> Result<(), String> {
    host.editor_write(args)
}

#[tauri::command]
pub async fn editor_load(
    host: State<'_, DesktopHost>,
    args: EditorLoadArgs,
) -> Result<EditorCard, String> {
    host.editor_load(args)
}

#[tauri::command]
pub async fn editor_close(host: State<'_, DesktopHost>, editor_id: String) -> Result<(), String> {
    host.editor_close(&editor_id)
}

#[tauri::command]
pub async fn editor_layout_update(
    host: State<'_, DesktopHost>,
    editor_id: String,
    frame: WorldFrame,
) -> Result<(), String> {
    host.update_editor_frame(&editor_id, frame)
}

#[tauri::command]
pub async fn preview_open(
    app: AppHandle,
    host: State<'_, DesktopHost>,
    args: PreviewArgs,
) -> Result<PreviewResult, String> {
    host.preview(&app, args, None, None)
}

#[tauri::command]
pub fn browser_view_sync(
    app: AppHandle,
    host: State<'_, DesktopHost>,
    browser_id: String,
    frame: WorldFrame,
) -> Result<(), String> {
    host.browser_view_sync(&app, &browser_id, frame)
}

#[tauri::command]
pub fn browser_view_hide(host: State<'_, DesktopHost>, browser_id: String) -> Result<(), String> {
    host.browser_view_hide(&browser_id)
}

#[tauri::command]
pub fn browser_view_navigate(
    app: AppHandle,
    host: State<'_, DesktopHost>,
    browser_id: String,
    url: String,
) -> Result<(), String> {
    host.browser_view_navigate(&app, &browser_id, &url)
}

#[tauri::command]
pub fn browser_view_history(
    host: State<'_, DesktopHost>,
    browser_id: String,
    delta: i32,
) -> Result<(), String> {
    host.browser_view_history(&browser_id, delta)
}

#[tauri::command]
pub fn browser_view_reload(host: State<'_, DesktopHost>, browser_id: String) -> Result<(), String> {
    host.browser_view_reload(&browser_id)
}

#[tauri::command]
pub async fn provider_probe(
    app: AppHandle,
    host: State<'_, DesktopHost>,
) -> Result<Vec<ProviderProbeRow>, String> {
    let workspace = host.current_workspace();
    let workspace = workspace.as_deref();
    let extra_dirs = helper_search_dirs(Some(&app));
    Ok(paintade_pty::PROVIDER_COMMANDS
        .iter()
        .map(|(id, command)| {
            let label = match *id {
                "codex" => "Codex",
                "claude" => "Claude",
                "gemini" => "Gemini",
                "grok" => "Grok",
                "qwen" => "Qwen",
                "opencode" => "OpenCode",
                "devin" => "Devin",
                _ => id,
            };
            let path = provider_executable_path(command, &extra_dirs);
            ProviderProbeRow {
                id: (*id).to_string(),
                label: label.to_string(),
                command: (*command).to_string(),
                installed: path.is_some(),
                path: path.map(|path| path.display().to_string()),
                capability: host
                    .provider_capability(Some(&app), id, workspace, None)
                    .to_string(),
            }
        })
        .collect())
}

#[tauri::command]
pub async fn wallpaper_import(
    host: State<'_, DesktopHost>,
    path: String,
) -> Result<String, String> {
    host.import_wallpaper(&path)
}

#[tauri::command]
pub async fn wallpaper_data(host: State<'_, DesktopHost>) -> Result<Option<String>, String> {
    Ok(host.wallpaper_data())
}

/// One read of the OS "now playing" state for the ambient canvas chip.
/// Read-only local probes only — no credentials, no network: macOS asks
/// Spotify/Music via AppleScript, Linux asks MPRIS via playerctl. Paused
/// tracks stay visible so the hover mini-player can resume them; only a
/// stopped or trackless player hides the chip.
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct NowPlayingInfo {
    pub player: String,
    pub artist: String,
    pub title: String,
    pub playing: bool,
    /// Playback head and track length in seconds; `0` means "unknown" (live
    /// streams, missing metadata) — the webview hides the seek bar then.
    pub position_secs: f64,
    pub duration_secs: f64,
    /// Artwork URL (Spotify `artwork url`, MPRIS `mpris:artUrl`); empty when
    /// the player exposes none — Music.app keeps artwork as raw bytes and
    /// Windows GSMTC hands out a stream, so both report none.
    pub artwork_url: String,
}

/// ASCII 30 (record separator) — printed literally by both probes so
/// artist/title text can never collide with the field boundary.
const NOW_PLAYING_SEP: char = '\u{1e}';

/// Bounded `Command::output`: a wedged probe binary (DBus stall, hung
/// AppleEvent bootstrap) must not park a `spawn_blocking` thread forever —
/// the caller polls on a ~9 s cadence, so stuck children would accumulate.
/// The child is killed and reaped on timeout instead of being left to run.
/// Implementation lives in `paintade-core` so git worktree plumbing shares
/// the same bounded-runner (incl. `CREATE_NO_WINDOW` on Windows).
#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
fn probe_output_bounded(command: &mut std::process::Command) -> Option<std::process::Output> {
    paintade_core::bounded_command_output(command, std::time::Duration::from_secs(6))
}

/// Shared wire shape for both probes: `player ␞ status ␞ position ␞
/// duration ␞ artist ␞ title`. `micros` selects the unit of the two time
/// fields — MPRIS reports microseconds, the AppleScript rounds to integer
/// seconds so locale decimal separators (`12,5` on German systems) can
/// never reach the parser.
fn parse_now_playing(stdout: &[u8], micros: bool) -> Option<NowPlayingInfo> {
    let text = String::from_utf8_lossy(stdout);
    let mut parts = text.trim_end().split(NOW_PLAYING_SEP);
    let player = parts.next()?.trim();
    let status = parts.next()?.trim();
    let position: f64 = parts.next()?.trim().parse().unwrap_or(0.0);
    let duration: f64 = parts.next()?.trim().parse().unwrap_or(0.0);
    let artist = parts.next()?.trim();
    let title = parts.next()?.trim();
    // Artwork rides as an optional 7th field — probes that cannot expose a
    // URL simply omit it.
    let artwork = parts.next().unwrap_or("").trim();
    let playing = match status.to_ascii_lowercase().as_str() {
        "playing" => true,
        "paused" => false,
        _ => return None,
    };
    if title.is_empty() {
        return None;
    }
    let scale = if micros { 1_000_000.0 } else { 1.0 };
    Some(NowPlayingInfo {
        player: if player.is_empty() {
            "Player".into()
        } else {
            player.into()
        },
        artist: artist.into(),
        title: title.into(),
        playing,
        position_secs: (position / scale).max(0.0),
        duration_secs: (duration / scale).max(0.0),
        artwork_url: artwork.into(),
    })
}

#[cfg(target_os = "macos")]
fn probe_now_playing() -> Option<NowPlayingInfo> {
    // One script per player: `tell application` compiles against the app's
    // dictionary, so a Mac without Spotify could not compile a combined
    // script at all — Music would silently lose now-playing too. Per-player
    // files keep each probe independent; a compile failure is just no data.
    // CI executes the Music file on every macos push (the dictionary is
    // always present) and the Spotify file when the app is installed.
    const SCRIPTS: [&str; 2] = [
        include_str!("../scripts/now-playing-spotify.applescript"),
        include_str!("../scripts/now-playing-music.applescript"),
    ];
    for script in SCRIPTS {
        let Some(output) = probe_output_bounded(
            std::process::Command::new("osascript")
                .arg("-e")
                .arg(script),
        ) else {
            continue;
        };
        if !output.status.success() {
            continue;
        }
        if let Some(info) = parse_now_playing(&output.stdout, false) {
            return Some(info);
        }
    }
    None
}

#[cfg(target_os = "linux")]
fn probe_now_playing() -> Option<NowPlayingInfo> {
    let output = probe_output_bounded(std::process::Command::new("playerctl").args([
        "metadata",
        "--format",
        "{{playerName}}\u{1e}{{status}}\u{1e}}{{position}}\u{1e}}{{mpris:length}}\u{1e}{{artist}}\u{1e}{{title}}\u{1e}{{mpris:artUrl}}",
    ]))?;
    if !output.status.success() {
        return None;
    }
    // MPRIS `position` and `mpris:length` are microseconds.
    parse_now_playing(&output.stdout, true)
}

/// Windows media probe — GlobalSystemMediaTransportControls (GSMTC) through
/// Windows PowerShell. WinRT async ops have no direct PowerShell await, so
/// the script uses the standard `AsTask` reflection shim. The session's
/// AppUserModelId doubles as the player name; artwork is a stream reference
/// rather than a URL, so the field is omitted entirely. The script lives in
/// a real file (`scripts/now-playing.ps1`) so the Windows CI leg executes
/// it on a real runner every push.
#[cfg(target_os = "windows")]
fn probe_now_playing() -> Option<NowPlayingInfo> {
    const SCRIPT: &str = include_str!("../scripts/now-playing.ps1");
    let output = probe_output_bounded(std::process::Command::new("powershell").args([
        "-NoProfile",
        "-NonInteractive",
        "-Command",
        SCRIPT,
    ]))?;
    if !output.status.success() {
        return None;
    }
    parse_now_playing(&output.stdout, false)
}

#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
fn probe_now_playing() -> Option<NowPlayingInfo> {
    None
}

#[tauri::command]
pub async fn media_now_playing() -> Result<Option<NowPlayingInfo>, String> {
    Ok(tokio::task::spawn_blocking(probe_now_playing)
        .await
        .unwrap_or_default())
}

/// Transport for the hover mini-player — next / previous / play-pause /
/// seek. Every value the webview can steer passes an allowlist: the macOS
/// script interpolates only a `round`ed integer and a fixed app name, and
/// on Linux the player name travels as one `playerctl -p` argv item — no
/// shell or AppleScript injection is possible through this command.
#[cfg(target_os = "macos")]
fn media_control_command(
    player: &str,
    action: &str,
    position_secs: f64,
) -> Result<std::process::Command, String> {
    let line = match action {
        "next" => "next track".to_string(),
        "previous" => "previous track".to_string(),
        "toggle" => "playpause".to_string(),
        "seek" => format!(
            "set player position to {}",
            position_secs.max(0.0).round() as u64
        ),
        _ => return Err("Unknown media action.".into()),
    };
    let app = match player {
        "Spotify" | "Music" => player,
        _ => return Err("Unknown player.".into()),
    };
    // The `is running` guard keeps the probe's invariant: a click on a stale
    // pill must never relaunch a player the user just quit.
    let mut command = std::process::Command::new("osascript");
    command.arg("-e").arg(format!(
        "if application \"{app}\" is running then tell application \"{app}\" to {line}"
    ));
    Ok(command)
}

#[cfg(target_os = "linux")]
fn media_control_command(
    player: &str,
    action: &str,
    position_secs: f64,
) -> Result<std::process::Command, String> {
    let mut command = std::process::Command::new("playerctl");
    if !player.is_empty() {
        command.arg("-p").arg(player);
    }
    match action {
        "next" => {
            command.arg("next");
        }
        "previous" => {
            command.arg("previous");
        }
        "toggle" => {
            command.arg("play-pause");
        }
        "seek" => {
            command
                .arg("position")
                .arg(format!("{}", position_secs.max(0.0).round() as u64));
        }
        _ => return Err("Unknown media action.".into()),
    }
    Ok(command)
}

/// Windows transport — GSMTC verbs on the *current* session. The `player`
/// name is ignored (GSMTC owns the notion of current); the webview value can
/// never reach the script because only fixed verbs and a rounded integer are
/// interpolated.
#[cfg(target_os = "windows")]
fn media_control_command(
    player: &str,
    action: &str,
    position_secs: f64,
) -> Result<std::process::Command, String> {
    let _ = player;
    let call = match action {
        "next" => "TrySkipNextAsync()".to_string(),
        "previous" => "TrySkipPreviousAsync()".to_string(),
        "toggle" => "TryTogglePlayPauseAsync()".to_string(),
        // The API takes 100ns ticks; `as i64` saturates instead of wrapping.
        "seek" => format!(
            "TryChangePlaybackPositionAsync({})",
            (position_secs.max(0.0) * 10_000_000.0).round() as i64
        ),
        _ => return Err("Unknown media action.".into()),
    };
    let script = format!(
        "Add-Type -AssemblyName System.Runtime.WindowsRuntime\n\
         $m=[System.WindowsRuntimeSystemExtensions].GetMethods()|?{{$_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'}}|select -First 1\n\
         function Await-Op($op,$t){{$m.MakeGenericMethod($t).Invoke($null,@($op)).GetAwaiter().GetResult()}}\n\
         $mgr=Await-Op ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager,Windows.Media.Control,ContentType=WindowsRuntime]::RequestAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])\n\
         $s=$mgr.GetCurrentSession()\n\
         if($null -eq $s){{exit 1}}\n\
         Await-Op ($s.{call}) ([bool])|Out-Null\n"
    );
    let mut command = std::process::Command::new("powershell");
    command
        .args(["-NoProfile", "-NonInteractive", "-Command"])
        .arg(script);
    Ok(command)
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
fn run_media_control(player: &str, action: &str, position_secs: Option<f64>) -> Result<(), String> {
    match action {
        "next" | "previous" | "toggle" | "seek" => {}
        _ => return Err("Unknown media action.".into()),
    }
    if action == "seek" && !position_secs.is_some_and(|value| value.is_finite() && value >= 0.0) {
        return Err("Seek needs a valid position.".into());
    }
    let mut command = media_control_command(player, action, position_secs.unwrap_or(0.0))?;
    let output = probe_output_bounded(&mut command).ok_or("The player did not answer.")?;
    if output.status.success() {
        Ok(())
    } else {
        Err("The player did not answer.".into())
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
fn run_media_control(
    _player: &str,
    _action: &str,
    _position_secs: Option<f64>,
) -> Result<(), String> {
    Err("Media controls are not supported on this platform.".into())
}

#[tauri::command]
pub async fn media_control(
    player: String,
    action: String,
    position_secs: Option<f64>,
) -> Result<(), String> {
    tokio::task::spawn_blocking(move || run_media_control(&player, &action, position_secs))
        .await
        .unwrap_or_else(|_| Err("Media control failed.".into()))
}

/// "Bring the player forward" behind the artwork click. Deliberately *not*
/// guarded by `is running` — clicking the chip is an explicit request to
/// open the app. Player names stay allowlisted (macOS) or argv-passed
/// (Linux MPRIS `Raise`), so no shell interpolation is possible.
#[cfg(target_os = "macos")]
fn media_open_command(player: &str) -> Result<std::process::Command, String> {
    let app = match player {
        "Spotify" => "Spotify",
        "Music" => "Music",
        _ => return Err("Unknown player.".into()),
    };
    let mut command = std::process::Command::new("open");
    command.arg("-a").arg(app);
    Ok(command)
}

/// MPRIS `Raise` via busctl — best effort; not every player implements the
/// root interface's Raise method.
#[cfg(target_os = "linux")]
fn media_open_command(player: &str) -> Result<std::process::Command, String> {
    if player.is_empty() || player.chars().any(|c| c.is_whitespace() || c == '/') {
        return Err("Unknown player.".into());
    }
    let mut command = std::process::Command::new("busctl");
    command.args([
        "--user",
        "call",
        &format!("org.mpris.MediaPlayer2.{player}"),
        "/org/mpris/MediaPlayer2",
        "org.mpris.MediaPlayer2",
        "Raise",
    ]);
    Ok(command)
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn media_open_command(_player: &str) -> Result<std::process::Command, String> {
    Err("Opening the player is not supported on this platform.".into())
}

#[tauri::command]
pub async fn media_open_player(player: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        media_open_command(&player)?
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .map_err(|_| "The player could not be opened.".to_string())?;
        Ok(())
    })
    .await
    .unwrap_or_else(|_| Err("The player could not be opened.".into()))
}

/// Next calendar event for the ambient agenda chip. On macOS the stock
/// source is EventKit via `osascript -l JavaScript` (the JXA probe lives in
/// `scripts/agenda-macos.js` so CI can syntax-check it); it asks TCC for
/// Calendar access once, bounded, and prints nothing while access is
/// missing. `icalBuddy` remains as a fallback for setups that already
/// installed it. Every failure path is quiet — the chip just hides.
#[cfg(target_os = "macos")]
fn probe_agenda() -> Option<String> {
    probe_agenda_eventkit().or_else(probe_agenda_icalbuddy)
}

#[cfg(target_os = "macos")]
fn probe_agenda_eventkit() -> Option<String> {
    const SCRIPT: &str = include_str!("../scripts/agenda-macos.js");
    let output = probe_output_bounded(
        std::process::Command::new("osascript")
            .arg("-l")
            .arg("JavaScript")
            .arg("-e")
            .arg(SCRIPT),
    )?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let line = text.lines().map(str::trim).find(|line| !line.is_empty())?;
    Some(line.chars().take(80).collect())
}

/// `-n` limits output to events from now on, `-nc` drops calendar names,
/// `-ea` skips all-day entries, `-b ""` removes the bullet and
/// `-df ""`/`-tf "%H:%M"` keeps times bare.
#[cfg(target_os = "macos")]
fn probe_agenda_icalbuddy() -> Option<String> {
    let output = probe_output_bounded(std::process::Command::new("icalBuddy").args([
        "-n",
        "-nc",
        "-ea",
        "-b",
        "",
        "-df",
        "",
        "-tf",
        "%H:%M",
        "eventsToday",
    ]))?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let line = text
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty() && !line.to_lowercase().contains("no events"))?;
    Some(line.chars().take(80).collect())
}

/// Linux has no stock calendar CLI — `khal` is the common frontend for
/// vdirsyncer/CalDAV setups. When it is not installed the probe returns
/// `None` and the chip hides. Output lines are picked by their `HH:MM`
/// time so locale-dependent date headers are skipped.
#[cfg(target_os = "linux")]
fn probe_agenda() -> Option<String> {
    let output = probe_output_bounded(std::process::Command::new("khal").arg("list").arg("today"))?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let line = text.lines().map(str::trim).find(|line| {
        !line.is_empty()
            && line.chars().any(|c| c.is_ascii_digit())
            && line.contains(':')
            && !line.to_lowercase().contains("no events")
    })?;
    Some(line.chars().take(80).collect())
}

/// Windows and other targets have no dependency-free calendar text source —
/// the chip hides.
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn probe_agenda() -> Option<String> {
    None
}

#[tauri::command]
pub async fn agenda_next() -> Result<Option<String>, String> {
    Ok(tokio::task::spawn_blocking(probe_agenda)
        .await
        .unwrap_or_default())
}

/// Long-lived watcher behind `media_watch` — emits `media://now-playing`
/// only when the probed record actually changes, on an adaptive cadence
/// (2s while playing so the progress bar stays fresh, 3s paused, 8s idle).
/// The chip subscribes instead of polling, so a track change shows up
/// near-instantly rather than up to a poll interval late.
static MEDIA_WATCH: std::sync::Mutex<Option<tauri::async_runtime::JoinHandle<()>>> =
    std::sync::Mutex::new(None);

#[tauri::command]
pub fn media_watch(app: AppHandle, enabled: bool) -> Result<(), String> {
    // `into_inner` over poison — a panicked watcher must not brick every
    // later bind (same recovery the rest of the host uses).
    let mut guard = MEDIA_WATCH.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(task) = guard.take() {
        task.abort();
    }
    if !enabled {
        return Ok(());
    }
    *guard = Some(tauri::async_runtime::spawn(async move {
        use tauri::Emitter;
        let mut last: Option<NowPlayingInfo> = None;
        loop {
            let info = tokio::task::spawn_blocking(probe_now_playing)
                .await
                .unwrap_or_default();
            if info != last {
                let _ = app.emit("media://now-playing", &info);
                last = info;
            }
            let secs = match &last {
                Some(info) if info.playing => 2,
                Some(_) => 3,
                None => 8,
            };
            tokio::time::sleep(std::time::Duration::from_secs(secs)).await;
        }
    }));
    Ok(())
}

/// The currently registered global hold-key accelerators, so re-binding
/// unregisters exactly what we own instead of touching other shortcuts.
/// Each binding carries its own handler — the plugin invokes a registered
/// shortcut's handler AND the builder-level global one, so a shared global
/// handler cannot tell the two keys apart; per-shortcut handlers can.
#[derive(Default)]
struct HoldSlot {
    /// The user's enabled binding — kept while suspended so resume restores it.
    desired: Option<String>,
    registered: Option<tauri_plugin_global_shortcut::Shortcut>,
}

#[derive(Default)]
struct HoldKeys {
    slots: [HoldSlot; 2],
    /// A Settings capture field is recording: every hold key is released so
    /// the pressed combo reaches the webview instead of firing the OS
    /// hotkey (pressing the current F7 used to start dictation instead).
    suspended: bool,
}

static HOLD_KEYS: std::sync::Mutex<Option<HoldKeys>> = std::sync::Mutex::new(None);
const HOLD_EVENTS: [&str; 2] = ["voice:ptt", "voice:dictate"];

/// Make `slot`'s live registration match its desired binding. Accelerators
/// go through the global-shortcut plugin; lone right-hand modifiers go
/// through the polling detector, which the plugin cannot express.
fn apply_hold_slot(app: &AppHandle, keys: &mut HoldKeys, slot: usize) -> Result<(), String> {
    use tauri::Emitter;
    use tauri_plugin_global_shortcut::GlobalShortcutExt;
    let manager = app.global_shortcut();
    let event = HOLD_EVENTS[slot];
    if let Some(existing) = keys.slots[slot].registered.take() {
        let _ = manager.unregister(existing);
    }
    crate::holdkey::set_binding(app, slot, None);
    let Some(shortcut) = keys.slots[slot].desired.clone().filter(|_| !keys.suspended) else {
        return Ok(());
    };
    if let Some(key) = crate::holdkey::ModifierKey::parse(&shortcut) {
        if !key.supported() {
            return Err("That hold key is not available on this platform.".into());
        }
        crate::holdkey::set_binding(app, slot, Some((key, event)));
        return Ok(());
    }
    let parsed: tauri_plugin_global_shortcut::Shortcut = shortcut
        .trim()
        .parse()
        .map_err(|_| "Shortcut is not a valid accelerator.".to_string())?;
    manager
        .on_shortcut(parsed, move |app, _shortcut, press| {
            let _ = app.emit(
                event,
                press.state() == tauri_plugin_global_shortcut::ShortcutState::Pressed,
            );
        })
        .map_err(|_| "Shortcut is already taken by another app.".to_string())?;
    keys.slots[slot].registered = Some(parsed);
    Ok(())
}

fn bind_hold_key(
    app: &AppHandle,
    slot: usize,
    enabled: bool,
    shortcut: &str,
) -> Result<(), String> {
    let mut guard = HOLD_KEYS.lock().unwrap_or_else(|e| e.into_inner());
    let keys = guard.get_or_insert_with(HoldKeys::default);
    let shortcut = shortcut.trim();
    if enabled && keys.slots[1 - slot].desired.as_deref() == Some(shortcut) {
        return Err("Push-to-talk and dictation cannot share a key.".into());
    }
    keys.slots[slot].desired = enabled.then(|| shortcut.to_string());
    let result = apply_hold_slot(app, keys, slot);
    if result.is_err() {
        keys.slots[slot].desired = None;
    }
    result
}

/// (Re)bind the hold-to-talk key. The webview only supplies a string — an
/// accelerator ("F6", "CommandOrControl+Alt+V") or a lone modifier token
/// ("RightCommand") — parsing, registration and the press/release events
/// stay host-side, and a held key emits `voice:ptt` `true`/`false` for the
/// webview to start and stop the Realtime session.
#[tauri::command]
pub fn voice_ptt_bind(app: AppHandle, enabled: bool, shortcut: String) -> Result<(), String> {
    bind_hold_key(&app, crate::holdkey::SLOT_PTT, enabled, &shortcut)
}

/// (Re)bind the dictate hold key — same mechanics as push-to-talk, but the
/// press/release emits `voice:dictate` so the webview records a clip and
/// transcribes it through xAI STT instead of opening a Realtime session.
#[tauri::command]
pub fn voice_dictate_bind(app: AppHandle, enabled: bool, shortcut: String) -> Result<(), String> {
    bind_hold_key(&app, crate::holdkey::SLOT_DICTATE, enabled, &shortcut)
}

/// Release (or restore) every hold key while a Settings capture field
/// records, so the combo being recorded is not swallowed by its own hotkey.
#[tauri::command]
pub fn voice_hotkeys_suspend(app: AppHandle, suspended: bool) {
    let mut guard = HOLD_KEYS.lock().unwrap_or_else(|e| e.into_inner());
    let keys = guard.get_or_insert_with(HoldKeys::default);
    if keys.suspended == suspended {
        return;
    }
    keys.suspended = suspended;
    for slot in 0..keys.slots.len() {
        let _ = apply_hold_slot(&app, keys, slot);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Tauri camelCases only top-level command params — the nested `args`
    /// object arrives verbatim, so these structs must deserialize the
    /// camelCase the webview actually sends.
    #[test]
    fn editor_args_accept_nested_camel_case() {
        let write: EditorWriteArgs =
            serde_json::from_str(r#"{"editorId":"e1","content":"hi"}"#).unwrap();
        assert_eq!(write.editor_id, "e1");
        let load: EditorLoadArgs =
            serde_json::from_str(r#"{"editorId":"e1","path":"src/main.ts"}"#).unwrap();
        assert_eq!(load.path, "src/main.ts");
    }

    #[test]
    fn now_playing_parses_playing_and_paused_tracks() {
        // Both probes emit `player ␞ status ␞ position ␞ duration ␞ artist
        // ␞ title` — the AppleScript in integer seconds, MPRIS in µs.
        let info = parse_now_playing(
            "Spotify\u{1e}playing\u{1e}42\u{1e}213\u{1e}Autechre\u{1e}Bloc\n".as_bytes(),
            false,
        )
        .unwrap();
        assert_eq!(info.player, "Spotify");
        assert!(info.playing);
        assert_eq!(info.position_secs, 42.0);
        assert_eq!(info.duration_secs, 213.0);
        assert_eq!(info.artist, "Autechre");
        assert_eq!(info.title, "Bloc");
        // Paused stays visible — the hover controls can resume it.
        let paused = parse_now_playing(
            "spotify\u{1e}Paused\u{1e}42000000\u{1e}213000000\u{1e}A\u{1e}B".as_bytes(),
            true,
        )
        .unwrap();
        assert!(!paused.playing);
        assert_eq!(paused.position_secs, 42.0);
        // Stopped players, trackless rows and garbage stay hidden.
        assert!(parse_now_playing(
            "spotify\u{1e}Stopped\u{1e}0\u{1e}0\u{1e}A\u{1e}B".as_bytes(),
            true
        )
        .is_none());
        assert!(parse_now_playing("".as_bytes(), false).is_none());
        assert!(parse_now_playing(
            "spotify\u{1e}Playing\u{1e}0\u{1e}0\u{1e}A\u{1e}".as_bytes(),
            true
        )
        .is_none());
        // Missing/odd position metadata degrades to 0 instead of hiding
        // the track — controls still work, the seek bar just hides.
        let no_meta = parse_now_playing(
            "spotify\u{1e}Playing\u{1e}\u{1e}\u{1e}A\u{1e}B".as_bytes(),
            true,
        )
        .unwrap();
        assert_eq!(no_meta.duration_secs, 0.0);
    }

    #[test]
    fn media_control_rejects_unknown_actions_and_bad_seeks() {
        assert!(run_media_control("Spotify", "rm -rf /", None).is_err());
        assert!(run_media_control("Spotify", "seek", None).is_err());
        assert!(run_media_control("Spotify", "seek", Some(-3.0)).is_err());
        assert!(run_media_control("Spotify", "seek", Some(f64::NAN)).is_err());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn media_control_never_interpolates_webview_strings() {
        // Only the rounded integer position ever lands inside the script —
        // the app name and verb come from fixed match arms.
        let command = media_control_command("Spotify", "seek", 42.7).unwrap();
        let args: Vec<String> = command
            .get_args()
            .map(|arg| arg.to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            args,
            vec![
                "-e".to_string(),
                "if application \"Spotify\" is running then tell application \"Spotify\" to set player position to 43".to_string()
            ]
        );
        assert!(media_control_command("Spotify\" & do shell script \"id", "next", 0.0).is_err());
        assert!(media_control_command("Music", "toggle", 0.0).is_ok());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn media_control_player_travels_as_argv() {
        let command = media_control_command("spotify", "next", 0.0).unwrap();
        let args: Vec<String> = command
            .get_args()
            .map(|arg| arg.to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            args,
            vec!["-p".to_string(), "spotify".to_string(), "next".to_string()]
        );
    }

    fn probe_temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "paintade-provider-probe-{}-{tag}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// `PAINTADE_APP_SUPPORT_DIR` is process-global: every test that binds a
    /// `DesktopHost` store to a temp dir must hold this lock for its whole
    /// body, or a parallel test's `remove_dir_all` can delete the store out
    /// from under it.
    static APP_SUPPORT_ENV: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn browser_pages_stay_remote_and_off_the_app_origin() {
        let app_origin = Some("http://tauri.localhost");
        for url in [
            "https://example.com",
            "https://example.com/path?q=1",
            "http://localhost:3000",
        ] {
            let url = Url::parse(url).unwrap();
            assert!(
                browser_page_allowed(&url, app_origin),
                "{url} must stay loadable"
            );
        }
        for url in [
            "file:///etc/passwd",
            "javascript:alert(1)",
            "mailto:a@b.c",
            "http://tauri.localhost/index.html", // app origin (Windows/Linux prod)
            "http://tauri.localhost:80/",        // origin includes the default port
            "http://ipc.localhost/ipc",          // Windows IPC channel origin
            "about:blank",
        ] {
            let url = Url::parse(url).unwrap();
            assert!(
                !browser_page_allowed(&url, app_origin),
                "{url} must never load in a research card"
            );
        }
        // A dev-mode app origin (http://localhost:1420) is likewise off-limits.
        let dev_origin = Some("http://localhost:1420");
        let url = Url::parse("http://localhost:1420/").unwrap();
        assert!(!browser_page_allowed(&url, dev_origin));
        let url = Url::parse("http://localhost:1421/").unwrap();
        assert!(browser_page_allowed(&url, dev_origin));
    }

    #[test]
    fn local_preview_fails_closed_without_a_workspace() {
        // Swift `launchPreview` parity: no caller workspace and no active
        // project means the preview has no safe root. $HOME must never
        // substitute — that would let a bridge caller read any .html/.htm
        // under the home directory through the token-gated loopback URL.
        assert!(preview_workspace(None, None).is_err());
        assert_eq!(
            preview_workspace(None, Some("/project".into())).unwrap(),
            "/project"
        );
        assert_eq!(
            preview_workspace(Some("/caller".into()), Some("/project".into())).unwrap(),
            "/caller"
        );
    }

    #[test]
    fn provider_probe_rejects_unsafe_commands() {
        assert!(provider_executable_path("a/b", &[]).is_none());
        assert!(provider_executable_path("a\\b", &[]).is_none());
        assert!(provider_executable_path("bad\u{7}", &[]).is_none());
        assert!(provider_executable_path("", &[]).is_none());
    }

    #[cfg(unix)]
    #[test]
    fn provider_probe_finds_executable_in_extra_dirs() {
        use std::os::unix::fs::PermissionsExt;
        let dir = probe_temp_dir("exec");
        let binary = dir.join("paintade-fake-cli");
        fs::write(&binary, b"#!/bin/sh\nexit 0\n").unwrap();
        let mut permissions = fs::metadata(&binary).unwrap().permissions();
        permissions.set_mode(0o755);
        fs::set_permissions(&binary, permissions).unwrap();
        assert!(
            provider_executable_path("paintade-fake-cli", std::slice::from_ref(&dir)).is_some()
        );

        let plain = dir.join("paintade-fake-cli-plain");
        fs::write(&plain, b"data").unwrap();
        let mut permissions = fs::metadata(&plain).unwrap().permissions();
        permissions.set_mode(0o644);
        fs::set_permissions(&plain, permissions).unwrap();
        assert!(
            provider_executable_path("paintade-fake-cli-plain", std::slice::from_ref(&dir))
                .is_none()
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn provider_probe_searches_real_path() {
        // Lenient: a minimal CI PATH may not carry `sh`; the fallback path
        // normally still does.
        let Some(found) = provider_executable_path("sh", &[]) else {
            return;
        };
        assert!(found.is_file());
    }

    #[test]
    fn editor_path_rejects_traversal_and_absolutes() {
        let workspace = probe_temp_dir("editor-root");
        for raw in [
            "",
            "/etc/passwd",
            "~/notes.txt",
            "..",
            "../outside.txt",
            "a/../b.txt",
            "C:\\windows",
        ] {
            assert!(resolve_editor_path(&workspace, raw).is_err(), "{raw}");
        }
        let _ = fs::remove_dir_all(&workspace);
    }

    #[test]
    fn editor_path_resolves_inside_workspace() {
        let workspace = probe_temp_dir("editor-hit");
        fs::write(workspace.join("note.txt"), b"hi").unwrap();
        let (root, real) = resolve_editor_path(&workspace, "note.txt").unwrap();
        assert_eq!(real, root.join("note.txt"));
        // A file that does not exist yet cannot be opened for editing.
        assert!(resolve_editor_path(&workspace, "missing.txt").is_err());
        let _ = fs::remove_dir_all(&workspace);
    }

    #[test]
    fn wallpaper_source_rejects_bad_extension_and_missing_file() {
        let dir = probe_temp_dir("wallpaper");
        let script = dir.join("run.sh");
        fs::write(&script, b"echo hi").unwrap();
        assert!(validate_wallpaper_source(&script).is_err());
        assert!(validate_wallpaper_source(&dir.join("missing.png")).is_err());
        let image = dir.join("photo.png");
        fs::write(&image, b"png-bytes").unwrap();
        assert_eq!(validate_wallpaper_source(&image).unwrap(), "png");
        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn wallpaper_source_rejects_symlink() {
        use std::os::unix::fs::symlink;
        let dir = probe_temp_dir("wallpaper-link");
        let target = dir.join("real.png");
        fs::write(&target, b"png-bytes").unwrap();
        let link = dir.join("linked.png");
        symlink(&target, &link).unwrap();
        assert!(validate_wallpaper_source(&link).is_err());
        assert!(validate_wallpaper_source(&target).is_ok());
        let _ = fs::remove_dir_all(&dir);
    }

    /// Onboarding "Send example task" regression: `send_user` on a ready
    /// provider hands the body to the session writer and must return; the
    /// durable row then moves to `delivered` when the write receipt lands.
    /// Tauri commands used to run a blocking `write_all` on the main thread —
    /// any internal stall froze the whole app.
    #[cfg(unix)]
    #[test]
    fn send_user_to_ready_provider_completes() {
        let dir = probe_temp_dir("send-user");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        let id = "agent-under-test".to_string();
        let request = SpawnRequest {
            agent_id: id.clone(),
            agent_name: Some("Rumi".into()),
            // Provider stand-in: reprints a `> ` prompt each second and
            // echoes stdin lines back — continuous prompt evidence arms the
            // programmatic input permit like a real provider TUI.
            command: Some(
                "bash -c 'while :; do printf \"\\n> \"; read -t 1 line; echo \"got:$line\"; done'"
                    .into(),
            ),
            provider_label: Some("test".into()),
            launch_timeout: std::time::Duration::from_secs(10),
            ..SpawnRequest::default()
        };
        let (session, rx) = paintade_pty::spawn(request).unwrap();
        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<()>();
        std::thread::spawn(move || {
            let mut announced = false;
            while let Ok(event) = rx.recv() {
                if let paintade_pty::PtyEvent::Status(status) = event {
                    if status.launch_state == paintade_pty::LaunchState::Ready && !announced {
                        announced = true;
                        let _ = ready_tx.send(());
                    }
                }
            }
        });
        host.inner.pty.insert(id.clone(), session);
        host.inner.agents.lock().unwrap().insert(
            id.clone(),
            AgentRuntime {
                card: AgentCard {
                    id: id.clone(),
                    name: "Rumi".into(),
                    provider: "codex".into(),
                    capability: "cli-fallback".into(),
                    permission: "normal".into(),
                    lifecycle: "AGENT · STARTING".into(),
                    detail: "Preparing provider".into(),
                    task_status: "TASK · IDLE".into(),
                    task_detail: "No task assigned".into(),
                    workspace: None,
                    frame: WorldFrame::default(),
                },
                depth: 0,
                spawn_seq: 0,
                mcp_lease: None,
            },
        );
        ready_rx
            .recv_timeout(std::time::Duration::from_secs(15))
            .expect("fake provider never reached ready");
        // One more prompt tick arms the programmatic input permit.
        std::thread::sleep(std::time::Duration::from_millis(1600));
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let worker = host.clone();
        std::thread::spawn(move || {
            let _ =
                done_tx.send(
                    worker.send_user(SendArgs {
                        target: "Rumi".into(),
                        text:
                            "Inspect the current PaintADE workspace and name three important files."
                                .into(),
                        conversation_id: None,
                        reply_to: None,
                    }),
                );
        });
        let result = done_rx
            .recv_timeout(std::time::Duration::from_secs(15))
            .expect("send_user must not hang — this freezes the app");
        let result = result.expect("send_user should deliver");
        assert!(
            matches!(result.status.as_str(), "queued" | "delivered"),
            "unexpected status {}",
            result.status
        );
        // The writer thread's flush receipt moves the durable row to
        // `delivered` once the bytes reach the PTY (~80ms split write).
        let message_id = result.message_id.expect("a message id is returned");
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        loop {
            let row = host_block_on(
                &host.inner.runtime,
                host.inner.store.load_peer_message(&message_id),
            )
            .expect("peer message reloads")
            .expect("peer message exists");
            if row.status == paintade_core::PeerMessageStatus::Delivered {
                break;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "write receipt never marked the row delivered: {:?}",
                row.status
            );
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        let _ = fs::remove_dir_all(&dir);
    }

    /// A quoted JSON string literal for a path — Windows separators would
    /// otherwise read as escape sequences inside handwritten config fixtures.
    fn json_path(path: &Path) -> String {
        serde_json::to_string(&path.display().to_string()).expect("json path")
    }

    #[test]
    fn native_probe_requires_this_helper() {
        let dir = probe_temp_dir("native-config");
        let workspace = dir.join("ws");
        fs::create_dir_all(&workspace).unwrap();
        let helper = dir.join("paintade-mcp");
        fs::write(&helper, b"#!/bin/sh\n").unwrap();
        let helper = fs::canonicalize(&helper).unwrap();
        let ws = workspace.to_str().unwrap();

        // Nothing on disk → not configured; no helper → cannot verify.
        assert_eq!(
            probe_native_config("gemini", Some(ws), Some(&helper)),
            Some(false)
        );
        assert_eq!(probe_native_config("gemini", Some(ws), None), Some(false));
        assert_eq!(
            probe_native_config("gemini", None, Some(&helper)),
            Some(false)
        );
        assert_eq!(
            probe_native_config("grok", Some(ws), Some(&helper)),
            Some(false)
        );

        // A foreign `paintade` command is not a peer channel.
        let agents = workspace.join(".agents");
        fs::create_dir_all(&agents).unwrap();
        let lease = agents.join("mcp_config.json");
        fs::write(
            &lease,
            r#"{"mcpServers": {"paintade": {"command": "/usr/bin/other"}}}"#,
        )
        .unwrap();
        assert_eq!(
            probe_native_config("gemini", Some(ws), Some(&helper)),
            Some(false)
        );

        // An entry invoking this exact helper counts.
        fs::write(
            &lease,
            format!(
                r#"{{"mcpServers": {{"paintade": {{"command": {}}}}}}}"#,
                json_path(&helper)
            ),
        )
        .unwrap();
        assert_eq!(
            probe_native_config("gemini", Some(ws), Some(&helper)),
            Some(true)
        );
        // Qwen reads a different file — the gemini lease must not leak over.
        assert_eq!(
            probe_native_config("qwen", Some(ws), Some(&helper)),
            Some(false)
        );

        let qwen_dir = workspace.join(".qwen");
        fs::create_dir_all(&qwen_dir).unwrap();
        fs::write(
            qwen_dir.join("settings.json"),
            format!(
                r#"{{"mcpServers": {{"paintade": {{"command": {}}}}}}}"#,
                json_path(&helper)
            ),
        )
        .unwrap();
        assert_eq!(
            probe_native_config("qwen", Some(ws), Some(&helper)),
            Some(true)
        );

        // OpenCode: argv-array command in a JSONC project file counts.
        fs::write(
            workspace.join("opencode.jsonc"),
            format!(
                "{{ // comment\n\"mcp\": {{\"paintade\": {{\"command\": [{}],}},}},}}",
                json_path(&helper)
            ),
        )
        .unwrap();
        assert_eq!(
            probe_native_config("opencode", Some(ws), Some(&helper)),
            Some(true)
        );
        fs::write(
            workspace.join("opencode.jsonc"),
            r#"{"mcp": {"paintade": {"command": ["npx", "paintade-mcp"]}}}"#,
        )
        .unwrap();
        fs::remove_file(workspace.join("opencode.json")).ok();
        assert_eq!(
            probe_native_config("opencode", Some(ws), Some(&helper)),
            Some(false)
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn peer_spawn_slot_enforces_depth_and_global_ceilings() {
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        let dir = probe_temp_dir("spawn-slot");
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        let sender = paintade_bridge::AgentIdentity {
            agent_id: "parent".into(),
            name: "Rumi".into(),
            is_orchestrator: false,
        };
        // Unknown sender → not open.
        assert!(host.peer_spawn_slot(&sender).is_err());

        let mut runtime = AgentRuntime {
            card: AgentCard {
                id: "parent".into(),
                name: "Rumi".into(),
                provider: "codex".into(),
                capability: "native-mcp".into(),
                permission: "normal".into(),
                lifecycle: "AGENT · READY".into(),
                detail: String::new(),
                task_status: "TASK · IDLE".into(),
                task_detail: String::new(),
                workspace: Some("/tmp/ws".into()),
                frame: WorldFrame::default(),
            },
            depth: 0,
            spawn_seq: 0,
            mcp_lease: None,
        };
        host.inner
            .agents
            .lock()
            .unwrap()
            .insert("parent".into(), runtime.clone());

        let (workspace, depth) = host.peer_spawn_slot(&sender).unwrap();
        assert_eq!(workspace.as_deref(), Some("/tmp/ws"));
        assert_eq!(depth, 1);

        // A parent at the ceiling cannot delegate further.
        host.inner
            .agents
            .lock()
            .unwrap()
            .get_mut("parent")
            .unwrap()
            .depth = paintade_core::PEER_SPAWN_DEPTH_CEILING;
        assert!(matches!(
            host.peer_spawn_slot(&sender).unwrap_err(),
            PeerError::Conflict(message) if message.contains("depth limit")
        ));

        // Global ceiling: reset the chain depth but fill the delegated pool.
        {
            let mut agents = host.inner.agents.lock().unwrap();
            agents.get_mut("parent").unwrap().depth = 0;
            for index in 0..paintade_core::GLOBAL_SPAWN_CEILING {
                runtime.card.id = format!("child-{index}");
                runtime.depth = 1;
                agents.insert(format!("child-{index}"), runtime.clone());
            }
        }
        assert!(matches!(
            host.peer_spawn_slot(&sender).unwrap_err(),
            PeerError::Conflict(message) if message.contains("global spawn limit")
        ));
    }

    #[test]
    fn capability_downgrades_when_launch_wiring_fails() {
        // `DesktopHost::new` opens a store on the process-global env dir —
        // without the guard it would bind to whichever parallel test's
        // directory leaked in and lock its `sessions.db`.
        let dir = probe_temp_dir("capability-downgrade");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        let workspace = dir.join("ws");
        fs::create_dir_all(&workspace).unwrap();
        let helper = dir.join("paintade-mcp");
        fs::write(&helper, b"#!/bin/sh\n").unwrap();
        let helper = fs::canonicalize(&helper).unwrap();
        let ws = workspace.to_str().unwrap();

        // Gemini: lease refused (e.g. foreign config) → never native.
        let refused = McpOutcome {
            helper: Some(helper.as_path()),
            session_args: None,
            lease_acquired: false,
        };
        assert_ne!(
            host.provider_capability(None, "gemini", Some(ws), Some(refused)),
            "native-mcp"
        );
        // Codex: helper exists but session args failed → no native claim.
        let no_args = McpOutcome {
            helper: Some(helper.as_path()),
            session_args: None,
            lease_acquired: false,
        };
        assert_ne!(
            host.provider_capability(None, "codex", Some(ws), Some(no_args)),
            "native-mcp"
        );
        // Codex with args still reports native through the helper.
        let wired_args = vec![
            "-c".to_string(),
            "mcp_servers.paintade.command=x".to_string(),
        ];
        let wired = McpOutcome {
            helper: Some(helper.as_path()),
            session_args: Some(&wired_args),
            lease_acquired: false,
        };
        assert_eq!(
            host.provider_capability(None, "codex", Some(ws), Some(wired)),
            "native-mcp"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    /// `memory_write` regression: the bridge dispatch is the trust boundary
    /// and must enforce the same scope-id contract as the Swift host —
    /// MCP-side validation is only a hint.
    #[test]
    fn memory_write_enforces_scope_contract() {
        let dir = probe_temp_dir("memory-write");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        let agent = CallerAuthority::Agent(paintade_bridge::AgentIdentity {
            agent_id: "agent-1".to_string(),
            name: "Rumi".to_string(),
            is_orchestrator: false,
        });
        let memory_request = |args: &[(&str, &str)]| Request {
            id: "req".to_string(),
            token: String::new(),
            agent_id: None,
            cmd: "memory_write".to_string(),
            args: args
                .iter()
                .map(|(key, value)| ((*key).to_string(), (*value).to_string()))
                .collect(),
            wants_json: false,
        };
        let write = |request: &Request, authority: &CallerAuthority| {
            host_block_on(&host.inner.runtime, host.write_memory(request, authority))
        };

        // Present-but-invalid scope ids are rejected, not silently stored.
        let long_id = "x".repeat(paintade_core::MAX_CONVERSATION_ID_LENGTH + 1);
        let bad = memory_request(&[
            ("scope", "thread"),
            ("key", "k"),
            ("value", "v"),
            ("conversation_id", &long_id),
        ]);
        let response = write(&bad, &CallerAuthority::User);
        assert!(!response.ok);
        assert_eq!(response.error, Some(ErrorCode::InvalidArgs));

        // scope_id and conversation_id may not disagree.
        let conflict = memory_request(&[
            ("scope", "thread"),
            ("key", "k"),
            ("value", "v"),
            ("scope_id", "thread-a"),
            ("conversation_id", "thread-b"),
        ]);
        assert!(!write(&conflict, &CallerAuthority::User).ok);

        // Thread scope requires a conversation id — no silent "workspace".
        let threadless = memory_request(&[("scope", "thread"), ("key", "k"), ("value", "v")]);
        let response = write(&threadless, &CallerAuthority::User);
        assert!(!response.ok);
        assert_eq!(response.error, Some(ErrorCode::InvalidArgs));

        // User authority writing agent scope must name the agent.
        let orphan = memory_request(&[("scope", "agent"), ("key", "k"), ("value", "v")]);
        assert!(!write(&orphan, &CallerAuthority::User).ok);

        // An agent may omit scope_id and still file under its own id.
        let own = memory_request(&[("scope", "agent"), ("key", "k"), ("value", "v")]);
        let response = write(&own, &agent);
        assert!(
            response.ok,
            "agent default scope write failed: {response:?}"
        );
        assert_eq!(
            response.data.as_ref().and_then(|d| d.get("scopeID")),
            Some(&Value::String("agent-1".to_string()))
        );

        // An agent may not file under another agent's scope.
        let foreign = memory_request(&[
            ("scope", "agent"),
            ("key", "k"),
            ("value", "v"),
            ("scope_id", "agent-2"),
        ]);
        let response = write(&foreign, &agent);
        assert!(!response.ok);
        assert_eq!(response.error, Some(ErrorCode::Unauthorized));

        // Shared scope ignores a supplied scope id and pins "workspace".
        let shared = memory_request(&[
            ("scope", "shared"),
            ("key", "k"),
            ("value", "v"),
            ("scope_id", "bogus"),
        ]);
        let response = write(&shared, &CallerAuthority::User);
        assert!(response.ok);
        assert_eq!(
            response.data.as_ref().and_then(|d| d.get("scopeID")),
            Some(&Value::String(
                paintade_core::SHARED_MEMORY_SCOPE_ID.to_string()
            ))
        );

        let _ = fs::remove_dir_all(&dir);
    }

    /// `voice_memory_read` parity with the bridge/index surfaces: reserved
    /// `paintade.*` keys stay hidden from the voice model while user notes
    /// remain readable.
    #[test]
    fn voice_memory_read_hides_reserved_keys() {
        let dir = probe_temp_dir("voice-memory-read");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        host_block_on(
            &host.inner.runtime,
            host.voice_memory_write("paintade.sticky".into(), "sticky".into()),
        )
        .expect("reserved write");
        host_block_on(
            &host.inner.runtime,
            host.voice_memory_write("note.tests".into(), "vitest".into()),
        )
        .expect("note write");
        let entries = host_block_on(&host.inner.runtime, host.voice_memory_read(None, 20));
        assert!(entries.iter().any(|e| e.key == "note.tests"));
        assert!(!entries.iter().any(|e| e.key == "paintade.sticky"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn requested_spawn_names_get_numbered_uniqueness() {
        let taken = vec!["Keno".to_string(), "Keno 2".to_string()];
        // Base taken → numbered variant (Swift `uniqueName` parity).
        assert_eq!(spawn_display_name(Some("Keno"), &taken), "Keno 3");
        // Case-insensitive collision — "keno" resolves the same as "Keno".
        assert_eq!(
            spawn_display_name(Some("KENO"), &["keno".to_string()]),
            "KENO 2"
        );
        // A free requested name passes through untouched.
        assert_eq!(spawn_display_name(Some("Custom"), &taken), "Custom");
        // Missing or blank requests still draw a free pool callsign.
        assert_eq!(spawn_display_name(None, &taken), "Piko");
        assert_eq!(spawn_display_name(Some("   "), &taken), "Piko");
    }

    #[test]
    fn bridge_dispatch_is_audited_with_resolved_authority() {
        let dir = probe_temp_dir("audit-dispatch");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        host.inner.agents.lock().unwrap().insert(
            "agent-1".to_string(),
            AgentRuntime {
                card: AgentCard {
                    id: "agent-1".into(),
                    name: "Nemi".into(),
                    provider: "codex".into(),
                    capability: "cli-fallback".into(),
                    permission: "normal".into(),
                    lifecycle: "AGENT · STARTING".into(),
                    detail: "Preparing provider".into(),
                    task_status: "TASK · IDLE".into(),
                    task_detail: "No task assigned".into(),
                    workspace: None,
                    frame: WorldFrame::default(),
                },
                depth: 0,
                spawn_seq: 0,
                mcp_lease: None,
            },
        );
        let identity = CallerAuthority::Agent(paintade_bridge::AgentIdentity {
            agent_id: "agent-1".into(),
            name: "Nemi".into(),
            is_orchestrator: false,
        });
        let context = DispatchContext::new(Arc::clone(&host.inner.store));
        // A claimed agent_id that disagrees with the resolved token identity
        // is audited as a spoof attempt, never trusted.
        let response = host_block_on(
            &host.inner.runtime,
            host.dispatch_bridge(
                Request {
                    id: "req-1".into(),
                    token: String::new(),
                    agent_id: Some("spoofed-id".into()),
                    cmd: "agents".into(),
                    args: std::collections::BTreeMap::new(),
                    wants_json: true,
                },
                identity.clone(),
                context.clone(),
            ),
        );
        assert!(response.ok);
        // Self-send by own display name is refused through `is_self_send`.
        let self_send = host_block_on(
            &host.inner.runtime,
            host.dispatch_bridge(
                Request {
                    id: "req-2".into(),
                    token: String::new(),
                    agent_id: None,
                    cmd: "peer_send".into(),
                    args: std::collections::BTreeMap::from([
                        ("to".to_string(), "Nemi".to_string()),
                        ("text".to_string(), "hi".to_string()),
                    ]),
                    wants_json: true,
                },
                identity,
                context,
            ),
        );
        assert!(!self_send.ok);
        assert_eq!(self_send.error, Some(ErrorCode::InvalidArgs));

        let content = fs::read_to_string(dir.join("audit.jsonl")).unwrap();
        assert!(
            content.contains("\"action\":\"bridge.identity-mismatch\""),
            "missing identity-mismatch audit: {content}"
        );
        assert!(content.contains("\"outcome\":\"spoof-attempt\""));
        assert!(content.contains("\"action\":\"bridge.agents\""));
        assert!(content.contains("\"source\":\"Nemi\""));
        assert!(content.contains("\"action\":\"bridge.peer_send\""));
        assert!(content.contains("\"outcome\":\"error:invalidArgs\""));
        // The authenticated bridge call is launch evidence — the card left
        // STARTING and the upgrade itself is audited.
        assert!(content.contains("\"action\":\"agent.ready\""));
        assert_eq!(
            host.inner.agents.lock().unwrap()["agent-1"].card.lifecycle,
            "AGENT · READY"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    /// The provider env's `PAINTADE_SESSION_START` must be byte-identical to
    /// the string the bridge writes into `session.json` and recomputes in
    /// `is_live`. A format split between the crates (e.g. a `win-filetime:`
    /// prefix on only one side) makes every agent bridge call fail.
    #[test]
    fn process_identity_matches_across_pty_and_bridge() {
        let pid = std::process::id();
        let pty_start = paintade_pty::start_time(pid).expect("pty identity");
        let bridge_start = SystemLiveness.start_of(pid).expect("bridge identity");
        assert_eq!(pty_start, bridge_start);
    }

    /// Inbox regression: the consuming pull must mark read only the prefix
    /// that fits the wire budget. Previously the whole batch was consumed
    /// first and then dropped by the response encoder — the unencoded rows
    /// stayed marked-read and were never delivered again.
    #[test]
    fn agent_inbox_consumes_only_what_fits() {
        let dir = probe_temp_dir("agent-inbox-budget");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        for index in 0..50 {
            let saved = host_block_on(
                &host.inner.runtime,
                host.inner.store.save_peer_message(&PeerMessage {
                    id: format!("msg-{index:02}"),
                    sender_agent_id: Some("agent-2".into()),
                    sender_name: "Keno".into(),
                    target_agent_id: "agent-1".into(),
                    target_name: "Nemi".into(),
                    body: "x".repeat(12_000),
                    conversation_id: None,
                    reply_to_id: None,
                    status: PeerMessageStatus::Queued,
                    created_at: 1_700.0 + f64::from(index),
                    delivered_at: None,
                    inbox_read_at: None,
                    completed_at: None,
                    error: None,
                }),
            );
            assert!(saved);
        }
        let inbox_request = |id: &str| Request {
            id: id.into(),
            token: String::new(),
            agent_id: None,
            cmd: "peer_inbox".into(),
            args: std::collections::BTreeMap::from([("limit".into(), "50".into())]),
            wants_json: true,
        };
        let first = host_block_on(
            &host.inner.runtime,
            host.agent_inbox(inbox_request("req-1"), "agent-1"),
        );
        assert!(first.ok, "{first:?}");
        let encoded = paintade_bridge::encode_response(&first);
        assert!(encoded.len() <= paintade_bridge::MAXIMUM_RESPONSE_BYTES);
        let shown = first
            .data
            .as_ref()
            .and_then(Value::as_array)
            .map(Vec::len)
            .unwrap_or(0);
        assert!(shown > 0 && shown < 50, "shown={shown}");
        assert!(
            first
                .message
                .as_deref()
                .unwrap_or_default()
                .contains("more remain"),
            "budget-truncated pull must hint at the unread remainder: {first:?}"
        );
        // The remainder stays unread and is delivered by the next pull.
        let unread = host_block_on(
            &host.inner.runtime,
            host.inner.store.load_peer_messages(&PeerMessageQuery {
                target_agent_id: Some("agent-1".into()),
                unread_only: true,
                non_terminal_only: true,
                ..PeerMessageQuery::default()
            }),
        )
        .expect("unread query");
        assert_eq!(unread.len(), 50 - shown);
        let second = host_block_on(
            &host.inner.runtime,
            host.agent_inbox(inbox_request("req-2"), "agent-1"),
        );
        assert!(second.ok);
        let rest = second
            .data
            .as_ref()
            .and_then(Value::as_array)
            .map(Vec::len)
            .unwrap_or(0);
        assert_eq!(rest, 50 - shown);
        assert!(
            !second
                .message
                .as_deref()
                .unwrap_or_default()
                .contains("more remain"),
            "final pull must not claim a remainder: {second:?}"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    /// An unread backlog beyond `limit` must still be reported even when the
    /// delivered batch fits the wire budget exactly.
    #[test]
    fn agent_inbox_reports_backlog_beyond_limit() {
        let dir = probe_temp_dir("agent-inbox-backlog");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        for index in 0..52 {
            let saved = host_block_on(
                &host.inner.runtime,
                host.inner.store.save_peer_message(&PeerMessage {
                    id: format!("msg-{index:02}"),
                    sender_agent_id: Some("agent-2".into()),
                    sender_name: "Keno".into(),
                    target_agent_id: "agent-1".into(),
                    target_name: "Nemi".into(),
                    body: format!("short-{index}"),
                    conversation_id: None,
                    reply_to_id: None,
                    status: PeerMessageStatus::Queued,
                    created_at: 1_700.0 + f64::from(index),
                    delivered_at: None,
                    inbox_read_at: None,
                    completed_at: None,
                    error: None,
                }),
            );
            assert!(saved);
        }
        let response = host_block_on(
            &host.inner.runtime,
            host.agent_inbox(
                Request {
                    id: "req-1".into(),
                    token: String::new(),
                    agent_id: None,
                    cmd: "peer_inbox".into(),
                    args: std::collections::BTreeMap::from([("limit".into(), "50".into())]),
                    wants_json: true,
                },
                "agent-1",
            ),
        );
        assert!(response.ok, "{response:?}");
        let shown = response
            .data
            .as_ref()
            .and_then(Value::as_array)
            .map(Vec::len)
            .unwrap_or(0);
        assert_eq!(shown, 50);
        assert!(
            response
                .message
                .as_deref()
                .unwrap_or_default()
                .contains("more remain"),
            "backlog beyond the fetch window must be reported: {response:?}"
        );
        let unread = host_block_on(
            &host.inner.runtime,
            host.inner.store.load_peer_messages(&PeerMessageQuery {
                target_agent_id: Some("agent-1".into()),
                unread_only: true,
                non_terminal_only: true,
                ..PeerMessageQuery::default()
            }),
        )
        .expect("unread query");
        assert_eq!(unread.len(), 2);
        let _ = fs::remove_dir_all(&dir);
    }

    /// Wire-codec parity: a `peer_send` body that passes the 20_000-char arg
    /// cap but exceeds the 12_000-char semantic limit must surface as
    /// `invalidArgs`, not `malformed`.
    #[test]
    fn oversize_peer_send_is_invalid_args_not_malformed() {
        let dir = probe_temp_dir("peer-send-limit");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        host.inner.agents.lock().unwrap().insert(
            "agent-2".to_string(),
            AgentRuntime {
                card: AgentCard {
                    id: "agent-2".into(),
                    name: "Keno".into(),
                    provider: "codex".into(),
                    capability: "cli-fallback".into(),
                    permission: "normal".into(),
                    lifecycle: "AGENT · READY".into(),
                    detail: String::new(),
                    task_status: "TASK · IDLE".into(),
                    task_detail: String::new(),
                    workspace: None,
                    frame: WorldFrame::default(),
                },
                depth: 0,
                spawn_seq: 0,
                mcp_lease: None,
            },
        );
        let identity = CallerAuthority::Agent(paintade_bridge::AgentIdentity {
            agent_id: "agent-1".into(),
            name: "Nemi".into(),
            is_orchestrator: false,
        });
        let response = host_block_on(
            &host.inner.runtime,
            host.dispatch_bridge(
                Request {
                    id: "req-big".into(),
                    token: String::new(),
                    agent_id: None,
                    cmd: "peer_send".into(),
                    args: std::collections::BTreeMap::from([
                        ("to".into(), "Keno".into()),
                        ("text".into(), "x".repeat(12_001)),
                    ]),
                    wants_json: true,
                },
                identity,
                DispatchContext::new(Arc::clone(&host.inner.store)),
            ),
        );
        assert!(!response.ok);
        assert_eq!(response.error, Some(ErrorCode::InvalidArgs));
        let _ = fs::remove_dir_all(&dir);
    }

    /// Dragging a research card must queue a debounced write instead of a
    /// full layout transaction per pointermove — and the snapshot overlay
    /// already reports the drag position so the card does not flicker back.
    #[test]
    fn browser_frame_updates_are_debounced_and_visible_immediately() {
        let dir = probe_temp_dir("browser-frame");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        let browser = StoredBrowser {
            id: "browser-1".into(),
            url: "https://example.com".into(),
            title: "Example".into(),
            source_name: None,
            x: 10.0,
            y: 10.0,
            width: 640.0,
            height: 480.0,
            world_x: None,
            world_y: None,
            world_width: None,
            world_height: None,
            is_local_preview: false,
        };
        host_block_on(
            &host.inner.runtime,
            host.inner
                .store
                .save_layout(&[], std::slice::from_ref(&browser)),
        )
        .unwrap();
        host.update_browser_frame(
            "browser-1",
            WorldFrame {
                x: 500.0,
                y: 420.0,
                width: 700.0,
                height: 520.0,
            },
        )
        .unwrap();

        // Queued only — the durable row is untouched until the debounce
        // lands — but the read overlay already reports the drag position.
        assert!(host
            .inner
            .pending_browser_frames
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains_key("browser-1"));
        let stored = host_block_on(&host.inner.runtime, host.inner.store.load_browsers()).unwrap();
        assert_eq!(stored[0].x, 10.0);
        let visible = host.all_browsers().unwrap();
        assert_eq!(visible[0].x, 500.0);

        host.save_layout_now().unwrap();
        assert!(host
            .inner
            .pending_browser_frames
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_empty());
        let persisted =
            host_block_on(&host.inner.runtime, host.inner.store.load_browsers()).unwrap();
        assert_eq!(persisted[0].x, 500.0);
        let _ = fs::remove_dir_all(&dir);
    }

    /// Persist-first close: when the card-free layout cannot be written the
    /// card is restored to the live map instead of resurrecting as a zombie
    /// on the next launch — `rollbackSpawn` parity.
    #[test]
    fn close_agent_now_keeps_the_card_when_persistence_is_dead() {
        let dir = probe_temp_dir("close-dead-store");
        // A too-new schema version fails closed at open, so every store call
        // reports Unavailable without touching the file.
        let mut bytes = vec![0u8; 128];
        bytes[..16].copy_from_slice(b"SQLite format 3\0");
        bytes[60..64].copy_from_slice(&99_i32.to_be_bytes());
        fs::write(dir.join("sessions.db"), bytes).unwrap();
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        assert!(!host_block_on(
            &host.inner.runtime,
            host.inner.store.is_operational()
        ));
        host.inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                "agent-1".to_string(),
                AgentRuntime {
                    card: AgentCard {
                        id: "agent-1".into(),
                        name: "Nemi".into(),
                        provider: "codex".into(),
                        capability: "cli-fallback".into(),
                        permission: "normal".into(),
                        lifecycle: "AGENT · READY".into(),
                        detail: String::new(),
                        task_status: "TASK · IDLE".into(),
                        task_detail: String::new(),
                        workspace: None,
                        frame: WorldFrame::default(),
                    },
                    depth: 0,
                    spawn_seq: 0,
                    mcp_lease: None,
                },
            );
        assert!(host.close_agent_now("agent-1").is_err());
        assert!(host
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains_key("agent-1"));
        // Queued drag frames survive a failed write for the next retry.
        host.update_browser_frame(
            "ghost",
            WorldFrame {
                x: 1.0,
                y: 1.0,
                width: 400.0,
                height: 300.0,
            },
        )
        .unwrap();
        assert!(host.save_layout_now().is_err());
        assert!(host
            .inner
            .pending_browser_frames
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains_key("ghost"));
        let _ = fs::remove_dir_all(&dir);
    }

    /// A `close` that lands after a racing removal is not a failure — the
    /// asked-for state (card gone) already holds. Likewise a late frame
    /// update from an unmounting card is a no-op, and `snapshot()` still
    /// reports the dead store via `persistence_ok` without queueing on it.
    #[test]
    fn duplicate_close_and_stale_frame_update_are_noops() {
        let dir = probe_temp_dir("close-idempotent");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        assert!(host.close_agent_now("agent-1").is_ok());
        host.update_frame(
            "agent-1",
            WorldFrame {
                x: 1.0,
                y: 1.0,
                width: 400.0,
                height: 300.0,
            },
        )
        .unwrap();
        let snapshot = host.snapshot();
        assert!(snapshot.persistence_ok);
        assert!(snapshot.agents.is_empty());
        let _ = fs::remove_dir_all(&dir);
    }

    /// The happy path: the persisted window row is removed before the
    /// session teardown runs, so the next launch cannot resurrect the card.
    #[test]
    fn close_agent_now_persists_removal_before_teardown() {
        let dir = probe_temp_dir("close-live-store");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        let window = StoredWindow {
            provider_id: "codex".into(),
            name: "Nemi".into(),
            x: 10.0,
            y: 10.0,
            width: 600.0,
            height: 400.0,
            workspace: None,
            world_x: None,
            world_y: None,
            world_width: None,
            world_height: None,
            id: Some("agent-1".into()),
        };
        host_block_on(
            &host.inner.runtime,
            host.inner
                .store
                .save_layout(std::slice::from_ref(&window), &[]),
        )
        .unwrap();
        host.inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                "agent-1".to_string(),
                AgentRuntime {
                    card: AgentCard {
                        id: "agent-1".into(),
                        name: "Nemi".into(),
                        provider: "codex".into(),
                        capability: "cli-fallback".into(),
                        permission: "normal".into(),
                        lifecycle: "AGENT · READY".into(),
                        detail: String::new(),
                        task_status: "TASK · IDLE".into(),
                        task_detail: String::new(),
                        workspace: None,
                        frame: WorldFrame::default(),
                    },
                    depth: 0,
                    spawn_seq: 0,
                    mcp_lease: None,
                },
            );
        host.close_agent_now("agent-1").unwrap();
        assert!(host
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_empty());
        assert!(
            host_block_on(&host.inner.runtime, host.inner.store.load_windows())
                .unwrap()
                .is_empty()
        );
        let _ = fs::remove_dir_all(&dir);
    }

    /// `peerErrorCode` parity — the kebab-case labels the bridge puts in
    /// `initialMessageError` must match the Swift wire contract.
    #[test]
    fn peer_error_codes_match_swift_wire_labels() {
        assert_eq!(peer_error_code(&PeerError::Unauthorized), "unauthorized");
        assert_eq!(
            peer_error_code(&PeerError::InvalidArgs("x".into())),
            "invalid-args"
        );
        assert_eq!(peer_error_code(&PeerError::NotFound), "not-found");
        assert_eq!(
            peer_error_code(&PeerError::Conflict("x".into())),
            "conflict"
        );
        assert_eq!(peer_error_code(&PeerError::Persistence), "persistence");
        assert_eq!(peer_error_code(&PeerError::Delivery("x")), "unavailable");
    }

    /// Spoken terminal phrases only cover user/voice tasks — agent-internal
    /// peer chatter and non-terminal transitions stay silent.
    #[test]
    fn task_terminal_phrase_only_speaks_user_task_outcomes() {
        let message = |sender: Option<&str>, status: PeerMessageStatus| PeerMessage {
            id: "m1".into(),
            sender_agent_id: sender.map(str::to_string),
            sender_name: "user".into(),
            target_agent_id: "agent-1".into(),
            target_name: "Keno".into(),
            body: "task".into(),
            conversation_id: None,
            reply_to_id: None,
            status,
            created_at: 0.0,
            delivered_at: None,
            inbox_read_at: None,
            completed_at: None,
            error: None,
        };
        assert_eq!(
            DesktopHost::task_terminal_phrase(&message(None, PeerMessageStatus::Complete)),
            Some("Keno completed the task".to_string())
        );
        assert_eq!(
            DesktopHost::task_terminal_phrase(&message(None, PeerMessageStatus::Failed)),
            Some("Keno could not complete the task".to_string())
        );
        for status in [
            PeerMessageStatus::Queued,
            PeerMessageStatus::Delivered,
            PeerMessageStatus::Processing,
        ] {
            assert_eq!(
                DesktopHost::task_terminal_phrase(&message(None, status)),
                None
            );
            assert_eq!(
                DesktopHost::task_terminal_phrase(&message(Some("agent-2"), status)),
                None
            );
        }
        assert_eq!(
            DesktopHost::task_terminal_phrase(&message(
                Some("agent-2"),
                PeerMessageStatus::Complete
            )),
            None
        );
    }

    /// The announce fires exactly once: only the emit that first lands the
    /// row on a terminal state speaks. A same-status `peer_complete`
    /// retry (`prior == status`) and plain re-broadcasts (`prior = None`)
    /// must stay silent or every retry would double the phrase and the
    /// OS notification.
    #[test]
    fn announced_phrase_only_fires_on_the_real_transition() {
        let message = |status: PeerMessageStatus| PeerMessage {
            id: "m1".into(),
            sender_agent_id: None,
            sender_name: "user".into(),
            target_agent_id: "agent-1".into(),
            target_name: "Keno".into(),
            body: "task".into(),
            conversation_id: None,
            reply_to_id: None,
            status,
            created_at: 0.0,
            delivered_at: None,
            inbox_read_at: None,
            completed_at: None,
            error: None,
        };
        let complete = message(PeerMessageStatus::Complete);
        // Genuine transitions announce.
        assert_eq!(
            DesktopHost::announced_phrase(Some(PeerMessageStatus::Processing), &complete),
            Some("Keno completed the task".to_string())
        );
        assert_eq!(
            DesktopHost::announced_phrase(Some(PeerMessageStatus::Delivered), &complete),
            Some("Keno completed the task".to_string())
        );
        // The same-status retry and the re-broadcast stay silent.
        assert_eq!(
            DesktopHost::announced_phrase(Some(PeerMessageStatus::Complete), &complete),
            None
        );
        assert_eq!(DesktopHost::announced_phrase(None, &complete), None);
        // Non-terminal rows never announce regardless of prior.
        assert_eq!(
            DesktopHost::announced_phrase(
                Some(PeerMessageStatus::Queued),
                &message(PeerMessageStatus::Delivered)
            ),
            None
        );
    }

    /// A repeated `peer_complete` on an already-terminal row is an
    /// idempotent no-op: it reports success but must not rewrite the row —
    /// in particular it must not clobber a stored `error`.
    #[test]
    fn complete_peer_message_same_status_is_a_noop() {
        // Store-level regression — bound to an explicit path instead of the
        // process-global env dir so no parallel host can share the file.
        let dir = probe_temp_dir("peer-complete-idempotent");
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let store = runtime.block_on(SessionStore::open(paintade_core::sessions_db(&dir)));
        let saved = runtime.block_on(store.save_peer_message(&PeerMessage {
            id: "msg-1".into(),
            sender_agent_id: Some("agent-2".into()),
            sender_name: "Keno".into(),
            target_agent_id: "agent-1".into(),
            target_name: "Nemi".into(),
            body: "task".into(),
            conversation_id: None,
            reply_to_id: None,
            status: PeerMessageStatus::Delivered,
            created_at: 1_700.0,
            delivered_at: Some(1_701.0),
            inbox_read_at: Some(1_702.0),
            completed_at: None,
            error: None,
        }));
        assert!(saved);
        let first = runtime
            .block_on(store.complete_peer_message(
                "msg-1",
                PeerMessageStatus::Failed,
                PeerMessageStatus::Delivered,
                Some("provider crashed"),
                1_703.0,
            ))
            .expect("first completion");
        assert!(first.applied);
        assert_eq!(first.message.status, PeerMessageStatus::Failed);
        assert_eq!(first.message.error.as_deref(), Some("provider crashed"));
        // The same-status retry succeeds without touching the row.
        let second = runtime
            .block_on(store.complete_peer_message(
                "msg-1",
                PeerMessageStatus::Failed,
                PeerMessageStatus::Failed,
                None,
                1_704.0,
            ))
            .expect("idempotent retry");
        assert_eq!(second.message.status, PeerMessageStatus::Failed);
        assert_eq!(second.message.error.as_deref(), Some("provider crashed"));
        assert_eq!(second.message.completed_at, first.message.completed_at);
        // A stale-observed retry converges through the CAS-miss path: it
        // reports success and the row, but `applied` is false — the caller
        // did not land the transition and must not announce it.
        let raced = runtime
            .block_on(store.complete_peer_message(
                "msg-1",
                PeerMessageStatus::Failed,
                PeerMessageStatus::Delivered,
                None,
                1_705.0,
            ))
            .expect("converged retry");
        assert!(!raced.applied);
        assert_eq!(raced.message.status, PeerMessageStatus::Failed);
        assert_eq!(raced.message.error.as_deref(), Some("provider crashed"));
        // A *different* terminal status is still rejected by the CAS.
        let conflict = runtime.block_on(store.complete_peer_message(
            "msg-1",
            PeerMessageStatus::Complete,
            PeerMessageStatus::Failed,
            None,
            1_706.0,
        ));
        assert!(conflict.is_err());
        let _ = fs::remove_dir_all(&dir);
    }

    /// Minimal live-map card for host tests — a real `AgentRuntime` with a
    /// provider card, no PTY (deliveries to it simply fail, like a dead
    /// provider would).
    fn test_agent(id: &str, name: &str, provider: &str) -> AgentRuntime {
        AgentRuntime {
            card: AgentCard {
                id: id.into(),
                name: name.into(),
                provider: provider.into(),
                capability: "cli-fallback".into(),
                permission: "normal".into(),
                lifecycle: "AGENT · READY".into(),
                detail: String::new(),
                task_status: "TASK · IDLE".into(),
                task_detail: String::new(),
                workspace: None,
                frame: WorldFrame::default(),
            },
            depth: 0,
            spawn_seq: 0,
            mcp_lease: None,
        }
    }

    /// `controller(named:)`/`Phonetics.resolve` parity for the voice surface:
    /// exact id/name wins, then a unique id prefix, then edit distance, then
    /// a unique Kölner code — a Germanized STT spelling ("Kino" for Keno)
    /// resolves to the real card, while an ambiguous or unrelated word
    /// resolves nothing.
    #[test]
    fn voice_resolve_agent_rescues_stt_drift() {
        let dir = probe_temp_dir("voice-resolve");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        {
            let mut agents = host.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            agents.insert(
                "agent-one-id".to_string(),
                test_agent("agent-one-id", "Keno", "codex"),
            );
            agents.insert(
                "agent-two-id".to_string(),
                test_agent("agent-two-id", "Tavi", "codex"),
            );
        }

        // Exact tiers stay deterministic: ids and case-insensitive names.
        assert_eq!(
            host.voice_resolve_agent("agent-two-id").map(|card| card.id),
            Some("agent-two-id".to_string())
        );
        assert_eq!(
            host.voice_resolve_agent("KENO").map(|card| card.name),
            Some("Keno".to_string())
        );

        // A unique id prefix (≥ 8 chars) resolves like in Swift.
        assert_eq!(
            host.voice_resolve_agent("agent-two").map(|card| card.name),
            Some("Tavi".to_string())
        );

        // The reported STT drift: one substitution lands in the distance tier.
        assert_eq!(
            host.voice_resolve_agent("Kino").map(|card| card.id),
            Some("agent-one-id".to_string())
        );

        // Unrelated words and sub-2-char inputs resolve nothing.
        assert!(host.voice_resolve_agent("rockt").is_none());
        assert!(host.voice_resolve_agent("k").is_none());

        // The shared resolver (peer sends, CLI, commands) carries the same
        // id/prefix/name tiers — only the Kölner tier is voice-specific.
        assert_eq!(
            host.resolve_target("Kino").map(|card| card.id).ok(),
            Some("agent-one-id".to_string())
        );
        assert!(host.resolve_target("agent-o").is_err()); // prefix too short
    }

    /// The distance rescue refuses ties: "keno2" is one edit from both
    /// "Keno" and "Keno 2" — the resolver must not pick arbitrarily.
    #[test]
    fn resolve_target_refuses_ambiguous_fuzzy() {
        let dir = probe_temp_dir("resolve-tie");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        {
            let mut agents = host.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            agents.insert("a-1".to_string(), test_agent("a-1", "Keno", "codex"));
            agents.insert("a-2".to_string(), test_agent("a-2", "Keno 2", "codex"));
        }
        assert!(host.resolve_target("keno2").is_err());
        assert!(host.voice_resolve_agent("keno2").is_none());
        // …while the unambiguous drift still resolves.
        assert_eq!(
            host.resolve_target("kenoo").map(|card| card.id).ok(),
            Some("a-1".to_string())
        );
    }

    /// `rename <name> to <new>` — the card, the persisted layout and the
    /// bridge identity move together; a duplicate name is rejected before
    /// anything changes.
    #[test]
    fn rename_agent_updates_card_registry_and_rejects_duplicates() {
        let dir = probe_temp_dir("rename-agent");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        {
            let mut agents = host.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            agents.insert(
                "agent-1".to_string(),
                test_agent("agent-1", "Keno", "codex"),
            );
            agents.insert(
                "agent-2".to_string(),
                test_agent("agent-2", "Nemi", "codex"),
            );
        }
        let token = host
            .inner
            .bridge_registry
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .register("agent-1", "Keno", false);

        let result = host.rename_agent("agent-1", "Foxtrot").unwrap();
        assert_eq!(result.status, "renamed");
        assert_eq!(
            host.inner
                .agents
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get("agent-1")
                .map(|agent| agent.card.name.clone()),
            Some("Foxtrot".to_string())
        );
        // The bridge token survives the rename — the identity only swaps
        // the display name peers resolve.
        assert_eq!(
            host.inner
                .bridge_registry
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .resolve(&token)
                .map(|identity| identity.name),
            Some("Foxtrot".to_string())
        );
        // Duplicate display names are rejected, and nothing moved.
        assert!(host.rename_agent("agent-2", "Foxtrot").is_err());
        assert!(host.rename_agent("agent-1", "").is_err());
        assert!(host.rename_agent("agent-404", "Nobody").is_err());
        let _ = fs::remove_dir_all(&dir);
    }

    /// `all:` with no provider cards is NotFound; with cards a safe text
    /// fans out per-card (delivery fails without a PTY, like a dead
    /// provider — the report stays honest) and a dangerous text arms one
    /// shared confirmation slot for the whole batch.
    #[test]
    fn broadcast_targets_providers_and_arms_one_slot() {
        let dir = probe_temp_dir("broadcast");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        assert!(host.broadcast_user("status?").is_err());
        {
            let mut agents = host.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            agents.insert(
                "agent-1".to_string(),
                test_agent("agent-1", "Keno", "codex"),
            );
            agents.insert(
                "agent-2".to_string(),
                test_agent("agent-2", "Nemi", "claude"),
            );
            // A plain shell card must never receive a task broadcast.
            agents.insert(
                "agent-3".to_string(),
                test_agent("agent-3", "Shell", "terminal"),
            );
        }
        // Safe text delivers immediately — without live PTYs every write
        // fails, and the report says so instead of claiming success.
        let result = host.broadcast_user("commit your work").unwrap();
        assert_eq!(result.status, "partial");
        assert!(result.message.contains("Keno"));
        assert!(result.message.contains("Nemi"));
        assert!(!result.message.contains("Shell"));
        // Dangerous text arms the shared slot once for the whole fanout.
        let gated = host.broadcast_user("rm -rf /").unwrap();
        assert_eq!(gated.status, "confirmation");
        let question = gated.confirmation.expect("a confirmation question");
        for id in ["agent-1", "agent-2"] {
            assert_eq!(
                host.inner
                    .agents
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(id)
                    .map(|agent| agent.card.task_status.clone()),
                Some("TASK · CREATED".to_string())
            );
        }
        // A second gated action bounces off the armed slot.
        assert!(host.broadcast_user("sudo halt").is_err());
        // "no" cancels the batch and restores every card's task status.
        let cancelled = host.confirm(&question.handle, false).unwrap();
        assert_eq!(cancelled.status, "cancelled");
        for id in ["agent-1", "agent-2"] {
            assert_eq!(
                host.inner
                    .agents
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(id)
                    .map(|agent| agent.card.task_status.clone()),
                Some("TASK · IDLE".to_string())
            );
        }
        let _ = fs::remove_dir_all(&dir);
    }

    /// Broadcast expiry regression: the armed fanout parks every target at
    /// `TASK · CREATED` — when the slot's TTL fires (scheduled or lazy),
    /// every card must return to `TASK · IDLE`, not stay stuck forever.
    /// The explicit "no" path already did this; the timeout path did not.
    #[test]
    fn broadcast_expiry_restores_every_card() {
        let dir = probe_temp_dir("broadcast-expiry");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        // A 50ms TTL stands in for the 20-second default — the expire call
        // below then takes the real timeout path.
        *host
            .inner
            .confirmation
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = ConfirmationCoordinator::with_ttl(0.05);
        host.inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .confirm_mode = "always".into();
        {
            let mut agents = host.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            agents.insert(
                "agent-1".to_string(),
                test_agent("agent-1", "Keno", "codex"),
            );
            agents.insert(
                "agent-2".to_string(),
                test_agent("agent-2", "Nemi", "claude"),
            );
        }
        let gated = host.broadcast_user("status?").unwrap();
        assert_eq!(gated.status, "confirmation");
        for id in ["agent-1", "agent-2"] {
            assert_eq!(
                host.inner
                    .agents
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(id)
                    .map(|agent| agent.card.task_status.clone()),
                Some("TASK · CREATED".to_string())
            );
        }
        std::thread::sleep(std::time::Duration::from_millis(120));
        host.expire_confirmation();
        for id in ["agent-1", "agent-2"] {
            let agents = host.inner.agents.lock().unwrap_or_else(|e| e.into_inner());
            let card = &agents.get(id).expect("card still open").card;
            assert_eq!(card.task_status, "TASK · IDLE");
            assert_eq!(card.task_detail, "No task assigned");
        }
        let _ = fs::remove_dir_all(&dir);
    }

    /// A stale handle (expired, then a new action re-armed) must never
    /// consume the newer pending action.
    #[test]
    fn confirm_with_stale_handle_leaves_newer_pending() {
        let dir = probe_temp_dir("confirm-stale");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        *host.inner.pending.lock().unwrap_or_else(|e| e.into_inner()) = Some((
            Uuid::new_v4().to_string(),
            PendingAction::Close {
                agent_id: "agent-1".into(),
            },
        ));
        let stale = Uuid::new_v4().to_string();
        assert!(host.confirm(&stale, true).is_err());
        assert!(host
            .inner
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some());
        let _ = fs::remove_dir_all(&dir);
    }

    /// `restart <name>` is close + respawn, so it arms the shared slot
    /// exactly like `agent_close`: the pending action pins the stable
    /// agent id, a second gated action bounces off the slot, and "no" or
    /// TTL expiry leaves the card open and untouched.
    #[test]
    fn restart_gate_arms_and_cancel_or_expiry_leave_card() {
        let dir = probe_temp_dir("restart-gate");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        host.inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .confirm_mode = "dangerous".into();
        host.inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                "agent-1".to_string(),
                test_agent("agent-1", "Keno", "codex"),
            );

        // The display name resolves to the stable id in the pending slot.
        let gated = match host.restart_gate("Keno").unwrap() {
            RestartGate::Armed(result) => result,
            RestartGate::Proceed(_) => panic!("restart must arm a confirmation"),
        };
        assert_eq!(gated.status, "confirmation");
        match host
            .inner
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .map(|(_, action)| action.clone())
        {
            Some(PendingAction::Restart { agent_id }) => assert_eq!(agent_id, "agent-1"),
            other => panic!("expected PendingAction::Restart, got {other:?}"),
        }
        // One slot only — a close cannot arm while the restart waits.
        assert!(host.close_agent("agent-1").is_err());
        // "no" cancels — the card stays open, unchanged.
        let handle = gated.confirmation.expect("a confirmation question").handle;
        let cancelled = host.confirm(&handle, false).unwrap();
        assert_eq!(cancelled.status, "cancelled");
        assert!(host
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains_key("agent-1"));

        // Expiry likewise: arm again, run out the TTL, the card survives.
        *host
            .inner
            .confirmation
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = ConfirmationCoordinator::with_ttl(0.05);
        match host.restart_gate("agent-1").unwrap() {
            RestartGate::Armed(_) => {}
            RestartGate::Proceed(_) => panic!("restart must arm a confirmation"),
        }
        std::thread::sleep(std::time::Duration::from_millis(120));
        host.expire_confirmation();
        assert!(host
            .inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains_key("agent-1"));
        assert!(!host
            .inner
            .confirmation
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .has_pending());
        let _ = fs::remove_dir_all(&dir);
    }

    /// Commands resolve a name OR an id (`resolve_target`), so the rename
    /// must key the map on the resolved card id — renaming "Keno" while
    /// the card lives under "agent-1" used to report "not open".
    #[test]
    fn rename_agent_resolves_display_name() {
        let dir = probe_temp_dir("rename-by-name");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        host.inner
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                "agent-1".to_string(),
                test_agent("agent-1", "Keno", "codex"),
            );
        let result = host.rename_agent("Keno", "Foxtrot").unwrap();
        assert_eq!(result.status, "renamed");
        assert_eq!(
            host.inner
                .agents
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get("agent-1")
                .map(|agent| agent.card.name.clone()),
            Some("Foxtrot".to_string())
        );
        let _ = fs::remove_dir_all(&dir);
    }

    /// A stored `NULL` workspace is the projectless default page — restored
    /// cards and delegated spawns must keep it verbatim. Falling through to
    /// `current_workspace` re-bound default-page cards to whichever project
    /// was selected on relaunch, so they "came along" to that page.
    #[test]
    fn workspace_binding_exact_none_stays_on_default_page() {
        let dir = probe_temp_dir("workspace-binding");
        let _env_guard = APP_SUPPORT_ENV.lock().unwrap();
        std::env::set_var("PAINTADE_APP_SUPPORT_DIR", &dir);
        let host = DesktopHost::new().unwrap();
        let project = Project {
            id: "proj-2".into(),
            name: "Second".into(),
            path: "/tmp/paintade-second".into(),
        };
        assert!(host_block_on(
            &host.inner.runtime,
            host.inner.store.add_project(&project)
        ));
        *host
            .inner
            .current_project
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = Some("proj-2".into());
        assert_eq!(
            host.current_workspace().as_deref(),
            Some("/tmp/paintade-second")
        );
        assert_eq!(
            host.bound_workspace(WorkspaceBinding::CurrentPage)
                .as_deref(),
            Some("/tmp/paintade-second")
        );
        assert_eq!(host.bound_workspace(WorkspaceBinding::Exact(None)), None);
        assert_eq!(
            host.bound_workspace(WorkspaceBinding::Exact(Some("/tmp/other".into())))
                .as_deref(),
            Some("/tmp/other")
        );
        let _ = fs::remove_dir_all(&dir);
    }
}
