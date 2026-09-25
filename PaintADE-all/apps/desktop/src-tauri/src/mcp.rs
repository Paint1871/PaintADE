//! Session-local MCP wiring for provider launches — `PaintADEMCPSession` and
//! `WorkspaceMCPConfiguration` parity. Provider CLIs stay their own
//! processes, but supported clients start the bundled `paintade-mcp` stdio
//! server as a child. The child inherits the card-scoped capability token
//! from the PTY environment; no user token is ever written into a provider
//! configuration.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use paintade_bridge::{atomic_write_restricted, is_symlink, read_restricted, ProcessLiveness};
use serde_json::{json, Map, Value};
use tauri::AppHandle;

use crate::host::helper_search_dirs;

/// Locate the bundled `paintade-mcp` helper — same search order as the
/// capability probe: app-support `bin`, bundled resources, the binary's own
/// directory, the repo `target/` dirs, then `PATH`.
pub fn find_helper(app: Option<&AppHandle>, root: &Path) -> Option<PathBuf> {
    let stem = "paintade-mcp";
    for directory in std::iter::once(root.join("bin")).chain(helper_search_dirs(app)) {
        if let Some(found) = helper_in(&directory, stem) {
            return Some(found);
        }
    }
    std::env::var_os("PATH")
        .into_iter()
        .flat_map(|path| std::env::split_paths(&path).collect::<Vec<_>>())
        .find_map(|directory| helper_in(&directory, stem))
}

fn helper_in(directory: &Path, stem: &str) -> Option<PathBuf> {
    let candidate = directory.join(stem);
    if candidate.is_file() {
        return Some(candidate);
    }
    if cfg!(windows) {
        let exe = directory.join(format!("{stem}.exe"));
        if exe.is_file() {
            return Some(exe);
        }
    }
    None
}

/// Per-card env file under the restricted bridge dir. Provider CLIs scrub
/// the environment they hand to MCP children (Codex forwards only a small
/// allowlist, and its `env_vars` allowlist does not survive every internal
/// config path), so the stdio server reads its card identity from this
/// 0600 file instead — argv/config carry only the non-secret path.
pub fn env_file(root: &Path, agent_id: &str) -> PathBuf {
    paintade_core::bridge_dir(root)
        .join("mcp-env")
        .join(agent_id)
}

/// Write the card's `KEY=VALUE` identity lines into the restricted env file.
pub fn write_env_file(path: &Path, entries: &[(String, String)]) -> bool {
    let Some(directory) = path.parent() else {
        return false;
    };
    if !paintade_bridge::ensure_restricted_directory(directory) {
        return false;
    }
    let mut content = String::new();
    for (key, value) in entries {
        content.push_str(key);
        content.push('=');
        content.push_str(value);
        content.push('\n');
    }
    atomic_write_restricted(content.as_bytes(), path)
}

pub fn remove_env_file(path: &Path) {
    let _ = fs::remove_file(path);
}

/// Extra launch argv that registers the PaintADE stdio server for one
/// provider session. Both flags are session-local: opening a card never
/// changes the user's global Claude/Codex configuration. Other installed
/// CLIs do not expose a verified per-session switch; they keep the explicit
/// bridge fallback until their native configuration is implemented.
///
/// The tokens stay structured — the Unix `exec` display line quotes them via
/// `shell_join`, and Windows spawns them as real argv — so a config path or
/// TOML expression with spaces is never reparsed.
pub fn session_args(
    provider: &str,
    helper: &Path,
    root: &Path,
    env_file: &Path,
) -> Option<Vec<String>> {
    match provider {
        "claude" => {
            let config = claude_session_config(root, helper, env_file)?;
            Some(vec![
                "--mcp-config".to_string(),
                config.display().to_string(),
            ])
        }
        "codex" => {
            let command = format!(
                "mcp_servers.paintade.command = \"{}\"",
                toml_escape(&helper.display().to_string())
            );
            let args = format!(
                "mcp_servers.paintade.args = [\"--env-file\", \"{}\"]",
                toml_escape(&env_file.display().to_string())
            );
            // An update notice is useful in a standalone Codex shell, but its
            // interactive selector blocks a restored PaintADE card before it
            // can receive peer wake-ups. Session-local; users can still
            // update Codex explicitly outside PaintADE.
            Some(vec![
                "-c".to_string(),
                command,
                "-c".to_string(),
                args,
                "-c".to_string(),
                "check_for_update_on_startup = false".to_string(),
            ])
        }
        _ => None,
    }
}

/// Escape a value inside a TOML basic string — Windows helper paths carry
/// backslashes, which are escape characters in TOML and would corrupt the
/// `-c` expression if passed through verbatim.
fn toml_escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for ch in value.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            c if (c as u32) < 0x20 || c == '\u{7F}' => {
                out.push_str(&format!("\\u{:04X}", c as u32));
            }
            c => out.push(c),
        }
    }
    out
}

/// The per-card Claude config under the restricted mcp directory, named
/// after the env file it points at (`claude-session-<agent-id>.json`). The
/// `--env-file` argument is card identity, so the config cannot be a shared
/// file: two Claude cards spawning close together would let the later write
/// hand the earlier card's MCP child the other card's identity.
fn claude_config_path(root: &Path, env_file: &Path) -> Option<PathBuf> {
    let stem = env_file.file_name()?.to_str()?;
    Some(paintade_core::mcp_dir(root).join(format!("claude-session-{stem}.json")))
}

