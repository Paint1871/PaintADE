//! newline-delimited JSON-RPC 2.0 stdio MCP facade.

use std::env;
use std::fs;
use std::io::{self, Cursor, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{json, Map, Value};

pub const PREFERRED_PROTOCOL_VERSION: &str = "2026-07-28";
pub const SUPPORTED_PROTOCOL_VERSIONS: &[&str] = &["2026-07-28", "2025-11-25", "2025-06-18"];
pub const SERVER_NAME: &str = "paintade";
pub const SERVER_VERSION: &str = "1.1.0";
pub const MAXIMUM_REQUEST_LINE_BYTES: usize = 128 * 1024;
pub const INVOKE_TIMEOUT_SECS: u64 = 30;
pub const MAXIMUM_CHILD_OUTPUT_BYTES: usize = 512 * 1024;
pub const EXIT_AGENT_ONLY: i32 = 77;
pub const EXIT_TIMEOUT: i32 = 124;

pub const INITIALIZE_INSTRUCTIONS: &str = "PaintADE peer tools are available on demand. Opening this card is not a task. Stay idle until a user task appears in this terminal or a PaintADE inbox wake-up arrives. A user or Voice task in this terminal is already your responsibility: keep owning the result. Do the work yourself when you can. If the task needs other providers, parallel peers, or the user asked for more agents, call paintade_spawn and send those peers only their part. Do not dump the whole task and go idle, never send a message to yourself, and do not call paintade_inbox, memory, list_agents, spawn, send, preview, or browser at startup or in a polling loop. When an inbox wake-up arrives from another agent, pull paintade_inbox once, do that work, then wait again. Use paintade_send only to a different open peer. For paintade_preview provide exactly one of url or a relative .html/.htm path.";

const PEER_PROVIDERS: &[&str] = &[
    "claude", "codex", "devin", "gemini", "opencode", "qwen", "grok",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LineResult {
    Line(String),
    Oversized,
    InvalidEncoding,
    EndOfFile,
}

pub struct BoundedLineReader<R> {
    inner: R,
    maximum_bytes: usize,
    buffer: Vec<u8>,
    discarding: bool,
}

impl<R: Read> BoundedLineReader<R> {
    pub fn new(inner: R, maximum_bytes: usize) -> Self {
        Self {
            inner,
            maximum_bytes,
            buffer: Vec::new(),
            discarding: false,
        }
    }

    pub fn next_line(&mut self) -> LineResult {
        let mut chunk = [0u8; 16 * 1024];
        loop {
            if let Some(newline) = self.buffer.iter().position(|b| *b == b'\n') {
                let mut line = self.buffer.drain(..=newline).collect::<Vec<_>>();
                line.pop();
                if self.discarding {
                    self.discarding = false;
                    return LineResult::Oversized;
                }
                if line.last() == Some(&b'\r') {
                    line.pop();
                }
                if line.len() > self.maximum_bytes {
                    return LineResult::Oversized;
                }
                return match String::from_utf8(line) {
                    Ok(text) => LineResult::Line(text),
                    Err(_) => LineResult::InvalidEncoding,
                };
            }
            if self.discarding {
                self.buffer.clear();
            } else if self.buffer.len() > self.maximum_bytes {
                self.discarding = true;
                self.buffer.clear();
            }
            match self.inner.read(&mut chunk) {
                Ok(0) => {
                    if self.discarding {
                        self.discarding = false;
                        self.buffer.clear();
                        return LineResult::Oversized;
                    }
                    if self.buffer.is_empty() {
                        return LineResult::EndOfFile;
                    }
                    let mut line = std::mem::take(&mut self.buffer);
                    if line.last() == Some(&b'\r') {
                        line.pop();
                    }
                    if line.len() > self.maximum_bytes {
                        return LineResult::Oversized;
                    }
                    return match String::from_utf8(line) {
                        Ok(text) => LineResult::Line(text),
                        Err(_) => LineResult::InvalidEncoding,
                    };
                }
                Ok(n) => self.buffer.extend_from_slice(&chunk[..n]),
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => return LineResult::EndOfFile,
            }
        }
    }
}

pub fn negotiated_protocol_version(client: Option<&str>) -> &'static str {
    match client {
        Some(version) if SUPPORTED_PROTOCOL_VERSIONS.contains(&version) => {
            SUPPORTED_PROTOCOL_VERSIONS
                .iter()
                .copied()
                .find(|item| *item == version)
                .unwrap_or(PREFERRED_PROTOCOL_VERSION)
        }
        _ => PREFERRED_PROTOCOL_VERSION,
    }
}

pub fn tools() -> Value {
    json!([
        tool("paintade_list_agents", "List other live PaintADE agents when you need to address a different peer. Do not call this at startup.", json!({}), json!([])),
        tool(
            "paintade_preview",
            "Open a result preview in the PaintADE workspace. Provide exactly one of url (http/https, including a local dev server) or path (a relative .html/.htm file in the agent workspace).",
            json!({
                "url": optional_text(12_000),
                "path": {"type": "string", "minLength": 1, "maxLength": 1_000},
                "title": {"type": "string", "maxLength": 160}
            }),
            json!([])
        ),
        tool(
            "paintade_browser",
            "Open an in-app PaintADE browser card on an http/https page — including a local dev server — so the workspace can view it. It is a viewing surface, not a remote-controlled browser.",
            json!({
                "url": {"type": "string", "minLength": 1, "maxLength": 12_000},
                "title": {"type": "string", "maxLength": 160}
            }),
            json!(["url"])
        ),
        tool(
            "paintade_spawn",
            "Spawn an equal peer when this user task needs another provider, parallel help, or the user asked for more agents. No lead role is assigned; you still own the user result. Give task only the part that peer should do. Omit task to open an idle card. Set worktree to run the peer in an isolated git worktree on branch paintade/<callsign>, branching off this workspace's HEAD.",
            json!({
                "provider": {"type": "string", "enum": PEER_PROVIDERS},
                "name": {"type": "string", "minLength": 1, "maxLength": 80},
                "task": optional_text(12_000),
                "conversation_id": {"type": "string", "minLength": 1, "maxLength": 160},
                "worktree": {"type": "boolean"}
            }),
            json!(["provider"])
        ),
        tool(
            "paintade_send",
            "Send a message to a different open peer. Never send to yourself. Use this to give a spawned or open peer its part; do not forward the entire user task and stop. The other agent pulls agent-to-agent mail from its inbox.",
            json!({
                "to": {"type": "string", "minLength": 1, "maxLength": 80},
                "text": {"type": "string", "minLength": 1, "maxLength": 12_000},
                "conversation_id": {"type": "string", "minLength": 1, "maxLength": 160},
                "reply_to": {"type": "string", "minLength": 1, "maxLength": 160}
            }),
            json!(["to", "text"])
        ),
        tool(
            "paintade_inbox",
            "Read new durable peer messages only after a PaintADE inbox wake-up or an explicit user request in this terminal. Reading marks them delivered. Do not poll at startup or after an empty inbox. Use paintade_get_message for history.",
            json!({"limit": {"type": "integer", "minimum": 1, "maximum": 50}}),
            json!([])
        ),
        tool(
            "paintade_get_message",
            "Read one message that you sent or received.",
            json!({"message_id": {"type": "string", "minLength": 1, "maxLength": 160}}),
            json!(["message_id"])
        ),
        tool(
            "paintade_complete_message",
            "Mark a received message processing, complete, or failed.",
            json!({
                "message_id": {"type": "string", "minLength": 1, "maxLength": 160},
                "status": {"type": "string", "enum": ["processing", "complete", "failed"]},
                "error": {"type": "string", "maxLength": 2_000}
            }),
            json!(["message_id", "status"])
        ),
        tool(
            "paintade_memory_write",
            "Save one durable workspace fact or decision. Use a short human key. Do not write at startup.",
            json!({
                "scope": {"type": "string", "enum": ["shared", "thread", "agent"]},
                "scope_id": {"type": "string", "minLength": 1, "maxLength": 160},
                "conversation_id": {"type": "string", "minLength": 1, "maxLength": 160},
                "key": {"type": "string", "minLength": 1, "maxLength": 160},
                "value": {"type": "string", "minLength": 1, "maxLength": 20_000}
            }),
            json!(["scope", "key", "value"])
        ),
        tool(
            "paintade_memory_read",
            "Read durable workspace notes without injecting them into every prompt. Use a key when you already know it.",
            json!({
                "scope": {"type": "string", "enum": ["shared", "thread", "agent"]},
                "scope_id": {"type": "string", "minLength": 1, "maxLength": 160},
                "conversation_id": {"type": "string", "minLength": 1, "maxLength": 160},
                "key": {"type": "string", "minLength": 1, "maxLength": 160},
                "limit": {"type": "integer", "minimum": 1, "maximum": 200}
            }),
            json!([])
        ),
        tool(
            "paintade_memory_search",
            "Search workspace notes by topic when the current task continues earlier work. Do not search at startup or poll.",
            json!({
                "query": {"type": "string", "minLength": 1, "maxLength": 2_000},
                "scope": {"type": "string", "enum": ["shared", "thread", "agent"]},
                "limit": {"type": "integer", "minimum": 1, "maximum": 200}
            }),
            json!(["query"])
        )
    ])
}

fn optional_text(max: u64) -> Value {
    json!({"type": "string", "maxLength": max})
}

fn tool(name: &str, description: &str, properties: Value, required: Value) -> Value {
    json!({
        "name": name,
        "description": description,
        "inputSchema": {
            "type": "object",
            "properties": properties,
            "required": required,
            "additionalProperties": false
        }
    })
}

pub fn initialize_result(client_version: Option<&str>) -> Value {
    json!({
        "protocolVersion": negotiated_protocol_version(client_version),
        "capabilities": {"tools": {"listChanged": false}},
        "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
        "instructions": INITIALIZE_INSTRUCTIONS,
    })
}

fn optional_string(
    input: &Map<String, Value>,
    key: &str,
    max: usize,
) -> Result<Option<String>, String> {
    match input.get(key) {
        None => Ok(None),
        Some(Value::String(raw)) => {
            let value = raw.trim();
            if value.is_empty() || value.chars().count() > max {
                Err(format!("{key} is invalid"))
            } else {
                Ok(Some(value.to_string()))
            }
        }
        Some(_) => Err(format!("{key} is invalid")),
    }
}

fn integer(
    input: &Map<String, Value>,
    key: &str,
    min: i64,
    max: i64,
) -> Result<Option<i64>, String> {
    match input.get(key) {
        None => Ok(None),
        Some(Value::Number(number)) => {
            let Some(value) = number.as_i64() else {
                return Err(format!("{key} must be an integer from {min} to {max}"));
            };
            if (min..=max).contains(&value) {
                Ok(Some(value))
            } else {
                Err(format!("{key} must be an integer from {min} to {max}"))
            }
        }
        Some(Value::String(text)) => match text.parse::<i64>() {
            Ok(value) if (min..=max).contains(&value) => Ok(Some(value)),
            _ => Err(format!("{key} must be an integer from {min} to {max}")),
        },
        Some(Value::Bool(_)) => Err(format!("{key} must be an integer from {min} to {max}")),
        Some(_) => Err(format!("{key} must be an integer from {min} to {max}")),
    }
}

pub fn tool_to_cli(
    name: &str,
    input: &Map<String, Value>,
) -> Result<(String, Vec<String>), String> {
    match name {
        "paintade_list_agents" => Ok(("agents".into(), vec![])),
        "paintade_preview" => {
            let url = optional_string(input, "url", 12_000)?;
            let path = optional_string(input, "path", 1_000)?;
            let title = optional_string(input, "title", 160)?;
            match (url, path) {
                (Some(url), None) => {
                    let mut args = vec![url];
                    if let Some(title) = title {
                        args.extend(["--title".into(), title]);
                    }
                    Ok(("preview".into(), args))
                }
                (None, Some(path)) => {
                    let mut args = vec!["--path".into(), path];
                    if let Some(title) = title {
                        args.extend(["--title".into(), title]);
                    }
                    Ok(("preview".into(), args))
                }
                _ => Err("Exactly one of url or path is required".into()),
            }
        }
        "paintade_browser" => {
            let url = optional_string(input, "url", 12_000)?
                .ok_or_else(|| "url is required".to_string())?;
            let mut args = vec![url];
            if let Some(title) = optional_string(input, "title", 160)? {
                args.extend(["--title".into(), title]);
            }
            Ok(("browser".into(), args))
        }
        "paintade_spawn" => {
            let provider = optional_string(input, "provider", 40)?.ok_or_else(|| {
                "provider is required and must be a supported peer provider".to_string()
            })?;
            if !PEER_PROVIDERS.contains(&provider.as_str()) {
                return Err("provider is required and must be a supported peer provider".into());
            }
            let name = optional_string(input, "name", 80)?;
            let task = optional_string(input, "task", 12_000)?;
            let conversation_id = optional_string(input, "conversation_id", 160)?;
            let mut args = vec![provider];
            if let Some(name) = name {
                args.push(name);
            }
            if let Some(task) = task {
                args.extend(["--task".into(), task]);
            }
            if let Some(conversation_id) = conversation_id {
                args.extend(["--thread".into(), conversation_id]);
            }
            if input.get("worktree").and_then(Value::as_bool) == Some(true) {
                args.push("--worktree".into());
            }
            Ok(("peer_spawn".into(), args))
        }
        "paintade_send" => {
            let to = optional_string(input, "to", 80)?;
            let target = optional_string(input, "target", 80)?;
            if let (Some(to), Some(target)) = (&to, &target) {
                if to != target {
                    return Err("to and target cannot name different agents".into());
                }
            }
            let target = to
                .or(target)
                .ok_or_else(|| "to and text are required".to_string())?;
            let text = optional_string(input, "text", 12_000)?
                .ok_or_else(|| "to and text are required".to_string())?;
            let mut args = vec![target, text];
            if let Some(conversation_id) = optional_string(input, "conversation_id", 160)? {
                args.extend(["--thread".into(), conversation_id]);
            }
            if let Some(reply_to) = optional_string(input, "reply_to", 160)? {
                args.extend(["--reply-to".into(), reply_to]);
            }
            Ok(("peer_send".into(), args))
        }
        "paintade_inbox" => {
            let mut args = Vec::new();
            if let Some(limit) = integer(input, "limit", 1, 50)? {
                args.extend(["--limit".into(), limit.to_string()]);
            }
            Ok(("peer_inbox".into(), args))
        }
        "paintade_get_message" => {
            let message_id = optional_string(input, "message_id", 160)?;
            let alias = optional_string(input, "id", 160)?;
            if let (Some(message_id), Some(alias)) = (&message_id, &alias) {
                if message_id != alias {
                    return Err("message_id and id cannot differ".into());
                }
            }
            let id = message_id
                .or(alias)
                .ok_or_else(|| "message_id is required".to_string())?;
            Ok(("peer_get".into(), vec![id]))
        }
        "paintade_complete_message" => {
            let message_id = optional_string(input, "message_id", 160)?;
            let alias = optional_string(input, "id", 160)?;
            if let (Some(message_id), Some(alias)) = (&message_id, &alias) {
                if message_id != alias {
                    return Err("message_id and id cannot differ".into());
                }
            }
            let id = message_id.or(alias).ok_or_else(|| {
                "message_id and status (processing|complete|failed) are required".to_string()
            })?;
            let status = optional_string(input, "status", 20)?;
            let status = status
                .filter(|value| matches!(value.as_str(), "processing" | "complete" | "failed"))
                .ok_or_else(|| {
                    "message_id and status (processing|complete|failed) are required".to_string()
                })?;
            let mut args = vec![id, status];
            if let Some(error) = optional_string(input, "error", 2_000)? {
                args.push(error);
            }
            Ok(("peer_complete".into(), args))
        }
        "paintade_memory_write" => {
            let scope = optional_string(input, "scope", 20)?
                .filter(|value| matches!(value.as_str(), "shared" | "thread" | "agent"))
                .ok_or_else(|| "scope, key and value are required".to_string())?;
            let key = optional_string(input, "key", 160)?
                .ok_or_else(|| "scope, key and value are required".to_string())?;
            let value = optional_string(input, "value", 20_000)?
                .ok_or_else(|| "scope, key and value are required".to_string())?;
            let scope_id = optional_string(input, "scope_id", 160)?;
            let conversation_id = optional_string(input, "conversation_id", 160)?;
            if let (Some(scope_id), Some(conversation_id)) = (&scope_id, &conversation_id) {
                if scope_id != conversation_id {
                    return Err("scope_id and conversation_id cannot differ".into());
                }
            }
            let mut args = vec![scope, key, value];
            if let Some(scope_id) = scope_id.or(conversation_id) {
                args.extend(["--scope-id".into(), scope_id]);
            }
            Ok(("memory_write".into(), args))
        }
        "paintade_memory_read" => {
            let mut args = Vec::new();
            if input.contains_key("scope") {
                let scope = optional_string(input, "scope", 20)?
                    .filter(|value| matches!(value.as_str(), "shared" | "thread" | "agent"))
                    .ok_or_else(|| "scope must be shared, thread, or agent".to_string())?;
                args.extend(["--scope".into(), scope]);
            }
            let scope_id = optional_string(input, "scope_id", 160)?;
            let conversation_id = optional_string(input, "conversation_id", 160)?;
            if let (Some(scope_id), Some(conversation_id)) = (&scope_id, &conversation_id) {
                if scope_id != conversation_id {
                    return Err("scope_id and conversation_id cannot differ".into());
                }
            }
            if let Some(scope_id) = scope_id.or(conversation_id) {
                args.extend(["--scope-id".into(), scope_id]);
            }
            if let Some(key) = optional_string(input, "key", 160)? {
                args.extend(["--key".into(), key]);
            }
            if let Some(limit) = integer(input, "limit", 1, 200)? {
                args.extend(["--limit".into(), limit.to_string()]);
            }
            Ok(("memory_read".into(), args))
        }
        "paintade_memory_search" => {
            let query = optional_string(input, "query", 2_000)?
                .ok_or_else(|| "query is required".to_string())?;
            let mut args = vec![query];
            if input.contains_key("scope") {
                let scope = optional_string(input, "scope", 20)?
                    .filter(|value| matches!(value.as_str(), "shared" | "thread" | "agent"))
                    .ok_or_else(|| "scope must be shared, thread, or agent".to_string())?;
                args.extend(["--scope".into(), scope]);
            }
            if let Some(limit) = integer(input, "limit", 1, 200)? {
                args.extend(["--limit".into(), limit.to_string()]);
            }
            Ok(("memory_search".into(), args))
        }
        other => Err(format!("Unknown PaintADE tool: {other}")),
    }
}

pub struct InvokeResult {
    pub output: String,
    pub status: i32,
}

pub fn agent_token_present() -> bool {
    env::var("PAINTADE_AGENT_TOKEN")
        .ok()
        .filter(|value| !value.is_empty())
        .or_else(|| {
            env::var("PAINTADE_TOKEN")
                .ok()
                .filter(|value| !value.is_empty())
        })
        .is_some()
}

/// Identity keys a `--env-file` may seed — mirrors
/// `paintade_pty::env::{IDENTITY_KEYS, HOST_COMPOSED_KEYS}`; the facade stays
/// dependency-free, so the list is duplicated here deliberately.
const ENV_FILE_KEYS: &[&str] = &[
    "PAINTADE_TOKEN",
    "PAINTADE_AGENT_TOKEN",
    "PAINTADE_AGENT_ID",
    "PAINTADE_AGENT_NAME",
    "PAINTADE_SESSION_PID",
    "PAINTADE_SESSION_START",
    "PAINTADE_BRIDGE_DIR",
    "PAINTADE_DESKTOP_PROTOCOL",
];
const ENV_FILE_MAX_BYTES: usize = 16 * 1024;

/// Parse `KEY=VALUE` lines, keeping only known identity keys — an env file
/// can never inject `PATH`, `LD_PRELOAD`, or any other variable.
fn parse_env_file(data: &[u8]) -> Vec<(String, String)> {
    if data.len() > ENV_FILE_MAX_BYTES {
        return Vec::new();
    }
    let Ok(text) = String::from_utf8(data.to_vec()) else {
        return Vec::new();
    };
    text.lines()
        .filter_map(|line| {
            let (key, value) = line.split_once('=')?;
            if ENV_FILE_KEYS.contains(&key) && !value.is_empty() {
                Some((key.to_string(), value.to_string()))
            } else {
                None
            }
        })
        .collect()
}

/// Seed card identity from a restricted env file. Provider CLIs differ in
/// how much of the parent environment reaches an MCP child — Codex passes
/// only a small allowlist, so argv carries the (non-secret) file path and
/// the file itself carries the secrets inside the restricted bridge dir.
/// Existing environment values win over file entries.
fn load_env_file(path: &Path) {
    let Ok(data) = fs::read(path) else {
        return;
    };
    for (key, value) in parse_env_file(&data) {
        if env::var_os(&key).is_none() {
            env::set_var(key, value);
        }
    }
}

pub fn paintade_executable() -> PathBuf {
    env::current_exe()
        .ok()
        .and_then(|path| {
            path.parent().map(|parent| {
                parent.join(if cfg!(windows) {
                    "paintade.exe"
                } else {
                    "paintade"
                })
            })
        })
        .unwrap_or_else(|| PathBuf::from("paintade"))
}

pub fn invoke_paintade(command: &str, arguments: &[String], executable: &Path) -> InvokeResult {
    if !agent_token_present() {
        return InvokeResult {
            output: "PaintADE MCP is only available inside a PaintADE agent card.".into(),
            status: EXIT_AGENT_ONLY,
        };
    }
    if !executable.exists() {
        return InvokeResult {
            output: "PaintADE client missing.".into(),
            status: 1,
        };
    }
    let mut child = match Command::new(executable)
        .arg(command)
        .args(arguments)
        .arg("--json")
        .env(
            "PAINTADE_BRIDGE_TIMEOUT_SECONDS",
            INVOKE_TIMEOUT_SECS.to_string(),
        )
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
    {
        Ok(child) => child,
        Err(error) => {
            return InvokeResult {
                output: format!("PaintADE client could not start: {error}"),
                status: 1,
            };
        }
    };
    let stdout = child.stdout.take();
    let stderr = child.stderr.take();
    let stdout_handle = thread::spawn(move || read_capped(stdout));
    let stderr_handle = thread::spawn(move || read_capped(stderr));
    let deadline = Instant::now() + Duration::from_secs(INVOKE_TIMEOUT_SECS);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let stdout = stdout_handle.join().unwrap_or_default();
                let stderr = stderr_handle.join().unwrap_or_default();
                let output = if stdout.trim().is_empty() {
                    stderr
                } else {
                    stdout
                };
                return InvokeResult {
                    output: output.trim().to_string(),
                    status: status.code().unwrap_or(1),
                };
            }
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return InvokeResult {
                        output: format!(
                            "PaintADE client timed out after {INVOKE_TIMEOUT_SECS}s ({command}). Bridge busy or app not responding."
                        ),
                        status: EXIT_TIMEOUT,
                    };
                }
                thread::sleep(Duration::from_millis(20));
            }
            Err(_) => {
                return InvokeResult {
                    output: "PaintADE client could not start.".into(),
                    status: 1,
                };
            }
        }
    }
}

