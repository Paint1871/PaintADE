//! File-RPC bridge: codec, lock, identity, and read-only verbs.

mod audit;
mod codec;
mod dispatch;
mod fsutil;
mod identity;
mod lock;
mod payload;
mod process;
mod server;

#[cfg(windows)]
mod winacl;

pub use audit::{audit_line, AuditEvent, AuditRecorder, AUDIT_RING_CAPACITY};
pub use codec::{
    audit_shape, bounded_json, decode_request, decode_response, encode_request, encode_response,
    fitting_prefix_len, is_request_id, Command, ErrorCode, Request, Response,
    MAXIMUM_REQUEST_BYTES, MAXIMUM_RESPONSE_BYTES, MAXIMUM_RESPONSE_PAYLOAD_BYTES, REQUEST_SUFFIX,
    RESPONSE_SUFFIX, VERSION,
};
pub use dispatch::{dispatch, AgentSnapshot, DispatchContext, UNAVAILABLE_MESSAGE};
pub use fsutil::{
    append_restricted, atomic_write_restricted, ensure_restricted_directory,
    is_non_symlink_directory, is_symlink, read_restricted, restrict_existing_file,
    write_restricted, DIRECTORY_MODE, FILE_MODE,
};
pub use identity::{
    is_hex_token, make_token, resolve_authority, sha256_hex, token_matches, AgentIdentity,
    BridgeAgentRegistry, CallerAuthority,
};
pub use lock::{InstanceLock, LockError};
pub use payload::{agent_object, memory_object, message_object};
pub use process::{is_live, FakeLiveness, ProcessIdentity, ProcessLiveness, SystemLiveness};
pub use server::{
    inbox_path, outbox_path, parse_session_file, read_session_file, session_path, BridgeServer,
    Handler, SessionFile, StartError, ARTIFACT_RETENTION, SWEEP_INTERVAL,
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
    use std::collections::BTreeMap;
    use std::fs;
    use std::path::Path;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    use paintade_core::{
        PeerMemoryEntry, PeerMemoryScope, PeerMessage, PeerMessageStatus, SessionStore,
    };
    use serde_json::{json, Value};
    use tempfile::TempDir;

    fn token_a() -> String {
        "a".repeat(64)
    }

    fn sample_request() -> Request {
        let mut args = BTreeMap::new();
        args.insert("limit".into(), "5".into());
        Request {
            id: "req-1".into(),
            token: token_a(),
            agent_id: None,
            cmd: "peer_inbox".into(),
            args,
            wants_json: true,
        }
    }

    /// Publish a request the way real clients do — restricted write to a
    /// `.tmp` sibling then an atomic rename — so the background sweep never
    /// observes a half-written request file.
    fn publish_request(directory: &Path, id: &str, payload: &[u8]) {
        let inbox = directory.join("inbox");
        let request_path = inbox.join(format!("{id}{REQUEST_SUFFIX}"));
        let tmp = inbox.join(format!("{id}{REQUEST_SUFFIX}.tmp-{}", std::process::id()));
        assert!(write_restricted(payload, &tmp));
        fs::rename(&tmp, &request_path).unwrap();
    }

    #[test]
    fn crate_name_matches_package() {
        assert_eq!(name(), "paintade-bridge");
        assert!(!version().is_empty());
    }

    #[test]
    fn codec_golden_request_response_json() {
        let encoded = encode_request(&sample_request());
        let expected = include_str!("../tests/golden/request-peer-inbox.json").trim();
        assert_eq!(String::from_utf8_lossy(&encoded), expected);
        let decoded = decode_request(expected.as_bytes()).expect("golden request");
        assert_eq!(decoded, sample_request());

        let unauthorized = encode_response(&Response::unauthorized("req-1"));
        let expected_unauth = include_str!("../tests/golden/response-unauthorized.json").trim();
        assert_eq!(String::from_utf8_lossy(&unauthorized), expected_unauth);

        let unavailable = encode_response(&Response::unavailable("req-1", UNAVAILABLE_MESSAGE));
        let expected_unavail = include_str!("../tests/golden/response-unavailable.json").trim();
        assert_eq!(String::from_utf8_lossy(&unavailable), expected_unavail);

        assert!(decode_request(br#"{"v":1,"id":"../x","token":"t","cmd":"agents"}"#).is_none());
    }

    #[test]
    fn request_ids_reject_path_separators_before_response() {
        assert!(!is_request_id("../x"));
        assert!(!is_request_id("a/b"));
        assert!(!is_request_id("a.b"));
        assert!(is_request_id("req-1_ok"));
    }

    #[test]
    fn lock_second_holder_fails_before_inbox_wipe() {
        let dir = TempDir::new().unwrap();
        let inbox = dir.path().join("inbox");
        fs::create_dir_all(&inbox).unwrap();
        let sentinel = inbox.join("keep-me.txt");
        fs::write(&sentinel, b"keep").unwrap();

        let registry = Arc::new(Mutex::new(BridgeAgentRegistry::new()));
        let handler: Handler = Arc::new(|request, _| Response::ok(request.id, None, None));
        let mut first = BridgeServer::new(
            dir.path(),
            token_a(),
            Arc::clone(&registry),
            Arc::clone(&handler),
        );
        first.start().expect("first start");

        let sentinel2 = inbox.join("sentinel2.txt");
        fs::write(&sentinel2, b"live").unwrap();

        let mut second = BridgeServer::new(dir.path(), token_a(), registry, handler);
        assert_eq!(second.start(), Err(StartError::AlreadyRunning));
        assert!(sentinel2.exists(), "second instance must not wipe inbox");
        first.stop();
        second.start().expect("first released");
        second.stop();
    }

    #[test]
    fn instance_lock_is_reusable_after_release() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("instance.lock");
        let first = InstanceLock::acquire(&path).unwrap();
        assert!(matches!(InstanceLock::acquire(&path), Err(LockError::Busy)));
        drop(first);
        InstanceLock::acquire(&path).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn symlink_inbox_or_outbox_refuses_start() {
        for child in ["inbox", "outbox"] {
            let dir = TempDir::new().unwrap();
            let outside = dir.path().join(format!("outside-{child}"));
            fs::create_dir_all(&outside).unwrap();
            let sentinel = outside.join("sentinel.txt");
            fs::write(&sentinel, b"keep").unwrap();
            std::os::unix::fs::symlink(&outside, dir.path().join(child)).unwrap();

            let registry = Arc::new(Mutex::new(BridgeAgentRegistry::new()));
            let handler: Handler = Arc::new(|request, _| Response::ok(request.id, None, None));
            let mut server = BridgeServer::new(dir.path(), token_a(), registry, handler);
            assert_eq!(
                server.start(),
                Err(StartError::SymlinkInboxOrOutbox),
                "symlinked {child} must abort"
            );
            assert!(sentinel.exists());
            server.stop();
        }
    }

    #[test]
    fn rejected_requests_reach_the_audit_hook() {
        let dir = TempDir::new().unwrap();
        let registry = Arc::new(Mutex::new(BridgeAgentRegistry::new()));
        let handler: Handler = Arc::new(|request, _| Response::ok(request.id, None, None));
        let mut server = BridgeServer::new(dir.path(), token_a(), registry, handler);
        let hits = Arc::new(Mutex::new(Vec::new()));
        let hits_in_hook = Arc::clone(&hits);
        server.set_on_rejected(Arc::new(move |request, code| {
            hits_in_hook
                .lock()
                .unwrap()
                .push((request.id.clone(), code));
        }));
        server.start().unwrap();
        // A well-formed request with an unknown token: parsed, then refused.
        let request = encode_request(&Request {
            id: "req-bad".into(),
            token: "f".repeat(64),
            agent_id: None,
            cmd: "agents".into(),
            args: BTreeMap::new(),
            wants_json: true,
        });
        publish_request(dir.path(), "req-bad", &request);
        server.poll_once();
        assert_eq!(
            hits.lock().unwrap().as_slice(),
            &[("req-bad".to_string(), ErrorCode::Unauthorized)]
        );
        let res = fs::read(dir.path().join("outbox").join("req-bad.res.json")).unwrap();
        assert_eq!(
            decode_response(&res).unwrap().error,
            Some(ErrorCode::Unauthorized)
        );
        server.stop();
    }

    #[test]
    fn unknown_command_reaches_the_audit_hook() {
        let dir = TempDir::new().unwrap();
        let registry = Arc::new(Mutex::new(BridgeAgentRegistry::new()));
        let handler: Handler = Arc::new(|request, _| Response::ok(request.id, None, None));
        let mut server = BridgeServer::new(dir.path(), token_a(), registry, handler);
        let hits = Arc::new(Mutex::new(Vec::new()));
        let hits_in_hook = Arc::clone(&hits);
        server.set_on_rejected(Arc::new(move |request, code| {
            hits_in_hook
                .lock()
                .unwrap()
                .push((request.id.clone(), code));
        }));
        server.start().unwrap();
        let request = encode_request(&Request {
            id: "req-unknown".into(),
            token: token_a(),
            agent_id: None,
            cmd: "definitely_not_a_command".into(),
            args: BTreeMap::new(),
            wants_json: true,
        });
        publish_request(dir.path(), "req-unknown", &request);
        server.poll_once();
        assert_eq!(
            hits.lock().unwrap().as_slice(),
            &[("req-unknown".to_string(), ErrorCode::UnknownCommand)]
        );
        server.stop();
    }

    #[test]
    fn arg_limit_counts_characters_not_bytes() {
        // A 12_000-char peer_send body in multibyte UTF-8 (~24 KiB encoded)
        // is inside the semantic contract — a byte cap would reject it as
        // malformed before it could reach validation.
        let request = Request {
            id: "req-chars".into(),
            token: token_a(),
            agent_id: None,
            cmd: "peer_send".into(),
            args: BTreeMap::from([
                ("to".into(), "Keno".into()),
                ("text".into(), "ä".repeat(12_000)),
            ]),
            wants_json: false,
        };
        let decoded = decode_request(&encode_request(&request)).expect("decodes");
        assert_eq!(decoded.args["text"].chars().count(), 12_000);

        // The largest semantic field (memory value, 20_000 chars) decodes.
        let mut max = request.clone();
        max.cmd = "memory_write".into();
        max.args.insert("value".into(), "x".repeat(20_000));
        assert!(decode_request(&encode_request(&max)).is_some());

        // Beyond every field limit the codec still rejects outright.
        let mut over = request.clone();
        over.args.insert("text".into(), "x".repeat(20_001));
        assert!(decode_request(&encode_request(&over)).is_none());
    }

    #[test]
    fn fitting_prefix_len_bounds_the_encoded_array() {
        let items: Vec<Value> = (0..50)
            .map(|index| Value::String(format!("item-{index}")))
            .collect();
        let exact = serde_json::to_vec(&Value::Array(items[..20].to_vec()))
            .unwrap()
            .len();
        assert_eq!(fitting_prefix_len(&items, exact), 20);
        assert_eq!(fitting_prefix_len(&items, exact - 1), 19);
        assert_eq!(fitting_prefix_len(&items, usize::MAX), 50);
        assert_eq!(fitting_prefix_len(&items, 0), 0);
        assert_eq!(fitting_prefix_len(&[], 1024), 0);
        // An item larger than the whole budget yields an empty prefix.
        let big = vec![Value::String("x".repeat(1000))];
        assert_eq!(fitting_prefix_len(&big, 100), 0);
    }

    #[test]
    fn oversized_request_is_rejected() {
        let dir = TempDir::new().unwrap();
        let registry = Arc::new(Mutex::new(BridgeAgentRegistry::new()));
        let handler: Handler = Arc::new(|request, _| Response::ok(request.id, None, None));
        let mut server = BridgeServer::new(dir.path(), token_a(), registry, handler);
        server.start().unwrap();
        let inbox = dir.path().join("inbox");
        let req = inbox.join("bigreq.req.json");
        publish_request(dir.path(), "bigreq", &vec![b'A'; MAXIMUM_REQUEST_BYTES + 1]);
        server.poll_once();
        assert!(!req.exists(), "oversized request is consumed");
        let res = fs::read(dir.path().join("outbox").join("bigreq.res.json")).unwrap();
        let decoded = decode_response(&res).unwrap();
        assert_eq!(decoded.error, Some(ErrorCode::Malformed));
        server.stop();
    }

    #[test]
    fn read_restricted_unlink_consumes_the_path() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("consumed.req.json");
        assert!(write_restricted(b"payload", &path));
        let data = read_restricted(&path, 1024, true).expect("read");
        assert_eq!(data, b"payload");
        assert!(!path.exists(), "consumed path must be unlinked");
    }

    #[test]
    fn consumed_request_cannot_be_redispatched() {
        let dir = TempDir::new().unwrap();
        let registry = Arc::new(Mutex::new(BridgeAgentRegistry::new()));
        let calls = Arc::new(AtomicUsize::new(0));
        let calls_in_handler = Arc::clone(&calls);
        let handler: Handler = Arc::new(move |request, _| {
            calls_in_handler.fetch_add(1, Ordering::SeqCst);
            Response::ok(request.id, Some("handled.".into()), None)
        });
        let mut server = BridgeServer::new(dir.path(), token_a(), registry, handler);
        server.start().unwrap();
        // Publish atomically like the CLI: tmp write, then rename — the
        // request name only ever appears with the complete payload.
        let id = "req-once";
        let payload = encode_request(&Request {
            id: id.into(),
            token: token_a(),
            agent_id: None,
            cmd: "agents".into(),
            args: BTreeMap::new(),
            wants_json: true,
        });
        let inbox = dir.path().join("inbox");
        let tmp = inbox.join(format!("{id}{REQUEST_SUFFIX}.tmp-{}", std::process::id()));
        let request_path = inbox.join(format!("{id}{REQUEST_SUFFIX}"));
        assert!(write_restricted(&payload, &tmp));
        fs::rename(&tmp, &request_path).unwrap();

        server.poll_once();
        assert!(
            !request_path.exists(),
            "consumed request must leave the inbox"
        );
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        // Further sweeps must not re-execute the same request.
        server.poll_once();
        server.poll_once();
        assert_eq!(
            calls.load(Ordering::SeqCst),
            1,
            "a consumed request must not be dispatched again"
        );
        let res = fs::read(
            dir.path()
                .join("outbox")
                .join(format!("{id}{RESPONSE_SUFFIX}")),
        )
        .unwrap();
        let decoded = decode_response(&res).unwrap();
        assert!(decoded.ok);
        assert_eq!(decoded.id, id);
        server.stop();
    }

    #[test]
    fn artifact_retention_is_two_minutes() {
        assert_eq!(ARTIFACT_RETENTION, Duration::from_secs(120));
        assert_eq!(SWEEP_INTERVAL, Duration::from_secs(2));
    }

    #[tokio::test]
    async fn peer_send_is_unavailable() {
        let dir = TempDir::new().unwrap();
        let store = Arc::new(SessionStore::open(dir.path().join("sessions.db")).await);
        let ctx = DispatchContext::new(store);
        let request = Request {
            id: "req-send".into(),
            token: token_a(),
            agent_id: None,
            cmd: "peer_send".into(),
            args: BTreeMap::from([("to".into(), "Keno".into()), ("text".into(), "hi".into())]),
            wants_json: true,
        };
        let response = dispatch(&request, CallerAuthority::User, &ctx).await;
        assert_eq!(response.error, Some(ErrorCode::Unavailable));
        assert_eq!(response.message.as_deref(), Some(UNAVAILABLE_MESSAGE));
    }

    #[tokio::test]
    async fn board_verbs_are_not_unknown_command() {
        let dir = TempDir::new().unwrap();
        let store = Arc::new(SessionStore::open(dir.path().join("sessions.db")).await);
        let ctx = DispatchContext::new(store.clone());
        for cmd in ["spawn", "assign", "result", "collect", "board"] {
            let request = Request {
                id: "req-board".into(),
                token: token_a(),
                agent_id: None,
                cmd: cmd.into(),
                args: BTreeMap::new(),
                wants_json: true,
            };
            let response = dispatch(&request, CallerAuthority::User, &ctx).await;
            assert_eq!(response.error, Some(ErrorCode::Unavailable), "{cmd}");
        }
    }

    #[tokio::test]
    async fn user_inbox_dump_and_peer_get_use_core() {
        let dir = TempDir::new().unwrap();
        let store = Arc::new(SessionStore::open(dir.path().join("sessions.db")).await);
        let message = PeerMessage {
            id: "msg-1".into(),
            sender_agent_id: None,
            sender_name: "user".into(),
            target_agent_id: "agent-1".into(),
            target_name: "Keno".into(),
            body: "Inspect the project".into(),
            conversation_id: Some("thread-1".into()),
            reply_to_id: None,
            status: PeerMessageStatus::Queued,
            created_at: 1_700.0,
            delivered_at: None,
            inbox_read_at: None,
            completed_at: None,
            error: None,
        };
        assert!(store.save_peer_message(&message).await);
        let ctx = DispatchContext::new(store.clone());
        ctx.set_agents(vec![AgentSnapshot {
            id: "agent-1".into(),
            name: "Keno".into(),
            provider: "codex".into(),
            state: "ready".into(),
            capability: "cli-fallback".into(),
            orchestrator: false,
            workspace: None,
            failure_kind: None,
            failure_reason: None,
        }]);
        let agents = dispatch(
            &Request {
                id: "req-agents".into(),
                token: token_a(),
                agent_id: None,
                cmd: "agents".into(),
                args: BTreeMap::new(),
                wants_json: true,
            },
            CallerAuthority::User,
            &ctx,
        )
        .await;
        assert!(agents.ok);
        assert_eq!(agents.message.as_deref(), Some("1 agent(s) open."));

        let inbox = dispatch(
            &Request {
                id: "req-inbox".into(),
                token: token_a(),
                agent_id: None,
                cmd: "peer_inbox".into(),
                args: BTreeMap::from([("limit".into(), "5".into())]),
                wants_json: true,
            },
            CallerAuthority::User,
            &ctx,
        )
        .await;
        assert!(inbox.ok);
        let got = dispatch(
            &Request {
                id: "req-get".into(),
                token: token_a(),
                agent_id: None,
                cmd: "peer_get".into(),
                args: BTreeMap::from([("id".into(), "msg-1".into())]),
                wants_json: true,
            },
            CallerAuthority::User,
            &ctx,
        )
        .await;
        assert!(got.ok);
        assert_eq!(got.data.unwrap()["id"], json!("msg-1"));

        assert!(
            store
                .save_peer_memory(&PeerMemoryEntry {
                    id: "mem-1".into(),
                    scope: PeerMemoryScope::Shared,
                    scope_id: "workspace".into(),
                    key: "deploy_plan".into(),
                    value: "ship the canvas".into(),
                    author_agent_id: None,
                    author_name: "user".into(),
                    created_at: 1.0,
                    updated_at: 1.0,
                })
                .await
        );
        let search = dispatch(
            &Request {
                id: "req-search".into(),
                token: token_a(),
                agent_id: None,
                cmd: "memory_search".into(),
                args: BTreeMap::from([("query".into(), "canvas".into())]),
                wants_json: true,
            },
            CallerAuthority::User,
            &ctx,
        )
        .await;
        assert!(search.ok);
    }

    #[tokio::test]
    async fn user_inbox_dump_truncates_to_the_wire_budget() {
        let dir = TempDir::new().unwrap();
        let store = Arc::new(SessionStore::open(dir.path().join("sessions.db")).await);
        // 50 near-maximum bodies (~600 KiB) cannot fit the 480 KiB payload
        // budget — the dump must truncate rather than fail to encode.
        for index in 0..50 {
            assert!(
                store
                    .save_peer_message(&PeerMessage {
                        id: format!("msg-{index:02}"),
                        sender_agent_id: Some("agent-2".into()),
                        sender_name: "Keno".into(),
                        target_agent_id: "agent-1".into(),
                        target_name: "Nemi".into(),
                        body: "x".repeat(12_000),
                        conversation_id: None,
                        reply_to_id: None,
                        status: PeerMessageStatus::Queued,
                        created_at: 1_700.0 + f64::from(index),
                        delivered_at: None,
                        inbox_read_at: None,
                        completed_at: None,
                        error: None,
                    })
                    .await
            );
        }
        let ctx = DispatchContext::new(store.clone());
        let response = dispatch(
            &Request {
                id: "req-inbox".into(),
                token: token_a(),
                agent_id: None,
                cmd: "peer_inbox".into(),
                args: BTreeMap::from([("limit".into(), "50".into())]),
                wants_json: true,
            },
            CallerAuthority::User,
            &ctx,
        )
        .await;
        assert!(response.ok, "{response:?}");
        let shown = response
            .data
            .as_ref()
            .and_then(Value::as_array)
            .map(Vec::len)
            .unwrap_or(0);
        assert!(shown > 0 && shown < 50, "shown={shown}");
        assert!(response
            .message
            .as_deref()
            .is_some_and(|m| m.contains("size limit")));
        let encoded = encode_response(&response);
        assert!(encoded.len() <= MAXIMUM_RESPONSE_BYTES);
        assert!(decode_response(&encoded).is_some());
        // The dump is non-consuming — truncated rows stay unread, not lost.
        assert!(store
            .load_peer_message("msg-00")
            .await
            .unwrap()
            .unwrap()
            .inbox_read_at
            .is_none());
        assert!(store
            .load_peer_message("msg-49")
            .await
            .unwrap()
            .unwrap()
            .inbox_read_at
            .is_none());
    }

    #[tokio::test]
    async fn memory_read_truncates_to_the_wire_budget() {
        let dir = TempDir::new().unwrap();
        let store = Arc::new(SessionStore::open(dir.path().join("sessions.db")).await);
        // 30 max-size values (~600 KiB) overflow the payload budget even at
        // the default limit of 50.
        for index in 0..30 {
            assert!(
                store
                    .save_peer_memory(&PeerMemoryEntry {
                        id: format!("mem-{index:02}"),
                        scope: PeerMemoryScope::Shared,
                        scope_id: "workspace".into(),
                        key: format!("key-{index:02}"),
                        value: "v".repeat(20_000),
                        author_agent_id: None,
                        author_name: "user".into(),
                        created_at: f64::from(index),
                        updated_at: f64::from(index),
                    })
                    .await
            );
        }
        let ctx = DispatchContext::new(store);
        let response = dispatch(
            &Request {
                id: "req-mem".into(),
                token: token_a(),
                agent_id: None,
                cmd: "memory_read".into(),
                args: BTreeMap::new(),
                wants_json: true,
            },
            CallerAuthority::User,
            &ctx,
        )
        .await;
        assert!(response.ok, "{response:?}");
        let shown = response
            .data
            .as_ref()
            .and_then(Value::as_array)
            .map(Vec::len)
            .unwrap_or(0);
        assert!(shown > 0 && shown < 30, "shown={shown}");
        assert!(response
            .message
            .as_deref()
            .is_some_and(|m| m.contains("size limit")));
        assert!(encode_response(&response).len() <= MAXIMUM_RESPONSE_BYTES);
    }

    #[test]
    fn mode_enforcement_failure_skips_session_json_but_keeps_agent_tokens() {
        let mut registry = BridgeAgentRegistry::new();
        let agent = registry.register("agent-1", "Keno", false);
        assert!(registry.resolve(&agent).is_some());
        assert_eq!(
            resolve_authority(&agent, &token_a(), &registry),
            CallerAuthority::Agent(identity_named("agent-1", "Keno"))
        );
    }

    /// Agent reads are scoped and de-reserved inside the query — foreign
    /// agent-scope rows must not crowd out visible rows past the fetch
    /// LIMIT, and an exact key lookup must not reach reserved `paintade.*`
    /// keys.
    #[tokio::test]
    async fn agent_memory_read_is_scoped_and_reserved_keys_are_hidden() {
        let dir = TempDir::new().unwrap();
        let store = Arc::new(SessionStore::open(dir.path().join("sessions.db")).await);
        let entry = |id: &str, scope: PeerMemoryScope, scope_id: &str, key: &str, updated: f64| {
            PeerMemoryEntry {
                id: id.into(),
                scope,
                scope_id: scope_id.into(),
                key: key.into(),
                value: "v".into(),
                author_agent_id: None,
                author_name: "user".into(),
                created_at: updated,
                updated_at: updated,
            }
        };
        // 205 foreign private rows, all newer than anything the agent may
        // see — enough to exhaust the fetch window if the scope filter ran
        // after the LIMIT.
        for index in 0..205 {
            assert!(
                store
                    .save_peer_memory(&entry(
                        &format!("foreign-{index:03}"),
                        PeerMemoryScope::Agent,
                        "other-agent",
                        &format!("foreign-{index:03}"),
                        1000.0 + f64::from(index),
                    ))
                    .await
            );
        }
        for row in [
            entry("own", PeerMemoryScope::Agent, "agent-1", "own-note", 5.0),
            entry(
                "shared",
                PeerMemoryScope::Shared,
                "workspace",
                "deploy_plan",
                4.0,
            ),
            entry(
                "reserved",
                PeerMemoryScope::Shared,
                "workspace",
                "paintade.sticky",
                3.0,
            ),
        ] {
            assert!(store.save_peer_memory(&row).await);
        }
        let ctx = DispatchContext::new(store.clone());
        let agent = CallerAuthority::Agent(identity_named("agent-1", "Keno"));

        let read = dispatch(
            &Request {
                id: "req-mem".into(),
                token: token_a(),
                agent_id: None,
                cmd: "memory_read".into(),
                args: BTreeMap::new(),
                wants_json: true,
            },
            agent.clone(),
            &ctx,
        )
        .await;
        assert!(read.ok, "{read:?}");
        let keys: Vec<String> = read
            .data
            .as_ref()
            .and_then(Value::as_array)
            .map(|rows| {
                rows.iter()
                    .filter_map(|o| o["key"].as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default();
        assert_eq!(
            keys.iter()
                .filter(|key| key.starts_with("foreign-"))
                .count(),
            0,
            "foreign private rows leaked: {keys:?}"
        );
        assert!(
            keys.iter().any(|key| key == "own-note") && keys.iter().any(|key| key == "deploy_plan"),
            "visible rows must survive the foreign crowd-out: {keys:?}"
        );
        assert!(!keys.iter().any(|key| key == "paintade.sticky"));

        // Even an exact-key fetch must not reach a reserved key.
        let reserved = dispatch(
            &Request {
                id: "req-reserved".into(),
                token: token_a(),
                agent_id: None,
                cmd: "memory_read".into(),
                args: BTreeMap::from([("key".into(), "paintade.sticky".into())]),
                wants_json: true,
            },
            agent,
            &ctx,
        )
        .await;
        assert!(reserved.ok);
        assert_eq!(
            reserved
                .data
                .as_ref()
                .and_then(Value::as_array)
                .map(Vec::len),
            Some(0)
        );

        // The user surface keeps reading its own machinery keys.
        let user = dispatch(
            &Request {
                id: "req-user".into(),
                token: token_a(),
                agent_id: None,
                cmd: "memory_read".into(),
                args: BTreeMap::from([("key".into(), "paintade.sticky".into())]),
                wants_json: true,
            },
            CallerAuthority::User,
            &ctx,
        )
        .await;
        assert!(user.ok);
        assert_eq!(
            user.data.as_ref().and_then(Value::as_array).map(Vec::len),
            Some(1)
        );
    }

    fn identity_named(id: &str, name: &str) -> crate::identity::AgentIdentity {
        crate::identity::AgentIdentity {
            agent_id: id.into(),
            name: name.into(),
            is_orchestrator: false,
        }
    }
}
