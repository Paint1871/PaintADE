//! Versioned, navigation-only first-run state. Task text never enters this value.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum OnboardingStep {
    #[default]
    Welcome,
    Provider,
    Workspace,
    Permissions,
    Voice,
    FirstTask,
    Finish,
}
impl OnboardingStep {
    pub fn total_steps() -> u8 {
        7
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum OnboardingStatus {
    #[default]
    Unseen,
    InProgress,
    Completed,
    Skipped,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum VoiceChoice {
    #[default]
    Undecided,
    Connect,
    Later,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct OnboardingState {
    pub version: u32,
    pub status: OnboardingStatus,
    pub step: OnboardingStep,
    pub selected_provider_id: Option<String>,
    pub selected_permission_mode: String,
    pub voice_choice: VoiceChoice,
    pub agent_id: Option<String>,
    pub sample_message_id: Option<String>,
    pub updated_at: f64,
}
impl Default for OnboardingState {
    fn default() -> Self {
        Self {
            version: 2,
            status: OnboardingStatus::Unseen,
            step: OnboardingStep::Welcome,
            selected_provider_id: None,
            selected_permission_mode: "normal".into(),
            voice_choice: VoiceChoice::Undecided,
            agent_id: None,
            sample_message_id: None,
            updated_at: 0.0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WorkspaceRestore {
    Restored,
    Empty,
    Unavailable,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartupDecision {
    Present,
    Restore,
    Unavailable,
}
pub fn startup_decision(state: &OnboardingState, workspace: WorkspaceRestore) -> StartupDecision {
    match workspace {
        WorkspaceRestore::Unavailable => StartupDecision::Unavailable,
        WorkspaceRestore::Restored => StartupDecision::Restore,
        WorkspaceRestore::Empty => {
            if state.status == OnboardingStatus::Unseen {
                StartupDecision::Present
            } else {
                StartupDecision::Restore
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn seven_steps_and_interrupted_run_does_not_repeat() {
        assert_eq!(OnboardingStep::total_steps(), 7);
        let mut s = OnboardingState::default();
        assert_eq!(
            startup_decision(&s, WorkspaceRestore::Empty),
            StartupDecision::Present
        );
        s.status = OnboardingStatus::InProgress;
        assert_eq!(
            startup_decision(&s, WorkspaceRestore::Empty),
            StartupDecision::Restore
        );
    }
    #[test]
    fn missing_fields_decode_defaults() {
        let s: OnboardingState = serde_json::from_str("{}").unwrap();
        assert_eq!(s.version, 2);
        assert_eq!(s.selected_permission_mode, "normal");
    }
}
