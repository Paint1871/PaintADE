//! File-RPC server: lock, session.json, 2s sweep, exactly-once consume.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime};

use serde_json::{Map, Number, Value};

use crate::codec::MAXIMUM_REQUEST_BYTES;
use crate::codec::{
    decode_request, encode_response, is_request_id, ErrorCode, Request, Response, REQUEST_SUFFIX,
    RESPONSE_SUFFIX, VERSION,
};
use crate::fsutil::{
    atomic_write_restricted, clear_directory, ensure_restricted_directory,
    is_non_symlink_directory, is_symlink, read_restricted,
};
use crate::identity::{resolve_authority, BridgeAgentRegistry, CallerAuthority};
use crate::lock::{InstanceLock, LockError, LockProbe};
use crate::process::{ProcessIdentity, ProcessLiveness, SystemLiveness};

pub const ARTIFACT_RETENTION: Duration = Duration::from_secs(120);
pub const SWEEP_INTERVAL: Duration = Duration::from_secs(2);
/// A serialized handler that runs past this stalls every queued request
/// behind it — clients time out at 30s while the sweep is stuck.
pub const SLOW_REQUEST_THRESHOLD: Duration = Duration::from_secs(5);

pub type Handler = Arc<dyn Fn(Request, CallerAuthority) -> Response + Send + Sync>;
/// Fires when a request's total time (file age at pickup + handler
/// duration) crosses `SLOW_REQUEST_THRESHOLD` — args are the command verb,
/// handler elapsed time, and how long the request file waited in the
/// inbox. Content-free: the host audits it as `bridge.slow`.
pub type SlowHook = Arc<dyn Fn(&str, Duration, Duration) + Send + Sync>;
/// Security-relevant rejections (unauthenticated token, unknown command)
/// never reach the handler — the app shell audits them through this hook.
pub type RejectedHook = Arc<dyn Fn(&Request, ErrorCode) + Send + Sync>;
/// Owner-only enforcement or restricted writes failed — audited as
/// `security.permissions` by the host.
pub type PermissionsFailureHook = Arc<dyn Fn(&'static str) + Send + Sync>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartError {
    Directory,
    AlreadyRunning,
    SymlinkInboxOrOutbox,
    Watch,
}

impl StartError {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Directory => {
                "The bridge directory could not be created with owner-only permissions."
            }
            Self::AlreadyRunning => {
                "PaintADE is already running; the second bridge instance was stopped safely."
            }
            Self::SymlinkInboxOrOutbox => {
                "The bridge inbox and outbox must be regular directories, not symlinks or files."
            }
            Self::Watch => "The bridge inbox could not be monitored.",
        }
    }
}

pub struct BridgeServer {
    directory: PathBuf,
    user_token: String,
    registry: Arc<Mutex<BridgeAgentRegistry>>,
    handler: Handler,
    liveness: Arc<dyn ProcessLiveness>,
    lock: Option<InstanceLock>,
    stop: Arc<AtomicBool>,
    kick_tx: Option<mpsc::Sender<()>>,
    thread: Option<JoinHandle<()>>,
    sweep_guard: Arc<Mutex<()>>,
    session_published: bool,
    permissions_ok: bool,
    on_rejected: Option<RejectedHook>,
    on_permissions_failure: Option<PermissionsFailureHook>,
    on_slow: Option<SlowHook>,
}

impl BridgeServer {
    pub fn new(
        directory: impl Into<PathBuf>,
        user_token: String,
        registry: Arc<Mutex<BridgeAgentRegistry>>,
        handler: Handler,
    ) -> Self {
        Self::with_liveness(
            directory,
            user_token,
            registry,
            handler,
            Arc::new(SystemLiveness),
        )
    }

    pub fn with_liveness(
        directory: impl Into<PathBuf>,
        user_token: String,
        registry: Arc<Mutex<BridgeAgentRegistry>>,
        handler: Handler,
        liveness: Arc<dyn ProcessLiveness>,
    ) -> Self {
        Self {
            directory: directory.into(),
            user_token,
            registry,
            handler,
            liveness,
            lock: None,
            stop: Arc::new(AtomicBool::new(false)),
            kick_tx: None,
            thread: None,
            sweep_guard: Arc::new(Mutex::new(())),
            session_published: false,
            permissions_ok: false,
            on_rejected: None,
            on_permissions_failure: None,
            on_slow: None,
        }
    }

