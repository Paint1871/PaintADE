//! Process identity and identity-pinned tree kill.

use std::collections::{HashMap, HashSet};
use std::process::Command;
use std::time::Duration;
#[cfg(unix)]
use std::time::Instant;

/// Captured pid + start string used to refuse recycled PIDs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessIdentity {
    pub pid: u32,
    pub start: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessRecord {
    pub pid: u32,
    pub parent_pid: u32,
    pub started_at: String,
}

/// Child-first descendants of `root`, excluding `root` itself.
pub fn descendant_pids(root: u32, processes: &[(u32, u32)]) -> Vec<u32> {
    if root == 0 {
        return Vec::new();
    }
    let mut children: HashMap<u32, Vec<u32>> = HashMap::new();
    for (pid, parent) in processes {
        if *pid > 0 && *pid != root {
            children.entry(*parent).or_default().push(*pid);
        }
    }
    let mut result = Vec::new();
    let mut pending = vec![root];
    let mut seen = HashSet::from([root]);
    while let Some(parent) = pending.pop() {
        if let Some(kids) = children.get(&parent) {
            for child in kids {
                if seen.insert(*child) {
                    result.push(*child);
                    pending.push(*child);
                }
            }
        }
    }
    result
}

/// Parse `ps -axo pid=,ppid=,lstart=` (LC_ALL=C). Preserves internal spaces
/// in `lstart` so identity compares equal to `ps -p PID -o lstart=`.
pub fn parse_process_identities(output: &str) -> Vec<ProcessRecord> {
    output
        .split('\n')
        .filter_map(parse_ps_identity_line)
        .collect()
}

pub fn parse_ps_identity_line(line: &str) -> Option<ProcessRecord> {
    let (pid_s, rest) = next_token(line)?;
    let (ppid_s, rest) = next_token(rest)?;
    let started_at = rest.trim();
    if started_at.is_empty() {
        return None;
    }
    let pid: u32 = pid_s.parse().ok()?;
    let parent_pid: u32 = ppid_s.parse().ok()?;
    if pid == 0 {
        return None;
    }
    Some(ProcessRecord {
        pid,
        parent_pid,
        started_at: started_at.to_string(),
    })
}

fn next_token(s: &str) -> Option<(&str, &str)> {
    let s = s.trim_start();
    if s.is_empty() {
        return None;
    }
    let end = s.find(char::is_whitespace).unwrap_or(s.len());
    Some((&s[..end], &s[end..]))
}

/// Parse `/proc/<pid>/stat` into (pid, ppid, `proc-starttime:<ticks>`).
pub fn parse_proc_stat(stat: &str) -> Option<(u32, u32, String)> {
    let pid: u32 = stat.split_whitespace().next()?.parse().ok()?;
    let rparen = stat.rfind(')')?;
    let rest: Vec<&str> = stat[rparen + 1..].split_whitespace().collect();
    let ppid: u32 = rest.get(1)?.parse().ok()?;
    let starttime = *rest.get(19)?;
    Some((pid, ppid, format!("proc-starttime:{starttime}")))
}

/// Canonical start string for `pid`. macOS uses `ps` `lstart`; Linux prefers
/// the same and falls back to `/proc/<pid>/stat` field 22.
pub fn start_time(pid: u32) -> Option<String> {
    if pid == 0 {
        return None;
    }
    if let Some(output) = run_ps(&["-p", &pid.to_string(), "-o", "lstart="]) {
        let start = output.trim();
        if !start.is_empty() {
            return Some(start.to_string());
        }
    }
    #[cfg(target_os = "linux")]
    {
        if let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) {
            if let Some((_, _, start)) = parse_proc_stat(&stat) {
                return Some(start);
            }
        }
    }
    #[cfg(windows)]
    {
        windows_filetime(pid)
    }
    #[cfg(not(windows))]
    {
        let _ = pid;
        None
    }
}

