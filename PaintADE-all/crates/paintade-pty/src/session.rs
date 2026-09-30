//! Portable shell + PTY session (Unix PTY and Windows ConPTY).

use std::collections::VecDeque;
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender, TrySendError};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use crate::command::command_for_pty;
use crate::env::{terminal_environment, TerminalEnvRequest};
use crate::error::PtyError;
use crate::process::{capture_start_time, is_direct_child, terminate_tree, ProcessIdentity};
use crate::readiness::{
    has_interactive_prompt, is_missing_provider_command_output, LaunchEvent, ProviderInputPermit,
    ProviderLaunchReadiness, ProviderPromptEvidence,
};
use crate::status::{FailureKind, StatusSnapshot};
use crate::workspace::resolve_cwd;

/// Delay after first shell output before sending `exec <command>`.
pub const EXEC_HANDOFF_DELAY: Duration = Duration::from_millis(250);
/// Complete startup handshake deadline, including the shell phase.
pub const PROVIDER_LAUNCH_TIMEOUT: Duration = Duration::from_secs(30);
/// Bounded UI event payload (host may chunk further).
pub const MAX_EVENT_PAYLOAD: usize = 64 * 1024;

/// How to spawn a card PTY. The renderer must not mint `agent_token`.
#[derive(Debug, Clone)]
pub struct SpawnRequest {
    pub agent_id: String,
    pub agent_name: Option<String>,
    pub command: Option<String>,
    /// Structured argv form of `command`. Windows spawns it directly as the
    /// ConPTY root — a `command` without `command_argv` fails the spawn rather
    /// than being reparsed under POSIX quoting rules. Unix keeps `command`
    /// as the typed `exec` line; both must describe the same launch.
    pub command_argv: Option<Vec<String>>,
    pub provider_label: Option<String>,
    pub workspace: Option<PathBuf>,
    pub agent_token: Option<String>,
    pub helper_dir: Option<PathBuf>,
    pub bridge_dir: Option<PathBuf>,
    pub cols: u16,
    pub rows: u16,
    pub session_pid: Option<u32>,
    pub session_start: Option<String>,
    pub extra_env: Vec<(String, String)>,
    pub shell: Option<PathBuf>,
    pub launch_timeout: Duration,
    pub exec_delay: Duration,
}

impl Default for SpawnRequest {
    fn default() -> Self {
        Self {
            agent_id: String::new(),
            agent_name: None,
            command: None,
            command_argv: None,
            provider_label: None,
            workspace: None,
            agent_token: None,
            helper_dir: None,
            bridge_dir: None,
            cols: 80,
            rows: 24,
            session_pid: None,
            session_start: None,
            extra_env: Vec::new(),
            shell: None,
            launch_timeout: PROVIDER_LAUNCH_TIMEOUT,
            exec_delay: EXEC_HANDOFF_DELAY,
        }
    }
}

/// Events streamed from a live session. Data is raw PTY bytes.
#[derive(Debug, Clone)]
pub enum PtyEvent {
    Data(Vec<u8>),
    Status(StatusSnapshot),
    Exit { code: Option<i32> },
}

/// Live PTY handle. Dropping or `close` tree-kills the session.
pub struct PtySession {
    inner: Arc<Inner>,
}

struct Inner {
    agent_id: String,
    writer: Mutex<Option<Box<dyn Write + Send>>>,
    /// FIFO for the dedicated writer thread. `portable-pty`'s Unix master
    /// writer is a blocking `libc::write`, so every caller — Tauri command
    /// threads, the PTY reader and the pending-input janitor — only enqueues;
    /// a provider that stops draining stdin can wedge the writer thread but
    /// never the app.
    write_tx: Mutex<Option<SyncSender<WriteJob>>>,
    #[cfg(any(unix, windows))]
    master: Mutex<Option<Box<dyn portable_pty::MasterPty + Send>>>,
    #[cfg(any(unix, windows))]
    child: Mutex<Option<Box<dyn portable_pty::Child + Send + Sync>>>,
    #[cfg(windows)]
    job: Mutex<Option<WindowsJob>>,
    identity: Mutex<ProcessIdentity>,
    shutdown: AtomicBool,
    user_closed: AtomicBool,
    failed: AtomicBool,
    ready: AtomicBool,
    /// False for plain shell cards (no provider command). Programmatic
    /// delivery is refused there — `isPlainShell` parity — because a task
    /// body typed at a bare prompt would execute as a shell command.
    has_provider: bool,
    input_permit: Mutex<ProviderInputPermit>,
    pending_inputs: Mutex<VecDeque<PendingInput>>,
    /// Bounded tail of post-ready output used by the settle gate; reset after
    /// every programmatic write so one prompt arms exactly one input.
    prompt_evidence: Mutex<ProviderPromptEvidence>,
    /// Message ids whose bodies reached the PTY — a redelivery of an already
    /// written message must not add a second terminal line.
    delivered_message_ids: Mutex<VecDeque<String>>,
    /// Message ids whose submit was verified by post-write output evidence.
    /// A redelivery of a typed-but-unverified message resends only the
    /// Return keypress, not the body a second time.
    verified_message_ids: Mutex<VecDeque<String>>,
    /// Provider pushed kitty keyboard enhancement flags (`ESC [ > n u`) —
    /// strict TUIs then expect Enter as `CSI 13 u` and ignore a bare CR.
    /// xterm.js only ever emits CR for Return, so writes translate while on.
    kitty_keyboard: AtomicBool,
    /// Keyboard writes since spawn — a pending submit retry is skipped when
    /// the user typed in the meantime, so a stray Return cannot submit a
    /// half-written line of theirs.
    user_writes: AtomicU64,
    recorder: Mutex<crate::readiness::ActivityRecorder>,
}

/// One programmatic body waiting for the next observed prompt. `on_flush`
/// runs once with `true` after the bytes are actually written, or `false`
/// when the entry is dropped by the 30s pending timeout — the host marks the
/// durable peer row at write time, not at queue time. `message_id` dedupes
/// peer wake-ups — repeated deliveries must not add a second PTY line for
/// the same durable message.
struct PendingInput {
    data: Vec<u8>,
    message_id: Option<String>,
    kind: ProgrammaticInput,
    enqueued_at: std::time::Instant,
    on_flush: Option<Box<dyn FnOnce(bool) + Send>>,
}

/// One unit of work for the session's writer thread. `Bytes` covers
/// keyboard input and the `exec` handoff line; `Programmatic` is a peer/task
/// body whose delivery receipt (`done`) fires only after the bytes reach the
/// PTY — `false` when the write fails.
enum WriteJob {
    Bytes(Vec<u8>),
    Programmatic {
        data: Vec<u8>,
        message_id: Option<String>,
        /// 0 = first write of this body; 1+ = a submit-only retry where the
        /// body was already typed and only the Return is re-sent.
        attempt: u8,
        done: Option<Box<dyn FnOnce(bool) + Send>>,
    },
}

/// Bounded write queue per session — a provider that stops draining stdin
/// rejects new input instead of growing memory without bound.
const WRITE_QUEUE_CAPACITY: usize = 512;

/// Swift `AgentWindowController.maximumPendingInputs` — the peer queue is
/// bounded so a stuck provider cannot accumulate unbounded task bodies.
const MAXIMUM_PENDING_INPUTS: usize = 32;

