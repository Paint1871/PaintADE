//! stdio end-to-end: the real `paintade-mcp` process drives the real
//! `paintade` CLI against a real `BridgeServer` and `SessionStore` — the
//! same file-RPC path a provider PTY uses inside the desktop app.
//!
//! `cargo test -p paintade-mcp` builds `paintade-mcp` but not the `paintade`
//! CLI binary the server shells out to; the harness builds it once if the
//! sibling is missing. `cargo test --workspace` always has both.

use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command as ProcCommand, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use paintade_bridge::{
    dispatch, memory_object, message_object, AgentSnapshot, BridgeAgentRegistry, BridgeServer,
    CallerAuthority, Command as BridgeCommand, DispatchContext, ErrorCode, Handler,
    ProcessIdentity, ProcessLiveness, Request, Response, SystemLiveness,
};
use paintade_core::{
    prepare_message, should_drop_invented_startup_task, unix_now, MessageOrigin, MessageTarget,
    PeerError, PeerMemoryEntry, PeerMemoryScope, PeerMessageQuery, PeerMessageStatus, SessionStore,
    SHARED_MEMORY_SCOPE_ID,
};
use serde_json::{json, Value};
use tempfile::TempDir;
use tokio::runtime::Runtime;

fn mcp_binary() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_paintade-mcp"))
}

fn paintade_cli() -> PathBuf {
    mcp_binary()
        .parent()
        .expect("binary dir")
        .join(if cfg!(windows) {
            "paintade.exe"
        } else {
            "paintade"
        })
}

/// The MCP server resolves `paintade` next to its own executable. When only
/// this package's tests were built the sibling may be absent — compile it
/// once instead of skipping the whole protocol path.
fn ensure_paintade_cli() {
    if paintade_cli().exists() {
        return;
    }
    let workspace = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let status = ProcCommand::new(env!("CARGO"))
        .args(["build", "--bin", "paintade"])
        .current_dir(&workspace)
        .status()
        .expect("cargo build --bin paintade");
    assert!(status.success(), "paintade CLI must build for the e2e test");
    assert!(
        paintade_cli().exists(),
        "paintade CLI must sit next to paintade-mcp"
    );
}

/// A clean environment plus the system variables Windows needs to create a
/// process at all — everything else stays out so stray PAINTADE_* variables
/// from the developer shell can never leak into a spawned helper.
fn cleared_command(path: &Path) -> ProcCommand {
    let mut command = ProcCommand::new(path);
    command.env_clear();
    for key in [
        "PATH",
        "SystemRoot",
        "SYSTEMROOT",
        "ComSpec",
        "COMSPEC",
        "TMP",
        "TEMP",
        "TMPDIR",
        "HOME",
        "USERPROFILE",
    ] {
        if let Ok(value) = std::env::var(key) {
            command.env(key, value);
        }
    }
    command
}

/// Minimal stand-in for `DesktopHost::handle_bridge_request`: the mutating
/// peer verbs the read-only bridge dispatcher does not own, kept faithful to
/// the host's authority checks (self-send, inbox-first complete, own-scope
/// memory). Read-only verbs fall through to the shared `dispatch`.
struct FakeHost {
    store: Arc<SessionStore>,
    ctx: DispatchContext,
    agents: Mutex<BTreeMap<String, AgentSnapshot>>,
    registry: Arc<Mutex<BridgeAgentRegistry>>,
    spawned: AtomicUsize,
}

impl FakeHost {
    fn snapshots(&self) -> Vec<AgentSnapshot> {
        self.agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .cloned()
            .collect()
    }

    fn resolve(&self, target: &str) -> Option<AgentSnapshot> {
        self.agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .find(|agent| agent.id == target || agent.name.eq_ignore_ascii_case(target))
            .cloned()
    }