#[cfg(windows)]
fn windows_filetime(pid: u32) -> Option<String> {
    use windows_sys::Win32::Foundation::{CloseHandle, FILETIME, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::System::Threading::{
        GetProcessTimes, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
    };

    unsafe {
        let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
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
        // Canonical form is the bare unsigned decimal — the same string
        // paintade-bridge writes to session.json and recomputes in
        // `is_live`. A prefix here would split the identity contract.
        Some(ticks.to_string())
    }
}

/// Retry `start_time` for a bounded window after forkpty.
pub fn capture_start_time(pid: u32) -> Option<String> {
    for _ in 0..30 {
        if let Some(start) = start_time(pid) {
            return Some(start);
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    None
}

pub fn is_current(pid: u32, expected_start: Option<&str>) -> bool {
    let Some(expected) = expected_start.filter(|value| !value.is_empty()) else {
        return false;
    };
    start_time(pid).as_deref() == Some(expected)
}

pub fn is_direct_child(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    let host = std::process::id();
    if let Some(output) = run_ps(&["-p", &pid.to_string(), "-o", "ppid="]) {
        if let Some(parent) = output.split_whitespace().next() {
            if parent.parse::<u32>().ok() == Some(host) {
                return true;
            }
        }
    }
    #[cfg(target_os = "linux")]
    {
        if let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) {
            if let Some((_, ppid, _)) = parse_proc_stat(&stat) {
                return ppid == host;
            }
        }
    }
    false
}

fn run_ps(args: &[&str]) -> Option<String> {
    for bin in ["/bin/ps", "/usr/bin/ps"] {
        let Ok(output) = Command::new(bin).args(args).env("LC_ALL", "C").output() else {
            continue;
        };
        if output.status.success() {
            return Some(String::from_utf8_lossy(&output.stdout).into_owned());
        }
    }
    None
}

#[cfg(unix)]
fn process_identity_table() -> Option<Vec<ProcessRecord>> {
    if let Some(output) = run_ps(&["-axo", "pid=,ppid=,lstart="]) {
        let parsed = parse_process_identities(&output);
        if !parsed.is_empty() {
            return Some(parsed);
        }
    }
    #[cfg(target_os = "linux")]
    {
        return Some(linux_proc_table());
    }
    #[cfg(not(target_os = "linux"))]
    {
        None
    }
}

#[cfg(target_os = "linux")]
fn linux_proc_table() -> Vec<ProcessRecord> {
    let mut records = Vec::new();
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return records;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(pid_s) = name.to_str() else {
            continue;
        };
        if !pid_s.chars().all(|ch| ch.is_ascii_digit()) {
            continue;
        }
        let Ok(stat) = std::fs::read_to_string(entry.path().join("stat")) else {
            continue;
        };
        if let Some((pid, parent_pid, started_at)) = parse_proc_stat(&stat) {
            records.push(ProcessRecord {
                pid,
                parent_pid,
                started_at,
            });
        }
    }
    records
}

/// Identity-pinned SIGTERM → 0.35s → SIGKILL. If identity is missing, kill
/// only when `pid` is a direct child of this process; otherwise refuse.
pub fn terminate_tree(root: u32, expected_root_start: Option<&str>, require_direct_child: bool) {
    if root == 0 {
        return;
    }
    if require_direct_child && !is_direct_child(root) {
        return;
    }
    #[cfg(unix)]
    {
        terminate_tree_unix(root, expected_root_start);
    }
    #[cfg(not(unix))]
    {
        let _ = expected_root_start;
    }
}

#[cfg(unix)]
fn terminate_tree_unix(root: u32, expected_root_start: Option<&str>) {
    let Some(snapshot) = process_identity_table() else {
        signal_if_current(root, expected_root_start, libc::SIGTERM);
        return;
    };
    if let Some(expected) = expected_root_start.filter(|value| !value.is_empty()) {
        match snapshot.iter().find(|record| record.pid == root) {
            Some(record) if record.started_at == expected => {}
            _ => return,
        }
    }
    let by_pid: HashMap<u32, ProcessRecord> = snapshot
        .iter()
        .cloned()
        .map(|record| (record.pid, record))
        .collect();
    let pairs: Vec<(u32, u32)> = snapshot
        .iter()
        .map(|record| (record.pid, record.parent_pid))
        .collect();
    let descendants: Vec<ProcessRecord> = descendant_pids(root, &pairs)
        .into_iter()
        .rev()
        .filter_map(|pid| by_pid.get(&pid).cloned())
        .collect();
    for identity in &descendants {
        if is_current(identity.pid, Some(&identity.started_at)) {
            signal(identity.pid, libc::SIGTERM);
        }
    }
    let deadline = Instant::now() + Duration::from_millis(350);
    let mut survivors: Vec<ProcessRecord> = descendants
        .iter()
        .filter(|identity| is_current(identity.pid, Some(&identity.started_at)))
        .cloned()
        .collect();
    while !survivors.is_empty() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
        survivors = survivors
            .iter()
            .filter(|identity| is_current(identity.pid, Some(&identity.started_at)))
            .cloned()
            .collect();
    }
    for identity in &survivors {
        if is_current(identity.pid, Some(&identity.started_at)) {
            signal(identity.pid, libc::SIGKILL);
        }
    }
    signal_if_current(root, expected_root_start, libc::SIGTERM);
    std::thread::sleep(Duration::from_millis(20));
    if is_current(root, expected_root_start)
        || (expected_root_start.is_none() && is_direct_child(root))
    {
        if expected_root_start.is_some() {
            if is_current(root, expected_root_start) {
                signal(root, libc::SIGKILL);
            }
        } else if is_direct_child(root) {
            signal(root, libc::SIGKILL);
        }
    }
}

