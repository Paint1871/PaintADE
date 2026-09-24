//! Read-only bridge verbs shared by the CLI and host dispatcher.
//!
//! The standalone bridge dispatcher remains intentionally read-only. The Tauri
//! host intercepts mutating commands and routes them through the same core
//! store, safety gate, and PTY delivery paths.

use std::sync::{Arc, Mutex};

use paintade_core::{
    clamp_inbox_limit, clamp_memory_limit, clean, is_reserved_memory_key, memory_search_matches,
    PeerError, PeerMemoryQuery, PeerMemoryScope, PeerMessageQuery, PeerStoreOutcome, SessionStore,
    DEFAULT_INBOX_LIMIT, MAX_INBOX_LIMIT, MAX_KEY_LENGTH, MEMORY_QUERY_LIMIT_MAX,
    MEMORY_READ_DEFAULT_LIMIT,
};
use serde_json::Value;

use crate::codec::{
    fitting_prefix_len, Command, ErrorCode, Request, Response, MAXIMUM_RESPONSE_PAYLOAD_BYTES,
};
use crate::identity::CallerAuthority;
use crate::payload::{agent_object, memory_object, message_object};

pub const UNAVAILABLE_MESSAGE: &str = "This command is not available in this PaintADE build.";
const PERSISTENCE_MESSAGE: &str = "Peer state could not be stored.";

pub use crate::payload::AgentSnapshot;

#[derive(Clone)]
pub struct DispatchContext {
    pub store: Arc<SessionStore>,
    pub agents: Arc<Mutex<Vec<AgentSnapshot>>>,
}

impl DispatchContext {
    pub fn new(store: Arc<SessionStore>) -> Self {
        Self {
            store,
            agents: Arc::new(Mutex::new(Vec::new())),
        }
    }

    pub fn set_agents(&self, agents: Vec<AgentSnapshot>) {
        if let Ok(mut guard) = self.agents.lock() {
            *guard = agents;
        }
    }
}

pub async fn dispatch(
    request: &Request,
    authority: CallerAuthority,
    ctx: &DispatchContext,
) -> Response {
    let Some(command) = request.command() else {
        return Response::unknown_command(&request.id);
    };
    match command {
        Command::Agents => list_agents(&request.id, ctx),
        Command::PeerInbox => peer_inbox(request, authority, ctx).await,
        Command::PeerGet => peer_get(request, authority, ctx).await,
        Command::MemoryRead => memory_read(request, authority, ctx, false).await,
        Command::MemorySearch => memory_read(request, authority, ctx, true).await,
        Command::PeerSend
        | Command::PeerSpawn
        | Command::PeerComplete
        | Command::MemoryWrite
        | Command::Preview
        | Command::Browser
        | Command::Focus
        | Command::Spawn
        | Command::Assign
        | Command::Result
        | Command::Collect
        | Command::Board => Response::unavailable(&request.id, UNAVAILABLE_MESSAGE),
    }
}

fn list_agents(id: &str, ctx: &DispatchContext) -> Response {
    let agents = ctx
        .agents
        .lock()
        .map(|guard| guard.clone())
        .unwrap_or_default();
    let mut objects: Vec<Value> = agents.iter().map(agent_object).collect();
    objects.truncate(fitting_prefix_len(&objects, MAXIMUM_RESPONSE_PAYLOAD_BYTES));
    let message = if objects.len() < agents.len() {
        format!(
            "{} of {} agent(s) shown — the response hit the bridge size limit.",
            objects.len(),
            agents.len()
        )
    } else {
        format!("{} agent(s) open.", agents.len())
    };
    Response::ok(id, Some(message), Some(Value::Array(objects)))
}

