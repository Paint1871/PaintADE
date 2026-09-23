//! Portable PTY runtime.
//!
//! Unix: `$SHELL` (else zsh/bash), no `-l`, then `exec <provider>` after any
//! shell output. Windows uses the same session contract through ConPTY.

mod command;
mod env;
mod error;
mod osc;
mod process;
mod readiness;
mod session;
mod status;
mod workspace;

pub use command::{
    command_for_pty, command_token, provider_command, shell_join, PROVIDER_COMMANDS,
};
pub use env::{
    default_path, terminal_environment, TerminalEnvRequest, HOST_COMPOSED_KEYS, IDENTITY_KEYS,
};
pub use error::PtyError;
pub use osc::{strip_ansi, OscEvent, OscScanner};
pub use process::{
    capture_start_time, descendant_pids, is_current, is_direct_child, parse_proc_stat,
    parse_process_identities, parse_ps_identity_line, start_time, terminate_tree, ProcessIdentity,
    ProcessRecord,
};
pub use readiness::{
    has_interactive_prompt, is_missing_provider_command_output, AgentActivity, LaunchEvent,
    ProviderInputPermit, ProviderLaunchReadiness, ProviderPromptEvidence,
};
pub use session::{
    bootstrap_shell, spawn, unix_pty_supported, ProgrammaticInput, ProgrammaticOutcome, PtyEvent,
    PtySession, SpawnRequest, EXEC_HANDOFF_DELAY, MAX_EVENT_PAYLOAD, PROVIDER_LAUNCH_TIMEOUT,
};
pub use status::{FailureKind, LaunchState, StatusSnapshot};
pub use workspace::{resolve_cwd, validate_workspace};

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
        assert_eq!(name(), "paintade-pty");
    }

    #[test]
    fn version_is_not_empty() {
        assert!(!version().is_empty());
    }
}