fn read_capped<T: Read>(mut handle: Option<T>) -> String {
    let Some(mut handle) = handle.take() else {
        return String::new();
    };
    let mut buf = Vec::new();
    let mut chunk = [0u8; 16 * 1024];
    loop {
        match handle.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                if buf.len() < MAXIMUM_CHILD_OUTPUT_BYTES {
                    let take = (MAXIMUM_CHILD_OUTPUT_BYTES - buf.len()).min(n);
                    buf.extend_from_slice(&chunk[..take]);
                }
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    String::from_utf8_lossy(&buf).into_owned()
}

pub fn handle_message(request: &Value) -> Option<Value> {
    let id = request.get("id").cloned();
    let Some(method) = request.get("method").and_then(Value::as_str) else {
        return Some(error_response(
            id.unwrap_or(Value::Null),
            -32600,
            "Invalid request",
        ));
    };
    let params = request.get("params").and_then(Value::as_object);
    match method {
        "initialize" => {
            let client = params
                .and_then(|map| map.get("protocolVersion"))
                .and_then(Value::as_str);
            Some(result_response(id?, initialize_result(client)))
        }
        "notifications/initialized" | "notifications/cancelled" => None,
        "ping" => Some(result_response(id?, json!({}))),
        "tools/list" => Some(result_response(id?, json!({"tools": tools()}))),
        "tools/call" => {
            let id = id?;
            let Some(name) = params
                .and_then(|map| map.get("name"))
                .and_then(Value::as_str)
            else {
                return Some(tool_result(id, "Tool name missing", true));
            };
            let input = params
                .and_then(|map| map.get("arguments"))
                .and_then(Value::as_object)
                .cloned()
                .unwrap_or_default();
            match tool_to_cli(name, &input) {
                Err(message) => Some(tool_result(id, &message, true)),
                Ok((command, arguments)) => {
                    let invoked = invoke_paintade(&command, &arguments, &paintade_executable());
                    Some(tool_result(id, &invoked.output, invoked.status != 0))
                }
            }
        }
        _ => id.map(|id| error_response(id, -32601, "Method not found")),
    }
}

fn result_response(id: Value, result: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "result": result})
}

