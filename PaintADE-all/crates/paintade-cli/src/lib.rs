//! Argv/JSON compatible rewrite of `PaintADE-mac/Tools/paintade`.

use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::thread;
use std::time::Duration;

use paintade_bridge::{
    decode_response, encode_request, is_live, read_restricted, read_session_file, write_restricted,
    ProcessLiveness, Request, SystemLiveness, MAXIMUM_RESPONSE_BYTES, REQUEST_SUFFIX,
    RESPONSE_SUFFIX,
};
use paintade_core::{HostOs, PathResolver};

pub const EXIT_OK: i32 = 0;
pub const EXIT_APP: i32 = 1;
pub const EXIT_USAGE: i32 = 2;
pub const EXIT_TIMEOUT: i32 = 124;
pub const DEFAULT_TIMEOUT_SECS: u64 = 30;
pub const BRIDGE_TIMEOUT_ENV: &str = "PAINTADE_BRIDGE_TIMEOUT_SECONDS";
pub const AGENT_TOKEN_ENV: &str = "PAINTADE_AGENT_TOKEN";
pub const TOKEN_ENV: &str = "PAINTADE_TOKEN";
pub const AGENT_ID_ENV: &str = "PAINTADE_AGENT_ID";
pub const SESSION_PID_ENV: &str = "PAINTADE_SESSION_PID";
pub const SESSION_START_ENV: &str = "PAINTADE_SESSION_START";

pub const USAGE: &str = "\
PaintADE control client

