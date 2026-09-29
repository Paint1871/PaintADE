//! PTY environment. Identity vars are provider-only; the user token is never injected.

use std::collections::HashMap;
use std::env;
use std::path::PathBuf;

pub const IDENTITY_KEYS: &[&str] = &[
    "PAINTADE_TOKEN",
    "PAINTADE_AGENT_TOKEN",
    "PAINTADE_AGENT_ID",
    "PAINTADE_AGENT_NAME",
    "PAINTADE_SESSION_PID",
    "PAINTADE_SESSION_START",
];

/// Inputs for a card's process environment.
#[derive(Debug, Clone, Default)]
pub struct TerminalEnvRequest {
    pub agent_id: Option<String>,
    pub agent_name: Option<String>,
    pub agent_token: Option<String>,
    pub helper_dir: Option<PathBuf>,
    pub bridge_dir: Option<PathBuf>,
    pub session_pid: Option<u32>,
    pub session_start: Option<String>,
    pub extra_env: Vec<(String, String)>,
}

/// Fallback PATH when the host process has none.
pub fn default_path() -> String {
    if cfg!(target_os = "macos") {
        let mut path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin".to_string();
        if let Ok(home) = env::var("HOME") {
            if !home.is_empty() {
                // The Devin CLI installer and cargo/npm user installs live here.
                path = format!("{home}/.local/bin:{path}");
            }
        }
        path
    } else if cfg!(windows) {
        let mut path = String::from(r"C:\Windows\System32;C:\Windows;C:\Windows\System32\Wbem");
        if let Ok(home) = env::var("USERPROFILE") {
            if !home.is_empty() {
                path = format!(r"{home}\AppData\Local\Microsoft\WindowsApps;{path}");
            }
        }
        path
    } else {
        let mut path = String::from("/usr/local/bin:/usr/bin:/bin");
        if let Ok(home) = env::var("HOME") {
            if !home.is_empty() {
                path = format!("{home}/.local/bin:{path}");
            }
        }
        path
    }
}

/// Keys the host always composes itself — inherited values and `extra_env`
/// entries are scrubbed so a stale or caller-supplied variant can never
/// smuggle authority into a card.
pub const HOST_COMPOSED_KEYS: &[&str] = &["PAINTADE_BRIDGE_DIR", "PAINTADE_DESKTOP_PROTOCOL"];

/// Runtime markers an external agent host sets for its children. A PaintADE
/// card is never such a child — a leaked `ACP_BACKEND` makes `devin`'s
/// internal `devin acp` agent believe a host will authenticate it, so it
/// refuses the stored CLI credentials and the session fails with
/// "ACP host has not authenticated". Scrub it like the identity keys.
///
/// `WINDSURF_EXT_HOST_PID` is the same kind of leak: `devin`'s ACP child
/// treats it as its host process and shuts down ("Parent process exited;
/// shutting down ACP server") once that PID is gone, which surfaces as
/// "Agent connection lost: agent child exited: exit status: 0".
pub const AMBIENT_AGENT_KEYS: &[&str] = &["ACP_BACKEND", "WINDSURF_EXT_HOST_PID"];

/// Build the environment map for a PTY spawn.
///
/// Provider cards (`agent_token` non-empty) receive PAINTADE_TOKEN /
/// PAINTADE_AGENT_TOKEN, display id/name, and session pid/start. Plain
/// terminals get no identity vars.
pub fn terminal_environment(request: &TerminalEnvRequest) -> HashMap<String, String> {
    // `env::vars()` panics on non-UTF8 variables — drop them instead so a
    // malformed parent environment cannot crash every card spawn.
    build_environment(
        env::vars_os().filter_map(
            |(key, value)| match (key.into_string(), value.into_string()) {
                (Ok(key), Ok(value)) => Some((key, value)),
                _ => None,
            },
        ),
        request,
    )
}

