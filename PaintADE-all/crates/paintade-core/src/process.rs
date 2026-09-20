//! Bounded `Command::output` for host-side probes and git plumbing: a wedged
//! child (DBus stall, hung AppleEvent bootstrap, a `git` helper blocking on a
//! credential prompt) must not park a `spawn_blocking` thread forever. The
//! child is killed and reaped on timeout instead of being left to run.

use std::process::{Command, Output};
use std::time::{Duration, Instant};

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
    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(_)) => return child.wait_with_output().ok(),
            Ok(None) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(20));
            }
            Ok(None) | Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
}