/// Swift `pendingInputTimeoutInterval` — a queued body that never reaches a
/// writable prompt is dropped after 30s and its receipt reports `false`.
const PENDING_INPUT_TIMEOUT: Duration = Duration::from_secs(30);
/// Swift `pendingInputRetryMinimum/Maximum` — peer wake-ups retry with
/// exponential backoff because a TUI may never re-emit prompt evidence.
const PENDING_RETRY_MIN: Duration = Duration::from_millis(400);
const PENDING_RETRY_MAX: Duration = Duration::from_secs(4);
/// Swift `promptQuietPeriod` — a prompt only arms the input permit once the
/// provider has been silent this long; a mid-render repaint must not count.
const PROMPT_SETTLE_DELAY: Duration = Duration::from_millis(750);
/// Swift `maximumInputCharacters` — a single programmatic body is bounded so
/// a runaway peer cannot stuff unbounded text into a TUI composer.
const MAX_PROGRAMMATIC_CHARS: usize = 32_000;
/// Upper bound on the post-write message-id dedupe set.
const DELIVERED_MESSAGE_ID_LIMIT: usize = 256;
/// Delay between the task body and the Return keypress. Codex's and
/// Devin's TUIs treat a Return that follows a typed burst too closely as
/// part of a paste and swallow it. Measured against Devin CLI 3000.11: a
/// Return 80 ms or 100 ms after a 100-char body never submitted, 150 ms and
/// later always did — so this keeps a wide margin over that window.
const SUBMIT_SPLIT_DELAY: Duration = Duration::from_millis(350);
/// After a programmatic Return, this long of output silence (no busy chrome,
/// composer still on screen) means the keypress never landed — retry once.
const SUBMIT_VERIFY_DELAY: Duration = Duration::from_millis(1200);
/// Late second probe for a TUI that was still rendering at the first one.
const SUBMIT_RECHECK_DELAY: Duration = Duration::from_millis(2500);

/// The keypress a provider accepts as Submit depends on its keyboard mode:
/// kitty-flagged TUIs (Devin's composer) only honour `CSI 13 u`; everyone
/// else takes the carriage return. The retry uses the opposite encoding so
/// a missed kitty detection still reaches the TUI.
fn submit_sequence(kitty: bool, attempt: u8) -> &'static [u8] {
    match (kitty, attempt) {
        (true, 0) => b"\x1b[13u",
        // Devin also accepts CRLF as Enter — the retry path for kitty TUIs.
        (true, _) => b"\r\n",
        (false, 0) => b"\r",
        (false, _) => b"\x1b[13u",
    }
}

/// Result of a programmatic delivery attempt — `written` consumed a permit
/// or force window, `queued` waits for the next observed prompt, `failed`
/// means the bounded queue is full (a delivery error, not silence).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProgrammaticOutcome {
    Written,
    Queued,
    Failed,
}

/// What kind of body a programmatic delivery carries. Only `PeerWake` — the
/// fixed inbox notice — may fall back to the force-send window when the
/// provider merely *looks* idle; a `UserTask` is arbitrary text and must
/// wait for a real prompt permit like keyboard input does. `message_id`
/// cannot stand in for this distinction: user tasks carry one too, for
/// dedupe and the delivery receipt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProgrammaticInput {
    UserTask,
    PeerWake,
}

impl PtySession {
    pub fn agent_id(&self) -> &str {
        &self.inner.agent_id
    }

    pub fn write(&self, data: &[u8]) -> Result<(), PtyError> {
        // A lone CR is the Return keypress itself. Once a provider pushed
        // kitty keyboard flags its composer ignores CR and expects
        // `CSI 13 u` — translate so keyboard input keeps submitting there.
        // Pasted text arrives as a larger blob and keeps its bytes.
        let bytes: &[u8] = if data == b"\r" && self.inner.kitty_keyboard.load(Ordering::SeqCst) {
            b"\x1b[13u"
        } else {
            data
        };
        self.inner.user_writes.fetch_add(1, Ordering::SeqCst);
        enqueue_write(&self.inner, WriteJob::Bytes(bytes.to_vec())).map_err(|_| PtyError::Closed)
    }

    /// Programmatic task delivery — `AgentWindowController.deliver` parity.
    /// Prefer the strict prompt permit; a peer wake may force-send when the
    /// provider is up but its TUI never re-arms the quiet-period permit;
    /// otherwise the body joins a bounded queue retried at the next prompt.
    /// Keyboard input continues to use `write` and remains ungated.
    pub fn deliver_programmatic(
        &self,
        data: &[u8],
        message_id: Option<&str>,
        kind: ProgrammaticInput,
        on_flush: Option<Box<dyn FnOnce(bool) + Send>>,
    ) -> Result<ProgrammaticOutcome, PtyError> {
        if self.inner.shutdown.load(Ordering::SeqCst) {
            return Err(PtyError::Closed);
        }
        // Swift refused peer delivery to plain shells: a task body typed at a
        // bare prompt would run as a shell command. Empty and oversized
        // bodies are rejected the same way (`maximumInputCharacters` parity).
        let body_text = String::from_utf8_lossy(data);
        // A programmatic body is one line of text — control characters are
        // not typeable input: an embedded CR submits the composer mid-body,
        // ESC interrupts it, and NUL/LF/TAB reach the provider as raw key
        // semantics. The single trailing CR is the delivery's own submit
        // terminator, added by the caller, so it is exempt.
        let payload = body_text.strip_suffix('\r').unwrap_or(body_text.as_ref());
        let rejected = !self.inner.has_provider
            || self.inner.failed.load(Ordering::SeqCst)
            || body_text.chars().take(MAX_PROGRAMMATIC_CHARS + 1).count() > MAX_PROGRAMMATIC_CHARS
            || body_text.trim().is_empty()
            || payload.chars().any(char::is_control);
        if rejected {
            if let Some(notify) = on_flush {
                notify(false);
            }
            return Ok(ProgrammaticOutcome::Failed);
        }
        {
            let queue = self
                .inner
                .pending_inputs
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if let Some(id) = message_id {
                if queue
                    .iter()
                    .any(|pending| pending.message_id.as_deref() == Some(id))
                {
                    // Already queued — the pending entry's own receipt will
                    // fire with the real outcome when it flushes.
                    return Ok(ProgrammaticOutcome::Queued);
                }
                if self
                    .inner
                    .delivered_message_ids
                    .lock()
                    .unwrap()
                    .iter()
                    .any(|delivered| delivered == id)
                {
                    drop(queue);
                    // The body already reached the PTY — report the true
                    // prior outcome instead of typing a second line. When
                    // the earlier submit was never verified, a submit-only
                    // job resends just the Return in the background; its own
                    // verifier records the id if it lands.
                    let verified = self
                        .inner
                        .verified_message_ids
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .iter()
                        .any(|delivered| delivered == id);
                    if !verified {
                        let _ = self.write_programmatic_bytes(b"\r", message_id, 0, None);
                    }
                    if let Some(notify) = on_flush {
                        notify(true);
                    }
                    return Ok(ProgrammaticOutcome::Written);
                }
            }
            if queue.is_empty() {
                if self
                    .inner
                    .input_permit
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .consume()
                {
                    drop(queue);
                    self.write_programmatic_bytes(data, message_id, 0, on_flush)?;
                    return Ok(ProgrammaticOutcome::Written);
                }
                // `isReadyForInput` is sticky once the provider launch was
                // observed; the live permit is only the strict fast path. A
                // trust/login/confirm dialog on screen vetoes the force
                // window — the fixed wake body contains `y`/`n` and would
                // answer a `(Y/n)` prompt instead of reaching the composer.
                let (activity, dialog) = {
                    let recorder = self
                        .inner
                        .recorder
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    (recorder.activity(), recorder.has_blocking_dialog())
                };
                let launched = self.inner.ready.load(Ordering::SeqCst);
                if kind == ProgrammaticInput::PeerWake
                    && !dialog
                    && crate::readiness::PeerWakeForcePolicy::should_force_wake(
                        launched, launched, activity,
                    )
                {
                    let _ = self
                        .inner
                        .input_permit
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .consume();
                    drop(queue);
                    self.write_programmatic_bytes(data, message_id, 0, on_flush)?;
                    return Ok(ProgrammaticOutcome::Written);
                }
            }
        }
        let mut queue = self
            .inner
            .pending_inputs
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        // Re-check under the lock that owns the push: `close` sets
        // `shutdown` before draining, so either the entry lands before the
        // drain (and is settled there) or shutdown is seen here; a parallel
        // delivery of the same id that queued first wins the dedupe.
        if self.inner.shutdown.load(Ordering::SeqCst) {
            drop(queue);
            if let Some(notify) = on_flush {
                notify(false);
            }
            return Err(PtyError::Closed);
        }
        if let Some(id) = message_id {
            if queue
                .iter()
                .any(|pending| pending.message_id.as_deref() == Some(id))
            {
                return Ok(ProgrammaticOutcome::Queued);
            }
        }
        if queue.len() < MAXIMUM_PENDING_INPUTS {
            queue.push_back(PendingInput {
                data: data.to_vec(),
                message_id: message_id.map(str::to_owned),
                kind,
                enqueued_at: std::time::Instant::now(),
                on_flush,
            });
            return Ok(ProgrammaticOutcome::Queued);
        }
        drop(queue);
        // A full queue is a delivery failure, not silence — the receipt
        // reports `false` so the row keeps its wake-failure note. The
        // callback fires outside the queue lock like every other receipt.
        if let Some(notify) = on_flush {
            notify(false);
        }
        Ok(ProgrammaticOutcome::Failed)
    }

