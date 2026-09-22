//! Shared PaintADE control plane: schema v12, peer, safety, and paths.

mod diff;
mod error;
mod memory_index;
mod naming;
mod paths;
mod peer;
mod phonetics;
mod process;
mod project;
mod retention;
mod safety;
mod store;
mod worktree;

pub use diff::{diff_summary, diff_text, DiffSummary};
pub use error::{PeerError, PeerStoreOutcome, StoreError};
pub use memory_index::{memory_search_matches, memory_search_tokens};
pub use naming::{
    allocate_callsign, display_names_equal, next_available, unique_display_name,
    GLOBAL_SPAWN_CEILING, MAX_AGENT_NAME_LENGTH, NAME_POOL, PEER_SPAWN_DEPTH_CEILING,
};
pub use phonetics::{cologne_code, fuzzy_match, fuzzy_match_unique, phonetics_resolve};
pub use paths::{
    audit_log, backgrounds_dir, boards_dir, bridge_dir, config_path, image_artifacts_dir,
    is_valid_app_support_override, mcp_dir, resolved_root, sessions_db, HostOs, PathResolver,
    APP_SUPPORT_ENV, BRIDGE_DIR_ENV, PROJECTS_FOLDER,
};
pub use peer::{
    clamp_inbox_limit, clamp_memory_limit, clean, is_reserved_memory_key, is_self_send,
    should_drop_invented_startup_task, terminal_delivery, terminal_text, PeerMemoryEntry,
    PeerMemoryQuery, PeerMemoryScope, PeerMessage, PeerMessageQuery, PeerMessageStatus,
    PeerMessageStatusMachine, TerminalDelivery, DEFAULT_INBOX_LIMIT, INBOX_WAKEUP,
    MAX_CONVERSATION_ID_LENGTH, MAX_INBOX_LIMIT, MAX_KEY_LENGTH, MAX_MEMORY_VALUE_LENGTH,
    MAX_MESSAGE_LENGTH, MAX_REPLY_TO_LENGTH, MEMORY_QUERY_LIMIT_MAX, MEMORY_QUERY_LIMIT_MIN,
    MEMORY_READ_DEFAULT_LIMIT, RESERVED_MEMORY_KEYS, SHARED_MEMORY_SCOPE_ID, WAKE_FAILURE_MESSAGE,
};
pub use process::bounded_command_output;
pub use project::{
    adopt_project_folder, candidate_path, create_project_folder, normalized_folder_name,
    remove_newly_created_project_folder, ProjectPathError, MAX_CONFLICT_ATTEMPTS,
    MAX_FOLDER_NAME_LENGTH,
};
pub use retention::{AuditRetentionPolicy, RetentionReport, StorageRetention};
pub use safety::{
    classify, classify_confirmation, classify_with_expected_output, requires_confirmation,
    requires_confirmation_for_user_mutation, Confirmation, ConfirmationCoordinator,
    ConfirmationHandle, ConfirmationOwner, Danger, PendingConfirmation,
};
pub use store::{
    unix_now, PeerCompleteOutcome, Project, SessionStore, StoredBrowser, StoredWindow,
    BUSY_TIMEOUT_MS, CURRENT_SCHEMA_VERSION, LAYOUT_SAVE_DEBOUNCE_MS,
};
// `detect`, `scope_path`, `slugify` and the convention constants stay
// module-internal (`crate::worktree::…`) until a second consumer exists.
pub use worktree::{
    merge as merge_worktree, prepare as prepare_worktree, prune as prune_worktrees, MergeReport,
    PruneReport,
};

pub fn name() -> &'static str {
    env!("CARGO_PKG_NAME")
}

pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_name_matches_package() {
        assert_eq!(name(), "paintade-core");
    }

    #[test]
    fn version_is_not_empty() {
        assert!(!version().is_empty());
    }
}

mod delivery;
pub use delivery::{
    persist_and_deliver, prepare_message, validated_optional, MessageOrigin, MessageTarget,
};
mod config;
pub use config::{capability, permission_flags, AppConfig};
mod layout;
pub use layout::{
    AutoArrangeMode, FocusLayout, ProjectWindowScope, Rect, SpawnWorkspace, WindowLayout,
};
mod browser;
pub use browser::{
    is_local_web_url, is_web_url, resolve as resolve_browser, resolve_local_preview, LocalPreview,
};
mod onboarding;
pub use onboarding::{
    startup_decision, OnboardingState, OnboardingStatus, OnboardingStep, StartupDecision,
    VoiceChoice, WorkspaceRestore,
};