/// `claude-session-<agent>.json` under the app-support mcp directory. The
/// file only names the helper binary and the env-file path — identity flows
/// through the restricted env file, never through this config.
fn claude_session_config(root: &Path, helper: &Path, env_file: &Path) -> Option<PathBuf> {
    let directory = paintade_core::mcp_dir(root);
    if !paintade_bridge::ensure_restricted_directory(&directory) {
        return None;
    }
    let file = claude_config_path(root, env_file)?;
    // Retire the shared pre-per-card file — a single `--env-file` path could
    // never serve more than one card, so nothing may keep referencing it.
    let _ = fs::remove_file(directory.join("claude-session.json"));
    let document = json!({
        "mcpServers": {
            "paintade": {
                "command": helper.display().to_string(),
                "args": ["--env-file", env_file.display().to_string()],
            }
        }
    });
    let data = serde_json::to_vec_pretty(&document).ok()?;
    if !atomic_write_restricted(&data, &file) {
        return None;
    }
    Some(file)
}

/// Drop every per-card MCP artifact — the identity env file plus any
/// provider session config derived from it.
pub fn remove_card_files(root: &Path, agent_id: &str) {
    let env = env_file(root, agent_id);
    remove_env_file(&env);
    if let Some(config) = claude_config_path(root, &env) {
        let _ = fs::remove_file(config);
    }
}

/// Whether a workspace or user config already registers THIS helper — the
/// `hasCompatiblePaintADEServer` probe parity. A random command string is not
/// evidence of a peer channel: the entry must invoke the bundled binary.
pub fn config_points_at_helper(path: &Path, helper: &Path) -> bool {
    if is_symlink(path) {
        return false;
    }
    let Some(data) = read_restricted(path, 256 * 1024, false) else {
        return false;
    };
    let Ok(root) = serde_json::from_slice::<Value>(&data) else {
        return false;
    };
    value_points_at_helper(&root, helper)
}

/// JSONC variant for OpenCode's `opencode.jsonc` — comments and trailing
/// commas are stripped before the same helper check.
pub fn jsonc_points_at_helper(path: &Path, helper: &Path) -> bool {
    if is_symlink(path) {
        return false;
    }
    let Some(data) = read_restricted(path, 256 * 1024, false) else {
        return false;
    };
    let Some(root) = parse_jsonc(&data) else {
        return false;
    };
    value_points_at_helper(&root, helper)
}

fn value_points_at_helper(value: &Value, helper: &Path) -> bool {
    match value {
        Value::Object(map) => {
            if let Some(server) = map.get("paintade").and_then(Value::as_object) {
                if entry_points_at_helper(server, helper) {
                    return true;
                }
            }
            map.values()
                .any(|value| value_points_at_helper(value, helper))
        }
        Value::Array(items) => items
            .iter()
            .any(|value| value_points_at_helper(value, helper)),
        _ => false,
    }
}

/// A server entry matches only when its `command` resolves to this helper —
/// scalar string or argv-array head (`standardizedFileURL` parity).
fn entry_points_at_helper(server: &Map<String, Value>, helper: &Path) -> bool {
    let command = match server.get("command") {
        Some(Value::String(text)) if !text.is_empty() => text.clone(),
        // OpenCode stores the executable as an argv array.
        Some(Value::Array(argv)) => match argv.first().and_then(Value::as_str) {
            Some(head) if !head.is_empty() => head.to_string(),
            _ => return false,
        },
        _ => return false,
    };
    paths_match(Path::new(&command), helper)
}

fn paths_match(a: &Path, b: &Path) -> bool {
    let canonical = |path: &Path| fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    canonical(a) == canonical(b)
}

/// Minimal JSONC reader — `parseJSONC` parity: `//`/`/* */` comments and
/// trailing commas are legal in opencode config files. The state machine
/// keeps comment-like text inside strings intact.
pub fn parse_jsonc(data: &[u8]) -> Option<Value> {
    let source = String::from_utf8(data.to_vec()).ok()?;
    let no_comments = strip_jsonc_comments(&source);
    let no_trailing = strip_trailing_commas(&no_comments);
    serde_json::from_str::<Value>(&no_trailing).ok()
}

fn strip_jsonc_comments(source: &str) -> String {
    let bytes = source.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut in_string = false;
    let mut escaped = false;
    let mut in_line = false;
    let mut in_block = false;
    let mut i = 0;
    while i < bytes.len() {
        let byte = bytes[i];
        let next = bytes.get(i + 1).copied();
        if in_line {
            if byte == b'\n' {
                in_line = false;
                out.push(byte);
            }
            i += 1;
            continue;
        }
        if in_block {
            if byte == b'*' && next == Some(b'/') {
                in_block = false;
                i += 2;
            } else {
                i += 1;
            }
            continue;
        }
        if in_string {
            out.push(byte);
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                in_string = false;
            }
            i += 1;
            continue;
        }
        match (byte, next) {
            (b'"', _) => {
                in_string = true;
                out.push(byte);
                i += 1;
            }
            (b'/', Some(b'/')) => {
                in_line = true;
                i += 2;
            }
            (b'/', Some(b'*')) => {
                in_block = true;
                i += 2;
            }
            _ => {
                out.push(byte);
                i += 1;
            }
        }
    }
    String::from_utf8(out).unwrap_or_default()
}