    /// Codex's TUI treats a large text+CR burst like pasted composer text:
    /// the line appears but CR is not interpreted as Submit. The writer
    /// thread sends the payload first and the physical Return as a separate
    /// PTY event ~80ms later — `writeProgrammaticInput` parity. `done` rides
    /// the job and reports the real write result off the caller's thread.
    fn write_programmatic_bytes(
        &self,
        data: &[u8],
        message_id: Option<&str>,
        attempt: u8,
        done: Option<Box<dyn FnOnce(bool) + Send>>,
    ) -> Result<(), PtyError> {
        match enqueue_write(
            &self.inner,
            WriteJob::Programmatic {
                data: data.to_vec(),
                message_id: message_id.map(str::to_owned),
                attempt,
                done,
            },
        ) {
            Ok(()) => Ok(()),
            // A rejected job must still settle its receipt — dropping `done`
            // silently would leave the durable peer row `queued` forever.
            Err(WriteJob::Programmatic { done, .. }) => {
                if let Some(done) = done {
                    done(false);
                }
                Err(PtyError::Closed)
            }
            Err(WriteJob::Bytes(_)) => Err(PtyError::Closed),
        }
    }

    pub fn resize(&self, cols: u16, rows: u16) -> Result<(), PtyError> {
        #[cfg(any(unix, windows))]
        {
            let guard = self.inner.master.lock().unwrap_or_else(|e| e.into_inner());
            let master = guard.as_ref().ok_or(PtyError::Closed)?;
            master
                .resize(portable_pty::PtySize {
                    rows: rows.max(2),
                    cols: cols.max(2),
                    pixel_width: 0,
                    pixel_height: 0,
                })
                .map_err(|_| PtyError::Closed)
        }
        #[cfg(not(any(unix, windows)))]
        {
            let _ = (cols, rows);
            Err(PtyError::Unsupported)
        }
    }

    pub fn close(&self) {
        self.inner.close(true);
    }

    pub fn identity(&self) -> ProcessIdentity {
        self.inner
            .identity
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    /// Busy/Waiting/Idle derived from recent output — the same signal the
    /// wake policy uses, exposed so the host can surface "agent is sitting
    /// at a prompt" on the card chrome.
    pub fn activity(&self) -> crate::readiness::AgentActivity {
        if self.inner.shutdown.load(Ordering::SeqCst) {
            return crate::readiness::AgentActivity::Idle;
        }
        self.inner
            .recorder
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .activity()
    }
}

impl Drop for PtySession {
    fn drop(&mut self) {
        self.inner.close(true);
    }
}

impl Inner {
    fn close(&self, user_closed: bool) {
        if user_closed {
            self.user_closed.store(true, Ordering::SeqCst);
        }
        if self.shutdown.swap(true, Ordering::SeqCst) {
            return;
        }
        // Bodies still queued at close never reached a prompt — fire each
        // receipt with `false` so the durable peer row gets its wake-failure
        // note instead of staying `queued` forever.
        let drained: Vec<PendingInput> = self
            .pending_inputs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .drain(..)
            .collect();
        for mut pending in drained {
            if let Some(on_flush) = pending.on_flush.take() {
                on_flush(false);
            }
        }
        let identity = self
            .identity
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if identity.start.is_some() {
            terminate_tree(identity.pid, identity.start.as_deref(), false);
        } else if is_direct_child(identity.pid) {
            terminate_tree(identity.pid, None, true);
        }
        #[cfg(any(unix, windows))]
        {
            #[cfg(windows)]
            let _ = self.job.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(mut child) = self.child.lock().unwrap_or_else(|e| e.into_inner()).take() {
                let _ = child.kill();
            }
            // Dropping the sender ends the writer thread once its queue
            // drains; the dead child turns any in-flight blocking write into
            // an immediate EIO, so this never waits on the queue.
            *self.write_tx.lock().unwrap_or_else(|e| e.into_inner()) = None;
            *self.writer.lock().unwrap_or_else(|e| e.into_inner()) = None;
            *self.master.lock().unwrap_or_else(|e| e.into_inner()) = None;
        }
        #[cfg(not(any(unix, windows)))]
        {
            *self.write_tx.lock().unwrap_or_else(|e| e.into_inner()) = None;
            *self.writer.lock().unwrap_or_else(|e| e.into_inner()) = None;
        }
    }
}

/// `$SHELL` else `/bin/zsh` on macOS, else `/bin/bash`. No `-l`. A stale
/// `$SHELL` pointing at a missing binary falls back rather than surfacing
/// as a spawn failure.
pub fn bootstrap_shell(override_shell: Option<&std::path::Path>) -> PathBuf {
    if let Some(path) = override_shell {
        return path.to_path_buf();
    }
    if let Ok(shell) = std::env::var("SHELL") {
        if !shell.is_empty() && PathBuf::from(&shell).is_file() {
            return PathBuf::from(shell);
        }
    }
    if cfg!(target_os = "macos") {
        PathBuf::from("/bin/zsh")
    } else if cfg!(windows) {
        std::env::var_os("COMSPEC")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("cmd.exe"))
    } else {
        PathBuf::from("/bin/bash")
    }
}

pub fn unix_pty_supported() -> bool {
    cfg!(any(unix, windows))
}

/// Spawn a portable PTY session. `portable-pty` selects ConPTY on Windows.
pub fn spawn(request: SpawnRequest) -> Result<(PtySession, Receiver<PtyEvent>), PtyError> {
    #[cfg(any(unix, windows))]
    {
        spawn_portable(request)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = request;
        Err(PtyError::Unsupported)
    }
}

#[cfg(any(unix, windows))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FlushOutcome {
    Empty,
    Denied,
    Written,
}

/// Hand a job to the session writer thread. The failed job is returned so
/// callers can recover its payload and receipt (`flush_next_pending` puts the
/// entry back instead of losing the delivery callback).
fn enqueue_write(inner: &Inner, job: WriteJob) -> Result<(), WriteJob> {
    if inner.shutdown.load(Ordering::SeqCst) {
        return Err(job);
    }
    let sender = inner
        .write_tx
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    let Some(sender) = sender else {
        return Err(job);
    };
    sender.try_send(job).map_err(|error| match error {
        TrySendError::Full(job) | TrySendError::Disconnected(job) => job,
    })
}

/// The only place `write_all` runs — always on the session's writer thread.
/// Blocking on a full PTY input queue stalls this one thread, never the
/// reader, the janitor, or a Tauri command.
#[cfg(any(unix, windows))]
fn direct_write(inner: &Inner, data: &[u8]) -> Result<(), PtyError> {
    if inner.shutdown.load(Ordering::SeqCst) {
        return Err(PtyError::Closed);
    }
    let mut guard = inner.writer.lock().unwrap_or_else(|e| e.into_inner());
    let writer = guard.as_mut().ok_or(PtyError::Closed)?;
    writer.write_all(data).map_err(|_| PtyError::Closed)?;
    writer.flush().ok();
    Ok(())
}