async fn peer_inbox(
    request: &Request,
    authority: CallerAuthority,
    ctx: &DispatchContext,
) -> Response {
    match authority {
        CallerAuthority::User => {}
        CallerAuthority::Agent(_) => {
            return Response::unavailable(&request.id, UNAVAILABLE_MESSAGE);
        }
        CallerAuthority::None => return Response::unauthorized(&request.id),
    }
    if !ctx.store.is_operational().await {
        return Response::unavailable(&request.id, PERSISTENCE_MESSAGE);
    }
    let limit = parse_limit(
        request.args.get("limit"),
        DEFAULT_INBOX_LIMIT,
        MAX_INBOX_LIMIT,
    );
    let query = PeerMessageQuery {
        limit: Some(limit),
        newest_first: true,
        ..PeerMessageQuery::default()
    };
    match ctx.store.load_peer_messages(&query).await {
        Ok(messages) => {
            // The dump is non-consuming, so truncation only hides rows until
            // the caller narrows the query — never loses them.
            let mut objects: Vec<Value> = messages.iter().map(message_object).collect();
            objects.truncate(fitting_prefix_len(&objects, MAXIMUM_RESPONSE_PAYLOAD_BYTES));
            let message = if messages.is_empty() {
                "Inbox is empty.".to_string()
            } else if objects.len() < messages.len() {
                format!(
                    "{} of {} peer message(s) shown — the response hit the bridge size limit; narrow the result with --limit or peer_get.",
                    objects.len(),
                    messages.len()
                )
            } else {
                format!("{} peer message(s).", messages.len())
            };
            Response::ok(&request.id, Some(message), Some(Value::Array(objects)))
        }
        Err(_) => Response::unavailable(&request.id, PERSISTENCE_MESSAGE),
    }
}

async fn peer_get(
    request: &Request,
    authority: CallerAuthority,
    ctx: &DispatchContext,
) -> Response {
    if matches!(authority, CallerAuthority::None) {
        return Response::unauthorized(&request.id);
    }
    let Some(id) = clean(request.args.get("id").map(String::as_str), 160) else {
        return Response::fail(
            &request.id,
            ErrorCode::InvalidArgs,
            "message_id is missing.",
            None,
        );
    };
    if !ctx.store.is_operational().await {
        return Response::unavailable(&request.id, PERSISTENCE_MESSAGE);
    }
    match ctx.store.load_peer_message(&id).await {
        Ok(Some(message)) => {
            if let CallerAuthority::Agent(identity) = &authority {
                let allowed = message.target_agent_id == identity.agent_id
                    || message.sender_agent_id.as_deref() == Some(identity.agent_id.as_str());
                if !allowed {
                    return Response::fail(
                        &request.id,
                        ErrorCode::Unauthorized,
                        "Permission denied.",
                        None,
                    );
                }
            }
            Response::ok(&request.id, None, Some(message_object(&message)))
        }
        Ok(None) => map_peer_error(
            &request.id,
            PeerStoreOutcome::load_miss(ctx.store.is_operational().await),
        ),
        Err(_) => Response::unavailable(&request.id, PERSISTENCE_MESSAGE),
    }
}