    fn handle(
        &self,
        request: &Request,
        authority: &CallerAuthority,
        rt: &tokio::runtime::Handle,
    ) -> Response {
        match request.command() {
            Some(BridgeCommand::PeerSend) => self.peer_send(request, authority, rt),
            Some(BridgeCommand::PeerInbox) if matches!(authority, CallerAuthority::Agent(_)) => {
                self.agent_inbox(request, authority, rt)
            }
            Some(BridgeCommand::PeerComplete) => self.peer_complete(request, authority, rt),
            Some(BridgeCommand::MemoryWrite) => self.memory_write(request, authority, rt),
            Some(BridgeCommand::PeerSpawn) => self.peer_spawn(request, authority, rt),
            _ => {
                self.ctx.set_agents(self.snapshots());
                rt.block_on(dispatch(request, authority.clone(), &self.ctx))
            }
        }
    }

    fn origin(authority: &CallerAuthority) -> Option<MessageOrigin> {
        match authority {
            CallerAuthority::User => Some(MessageOrigin::User),
            CallerAuthority::Agent(identity) => Some(MessageOrigin::Agent {
                id: identity.agent_id.clone(),
                name: identity.name.clone(),
            }),
            CallerAuthority::None => None,
        }
    }

    fn peer_send(
        &self,
        request: &Request,
        authority: &CallerAuthority,
        rt: &tokio::runtime::Handle,
    ) -> Response {
        let Some(origin) = Self::origin(authority) else {
            return Response::unauthorized(&request.id);
        };
        let target = request
            .args
            .get("to")
            .or_else(|| request.args.get("target"))
            .cloned()
            .unwrap_or_default();
        let text = request
            .args
            .get("text")
            .or_else(|| request.args.get("message"))
            .cloned()
            .unwrap_or_default();
        let Some(card) = self.resolve(&target) else {
            return Response::fail(
                &request.id,
                ErrorCode::NotFound,
                "Agent or message not found.",
                None,
            );
        };
        let message = match prepare_message(
            MessageTarget {
                id: &card.id,
                name: &card.name,
                provider: &card.provider,
            },
            &text,
            request.args.get("conversation_id").map(String::as_str),
            request.args.get("reply_to").map(String::as_str),
            &origin,
        ) {
            Ok(message) => message,
            Err(error) => return peer_fail(&request.id, error),
        };
        if !rt.block_on(self.store.save_peer_message(&message)) {
            return Response::unavailable(&request.id, "Peer state could not be stored.");
        }
        Response::ok(
            &request.id,
            Some("Peer message queued.".into()),
            Some(json!({ "messageID": message.id })),
        )
    }

    fn agent_inbox(
        &self,
        request: &Request,
        authority: &CallerAuthority,
        rt: &tokio::runtime::Handle,
    ) -> Response {
        let CallerAuthority::Agent(identity) = authority else {
            return Response::unauthorized(&request.id);
        };
        let candidates = rt
            .block_on(self.store.load_peer_messages(&PeerMessageQuery {
                target_agent_id: Some(identity.agent_id.clone()),
                limit: Some(50),
                unread_only: true,
                non_terminal_only: true,
                ..PeerMessageQuery::default()
            }))
            .unwrap_or_default();
        let ids: Vec<String> = candidates
            .iter()
            .map(|message| message.id.clone())
            .collect();
        let pulled = rt
            .block_on(self.store.mark_peer_inbox_read(&identity.agent_id, &ids))
            .unwrap_or_default();
        Response::ok(
            &request.id,
            Some(format!("{} peer message(s).", pulled.len())),
            Some(Value::Array(pulled.iter().map(message_object).collect())),
        )
    }