Current peer collaboration (product path):
  paintade agents
  paintade peer_spawn <provider> [name] [--task \"<first message>\"] [--worktree]
  paintade peer_send <agent-id|name> \"<message>\" [--thread <id>] [--reply-to <id>]
  paintade peer_inbox [--limit <n>]
  paintade peer_get <message-id>
  paintade peer_complete <message-id> <processing|complete|failed> [\"<error>\"]
  paintade memory_write <shared|thread|agent> <key> \"<value>\" [--scope-id <id>]
  paintade memory_read [--scope <scope>] [--scope-id <id>] [--key <key>] [--limit <n>]
  paintade memory_search \"<query>\" [--scope <scope>] [--limit <n>]

User shell note: `peer_inbox` is a non-consuming workspace message dump. It
does not move an agent's inbox cursor. Provider-agent calls use the unread,
consuming inbox pull for the addressed agent.

Explicit Board compatibility only (not the peer/MCP product path):
  paintade spawn <provider> <name> [--task \"<assignment>\"]
  paintade assign <name|id> \"<assignment>\" | --cancel
  paintade result <done|blocked|failed> <assignment-id> \"<text>\"
  paintade collect <name|id>
  paintade board

Workspace:
  paintade browser [https-url]
  paintade preview [https-url] [--path <relative.html>] [--title <label>]
  paintade focus <agent-id|name>

Flags:
  --task \"<text>\"       First message/assignment for spawn
  --thread <id>         Peer conversation id
  --reply-to <id>       Peer reply id
  --path <file>         Relative HTML preview path
  --title <label>       Browser/preview label
  --limit <n>           Result limit
  --scope <scope>       Memory scope
  --scope-id <id>       Memory scope id
  --key <key>           Memory key
  --cancel              With assign: clear the Board assignment
  --worktree            With peer_spawn: run the agent in an isolated git
                        worktree on branch paintade/<callsign>
  --json                Print the complete response envelope

The Claim, Heavy Run, and legacy Orchestrator commands are removed. Use
`peer_*` for current collaboration; Board commands remain explicit
compatibility for legacy Board data and workflows.
";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedCall {
    pub command: String,
    pub args: BTreeMap<String, String>,
    pub json: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Parsed {
    Help,
    Call(ParsedCall),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ParseError {
    Usage(String),
}

pub fn bridge_timeout_seconds(raw: Option<&str>) -> u64 {
    let Some(raw) = raw else {
        return DEFAULT_TIMEOUT_SECS;
    };
    if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return DEFAULT_TIMEOUT_SECS;
    }
    match raw.parse::<u64>() {
        Ok(value) if (1..=120).contains(&value) => value,
        _ => DEFAULT_TIMEOUT_SECS,
    }
}

pub fn resolve_bridge_dir(os: HostOs, env: &[(String, String)]) -> PathBuf {
    let map = env.iter().cloned().collect();
    PathResolver::from_env_map(os, map).bridge_dir()
}

pub fn resolve_bridge_dir_from_process() -> PathBuf {
    PathResolver::from_process().bridge_dir()
}

pub fn parse_args(argv: &[String]) -> Result<Parsed, ParseError> {
    let mut json = false;
    let mut preview_path = String::new();
    let mut preview_title = String::new();
    let mut task = String::new();
    let mut cancel = false;
    let mut worktree = false;
    let mut thread = String::new();
    let mut reply_to = String::new();
    let mut limit = String::new();
    let mut scope = String::new();
    let mut scope_id = String::new();
    let mut key = String::new();
    let mut positional: Vec<String> = Vec::new();

    let mut i = 0;
    while i < argv.len() {
        let arg = &argv[i];
        match arg.as_str() {
            "--" => {
                positional.extend(argv[i + 1..].iter().cloned());
                break;
            }
            "--json" => json = true,
            "--cancel" => cancel = true,
            "--worktree" => worktree = true,
            "--task" | "--path" | "--title" | "--thread" | "--reply-to" | "--limit" | "--scope"
            | "--scope-id" | "--key" => {
                if i + 1 >= argv.len() {
                    return Err(ParseError::Usage(format!("{arg} requires a value.")));
                }
                i += 1;
                let value = argv[i].clone();
                match arg.as_str() {
                    "--task" => task = value,
                    "--path" => preview_path = value,
                    "--title" => preview_title = value,
                    "--thread" => thread = value,
                    "--reply-to" => reply_to = value,
                    "--limit" => limit = value,
                    "--scope" => scope = value,
                    "--scope-id" => scope_id = value,
                    "--key" => key = value,
                    _ => {}
                }
            }
            _ => positional.push(arg.clone()),
        }
        i += 1;
    }

    let command = if positional.is_empty() {
        "help".to_string()
    } else {
        positional.remove(0)
    };

    match command.as_str() {
        "help" | "-h" | "--help" => Ok(Parsed::Help),
        "agents" => {
            require_empty(&positional, "agents")?;
            Ok(call("agents", BTreeMap::new(), json))
        }
        "peer_spawn" => {
            if positional.is_empty() {
                return Err(usage());
            }
            let provider = positional.remove(0);
            let name = if !positional.is_empty() && !positional[0].starts_with("--") {
                Some(positional.remove(0))
            } else {
                None
            };
            require_empty(&positional, "peer_spawn")?;
            Ok(call(
                "peer_spawn",
                args_object(&[
                    ("provider", Some(provider)),
                    ("name", name),
                    ("task", nonempty(task)),
                    ("conversation_id", nonempty(thread)),
                    ("worktree", worktree.then(|| "true".to_string())),
                ]),
                json,
            ))
        }
        "peer_send" => {
            if positional.len() < 2 {
                return Err(usage());
            }
            let to = positional.remove(0);
            let text = positional.join(" ");
            Ok(call(
                "peer_send",
                args_object(&[
                    ("to", Some(to)),
                    ("text", Some(text)),
                    ("conversation_id", nonempty(thread)),
                    ("reply_to", nonempty(reply_to)),
                ]),
                json,
            ))
        }
        "peer_inbox" => {
            if !positional.is_empty() {
                return Err(ParseError::Usage(
                    "paintade peer_inbox takes no positional arguments.".into(),
                ));
            }
            Ok(call(
                "peer_inbox",
                args_object(&[("limit", nonempty(limit))]),
                json,
            ))
        }
        "peer_get" => {
            if positional.len() != 1 {
                return Err(usage());
            }
            Ok(call(
                "peer_get",
                args_object(&[("id", Some(positional.remove(0)))]),
                json,
            ))
        }
        "peer_complete" => {
            if positional.len() < 2 {
                return Err(usage());
            }
            let id = positional.remove(0);
            let status = positional.remove(0);
            let error = positional.join(" ");
            Ok(call(
                "peer_complete",
                args_object(&[
                    ("id", Some(id)),
                    ("status", Some(status)),
                    ("error", nonempty(error)),
                ]),
                json,
            ))
        }
        "memory_write" => {
            if positional.len() < 3 {
                return Err(usage());
            }
            let mem_scope = positional.remove(0);
            let mem_key = positional.remove(0);
            let value = positional.join(" ");
            Ok(call(
                "memory_write",
                args_object(&[
                    ("scope", Some(mem_scope)),
                    ("scope_id", nonempty(scope_id)),
                    ("key", Some(mem_key)),
                    ("value", Some(value)),
                ]),
                json,
            ))
        }
        "memory_read" => {
            if !positional.is_empty() {
                return Err(ParseError::Usage(
                    "paintade memory_read takes no positional arguments.".into(),
                ));
            }
            Ok(call(
                "memory_read",
                args_object(&[
                    ("scope", nonempty(scope)),
                    ("scope_id", nonempty(scope_id)),
                    ("key", nonempty(key)),
                    ("limit", nonempty(limit)),
                ]),
                json,
            ))
        }
        "memory_search" => {
            if positional.len() != 1 {
                return Err(usage());
            }
            Ok(call(
                "memory_search",
                args_object(&[
                    ("query", Some(positional.remove(0))),
                    ("scope", nonempty(scope)),
                    ("limit", nonempty(limit)),
                ]),
                json,
            ))
        }
        "spawn" => {
            if positional.len() < 2 {
                return Err(usage());
            }
            let provider = positional.remove(0);
            let name = positional.remove(0);
            if !positional.is_empty() {
                task = positional.join(" ");
            }
            Ok(call(
                "spawn",
                args_object(&[
                    ("provider", Some(provider)),
                    ("name", Some(name)),
                    ("task", nonempty(task)),
                ]),
                json,
            ))
        }
        "assign" => {
            if positional.is_empty() {
                return Err(usage());
            }
            let to = positional.remove(0);
            if cancel {
                if !positional.is_empty() {
                    return Err(ParseError::Usage("assign --cancel takes no text.".into()));
                }
                Ok(call(
                    "assign",
                    args_object(&[("to", Some(to)), ("cancel", Some("1".into()))]),
                    json,
                ))
            } else {
                if positional.is_empty() {
                    return Err(ParseError::Usage(
                        "paintade assign <name|id> \"<assignment>\" or --cancel".into(),
                    ));
                }
                Ok(call(
                    "assign",
                    args_object(&[("to", Some(to)), ("text", Some(positional.join(" ")))]),
                    json,
                ))
            }
        }
        "result" => {
            if positional.len() < 3 {
                return Err(usage());
            }
            let status = positional.remove(0);
            let assignment_id = positional.remove(0);
            Ok(call(
                "result",
                args_object(&[
                    ("status", Some(status)),
                    ("assignmentId", Some(assignment_id)),
                    ("text", Some(positional.join(" "))),
                ]),
                json,
            ))
        }
        "collect" => {
            if positional.len() != 1 {
                return Err(usage());
            }
            Ok(call(
                "collect",
                args_object(&[("name", Some(positional.remove(0)))]),
                json,
            ))
        }
        "board" => {
            require_empty(&positional, "board")?;
            Ok(call("board", BTreeMap::new(), json))
        }
        "browser" => {
            let url = if positional.is_empty() {
                None
            } else {
                Some(positional.remove(0))
            };
            require_empty(&positional, "browser")?;
            Ok(call(
                "browser",
                args_object(&[("url", url), ("title", nonempty(preview_title))]),
                json,
            ))
        }
        "preview" => {
            if !preview_path.is_empty() {
                if !positional.is_empty() {
                    return Err(ParseError::Usage(
                        "preview with --path cannot include an additional URL.".into(),
                    ));
                }
                Ok(call(
                    "preview",
                    args_object(&[
                        ("url", None),
                        ("path", nonempty(preview_path)),
                        ("title", nonempty(preview_title)),
                    ]),
                    json,
                ))
            } else {
                if positional.len() > 1 {
                    return Err(ParseError::Usage("preview accepts at most one URL.".into()));
                }
                let url = positional.pop();
                Ok(call(
                    "preview",
                    args_object(&[
                        ("url", url),
                        ("path", nonempty(preview_path)),
                        ("title", nonempty(preview_title)),
                    ]),
                    json,
                ))
            }
        }
        "focus" => {
            if positional.len() != 1 {
                return Err(usage());
            }
            Ok(call(
                "focus",
                args_object(&[("name", Some(positional.remove(0)))]),
                json,
            ))
        }
        other => Err(ParseError::Usage(format!(
            "Unknown PaintADE command: {other}"
        ))),
    }
}

fn usage() -> ParseError {
    ParseError::Usage(USAGE.trim_end().to_string())
}

fn require_empty(positional: &[String], command: &str) -> Result<(), ParseError> {
    if positional.is_empty() {
        Ok(())
    } else {
        Err(ParseError::Usage(format!(
            "paintade {command} takes no extra arguments."
        )))
    }
}

fn nonempty(value: String) -> Option<String> {
    if value.is_empty() {
        None
    } else {
        Some(value)
    }
}

fn args_object(pairs: &[(&str, Option<String>)]) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (key, value) in pairs {
        if let Some(value) = value {
            if !value.is_empty() {
                out.insert((*key).to_string(), value.clone());
            }
        }
    }
    out
}

fn call(command: &str, args: BTreeMap<String, String>, json: bool) -> Parsed {
    Parsed::Call(ParsedCall {
        command: command.to_string(),
        args,
        json,
    })
}

#[derive(Debug)]
pub enum AuthError {
    AgentWithoutToken,
    StaleAgent,
    StaleUser,
    NotRunning,
}

impl AuthError {
    pub fn message(&self) -> &'static str {
        match self {
            Self::AgentWithoutToken => {
                "Agent context has no token — PAINTADE_TOKEN is missing in the PTY. User rights are not used."
            }
            Self::StaleAgent => "The PaintADE agent session is stale or ended.",
            Self::StaleUser => "Found an orphaned PaintADE session (the app ended or crashed).",
            Self::NotRunning => "PaintADE is not running (no bridge session found).",
        }
    }
}

pub struct EnvAuth {
    pub agent_token: Option<String>,
    pub token: Option<String>,
    pub agent_id: Option<String>,
    pub session_pid: Option<String>,
    pub session_start: Option<String>,
}

impl EnvAuth {
    pub fn from_process() -> Self {
        Self {
            agent_token: nonempty_env(AGENT_TOKEN_ENV),
            token: nonempty_env(TOKEN_ENV),
            agent_id: nonempty_env(AGENT_ID_ENV),
            session_pid: nonempty_env(SESSION_PID_ENV),
            session_start: nonempty_env(SESSION_START_ENV),
        }
    }
}

fn nonempty_env(key: &str) -> Option<String> {
    env::var(key).ok().filter(|value| !value.is_empty())
}

pub fn read_token(
    auth: &EnvAuth,
    bridge_dir: &Path,
    liveness: &dyn ProcessLiveness,
) -> Result<String, AuthError> {
    if auth.agent_token.is_some() || auth.token.is_some() {
        if !agent_session_is_live(auth, liveness) {
            return Err(AuthError::StaleAgent);
        }
        if let Some(token) = &auth.agent_token {
            return Ok(token.clone());
        }
        return Ok(auth.token.clone().unwrap());
    }
    if auth.agent_id.is_some() {
        return Err(AuthError::AgentWithoutToken);
    }
    // The bridge's restricted reader refuses symlinks and caps the read —
    // session.json follows the same file discipline as request artifacts.
    let session = read_session_file(bridge_dir).ok_or(AuthError::NotRunning)?;
    if !is_live(session.pid, &session.start, liveness) {
        return Err(AuthError::StaleUser);
    }
    if session.token.is_empty() {
        return Err(AuthError::NotRunning);
    }
    Ok(session.token)
}

fn agent_session_is_live(auth: &EnvAuth, liveness: &dyn ProcessLiveness) -> bool {
    let Some(pid_raw) = &auth.session_pid else {
        return false;
    };
    if pid_raw.is_empty() || !pid_raw.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    let Ok(pid) = pid_raw.parse::<u32>() else {
        return false;
    };
    let Some(start) = &auth.session_start else {
        return false;
    };
    if start.is_empty() {
        return false;
    }
    is_live(pid, start, liveness)
}

pub fn request_id() -> String {
    uuid::Uuid::new_v4().to_string()
}

pub fn apply_umask() {
    #[cfg(unix)]
    unsafe {
        libc::umask(0o077);
    }
}

pub fn bridge_call(
    bridge_dir: &Path,
    call: &ParsedCall,
    token: &str,
    agent_id: Option<&str>,
    timeout: Duration,
    stdout: &mut dyn Write,
    stderr: &mut dyn Write,
) -> i32 {
    let inbox = bridge_dir.join("inbox");
    let outbox = bridge_dir.join("outbox");
    if fs::create_dir_all(&inbox).is_err() || fs::create_dir_all(&outbox).is_err() {
        let _ = writeln!(stderr, "PaintADE is not running (no bridge session found).");
        return EXIT_APP;
    }
    let id = request_id();
    let req_path = inbox.join(format!("{id}{REQUEST_SUFFIX}"));
    let res_path = outbox.join(format!("{id}{RESPONSE_SUFFIX}"));
    let tmp = inbox.join(format!("{id}{REQUEST_SUFFIX}.tmp-{}", std::process::id()));
    let request = Request {
        id: id.clone(),
        token: token.to_string(),
        agent_id: agent_id
            .map(str::to_string)
            .filter(|value| !value.is_empty()),
        cmd: call.command.clone(),
        args: call.args.clone(),
        wants_json: call.json,
    };
    let payload = encode_request(&request);
    if !write_restricted(&payload, &tmp) {
        let _ = fs::remove_file(&tmp);
        let _ = writeln!(stderr, "The request could not be written.");
        return EXIT_APP;
    }
    if fs::rename(&tmp, &req_path).is_err() {
        let _ = fs::remove_file(&tmp);
        let _ = writeln!(stderr, "The request could not be published.");
        return EXIT_APP;
    }

    let ticks = timeout.as_secs().saturating_mul(10).max(1);
    let mut waited = 0u64;
    while !res_path.is_file() && waited < ticks {
        thread::sleep(Duration::from_millis(100));
        waited += 1;
    }
    if !res_path.is_file() {
        let _ = fs::remove_file(&req_path);
        let _ = fs::remove_file(&res_path);
        let _ = writeln!(
            stderr,
            "No response from PaintADE (timed out after {}s). Is the app running?",
            timeout.as_secs()
        );
        return EXIT_TIMEOUT;
    }
    let Some(raw) = read_restricted(&res_path, MAXIMUM_RESPONSE_BYTES, false) else {
        let _ = fs::remove_file(&res_path);
        let _ = writeln!(stderr, "The response could not be read.");
        return EXIT_APP;
    };
    let _ = fs::remove_file(&res_path);
    let Ok(text) = String::from_utf8(raw) else {
        let _ = writeln!(stderr, "The response could not be read.");
        return EXIT_APP;
    };
    let Some(reply) = decode_response(text.as_bytes()) else {
        let _ = writeln!(stderr, "The response could not be read.");
        return EXIT_APP;
    };
    if call.json {
        let _ = writeln!(stdout, "{}", text.trim_end());
        return if reply.ok { EXIT_OK } else { EXIT_APP };
    }
    if reply.ok {
        if let Some(data) = reply.data {
            let _ = writeln!(stdout, "{data}");
        } else if let Some(message) = reply.message {
            let _ = writeln!(stdout, "{message}");
        }
        EXIT_OK
    } else {
        let message = reply.message.unwrap_or_else(|| {
            format!(
                "Error: {}",
                reply.error.map(|e| e.as_str()).unwrap_or("unknown")
            )
        });
        let _ = writeln!(stderr, "{message}");
        EXIT_APP
    }
}

pub fn run_with_io(
    argv: &[String],
    env: &[(String, String)],
    os: HostOs,
    auth: &EnvAuth,
    liveness: &dyn ProcessLiveness,
    stdout: &mut dyn Write,
    stderr: &mut dyn Write,
) -> i32 {
    apply_umask();
    let parsed = match parse_args(argv) {
        Ok(parsed) => parsed,
        Err(ParseError::Usage(message)) => {
            if message == USAGE.trim_end() {
                let _ = write!(stderr, "{USAGE}");
            } else if message.starts_with("Unknown PaintADE command:") {
                let _ = writeln!(stderr, "{message}");
                let _ = write!(stderr, "{USAGE}");
            } else {
                let _ = writeln!(stderr, "{message}");
            }
            return EXIT_USAGE;
        }
    };
    match parsed {
        Parsed::Help => {
            let _ = write!(stdout, "{USAGE}");
            EXIT_OK
        }
        Parsed::Call(call) => {
            let timeout_raw = env
                .iter()
                .find(|(key, _)| key == BRIDGE_TIMEOUT_ENV)
                .map(|(_, value)| value.as_str());
            let timeout = Duration::from_secs(bridge_timeout_seconds(timeout_raw));
            let bridge_dir = resolve_bridge_dir(os, env);
            let token = match read_token(auth, &bridge_dir, liveness) {
                Ok(token) => token,
                Err(error) => {
                    let _ = writeln!(stderr, "{}", error.message());
                    return EXIT_APP;
                }
            };
            bridge_call(
                &bridge_dir,
                &call,
                &token,
                auth.agent_id.as_deref(),
                timeout,
                stdout,
                stderr,
            )
        }
    }
}

pub fn run() -> i32 {
    let argv: Vec<String> = env::args().skip(1).collect();
    let env_pairs: Vec<(String, String)> = env::vars().collect();
    let auth = EnvAuth::from_process();
    let mut stdout = io::stdout();
    let mut stderr = io::stderr();
    run_with_io(
        &argv,
        &env_pairs,
        HostOs::current(),
        &auth,
        &SystemLiveness,
        &mut stdout,
        &mut stderr,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use paintade_core::{is_valid_app_support_override, APP_SUPPORT_ENV, BRIDGE_DIR_ENV};

    #[test]
    fn timeout_env_falls_back_to_30() {
        assert_eq!(bridge_timeout_seconds(None), 30);
        assert_eq!(bridge_timeout_seconds(Some("")), 30);
        assert_eq!(bridge_timeout_seconds(Some("nope")), 30);
        assert_eq!(bridge_timeout_seconds(Some("0")), 30);
        assert_eq!(bridge_timeout_seconds(Some("121")), 30);
        assert_eq!(bridge_timeout_seconds(Some("1")), 1);
        assert_eq!(bridge_timeout_seconds(Some("120")), 120);
        assert_eq!(bridge_timeout_seconds(Some("30")), 30);
    }

    #[test]
    fn path_resolution_order() {
        let default = resolve_bridge_dir(HostOs::Macos, &[("HOME".into(), "/Users/tester".into())]);
        assert_eq!(
            default,
            PathBuf::from("/Users/tester/Library/Application Support/PaintADE-Desktop/bridge")
        );

        let via_root = resolve_bridge_dir(
            HostOs::Macos,
            &[
                ("HOME".into(), "/Users/tester".into()),
                (APP_SUPPORT_ENV.into(), "/tmp/paintade-iso".into()),
            ],
        );
        assert_eq!(via_root, PathBuf::from("/tmp/paintade-iso/bridge"));

        let via_bridge = resolve_bridge_dir(
            HostOs::Linux,
            &[
                ("HOME".into(), "/home/tester".into()),
                (APP_SUPPORT_ENV.into(), "/tmp/paintade-iso".into()),
                (BRIDGE_DIR_ENV.into(), "/var/paintade/bridge".into()),
            ],
        );
        assert_eq!(via_bridge, PathBuf::from("/var/paintade/bridge"));
        assert!(is_valid_app_support_override(
            "/var/paintade/bridge",
            HostOs::Linux
        ));
    }

    #[test]
    fn usage_exit_on_unknown_and_missing_args() {
        match parse_args(&["wat".into()]) {
            Err(ParseError::Usage(message)) => {
                assert!(message.contains("Unknown PaintADE command: wat"));
            }
            other => panic!("expected usage, got {other:?}"),
        }
        assert!(matches!(
            parse_args(&["peer_send".into()]),
            Err(ParseError::Usage(_))
        ));
        assert!(matches!(parse_args(&["help".into()]), Ok(Parsed::Help)));
        match parse_args(&["board".into(), "--json".into()]) {
            Ok(Parsed::Call(call)) => {
                assert_eq!(call.command, "board");
                assert!(call.json);
            }
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn peer_spawn_worktree_flag_reaches_args() {
        match parse_args(&[
            "peer_spawn".into(),
            "codex".into(),
            "Keno".into(),
            "--task".into(),
            "fix tests".into(),
            "--worktree".into(),
        ]) {
            Ok(Parsed::Call(call)) => {
                assert_eq!(call.command, "peer_spawn");
                assert_eq!(call.args.get("provider"), Some(&"codex".to_string()));
                assert_eq!(call.args.get("worktree"), Some(&"true".to_string()));
            }
            other => panic!("{other:?}"),
        }
        // Without the flag no worktree key reaches the bridge.
        match parse_args(&["peer_spawn".into(), "codex".into()]) {
            Ok(Parsed::Call(call)) => {
                assert!(!call.args.contains_key("worktree"));
            }
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn agent_token_does_not_read_session_json() {
        let auth = EnvAuth {
            agent_token: Some("b".repeat(64)),
            token: None,
            agent_id: Some("agent-1".into()),
            session_pid: Some("1".into()),
            session_start: Some("fake-start".into()),
        };
        let err = read_token(&auth, Path::new("/no/such/session"), &SystemLiveness).unwrap_err();
        assert!(matches!(err, AuthError::StaleAgent));
    }

    #[test]
    fn usage_exit_code_is_two() {
        let auth = EnvAuth {
            agent_token: None,
            token: None,
            agent_id: None,
            session_pid: None,
            session_start: None,
        };
        let mut stdout = Vec::new();
        let mut stderr = Vec::new();
        let code = run_with_io(
            &["peer_send".into()],
            &[],
            HostOs::Macos,
            &auth,
            &SystemLiveness,
            &mut stdout,
            &mut stderr,
        );
        assert_eq!(code, EXIT_USAGE);
        assert!(!stderr.is_empty());
    }

    #[test]
    fn timeout_without_response_is_124() {
        let dir = tempfile::TempDir::new().unwrap();
        let identity = SystemLiveness.current().expect("current identity");
        let session = serde_json::json!({
            "pid": identity.pid,
            "start": identity.start,
            "token": "c".repeat(64),
            "v": 1,
        });
        fs::create_dir_all(dir.path()).unwrap();
        fs::write(dir.path().join("session.json"), session.to_string()).unwrap();
        let auth = EnvAuth {
            agent_token: None,
            token: None,
            agent_id: None,
            session_pid: None,
            session_start: None,
        };
        let env = vec![
            (
                "PAINTADE_BRIDGE_DIR".into(),
                dir.path().to_string_lossy().into(),
            ),
            ("PAINTADE_BRIDGE_TIMEOUT_SECONDS".into(), "1".into()),
            ("HOME".into(), "/tmp".into()),
        ];
        let mut stdout = Vec::new();
        let mut stderr = Vec::new();
        let code = run_with_io(
            &["peer_inbox".into(), "--json".into()],
            &env,
            HostOs::current(),
            &auth,
            &SystemLiveness,
            &mut stdout,
            &mut stderr,
        );
        assert_eq!(code, EXIT_TIMEOUT);
        let inbox = dir.path().join("inbox");
        let leftover = fs::read_dir(&inbox)
            .map(|entries| {
                entries.flatten().any(|entry| {
                    entry.path().extension().and_then(|ext| ext.to_str()) == Some("json")
                })
            })
            .unwrap_or(false);
        assert!(!leftover);
    }

    #[test]
    fn peer_send_currently_unavailable() {
        use std::sync::{Arc, Mutex};

        use paintade_bridge::{
            dispatch, BridgeAgentRegistry, BridgeServer, DispatchContext, Handler,
            UNAVAILABLE_MESSAGE,
        };
        use paintade_core::SessionStore;

        let dir = tempfile::TempDir::new().unwrap();
        let token = "a".repeat(64);
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let handle = runtime.handle().clone();
        let store = runtime
            .block_on(async { Arc::new(SessionStore::open(dir.path().join("sessions.db")).await) });
        let ctx = DispatchContext::new(store);
        let handler: Handler = {
            let ctx = ctx.clone();
            let handle = handle.clone();
            Arc::new(move |request, authority| handle.block_on(dispatch(&request, authority, &ctx)))
        };
        let mut server = BridgeServer::new(
            dir.path(),
            token,
            Arc::new(Mutex::new(BridgeAgentRegistry::new())),
            handler,
        );
        server.start().expect("bridge start");
        let auth = EnvAuth {
            agent_token: None,
            token: None,
            agent_id: None,
            session_pid: None,
            session_start: None,
        };
        let env = vec![
            (
                "PAINTADE_BRIDGE_DIR".into(),
                dir.path().to_string_lossy().into(),
            ),
            ("HOME".into(), "/tmp".into()),
        ];
        let mut stdout = Vec::new();
        let mut stderr = Vec::new();
        let code = run_with_io(
            &[
                "peer_send".into(),
                "Keno".into(),
                "hello".into(),
                "--json".into(),
            ],
            &env,
            HostOs::current(),
            &auth,
            &SystemLiveness,
            &mut stdout,
            &mut stderr,
        );
        server.stop();
        assert_eq!(code, EXIT_APP);
        let body = String::from_utf8_lossy(&stdout);
        assert!(body.contains("unavailable"), "{body}");
        assert!(body.contains(UNAVAILABLE_MESSAGE) || body.contains("\"ok\":false"));
    }
}