/// `writeProgrammaticInput` on the writer thread: payload first, then the
/// Return keypress as a separate PTY event ~80ms later. The keypress encoding
/// follows the provider's kitty-keyboard state (a bare CR is ignored by
/// kitty-strict composers like Devin's). `done` no longer fires at write
/// time — it rides a verify pass that watches the output tail and retries
/// the Return once when the composer is still on screen.
#[cfg(any(unix, windows))]
fn writer_loop(inner: Arc<Inner>, rx: Receiver<WriteJob>) {
    while let Ok(job) = rx.recv() {
        match job {
            WriteJob::Bytes(data) => {
                let _ = direct_write(&inner, &data);
            }
            WriteJob::Programmatic {
                data,
                message_id,
                attempt,
                done,
            } => {
                let body: &[u8] = data.strip_suffix(b"\r").map_or(&data, |b| b);
                let mut delivered = true;
                if !body.is_empty() {
                    delivered = direct_write(&inner, body).is_ok();
                    if delivered {
                        thread::sleep(SUBMIT_SPLIT_DELAY);
                    }
                }
                if delivered {
                    let kitty = inner.kitty_keyboard.load(Ordering::SeqCst);
                    delivered = direct_write(&inner, submit_sequence(kitty, attempt)).is_ok();
                }
                if delivered {
                    if let Some(id) = message_id.as_deref() {
                        record_delivered(&inner, id);
                    }
                    // `promptEvidence.reset()` parity: the prompt that armed
                    // this write is consumed — a stale tail must not re-arm
                    // the permit.
                    inner
                        .prompt_evidence
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .reset();
                    let user_writes = inner.user_writes.load(Ordering::SeqCst);
                    let echo_probe = std::str::from_utf8(body)
                        .ok()
                        .and_then(crate::readiness::echo_probe);
                    let baseline_output = {
                        let recorder = inner.recorder.lock().unwrap_or_else(|e| e.into_inner());
                        recorder.visible_bytes()
                    };
                    spawn_submit_verifier(
                        Arc::clone(&inner),
                        user_writes,
                        baseline_output,
                        echo_probe,
                        message_id,
                        attempt,
                        done,
                    );
                } else if let Some(done) = done {
                    done(false);
                }
            }
        }
    }
}

/// Post-write submit check. After `SUBMIT_VERIFY_DELAY` the recorder is
/// probed: busy chrome or a vanished composer prove the provider consumed
/// the keypress. A tail still showing the interactive composer means the
/// Return never landed — one submit-only retry goes through the writer with
/// the alternate key encoding, then verification ends. Live TUIs repaint
/// constantly (spinner frames), so output volume is not consumption
/// evidence and must not gate the retry. A picker/trust/confirm dialog
/// vetoes the retry: a stray Return would answer the menu, and the receipt
/// reports `false` because the body was swallowed, not delivered.
///
/// The receipt keeps its "bytes reached the PTY" contract for everything
/// else — the durable row marks delivered at write time — while the
/// `verified` id set records which submits provably landed, so a redelivery
/// of an unverified id resends just the Return instead of a second body.
#[cfg(any(unix, windows))]
fn spawn_submit_verifier(
    inner: Arc<Inner>,
    baseline_user_writes: u64,
    baseline_output: u64,
    echo_probe: Option<String>,
    message_id: Option<String>,
    attempt: u8,
    done: Option<Box<dyn FnOnce(bool) + Send>>,
) {
    let mut done = done;
    let _ = thread::Builder::new()
        .name("paintade-pty-verify".into())
        .spawn(move || {
            thread::sleep(SUBMIT_VERIFY_DELAY);
            if inner.shutdown.load(Ordering::SeqCst) {
                if let Some(notify) = done.take() {
                    notify(true);
                }
                return;
            }
            let (tail, provider_reacted) = {
                let recorder = inner.recorder.lock().unwrap_or_else(|e| e.into_inner());
                (
                    recorder.tail_snapshot(),
                    recorder.visible_bytes().saturating_sub(baseline_output) > 0,
                )
            };
            use crate::readiness::SubmitProbe;
            match crate::readiness::probe_submission(&tail) {
                SubmitProbe::DialogBlocked => {
                    if let Some(notify) = done.take() {
                        notify(false);
                    }
                }
                probe => {
                    // The submit key did not land when the body still echoes
                    // inside the composer region — the strongest signal, also
                    // true beneath busy chrome (a write queued while the
                    // provider was working). An idle composer with zero new
                    // visible output since the write is the second signal:
                    // nothing consumed the keypress. Prompt anchors alone are
                    // not enough — a provider that consumed the body and
                    // printed a response keeps its banner in the tail — and a
                    // retry there injects a stray line as the next input.
                    let echoed = echo_probe
                        .as_deref()
                        .is_some_and(|p| crate::readiness::body_still_in_composer(&tail, p));
                    let retry = attempt == 0
                        && (echoed || (probe == SubmitProbe::ComposerVisible && !provider_reacted))
                        && inner.user_writes.load(Ordering::SeqCst) == baseline_user_writes;
                    if retry {
                        let job = WriteJob::Programmatic {
                            data: b"\r".to_vec(),
                            message_id: message_id.clone(),
                            attempt: attempt + 1,
                            done: None,
                        };
                        let _ = enqueue_write(&inner, job);
                    }
                    let settled = probe == SubmitProbe::Submitted && !echoed;
                    if settled {
                        if let Some(id) = message_id.as_deref() {
                            record_verified(&inner, id);
                        }
                    }
                    if let Some(notify) = done.take() {
                        notify(true);
                    }
                    // Second look for a TUI that was still rendering at the
                    // first probe: its composer can surface the typed body a
                    // few seconds later with the Return swallowed. Only the
                    // echo — our own text sitting in the composer — may
                    // trigger this late retry; anything weaker could inject
                    // a stray Return into whatever the provider shows now.
                    if attempt == 0 && !retry && !settled {
                        thread::sleep(SUBMIT_RECHECK_DELAY);
                        if inner.shutdown.load(Ordering::SeqCst)
                            || inner.user_writes.load(Ordering::SeqCst) != baseline_user_writes
                        {
                            return;
                        }
                        let tail = inner
                            .recorder
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .tail_snapshot();
                        let still_echoed = echo_probe
                            .as_deref()
                            .is_some_and(|p| crate::readiness::body_still_in_composer(&tail, p));
                        if still_echoed
                            && crate::readiness::probe_submission(&tail)
                                != SubmitProbe::DialogBlocked
                        {
                            let _ = enqueue_write(
                                &inner,
                                WriteJob::Programmatic {
                                    data: b"\r".to_vec(),
                                    message_id: message_id.clone(),
                                    attempt: attempt + 1,
                                    done: None,
                                },
                            );
                        }
                    }
                }
            }
        });
}

/// Swift `flushNextPendingInputIfSafe`: only the queue head may write — the
/// strict prompt permit first, then the peer force window for `PeerWake`
/// entries only. A denied head goes back and nothing behind it is tried;
/// Swift never bursts queued bodies into a TUI that showed a single prompt.
#[cfg(any(unix, windows))]
fn flush_next_pending(inner: &Arc<Inner>) -> FlushOutcome {
    let mut pending = {
        let mut queue = inner
            .pending_inputs
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        match queue.pop_front() {
            Some(pending) => pending,
            None => return FlushOutcome::Empty,
        }
    };
    let launched = inner.ready.load(Ordering::SeqCst);
    let (activity, dialog) = {
        let recorder = inner.recorder.lock().unwrap_or_else(|e| e.into_inner());
        (recorder.activity(), recorder.has_blocking_dialog())
    };
    let may_write = inner
        .input_permit
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .consume()
        || (pending.kind == ProgrammaticInput::PeerWake
            && !dialog
            && crate::readiness::PeerWakeForcePolicy::should_force_wake(
                launched, launched, activity,
            ));
    if !may_write {
        inner
            .pending_inputs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push_front(pending);
        return FlushOutcome::Denied;
    }
    let job = WriteJob::Programmatic {
        data: std::mem::take(&mut pending.data),
        message_id: pending.message_id.take(),
        attempt: 0,
        done: pending.on_flush.take(),
    };
    match enqueue_write(inner, job) {
        Ok(()) => FlushOutcome::Written,
        Err(WriteJob::Programmatic {
            data,
            message_id,
            done,
            ..
        }) => {
            pending.data = data;
            pending.message_id = message_id;
            pending.on_flush = done;
            inner
                .pending_inputs
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .push_front(pending);
            FlushOutcome::Denied
        }
        Err(WriteJob::Bytes(_)) => FlushOutcome::Denied,
    }
}

