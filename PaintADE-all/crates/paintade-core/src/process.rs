//! Bounded `Command::output` for host-side probes and git plumbing: a wedged
//! child (DBus stall, hung AppleEvent bootstrap, a `git` helper blocking on a
//! credential prompt) must not park a `spawn_blocking` thread forever. The
//! child is killed and reaped on timeout instead of being left to run.

use std::io::Read;
use std::process::{Command, Output};
use std::time::{Duration, Instant};

/// Per-stream capture cap for [`bounded_command_output`]. A child can
/// legitimately emit megabytes (`git diff` on a large change), but the
/// captured text still crosses IPC as one buffer — the pipe keeps draining
/// past the cap so the writer never stalls; only the returned bytes stop
/// growing.
const STREAM_CAP: usize = 8 * 1024 * 1024;

/// How long the readers may keep draining after the child exits. A
/// descendant that inherited a pipe end would otherwise park the join —
/// the process is gone but its output pipe stays open — and the bounded
/// contract would silently turn back into an unbounded wait.
const DRAIN_GRACE: Duration = Duration::from_secs(2);

/// Drains `stream` to EOF on its own thread, keeping the first
/// [`STREAM_CAP`] bytes. Polling `try_wait` without reading the pipes is a
/// deadlock once the child fills the ~64 KiB OS buffer: the writer blocks
/// mid-write, never exits, and the timeout then kills a process that only
/// looked wedged. The buffer arrives through a channel so the caller can
/// bound the post-exit wait — a bare `join` can never time out.
fn drain(stream: Option<impl Read + Send + 'static>) -> std::sync::mpsc::Receiver<Vec<u8>> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut buffer = Vec::new();
        let Some(mut stream) = stream else {
            let _ = tx.send(buffer);
            return;
        };
        let mut chunk = [0u8; 8192];
        loop {
            match stream.read(&mut chunk) {
                Ok(0) => break,
                Ok(n) => {
                    if buffer.len() < STREAM_CAP {
                        buffer.extend_from_slice(&chunk[..n.min(STREAM_CAP - buffer.len())]);
                    }
                }
                // A signal can interrupt a blocking read mid-drain —
                // bailing here would stall the writer on a full pipe,
                // which is the deadlock this thread exists to prevent.
                Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        let _ = tx.send(buffer);
    });
    rx
}

/// Runs `command` to completion with both streams captured, or `None` when it
/// fails to spawn, exceeds `timeout`, or its output cannot be collected.
/// On Windows the child gets `CREATE_NO_WINDOW` so recurring probes never
/// flash a console window that steals keyboard focus.
#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
pub fn bounded_command_output(command: &mut Command, timeout: Duration) -> Option<Output> {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        command.creation_flags(CREATE_NO_WINDOW);
    }
    let mut child = command
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .ok()?;
    let stdout = drain(child.stdout.take());
    let stderr = drain(child.stderr.take());
    let deadline = Instant::now() + timeout;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(20));
            }
            Ok(None) | Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };
    // Timeout or poll failure: the output is discarded anyway and the child
    // was already killed and reaped, so the readers are simply left detached
    // — collecting them here could outlast the very timeout that fired when
    // a descendant still holds a pipe end.
    let status = status?;
    // After a clean exit the pipes usually hit EOF immediately; the grace
    // window bounds the wait for the pathological descendant-held-pipe case
    // instead of blocking until it closes.
    let grace = Instant::now() + DRAIN_GRACE;
    let stdout = stdout
        .recv_timeout(grace.saturating_duration_since(Instant::now()))
        .unwrap_or_default();
    let stderr = stderr
        .recv_timeout(grace.saturating_duration_since(Instant::now()))
        .unwrap_or_default();
    Some(Output {
        status,
        stdout,
        stderr,
    })
}
