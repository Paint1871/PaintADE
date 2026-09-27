//! SQLite schema v12: open, migrate, validate, layout, peer, retention.

use std::fs;
use std::io::{Read, Seek};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use sqlx::sqlite::{
    SqliteConnectOptions, SqliteJournalMode, SqlitePool, SqlitePoolOptions, SqliteRow,
};
use sqlx::{Connection, Row, SqliteConnection};
use tokio::sync::Mutex;

use crate::error::StoreError;
use crate::peer::{
    clamp_inbox_limit, clamp_memory_limit, PeerMemoryEntry, PeerMemoryQuery, PeerMemoryScope,
    PeerMessage, PeerMessageQuery, PeerMessageStatus, PeerMessageStatusMachine,
    DEFAULT_INBOX_LIMIT,
};
use crate::retention::{RetentionReport, StorageRetention};

pub const CURRENT_SCHEMA_VERSION: i32 = 12;
/// Foreign writers (Time Machine, AV scans, CLI probes) can hold the
/// rollback-journal lock for seconds at a time; a write blocked past this
/// window is treated as a real failure instead of riding out the stall.
pub const BUSY_TIMEOUT_MS: u64 = 10_000;
/// Pool permit wait ceiling: the pool has exactly one serialized
/// connection, so a stalled checkout or reconnect must fail fast instead
/// of riding the 30s default — callers surface the failure and the next
/// op retries (or rebuilds the pool after consecutive timeouts).
const ACQUIRE_TIMEOUT: Duration = Duration::from_secs(5);
pub const LAYOUT_SAVE_DEBOUNCE_MS: u64 = 400;

const SQLITE_HEADER: &[u8] = b"SQLite format 3\0";