/// Remember that `message_id`'s Return was confirmed by post-write output —
/// a later redelivery of an unverified id resends only the keypress.
#[cfg(any(unix, windows))]
fn record_verified(inner: &Inner, message_id: &str) {
    let mut verified = inner
        .verified_message_ids
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if verified.iter().any(|id| id == message_id) {
        return;
    }
    while verified.len() >= DELIVERED_MESSAGE_ID_LIMIT {
        verified.pop_front();
    }
    verified.push_back(message_id.to_string());
}

/// Remember that `message_id`'s body reached the PTY so a redelivery does
/// not type a second line. Bounded — the oldest ids age out first.
#[cfg(any(unix, windows))]
fn record_delivered(inner: &Inner, message_id: &str) {
    let mut delivered = inner
        .delivered_message_ids
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if delivered.iter().any(|id| id == message_id) {
        return;
    }
    while delivered.len() >= DELIVERED_MESSAGE_ID_LIMIT {
        delivered.pop_front();
    }
    delivered.push_back(message_id.to_string());
}

/// Swift `schedulePendingInputTimeout` + `schedulePendingInputRetry`: queued
/// bodies expire after 30s (receipt reports `false`) and peer-tagged entries
/// retry the head with 0.4s→4s exponential backoff, because a provider TUI
/// may sit at a usable prompt without ever re-emitting prompt evidence.
#[cfg(any(unix, windows))]
fn spawn_pending_janitor(inner: Arc<Inner>) {
    thread::Builder::new()
        .name("paintade-pty-pending".into())
        .spawn(move || {
            let mut retry_delay = PENDING_RETRY_MIN;
            let mut next_retry: Option<std::time::Instant> = None;
            loop {
                thread::sleep(Duration::from_millis(150));
                if inner.shutdown.load(Ordering::SeqCst) {
                    return;
                }
                let now = std::time::Instant::now();
                let mut expired: Vec<PendingInput> = Vec::new();
                {
                    let mut queue = inner
                        .pending_inputs
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    let mut kept = VecDeque::with_capacity(queue.len());
                    while let Some(pending) = queue.pop_front() {
                        if now.duration_since(pending.enqueued_at) >= PENDING_INPUT_TIMEOUT {
                            expired.push(pending);
                        } else {
                            kept.push_back(pending);
                        }
                    }
                    *queue = kept;
                }
                for mut pending in expired {
                    if let Some(on_flush) = pending.on_flush.take() {
                        on_flush(false);
                    }
                }
                // `promptQuietPeriod` parity: a prompt only arms the strict
                // permit once the provider has been silent for 750ms, so a
                // mid-render repaint cannot unlock a write. The evidence
                // buffer is cleared by each programmatic write, so a prompt
                // can arm the permit exactly once.
                if inner.has_provider && inner.ready.load(Ordering::SeqCst) {
                    let settled = inner
                        .recorder
                        .lock()
                        .unwrap()
                        .last_output_elapsed()
                        .is_some_and(|elapsed| elapsed >= PROMPT_SETTLE_DELAY);
                    if settled
                        && inner
                            .prompt_evidence
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .has_prompt()
                    {
                        let _ = inner
                            .input_permit
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .observe_prompt();
                        let _ = flush_next_pending(&inner);
                    }
                }
                // The retry loop exists for a queued `PeerWake` head — only
                // it may write without fresh prompt evidence via the force
                // window. A `UserTask` head flushes on the prompt-driven
                // path above, and anything behind a denied head cannot be
                // reached, so only the front entry keeps the retry alive.
                let has_peer = inner
                    .pending_inputs
                    .lock()
                    .unwrap()
                    .front()
                    .is_some_and(|pending| pending.kind == ProgrammaticInput::PeerWake);
                if !has_peer {
                    next_retry = None;
                    retry_delay = PENDING_RETRY_MIN;
                    continue;
                }
                match next_retry {
                    None => next_retry = Some(now + retry_delay),
                    Some(due) if now < due => {}
                    Some(_) => match flush_next_pending(&inner) {
                        FlushOutcome::Written | FlushOutcome::Empty => {
                            retry_delay = PENDING_RETRY_MIN;
                            next_retry = Some(std::time::Instant::now() + retry_delay);
                        }
                        FlushOutcome::Denied => {
                            retry_delay = (retry_delay * 2).min(PENDING_RETRY_MAX);
                            next_retry = Some(std::time::Instant::now() + retry_delay);
                        }
                    },
                }
            }
        })
        .ok();
}