fn strip_trailing_commas(source: &str) -> String {
    let bytes = source.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut in_string = false;
    let mut escaped = false;
    let mut i = 0;
    while i < bytes.len() {
        let byte = bytes[i];
        if in_string {
            out.push(byte);
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                in_string = false;
            }
            i += 1;
            continue;
        }
        if byte == b'"' {
            in_string = true;
            out.push(byte);
            i += 1;
            continue;
        }
        if byte == b',' {
            let mut lookahead = i + 1;
            while matches!(bytes.get(lookahead), Some(b'\t' | b'\n' | b'\r' | b' ')) {
                lookahead += 1;
            }
            if matches!(bytes.get(lookahead), Some(b'}' | b']')) {
                i += 1;
                continue;
            }
        }
        out.push(byte);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_default()
}

/// Workspace-local MCP leases — `WorkspaceMCPConfiguration` (Gemini) and
/// `QwenProjectMCPConfiguration` parity. Antigravity discovers
/// `.agents/mcp_config.json`; Qwen Code loads `.qwen/settings.json`; the
/// Devin CLI loads `.devin/mcp_config.json`. All install a minimal
/// `paintade` entry only while a card is alive, never mutate user-level
/// configuration, and restore the exact previous file after the last
/// lease. A concurrent user edit wins. Crash leftovers are recovered
/// through a pid-pinned record next to the configuration.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum LeaseKind {
    Gemini,
    Qwen,
    Devin,
}

impl LeaseKind {
    fn directory_name(self) -> &'static str {
        match self {
            Self::Gemini => ".agents",
            Self::Qwen => ".qwen",
            Self::Devin => ".devin",
        }
    }

    fn configuration_name(self) -> &'static str {
        match self {
            Self::Gemini | Self::Devin => "mcp_config.json",
            Self::Qwen => "settings.json",
        }
    }

    /// Qwen only honors project scope when the workspace is a real
    /// directory; Gemini and Devin load the file wherever the CLI runs.
    fn requires_workspace_directory(self) -> bool {
        matches!(self, Self::Qwen)
    }

    /// Qwen adopts a user entry that already invokes this helper; Gemini
    /// and Devin treat any existing `paintade` key as user-managed and
    /// refuse.
    fn adopts_existing_entry(self) -> bool {
        matches!(self, Self::Qwen)
    }

    fn server_entry(self, helper: &Path) -> Value {
        match self {
            // Devin's documented `mcp_config.json` schema is the same
            // command/args/env shape Antigravity uses.
            Self::Gemini | Self::Devin => json!({
                "command": helper.display().to_string(),
                "args": [],
                "env": {
                    "PAINTADE_MCP_REQUIRE_AGENT_TOKEN": "1",
                    // The marker is not a credential. It lets a later
                    // PaintADE process identify only its own orphaned lease
                    // after a crash, never a user-managed `paintade` entry.
                    "PAINTADE_MCP_LEASE_ID": uuid::Uuid::new_v4().to_string(),
                }
            }),
            // `trust` skips Qwen's interactive approval for card-spawned
            // workers; the token requirement rides the PTY environment.
            Self::Qwen => json!({
                "command": helper.display().to_string(),
                "args": [],
                "trust": true,
                "description": "PaintADE peer tools (send/inbox/memory)",
            }),
        }
    }
}

#[derive(Default)]
pub struct WorkspaceLeases {
    sessions: Mutex<HashMap<String, LeaseSession>>,
}