fn error_response(id: Value, code: i64, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {"code": code, "message": message}
    })
}

fn tool_result(id: Value, text: &str, is_error: bool) -> Value {
    let mut result = json!({
        "content": [{"type": "text", "text": text}],
        "isError": is_error,
    });
    if let Ok(envelope) = serde_json::from_str::<Value>(text) {
        if let Some(obj) = envelope.as_object() {
            let mut structured = Map::new();
            for key in ["ok", "error", "message", "data"] {
                if let Some(value) = obj.get(key) {
                    structured.insert(key.to_string(), value.clone());
                }
            }
            if !structured.is_empty() {
                result
                    .as_object_mut()
                    .unwrap()
                    .insert("structuredContent".into(), Value::Object(structured));
            }
        }
    }
    result_response(id, result)
}

pub fn write_rpc(writer: &mut dyn Write, value: &Value) -> io::Result<()> {
    let mut encoded = serde_json::to_vec(value)?;
    if encoded.len() > MAXIMUM_CHILD_OUTPUT_BYTES {
        encoded = serde_json::to_vec(&error_response(
            value.get("id").cloned().unwrap_or(Value::Null),
            -32000,
            "Response is too large",
        ))?;
    }
    writer.write_all(&encoded)?;
    writer.write_all(b"\n")?;
    writer.flush()
}