    /// Set before `start()` — the sweep thread captures clones.
    pub fn set_on_rejected(&mut self, hook: RejectedHook) {
        self.on_rejected = Some(hook);
    }

    /// Set before `start()` — fires for permission/descriptor failures in
    /// `start()` itself and for failed restricted writes on the sweep thread.
    pub fn set_on_permissions_failure(&mut self, hook: PermissionsFailureHook) {
        self.on_permissions_failure = Some(hook);
    }

    /// Set before `start()` — fires once per request whose combined queue
    /// wait and handler time crossed `SLOW_REQUEST_THRESHOLD`.
    pub fn set_on_slow(&mut self, hook: SlowHook) {
        self.on_slow = Some(hook);
    }

    pub fn permissions_ok(&self) -> bool {
        self.permissions_ok
    }

    pub fn directory(&self) -> &Path {
        &self.directory
    }

    pub fn user_token(&self) -> &str {
        &self.user_token
    }

    pub fn registry(&self) -> Arc<Mutex<BridgeAgentRegistry>> {
        Arc::clone(&self.registry)
    }

    pub fn session_published(&self) -> bool {
        self.session_published
    }

    pub fn start(&mut self) -> Result<(), StartError> {
        if self.thread.is_some() {
            return Ok(());
        }
        let inbox = self.directory.join("inbox");
        let outbox = self.directory.join("outbox");
        if !ensure_restricted_directory(&self.directory)
            && !is_non_symlink_directory(&self.directory)
        {
            return Err(StartError::Directory);
        }
        let lock = match InstanceLock::acquire(self.directory.join("instance.lock")) {
            Ok(lock) => lock,
            Err(LockError::Busy) => return Err(StartError::AlreadyRunning),
            Err(LockError::Io) => return Err(StartError::Directory),
        };
        let directory_ok = ensure_restricted_directory(&self.directory);
        let inbox_ok = ensure_restricted_directory(&inbox);
        let outbox_ok = ensure_restricted_directory(&outbox);
        if !is_non_symlink_directory(&inbox) || !is_non_symlink_directory(&outbox) {
            drop(lock);
            return Err(StartError::SymlinkInboxOrOutbox);
        }
        clear_directory(&inbox);
        clear_directory(&outbox);
        self.permissions_ok = directory_ok && inbox_ok && outbox_ok;
        if self.permissions_ok {
            self.session_published = write_session_file(
                &self.directory,
                &self.user_token,
                self.liveness.current().as_ref(),
            );
            if !self.session_published {
                if let Some(hook) = &self.on_permissions_failure {
                    hook("session.json was not published — process identity cannot be verified");
                }
            }
        } else {
            remove_session_file(&self.directory);
            self.session_published = false;
            if let Some(hook) = &self.on_permissions_failure {
                hook("Bridge directories are not owner-only — session.json was not published");
            }
        }

        self.lock = Some(lock);
        self.stop.store(false, Ordering::SeqCst);
        let (kick_tx, kick_rx) = mpsc::channel();
        self.kick_tx = Some(kick_tx);
        let context = SweepContext {
            directory: self.directory.clone(),
            user_token: self.user_token.clone(),
            registry: Arc::clone(&self.registry),
            handler: Arc::clone(&self.handler),
            on_rejected: self.on_rejected.clone(),
            on_permissions_failure: self.on_permissions_failure.clone(),
            on_slow: self.on_slow.clone(),
            lock_probe: self.lock.as_ref().map(InstanceLock::probe),
        };
        let stop = Arc::clone(&self.stop);
        let sweep_guard = Arc::clone(&self.sweep_guard);
        self.thread = Some(thread::spawn(move || {
            sweep_loop(context, stop, kick_rx, sweep_guard);
        }));
        self.kick();
        Ok(())
    }

    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(tx) = self.kick_tx.take() {
            let _ = tx.send(());
        }
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
        remove_session_file(&self.directory);
        self.session_published = false;
        self.lock = None;
    }

    pub fn kick(&self) {
        if let Some(tx) = &self.kick_tx {
            let _ = tx.send(());
        }
    }

    pub fn poll_once(&self) {
        let _guard = self
            .sweep_guard
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        sweep_inbox(&SweepContext {
            directory: self.directory.clone(),
            user_token: self.user_token.clone(),
            registry: Arc::clone(&self.registry),
            handler: Arc::clone(&self.handler),
            on_rejected: self.on_rejected.clone(),
            on_permissions_failure: self.on_permissions_failure.clone(),
            on_slow: self.on_slow.clone(),
            lock_probe: self.lock.as_ref().map(InstanceLock::probe),
        });
    }
}