    fn peer_complete(
        &self,
        request: &Request,
        authority: &CallerAuthority,
        rt: &tokio::runtime::Handle,
    ) -> Response {
        let status = match request.args.get("status").map(String::as_str) {
            Some("processing") => PeerMessageStatus::Processing,
            Some("complete") => PeerMessageStatus::Complete,
            Some("failed") => PeerMessageStatus::Failed,
            _ => {
                return Response::fail(
                    &request.id,
                    ErrorCode::InvalidArgs,
                    "status must be processing, complete, or failed.",
                    None,
                )
            }
        };
        let Some(message_id) = request
            .args
            .get("id")
            .or_else(|| request.args.get("message_id"))
        else {
            return Response::fail(
                &request.id,
                ErrorCode::InvalidArgs,
                "message_id is missing.",
                None,
            );
        };
        let Some(message) = rt
            .block_on(self.store.load_peer_message(message_id))
            .ok()
            .flatten()
        else {
            return Response::fail(
                &request.id,
                ErrorCode::NotFound,
                "Agent or message not found.",
                None,
            );
        };
        if let CallerAuthority::Agent(identity) = authority {
            if message.target_agent_id != identity.agent_id {
                return Response::fail(
                    &request.id,
                    ErrorCode::Unauthorized,
                    "Permission denied.",
                    None,
                );
            }
            if message.inbox_read_at.is_none() {
                return Response::fail(
                    &request.id,
                    ErrorCode::Conflict,
                    "Read paintade_inbox first — only the inbox pull accepts the message.",
                    None,
                );
            }
        }
        match rt.block_on(self.store.complete_peer_message(
            message_id,
            status,
            message.status,
            request.args.get("error").map(String::as_str),
            unix_now(),
        )) {
            Ok(outcome) => {
                let updated = outcome.message;
                Response::ok(
                    &request.id,
                    Some(format!("Message is {}.", updated.status.as_str())),
                    Some(message_object(&updated)),
                )
            }
            Err(PeerError::Conflict(text)) => {
                Response::fail(&request.id, ErrorCode::Conflict, text, None)
            }
            Err(PeerError::NotFound) => Response::fail(
                &request.id,
                ErrorCode::NotFound,
                "Agent or message not found.",
                None,
            ),
            Err(_) => Response::unavailable(&request.id, "Peer state could not be stored."),
        }
    }

    fn memory_write(
        &self,
        request: &Request,
        authority: &CallerAuthority,
        rt: &tokio::runtime::Handle,
    ) -> Response {
        let (author_id, author_name) = match authority {
            CallerAuthority::User => (None, "user".to_string()),
            CallerAuthority::Agent(identity) => {
                (Some(identity.agent_id.clone()), identity.name.clone())
            }
            CallerAuthority::None => return Response::unauthorized(&request.id),
        };
        let scope = request
            .args
            .get("scope")
            .and_then(|raw| PeerMemoryScope::from_sql(raw));
        let (Some(scope), Some(key), Some(value)) = (
            scope,
            request.args.get("key").cloned(),
            request.args.get("value").cloned(),
        ) else {
            return Response::fail(
                &request.id,
                ErrorCode::InvalidArgs,
                "scope, key, and value are required.",
                None,
            );
        };
        let requested = request
            .args
            .get("scope_id")
            .or_else(|| request.args.get("conversation_id"))
            .cloned();
        let scope_id = match scope {
            PeerMemoryScope::Shared => SHARED_MEMORY_SCOPE_ID.to_string(),
            PeerMemoryScope::Thread => match requested {
                Some(id) => id,
                None => {
                    return Response::fail(
                        &request.id,
                        ErrorCode::InvalidArgs,
                        "Thread memory requires a conversation_id.",
                        None,
                    )
                }
            },
            PeerMemoryScope::Agent => match authority {
                CallerAuthority::Agent(identity) => {
                    if let Some(requested) = &requested {
                        if requested != &identity.agent_id {
                            return Response::fail(
                                &request.id,
                                ErrorCode::Unauthorized,
                                "Agents may write only their own agent memory.",
                                None,
                            );
                        }
                    }
                    identity.agent_id.clone()
                }
                CallerAuthority::User => match requested {
                    Some(id) => id,
                    None => {
                        return Response::fail(
                            &request.id,
                            ErrorCode::InvalidArgs,
                            "Agent memory requires an agent_id.",
                            None,
                        )
                    }
                },
                CallerAuthority::None => unreachable!("unauthorized returned above"),
            },
        };
        let now = unix_now();
        let entry = PeerMemoryEntry {
            id: format!("mem_{}", self.spawned.fetch_add(1, Ordering::SeqCst)),
            scope,
            scope_id,
            key,
            value,
            author_agent_id: author_id,
            author_name,
            created_at: now,
            updated_at: now,
        };
        if rt.block_on(self.store.save_peer_memory(&entry)) {
            Response::ok(
                &request.id,
                Some("Memory stored.".into()),
                Some(memory_object(&entry)),
            )
        } else {
            Response::unavailable(&request.id, "Peer state could not be stored.")
        }
    }

