//! Content-free PTY errors.

use std::fmt;

/// Failures from spawning, writing, or tearing down a card PTY.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PtyError {
    Unsupported,
    WorkspaceUnavailable,
    SpawnFailed,
    SessionNotFound,
    Closed,
}

impl PtyError {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Unsupported => "unsupported",
            Self::WorkspaceUnavailable => "workspace-unavailable",
            Self::SpawnFailed => "spawn-failed",
            Self::SessionNotFound => "not-found",
            Self::Closed => "closed",
        }
    }
}

impl fmt::Display for PtyError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl std::error::Error for PtyError {}