#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct StoredWindow {
    pub provider_id: String,
    pub name: String,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub workspace: Option<String>,
    pub world_x: Option<f64>,
    pub world_y: Option<f64>,
    pub world_width: Option<f64>,
    pub world_height: Option<f64>,
    pub id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct StoredBrowser {
    pub id: String,
    pub url: String,
    pub title: String,
    pub source_name: Option<String>,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub world_x: Option<f64>,
    pub world_y: Option<f64>,
    pub world_width: Option<f64>,
    pub world_height: Option<f64>,
    /// Local HTML previews are session-only canvas cards: they ride the same
    /// snapshot, focus and arrange paths as research cards but are never
    /// written to `browser_cards` (Swift: `isLocalPreview` skips persistence).
    #[serde(default)]
    pub is_local_preview: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Project {
    pub id: String,
    pub name: String,
    pub path: String,
}

/// `complete_peer_message` result: the current row plus the guarded
/// update's verdict. `applied` mirrors `update_peer_message`: `true` when
/// the call was accepted (a real CAS write or an idempotent same-status
/// terminal confirm), `false` only when the update missed and the row
/// already held the requested status on reload — a concurrent caller
/// landed the transition first. The loser may re-broadcast the row but
/// must not treat it as its own transition (no terminal announce).
#[derive(Debug, Clone)]
pub struct PeerCompleteOutcome {
    pub message: PeerMessage,
    pub applied: bool,
}

struct ReadyStore {
    pool: SqlitePool,
    /// Kept for pool rebuilds: consecutive `acquire` timeouts mean the
    /// single serialized connection is checked out forever (leaked
    /// permit), and a fresh pool is the only recovery short of restart.
    options: SqliteConnectOptions,
    acquire_failures: u32,
    operational: bool,
    initialization_error: Option<StoreError>,
    /// Fires exactly once when a runtime error kills the store — the host
    /// wires this to the audit log so a dead session names its failure
    /// instead of only surfacing "unavailable" responses.
    on_fatal: Option<Arc<dyn Fn(StoreError) + Send + Sync>>,
}

enum StoreInner {
    Failed(StoreError),
    Ready(Box<ReadyStore>),
}

impl ReadyStore {
    /// Marks the store dead and reports the killing error once — later
    /// failures on the already-dead store stay quiet.
    fn kill(&mut self, error: StoreError) {
        if self.operational && self.initialization_error.is_none() {
            self.initialization_error = Some(error);
            if let Some(hook) = &self.on_fatal {
                hook(error);
            }
        }
        self.operational = false;
    }
}

/// Serialized SQLite store. `max_connections = 1` plus a mutex.
pub struct SessionStore {
    inner: Mutex<StoreInner>,
    /// Mirrors `operational && no init error` so snapshot-style callers can
    /// read store health without queueing behind the serialized connection —
    /// a parked acquire must not stall the liveness check that reports it.
    health: AtomicBool,
}

macro_rules! with_conn {
    ($self:expr, $conn:ident, $body:block) => {{
        let __t0 = std::time::Instant::now();
        let mut inner = $self.inner.lock().await;
        // Content-free diagnostic: a parked serialization/acquire shows up as
        // a multi-second wait — catches the rare pool-exhaustion stall without
        // logging any payload.
        let __lock_wait = __t0.elapsed();
        if __lock_wait > Duration::from_millis(500) {
            eprintln!(
                "[store] mutex wait {:?} on {:?}",
                __lock_wait,
                std::thread::current().name().unwrap_or("unnamed")
            );
        }
        match &mut *inner {
            StoreInner::Failed(error) => Err(*error),
            StoreInner::Ready(ready) => {
                if !ready.operational || ready.initialization_error.is_some() {
                    Err(ready
                        .initialization_error
                        .unwrap_or(StoreError::Unavailable))
                } else {
                    let __t1 = std::time::Instant::now();
                    match ready.pool.acquire().await {
                        Err(error) => {
                            eprintln!(
                                "[store] acquire failed after {:?} ({:?}) size={} idle={}",
                                __t1.elapsed(),
                                std::mem::discriminant(&error),
                                ready.pool.size(),
                                ready.pool.num_idle(),
                            );
                            // Transient by nature: the pool recreates the
                            // serialized connection on the next call, so a
                            // momentary foreign lock or a reaped idle conn
                            // must not kill the session. Killing here proved
                            // fatal for hours — one overnight acquire error
                            // left every later peer op dead.
                            //
                            // But a permit can also wedge permanently (the
                            // conn checked out by a future that never
                            // releases it): repeated timeouts get a fresh
                            // pool so recovery does not need an app restart.
                            ready.acquire_failures += 1;
                            if ready.acquire_failures >= 2 {
                                match SqlitePoolOptions::new()
                                    .max_connections(1)
                                    .acquire_timeout(ACQUIRE_TIMEOUT)
                                    .connect_with(ready.options.clone())
                                    .await
                                {
                                    Ok(pool) => {
                                        eprintln!("[store] rebuilt pool after repeated acquire timeouts");
                                        ready.pool = pool;
                                        ready.acquire_failures = 0;
                                    }
                                    Err(_) => {}
                                }
                            }
                            Err(StoreError::Unavailable)
                        }
                        Ok(mut pool_conn) => {
                            ready.acquire_failures = 0;
                            let __acq_wait = __t1.elapsed();
                            if __acq_wait > Duration::from_millis(500) {
                                eprintln!(
                                    "[store] acquire waited {:?} size={} idle={}",
                                    __acq_wait,
                                    ready.pool.size(),
                                    ready.pool.num_idle()
                                );
                            }
                            let $conn = &mut *pool_conn;
                            let result = async $body.await;
                            // Only `Wedged` kills the store — a transaction
                            // that can neither commit nor roll back leaves
                            // the single shared connection unusable, so every
                            // later call would silently inherit it. `Query`
                            // and `Transaction` stay per-call errors: the
                            // rollback succeeded or sqlx discards a dead
                            // connection and the next acquire self-heals —
                            // a transient SQLite failure must not kill the
                            // session permanently.
                            if let Err(error @ StoreError::Wedged) = result {
                                $self.health.store(false, Ordering::SeqCst);
                                ready.kill(error);
                            }
                            result
                        }
                    }
                }
            }
        }
    }};
}

impl SessionStore {
    pub async fn open(path: impl AsRef<Path>) -> Self {
        match open_inner(path.as_ref()).await {
            Ok(ready) => Self {
                inner: Mutex::new(StoreInner::Ready(Box::new(ready))),
                health: AtomicBool::new(true),
            },
            Err(error) => Self {
                inner: Mutex::new(StoreInner::Failed(error)),
                health: AtomicBool::new(false),
            },
        }
    }

    pub async fn close(self) {
        let inner = self.inner.into_inner();
        if let StoreInner::Ready(ready) = inner {
            ready.pool.close().await;
        }
    }

    /// Called once when a runtime failure kills the store — the host routes
    /// this to the audit log so the dead session records its actual error.
    pub async fn set_on_fatal(&self, hook: Arc<dyn Fn(StoreError) + Send + Sync>) {
        if let StoreInner::Ready(ready) = &mut *self.inner.lock().await {
            ready.on_fatal = Some(hook);
        }
    }

    /// Synchronous health read: the `inner` mutex is held across a parked
    /// `acquire` on the single connection, so a mutex-based check inherits
    /// the very stall it exists to report. The atomic mirror is set at open
    /// and cleared by `kill` — the only transition that matters to callers.
    pub fn is_operational_now(&self) -> bool {
        self.health.load(Ordering::SeqCst)
    }

    pub async fn is_operational(&self) -> bool {
        self.is_operational_now()
    }

    pub async fn initialization_error(&self) -> Option<StoreError> {
        let inner = self.inner.lock().await;
        match &*inner {
            StoreInner::Ready(ready) => ready.initialization_error,
            StoreInner::Failed(error) => Some(*error),
        }
    }

    pub async fn schema_version(&self) -> Result<i32, StoreError> {
        with_conn!(self, conn, { pragma_user_version(conn).await })
    }

    pub async fn get_meta(&self, key: &str) -> Result<Option<String>, StoreError> {
        with_conn!(self, conn, {
            sqlx::query_scalar("SELECT value FROM meta WHERE key = ?")
                .bind(key)
                .fetch_optional(conn)
                .await
                .map_err(|_| StoreError::Query)
        })
    }

    pub async fn set_meta(&self, key: &str, value: &str) -> Result<(), StoreError> {
        with_conn!(self, conn, {
            begin_immediate(conn).await?;
            let result = sqlx::query("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
                .bind(key).bind(value).execute(&mut *conn).await
                .map(|_| ()).map_err(|_| StoreError::Query);
            finish_transaction(conn, result).await
        })
    }

    pub async fn delete_meta(&self, key: &str) -> Result<(), StoreError> {
        with_conn!(self, conn, {
            begin_immediate(conn).await?;
            let result = sqlx::query("DELETE FROM meta WHERE key = ?")
                .bind(key)
                .execute(&mut *conn)
                .await
                .map(|_| ())
                .map_err(|_| StoreError::Query);
            finish_transaction(conn, result).await
        })
    }

    pub async fn save_layout(
        &self,
        windows: &[StoredWindow],
        browsers: &[StoredBrowser],
    ) -> Result<(), StoreError> {
        with_conn!(self, conn, {
            begin_immediate(conn).await?;
            let result = replace_windows(conn, windows)
                .await
                .and(replace_browsers(conn, browsers).await);
            finish_transaction(conn, result).await
        })
    }

    pub async fn load_windows(&self) -> Result<Vec<StoredWindow>, StoreError> {
        with_conn!(self, conn, { load_windows_conn(conn).await })
    }

    pub async fn load_browsers(&self) -> Result<Vec<StoredBrowser>, StoreError> {
        with_conn!(self, conn, { load_browsers_conn(conn).await })
    }

    pub async fn save_peer_message(&self, message: &PeerMessage) -> bool {
        match with_conn!(self, conn, { save_peer_message_conn(conn, message).await }) {
            Ok(saved) => saved,
            Err(error) => {
                eprintln!("[store] save_peer_message failed: {error:?}");
                false
            }
        }
    }

    pub async fn load_peer_message(&self, id: &str) -> Result<Option<PeerMessage>, StoreError> {
        with_conn!(self, conn, { load_peer_message_conn(conn, id).await })
    }

    pub async fn load_peer_messages(
        &self,
        query: &PeerMessageQuery,
    ) -> Result<Vec<PeerMessage>, StoreError> {
        with_conn!(self, conn, { load_peer_messages_conn(conn, query).await })
    }

    /// Marks the given inbox rows of `target_agent_id` as read in one
    /// transaction and returns the updated messages. Rows that prove
    /// ineligible when reloaded inside the transaction — consumed by a
    /// concurrent pull, misaddressed, or already terminal — are skipped, so
    /// the result is exactly the set this call consumed; a CAS miss on an
    /// eligible row aborts the whole batch per the peer contract. Used by
    /// the bridge inbox handler, which selects the consumed set by wire size
    /// before committing.
    pub async fn mark_peer_inbox_read(
        &self,
        target_agent_id: &str,
        message_ids: &[String],
    ) -> Result<Vec<PeerMessage>, StoreError> {
        with_conn!(self, conn, {
            begin_immediate(conn).await?;
            let result = mark_peer_inbox_read_conn(conn, target_agent_id, message_ids).await;
            finish_transaction(conn, result).await
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn update_peer_message(
        &self,
        id: &str,
        status: PeerMessageStatus,
        delivered_at: Option<f64>,
        inbox_read_at: Option<f64>,
        completed_at: Option<f64>,
        error: Option<&str>,
        expected_status: PeerMessageStatus,
        require_unread: bool,
    ) -> bool {
        with_conn!(self, conn, {
            update_peer_message_conn(
                conn,
                id,
                status,
                delivered_at,
                inbox_read_at,
                completed_at,
                error,
                expected_status,
                require_unread,
            )
            .await
        })
        .unwrap_or_default()
    }

    pub async fn after_user_direct_delivery(
        &self,
        id: &str,
        now: f64,
    ) -> Result<PeerMessage, StoreError> {
        with_conn!(self, conn, {
            let current = load_peer_message_conn(conn, id)
                .await?
                .ok_or(StoreError::Query)?;
            let updated = PeerMessageStatusMachine::after_user_direct_delivery(&current, now)
                .ok_or(StoreError::Transaction)?;
            let ok = update_peer_message_conn(
                conn,
                id,
                updated.status,
                updated.delivered_at,
                updated.inbox_read_at,
                None,
                None,
                PeerMessageStatus::Queued,
                true,
            )
            .await?;
            if !ok {
                return Err(StoreError::Transaction);
            }
            load_peer_message_conn(conn, id)
                .await?
                .ok_or(StoreError::Query)
        })
    }

    /// A failed or timed-out programmatic write may only annotate a
    /// still-queued, still-unread message (`canApplyWakeFailure` parity): the
    /// row stays `queued` so a later inbox pull still delivers it, but the
    /// wake-failure note explains why nothing reached the terminal.
    /// `Ok(Some)` means the annotate actually ran — a read, running, or
    /// terminal row (or a missing one) returns `Ok(None)` untouched, so a
    /// late flush callback can never re-broadcast a row it did not change.
    pub async fn apply_wake_failure(&self, id: &str) -> Result<Option<PeerMessage>, StoreError> {
        with_conn!(self, conn, {
            let Some(current) = load_peer_message_conn(conn, id).await? else {
                return Ok(None);
            };
            if !PeerMessageStatusMachine::can_apply_wake_failure(&current) {
                return Ok(None);
            }
            let ok = update_peer_message_conn(
                conn,
                id,
                PeerMessageStatus::Queued,
                None,
                None,
                None,
                Some(crate::peer::WAKE_FAILURE_MESSAGE),
                PeerMessageStatus::Queued,
                true,
            )
            .await?;
            if !ok {
                return Err(StoreError::Transaction);
            }
            load_peer_message_conn(conn, id).await
        })
    }

    pub async fn complete_peer_message(
        &self,
        id: &str,
        status: PeerMessageStatus,
        expected_status: PeerMessageStatus,
        error: Option<&str>,
        completed_at: f64,
    ) -> Result<PeerCompleteOutcome, crate::error::PeerError> {
        use crate::error::{PeerError, PeerStoreOutcome};
        if !self.is_operational().await {
            return Err(PeerError::Persistence);
        }
        let updated = self
            .update_peer_message(
                id,
                status,
                None,
                None,
                Some(completed_at),
                error,
                expected_status,
                false,
            )
            .await;
        match self.load_peer_message(id).await {
            Ok(current) => {
                if updated {
                    current
                        .ok_or(PeerError::Persistence)
                        .map(|message| PeerCompleteOutcome {
                            message,
                            applied: true,
                        })
                } else {
                    PeerStoreOutcome::update_miss(
                        self.is_operational().await,
                        current.as_ref(),
                        status,
                    )
                    .map(|message| PeerCompleteOutcome {
                        message,
                        applied: false,
                    })
                }
            }
            Err(_) => Err(PeerError::Persistence),
        }
    }

    pub async fn save_peer_memory(&self, entry: &PeerMemoryEntry) -> bool {
        with_conn!(self, conn, { save_peer_memory_conn(conn, entry).await }).unwrap_or_default()
    }

    pub async fn load_peer_memory(
        &self,
        key: Option<&str>,
        limit: i32,
    ) -> Result<Vec<PeerMemoryEntry>, StoreError> {
        self.query_peer_memory(&PeerMemoryQuery {
            key: key.map(str::to_string),
            limit: Some(limit),
            ..PeerMemoryQuery::default()
        })
        .await
    }

    pub async fn query_peer_memory(
        &self,
        query: &PeerMemoryQuery,
    ) -> Result<Vec<PeerMemoryEntry>, StoreError> {
        with_conn!(self, conn, { load_peer_memory_conn(conn, query).await })
    }

    /// Expired rows sweep. Failures are surfaced — a retention sweep that
    /// silently cannot run would let audit/peer data grow past its policy
    /// without anyone noticing.
    pub async fn prune_expired_data(&self, now: f64) -> Result<RetentionReport, StoreError> {
        with_conn!(self, conn, { prune_expired_data_conn(conn, now).await })
    }

    pub async fn add_project(&self, project: &Project) -> bool {
        with_conn!(self, conn, {
            begin_immediate(conn).await?;
            let result = sqlx::query(
                "INSERT INTO projects (id, name, path, sort_order)
                 VALUES (?, ?, ?, (SELECT COALESCE(MAX(sort_order), -1) + 1 FROM projects));",
            )
            .bind(&project.id)
            .bind(&project.name)
            .bind(&project.path)
            .execute(&mut *conn)
            .await
            .map(|_| ())
            .map_err(|_| StoreError::Query);
            finish_transaction(conn, result).await
        })
        .is_ok()
    }

    /// Forget a project row (never touches the folder on disk) and clear the
    /// current-project pointer if it referenced it — SessionStore parity.
    pub async fn remove_project(&self, id: &str) -> bool {
        with_conn!(self, conn, {
            begin_immediate(conn).await?;
            let result = async {
                sqlx::query("DELETE FROM projects WHERE id = ?;")
                    .bind(id)
                    .execute(&mut *conn)
                    .await
                    .map_err(|_| StoreError::Query)?;
                sqlx::query("DELETE FROM meta WHERE key = 'current_project' AND value = ?;")
                    .bind(id)
                    .execute(&mut *conn)
                    .await
                    .map_err(|_| StoreError::Query)?;
                Ok::<(), StoreError>(())
            }
            .await;
            finish_transaction(conn, result).await
        })
        .is_ok()
    }

    pub async fn load_projects(&self) -> Result<Vec<Project>, StoreError> {
        with_conn!(self, conn, {
            let rows = sqlx::query("SELECT id, name, path FROM projects ORDER BY sort_order;")
                .fetch_all(&mut *conn)
                .await
                .map_err(|_| StoreError::Query)?;
            let mut result = Vec::new();
            for row in rows {
                result.push(Project {
                    id: row.try_get("id").map_err(|_| StoreError::Query)?,
                    name: row.try_get("name").map_err(|_| StoreError::Query)?,
                    path: row.try_get("path").map_err(|_| StoreError::Query)?,
                });
            }
            Ok(result)
        })
    }
}

async fn open_inner(path: &Path) -> Result<ReadyStore, StoreError> {
    let exists = match fs::symlink_metadata(path) {
        Ok(meta) => {
            if !is_regular_file(&meta) {
                return Err(StoreError::Unavailable);
            }
            true
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
        Err(_) => return Err(StoreError::Unavailable),
    };

    // A path that already exists must be a readable SQLite file — an empty
    // or unrecognized file is corruption or a foreign file, and initializing
    // it as a fresh database would silently mask lost state. Fail closed
    // and leave the file untouched.
    let peeked = if exists {
        match peek_user_version(path) {
            Some(version) => Some(version),
            None => {
                eprintln!("[store] open_inner: peek_user_version -> None");
                return Err(StoreError::Unavailable);
            }
        }
    } else {
        None
    };
    if let Some(version) = peeked {
        if version > CURRENT_SCHEMA_VERSION {
            return Err(StoreError::Migration);
        }
        if version == CURRENT_SCHEMA_VERSION {
            match validate_existing_current(path).await {
                Ok(true) => {}
                Ok(false) => return Err(StoreError::Migration),
                Err(e) => {
                    eprintln!("[store] open_inner: validate_existing_current -> {:?}", e);
                    return Err(e);
                }
            }
        }
    }

    let options = sqlite_options(path, !exists);
    // A single-connection pool either hands out its conn or reconnects —
    // neither may wait minutes: a wedged checkout or a foreign writer would
    // otherwise stall every serialized caller (and, via the shared mutex,
    // the whole bridge) for the default 30s per attempt.
    let pool = SqlitePoolOptions::new()
        .max_connections(1)
        .acquire_timeout(ACQUIRE_TIMEOUT)
        .connect_with(options.clone())
        .await
        .map_err(|e| {
            eprintln!("[store] open_inner: connect_with -> {}", e);
            StoreError::Unavailable
        })?;

    if let Err(error) = restrict_file_mode(path) {
        eprintln!("[store] open_inner: restrict_file_mode -> {:?}", error);
        pool.close().await;
        return Err(error);
    }

    let mut conn = match pool.acquire().await {
        Ok(conn) => conn,
        Err(e) => {
            eprintln!("[store] open_inner: acquire -> {}", e);
            return Err(StoreError::Unavailable);
        }
    };
    match migrate(&mut conn).await {
        Ok(()) => {
            drop(conn);
            Ok(ReadyStore {
                pool,
                options,
                acquire_failures: 0,
                operational: true,
                initialization_error: None,
                on_fatal: None,
            })
        }
        Err(error) => {
            eprintln!("[store] open_inner: migrate -> {:?}", error);
            drop(conn);
            pool.close().await;
            Err(error)
        }
    }
}

async fn validate_existing_current(path: &Path) -> Result<bool, StoreError> {
    // Not read-only: `sqlite_options` applies `PRAGMA journal_mode=delete`
    // on connect, and a read-only conn cannot open a file whose header says
    // WAL (missing -shm recovery) nor apply the pragma — it fails with
    // SQLITE_IOERR_LOCK and the store never reaches the pool that would
    // self-heal the file back to rollback mode.
    let options = sqlite_options(path, false);
    let mut conn = SqliteConnection::connect_with(&options)
        .await
        .map_err(|e| {
            eprintln!("[store] validate_existing_current: connect -> {}", e);
            StoreError::Unavailable
        })?;
    let version = pragma_user_version(&mut conn).await?;
    if version > CURRENT_SCHEMA_VERSION {
        let _ = conn.close().await;
        return Err(StoreError::Migration);
    }
    if version != CURRENT_SCHEMA_VERSION {
        let _ = conn.close().await;
        return Ok(true);
    }
    let valid = validate_current_schema(&mut conn).await?;
    let _ = conn.close().await;
    Ok(valid)
}

fn sqlite_options(path: &Path, create_if_missing: bool) -> SqliteConnectOptions {
    SqliteConnectOptions::new()
        .filename(path)
        .create_if_missing(create_if_missing)
        .journal_mode(SqliteJournalMode::Delete)
        .busy_timeout(Duration::from_millis(BUSY_TIMEOUT_MS))
}

fn is_regular_file(meta: &fs::Metadata) -> bool {
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return false;
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
        if meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return false;
        }
    }
    true
}

fn peek_user_version(path: &Path) -> Option<i32> {
    let mut file = fs::File::open(path).ok()?;
    let len = file.seek(std::io::SeekFrom::End(0)).ok()?;
    if len < 100 {
        return None;
    }
    file.seek(std::io::SeekFrom::Start(0)).ok()?;
    let mut buf = [0u8; 100];
    file.read_exact(&mut buf).ok()?;
    if !buf.starts_with(SQLITE_HEADER) {
        return None;
    }
    Some(i32::from_be_bytes([buf[60], buf[61], buf[62], buf[63]]))
}

fn restrict_file_mode(path: &Path) -> Result<(), StoreError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let perms = fs::Permissions::from_mode(0o600);
        fs::set_permissions(path, perms).map_err(|_| StoreError::Unavailable)?;
        let mode = fs::metadata(path)
            .map_err(|_| StoreError::Unavailable)?
            .permissions()
            .mode()
            & 0o777;
        if mode != 0o600 {
            return Err(StoreError::Unavailable);
        }
    }
    let _ = path;
    Ok(())
}

async fn migrate(conn: &mut SqliteConnection) -> Result<(), StoreError> {
    let mut version = pragma_user_version(conn).await?;
    if version > CURRENT_SCHEMA_VERSION {
        return Err(StoreError::Migration);
    }
    if version == CURRENT_SCHEMA_VERSION {
        if !validate_current_schema(conn).await? {
            return Err(StoreError::Migration);
        }
        let _ = prune_expired_data_conn(conn, unix_now()).await;
        return Ok(());
    }

    begin_immediate(conn)
        .await
        .map_err(|_| StoreError::Migration)?;
    let result = migrate_ladder(conn, &mut version).await;
    match result {
        Ok(()) => match commit(conn).await {
            Ok(()) => {
                let _ = prune_expired_data_conn(conn, unix_now()).await;
                Ok(())
            }
            // A failed migration COMMIT can leave the transaction open —
            // roll back so the connection is not handed on mid-transaction.
            Err(_) => {
                let _ = rollback(conn).await;
                Err(StoreError::Migration)
            }
        },
        Err(error) => {
            let _ = rollback(conn).await;
            Err(error)
        }
    }
}

async fn migrate_ladder(conn: &mut SqliteConnection, version: &mut i32) -> Result<(), StoreError> {
    exec(
        conn,
        r#"
            CREATE TABLE IF NOT EXISTS windows (
                sort_order INTEGER PRIMARY KEY,
                provider   TEXT NOT NULL,
                name       TEXT NOT NULL,
                x          REAL NOT NULL,
                y          REAL NOT NULL,
                width      REAL NOT NULL,
                height     REAL NOT NULL,
                workspace  TEXT,
                world_x    REAL,
                world_y    REAL,
                world_width REAL,
                world_height REAL,
                id         TEXT
            );
        "#,
    )
    .await?;
    exec(
        conn,
        r#"
            CREATE TABLE IF NOT EXISTS projects (
                id         TEXT PRIMARY KEY,
                name       TEXT NOT NULL,
                path       TEXT NOT NULL UNIQUE,
                sort_order INTEGER NOT NULL
            );
        "#,
    )
    .await?;
    exec(
        conn,
        r#"
            CREATE TABLE IF NOT EXISTS meta (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
        "#,
    )
    .await?;
    exec(
        conn,
        r#"
            CREATE TABLE IF NOT EXISTS browser_cards (
                id         TEXT PRIMARY KEY,
                url        TEXT NOT NULL,
                title      TEXT NOT NULL,
                source_name TEXT,
                x          REAL NOT NULL,
                y          REAL NOT NULL,
                width      REAL NOT NULL,
                height     REAL NOT NULL,
                world_x    REAL,
                world_y    REAL,
                world_width REAL,
                world_height REAL,
                sort_order INTEGER NOT NULL
            );
        "#,
    )
    .await?;

    if *version == 0 {
        if !column_exists(conn, "windows", "workspace").await?
            && !try_exec(conn, "ALTER TABLE windows ADD COLUMN workspace TEXT;").await
        {
            return Err(StoreError::Migration);
        }
        set_user_version(conn, 1).await?;
        *version = 1;
    }
    if *version < 2 {
        set_user_version(conn, 2).await?;
        *version = 2;
    }
    if *version < 3 {
        if !column_exists(conn, "browser_cards", "source_name").await?
            && !try_exec(
                conn,
                "ALTER TABLE browser_cards ADD COLUMN source_name TEXT;",
            )
            .await
        {
            return Err(StoreError::Migration);
        }
        set_user_version(conn, 3).await?;
        *version = 3;
    }
    if *version < 4 {
        for (table, column) in [
            ("windows", "world_x"),
            ("windows", "world_y"),
            ("windows", "world_width"),
            ("windows", "world_height"),
            ("browser_cards", "world_x"),
            ("browser_cards", "world_y"),
            ("browser_cards", "world_width"),
            ("browser_cards", "world_height"),
        ] {
            if !column_exists(conn, table, column).await? {
                let sql = format!("ALTER TABLE {table} ADD COLUMN {column} REAL;");
                if !try_exec(conn, &sql).await {
                    return Err(StoreError::Migration);
                }
            }
        }
        set_user_version(conn, 4).await?;
        *version = 4;
    }
    if *version < 5 {
        if !column_exists(conn, "windows", "id").await?
            && !try_exec(conn, "ALTER TABLE windows ADD COLUMN id TEXT;").await
        {
            return Err(StoreError::Migration);
        }
        set_user_version(conn, 5).await?;
        *version = 5;
    }
    if *version < 11 {
        exec(
            conn,
            r#"
                CREATE TABLE IF NOT EXISTS peer_messages (
                    id TEXT PRIMARY KEY,
                    sender_agent_id TEXT,
                    sender_name TEXT NOT NULL,
                    target_agent_id TEXT NOT NULL,
                    target_name TEXT NOT NULL,
                    body TEXT NOT NULL,
                    conversation_id TEXT,
                    reply_to_id TEXT,
                    status TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    delivered_at REAL,
                    inbox_read_at REAL,
                    completed_at REAL,
                    error TEXT
                );
            "#,
        )
        .await?;
        exec(
            conn,
            r#"
                CREATE INDEX IF NOT EXISTS idx_peer_messages_target_status_created
                ON peer_messages(target_agent_id, status, created_at);
            "#,
        )
        .await?;
        exec(
            conn,
            r#"
                CREATE INDEX IF NOT EXISTS idx_peer_messages_sender_created
                ON peer_messages(sender_agent_id, created_at);
            "#,
        )
        .await?;
        exec(
            conn,
            r#"
                CREATE TABLE IF NOT EXISTS peer_memory (
                    id TEXT PRIMARY KEY,
                    scope TEXT NOT NULL,
                    scope_id TEXT NOT NULL,
                    memory_key TEXT NOT NULL,
                    value TEXT NOT NULL,
                    author_agent_id TEXT,
                    author_name TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    UNIQUE(scope, scope_id, memory_key)
                );
            "#,
        )
        .await?;
        exec(
            conn,
            r#"
                CREATE INDEX IF NOT EXISTS idx_peer_memory_scope_updated
                ON peer_memory(scope, scope_id, updated_at);
            "#,
        )
        .await?;
        set_user_version(conn, 11).await?;
        *version = 11;
    }
    if *version < 12 {
        if !column_exists(conn, "peer_messages", "inbox_read_at").await?
            && !try_exec(
                conn,
                "ALTER TABLE peer_messages ADD COLUMN inbox_read_at REAL;",
            )
            .await
        {
            return Err(StoreError::Migration);
        }
        set_user_version(conn, 12).await?;
        *version = 12;
    }
    Ok(())
}

async fn validate_current_schema(conn: &mut SqliteConnection) -> Result<bool, StoreError> {
    let required: &[(&str, &[&str])] = &[
        (
            "windows",
            &[
                "sort_order",
                "provider",
                "name",
                "x",
                "y",
                "width",
                "height",
                "workspace",
                "world_x",
                "world_y",
                "world_width",
                "world_height",
                "id",
            ],
        ),
        ("projects", &["id", "name", "path", "sort_order"]),
        ("meta", &["key", "value"]),
        (
            "browser_cards",
            &[
                "id",
                "url",
                "title",
                "source_name",
                "x",
                "y",
                "width",
                "height",
                "world_x",
                "world_y",
                "world_width",
                "world_height",
                "sort_order",
            ],
        ),
        (
            "peer_messages",
            &[
                "id",
                "sender_agent_id",
                "sender_name",
                "target_agent_id",
                "target_name",
                "body",
                "conversation_id",
                "reply_to_id",
                "status",
                "created_at",
                "delivered_at",
                "inbox_read_at",
                "completed_at",
                "error",
            ],
        ),
        (
            "peer_memory",
            &[
                "id",
                "scope",
                "scope_id",
                "memory_key",
                "value",
                "author_agent_id",
                "author_name",
                "created_at",
                "updated_at",
            ],
        ),
    ];
    for (table, columns) in required {
        if !table_exists(conn, table).await? {
            return Ok(false);
        }
        let present = table_columns(conn, table).await?;
        if !columns.iter().all(|column| present.contains(*column)) {
            return Ok(false);
        }
    }
    Ok(true)
}

async fn table_exists(conn: &mut SqliteConnection, table: &str) -> Result<bool, StoreError> {
    let row = sqlx::query("SELECT type FROM sqlite_master WHERE name = ? LIMIT 1;")
        .bind(table)
        .fetch_optional(&mut *conn)
        .await
        .map_err(|_| StoreError::Migration)?;
    Ok(row
        .and_then(|row| row.try_get::<String, _>(0).ok())
        .is_some_and(|kind| kind == "table"))
}

async fn table_columns(
    conn: &mut SqliteConnection,
    table: &str,
) -> Result<std::collections::HashSet<String>, StoreError> {
    if !is_ident(table) {
        return Err(StoreError::Migration);
    }
    let sql = format!("PRAGMA table_info(\"{table}\");");
    let rows = sqlx::query(&sql)
        .fetch_all(&mut *conn)
        .await
        .map_err(|_| StoreError::Migration)?;
    let mut columns = std::collections::HashSet::new();
    for row in rows {
        let name: String = row.try_get(1).map_err(|_| StoreError::Migration)?;
        columns.insert(name);
    }
    Ok(columns)
}

async fn column_exists(
    conn: &mut SqliteConnection,
    table: &str,
    column: &str,
) -> Result<bool, StoreError> {
    Ok(table_columns(conn, table).await?.contains(column))
}

fn is_ident(value: &str) -> bool {
    let mut chars = value.chars();
    matches!(chars.next(), Some(ch) if ch.is_ascii_alphabetic() || ch == '_')
        && chars.all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
}

async fn exec(conn: &mut SqliteConnection, sql: &str) -> Result<(), StoreError> {
    sqlx::query(sql)
        .execute(&mut *conn)
        .await
        .map(|_| ())
        .map_err(|_| StoreError::Migration)
}

async fn try_exec(conn: &mut SqliteConnection, sql: &str) -> bool {
    sqlx::query(sql).execute(&mut *conn).await.is_ok()
}

async fn pragma_user_version(conn: &mut SqliteConnection) -> Result<i32, StoreError> {
    let row = sqlx::query("PRAGMA user_version;")
        .fetch_one(&mut *conn)
        .await
        .map_err(|_| StoreError::Unavailable)?;
    row.try_get::<i32, _>(0)
        .map_err(|_| StoreError::Unavailable)
}

async fn set_user_version(conn: &mut SqliteConnection, version: i32) -> Result<(), StoreError> {
    if !(0..=CURRENT_SCHEMA_VERSION).contains(&version) {
        return Err(StoreError::Migration);
    }
    exec(conn, &format!("PRAGMA user_version = {version};")).await
}

async fn begin_immediate(conn: &mut SqliteConnection) -> Result<(), StoreError> {
    sqlx::query("BEGIN IMMEDIATE;")
        .execute(&mut *conn)
        .await
        .map(|_| ())
        .map_err(|_| StoreError::Transaction)
}

async fn commit(conn: &mut SqliteConnection) -> Result<(), StoreError> {
    sqlx::query("COMMIT;")
        .execute(&mut *conn)
        .await
        .map(|_| ())
        .map_err(|_| StoreError::Transaction)
}

async fn rollback(conn: &mut SqliteConnection) -> Result<(), StoreError> {
    sqlx::query("ROLLBACK;")
        .execute(&mut *conn)
        .await
        .map(|_| ())
        .map_err(|_| StoreError::Transaction)
}

/// Ends a `BEGIN IMMEDIATE` block. In `journal_mode=Delete` a failed COMMIT
/// can leave the transaction open; returning the connection to the pool in
/// that state would wedge every later `BEGIN` on it (sqlx does not track raw
/// `BEGIN` statements), so a failed commit always attempts a rollback. If the
/// rollback itself fails the connection is no longer trustworthy — the caller
/// sees `Wedged` and the store marks itself dead instead of failing forever.
async fn finish_transaction<T>(
    conn: &mut SqliteConnection,
    result: Result<T, StoreError>,
) -> Result<T, StoreError> {
    match result {
        Ok(value) => match commit(conn).await {
            Ok(()) => Ok(value),
            Err(commit_error) => {
                if rollback(conn).await.is_err() {
                    return Err(StoreError::Wedged);
                }
                Err(commit_error)
            }
        },
        Err(error) => {
            if rollback(conn).await.is_err() {
                return Err(StoreError::Wedged);
            }
            Err(error)
        }
    }
}

async fn replace_windows(
    conn: &mut SqliteConnection,
    windows: &[StoredWindow],
) -> Result<(), StoreError> {
    exec(conn, "DELETE FROM windows;")
        .await
        .map_err(|_| StoreError::Transaction)?;
    for (index, window) in windows.iter().enumerate() {
        sqlx::query(
            "INSERT INTO windows (sort_order, provider, name, x, y, width, height, workspace, world_x, world_y, world_width, world_height, id)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        )
        .bind(index as i64)
        .bind(&window.provider_id)
        .bind(&window.name)
        .bind(window.x)
        .bind(window.y)
        .bind(window.width)
        .bind(window.height)
        .bind(window.workspace.as_deref())
        .bind(window.world_x)
        .bind(window.world_y)
        .bind(window.world_width)
        .bind(window.world_height)
        .bind(window.id.as_deref())
        .execute(&mut *conn)
        .await
        .map_err(|_| StoreError::Transaction)?;
    }
    Ok(())
}

async fn replace_browsers(
    conn: &mut SqliteConnection,
    browsers: &[StoredBrowser],
) -> Result<(), StoreError> {
    exec(conn, "DELETE FROM browser_cards;")
        .await
        .map_err(|_| StoreError::Transaction)?;
    for (index, browser) in browsers.iter().enumerate() {
        sqlx::query(
            "INSERT INTO browser_cards (id, url, title, source_name, x, y, width, height, world_x, world_y, world_width, world_height, sort_order)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        )
        .bind(&browser.id)
        .bind(&browser.url)
        .bind(&browser.title)
        .bind(browser.source_name.as_deref())
        .bind(browser.x)
        .bind(browser.y)
        .bind(browser.width)
        .bind(browser.height)
        .bind(browser.world_x)
        .bind(browser.world_y)
        .bind(browser.world_width)
        .bind(browser.world_height)
        .bind(index as i64)
        .execute(&mut *conn)
        .await
        .map_err(|_| StoreError::Transaction)?;
    }
    Ok(())
}

async fn load_windows_conn(conn: &mut SqliteConnection) -> Result<Vec<StoredWindow>, StoreError> {
    let rows = sqlx::query(
        "SELECT provider, name, x, y, width, height, workspace, world_x, world_y, world_width, world_height, id
         FROM windows ORDER BY sort_order;",
    )
    .fetch_all(&mut *conn)
    .await
    .map_err(|_| StoreError::Query)?;
    let mut result = Vec::new();
    for row in rows {
        result.push(StoredWindow {
            provider_id: row.try_get("provider").map_err(|_| StoreError::Query)?,
            name: row.try_get("name").map_err(|_| StoreError::Query)?,
            x: row.try_get("x").map_err(|_| StoreError::Query)?,
            y: row.try_get("y").map_err(|_| StoreError::Query)?,
            width: row.try_get("width").map_err(|_| StoreError::Query)?,
            height: row.try_get("height").map_err(|_| StoreError::Query)?,
            workspace: row.try_get("workspace").map_err(|_| StoreError::Query)?,
            world_x: row.try_get("world_x").map_err(|_| StoreError::Query)?,
            world_y: row.try_get("world_y").map_err(|_| StoreError::Query)?,
            world_width: row.try_get("world_width").map_err(|_| StoreError::Query)?,
            world_height: row.try_get("world_height").map_err(|_| StoreError::Query)?,
            id: row.try_get("id").map_err(|_| StoreError::Query)?,
        });
    }
    Ok(result)
}

async fn load_browsers_conn(conn: &mut SqliteConnection) -> Result<Vec<StoredBrowser>, StoreError> {
    let rows = sqlx::query(
        "SELECT id, url, title, source_name, x, y, width, height, world_x, world_y, world_width, world_height
         FROM browser_cards ORDER BY sort_order;",
    )
    .fetch_all(&mut *conn)
    .await
    .map_err(|_| StoreError::Query)?;
    let mut result = Vec::new();
    for row in rows {
        result.push(StoredBrowser {
            id: row.try_get("id").map_err(|_| StoreError::Query)?,
            url: row.try_get("url").map_err(|_| StoreError::Query)?,
            title: row.try_get("title").map_err(|_| StoreError::Query)?,
            source_name: row.try_get("source_name").map_err(|_| StoreError::Query)?,
            x: row.try_get("x").map_err(|_| StoreError::Query)?,
            y: row.try_get("y").map_err(|_| StoreError::Query)?,
            width: row.try_get("width").map_err(|_| StoreError::Query)?,
            height: row.try_get("height").map_err(|_| StoreError::Query)?,
            world_x: row.try_get("world_x").map_err(|_| StoreError::Query)?,
            world_y: row.try_get("world_y").map_err(|_| StoreError::Query)?,
            world_width: row.try_get("world_width").map_err(|_| StoreError::Query)?,
            world_height: row.try_get("world_height").map_err(|_| StoreError::Query)?,
            is_local_preview: false,
        });
    }
    Ok(result)
}

const PEER_SELECT: &str = "SELECT id, sender_agent_id, sender_name, target_agent_id, target_name,
       body, conversation_id, reply_to_id, status, created_at,
       delivered_at, inbox_read_at, completed_at, error
FROM peer_messages";

async fn save_peer_message_conn(
    conn: &mut SqliteConnection,
    message: &PeerMessage,
) -> Result<bool, StoreError> {
    let result = sqlx::query(
        "INSERT INTO peer_messages
            (id, sender_agent_id, sender_name, target_agent_id, target_name,
             body, conversation_id, reply_to_id, status, created_at,
             delivered_at, inbox_read_at, completed_at, error)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(id) DO NOTHING;",
    )
    .bind(&message.id)
    .bind(message.sender_agent_id.as_deref())
    .bind(&message.sender_name)
    .bind(&message.target_agent_id)
    .bind(&message.target_name)
    .bind(&message.body)
    .bind(message.conversation_id.as_deref())
    .bind(message.reply_to_id.as_deref())
    .bind(message.status.as_str())
    .bind(message.created_at)
    .bind(message.delivered_at)
    .bind(message.inbox_read_at)
    .bind(message.completed_at)
    .bind(message.error.as_deref())
    .execute(&mut *conn)
    .await
    .map_err(|_| StoreError::Query)?;
    if result.rows_affected() > 0 {
        return Ok(true);
    }
    Ok(load_peer_message_conn(conn, &message.id).await? == Some(message.clone()))
}

async fn load_peer_message_conn(
    conn: &mut SqliteConnection,
    id: &str,
) -> Result<Option<PeerMessage>, StoreError> {
    let sql = format!("{PEER_SELECT} WHERE id = ? LIMIT 1;");
    let row = sqlx::query(&sql)
        .bind(id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(|_| StoreError::Query)?;
    match row {
        Some(row) => Ok(Some(decode_peer_message(&row)?)),
        None => Ok(None),
    }
}

async fn load_peer_messages_conn(
    conn: &mut SqliteConnection,
    query: &PeerMessageQuery,
) -> Result<Vec<PeerMessage>, StoreError> {
    if query.target_agent_id.is_some() && query.target_agent_ids.is_some() {
        return Ok(Vec::new());
    }
    let mut filters = Vec::new();
    let mut values: Vec<String> = Vec::new();
    if let Some(ids) = &query.target_agent_ids {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let mut sorted = ids.clone();
        sorted.sort();
        let placeholders = vec!["?"; sorted.len()].join(", ");
        filters.push(format!("target_agent_id IN ({placeholders})"));
        values.extend(sorted);
    } else if let Some(target) = &query.target_agent_id {
        filters.push("target_agent_id = ?".to_string());
        values.push(target.clone());
    }
    if let Some(sender) = &query.sender_agent_id {
        filters.push("sender_agent_id = ?".to_string());
        values.push(sender.clone());
    }
    if let Some(status) = query.status {
        filters.push("status = ?".to_string());
        values.push(status.as_str().to_string());
    }
    if query.unread_only {
        filters.push("inbox_read_at IS NULL".to_string());
    }
    if query.non_terminal_only {
        filters.push("status NOT IN ('complete', 'failed')".to_string());
    }
    if query.agent_origin_only {
        filters.push("sender_agent_id IS NOT NULL".to_string());
    }
    let mut sql = PEER_SELECT.to_string();
    if !filters.is_empty() {
        sql.push_str(" WHERE ");
        sql.push_str(&filters.join(" AND "));
    }
    if query.newest_first {
        sql.push_str(" ORDER BY created_at DESC, id DESC LIMIT ?;");
    } else {
        sql.push_str(" ORDER BY created_at ASC, id ASC LIMIT ?;");
    }
    let limit = clamp_inbox_limit(query.limit.unwrap_or(DEFAULT_INBOX_LIMIT));
    let mut statement = sqlx::query(&sql);
    for value in &values {
        statement = statement.bind(value);
    }
    statement = statement.bind(limit);
    let rows = statement
        .fetch_all(&mut *conn)
        .await
        .map_err(|_| StoreError::Query)?;
    let mut result = Vec::new();
    for row in rows {
        result.push(decode_peer_message(&row)?);
    }
    Ok(result)
}

async fn mark_peer_inbox_read_conn(
    conn: &mut SqliteConnection,
    target_agent_id: &str,
    message_ids: &[String],
) -> Result<Vec<PeerMessage>, StoreError> {
    let read_at = unix_now();
    let mut pulled = Vec::new();
    for id in message_ids {
        let Some(message) = load_peer_message_conn(conn, id).await? else {
            continue;
        };
        // Only the addressed agent's still-unread rows may be consumed.
        if message.target_agent_id != target_agent_id || message.inbox_read_at.is_some() {
            continue;
        }
        let Some(updated) = PeerMessageStatusMachine::after_inbox_pull(&message, read_at) else {
            continue;
        };
        // The row was observed eligible inside this transaction, so a CAS
        // miss means the row changed underneath us — the contract rolls the
        // whole batch back rather than delivering a partial set.
        if !update_peer_message_conn(
            conn,
            &message.id,
            updated.status,
            updated.delivered_at,
            Some(read_at),
            None,
            None,
            message.status,
            true,
        )
        .await?
        {
            return Err(StoreError::Transaction);
        }
        pulled.push(updated);
    }
    Ok(pulled)
}

#[allow(clippy::too_many_arguments)]
async fn update_peer_message_conn(
    conn: &mut SqliteConnection,
    id: &str,
    status: PeerMessageStatus,
    delivered_at: Option<f64>,
    inbox_read_at: Option<f64>,
    completed_at: Option<f64>,
    error: Option<&str>,
    expected_status: PeerMessageStatus,
    require_unread: bool,
) -> Result<bool, StoreError> {
    let is_inbox_delivery = require_unread
        && expected_status == PeerMessageStatus::Queued
        && status == PeerMessageStatus::Delivered;
    if !PeerMessageStatusMachine::allows_transition(expected_status, status) && !is_inbox_delivery {
        return Ok(false);
    }
    // An idempotent terminal retry (`complete` on a completed row) already
    // holds every COALESCE'd value — the write would only clobber `error`
    // with the retry's args. Report the row as applied without touching
    // it. Non-terminal self-transitions still write: `delivered`→`delivered`
    // inbox pulls carry a fresh `inbox_read_at`.
    if expected_status == status && status.is_terminal() {
        return Ok(true);
    }
    let mut sql = String::from(
        "UPDATE peer_messages
         SET status = ?, delivered_at = COALESCE(?, delivered_at),
             inbox_read_at = COALESCE(?, inbox_read_at),
             completed_at = COALESCE(?, completed_at), error = ?
         WHERE id = ? AND status = ?",
    );
    if require_unread {
        sql.push_str(" AND inbox_read_at IS NULL");
    }
    sql.push(';');
    let result = sqlx::query(&sql)
        .bind(status.as_str())
        .bind(delivered_at)
        .bind(inbox_read_at)
        .bind(completed_at)
        .bind(error)
        .bind(id)
        .bind(expected_status.as_str())
        .execute(&mut *conn)
        .await
        .map_err(|_| StoreError::Query)?;
    Ok(result.rows_affected() > 0)
}

async fn save_peer_memory_conn(
    conn: &mut SqliteConnection,
    entry: &PeerMemoryEntry,
) -> Result<bool, StoreError> {
    let result = sqlx::query(
        "INSERT INTO peer_memory
            (id, scope, scope_id, memory_key, value, author_agent_id,
             author_name, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(scope, scope_id, memory_key) DO UPDATE SET
            value = excluded.value,
            author_agent_id = excluded.author_agent_id,
            author_name = excluded.author_name,
            updated_at = excluded.updated_at;",
    )
    .bind(&entry.id)
    .bind(entry.scope.as_str())
    .bind(&entry.scope_id)
    .bind(&entry.key)
    .bind(&entry.value)
    .bind(entry.author_agent_id.as_deref())
    .bind(&entry.author_name)
    .bind(entry.created_at)
    .bind(entry.updated_at)
    .execute(&mut *conn)
    .await
    .map_err(|_| StoreError::Query)?;
    Ok(result.rows_affected() > 0)
}

async fn load_peer_memory_conn(
    conn: &mut SqliteConnection,
    query: &PeerMemoryQuery,
) -> Result<Vec<PeerMemoryEntry>, StoreError> {
    let limit = clamp_memory_limit(query.limit.unwrap_or(50));
    let mut filters = Vec::new();
    let mut values: Vec<String> = Vec::new();
    if let Some(scope) = query.scope {
        filters.push("scope = ?".to_string());
        values.push(scope.as_str().to_string());
    }
    if let Some(scope_id) = &query.scope_id {
        filters.push("scope_id = ?".to_string());
        values.push(scope_id.clone());
    }
    if let Some(key) = &query.key {
        filters.push("memory_key = ?".to_string());
        values.push(key.clone());
    }
    if let Some(needle) = &query.query {
        filters.push("(memory_key LIKE ? OR value LIKE ?)".to_string());
        let like = format!("%{needle}%");
        values.push(like.clone());
        values.push(like);
    }
    if let Some(agent_id) = &query.visible_to_agent {
        // shared + thread are readable by every agent; agent scope only
        // when the caller owns it.
        filters.push("(scope != 'agent' OR scope_id = ?)".to_string());
        values.push(agent_id.clone());
    }
    if query.exclude_reserved {
        let placeholders = vec!["?"; crate::RESERVED_MEMORY_KEYS.len()].join(", ");
        filters.push(format!("memory_key NOT IN ({placeholders})"));
        values.extend(
            crate::RESERVED_MEMORY_KEYS
                .iter()
                .map(|key| key.to_string()),
        );
    }
    let mut sql = "SELECT id, scope, scope_id, memory_key, value, author_agent_id,
                    author_name, created_at, updated_at
             FROM peer_memory"
        .to_string();
    if !filters.is_empty() {
        sql.push_str(" WHERE ");
        sql.push_str(&filters.join(" AND "));
    }
    sql.push_str(" ORDER BY updated_at DESC, id DESC LIMIT ?;");
    let mut statement = sqlx::query(&sql);
    for value in &values {
        statement = statement.bind(value);
    }
    statement = statement.bind(limit);
    let rows = statement
        .fetch_all(&mut *conn)
        .await
        .map_err(|_| StoreError::Query)?;
    let mut result = Vec::new();
    for row in rows {
        result.push(decode_peer_memory(&row)?);
    }
    Ok(result)
}

fn decode_peer_memory(row: &SqliteRow) -> Result<PeerMemoryEntry, StoreError> {
    let scope_raw: String = row.try_get("scope").map_err(|_| StoreError::Query)?;
    let scope = PeerMemoryScope::from_sql(&scope_raw).ok_or(StoreError::Query)?;
    Ok(PeerMemoryEntry {
        id: row.try_get("id").map_err(|_| StoreError::Query)?,
        scope,
        scope_id: row.try_get("scope_id").map_err(|_| StoreError::Query)?,
        key: row.try_get("memory_key").map_err(|_| StoreError::Query)?,
        value: row.try_get("value").map_err(|_| StoreError::Query)?,
        author_agent_id: row
            .try_get("author_agent_id")
            .map_err(|_| StoreError::Query)?,
        author_name: row.try_get("author_name").map_err(|_| StoreError::Query)?,
        created_at: row.try_get("created_at").map_err(|_| StoreError::Query)?,
        updated_at: row.try_get("updated_at").map_err(|_| StoreError::Query)?,
    })
}

async fn prune_expired_data_conn(
    conn: &mut SqliteConnection,
    now: f64,
) -> Result<RetentionReport, StoreError> {
    begin_immediate(conn).await?;
    let message_cutoff = now - StorageRetention::TERMINAL_PEER_MESSAGE_MAX_AGE_SECS;
    let memory_cutoff = now - StorageRetention::MEMORY_MAX_AGE_SECS;
    // Retention is best-effort for the caller (`unwrap_or_default`), but a
    // real query/transaction failure must still reach `with_conn!` so the
    // store can mark itself dead instead of pretending the sweep ran.
    let messages = sqlx::query(
        "DELETE FROM peer_messages WHERE created_at < ? AND status IN ('complete', 'failed');",
    )
    .bind(message_cutoff)
    .execute(&mut *conn)
    .await;
    let Ok(messages) = messages else {
        if rollback(conn).await.is_err() {
            return Err(StoreError::Wedged);
        }
        return Err(StoreError::Query);
    };
    let memory = sqlx::query("DELETE FROM peer_memory WHERE updated_at < ?;")
        .bind(memory_cutoff)
        .execute(&mut *conn)
        .await;
    let Ok(memory) = memory else {
        if rollback(conn).await.is_err() {
            return Err(StoreError::Wedged);
        }
        return Err(StoreError::Query);
    };
    match commit(conn).await {
        Ok(()) => Ok(RetentionReport {
            peer_messages_deleted: messages.rows_affected() as i64,
            memory_entries_deleted: memory.rows_affected() as i64,
        }),
        Err(error) => {
            if rollback(conn).await.is_err() {
                return Err(StoreError::Wedged);
            }
            Err(error)
        }
    }
}

fn decode_peer_message(row: &SqliteRow) -> Result<PeerMessage, StoreError> {
    let status_raw: String = row.try_get("status").map_err(|_| StoreError::Query)?;
    let status = PeerMessageStatus::from_sql(&status_raw).ok_or(StoreError::Query)?;
    Ok(PeerMessage {
        id: row.try_get("id").map_err(|_| StoreError::Query)?,
        sender_agent_id: row
            .try_get("sender_agent_id")
            .map_err(|_| StoreError::Query)?,
        sender_name: row.try_get("sender_name").map_err(|_| StoreError::Query)?,
        target_agent_id: row
            .try_get("target_agent_id")
            .map_err(|_| StoreError::Query)?,
        target_name: row.try_get("target_name").map_err(|_| StoreError::Query)?,
        body: row.try_get("body").map_err(|_| StoreError::Query)?,
        conversation_id: row
            .try_get("conversation_id")
            .map_err(|_| StoreError::Query)?,
        reply_to_id: row.try_get("reply_to_id").map_err(|_| StoreError::Query)?,
        status,
        created_at: row.try_get("created_at").map_err(|_| StoreError::Query)?,
        delivered_at: row.try_get("delivered_at").map_err(|_| StoreError::Query)?,
        inbox_read_at: row
            .try_get("inbox_read_at")
            .map_err(|_| StoreError::Query)?,
        completed_at: row.try_get("completed_at").map_err(|_| StoreError::Query)?,
        error: row.try_get("error").map_err(|_| StoreError::Query)?,
    })
}

pub fn unix_now() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs_f64())
        .unwrap_or(0.0)
}