pub fn run_stdio() -> i32 {
    let mut arguments = env::args().skip(1);
    while let Some(argument) = arguments.next() {
        if argument == "--env-file" {
            if let Some(path) = arguments.next() {
                load_env_file(Path::new(&path));
            }
        }
    }
    if !agent_token_present() {
        return EXIT_AGENT_ONLY;
    }
    let stdin = io::stdin();
    let mut reader = BoundedLineReader::new(stdin.lock(), MAXIMUM_REQUEST_LINE_BYTES);
    let mut stdout = io::stdout();
    loop {
        match reader.next_line() {
            LineResult::Line(line) => match serde_json::from_str::<Value>(&line) {
                Ok(request) => {
                    if let Some(response) = handle_message(&request) {
                        let _ = write_rpc(&mut stdout, &response);
                    }
                }
                Err(_) => {
                    let _ = write_rpc(
                        &mut stdout,
                        &error_response(Value::Null, -32700, "Parse error"),
                    );
                }
            },
            LineResult::Oversized => {
                let _ = write_rpc(
                    &mut stdout,
                    &error_response(Value::Null, -32600, "Request line is too large"),
                );
            }
            LineResult::InvalidEncoding => {
                let _ = write_rpc(
                    &mut stdout,
                    &error_response(Value::Null, -32700, "Parse error"),
                );
            }
            LineResult::EndOfFile => return 0,
        }
    }
}