fn build_environment(
    inherited: impl IntoIterator<Item = (String, String)>,
    request: &TerminalEnvRequest,
) -> HashMap<String, String> {
    let mut values: HashMap<String, String> = inherited.into_iter().collect();
    // PATH lookup mirrors the OS env block: exact match on Unix (where `path`
    // is a distinct zsh variable), case-insensitive on Windows where `Path`
    // is the conventional casing.
    let inherited_path = values
        .iter()
        .find(|(key, _)| {
            if cfg!(windows) {
                key.eq_ignore_ascii_case("path")
            } else {
                *key == "PATH"
            }
        })
        .map(|(_, value)| value.clone())
        .filter(|path| !path.is_empty())
        .unwrap_or_else(default_path);
    // Windows environment blocks are case-insensitive: an inherited `Path`
    // collides with a freshly inserted `PATH` downstream. Scrub every casing
    // variant of PATH, the identity keys and the host-composed keys up front
    // so the re-inserted value is the only one — and so a PaintADE child
    // relaunching the desktop cannot smuggle stale agent identity into a new
    // plain terminal.
    #[cfg(windows)]
    values.retain(|key, _| {
        !key.eq_ignore_ascii_case("path")
            && !IDENTITY_KEYS
                .iter()
                .any(|identity| key.eq_ignore_ascii_case(identity))
            && !HOST_COMPOSED_KEYS
                .iter()
                .any(|composed| key.eq_ignore_ascii_case(composed))
            && !AMBIENT_AGENT_KEYS
                .iter()
                .any(|ambient| key.eq_ignore_ascii_case(ambient))
    });
    // Scrub any inherited identity/host-composed keys first — a PaintADE
    // child relaunching the desktop must not leak stale agent identity into
    // a new plain terminal. Ambient markers from a foreign agent host (say
    // an ACP session that launched `tauri dev`) leave for the same reason:
    // the card is not that host's child. Then insert caller extras while
    // rejecting the same reserved keys, so an `extra_env` entry can never
    // overwrite PATH, the bridge directory or an identity variable. Both
    // checks are case-insensitive on Windows where the env block folds
    // casing.
    for key in IDENTITY_KEYS
        .iter()
        .chain(HOST_COMPOSED_KEYS.iter())
        .chain(AMBIENT_AGENT_KEYS.iter())
    {
        values.remove(*key);
    }
    for (key, value) in &request.extra_env {
        let reserved = if cfg!(windows) {
            key.eq_ignore_ascii_case("path")
                || IDENTITY_KEYS
                    .iter()
                    .any(|identity| key.eq_ignore_ascii_case(identity))
                || HOST_COMPOSED_KEYS
                    .iter()
                    .any(|composed| key.eq_ignore_ascii_case(composed))
                || AMBIENT_AGENT_KEYS
                    .iter()
                    .any(|ambient| key.eq_ignore_ascii_case(ambient))
        } else {
            key == "PATH"
                || IDENTITY_KEYS.contains(&key.as_str())
                || HOST_COMPOSED_KEYS.contains(&key.as_str())
                || AMBIENT_AGENT_KEYS.contains(&key.as_str())
        };
        if !key.is_empty() && !value.is_empty() && !reserved {
            values.insert(key.clone(), value.clone());
        }
    }
    values.insert("TERM".to_string(), "xterm-256color".to_string());
    values.insert("PAINTADE_DESKTOP_PROTOCOL".to_string(), "1".to_string());

    if let Ok(temporary_directory) = env::var("TMPDIR") {
        if !temporary_directory.is_empty() {
            values.insert("TMPDIR".to_string(), temporary_directory);
        }
    }

    let separator = if cfg!(windows) { ";" } else { ":" };
    let path = match &request.helper_dir {
        Some(dir) => format!("{}{separator}{inherited_path}", dir.display()),
        None => inherited_path,
    };
    values.insert("PATH".to_string(), path);

    if let Some(bridge_dir) = &request.bridge_dir {
        values.insert(
            "PAINTADE_BRIDGE_DIR".to_string(),
            bridge_dir.display().to_string(),
        );
    }

    if let Some(token) = request
        .agent_token
        .as_deref()
        .map(str::trim)
        .filter(|token| !token.is_empty())
    {
        values.insert("PAINTADE_TOKEN".to_string(), token.to_string());
        values.insert("PAINTADE_AGENT_TOKEN".to_string(), token.to_string());
        if let Some(agent_id) = request
            .agent_id
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
        {
            values.insert("PAINTADE_AGENT_ID".to_string(), agent_id.to_string());
        }
        if let Some(agent_name) = request
            .agent_name
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
        {
            values.insert("PAINTADE_AGENT_NAME".to_string(), agent_name.to_string());
        }
        if let Some(pid) = request.session_pid {
            values.insert("PAINTADE_SESSION_PID".to_string(), pid.to_string());
        }
        if let Some(start) = request
            .session_start
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
        {
            values.insert("PAINTADE_SESSION_START".to_string(), start.to_string());
        }
    }

    values
}

#[cfg(test)]
mod env_case_tests {
    use super::*;

    /// Unix keeps `path` and `PATH` as distinct variables (zsh ties its
    /// `path` array to `PATH` at startup) — only the exact `PATH` key is
    /// replaced; other casings must survive untouched.
    #[cfg(unix)]
    #[test]
    fn unix_preserves_case_variant_path() {
        let env = build_environment(
            [
                ("PATH".to_string(), "/usr/bin".to_string()),
                ("path".to_string(), "/zsh/path".to_string()),
            ],
            &TerminalEnvRequest {
                helper_dir: Some(PathBuf::from("/helper/bin")),
                ..TerminalEnvRequest::default()
            },
        );
        assert_eq!(
            env.get("PATH").map(String::as_str),
            Some("/helper/bin:/usr/bin")
        );
        assert_eq!(env.get("path").map(String::as_str), Some("/zsh/path"));
    }

