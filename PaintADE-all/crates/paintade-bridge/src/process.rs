//! Portable process identity for session.json and CLI liveness.

#[cfg(unix)]
use std::process::Command;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessIdentity {
    pub pid: u32,
    pub start: String,
}

pub trait ProcessLiveness: Send + Sync {
    fn start_of(&self, pid: u32) -> Option<String>;
    fn current(&self) -> Option<ProcessIdentity> {
        let pid = std::process::id();
        self.start_of(pid)
            .map(|start| ProcessIdentity { pid, start })
    }
}

#[derive(Debug, Default, Clone)]
pub struct SystemLiveness;

impl ProcessLiveness for SystemLiveness {
    fn start_of(&self, pid: u32) -> Option<String> {
        platform_start(pid)
    }
}

/// Fixed pid/start pair for tests. A mismatch against a live process is stale.
#[derive(Debug, Clone)]
pub struct FakeLiveness {
    pub pid: u32,
    pub start: String,
}

impl ProcessLiveness for FakeLiveness {
    fn start_of(&self, pid: u32) -> Option<String> {
        if pid == self.pid {
            Some(self.start.clone())
        } else {
            None
        }
    }

    fn current(&self) -> Option<ProcessIdentity> {
        Some(ProcessIdentity {
            pid: self.pid,
            start: self.start.clone(),
        })
    }
}

pub fn is_live(pid: u32, expected_start: &str, liveness: &dyn ProcessLiveness) -> bool {
    if pid == 0 || expected_start.is_empty() {
        return false;
    }
    liveness
        .start_of(pid)
        .is_some_and(|actual| actual == expected_start)
}

#[cfg(unix)]
fn platform_start(pid: u32) -> Option<String> {
    if let Some(start) = ps_lstart(pid) {
        return Some(start);
    }
    #[cfg(target_os = "linux")]
    {
        proc_starttime(pid)
    }
    #[cfg(not(target_os = "linux"))]
    {
        None
    }
}

#[cfg(unix)]
fn ps_lstart(pid: u32) -> Option<String> {
    let candidates = if cfg!(target_os = "macos") {
        vec!["/bin/ps"]
    } else {
        vec!["/bin/ps", "/usr/bin/ps", "ps"]
    };
    for program in candidates {
        let output = Command::new(program)
            .args(["-p", &pid.to_string(), "-o", "lstart="])
            .env_clear()
            .env("LC_ALL", "C")
            .output()
            .ok()?;
        if !output.status.success() {
            continue;
        }
        let start = String::from_utf8_lossy(&output.stdout).trim().to_string();
        if !start.is_empty() {
            return Some(start);
        }
    }
    None
}

#[cfg(target_os = "linux")]
fn proc_starttime(pid: u32) -> Option<String> {
    let text = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let close = text.rfind(')')?;
    let field = text[close + 1..].split_whitespace().nth(19)?;
    if field.is_empty() {
        None
    } else {
        Some(format!("proc-starttime:{field}"))
    }
}

#[cfg(windows)]
fn platform_start(pid: u32) -> Option<String> {
    windows_filetime(pid)
}

#[cfg(windows)]
fn windows_filetime(pid: u32) -> Option<String> {
    use windows_sys::Win32::Foundation::{CloseHandle, FILETIME};
    use windows_sys::Win32::System::Threading::{
        GetProcessTimes, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
    };

    unsafe {
        let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if handle.is_null() {
            return None;
        }
        let mut creation = FILETIME {
            dwLowDateTime: 0,
            dwHighDateTime: 0,
        };
        let mut exit = creation;
        let mut kernel = creation;
        let mut user = creation;
        let ok = GetProcessTimes(handle, &mut creation, &mut exit, &mut kernel, &mut user);
        CloseHandle(handle);
        if ok == 0 {
            return None;
        }
        let ticks = (u64::from(creation.dwHighDateTime) << 32) | u64::from(creation.dwLowDateTime);
        Some(ticks.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fake_pid_start_mismatch_is_stale() {
        let fake = FakeLiveness {
            pid: 4242,
            start: "not-a-real-start".into(),
        };
        assert!(!is_live(1, "not-a-real-start", &fake));
        assert!(!is_live(4242, "other", &fake));
        assert!(is_live(4242, "not-a-real-start", &fake));
        let system = SystemLiveness;
        let live_pid = std::process::id();
        assert!(!is_live(live_pid, "wrong-start", &system));
        assert!(!is_live(0, "x", &system));
    }

    #[test]
    fn system_identity_round_trips_current_process() {
        let system = SystemLiveness;
        let current = system.current().expect("current process identity");
        assert_eq!(current.pid, std::process::id());
        assert!(!current.start.is_empty());
        assert!(is_live(current.pid, &current.start, &system));
    }
}