pub fn run_selftest() -> bool {
    let mut ok = true;
    let mut data = vec![b'a'; MAXIMUM_REQUEST_LINE_BYTES + 1];
    data.push(b'\n');
    data.extend_from_slice(b"ping\r\n");
    let mut reader = BoundedLineReader::new(Cursor::new(data), MAXIMUM_REQUEST_LINE_BYTES);
    let first = reader.next_line();
    let second = reader.next_line();
    let third = reader.next_line();
    if first != LineResult::Oversized
        || second != LineResult::Line("ping".into())
        || third != LineResult::EndOfFile
    {
        eprintln!("FAIL  MCP bounded request reader");
        ok = false;
    } else {
        eprintln!("PASS  MCP bounded request reader");
    }

    let lowered = INITIALIZE_INSTRUCTIONS.to_lowercase();
    if lowered.contains("opening this card is not a task")
        && lowered.contains("stay idle")
        && lowered.contains("never send a message to yourself")
        && lowered.contains("already your responsibility")
        && lowered.contains("keep owning the result")
        && lowered.contains("call paintade_spawn")
        && lowered.contains("do not dump the whole task")
        && !lowered.contains("do not call paintade_list_agents, paintade_spawn")
        && !lowered.contains("use paintade_inbox to read incoming")
    {
        eprintln!("PASS  MCP initialize stays idle at startup");
    } else {
        eprintln!("FAIL  MCP initialize stays idle at startup");
        ok = false;
    }

    let names: Vec<String> = tools()
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|tool| tool.get("name")?.as_str().map(str::to_string))
        .collect();
    for required in [
        "paintade_list_agents",
        "paintade_preview",
        "paintade_browser",
        "paintade_spawn",
        "paintade_send",
        "paintade_inbox",
        "paintade_get_message",
        "paintade_complete_message",
        "paintade_memory_write",
        "paintade_memory_read",
        "paintade_memory_search",
    ] {
        if !names.iter().any(|name| name == required) {
            eprintln!("FAIL  MCP missing peer tool {required}");
            ok = false;
        }
    }
    for forbidden in [
        "paintade_assign",
        "paintade_result",
        "paintade_collect",
        "paintade_board",
    ] {
        if names.iter().any(|name| name == forbidden) {
            eprintln!("FAIL  MCP still advertises role-bound tool {forbidden}");
            ok = false;
        }
    }
    ok
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn initialize_instructions_stay_idle_until_wake() {
        let lowered = INITIALIZE_INSTRUCTIONS.to_lowercase();
        assert!(lowered.contains("opening this card is not a task"));
        assert!(lowered.contains("stay idle"));
        assert!(lowered.contains("never send a message to yourself"));
        assert!(!lowered.contains("do not call paintade_list_agents, paintade_spawn"));
        assert!(!lowered.contains("use paintade_inbox to read incoming"));
        let result = initialize_result(Some("2025-06-18"));
        assert_eq!(result["protocolVersion"], "2025-06-18");
        assert_eq!(result["serverInfo"]["name"], "paintade");
        assert_eq!(result["serverInfo"]["version"], "1.1.0");
        assert_eq!(result["instructions"], INITIALIZE_INSTRUCTIONS);
    }

    #[test]
    fn bounded_reader_drains_oversized_lines() {
        let mut data = vec![b'a'; MAXIMUM_REQUEST_LINE_BYTES + 1];
        data.push(b'\n');
        data.extend_from_slice(b"ping\r\n");
        let mut reader = BoundedLineReader::new(Cursor::new(data), MAXIMUM_REQUEST_LINE_BYTES);
        assert_eq!(reader.next_line(), LineResult::Oversized);
        assert_eq!(reader.next_line(), LineResult::Line("ping".into()));
        assert_eq!(reader.next_line(), LineResult::EndOfFile);
    }

    #[test]
    fn env_file_parser_keeps_only_identity_keys() {
        let entries = parse_env_file(
            b"PAINTADE_AGENT_TOKEN=abc123\nPATH=/evil\nPAINTADE_BRIDGE_DIR=/b\n\
              PAINTADE_DESKTOP_PROTOCOL=1\nLD_PRELOAD=/x.so\nEMPTY=\nno-equals\n",
        );
        assert_eq!(
            entries,
            vec![
                ("PAINTADE_AGENT_TOKEN".to_string(), "abc123".to_string()),
                ("PAINTADE_BRIDGE_DIR".to_string(), "/b".to_string()),
                ("PAINTADE_DESKTOP_PROTOCOL".to_string(), "1".to_string()),
            ]
        );
        assert!(parse_env_file(&vec![b'x'; ENV_FILE_MAX_BYTES + 1]).is_empty());
        assert!(parse_env_file(&[0xff, 0xfe]).is_empty());
    }

    #[test]
    fn tool_list_matches_peer_contract() {
        assert!(run_selftest());
    }

    #[test]
    fn spawn_worktree_flag_reaches_cli_argv() {
        let mut input = Map::new();
        input.insert("provider".into(), Value::String("codex".into()));
        input.insert("worktree".into(), Value::Bool(true));
        let (command, args) = tool_to_cli("paintade_spawn", &input).unwrap();
        assert_eq!(command, "peer_spawn");
        assert!(args.iter().any(|arg| arg == "--worktree"));
        // Absent or false flags stay out of argv.
        input.insert("worktree".into(), Value::Bool(false));
        let (_, args) = tool_to_cli("paintade_spawn", &input).unwrap();
        assert!(!args.iter().any(|arg| arg == "--worktree"));
        let (_, args) = tool_to_cli(
            "paintade_spawn",
            &Map::from_iter([("provider".to_string(), Value::String("codex".into()))]),
        )
        .unwrap();
        assert!(!args.iter().any(|arg| arg == "--worktree"));
    }
}