    /// The Windows env block is case-insensitive: an inherited `Path` must
    /// not survive next to the rebuilt `PATH`, or CommandBuilder's own
    /// case-folded map could silently keep the stale value.
    #[cfg(windows)]
    #[test]
    fn windows_replaces_path_under_any_casing() {
        let env = build_environment(
            [
                ("Path".to_string(), r"C:\Windows".to_string()),
                ("PAINTADE_AGENT_ID".to_string(), "stale".to_string()),
                ("paintade_agent_token".to_string(), "stale".to_string()),
            ],
            &TerminalEnvRequest {
                helper_dir: Some(PathBuf::from(r"C:\helper")),
                ..TerminalEnvRequest::default()
            },
        );
        assert!(!env.contains_key("Path"));
        assert_eq!(
            env.get("PATH").map(String::as_str),
            Some(r"C:\helper;C:\Windows")
        );
        assert!(!env.contains_key("PAINTADE_AGENT_ID"));
        assert!(!env.contains_key("paintade_agent_token"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plain_shell_has_no_identity_vars() {
        let env = terminal_environment(&TerminalEnvRequest::default());
        for key in IDENTITY_KEYS {
            assert!(!env.contains_key(*key), "{key} must stay off plain shells");
        }
        assert_eq!(env.get("TERM").map(String::as_str), Some("xterm-256color"));
        assert_eq!(
            env.get("PAINTADE_DESKTOP_PROTOCOL").map(String::as_str),
            Some("1")
        );
    }

    #[test]
    fn provider_card_gets_identity_vars() {
        let env = terminal_environment(&TerminalEnvRequest {
            agent_id: Some("agent-1".to_string()),
            agent_name: Some("Piko".to_string()),
            agent_token: Some("ab".repeat(32)),
            session_pid: Some(42),
            session_start: Some("Wed Sep  3 09:00:00 2026".to_string()),
            ..TerminalEnvRequest::default()
        });
        let token = "ab".repeat(32);
        assert_eq!(
            env.get("PAINTADE_TOKEN").map(String::as_str),
            Some(token.as_str())
        );
        assert_eq!(
            env.get("PAINTADE_AGENT_TOKEN").map(String::as_str),
            Some(token.as_str())
        );
        assert_eq!(
            env.get("PAINTADE_AGENT_ID").map(String::as_str),
            Some("agent-1")
        );
        assert_eq!(
            env.get("PAINTADE_AGENT_NAME").map(String::as_str),
            Some("Piko")
        );
        assert_eq!(
            env.get("PAINTADE_SESSION_PID").map(String::as_str),
            Some("42")
        );
        assert_eq!(
            env.get("PAINTADE_SESSION_START").map(String::as_str),
            Some("Wed Sep  3 09:00:00 2026")
        );
    }

    #[test]
    fn extra_env_cannot_override_host_composed_vars() {
        // Extras land first, then every identity/host-composed key is wiped
        // and re-inserted from the request — a caller smuggling
        // `PAINTADE_AGENT_ID`/`PAINTADE_TOKEN`/`PAINTADE_BRIDGE_DIR` through
        // the extra map loses to the host-composed values.
        let env = terminal_environment(&TerminalEnvRequest {
            agent_id: Some("agent-1".to_string()),
            agent_token: Some("cd".repeat(32)),
            session_pid: Some(7),
            session_start: Some("now".to_string()),
            bridge_dir: Some(PathBuf::from("/bridge")),
            extra_env: vec![
                ("PAINTADE_AGENT_ID".to_string(), "forged".to_string()),
                ("PAINTADE_TOKEN".to_string(), "forged".to_string()),
                ("PAINTADE_BRIDGE_DIR".to_string(), "/tmp/evil".to_string()),
                ("EXTRA_FLAG".to_string(), "kept".to_string()),
            ],
            ..TerminalEnvRequest::default()
        });
        assert_eq!(
            env.get("PAINTADE_AGENT_ID").map(String::as_str),
            Some("agent-1"),
            "extra_env must not override the host identity"
        );
        assert_eq!(
            env.get("PAINTADE_TOKEN").map(String::as_str),
            Some("cd".repeat(32).as_str())
        );
        assert_eq!(
            env.get("PAINTADE_BRIDGE_DIR").map(String::as_str),
            Some("/bridge"),
            "only the host-supplied bridge dir may land"
        );
        assert_eq!(
            env.get("EXTRA_FLAG").map(String::as_str),
            Some("kept"),
            "harmless extras still land"
        );
    }

    #[test]
    fn ambient_agent_host_markers_never_reach_a_card() {
        // A desktop started from inside a foreign agent session (e.g. `tauri
        // dev` under a Windsurf/Devin ACP host) inherits ACP_BACKEND. A card
        // is never that host's child — the marker would make `devin acp`
        // refuse the user's stored credentials.
        let env = build_environment(
            [
                ("PATH".to_string(), "/usr/bin".to_string()),
                ("ACP_BACKEND".to_string(), "windsurf".to_string()),
                ("WINDSURF_EXT_HOST_PID".to_string(), "43785".to_string()),
            ],
            &TerminalEnvRequest::default(),
        );
        assert!(!env.contains_key("ACP_BACKEND"));
        assert!(!env.contains_key("WINDSURF_EXT_HOST_PID"));

        let env = terminal_environment(&TerminalEnvRequest {
            extra_env: vec![("ACP_BACKEND".to_string(), "windsurf".to_string())],
            ..TerminalEnvRequest::default()
        });
        assert!(!env.contains_key("ACP_BACKEND"));
    }
}
