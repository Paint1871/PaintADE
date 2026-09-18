//! Content-free append-only audit trail — `AuditRecorder` parity with the
//! macOS `AuditLog.swift`. One compact JSON object per line: who did what to
//! whom, when, with which outcome — never task text, page content, or
//! results. The durable file rotates by size or age and keeps a bounded
//! number of owner-only archives.

use std::collections::VecDeque;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;

use paintade_core::{unix_now, AuditRetentionPolicy};
use serde_json::{Map, Number, Value};

use crate::fsutil::{
    append_restricted, ensure_restricted_directory, is_symlink, restrict_existing_file,
};

/// In-memory ring the activity surface can render without touching the file.
pub const AUDIT_RING_CAPACITY: usize = 120;

const ACTION_MAX: usize = 80;
const SOURCE_MAX: usize = 120;
const TARGET_MAX: usize = 160;
const OUTCOME_MAX: usize = 80;
const DETAIL_MAX: usize = 240;

/// One compact audit entry. All fields are bounded and control-stripped so a
/// caller can never inject content or volume into the trail.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuditEvent {
    /// Dotted verb, e.g. "bridge.peer_send", "agent.spawned",
    /// "security.permissions", "bridge.identity-mismatch".
    pub action: String,
    /// The RESOLVED principal's agent name, or "user" / "extern" / "app".
    pub source: String,
    /// Target agent/task id or name; "" when none.
    pub target: String,
    /// "ok", "error:<code>", or the resulting state.
    pub outcome: String,
    /// Non-sensitive context only (provider id, command verb, retry count).
    pub detail: String,
}

impl AuditEvent {
    pub fn new(
        action: impl AsRef<str>,
        source: impl AsRef<str>,
        target: impl AsRef<str>,
        outcome: impl AsRef<str>,
        detail: impl AsRef<str>,
    ) -> Self {
        Self {
            action: bounded(action.as_ref(), ACTION_MAX),
            source: bounded(source.as_ref(), SOURCE_MAX),
            target: bounded(target.as_ref(), TARGET_MAX),
            outcome: bounded(outcome.as_ref(), OUTCOME_MAX),
            detail: bounded(detail.as_ref(), DETAIL_MAX),
        }
    }
}

fn bounded(value: &str, max: usize) -> String {
    let stripped: String = value.chars().filter(|ch| !ch.is_control()).collect();
    stripped.trim().chars().take(max).collect()
}

/// One line of compact sorted-key JSON — grep-friendly, no newlines inside.
/// `AuditLog.line(for:)` parity (`t`, `action`, `source`, `outcome`, plus
/// optional `target`/`detail`).
pub fn audit_line(event: &AuditEvent, timestamp_secs: i64) -> String {
    let mut object = Map::new();
    object.insert("action".into(), Value::String(event.action.clone()));
    if !event.detail.is_empty() {
        object.insert("detail".into(), Value::String(event.detail.clone()));
    }
    object.insert("outcome".into(), Value::String(event.outcome.clone()));
    object.insert("source".into(), Value::String(event.source.clone()));
    object.insert("t".into(), Value::Number(Number::from(timestamp_secs)));
    if !event.target.is_empty() {
        object.insert("target".into(), Value::String(event.target.clone()));
    }
    serde_json::to_string(&Value::Object(object)).unwrap_or_else(|_| "{}".to_string())
}

/// Append-only file log (line-delimited JSON) plus a bounded in-memory ring.
/// `record` is `&self` because bridge dispatch runs behind a `Fn` handler.
pub struct AuditRecorder {
    inner: Mutex<Inner>,
}

struct Inner {
    file: PathBuf,
    policy: AuditRetentionPolicy,
    recent: VecDeque<AuditEvent>,
}

impl AuditRecorder {
    /// Opens the recorder rooted at `file` (usually `$root/audit.jsonl`),
    /// asserting owner-only permissions on the directory and any existing
    /// log before the first byte is appended.
    pub fn new(file: PathBuf) -> Self {
        Self::with_policy(file, AuditRetentionPolicy::documented())
    }

    pub fn with_policy(file: PathBuf, policy: AuditRetentionPolicy) -> Self {
        let recorder = Self {
            inner: Mutex::new(Inner {
                file,
                policy,
                recent: VecDeque::new(),
            }),
        };
        recorder.ensure_storage_permissions();
        recorder
    }

    pub fn record(&self, event: AuditEvent) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.recent.push_front(event.clone());
        while inner.recent.len() > AUDIT_RING_CAPACITY {
            inner.recent.pop_back();
        }
        inner.rotate_if_needed();
        let mut line = audit_line(&event, unix_now() as i64);
        line.push('\n');
        let _ = append_restricted(line.as_bytes(), &inner.file);
    }

    /// Newest-first ring for diagnostics and tests.
    pub fn recent(&self) -> Vec<AuditEvent> {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .recent
            .iter()
            .cloned()
            .collect()
    }

    pub fn file_path(&self) -> PathBuf {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .file
            .clone()
    }

    fn ensure_storage_permissions(&self) {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(directory) = inner.file.parent() {
            if !is_symlink(directory) {
                let _ = ensure_restricted_directory(directory);
            }
        }
        if !is_symlink(&inner.file) && inner.file.is_file() {
            let _ = restrict_existing_file(&inner.file);
        }
    }
}