#[cfg(any(unix, windows))]
fn spawn_portable(mut request: SpawnRequest) -> Result<(PtySession, Receiver<PtyEvent>), PtyError> {
    use portable_pty::{native_pty_system, CommandBuilder, PtySize};

    // Keep `command` and `command_argv` describing the same launch: argv →
    // display line is derivable (Windows spawns argv, readiness echoes the
    // line); display → argv is not, since the string is POSIX-quoted.
    if request.command.is_none() {
        if let Some(argv) = request
            .command_argv
            .as_deref()
            .filter(|argv| !argv.is_empty())
        {
            request.command = Some(crate::command::shell_join(argv));
        }
    }

    let cwd = resolve_cwd(request.workspace.as_deref())?;
    let cols = request.cols.max(2);
    let rows = request.rows.max(2);
    let pty_system = native_pty_system();
    let pair = pty_system
        .openpty(PtySize {
            rows,
            cols,
            pixel_width: 0,
            pixel_height: 0,
        })
        .map_err(|_| PtyError::SpawnFailed)?;

    let shell = bootstrap_shell(request.shell.as_deref());
    // The environment is composed before the Windows command line: provider
    // argv resolution searches the *child's* PATH/PATHEXT, not the host's.
    let env_map = terminal_environment(&TerminalEnvRequest {
        agent_id: Some(request.agent_id.clone()),
        agent_name: request.agent_name.clone(),
        agent_token: request.agent_token.clone(),
        helper_dir: request.helper_dir.clone(),
        bridge_dir: request.bridge_dir.clone(),
        session_pid: request.session_pid,
        session_start: request.session_start.clone(),
        extra_env: request.extra_env.clone(),
    });
    // Unix starts a shell and hands it the provider with `exec`. Windows
    // starts the resolved provider directly as the ConPTY root; feeding a
    // provider command through cmd.exe would leave the shell as the process
    // root and makes tree lifetime/exit reporting unreliable.
    #[cfg(windows)]
    let mut cmd = if let Some(argv) = request
        .command_argv
        .as_deref()
        .filter(|argv| argv.first().is_some_and(|program| !program.is_empty()))
    {
        let pathext = env_map
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case("pathext"))
            .map(|(_, value)| value.as_str());
        match crate::command::windows_spawn::resolve_program(
            &argv[0],
            env_map.get("PATH").map(String::as_str),
            pathext,
        ) {
            // `CreateProcessW` cannot execute batch files — npm installs most
            // provider CLIs as `.cmd` shims, so those go through `cmd /c`
            // with the documented whole-line quoting. The Job Object still
            // owns the resulting cmd → provider tree.
            Some(program) if crate::command::windows_spawn::needs_cmd_shim(&program) => {
                let comspec = env_map
                    .iter()
                    .find(|(key, _)| key.eq_ignore_ascii_case("comspec"))
                    .map(|(_, value)| value.clone())
                    .unwrap_or_else(|| "cmd.exe".to_string());
                let mut command = CommandBuilder::new(comspec);
                for flag in ["/d", "/s", "/c"] {
                    command.arg(flag);
                }
                command.arg(crate::command::windows_spawn::cmd_shim_line(
                    &program,
                    &argv[1..],
                ));
                command
            }
            // Resolved or not, non-batch argv stays a direct spawn — the
            // crate's own PATHEXT search covers the plain `.exe` case.
            _ => {
                let mut command = CommandBuilder::new(&argv[0]);
                for argument in &argv[1..] {
                    command.arg(argument);
                }
                command
            }
        }
    } else {
        // `command` is the POSIX-quoted `exec` display line — splitting it on
        // whitespace would break quoted values like `-c 'key = "value"'`. A
        // provider card must arrive with structured `command_argv`.
        if request
            .command
            .as_deref()
            .is_some_and(|command| !command.trim().is_empty())
        {
            return Err(PtyError::SpawnFailed);
        }
        CommandBuilder::new(&shell)
    };
    #[cfg(not(windows))]
    let mut cmd = CommandBuilder::new(&shell);
    cmd.cwd(&cwd);
    cmd.env_clear();
    for (key, value) in env_map {
        cmd.env(key, value);
    }

    #[allow(unused_mut)]
    let mut child = pair
        .slave
        .spawn_command(cmd)
        .map_err(|_| PtyError::SpawnFailed)?;
    drop(pair.slave);

    let reader = pair
        .master
        .try_clone_reader()
        .map_err(|_| PtyError::SpawnFailed)?;
    let writer = pair
        .master
        .take_writer()
        .map_err(|_| PtyError::SpawnFailed)?;

    let pid = child.process_id().unwrap_or(0);
    let start = if pid > 0 {
        capture_start_time(pid)
    } else {
        None
    };

    #[cfg(windows)]
    let job = if pid > 0 {
        match WindowsJob::for_process(pid) {
            Some(job) => Some(job),
            None => {
                let _ = child.kill();
                return Err(PtyError::SpawnFailed);
            }
        }
    } else {
        None
    };

    let (write_tx, write_rx) = mpsc::sync_channel::<WriteJob>(WRITE_QUEUE_CAPACITY);
    let has_provider = request
        .command
        .as_deref()
        .is_some_and(|command| !command.trim().is_empty());
    let inner = Arc::new(Inner {
        agent_id: request.agent_id.clone(),
        writer: Mutex::new(Some(writer)),
        write_tx: Mutex::new(Some(write_tx)),
        master: Mutex::new(Some(pair.master)),
        child: Mutex::new(Some(child)),
        #[cfg(windows)]
        job: Mutex::new(job),
        identity: Mutex::new(ProcessIdentity { pid, start }),
        shutdown: AtomicBool::new(false),
        user_closed: AtomicBool::new(false),
        failed: AtomicBool::new(false),
        ready: AtomicBool::new(false),
        has_provider,
        input_permit: Mutex::new(ProviderInputPermit::default()),
        pending_inputs: Mutex::new(VecDeque::new()),
        prompt_evidence: Mutex::new(ProviderPromptEvidence::default()),
        verified_message_ids: Mutex::new(VecDeque::new()),
        kitty_keyboard: AtomicBool::new(false),
        user_writes: AtomicU64::new(0),
        delivered_message_ids: Mutex::new(VecDeque::new()),
        recorder: Mutex::new(crate::readiness::ActivityRecorder::default()),
    });

    {
        let worker = Arc::clone(&inner);
        if thread::Builder::new()
            .name("paintade-pty-write".into())
            .spawn(move || writer_loop(worker, write_rx))
            .is_err()
        {
            inner.close(false);
            return Err(PtyError::SpawnFailed);
        }
    }

    let (tx, rx) = mpsc::sync_channel(256);
    let _ = tx.send(PtyEvent::Status(StatusSnapshot::starting(
        request.agent_id.clone(),
    )));

    let mut readiness = ProviderLaunchReadiness::new();
    readiness.configure(request.command.as_deref());
    // A direct Windows provider has already crossed the shell handoff before
    // its first byte reaches the readiness state machine — skip the send
    // phase entirely (`provider_command_did_send` would be a no-op here and
    // the card would wait for a `SendProviderCommand` that never resolves).
    #[cfg(windows)]
    readiness.provider_command_prelaunched();
    let readiness = Arc::new(Mutex::new(readiness));
    let launch_command = request.command.clone();
    let exec_line = if cfg!(windows) {
        None
    } else {
        command_for_pty(launch_command.as_deref())
    };
    let exec_delay = request.exec_delay;
    let provider_label = request
        .provider_label
        .clone()
        .unwrap_or_else(|| "provider".to_string());
    let timeout = request.launch_timeout;
    let needs_timeout = launch_command
        .as_deref()
        .map(|command| !command.trim().is_empty())
        .unwrap_or(false);

    if needs_timeout {
        let timeout_inner = inner.clone();
        let timeout_tx = tx.clone();
        let timeout_id = request.agent_id.clone();
        let timeout_label = provider_label.clone();
        thread::Builder::new()
            .name("paintade-pty-timeout".into())
            .spawn(move || {
                thread::sleep(timeout);
                if timeout_inner.ready.load(Ordering::SeqCst)
                    || timeout_inner.failed.load(Ordering::SeqCst)
                    || timeout_inner.shutdown.load(Ordering::SeqCst)
                {
                    return;
                }
                fail_session(
                    &timeout_inner,
                    &timeout_tx,
                    FailureKind::LaunchTimeout,
                    format!(
                        "{timeout_label} did not provide an interactive prompt within {}s.",
                        timeout.as_secs()
                    ),
                    &timeout_id,
                );
                timeout_inner.close(false);
            })
            .ok();
    }

    let read_inner = inner.clone();
    let read_tx = tx;
    let read_id = request.agent_id.clone();
    thread::Builder::new()
        .name("paintade-pty-read".into())
        .spawn(move || {
            read_loop(ReadArgs {
                inner: read_inner,
                tx: read_tx,
                agent_id: read_id,
                exec_line,
                exec_delay,
                launch_command,
                provider_label,
                readiness,
                reader,
            });
        })
        .map_err(|_| {
            // Mirror the writer-thread failure path — a spawned child must
            // never outlive the session that failed to come up.
            inner.close(false);
            PtyError::SpawnFailed
        })?;

    spawn_pending_janitor(inner.clone());

    Ok((PtySession { inner }, rx))
}

#[cfg(windows)]
struct WindowsJob(windows_sys::Win32::Foundation::HANDLE);

#[cfg(windows)]
unsafe impl Send for WindowsJob {}

#[cfg(windows)]
unsafe impl Sync for WindowsJob {}

#[cfg(windows)]
impl WindowsJob {
    fn for_process(pid: u32) -> Option<Self> {
        use std::mem::size_of;
        use std::ptr::null;
        use windows_sys::Win32::Foundation::CloseHandle;
        use windows_sys::Win32::System::JobObjects::{
            AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
            SetInformationJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
            JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        };
        use windows_sys::Win32::System::Threading::{
            OpenProcess, PROCESS_SET_QUOTA, PROCESS_TERMINATE,
        };

        // A private job with KILL_ON_JOB_CLOSE owns the complete provider
        // tree. Closing the Rust handle is the ConPTY equivalent of the
        // identity-pinned Unix tree teardown.
        let job = unsafe { CreateJobObjectW(null(), null()) };
        if job.is_null() {
            return None;
        }
        let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        let configured = unsafe {
            SetInformationJobObject(
                job,
                JobObjectExtendedLimitInformation,
                &limits as *const _ as *const _,
                size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            )
        } != 0;
        if !configured {
            unsafe { CloseHandle(job) };
            return None;
        }
        let process = unsafe { OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, 0, pid) };
        if process.is_null() {
            unsafe { CloseHandle(job) };
            return None;
        }
        let assigned = unsafe { AssignProcessToJobObject(job, process) } != 0;
        unsafe { CloseHandle(process) };
        if assigned {
            Some(Self(job))
        } else {
            unsafe { CloseHandle(job) };
            None
        }
    }
}

