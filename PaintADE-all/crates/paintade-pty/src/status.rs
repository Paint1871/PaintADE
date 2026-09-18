//! Card launch projection. Unexpected process exit is AGENT · ERROR.

use serde::Serialize;

/// Lifecycle of an agent card as observed by the PTY host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum LaunchState {
    Created,
    Ready,
    Failed,
}

/// Failure categories explained on an agent card. Never a user-close.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum FailureKind {
    CliMissing,
    WorkspaceUnavailable,
    LaunchTimeout,
    ProcessExited,
    Unknown,
}

impl FailureKind {
    pub fn short_label(self) -> &'static str {
        match self {
            Self::CliMissing => "CLI missing",
            Self::WorkspaceUnavailable => "Workspace unavailable",
            Self::LaunchTimeout => "Provider startup not confirmed",
            Self::ProcessExited => "Provider exited",
            Self::Unknown => "Unknown error",
        }
    }

    pub fn default_reason(self) -> &'static str {
        match self {
            Self::CliMissing => "The provider CLI is not installed or is not on PATH.",
            Self::WorkspaceUnavailable => "The associated workspace is unavailable.",
            Self::LaunchTimeout => "The provider did not confirm an interactive startup.",
            Self::ProcessExited => "The provider process exited unexpectedly.",
            Self::Unknown => "The agent could not be started safely.",
        }
    }
}

impl LaunchState {
    pub fn title(self) -> &'static str {
        match self {
            Self::Created => "AGENT · STARTING",
            Self::Ready => "AGENT · READY",
            Self::Failed => "AGENT · ERROR",
        }
    }
}

/// Immutable snapshot consumed by cards and `agent://status`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct StatusSnapshot {
    pub agent_id: String,
    pub launch_state: LaunchState,
    pub failure_kind: Option<FailureKind>,
    pub title: String,
    pub detail: String,
}

impl StatusSnapshot {
    pub fn starting(agent_id: impl Into<String>) -> Self {
        Self {
            agent_id: agent_id.into(),
            launch_state: LaunchState::Created,
            failure_kind: None,
            title: LaunchState::Created.title().to_string(),
            detail: "Preparing provider".to_string(),
        }
    }

    pub fn ready(agent_id: impl Into<String>) -> Self {
        Self {
            agent_id: agent_id.into(),
            launch_state: LaunchState::Ready,
            failure_kind: None,
            title: LaunchState::Ready.title().to_string(),
            detail: "Waiting for a task".to_string(),
        }
    }

    pub fn failed(
        agent_id: impl Into<String>,
        kind: FailureKind,
        detail: impl Into<String>,
    ) -> Self {
        let detail = detail.into();
        Self {
            agent_id: agent_id.into(),
            launch_state: LaunchState::Failed,
            failure_kind: Some(kind),
            title: LaunchState::Failed.title().to_string(),
            detail: if detail.is_empty() {
                kind.short_label().to_string()
            } else {
                detail
            },
        }
    }
}