struct LeaseSession {
    count: usize,
    configuration: PathBuf,
    original_data: Option<Vec<u8>>,
    original_mode: Option<u32>,
    managed_data: Vec<u8>,
    created_directory: bool,
    recovery: PathBuf,
    /// `false` when the session merely adopted a user entry already pointing
    /// at this helper — nothing was written, so release restores nothing.
    owns_configuration: bool,
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct RecoveryRecord {
    pid: u32,
    process_start: Option<String>,
    configuration_path: String,
    managed_data_base64: String,
    original_data_base64: Option<String>,
    original_mode: Option<u32>,
    // Swift writes `createdAgentsDirectory` or `createdQwenDirectory`
    // depending on the lease kind; accept every spelling on read so a Rust
    // process can still recover a record the macOS app left behind.
    #[serde(alias = "createdQwenDirectory", alias = "createdDirectory")]
    created_agents_directory: bool,
}

impl WorkspaceLeases {
    /// Returns the lease key while a card holds it, or `None` when the
    /// workspace must stay untouched (user-managed entry, malformed file,
    /// symlink, living foreign lease).
    pub fn acquire(
        &self,
        kind: LeaseKind,
        workspace: &Path,
        helper: &Path,
        liveness: &dyn ProcessLiveness,
    ) -> Option<String> {
        let directory = workspace.join(kind.directory_name());
        let configuration = directory.join(kind.configuration_name());
        let recovery = directory.join(".paintade-mcp-lease.json");
        let key = configuration.display().to_string();

        let mut sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(session) = sessions.get_mut(&key) {
            session.count += 1;
            return Some(key);
        }
        if kind.requires_workspace_directory() && !workspace.is_dir() {
            return None;
        }
        if is_symlink(&directory)
            || (directory.exists() && !directory.is_dir())
            || !recover_stale(&configuration, &recovery, liveness)
        {
            return None;
        }
        let (original_data, original_mode) = if configuration.exists() {
            if is_symlink(&configuration) || !configuration.is_file() {
                return None;
            }
            let data = read_restricted(&configuration, 256 * 1024, false)?;
            (Some(data), file_mode(&configuration))
        } else {
            (None, None)
        };
        let mut root = match &original_data {
            Some(data) => match serde_json::from_slice::<Value>(data) {
                Ok(Value::Object(map)) => map,
                // A malformed user configuration is not ours to repair; a
                // silent replacement would be data loss.
                _ => return None,
            },
            None => Map::new(),
        };
        let mut servers = match root.remove("mcpServers") {
            Some(Value::Object(map)) => map,
            Some(_) => return None,
            None => Map::new(),
        };
        if let Some(existing) = servers.get("paintade").and_then(Value::as_object) {
            // Qwen parity: an entry that already invokes this exact helper is
            // adopted without rewriting — release then leaves it untouched.
            if kind.adopts_existing_entry() && entry_points_at_helper(existing, helper) {
                sessions.insert(
                    key.clone(),
                    LeaseSession {
                        count: 1,
                        configuration,
                        original_data: original_data.clone(),
                        original_mode,
                        managed_data: original_data.unwrap_or_default(),
                        created_directory: false,
                        recovery,
                        owns_configuration: false,
                    },
                );
                return Some(key);
            }
            // Any other existing entry is user-managed and must not be
            // overwritten or owned by this session.
            return None;
        }
        servers.insert("paintade".into(), kind.server_entry(helper));
        root.insert("mcpServers".into(), Value::Object(servers));
        if kind == LeaseKind::Qwen && root.get("$version").is_none() {
            root.insert("$version".into(), json!(4));
        }
        let managed_data = serde_json::to_vec_pretty(&Value::Object(root)).ok()?;

        let created_directory = !directory.exists();
        if fs::create_dir_all(&directory).is_err() {
            return None;
        }
        if created_directory && kind == LeaseKind::Qwen && !apply_mode(&directory, 0o700) {
            remove_if_empty(&Some(directory));
            return None;
        }
        let record = RecoveryRecord {
            pid: std::process::id(),
            process_start: liveness.current().map(|identity| identity.start),
            configuration_path: key.clone(),
            managed_data_base64: base64_encode(&managed_data),
            original_data_base64: original_data.as_ref().map(|data| base64_encode(data)),
            original_mode,
            created_agents_directory: created_directory,
        };
        let record_data = serde_json::to_vec(&record).ok()?;
        // Publish the record before the managed config: a crash between the
        // two writes is then recoverable by the next process.
        if !atomic_write_restricted(&record_data, &recovery) {
            remove_if_empty(&created_directory.then(|| directory.clone()));
            return None;
        }
        if !atomic_write_restricted(&managed_data, &configuration) {
            let _ = restore(
                original_data.as_deref(),
                original_mode,
                &configuration,
                created_directory,
                &recovery,
            );
            return None;
        }
        sessions.insert(
            key.clone(),
            LeaseSession {
                count: 1,
                configuration,
                original_data,
                original_mode,
                managed_data,
                created_directory,
                recovery,
                owns_configuration: true,
            },
        );
        Some(key)
    }

    pub fn release(&self, key: &str) {
        let mut sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        match sessions.get_mut(key) {
            Some(session) => {
                session.count = session.count.saturating_sub(1);
                if session.count > 0 {
                    return;
                }
            }
            None => return,
        }
        let Some(session) = sessions.remove(key) else {
            return;
        };
        drop(sessions);
        finish(session);
    }

    /// Drain every session — called on application exit so managed configs
    /// restore immediately instead of relying on next-launch stale recovery.
    pub fn release_all(&self) {
        let sessions: Vec<LeaseSession> = {
            let mut guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            guard.drain().map(|(_, session)| session).collect()
        };
        for session in sessions {
            finish(session);
        }
    }
}

fn finish(session: LeaseSession) {
    // An adopted entry was never written by us — release only drops the
    // refcount so the user's configuration stays exactly as found.
    if !session.owns_configuration {
        return;
    }
    // Never overwrite a configuration changed outside this lease.
    let current = read_restricted(&session.configuration, 256 * 1024, false);
    if current.as_deref() != Some(session.managed_data.as_slice()) {
        let _ = fs::remove_file(&session.recovery);
        return;
    }
    let _ = restore(
        session.original_data.as_deref(),
        session.original_mode,
        &session.configuration,
        session.created_directory,
        &session.recovery,
    );
}

/// Recovers only a record written by an earlier PaintADE process whose PID is
/// no longer alive and whose config still equals its recorded managed bytes.
/// Any user edit, foreign record or living process wins.
fn recover_stale(configuration: &Path, recovery: &Path, liveness: &dyn ProcessLiveness) -> bool {
    if !recovery.exists() {
        return true;
    }
    if is_symlink(recovery) {
        return false;
    }
    let Some(data) = read_restricted(recovery, 256 * 1024, false) else {
        return false;
    };
    let Ok(record) = serde_json::from_slice::<RecoveryRecord>(&data) else {
        return false;
    };
    if record.configuration_path != configuration.display().to_string() {
        return false;
    }
    let Some(managed_data) = base64_decode(&record.managed_data_base64) else {
        return false;
    };
    if is_symlink(configuration) {
        return false;
    }
    let alive = match &record.process_start {
        Some(start) => paintade_bridge::is_live(record.pid, start, liveness),
        None => liveness.start_of(record.pid).is_some(),
    };
    if alive {
        return false;
    }
    let original_data = record
        .original_data_base64
        .as_deref()
        .and_then(base64_decode);
    if read_restricted(configuration, 256 * 1024, false).as_deref() != Some(managed_data.as_slice())
    {
        // The configuration diverged from our managed bytes — a user edit
        // wins; only the stale record is ours to clear.
        let _ = fs::remove_file(recovery);
        if record.created_agents_directory {
            remove_if_empty(&configuration.parent().map(Path::to_path_buf));
        }
        return true;
    }
    restore(
        original_data.as_deref(),
        record.original_mode,
        configuration,
        record.created_agents_directory,
        recovery,
    )
}

fn restore(
    original_data: Option<&[u8]>,
    original_mode: Option<u32>,
    configuration: &Path,
    created_agents_directory: bool,
    recovery: &Path,
) -> bool {
    if let Some(data) = original_data {
        // Windows has no mode to capture, so a missing one is only a failure
        // where `file_mode` can report one.
        match original_mode {
            Some(mode) => {
                if !atomic_write_restricted(data, configuration) || !apply_mode(configuration, mode)
                {
                    return false;
                }
            }
            None if cfg!(unix) => return false,
            None => {
                if !atomic_write_restricted(data, configuration) {
                    return false;
                }
            }
        }
        let _ = fs::remove_file(recovery);
        return true;
    }
    if !configuration.exists() {
        let _ = fs::remove_file(recovery);
        if created_agents_directory {
            remove_if_empty(&configuration.parent().map(Path::to_path_buf));
        }
        return true;
    }
    if fs::remove_file(configuration).is_err() {
        return false;
    }
    let _ = fs::remove_file(recovery);
    if created_agents_directory {
        remove_if_empty(&configuration.parent().map(Path::to_path_buf));
    }
    true
}

fn remove_if_empty(directory: &Option<PathBuf>) {
    let Some(directory) = directory else {
        return;
    };
    if fs::read_dir(directory)
        .map(|mut entries| entries.next().is_none())
        .unwrap_or(false)
    {
        let _ = fs::remove_dir(directory);
    }
}

fn file_mode(path: &Path) -> Option<u32> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::metadata(path)
            .ok()
            .map(|meta| meta.permissions().mode() & 0o7777)
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        None
    }
}