#[cfg(windows)]
impl Drop for WindowsJob {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { windows_sys::Win32::Foundation::CloseHandle(self.0) };
        }
    }
}

#[cfg(any(unix, windows))]
struct ReadArgs {
    inner: Arc<Inner>,
    tx: SyncSender<PtyEvent>,
    agent_id: String,
    exec_line: Option<String>,
    exec_delay: Duration,
    launch_command: Option<String>,
    provider_label: String,
    readiness: Arc<Mutex<ProviderLaunchReadiness>>,
    reader: Box<dyn std::io::Read + Send>,
}

/// Removes explicit ANSI background attributes from Codex output before the
/// bytes reach xterm.js — `CodexANSIBackgroundRewriter` parity. Codex paints
/// its composer as a full-width SGR background row; meaningful in an opaque
/// terminal, but over PaintADE's pixel surface it reads as a gray stripe.
/// Stripping only the background family keeps text and foreground colors
/// intact. Scoped narrowly to Codex; other providers may use background rows
/// as part of their own UI.
#[cfg(any(unix, windows))]
struct AnsiBackgroundRewriter {
    pending: Vec<u8>,
}

#[cfg(any(unix, windows))]
impl AnsiBackgroundRewriter {
    fn new() -> Self {
        Self {
            pending: Vec::new(),
        }
    }

    fn for_command(command: Option<&str>) -> Option<Self> {
        // Match the provider binary itself, not any substring of the launch
        // line — a path like `/opt/notcodex/bin/tool` must keep its own SGR
        // backgrounds. `codex.exe` resolves to the same stem on Windows.
        let is_codex = command
            .and_then(|command| command.split_whitespace().next())
            .map(|token| {
                PathBuf::from(token)
                    .file_stem()
                    .and_then(|stem| stem.to_str())
                    .map(|stem| stem.eq_ignore_ascii_case("codex"))
                    .unwrap_or(false)
            })
            .unwrap_or(false);
        is_codex.then(Self::new)
    }

    fn rewrite(&mut self, input: &[u8]) -> Vec<u8> {
        let mut output = Vec::with_capacity(input.len());
        for &byte in input {
            self.consume(byte, &mut output);
        }
        output
    }

    fn consume(&mut self, byte: u8, output: &mut Vec<u8>) {
        if self.pending.is_empty() {
            if byte == 0x1B {
                self.pending.push(byte);
            } else {
                output.push(byte);
            }
            return;
        }

        if self.pending.len() == 1 {
            if byte == 0x5B {
                // CSI introducer: ESC [
                self.pending.push(byte);
            } else {
                output.extend_from_slice(&self.pending);
                self.pending.clear();
                self.consume(byte, output);
            }
            return;
        }

        self.pending.push(byte);
        if !(0x40..=0x7E).contains(&byte) {
            // A malformed/unbounded control sequence must never become a
            // memory sink. Preserve it verbatim and resume normal output.
            if self.pending.len() > 256 {
                output.extend_from_slice(&self.pending);
                self.pending.clear();
            }
            return;
        }

        if byte == 0x6D {
            // SGR
            Self::rewrite_sgr(&self.pending, output);
        } else {
            output.extend_from_slice(&self.pending);
        }
        self.pending.clear();
    }

    fn rewrite_sgr(sequence: &[u8], output: &mut Vec<u8>) {
        if sequence.len() < 3 {
            output.extend_from_slice(sequence);
            return;
        }
        let body = String::from_utf8_lossy(&sequence[2..sequence.len() - 1]);
        if body.is_empty() {
            output.extend_from_slice(sequence);
            return;
        }

        let raw_parameters: Vec<&str> = body.split(';').collect();
        let mut parameters: Vec<&str> = Vec::with_capacity(raw_parameters.len());
        let mut index = 0;
        while index < raw_parameters.len() {
            let parameter = raw_parameters[index];
            if parameter.contains(':')
                && parameter
                    .split(':')
                    .next()
                    .and_then(|part| part.parse::<i64>().ok())
                    == Some(48)
            {
                // Colon form: 48:5:n or 48:2:r:g:b.
                index += 1;
                continue;
            }

            match parameter.parse::<i64>() {
                Ok(code @ (40..=49 | 100..=107)) => {
                    // 40–49 and 100–107 are the ANSI background/reset family.
                    if code == 48 {
                        match raw_parameters.get(index + 1) {
                            Some(&"5") => index += 3, // 48;5;n
                            Some(&"2") => index += 5, // 48;2;r;g;b
                            _ => index += 1,
                        }
                    } else {
                        index += 1;
                    }
                }
                _ => {
                    parameters.push(parameter);
                    index += 1;
                }
            }
        }

        if parameters.is_empty() {
            return;
        }
        output.extend_from_slice(b"\x1b[");
        output.extend_from_slice(parameters.join(";").as_bytes());
        output.push(b'm');
    }
}

#[cfg(any(unix, windows))]
fn read_loop(mut ctx: ReadArgs) {
    use std::io::Read;

    let mut buf = [0u8; 8192];
    let mut launch_output = String::new();
    let mut fault_tail = String::new();
    let mut bg_rewriter = AnsiBackgroundRewriter::for_command(ctx.launch_command.as_deref());
    let exec_started = AtomicBool::new(false);
    loop {
        let n = match ctx.reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(_) => break,
        };
        // The recorder and readiness machine below keep observing the raw
        // stream; only the render path (live emit + scrollback snapshot) is
        // rewritten, matching `dataReceived`'s renderSlice handling.
        match bg_rewriter.as_mut() {
            Some(rewriter) => emit_data(&ctx.tx, &rewriter.rewrite(&buf[..n])),
            None => emit_data(&ctx.tx, &buf[..n]),
        }
        if ctx.inner.shutdown.load(Ordering::SeqCst) {
            continue;
        }
        let text = String::from_utf8_lossy(&buf[..n]);
        // Kitty keyboard mode comes from the provider's own output: a TUI
        // that pushes enhancement flags expects `CSI 13 u` for Enter and
        // ignores a bare CR in its composer.
        let kitty = crate::readiness::kitty_keyboard_update(
            ctx.inner.kitty_keyboard.load(Ordering::SeqCst),
            &buf[..n],
        );
        ctx.inner.kitty_keyboard.store(kitty, Ordering::SeqCst);
        ctx.inner
            .recorder
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .append(&text);
        // `observeProviderOutput` guards on `providerHasLaunched`: prompt
        // evidence from the pre-`exec` shell must not arm the input permit,
        // or a peer body would land in bare zsh instead of the provider TUI.
        // Post-launch output feeds the settle-gated evidence buffer; the
        // pending janitor arms the permit once output has been quiet for
        // `promptQuietPeriod`. Fresh non-prompt output still invalidates a
        // live permit immediately.
        if ctx.inner.ready.load(Ordering::SeqCst) {
            ctx.inner
                .prompt_evidence
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .feed(&text);
            if !has_interactive_prompt(&text) {
                ctx.inner
                    .input_permit
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .observe_output();
            }
        }
        if let Some(command) = ctx.launch_command.as_deref() {
            if !ctx.inner.failed.load(Ordering::SeqCst) && !ctx.inner.ready.load(Ordering::SeqCst) {
                launch_output.push_str(&text.to_lowercase());
                crate::readiness::truncate_tail(&mut launch_output, 600);
                if is_missing_provider_command_output(&launch_output, command) {
                    fail_session(
                        &ctx.inner,
                        &ctx.tx,
                        FailureKind::CliMissing,
                        format!("{} CLI is missing", ctx.provider_label),
                        &ctx.agent_id,
                    );
                }
            }
        }
        // Devin keeps its TUI alive after its internal agent dies; without
        // this the card stays READY while every delivery vanishes.
        if ctx.provider_label.eq_ignore_ascii_case("devin")
            && ctx.inner.ready.load(Ordering::SeqCst)
            && !ctx.inner.failed.load(Ordering::SeqCst)
        {
            fault_tail.push_str(&text);
            crate::readiness::truncate_tail(&mut fault_tail, 1200);
            if let Some(reason) = crate::readiness::provider_agent_lost_reason(&fault_tail) {
                fail_session(
                    &ctx.inner,
                    &ctx.tx,
                    FailureKind::ProcessExited,
                    format!("Devin lost its agent process: {reason}. Close and reopen the card."),
                    &ctx.agent_id,
                );
            }
        }
        // A failed session is terminal — output that still arrives (the
        // shell behind a dead provider paints a prompt) must not re-arm
        // readiness, send the exec line, or flush queued task bodies into a
        // card already reporting AGENT · ERROR.
        let event = if ctx.inner.failed.load(Ordering::SeqCst) {
            LaunchEvent::None
        } else {
            ctx.readiness
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .received_output(&text)
        };
        match event {
            LaunchEvent::None => {}
            LaunchEvent::Ready => {
                if !ctx.inner.failed.load(Ordering::SeqCst)
                    && !ctx.inner.ready.swap(true, Ordering::SeqCst)
                {
                    // The launch prompt is itself a usable prompt: arm the
                    // permit and flush the queue before the Ready status is
                    // emitted so a delivery that follows the event observes
                    // the armed state — `case .ready` parity.
                    let _ = ctx
                        .inner
                        .input_permit
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .observe_prompt();
                    let _ = flush_next_pending(&ctx.inner);
                    emit(
                        &ctx.tx,
                        PtyEvent::Status(StatusSnapshot::ready(ctx.agent_id.clone())),
                    );
                }
            }
            LaunchEvent::SendProviderCommand => {
                if let Some(line) = ctx.exec_line.clone() {
                    if !exec_started.swap(true, Ordering::SeqCst) {
                        let inner = ctx.inner.clone();
                        let readiness = ctx.readiness.clone();
                        let delay = ctx.exec_delay;
                        thread::spawn(move || {
                            thread::sleep(delay);
                            readiness
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .provider_command_did_send();
                            if inner.shutdown.load(Ordering::SeqCst)
                                || inner.failed.load(Ordering::SeqCst)
                            {
                                return;
                            }
                            let payload = format!("{line}\n");
                            let _ = enqueue_write(&inner, WriteJob::Bytes(payload.into_bytes()));
                        });
                    }
                }
            }
        }
    }

    let exit_code = wait_child(&ctx.inner);
    if !ctx.inner.user_closed.load(Ordering::SeqCst) && !ctx.inner.failed.load(Ordering::SeqCst) {
        let reason = match exit_code {
            Some(0) => format!(
                "The {} provider exited before it could accept more work.",
                ctx.provider_label
            ),
            Some(code) => format!(
                "The {} provider exited unexpectedly (code {code}).",
                ctx.provider_label
            ),
            None => format!("The {} provider exited unexpectedly.", ctx.provider_label),
        };
        fail_session(
            &ctx.inner,
            &ctx.tx,
            FailureKind::ProcessExited,
            reason,
            &ctx.agent_id,
        );
    }
    emit(&ctx.tx, PtyEvent::Exit { code: exit_code });
}

