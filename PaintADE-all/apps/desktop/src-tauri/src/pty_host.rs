//! Tauri glue for Unix PTY cards. The renderer cannot mint tokens.

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::thread;

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use paintade_pty::{
    spawn, unix_pty_supported, OscEvent, OscScanner, PtyEvent, PtySession, SpawnRequest,
    StatusSnapshot, MAX_EVENT_PAYLOAD,
};
use serde::Serialize;
use tauri::{AppHandle, Emitter};

pub const EVENT_PTY_DATA: &str = "pty://data";
pub const EVENT_PTY_EXIT: &str = "pty://exit";
pub const EVENT_AGENT_STATUS: &str = "agent://status";
pub const EVENT_AGENT_NOTIFY: &str = "agent://notify";
/// `OSC 9;4` progress reports (ConEmu/Windows Terminal) — the card chrome
/// shows a bottom-edge progress strip.
pub const EVENT_AGENT_PROGRESS: &str = "agent://progress";

/// Bytes kept per agent so a freshly mounted terminal view can replay the
/// session tail — the host owns the PTY, so the WebView never sees history.
const SCROLLBACK_CAP: usize = 256 * 1024;

#[derive(Default)]
pub(crate) struct ScrollbackEntry {
    bytes: VecDeque<u8>,
    /// Sequence of the next emitted data event; the snapshot returns the last
    /// emitted one so attaches can drop already-replayed chunks exactly.
    next_seq: u64,
}

type ScrollbackMap = Arc<Mutex<HashMap<String, ScrollbackEntry>>>;
/// Last `OSC 9;4` progress per agent — kept for the `agent_progress`
/// seed after a webview reload, cleared on hide/exit/respawn.
type ProgressMap = Arc<Mutex<HashMap<String, AgentProgressPayload>>>;

pub struct PtyRegistry {
    /// `Arc` lets lookups release the registry lock before touching the
    /// session — session I/O must never stall other sessions' commands.
    sessions: Mutex<HashMap<String, Arc<PtySession>>>,
    scrollback: ScrollbackMap,
    progress: ProgressMap,
}