async fn memory_read(
    request: &Request,
    authority: CallerAuthority,
    ctx: &DispatchContext,
    is_search: bool,
) -> Response {
    if matches!(authority, CallerAuthority::None) {
        return Response::unauthorized(&request.id);
    }
    if !valid_optional(request, "scope", 20)
        || !valid_optional(request, "scope_id", 160)
        || !valid_optional(request, "conversation_id", 160)
        || !valid_optional(request, "key", MAX_KEY_LENGTH)
        || !valid_optional(request, "query", 2_000)
    {
        return Response::fail(
            &request.id,
            ErrorCode::InvalidArgs,
            "Memory arguments are invalid.",
            None,
        );
    }
    let scope_id = clean(request.args.get("scope_id").map(String::as_str), 160);
    let conversation_id = clean(request.args.get("conversation_id").map(String::as_str), 160);
    if let (Some(scope_id), Some(conversation_id)) = (&scope_id, &conversation_id) {
        if scope_id != conversation_id {
            return Response::fail(
                &request.id,
                ErrorCode::InvalidArgs,
                "scope_id and conversation_id cannot differ.",
                None,
            );
        }
    }
    let scope_raw = clean(request.args.get("scope").map(String::as_str), 20);
    let scope = match scope_raw.as_deref() {
        None => None,
        Some(raw) => match PeerMemoryScope::from_sql(raw) {
            Some(scope) => Some(scope),
            None => {
                return Response::fail(
                    &request.id,
                    ErrorCode::InvalidArgs,
                    "scope must be shared, thread, or agent.",
                    None,
                );
            }
        },
    };
    if !ctx.store.is_operational().await {
        return Response::unavailable(&request.id, PERSISTENCE_MESSAGE);
    }
    let key = clean(request.args.get("key").map(String::as_str), MAX_KEY_LENGTH);
    let query_text = if is_search {
        clean(request.args.get("query").map(String::as_str), 2_000)
    } else {
        None
    };
    if is_search && query_text.is_none() {
        return Response::fail(
            &request.id,
            ErrorCode::InvalidArgs,
            "query is required.",
            None,
        );
    }
    let limit = parse_limit(
        request.args.get("limit"),
        MEMORY_READ_DEFAULT_LIMIT,
        MEMORY_QUERY_LIMIT_MAX,
    );
    // Agent reads are scoped and de-reserved in SQL: filtering in memory
    // after the LIMIT lets foreign private rows consume the result slots
    // (crowding out visible entries), and an exact `key=` fetch would
    // otherwise bypass the reserved-key filter entirely.
    let visible_to_agent = match &authority {
        CallerAuthority::Agent(identity) => Some(identity.agent_id.clone()),
        _ => None,
    };
    let store_query = PeerMemoryQuery {
        scope,
        scope_id: scope_id.or(conversation_id),
        key: key.clone(),
        query: None,
        limit: Some(200),
        visible_to_agent: visible_to_agent.clone(),
        exclude_reserved: visible_to_agent.is_some(),
    };
    let entries = match ctx.store.query_peer_memory(&store_query).await {
        Ok(entries) => entries,
        Err(_) => return Response::unavailable(&request.id, PERSISTENCE_MESSAGE),
    };
    if !ctx.store.is_operational().await {
        return Response::unavailable(&request.id, PERSISTENCE_MESSAGE);
    }
    let scoped: Vec<_> = match &authority {
        CallerAuthority::User => entries,
        CallerAuthority::Agent(identity) => entries
            .into_iter()
            .filter(|entry| {
                entry.scope == PeerMemoryScope::Shared
                    || entry.scope == PeerMemoryScope::Thread
                    || (entry.scope == PeerMemoryScope::Agent
                        && entry.scope_id == identity.agent_id)
            })
            .collect(),
        CallerAuthority::None => return Response::unauthorized(&request.id),
    };
    let visible = if key.as_ref().is_some_and(|value| !value.is_empty()) {
        scoped
    } else if let Some(query_text) = query_text {
        memory_search_matches(&scoped, &query_text)
    } else {
        scoped
            .into_iter()
            .filter(|entry| !is_reserved_memory_key(&entry.key))
            .collect()
    };
    let limit = clamp_memory_limit(limit) as usize;
    let clipped: Vec<_> = visible.into_iter().take(limit).collect();
    let mut objects: Vec<Value> = clipped.iter().map(memory_object).collect();
    objects.truncate(fitting_prefix_len(&objects, MAXIMUM_RESPONSE_PAYLOAD_BYTES));
    let message = (objects.len() < clipped.len()).then(|| {
        format!(
            "{} of {} memory entries shown — the response hit the bridge size limit; narrow the query with --limit, --key, or --scope.",
            objects.len(),
            clipped.len()
        )
    });
    Response::ok(&request.id, message, Some(Value::Array(objects)))
}

fn valid_optional(request: &Request, key: &str, max: usize) -> bool {
    match request.args.get(key) {
        None => true,
        Some(value) => clean(Some(value.as_str()), max).is_some(),
    }
}

fn parse_limit(raw: Option<&String>, default: i32, max: i32) -> i32 {
    let parsed = raw
        .and_then(|text| text.parse::<i32>().ok())
        .unwrap_or(default);
    if raw.is_some() && max == MAX_INBOX_LIMIT {
        return clamp_inbox_limit(parsed);
    }
    parsed.clamp(1, max)
}

fn map_peer_error(id: &str, error: PeerError) -> Response {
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
        PeerError::Persistence => Response::unavailable(id, PERSISTENCE_MESSAGE),
        PeerError::Delivery(message) => Response::unavailable(id, message),
    }
}