#[cfg(any(unix, windows))]
fn wait_child(inner: &Inner) -> Option<i32> {
    let mut child = inner
        .child
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .take()?;
    let result = match child.wait() {
        Ok(status) => Some(exit_code_i32(status)),
        Err(_) => None,
    };
    *inner.child.lock().unwrap_or_else(|e| e.into_inner()) = Some(child);
    result
}

#[cfg(any(unix, windows))]
fn exit_code_i32(status: portable_pty::ExitStatus) -> i32 {
    #[allow(clippy::cast_possible_wrap)]
    {
        status.exit_code() as i32
    }
}

fn emit(tx: &SyncSender<PtyEvent>, event: PtyEvent) {
    let _ = tx.send(event);
}

fn emit_data(tx: &SyncSender<PtyEvent>, bytes: &[u8]) {
    for chunk in bytes.chunks(32 * 1024) {
        // Blocking send: when the UI channel is full the reader thread parks,
        // so terminal output is never silently dropped. The PTY buffer and
        // the child process carry the backpressure; a disconnected receiver
        // ends the stream.
        if tx.send(PtyEvent::Data(chunk.to_vec())).is_err() {
            return;
        }
    }
}

fn fail_session(
    inner: &Inner,
    tx: &SyncSender<PtyEvent>,
    kind: FailureKind,
    detail: String,
    agent_id: &str,
) {
    if inner.failed.swap(true, Ordering::SeqCst) {
        return;
    }
    emit(
        tx,
        PtyEvent::Status(StatusSnapshot::failed(agent_id, kind, detail)),
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shell_selection_never_adds_login_flag() {
        let override_shell = PathBuf::from("/tmp/fake-shell");
        assert_eq!(bootstrap_shell(Some(&override_shell)), override_shell);
        let selected = bootstrap_shell(None);
        assert!(
            !selected.as_os_str().to_string_lossy().contains(" -l"),
            "bootstrap shell must not pass -l: {}",
            selected.display()
        );
    }

    #[cfg(any(unix, windows))]
    #[test]
    fn submit_sequence_follows_keyboard_mode_and_alternates_on_retry() {
        // Kitty-strict composers (Devin) ignore a bare CR; plain TUIs need
        // CR. The retry deliberately uses the other encoding so a detection
        // miss still lands the Return.
        assert_eq!(submit_sequence(false, 0), b"\r");
        assert_eq!(submit_sequence(false, 1), b"\x1b[13u");
        assert_eq!(submit_sequence(true, 0), b"\x1b[13u");
        assert_eq!(submit_sequence(true, 1), b"\r\n");
        assert_eq!(submit_sequence(true, 9), b"\r\n");
    }

    #[cfg(not(any(unix, windows)))]
    #[test]
    fn unsupported_platform_returns_unsupported() {
        let err = spawn(SpawnRequest {
            agent_id: "a".into(),
            ..SpawnRequest::default()
        })
        .unwrap_err();
        assert_eq!(err, PtyError::Unsupported);
        assert_eq!(err.to_string(), "unsupported");
        assert!(!unix_pty_supported());
    }

    #[cfg(any(unix, windows))]
    mod ansi_background_rewriter {
        use super::*;

        #[test]
        fn strips_every_background_form_and_keeps_foreground() {
            let mut rewriter = AnsiBackgroundRewriter::new();
            let out = rewriter.rewrite(
                b"\x1b[48;5;236mA\x1b[48;2;30;27;24mB\x1b[41mC\x1b[103mD\x1b[49mE\x1b[48:5:236mF",
            );
            assert_eq!(out, b"ABCDEF");
            let out = rewriter.rewrite(b"\x1b[1;38;5;208;48;5;236mg\x1b[0m");
            assert_eq!(out, b"\x1b[1;38;5;208mg\x1b[0m");
        }

        #[test]
        fn survives_sequences_split_across_reads() {
            let mut rewriter = AnsiBackgroundRewriter::new();
            let mut out = rewriter.rewrite(b"\x1b[48;");
            out.extend(rewriter.rewrite(b"5;236mX"));
            assert_eq!(out, b"X");
        }

        #[test]
        fn leaves_non_sgr_and_plain_bytes_untouched() {
            let mut rewriter = AnsiBackgroundRewriter::new();
            let out = rewriter.rewrite(b"hi\x1b[2J\x1b[1;32mok\x1b]8;;http://x\x07");
            assert_eq!(out, b"hi\x1b[2J\x1b[1;32mok\x1b]8;;http://x\x07");
        }

        #[test]
        fn is_scoped_to_codex_commands_only() {
            assert!(AnsiBackgroundRewriter::for_command(Some("codex")).is_some());
            assert!(
                AnsiBackgroundRewriter::for_command(Some("codex --sandbox read-only")).is_some()
            );
            assert!(AnsiBackgroundRewriter::for_command(Some("claude")).is_none());
            assert!(AnsiBackgroundRewriter::for_command(None).is_none());
        }
    }
}