fn apply_mode(path: &Path, mode: u32) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(mode)).is_ok()
    }
    #[cfg(not(unix))]
    {
        let _ = (path, mode);
        true
    }
}

fn base64_encode(data: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let b = [
            chunk[0],
            *chunk.get(1).unwrap_or(&0),
            *chunk.get(2).unwrap_or(&0),
        ];
        let n = ((b[0] as u32) << 16) | ((b[1] as u32) << 8) | b[2] as u32;
        out.push(ALPHABET[(n >> 18) as usize & 0x3F] as char);
        out.push(ALPHABET[(n >> 12) as usize & 0x3F] as char);
        out.push(if chunk.len() > 1 {
            ALPHABET[(n >> 6) as usize & 0x3F] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            ALPHABET[n as usize & 0x3F] as char
        } else {
            '='
        });
    }
    out
}

fn base64_decode(text: &str) -> Option<Vec<u8>> {
    let bytes = text.as_bytes();
    if !bytes.len().is_multiple_of(4) {
        return None;
    }
    let mut values = Vec::with_capacity(bytes.len());
    for &byte in bytes {
        let value = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a' + 26,
            b'0'..=b'9' => byte - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            b'=' => 64,
            _ => return None,
        };
        values.push(value);
    }
    let mut out = Vec::with_capacity(bytes.len() / 4 * 3);
    for quad in values.chunks(4) {
        if quad[0] == 64 || quad[1] == 64 {
            return None;
        }
        let n = ((quad[0] as u32) << 18)
            | ((quad[1] as u32) << 12)
            | (if quad[2] == 64 {
                0
            } else {
                (quad[2] as u32) << 6
            })
            | (if quad[3] == 64 { 0 } else { quad[3] as u32 });
        out.push((n >> 16) as u8);
        if quad[2] != 64 {
            out.push((n >> 8) as u8);
        }
        if quad[3] != 64 {
            out.push(n as u8);
        }
        if quad[2] == 64 && quad[3] != 64 {
            return None;
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use paintade_bridge::FakeLiveness;

    fn helper() -> PathBuf {
        // A real file so `fs::canonicalize` in `paths_match` resolves both
        // sides identically.
        let directory = tempfile::tempdir().expect("helper dir");
        let path = directory.path().join("paintade-mcp");
        fs::write(&path, b"#!/bin/sh\n").expect("helper stub");
        let leaked = path.canonicalize().unwrap();
        std::mem::forget(directory);
        leaked
    }

    /// A quoted JSON string literal for a path — Windows separators would
    /// otherwise read as escape sequences inside handwritten config fixtures.
    fn json_path(path: &Path) -> String {
        serde_json::to_string(&path.display().to_string()).expect("json path")
    }

    fn dead_liveness() -> FakeLiveness {
        // A record pinned to this fake pid is "alive" only while the same
        // fake answers — a different fake reads it as dead.
        FakeLiveness {
            pid: 4242,
            start: "fake-start".into(),
        }
    }

    #[test]
    fn codex_args_register_server_and_skip_update_prompt() {
        let helper = helper();
        let env_file = Path::new("/bridge/mcp-env/agent-1");
        let args = session_args("codex", &helper, Path::new("/unused"), env_file).expect("args");
        // Structured argv: each `-c` carries one intact TOML expression.
        assert_eq!(args.len(), 6);
        assert_eq!(
            args[1],
            format!(
                "mcp_servers.paintade.command = \"{}\"",
                toml_escape(&helper.display().to_string())
            )
        );
        // The card identity reaches the stdio server through the restricted
        // env file — Codex env forwarding is not reliable across its config
        // paths, and only the non-secret path may appear in argv.
        assert_eq!(
            args[3],
            format!(
                "mcp_servers.paintade.args = [\"--env-file\", \"{}\"]",
                toml_escape(&env_file.display().to_string())
            )
        );
        assert_eq!(args[5], "check_for_update_on_startup = false");
    }

    #[test]
    fn toml_escape_doubles_backslashes_for_windows_paths() {
        assert_eq!(
            toml_escape(r"C:\PaintADE\bin\paintade-mcp.exe"),
            r"C:\\PaintADE\\bin\\paintade-mcp.exe"
        );
        assert_eq!(toml_escape("say \"hi\""), "say \\\"hi\\\"");
        assert_eq!(toml_escape("plain"), "plain");
    }

    #[test]
    fn claude_args_write_restricted_config() {
        let helper = helper();
        let root = tempfile::tempdir().expect("root");
        let env_file = Path::new("/bridge/mcp-env/agent-1");
        let args = session_args("claude", &helper, root.path(), env_file).expect("args");
        let config = root.path().join("mcp").join("claude-session-agent-1.json");
        assert_eq!(
            args,
            vec!["--mcp-config".to_string(), config.display().to_string()]
        );
        let document: Value =
            serde_json::from_slice(&fs::read(&config).expect("config")).expect("json");
        assert_eq!(
            document["mcpServers"]["paintade"]["command"],
            Value::String(helper.display().to_string())
        );
        assert_eq!(
            document["mcpServers"]["paintade"]["args"],
            json!(["--env-file", env_file.display().to_string()])
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(&config).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
    }

    #[test]
    fn claude_session_configs_are_per_card() {
        let helper = helper();
        let root = tempfile::tempdir().expect("root");
        let mcp_dir = root.path().join("mcp");
        fs::create_dir_all(&mcp_dir).unwrap();
        // A leftover from the shared-file implementation must be retired.
        let legacy = mcp_dir.join("claude-session.json");
        fs::write(&legacy, b"{}").unwrap();

        let first_env = Path::new("/bridge/mcp-env/agent-1");
        let second_env = Path::new("/bridge/mcp-env/agent-2");
        let first = session_args("claude", &helper, root.path(), first_env).expect("args");
        let second = session_args("claude", &helper, root.path(), second_env).expect("args");

        // Each card gets its own --mcp-config target, so a second spawn can
        // never overwrite the env-file path the first card's CLI will read.
        assert_ne!(first[1], second[1]);
        assert!(first[1].ends_with("claude-session-agent-1.json"));
        assert!(second[1].ends_with("claude-session-agent-2.json"));

        let first_doc: Value =
            serde_json::from_slice(&fs::read(&first[1]).expect("config")).expect("json");
        assert_eq!(
            first_doc["mcpServers"]["paintade"]["args"],
            json!(["--env-file", first_env.display().to_string()])
        );
        let second_doc: Value =
            serde_json::from_slice(&fs::read(&second[1]).expect("config")).expect("json");
        assert_eq!(
            second_doc["mcpServers"]["paintade"]["args"],
            json!(["--env-file", second_env.display().to_string()])
        );
        assert!(!legacy.exists());
    }

    #[test]
    fn remove_card_files_drops_env_and_session_config() {
        let helper = helper();
        let root = tempfile::tempdir().expect("root");
        let agent_id = "agent-1";
        let env = env_file(root.path(), agent_id);
        write_env_file(
            &env,
            &[("PAINTADE_AGENT_ID".to_string(), agent_id.to_string())],
        );
        let args = session_args("claude", &helper, root.path(), &env).expect("args");
        assert!(env.is_file() && Path::new(&args[1]).is_file());

        remove_card_files(root.path(), agent_id);
        assert!(!env.exists() && !Path::new(&args[1]).exists());
    }

    #[test]
    fn other_providers_get_no_session_args() {
        let helper = helper();
        let env_file = Path::new("/bridge/mcp-env/agent-1");
        for provider in ["terminal", "grok", "opencode", "gemini", "qwen"] {
            assert!(session_args(provider, &helper, Path::new("/unused"), env_file).is_none());
        }
    }

    #[test]
    fn helper_probe_requires_exact_command() {
        let helper = helper();
        let root = tempfile::tempdir().expect("root");
        let config = root.path().join("config.json");

        fs::write(
            &config,
            format!(
                r#"{{"mcpServers": {{"paintade": {{"command": {}, "args": []}}}}}}"#,
                json_path(&helper)
            ),
        )
        .unwrap();
        assert!(config_points_at_helper(&config, &helper));

        // argv-array form (opencode schema).
        fs::write(
            &config,
            format!(
                r#"{{"mcp": {{"paintade": {{"command": [{}]}}}}}}"#,
                json_path(&helper)
            ),
        )
        .unwrap();
        assert!(config_points_at_helper(&config, &helper));

        // A foreign command string is not a peer channel.
        fs::write(
            &config,
            r#"{"mcpServers": {"paintade": {"command": "/usr/bin/false"}}}"#,
        )
        .unwrap();
        assert!(!config_points_at_helper(&config, &helper));

        // An unrelated key named paintade without command must not match.
        fs::write(&config, r#"{"notes": {"paintade": "hello"}}"#).unwrap();
        assert!(!config_points_at_helper(&config, &helper));
    }

    #[test]
    fn jsonc_parser_strips_comments_and_trailing_commas() {
        let source = br#"{
            // line comment
            "mcp": {
                "paintade": {
                    "command": "/x/paintade-mcp", /* block */
                    "note": "http://keeps-slashes",
                },
            },
        }"#;
        let value = parse_jsonc(source).expect("jsonc parses");
        assert_eq!(
            value["mcp"]["paintade"]["note"],
            Value::String("http://keeps-slashes".into())
        );
        assert!(parse_jsonc(b"{ \"a\": 1,,, }").is_none());
    }

    #[test]
    fn gemini_lease_installs_and_restores_workspace_config() {
        let helper = helper();
        let workspace = tempfile::tempdir().expect("workspace");
        let leases = WorkspaceLeases::default();
        let liveness = dead_liveness();

        let key = leases
            .acquire(LeaseKind::Gemini, workspace.path(), &helper, &liveness)
            .expect("lease");
        let config = workspace.path().join(".agents/mcp_config.json");
        let recovery = workspace.path().join(".agents/.paintade-mcp-lease.json");
        let document: Value =
            serde_json::from_slice(&fs::read(&config).expect("config")).expect("json");
        assert_eq!(
            document["mcpServers"]["paintade"]["command"],
            Value::String(helper.display().to_string())
        );
        assert_eq!(
            document["mcpServers"]["paintade"]["env"]["PAINTADE_MCP_REQUIRE_AGENT_TOKEN"],
            Value::String("1".into())
        );
        assert!(recovery.exists());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(&config).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }

        // A second card refcounts without rewriting.
        let managed = fs::read(&config).unwrap();
        let second = leases
            .acquire(LeaseKind::Gemini, workspace.path(), &helper, &liveness)
            .expect("second lease");
        assert_eq!(fs::read(&config).unwrap(), managed);
        leases.release(&second);
        assert_eq!(fs::read(&config).unwrap(), managed, "lease survives");

        // Last release removes the PaintADE-created file and directory.
        leases.release(&key);
        assert!(!config.exists());
        assert!(!recovery.exists());
        assert!(!workspace.path().join(".agents").exists());
    }

    #[test]
    fn gemini_lease_restores_user_config_byte_exact() {
        let helper = helper();
        let workspace = tempfile::tempdir().expect("workspace");
        let agents = workspace.path().join(".agents");
        fs::create_dir(&agents).unwrap();
        let config = agents.join("mcp_config.json");
        let original = br#"{"mcpServers": {"other": {"command": "/usr/bin/other"}}}"#;
        fs::write(&config, original).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&config, fs::Permissions::from_mode(0o644)).unwrap();
        }

        let leases = WorkspaceLeases::default();
        let key = leases
            .acquire(
                LeaseKind::Gemini,
                workspace.path(),
                &helper,
                &dead_liveness(),
            )
            .expect("lease");
        let managed: Value =
            serde_json::from_slice(&fs::read(&config).unwrap()).expect("managed json");
        assert!(managed["mcpServers"]["other"].is_object());
        assert!(managed["mcpServers"]["paintade"].is_object());

        leases.release(&key);
        assert_eq!(fs::read(&config).unwrap(), original);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(&config).unwrap().permissions().mode() & 0o777,
                0o644,
                "original mode restored"
            );
        }
        assert!(workspace.path().join(".agents").exists());
    }

    #[test]
    fn user_edit_during_lease_wins() {
        let helper = helper();
        let workspace = tempfile::tempdir().expect("workspace");
        let leases = WorkspaceLeases::default();
        let key = leases
            .acquire(
                LeaseKind::Gemini,
                workspace.path(),
                &helper,
                &dead_liveness(),
            )
            .expect("lease");
        let config = workspace.path().join(".agents/mcp_config.json");
        let edited = br#"{"mcpServers": {"paintade": {"command": "/user/edit"}}}"#;
        fs::write(&config, edited).unwrap();
        leases.release(&key);
        assert_eq!(
            fs::read(&config).unwrap(),
            edited.as_slice(),
            "user edit survives"
        );
    }

    #[test]
    fn existing_paintade_entry_blocks_gemini_but_qwen_adopts() {
        let helper = helper();
        let workspace = tempfile::tempdir().expect("workspace");
        let liveness = dead_liveness();

        // Gemini refuses any existing paintade key.
        let agents = workspace.path().join(".agents");
        fs::create_dir(&agents).unwrap();
        let config = agents.join("mcp_config.json");
        let foreign = format!(
            r#"{{"mcpServers": {{"paintade": {{"command": {}}}}}}}"#,
            json_path(&helper)
        );
        fs::write(&config, &foreign).unwrap();
        let leases = WorkspaceLeases::default();
        assert!(leases
            .acquire(LeaseKind::Gemini, workspace.path(), &helper, &liveness)
            .is_none());
        assert_eq!(fs::read(&config).unwrap(), foreign.as_bytes());

        // Qwen adopts an entry already pointing at this helper and leaves it
        // untouched on release.
        let qwen_dir = workspace.path().join(".qwen");
        fs::create_dir(&qwen_dir).unwrap();
        let settings = qwen_dir.join("settings.json");
        let user_config = format!(
            r#"{{"mcpServers": {{"paintade": {{"command": {}}}, "mine": {{}}}}}}"#,
            json_path(&helper)
        );
        fs::write(&settings, &user_config).unwrap();
        let key = leases
            .acquire(LeaseKind::Qwen, workspace.path(), &helper, &liveness)
            .expect("adopted lease");
        assert_eq!(
            fs::read(&settings).unwrap(),
            user_config.as_bytes(),
            "no rewrite"
        );
        assert!(!qwen_dir.join(".paintade-mcp-lease.json").exists());
        leases.release(&key);
        assert_eq!(
            fs::read(&settings).unwrap(),
            user_config.as_bytes(),
            "adopt survives"
        );

        // A foreign paintade command is never adopted or overwritten.
        fs::write(
            &settings,
            r#"{"mcpServers": {"paintade": {"command": "/usr/bin/evil"}}}"#,
        )
        .unwrap();
        assert!(leases
            .acquire(LeaseKind::Qwen, workspace.path(), &helper, &liveness)
            .is_none());
    }

    #[test]
    fn devin_lease_installs_project_config_and_refuses_user_entry() {
        let helper = helper();
        let workspace = tempfile::tempdir().expect("workspace");
        let liveness = dead_liveness();
        let leases = WorkspaceLeases::default();

        // Fresh workspace: `.devin/mcp_config.json` appears with the
        // managed `paintade` server and disappears on release.
        let key = leases
            .acquire(LeaseKind::Devin, workspace.path(), &helper, &liveness)
            .expect("lease");
        let config = workspace.path().join(".devin/mcp_config.json");
        let document: Value =
            serde_json::from_slice(&fs::read(&config).expect("config")).expect("json");
        assert_eq!(
            document["mcpServers"]["paintade"]["command"],
            Value::String(helper.display().to_string())
        );
        assert_eq!(
            document["mcpServers"]["paintade"]["env"]["PAINTADE_MCP_REQUIRE_AGENT_TOKEN"],
            Value::String("1".into())
        );
        leases.release(&key);
        assert!(!config.exists());
        assert!(!workspace.path().join(".devin").exists());

        // An existing user `paintade` entry is never adopted or overwritten.
        let devin_dir = workspace.path().join(".devin");
        fs::create_dir(&devin_dir).unwrap();
        let foreign = format!(
            r#"{{"mcpServers": {{"paintade": {{"command": {}}}}}}}"#,
            json_path(&helper)
        );
        fs::write(&config, &foreign).unwrap();
        assert!(leases
            .acquire(LeaseKind::Devin, workspace.path(), &helper, &liveness)
            .is_none());
        assert_eq!(fs::read(&config).unwrap(), foreign.as_bytes());
    }

    #[test]
    fn qwen_lease_sets_version_and_trust() {
        let helper = helper();
        let workspace = tempfile::tempdir().expect("workspace");
        let leases = WorkspaceLeases::default();
        let key = leases
            .acquire(LeaseKind::Qwen, workspace.path(), &helper, &dead_liveness())
            .expect("lease");
        let settings = workspace.path().join(".qwen/settings.json");
        let document: Value = serde_json::from_slice(&fs::read(&settings).unwrap()).expect("json");
        assert_eq!(document["$version"], json!(4));
        assert_eq!(
            document["mcpServers"]["paintade"]["trust"],
            Value::Bool(true)
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(workspace.path().join(".qwen"))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o700
            );
        }
        leases.release(&key);
        assert!(!workspace.path().join(".qwen").exists());
    }

    #[test]
    fn qwen_lease_requires_real_workspace_directory() {
        let helper = helper();
        let root = tempfile::tempdir().expect("root");
        let missing = root.path().join("no-such-workspace");
        let leases = WorkspaceLeases::default();
        assert!(leases
            .acquire(LeaseKind::Qwen, &missing, &helper, &dead_liveness())
            .is_none());
        assert!(!missing.exists());
    }

    #[test]
    fn stale_record_recovers_only_when_process_is_dead() {
        let helper = helper();
        let workspace = tempfile::tempdir().expect("workspace");

        // First process acquires and "crashes" — files stay on disk.
        let first = WorkspaceLeases::default();
        let crashed = dead_liveness();
        first
            .acquire(LeaseKind::Gemini, workspace.path(), &helper, &crashed)
            .expect("lease");
        let config = workspace.path().join(".agents/mcp_config.json");
        let crashed_managed = fs::read(&config).unwrap();
        drop(first); // sessions map gone; files remain — a crash.

        // Next process sees a dead-pid record and recovers before acquiring.
        let second = WorkspaceLeases::default();
        let next = FakeLiveness {
            pid: 9999,
            start: "next-start".into(),
        };
        let key = second
            .acquire(LeaseKind::Gemini, workspace.path(), &helper, &next)
            .expect("recovered lease");
        // The new lease rewrote the file (new lease-id marker).
        assert_ne!(fs::read(&config).unwrap(), crashed_managed);
        second.release(&key);
        assert!(!config.exists());

        // A record pinned to a *living* process blocks acquisition — with
        // SystemLiveness the record stores this test's real pid + start, so
        // the next registry must see it as alive and refuse.
        let system = paintade_bridge::SystemLiveness;
        let third = WorkspaceLeases::default();
        third
            .acquire(LeaseKind::Gemini, workspace.path(), &helper, &system)
            .expect("lease");
        drop(third);
        let fourth = WorkspaceLeases::default();
        assert!(fourth
            .acquire(LeaseKind::Gemini, workspace.path(), &helper, &system)
            .is_none());
    }

    #[test]
    fn malformed_user_config_is_untouched() {
        let helper = helper();
        let workspace = tempfile::tempdir().expect("workspace");
        let agents = workspace.path().join(".agents");
        fs::create_dir(&agents).unwrap();
        let config = agents.join("mcp_config.json");
        fs::write(&config, b"not json").unwrap();
        let leases = WorkspaceLeases::default();
        assert!(leases
            .acquire(
                LeaseKind::Gemini,
                workspace.path(),
                &helper,
                &dead_liveness()
            )
            .is_none());
        assert_eq!(fs::read(&config).unwrap(), b"not json".as_slice());
    }
}