impl Inner {
    /// Rotate when the live file crosses the size cap or its mtime is older
    /// than the policy window. The archive name carries epoch seconds plus a
    /// UUID so two rotations inside the same second stay distinct.
    fn rotate_if_needed(&mut self) {
        if is_symlink(&self.file) {
            return;
        }
        let Ok(meta) = fs::metadata(&self.file) else {
            return;
        };
        if !meta.is_file() {
            return;
        }
        let expired = meta
            .modified()
            .ok()
            .and_then(|modified| SystemTime::now().duration_since(modified).ok())
            .is_some_and(|age| age.as_secs_f64() >= self.policy.max_age_secs as f64);
        if meta.len() < self.policy.max_bytes && !expired {
            return;
        }
        let Some(directory) = self.file.parent().map(Path::to_path_buf) else {
            return;
        };
        let stem = self
            .file
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("audit")
            .to_string();
        let archive = directory.join(format!(
            "{stem}.{}.{}.jsonl",
            unix_now() as u64,
            uuid::Uuid::new_v4().simple()
        ));
        if fs::rename(&self.file, &archive).is_err() {
            return;
        }
        let _ = restrict_existing_file(&archive);
        self.prune_archives(&archive);
    }

    /// Keeps `max_archives` total archives: the just-rotated file plus the
    /// newest `max_archives - 1` older ones; the rest are deleted.
    fn prune_archives(&self, current: &Path) {
        let Some(directory) = self.file.parent() else {
            return;
        };
        let stem = format!(
            "{}.",
            self.file
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("audit")
        );
        let Ok(entries) = fs::read_dir(directory) else {
            return;
        };
        let mut archives: Vec<PathBuf> = entries
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| {
                path != self.file.as_path()
                    && path != current
                    && path.extension().is_some_and(|ext| ext == "jsonl")
                    && path
                        .file_stem()
                        .and_then(|s| s.to_str())
                        .is_some_and(|name| name.starts_with(&stem))
            })
            .collect();
        archives.sort_by(|a, b| {
            let modified = |path: &Path| {
                fs::metadata(path)
                    .and_then(|meta| meta.modified())
                    .unwrap_or(SystemTime::UNIX_EPOCH)
            };
            modified(b).cmp(&modified(a))
        });
        for archive in archives
            .iter()
            .skip(self.policy.max_archives.saturating_sub(1) as usize)
        {
            let _ = fs::remove_file(archive);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    fn event(action: &str) -> AuditEvent {
        AuditEvent::new(action, "user", "Keno", "ok", "")
    }

    #[test]
    fn line_is_compact_sorted_key_json() {
        let line = audit_line(&event("bridge.peer_send"), 1_700_000_000);
        let value: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(value["t"], 1_700_000_000);
        assert_eq!(value["action"], "bridge.peer_send");
        assert_eq!(value["source"], "user");
        assert_eq!(value["outcome"], "ok");
        assert_eq!(value["target"], "Keno");
        assert!(value.get("detail").is_none());
        let keys: Vec<&String> = value.as_object().unwrap().keys().collect();
        let mut sorted = keys.clone();
        sorted.sort();
        assert_eq!(keys, sorted, "audit keys stay sorted");
        assert!(!line.contains('\n'));
    }

    #[test]
    fn fields_are_bounded_and_control_stripped() {
        let event = AuditEvent::new(
            "x".repeat(200),
            "a\u{7}gent",
            "t\narget",
            "ok",
            "d\u{0}etail",
        );
        assert_eq!(event.action.len(), ACTION_MAX);
        assert_eq!(event.source, "agent");
        assert_eq!(event.target, "target");
        assert_eq!(event.detail, "detail");
    }

    #[test]
    fn record_appends_owner_only_lines() {
        let dir = TempDir::new().unwrap();
        let file = dir.path().join("audit.jsonl");
        let recorder = AuditRecorder::new(file.clone());
        recorder.record(event("bridge.start"));
        recorder.record(event("agent.spawned"));
        let content = fs::read_to_string(&file).unwrap();
        let lines: Vec<&str> = content.lines().collect();
        assert_eq!(lines.len(), 2);
        assert!(lines[0].contains("bridge.start"));
        assert!(lines[1].contains("agent.spawned"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(&file).unwrap().permissions().mode() & 0o7777,
                0o600
            );
            assert_eq!(
                fs::metadata(dir.path()).unwrap().permissions().mode() & 0o7777,
                0o700
            );
        }
        let recent = recorder.recent();
        assert_eq!(recent[0].action, "agent.spawned");
        assert_eq!(recent[1].action, "bridge.start");
    }

    #[test]
    fn rotates_oversized_file_and_prunes_archives() {
        let dir = TempDir::new().unwrap();
        let file = dir.path().join("audit.jsonl");
        let recorder = AuditRecorder::with_policy(
            file.clone(),
            AuditRetentionPolicy {
                max_bytes: 64,
                max_age_secs: 30 * 24 * 60 * 60,
                max_archives: 2,
            },
        );
        for index in 0..4 {
            // Each event overflows the 64-byte cap after the first write.
            recorder.record(event(&format!("rotation.test.{index}")));
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        assert!(file.exists(), "live log recreated after rotation");
        let archives: Vec<PathBuf> = fs::read_dir(dir.path())
            .unwrap()
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| path != &file && path.extension().is_some_and(|e| e == "jsonl"))
            .collect();
        assert!(
            archives.len() <= 2,
            "keeps at most max_archives archives, got {}",
            archives.len()
        );
        #[cfg(unix)]
        for archive in &archives {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(archive).unwrap().permissions().mode() & 0o7777,
                0o600
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn record_refuses_symlinked_log() {
        let dir = TempDir::new().unwrap();
        let real = dir.path().join("real.jsonl");
        fs::write(&real, b"").unwrap();
        let link = dir.path().join("audit.jsonl");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let recorder = AuditRecorder::new(link);
        recorder.record(event("security.test"));
        // The symlink is refused; nothing may be appended through it.
        assert_eq!(fs::read_to_string(&real).unwrap(), "");
    }
}
