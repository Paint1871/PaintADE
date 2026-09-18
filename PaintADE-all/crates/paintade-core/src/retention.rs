//! Local retention constants and the documented audit rotation policy.
//! The writer itself lives in `paintade-bridge::audit` (it owns the
//! owner-only file primitives).

/// Explicit local-data retention policy. Provider config and workspace files
/// are outside this boundary.
pub struct StorageRetention;

impl StorageRetention {
    pub const AUDIT_MAX_BYTES: u64 = 1_024 * 1_024;
    pub const AUDIT_MAX_AGE_SECS: f64 = 30.0 * 24.0 * 60.0 * 60.0;
    pub const AUDIT_MAX_ARCHIVES: u32 = 2;
    pub const TERMINAL_PEER_MESSAGE_MAX_AGE_SECS: f64 = 90.0 * 24.0 * 60.0 * 60.0;
    pub const MEMORY_MAX_AGE_SECS: f64 = 180.0 * 24.0 * 60.0 * 60.0;
    pub const PERIODIC_TICK_INTERVAL_SECS: f64 = 15.0 * 60.0;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct RetentionReport {
    pub peer_messages_deleted: i64,
    pub memory_entries_deleted: i64,
}

/// `audit.jsonl` rotation contract: rotate at 1 MiB or 30 days and keep two
/// owner-only archives (`paintade-bridge::audit::AuditRecorder` enforces it).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AuditRetentionPolicy {
    pub max_bytes: u64,
    pub max_age_secs: u64,
    pub max_archives: u32,
}

impl Default for AuditRetentionPolicy {
    fn default() -> Self {
        Self {
            max_bytes: StorageRetention::AUDIT_MAX_BYTES,
            max_age_secs: StorageRetention::AUDIT_MAX_AGE_SECS as u64,
            max_archives: StorageRetention::AUDIT_MAX_ARCHIVES,
        }
    }
}

impl AuditRetentionPolicy {
    pub fn documented() -> Self {
        Self::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn documented_constants() {
        assert_eq!(StorageRetention::AUDIT_MAX_BYTES, 1_024 * 1_024);
        assert_eq!(StorageRetention::AUDIT_MAX_ARCHIVES, 2);
        assert_eq!(StorageRetention::PERIODIC_TICK_INTERVAL_SECS, 15.0 * 60.0);
        let policy = AuditRetentionPolicy::documented();
        assert_eq!(policy.max_bytes, 1_024 * 1_024);
        assert_eq!(policy.max_archives, 2);
    }
}