    /// The app's spawn mints a fresh bridge identity for the new PTY env;
    /// the fake registers the identity and queues the optional first task
    /// the same way, minus the terminal.
    fn peer_spawn(
        &self,
        request: &Request,
        authority: &CallerAuthority,
        rt: &tokio::runtime::Handle,
    ) -> Response {
        let Some(origin) = Self::origin(authority) else {
            return Response::unauthorized(&request.id);
        };
        let provider = request
            .args
            .get("provider")
            .map(|raw| raw.trim().to_ascii_lowercase())
            .unwrap_or_default();
        if provider.is_empty() || provider == "terminal" {
            return Response::fail(
                &request.id,
                ErrorCode::InvalidArgs,
                "Provider is missing or unknown.",
                None,
            );
        }
        let ordinal = self.spawned.fetch_add(1, Ordering::SeqCst);
        let id = format!("agent-spawned-{ordinal}");
        let name = request
            .args
            .get("name")
            .map(|raw| raw.trim())
            .filter(|raw| !raw.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("Spawned {ordinal}"));
        self.registry
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .register(&id, &name, false);
        self.agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                id.clone(),
                AgentSnapshot {
                    id: id.clone(),
                    name: name.clone(),
                    provider: provider.clone(),
                    state: "ready".into(),
                    capability: "native-mcp".into(),
                    orchestrator: false,
                    workspace: None,
                    failure_kind: None,
                    failure_reason: None,
                },
            );
        if let Some(task) = request
            .args
            .get("task")
            .filter(|text| !should_drop_invented_startup_task(text.as_str()))
        {
            let message = match prepare_message(
                MessageTarget {
                    id: &id,
                    name: &name,
                    provider: &provider,
                },
                task,
                request.args.get("conversation_id").map(String::as_str),
                None,
                &origin,
            ) {
                Ok(message) => message,
                Err(error) => return peer_fail(&request.id, error),
            };
            if !rt.block_on(self.store.save_peer_message(&message)) {
                return Response::unavailable(&request.id, "Peer state could not be stored.");
            }
        }
        Response::ok(
            &request.id,
            Some("Agent is starting.".into()),
            Some(json!({ "id": id, "name": name })),
        )
    }
}

fn peer_fail(id: &str, error: PeerError) -> Response {
    match error {
        PeerError::Unauthorized => {
            Response::fail(id, ErrorCode::Unauthorized, "Permission denied.", None)
        }
        PeerError::InvalidArgs(message) => {
            Response::fail(id, ErrorCode::InvalidArgs, message, None)
        }
        PeerError::NotFound => {
            Response::fail(id, ErrorCode::NotFound, "Agent or message not found.", None)
        }
        PeerError::Conflict(message) => Response::fail(id, ErrorCode::Conflict, message, None),
        PeerError::Persistence | PeerError::Delivery(_) => {
            Response::unavailable(id, "Peer state could not be stored.")
        }
    }
}

/// Fields drop in declaration order: the server stops and joins its sweep
/// thread first, then the runtime the handler blocked on, then the shared
/// state, and the bridge directory is removed last.
struct Rig {
    server: BridgeServer,
    runtime: Runtime,
    host: Arc<FakeHost>,
    bridge_dir: PathBuf,
    session: ProcessIdentity,
    _dir: TempDir,
}