impl Drop for BridgeServer {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Everything the sweep needs that does not change across iterations —
/// directories, auth material, the dispatch handler, and the audit taps.
struct SweepContext {
    directory: PathBuf,
    user_token: String,
    registry: Arc<Mutex<BridgeAgentRegistry>>,
    handler: Handler,
    on_rejected: Option<RejectedHook>,
    on_permissions_failure: Option<PermissionsFailureHook>,
    on_slow: Option<SlowHook>,
    lock_probe: Option<LockProbe>,
}

fn sweep_loop(
    context: SweepContext,
    stop: Arc<AtomicBool>,
    kick_rx: mpsc::Receiver<()>,
    sweep_guard: Arc<Mutex<()>>,
) {
    loop {
        if stop.load(Ordering::SeqCst) {
            break;
        }
        {
            let _guard = sweep_guard
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            sweep_inbox(&context);
        }
        match kick_rx.recv_timeout(SWEEP_INTERVAL) {
            Ok(()) | Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
    }
}

fn sweep_inbox(context: &SweepContext) {
    if context
        .lock_probe
        .as_ref()
        .is_some_and(|probe| !probe.is_current())
    {
        if let Some(hook) = &context.on_permissions_failure {
            hook("instance.lock was replaced — this bridge no longer owns the directory");
        }
        return;
    }
    let inbox = context.directory.join("inbox");
    let mut requests = Vec::new();
    if let Ok(entries) = fs::read_dir(&inbox) {
        for entry in entries.flatten() {
            let path = entry.path();
            let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
            if name.starts_with('.') {
                continue;
            }
            if name.ends_with(REQUEST_SUFFIX) {
                requests.push(path);
            }
        }
    }
    requests.sort_by(|a, b| a.file_name().cmp(&b.file_name()));
    for path in requests {
        handle_request_file(context, &path);
    }
    sweep_expired_artifacts(&context.directory);
}

fn handle_request_file(context: &SweepContext, path: &Path) {
    // How long the request file already waited before this sweep picked it
    // up — a large age means the previous handler stalled the serial sweep.
    let queued_age = path
        .metadata()
        .ok()
        .and_then(|meta| meta.modified().ok())
        .and_then(|modified| SystemTime::now().duration_since(modified).ok())
        .unwrap_or_default();
    let started = std::time::Instant::now();
    let stem = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("")
        .strip_suffix(REQUEST_SUFFIX)
        .unwrap_or("");
    if !is_request_id(stem) {
        let _ = fs::remove_file(path);
        return;
    }
    let data = read_restricted(path, MAXIMUM_REQUEST_BYTES, true);
    let mut command = String::new();
    let response = match data {
        None => {
            let _ = fs::remove_file(path);
            Response::fail(
                stem,
                ErrorCode::Malformed,
                "The request could not be read safely or exceeded the size limit.",
                None,
            )
        }
        Some(bytes) => match decode_request(&bytes) {
            Some(request) => {
                if request.id != stem {
                    Response::malformed(stem)
                } else {
                    command = request.cmd.clone();
                    execute_validated(request, context)
                }
            }
            None => Response::malformed(stem),
        },
    };
    write_response(
        &context.directory,
        &response,
        context.on_permissions_failure.as_ref(),
    );
    let elapsed = started.elapsed();
    if elapsed + queued_age > SLOW_REQUEST_THRESHOLD {
        if let Some(hook) = &context.on_slow {
            hook(&command, elapsed, queued_age);
        }
        eprintln!("[bridge] slow request {command:?}: handler={elapsed:?} queued={queued_age:?}");
    }
}

fn execute_validated(request: Request, context: &SweepContext) -> Response {
    // Release identity lookup before dispatch: spawn/close mutate this registry.
    let authority = {
        let registry = context
            .registry
            .lock()
            .unwrap_or_else(|err| err.into_inner());
        resolve_authority(&request.token, &context.user_token, &registry)
    };
    if authority.is_none() {
        if let Some(hook) = &context.on_rejected {
            hook(&request, ErrorCode::Unauthorized);
        }
        return Response::unauthorized(&request.id);
    }
    if request.command().is_none() {
        if let Some(hook) = &context.on_rejected {
            hook(&request, ErrorCode::UnknownCommand);
        }
        return Response::unknown_command(&request.id);
    }
    (context.handler)(request, authority)
}

fn write_response(
    directory: &Path,
    response: &Response,
    on_permissions_failure: Option<&PermissionsFailureHook>,
) {
    let outbox = directory.join("outbox");
    let destination = outbox.join(format!("{}{RESPONSE_SUFFIX}", response.id));
    let encoded = encode_response(response);
    if !atomic_write_restricted(&encoded, &destination) {
        if let Some(hook) = on_permissions_failure {
            hook("The bridge response could not be written safely");
        }
    }
}

fn write_session_file(directory: &Path, token: &str, identity: Option<&ProcessIdentity>) -> bool {
    let Some(identity) = identity else {
        return false;
    };
    let mut obj = Map::new();
    obj.insert("pid".into(), Value::Number(Number::from(identity.pid)));
    obj.insert("start".into(), Value::String(identity.start.clone()));
    obj.insert("token".into(), Value::String(token.to_string()));
    obj.insert("v".into(), Value::Number(Number::from(VERSION)));
    let Ok(data) = serde_json::to_vec(&Value::Object(obj)) else {
        return false;
    };
    let url = directory.join("session.json");
    if !atomic_write_restricted(&data, &url) {
        let _ = fs::remove_file(&url);
        return false;
    }
    true
}

fn remove_session_file(directory: &Path) {
    let _ = fs::remove_file(directory.join("session.json"));
}

fn sweep_expired_artifacts(directory: &Path) {
    let now = SystemTime::now();
    for folder in ["inbox", "outbox"] {
        let path = directory.join(folder);
        let Ok(entries) = fs::read_dir(&path) else {
            continue;
        };
        for entry in entries.flatten() {
            let child = entry.path();
            let name = child.file_name().and_then(|n| n.to_str()).unwrap_or("");
            if name.starts_with('.') {
                continue;
            }
            let is_request = name.ends_with(REQUEST_SUFFIX);
            let is_response = name.ends_with(RESPONSE_SUFFIX);
            let is_temporary = name.contains(".tmp");
            if !(is_request || is_response || is_temporary) {
                continue;
            }
            let Ok(meta) = child.metadata() else {
                continue;
            };
            let Ok(modified) = meta.modified() else {
                continue;
            };
            if now.duration_since(modified).unwrap_or_default() > ARTIFACT_RETENTION {
                let _ = fs::remove_file(&child);
            }
        }
    }
}

pub fn session_path(directory: &Path) -> PathBuf {
    directory.join("session.json")
}

pub fn inbox_path(directory: &Path) -> PathBuf {
    directory.join("inbox")
}

pub fn outbox_path(directory: &Path) -> PathBuf {
    directory.join("outbox")
}

/// Read a published session.json. Used by the user CLI only.
pub fn read_session_file(directory: &Path) -> Option<SessionFile> {
    if is_symlink(&session_path(directory)) {
        return None;
    }
    let data = read_restricted(&session_path(directory), MAXIMUM_REQUEST_BYTES, false)?;
    parse_session_file(&data)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionFile {
    pub token: String,
    pub pid: u32,
    pub start: String,
}

pub fn parse_session_file(data: &[u8]) -> Option<SessionFile> {
    let json: Value = serde_json::from_slice(data).ok()?;
    let obj = json.as_object()?;
    let v = obj.get("v")?.as_i64()?;
    if v != i64::from(VERSION) {
        return None;
    }
    let token = obj.get("token")?.as_str()?.to_string();
    let pid = obj.get("pid")?.as_u64()?;
    if pid == 0 || pid > u64::from(u32::MAX) {
        return None;
    }
    let start = obj.get("start")?.as_str()?.to_string();
    if start.is_empty() {
        return None;
    }
    Some(SessionFile {
        token,
        pid: pid as u32,
        start,
    })
}
