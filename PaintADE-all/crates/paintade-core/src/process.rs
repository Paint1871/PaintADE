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

/// Drains `stream` to EOF on its own thread, keeping the first
/// [`STREAM_CAP`] bytes. Polling `try_wait` without reading the pipes is a
/// deadlock once the child fills the ~64 KiB OS buffer: the writer blocks
/// mid-write, never exits, and the timeout then kills a process that only
/// looked wedged.
fn drain(stream: Option<impl Read + Send + 'static>) -> std::thread::JoinHandle<Vec<u8>> {
    std::thread::spawn(move || {
        let mut buffer = Vec::new();
        let Some(mut stream) = stream else {
            return buffer;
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
        buffer
    })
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
    // Reap the readers either way — after exit or kill+wait the pipes hit
    // EOF and the threads hand back whatever they captured.
    let stdout = stdout.join().unwrap_or_default();
    let stderr = stderr.join().unwrap_or_default();
    let status = status?;
    Some(Output {
        status,
        stdout,
        stderr,
    })
}