fn start_rig() -> Rig {
    let dir = TempDir::new().expect("tempdir");
    let bridge_dir = dir.path().join("bridge");
    let runtime = Runtime::new().expect("runtime");
    let store = runtime
        .block_on(async { Arc::new(SessionStore::open(dir.path().join("sessions.db")).await) });
    let host = Arc::new(FakeHost {
        store: Arc::clone(&store),
        ctx: DispatchContext::new(store),
        agents: Mutex::new(BTreeMap::new()),
        registry: Arc::new(Mutex::new(BridgeAgentRegistry::new())),
        spawned: AtomicUsize::new(0),
    });
    let handler: Handler = {
        let host = Arc::clone(&host);
        let handle = runtime.handle().clone();
        Arc::new(move |request, authority| host.handle(&request, &authority, &handle))
    };
    let mut server = BridgeServer::new(
        &bridge_dir,
        paintade_bridge::make_token(),
        Arc::clone(&host.registry),
        handler,
    );
    server.start().expect("bridge start");
    let session = SystemLiveness.current().expect("test process identity");
    Rig {
        server,
        runtime,
        host,
        bridge_dir,
        session,
        _dir: dir,
    }
}

impl Rig {
    fn add_agent(&self, id: &str, name: &str, provider: &str) -> String {
        self.host
            .agents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                id.to_string(),
                AgentSnapshot {
                    id: id.into(),
                    name: name.into(),
                    provider: provider.into(),
                    state: "ready".into(),
                    capability: "native-mcp".into(),
                    orchestrator: false,
                    workspace: None,
                    failure_kind: None,
                    failure_reason: None,
                },
            );
        self.host
            .registry
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .register(id, name, false)
    }

    fn agent_env(&self, token: &str, agent_id: &str) -> Vec<(String, String)> {
        vec![
            ("PAINTADE_AGENT_TOKEN".into(), token.to_string()),
            ("PAINTADE_AGENT_ID".into(), agent_id.to_string()),
            ("PAINTADE_SESSION_PID".into(), self.session.pid.to_string()),
            ("PAINTADE_SESSION_START".into(), self.session.start.clone()),
            (
                "PAINTADE_BRIDGE_DIR".into(),
                self.bridge_dir.to_string_lossy().into_owned(),
            ),
        ]
    }

    fn block_on<F: std::future::Future>(&self, future: F) -> F::Output {
        self.runtime.handle().block_on(future)
    }
}

struct McpChild {
    child: Child,
    stdin: Option<ChildStdin>,
    lines: mpsc::Receiver<String>,
    next_id: u64,
}

impl McpChild {
    fn spawn(env: &[(String, String)]) -> Self {
        let mut command = cleared_command(&mcp_binary());
        command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        for (key, value) in env {
            command.env(key, value);
        }
        let mut child = command.spawn().expect("paintade-mcp spawns");
        let stdin = child.stdin.take().expect("stdin pipe");
        let stdout = child.stdout.take().expect("stdout pipe");
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                match line {
                    Ok(line) => {
                        if tx.send(line).is_err() {
                            break;
                        }
                    }
                    Err(_) => break,
                }
            }
        });
        Self {
            child,
            stdin: Some(stdin),
            lines: rx,
            next_id: 0,
        }
    }

    /// Writes one JSON-RPC request and waits for its response, kicking the
    /// file-RPC sweep so the exchange does not wait out the 2s interval.
    fn rpc(&mut self, server: &BridgeServer, method: &str, params: Value) -> Value {
        self.next_id += 1;
        let id = self.next_id;
        let request = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        let stdin = self.stdin.as_mut().expect("open stdin");
        writeln!(stdin, "{request}").expect("write request");
        stdin.flush().expect("flush request");
        let deadline = Instant::now() + Duration::from_secs(45);
        loop {
            match self.lines.recv_timeout(Duration::from_millis(150)) {
                Ok(line) => {
                    let value: Value =
                        serde_json::from_str(&line).expect("valid JSON-RPC line from paintade-mcp");
                    if value.get("id") == Some(&json!(id)) {
                        return value;
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    server.kick();
                    assert!(Instant::now() < deadline, "timed out waiting for {method}");
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    panic!("paintade-mcp closed stdout during {method}")
                }
            }
        }
    }

    fn call_tool(&mut self, server: &BridgeServer, name: &str, arguments: Value) -> Value {
        self.rpc(
            server,
            "tools/call",
            json!({"name": name, "arguments": arguments}),
        )
    }
}