impl PtyRegistry {
    pub fn new() -> Self {
        Self {
            sessions: Mutex::new(HashMap::new()),
            scrollback: Arc::new(Mutex::new(HashMap::new())),
            progress: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    /// Snapshot of the last reported progress per agent — `agent://progress`
    /// only carries updates, so the webview re-seeds from this after reload.
    pub(crate) fn progress_snapshot(&self) -> HashMap<String, AgentProgressPayload> {
        self.progress
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub(crate) fn insert(&self, id: String, session: PtySession) {
        let previous = self
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id.clone(), Arc::new(session));
        // `close` tree-kills the previous session (~350ms) — outside the
        // registry lock so other sessions stay writable meanwhile. The
        // scrollback was already cleared before spawn; wiping it here would
        // drop output the new session emitted in between.
        if let Some(previous) = previous {
            previous.close();
        }
    }

    /// Record output and return its sequence number.
    pub(crate) fn record(scrollback: &ScrollbackMap, id: &str, bytes: &[u8]) -> u64 {
        let mut map = scrollback.lock().unwrap_or_else(|e| e.into_inner());
        let entry = map.entry(id.to_string()).or_default();
        entry.next_seq += 1;
        entry.bytes.extend(bytes.iter().copied());
        while entry.bytes.len() > SCROLLBACK_CAP {
            entry.bytes.pop_front();
        }
        entry.next_seq
    }

    /// Current tail + sequence of the last emitted event.
    pub(crate) fn scrollback_snapshot(&self, id: &str) -> PtyScrollbackPayload {
        let map = self.scrollback.lock().unwrap_or_else(|e| e.into_inner());
        match map.get(id) {
            Some(entry) => PtyScrollbackPayload {
                agent_id: id.to_string(),
                data: STANDARD.encode(entry.bytes.iter().copied().collect::<Vec<u8>>()),
                last_seq: entry.next_seq,
            },
            None => PtyScrollbackPayload {
                agent_id: id.to_string(),
                data: String::new(),
                last_seq: 0,
            },
        }
    }

    /// Clone the session handle under the lock, then drop the lock before
    /// any session call — the caller's command thread must not serialize
    /// against other sessions' registry access.
    fn session(&self, id: &str) -> Result<Arc<PtySession>, String> {
        self.sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(id)
            .cloned()
            .ok_or_else(|| paintade_pty::PtyError::SessionNotFound.to_string())
    }

    pub(crate) fn write(&self, id: &str, data: &[u8]) -> Result<(), String> {
        self.session(id)?.write(data).map_err(|err| err.to_string())
    }

    pub(crate) fn deliver_programmatic(
        &self,
        id: &str,
        data: &[u8],
        message_id: Option<&str>,
        kind: paintade_pty::ProgrammaticInput,
        on_flush: Option<Box<dyn FnOnce(bool) + Send>>,
    ) -> Result<paintade_pty::ProgrammaticOutcome, String> {
        self.session(id)?
            .deliver_programmatic(data, message_id, kind, on_flush)
            .map_err(|err| err.to_string())
    }

    pub(crate) fn resize(&self, id: &str, cols: u16, rows: u16) -> Result<(), String> {
        self.session(id)?
            .resize(cols, rows)
            .map_err(|err| err.to_string())
    }

    pub(crate) fn close(&self, id: &str) {
        let session = self
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(id);
        self.scrollback
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(id);
        // A closed card's last OSC 9;4 report must not seed a phantom
        // strip on the next `agent_progress` snapshot.
        self.progress
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(id);
        if let Some(session) = session {
            session.close();
        }
    }

    /// Snapshot of every live session's derived activity — the activity
    /// monitor diffs this between sweeps and emits only transitions.
    pub(crate) fn activities(&self) -> Vec<(String, paintade_pty::AgentActivity)> {
        self.sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .map(|(id, session)| (id.clone(), session.activity()))
            .collect()
    }
}

impl Drop for PtyRegistry {
    fn drop(&mut self) {
        let sessions =
            std::mem::take(&mut *self.sessions.lock().unwrap_or_else(|e| e.into_inner()));
        for session in sessions.into_values() {
            session.close();
        }
    }
}

#[derive(Debug, Serialize, Clone)]
pub struct PtyDataPayload {
    pub agent_id: String,
    pub data: String,
    pub seq: u64,
}

#[derive(Debug, Serialize, Clone)]
pub struct PtyScrollbackPayload {
    pub agent_id: String,
    pub data: String,
    pub last_seq: u64,
}

#[derive(Debug, Serialize, Clone)]
pub struct PtyExitPayload {
    pub agent_id: String,
    pub exit_code: Option<i32>,
}

#[derive(Debug, Serialize, Clone)]
pub struct PtyPlatform {
    pub supported: bool,
    pub os: &'static str,
}

/// `agent://notify` — an agent-raised notification from an `OSC 9`/`OSC
/// 777` escape in its own output. Title is empty for plain `OSC 9`; the
/// scanner already sanitized and capped both fields.
#[derive(Debug, Serialize, Clone)]
pub struct AgentNotifyPayload {
    pub agent_id: String,
    pub title: String,
    pub body: String,
}

/// `OSC 9;4;state;progress` — ConEmu/Windows Terminal progress protocol.
/// `state`: 0 hidden, 1 normal, 2 error, 3 indeterminate, 4 warning.
#[derive(Clone, serde::Serialize)]
pub struct AgentProgressPayload {
    pub agent_id: String,
    pub state: u8,
    pub progress: u8,
}

pub(crate) fn forward_events(
    app: AppHandle,
    agent_id: String,
    rx: std::sync::mpsc::Receiver<PtyEvent>,
    scrollback: ScrollbackMap,
    progress: ProgressMap,
    on_status: Option<Arc<dyn Fn(StatusSnapshot) + Send + Sync>>,
    on_exit: Option<Arc<dyn Fn(Option<i32>) + Send + Sync>>,
) {
    thread::Builder::new()
        .name(format!("paintade-pty-ui-{agent_id}"))
        .spawn(move || {
            // Sequences may split across chunks — the scanner is stateful
            // and lives for the session's lifetime.
            let mut osc = OscScanner::new();
            while let Ok(event) = rx.recv() {
                match event {
                    PtyEvent::Data(bytes) => {
                        // Record before emitting: a snapshot taken mid-chunk
                        // already contains these bytes, so `seq <= last_seq`
                        // is a safe drop for attaching views.
                        let seq = PtyRegistry::record(&scrollback, &agent_id, &bytes);
                        for chunk in bytes.chunks(MAX_EVENT_PAYLOAD / 2) {
                            let payload = PtyDataPayload {
                                agent_id: agent_id.clone(),
                                data: STANDARD.encode(chunk),
                                seq,
                            };
                            let _ = app.emit(EVENT_PTY_DATA, payload);
                        }
                        for event in osc.feed(&bytes) {
                            match event {
                                OscEvent::Notify { title, body } => {
                                    let _ = app.emit(
                                        EVENT_AGENT_NOTIFY,
                                        AgentNotifyPayload {
                                            agent_id: agent_id.clone(),
                                            title,
                                            body,
                                        },
                                    );
                                }
                                OscEvent::Progress {
                                    state,
                                    progress: value,
                                } => {
                                    let payload = AgentProgressPayload {
                                        agent_id: agent_id.clone(),
                                        state,
                                        progress: value,
                                    };
                                    let mut map =
                                        progress.lock().unwrap_or_else(|e| e.into_inner());
                                    // state 0 hides the bar; anything else
                                    // becomes the new seed value.
                                    if state == 0 {
                                        map.remove(&agent_id);
                                    } else {
                                        map.insert(agent_id.clone(), payload.clone());
                                    }
                                    drop(map);
                                    let _ = app.emit(EVENT_AGENT_PROGRESS, payload);
                                }
                            }
                        }
                    }
                    PtyEvent::Status(status) => {
                        if let Some(on_status) = &on_status {
                            on_status(status.clone());
                        }
                        let _ = app.emit(EVENT_AGENT_STATUS, status);
                    }
                    PtyEvent::Exit { code } => {
                        progress
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&agent_id);
                        let _ = app.emit(
                            EVENT_AGENT_PROGRESS,
                            AgentProgressPayload {
                                agent_id: agent_id.clone(),
                                state: 0,
                                progress: 0,
                            },
                        );
                        if let Some(on_exit) = &on_exit {
                            on_exit(code);
                        }
                        let _ = app.emit(
                            EVENT_PTY_EXIT,
                            PtyExitPayload {
                                agent_id: agent_id.clone(),
                                exit_code: code,
                            },
                        );
                    }
                }
            }
        })
        .ok();
}

pub(crate) fn spawn_host_with_status(
    app: AppHandle,
    registry: &PtyRegistry,
    request: SpawnRequest,
    on_status: Arc<dyn Fn(StatusSnapshot) + Send + Sync>,
    on_exit: Arc<dyn Fn(Option<i32>) + Send + Sync>,
) -> Result<StatusSnapshot, String> {
    if request.agent_id.trim().is_empty() {
        return Err("invalid-args".to_string());
    }
    if !unix_pty_supported() {
        return Err(paintade_pty::PtyError::Unsupported.to_string());
    }
    let id = request.agent_id.clone();
    // A respawned id replaces the old session; clear its tail up front so
    // early output of the new session is not wiped by `insert`. Its stale
    // progress goes too — the new PTY has not reported any yet.
    registry
        .scrollback
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&id);
    registry
        .progress
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&id);
    match spawn(request) {
        Ok((session, rx)) => {
            let starting = StatusSnapshot::starting(id.clone());
            forward_events(
                app,
                id.clone(),
                rx,
                registry.scrollback.clone(),
                registry.progress.clone(),
                Some(on_status),
                Some(on_exit),
            );
            registry.insert(id, session);
            Ok(starting)
        }
        Err(err) => Err(err.to_string()),
    }
}