#[cfg(unix)]
fn signal(pid: u32, sig: i32) {
    if pid == 0 || pid == 1 || pid == std::process::id() {
        return;
    }
    unsafe {
        libc::kill(pid as i32, sig);
    }
}

#[cfg(unix)]
fn signal_if_current(pid: u32, expected_start: Option<&str>, sig: i32) {
    if let Some(expected) = expected_start.filter(|value| !value.is_empty()) {
        if is_current(pid, Some(expected)) {
            signal(pid, sig);
        }
        return;
    }
    if is_direct_child(pid) {
        signal(pid, sig);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn descendant_walk_is_child_first_when_reversed() {
        let processes = [(2, 1), (3, 1), (4, 2)];
        let mut kids = descendant_pids(1, &processes);
        kids.sort_unstable();
        assert_eq!(kids, vec![2, 3, 4]);
        let reversed: Vec<u32> = descendant_pids(1, &processes).into_iter().rev().collect();
        assert!(reversed.contains(&4));
        assert_eq!(reversed.len(), 3);
    }

    #[test]
    fn ps_identity_keeps_double_spaces_in_lstart() {
        let line = "  123  456 Wed Sep  3 09:00:00 2026";
        let parsed = parse_ps_identity_line(line).unwrap();
        assert_eq!(parsed.pid, 123);
        assert_eq!(parsed.parent_pid, 456);
        assert_eq!(parsed.started_at, "Wed Sep  3 09:00:00 2026");
    }

    #[test]
    fn proc_stat_uses_field_22() {
        let stat = "10 (cat) S 1 10 10 0 0 0 0 0 0 0 0 0 0 0 20 0 1 0 12345 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0";
        let (pid, ppid, start) = parse_proc_stat(stat).unwrap();
        assert_eq!(pid, 10);
        assert_eq!(ppid, 1);
        assert_eq!(start, "proc-starttime:12345");
    }

    #[test]
    fn refuse_unpinned_non_child() {
        assert!(!is_direct_child(1));
        terminate_tree(1, None, true);
    }
}