impl Drop for McpChild {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn tool_text(response: &Value) -> &str {
    response["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or("")
}

fn tool_ok(response: &Value) -> bool {
    response["result"]["isError"] == json!(false)
}

#[test]
fn stdio_mcp_requires_an_agent_token() {
    ensure_paintade_cli();
    let status = cleared_command(&mcp_binary())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .expect("paintade-mcp runs");
    assert_eq!(status.code(), Some(77), "agent-only exit code");
}

#[test]
fn stdio_mcp_full_peer_lifecycle() {
    ensure_paintade_cli();
    let mut rig = start_rig();
    let nemi_token = rig.add_agent("agent-nemi", "Nemi", "claude");
    rig.add_agent("agent-keno", "Keno", "codex");
    let mut mcp = McpChild::spawn(&rig.agent_env(&nemi_token, "agent-nemi"));

    // initialize — protocol negotiation and idle-until-wake instructions.
    let init = mcp.rpc(
        &rig.server,
        "initialize",
        json!({"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "e2e", "version": "0"}}),
    );
    assert_eq!(init["result"]["protocolVersion"], json!("2025-06-18"));
    assert_eq!(init["result"]["serverInfo"]["name"], json!("paintade"));
    assert!(init["result"]["instructions"]
        .as_str()
        .unwrap_or("")
        .contains("Stay idle"));

    // tools/list — the eleven peer tools, no role-bound board verbs.
    let list = mcp.rpc(&rig.server, "tools/list", json!({}));
    let names: Vec<&str> = list["result"]["tools"]
        .as_array()
        .expect("tools array")
        .iter()
        .filter_map(|tool| tool["name"].as_str())
        .collect();
    assert_eq!(names.len(), 11, "tool list: {names:?}");
    for expected in [
        "paintade_list_agents",
        "paintade_browser",
        "paintade_spawn",
        "paintade_send",
        "paintade_inbox",
        "paintade_memory_write",
        "paintade_memory_read",
        "paintade_memory_search",
    ] {
        assert!(names.contains(&expected), "missing {expected}");
    }
    assert!(!names
        .iter()
        .any(|name| name.contains("assign") || name.contains("board")));

    // paintade_list_agents — both live cards visible.
    let agents = mcp.call_tool(&rig.server, "paintade_list_agents", json!({}));
    assert!(tool_ok(&agents), "{}", tool_text(&agents));
    let agent_data = agents["result"]["structuredContent"]["data"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    assert_eq!(agent_data.len(), 2);
    assert!(agent_data.iter().any(|a| a["name"] == json!("Keno")));

    // paintade_send to self — refused before it ever becomes a message.
    let selfish = mcp.call_tool(
        &rig.server,
        "paintade_send",
        json!({"to": "Nemi", "text": "note to self"}),
    );
    assert!(!tool_ok(&selfish));
    assert!(tool_text(&selfish).contains("cannot send a peer message to yourself"));

    // paintade_send to a different peer — queued durably.
    let sent = mcp.call_tool(
        &rig.server,
        "paintade_send",
        json!({"to": "Keno", "text": "take the parser half", "conversation_id": "thread-7"}),
    );
    assert!(tool_ok(&sent), "{}", tool_text(&sent));
    let message_id = sent["result"]["structuredContent"]["data"]["messageID"]
        .as_str()
        .expect("messageID")
        .to_string();

    // paintade_get_message — the sender may read its own message.
    let got = mcp.call_tool(
        &rig.server,
        "paintade_get_message",
        json!({"message_id": message_id}),
    );
    assert!(tool_ok(&got), "{}", tool_text(&got));
    assert_eq!(
        got["result"]["structuredContent"]["data"]["targetAgentID"],
        json!("agent-keno")
    );

    // paintade_inbox as Nemi — empty, nothing consumed.
    let empty_inbox = mcp.call_tool(&rig.server, "paintade_inbox", json!({}));
    assert!(tool_ok(&empty_inbox), "{}", tool_text(&empty_inbox));

    // Queue two messages to Nemi directly in the store, then pull them
    // through MCP — the consuming pull marks them delivered+read so
    // complete is legal afterwards.
    let inbound = paintade_core::PeerMessage {
        id: "msg-inbound-1".into(),
        sender_agent_id: Some("agent-keno".into()),
        sender_name: "Keno".into(),
        target_agent_id: "agent-nemi".into(),
        target_name: "Nemi".into(),
        body: "review the diff".into(),
        conversation_id: Some("thread-7".into()),
        reply_to_id: None,
        status: PeerMessageStatus::Queued,
        created_at: unix_now(),
        delivered_at: None,
        inbox_read_at: None,
        completed_at: None,
        error: None,
    };
    let second = paintade_core::PeerMessage {
        id: "msg-inbound-2".into(),
        ..inbound.clone()
    };
    assert!(rig.block_on(rig.host.store.save_peer_message(&inbound)));
    assert!(rig.block_on(rig.host.store.save_peer_message(&second)));

    // Completing a message the inbox pull has not accepted is a conflict.
    let premature = mcp.call_tool(
        &rig.server,
        "paintade_complete_message",
        json!({"message_id": "msg-inbound-2", "status": "complete"}),
    );
    assert!(!tool_ok(&premature));
    assert!(
        tool_text(&premature).contains("inbox"),
        "{}",
        tool_text(&premature)
    );

    let inbox = mcp.call_tool(&rig.server, "paintade_inbox", json!({"limit": 10}));
    assert!(tool_ok(&inbox), "{}", tool_text(&inbox));
    let pulled = inbox["result"]["structuredContent"]["data"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    assert_eq!(pulled.len(), 2, "inbox pull: {pulled:?}");

    let completed = mcp.call_tool(
        &rig.server,
        "paintade_complete_message",
        json!({"message_id": "msg-inbound-1", "status": "complete"}),
    );
    assert!(tool_ok(&completed), "{}", tool_text(&completed));
    assert!(tool_text(&completed).contains("complete"));

    // Completing a message addressed to a different agent is denied.
    let foreign = mcp.call_tool(
        &rig.server,
        "paintade_complete_message",
        json!({"message_id": message_id, "status": "complete"}),
    );
    assert!(!tool_ok(&foreign));

    // paintade_memory_write / read / search — shared scope round trip.
    let write = mcp.call_tool(
        &rig.server,
        "paintade_memory_write",
        json!({"scope": "shared", "key": "deploy-plan", "value": "ship the canvas build first"}),
    );
    assert!(tool_ok(&write), "{}", tool_text(&write));
    let read = mcp.call_tool(
        &rig.server,
        "paintade_memory_read",
        json!({"scope": "shared", "key": "deploy-plan"}),
    );
    assert!(tool_ok(&read), "{}", tool_text(&read));
    assert!(tool_text(&read).contains("ship the canvas"));
    let search = mcp.call_tool(
        &rig.server,
        "paintade_memory_search",
        json!({"query": "canvas"}),
    );
    assert!(tool_ok(&search), "{}", tool_text(&search));
    assert!(tool_text(&search).contains("deploy-plan"));

    // paintade_spawn — registers a fresh peer and queues its first task.
    let spawned = mcp.call_tool(
        &rig.server,
        "paintade_spawn",
        json!({"provider": "codex", "name": "Rubble", "task": "own the parser half"}),
    );
    assert!(tool_ok(&spawned), "{}", tool_text(&spawned));
    let spawned_id = spawned["result"]["structuredContent"]["data"]["id"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    assert!(!spawned_id.is_empty());
    let queued_to_spawned = rig
        .block_on(rig.host.store.load_peer_messages(&PeerMessageQuery {
            target_agent_id: Some(spawned_id),
            unread_only: true,
            ..PeerMessageQuery::default()
        }))
        .unwrap_or_default();
    assert_eq!(queued_to_spawned.len(), 1, "spawn task must be queued");
    assert_eq!(queued_to_spawned[0].body, "own the parser half");

    // Unknown tool and unknown method both fail cleanly.
    let unknown_tool = mcp.call_tool(&rig.server, "paintade_assign", json!({}));
    assert!(!tool_ok(&unknown_tool));
    let unknown_method = mcp.rpc(&rig.server, "resources/list", json!({}));
    assert_eq!(unknown_method["error"]["code"], json!(-32601));

    // EOF on stdin ends the server cleanly.
    mcp.stdin.take();
    let status = mcp.child.wait().expect("wait");
    assert_eq!(status.code(), Some(0));

    rig.server.stop();
}

#[test]
fn stdio_mcp_rejects_unregistered_and_stale_tokens() {
    ensure_paintade_cli();
    let mut rig = start_rig();
    let nemi_token = rig.add_agent("agent-nemi", "Nemi", "claude");

    // A well-formed but unregistered token: initialize works (auth lives at
    // the bridge), every tool call comes back unauthorized.
    let impostor_env = rig.agent_env(&"f".repeat(64), "agent-impostor");
    let mut impostor = McpChild::spawn(&impostor_env);
    impostor.rpc(&rig.server, "initialize", json!({}));
    let denied = impostor.call_tool(&rig.server, "paintade_list_agents", json!({}));
    assert!(!tool_ok(&denied));
    assert!(
        tool_text(&denied).contains("Access denied"),
        "{}",
        tool_text(&denied)
    );

    // The same valid token with a dead session identity: the CLI refuses to
    // send it at all — the request never reaches the bridge.
    let mut stale_env = rig.agent_env(&nemi_token, "agent-nemi");
    stale_env.retain(|(key, _)| key != "PAINTADE_SESSION_START");
    stale_env.push(("PAINTADE_SESSION_START".into(), "definitely-stale".into()));
    let mut stale = McpChild::spawn(&stale_env);
    stale.rpc(&rig.server, "initialize", json!({}));
    let stale_call = stale.call_tool(&rig.server, "paintade_list_agents", json!({}));
    assert!(!tool_ok(&stale_call));
    assert!(
        tool_text(&stale_call).contains("stale"),
        "{}",
        tool_text(&stale_call)
    );

    rig.server.stop();
}

#[test]
fn cli_user_session_json_grants_user_authority() {
    ensure_paintade_cli();
    let mut rig = start_rig();
    rig.add_agent("agent-nemi", "Nemi", "claude");

    // The user shell path: no PAINTADE_* identity env at all — the CLI reads
    // session.json, verifies the live process identity, and gets User rights.
    let output = cleared_command(&paintade_cli())
        .env(
            "PAINTADE_BRIDGE_DIR",
            rig.bridge_dir.to_string_lossy().into_owned(),
        )
        .arg("agents")
        .arg("--json")
        .output()
        .expect("paintade agents runs");
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let envelope: Value = serde_json::from_slice(&output.stdout).expect("envelope JSON on stdout");
    assert_eq!(envelope["ok"], json!(true));
    assert_eq!(envelope["data"][0]["name"], json!("Nemi"));

    rig.server.stop();
}
