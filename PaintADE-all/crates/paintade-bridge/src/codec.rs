//! Bridge v1 request/response codec. Do not bump `v` for additive verbs.

use std::collections::BTreeMap;

use serde_json::{Map, Number, Value};

pub const VERSION: i32 = 1;
pub const MAXIMUM_REQUEST_BYTES: usize = 128 * 1024;
pub const MAXIMUM_RESPONSE_BYTES: usize = 512 * 1024;
pub const MAXIMUM_RESPONSE_PAYLOAD_BYTES: usize = 480 * 1024;
pub const REQUEST_SUFFIX: &str = ".req.json";
pub const RESPONSE_SUFFIX: &str = ".res.json";
pub const MAX_ID_LEN: usize = 64;
pub const MAX_TOKEN_LEN: usize = 128;
pub const MAX_CMD_LEN: usize = 80;
pub const MAX_ARGS: usize = 32;
pub const MAX_ARG_KEY_LEN: usize = 80;
/// Characters, not bytes — the wire contract must match the semantic field
/// limits (`peer_send` body ≤ 12_000 chars, memory value ≤ 20_000 chars).
/// A byte cap here would reject legal multibyte args as malformed before
/// they reach validation, and anything past the largest field limit is
/// rejected with a precise invalidArgs downstream instead.
pub const MAX_ARG_VALUE_CHARS: usize = 20_000;
pub const MAX_AGENT_ID_LEN: usize = 160;
pub const TOKEN_HEX_LEN: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorCode {
    Malformed,
    Unauthorized,
    UnknownCommand,
    InvalidArgs,
    NotFound,
    Conflict,
    Unavailable,
}

impl ErrorCode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Malformed => "malformed",
            Self::Unauthorized => "unauthorized",
            Self::UnknownCommand => "unknownCommand",
            Self::InvalidArgs => "invalidArgs",
            Self::NotFound => "notFound",
            Self::Conflict => "conflict",
            Self::Unavailable => "unavailable",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "malformed" => Some(Self::Malformed),
            "unauthorized" => Some(Self::Unauthorized),
            "unknownCommand" => Some(Self::UnknownCommand),
            "invalidArgs" => Some(Self::InvalidArgs),
            "notFound" => Some(Self::NotFound),
            "conflict" => Some(Self::Conflict),
            "unavailable" => Some(Self::Unavailable),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Command {
    Agents,
    Preview,
    Browser,
    Focus,
    Spawn,
    Assign,
    Result,
    Collect,
    Board,
    PeerSpawn,
    PeerSend,
    PeerInbox,
    PeerGet,
    PeerComplete,
    MemoryWrite,
    MemoryRead,
    MemorySearch,
}

impl Command {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Agents => "agents",
            Self::Preview => "preview",
            Self::Browser => "browser",
            Self::Focus => "focus",
            Self::Spawn => "spawn",
            Self::Assign => "assign",
            Self::Result => "result",
            Self::Collect => "collect",
            Self::Board => "board",
            Self::PeerSpawn => "peer_spawn",
            Self::PeerSend => "peer_send",
            Self::PeerInbox => "peer_inbox",
            Self::PeerGet => "peer_get",
            Self::PeerComplete => "peer_complete",
            Self::MemoryWrite => "memory_write",
            Self::MemoryRead => "memory_read",
            Self::MemorySearch => "memory_search",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "agents" => Some(Self::Agents),
            "preview" => Some(Self::Preview),
            "browser" => Some(Self::Browser),
            "focus" => Some(Self::Focus),
            "spawn" => Some(Self::Spawn),
            "assign" => Some(Self::Assign),
            "result" => Some(Self::Result),
            "collect" => Some(Self::Collect),
            "board" => Some(Self::Board),
            "peer_spawn" => Some(Self::PeerSpawn),
            "peer_send" => Some(Self::PeerSend),
            "peer_inbox" => Some(Self::PeerInbox),
            "peer_get" => Some(Self::PeerGet),
            "peer_complete" => Some(Self::PeerComplete),
            "memory_write" => Some(Self::MemoryWrite),
            "memory_read" => Some(Self::MemoryRead),
            "memory_search" => Some(Self::MemorySearch),
            _ => None,
        }
    }

    pub fn is_board(self) -> bool {
        matches!(
            self,
            Self::Spawn | Self::Assign | Self::Result | Self::Collect | Self::Board
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Request {
    pub id: String,
    pub token: String,
    pub agent_id: Option<String>,
    pub cmd: String,
    pub args: BTreeMap<String, String>,
    pub wants_json: bool,
}

impl Request {
    pub fn command(&self) -> Option<Command> {
        Command::parse(&self.cmd)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Response {
    pub id: String,
    pub ok: bool,
    pub error: Option<ErrorCode>,
    pub message: Option<String>,
    pub data: Option<Value>,
}

impl Response {
    pub fn ok(id: impl Into<String>, message: Option<String>, data: Option<Value>) -> Self {
        Self {
            id: id.into(),
            ok: true,
            error: None,
            message,
            data,
        }
    }

    pub fn fail(
        id: impl Into<String>,
        error: ErrorCode,
        message: impl Into<String>,
        data: Option<Value>,
    ) -> Self {
        Self {
            id: id.into(),
            ok: false,
            error: Some(error),
            message: Some(message.into()),
            data,
        }
    }

    pub fn malformed(id: impl Into<String>) -> Self {
        Self::fail(
            id,
            ErrorCode::Malformed,
            "The request could not be read.",
            None,
        )
    }

    pub fn unauthorized(id: impl Into<String>) -> Self {
        Self::fail(
            id,
            ErrorCode::Unauthorized,
            "Access denied: no valid token — without authorization there are no user rights.",
            None,
        )
    }

    pub fn unknown_command(id: impl Into<String>) -> Self {
        Self::fail(id, ErrorCode::UnknownCommand, "Unknown command.", None)
    }

    pub fn unavailable(id: impl Into<String>, message: impl Into<String>) -> Self {
        Self::fail(id, ErrorCode::Unavailable, message, None)
    }
}

pub fn is_request_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_ID_LEN
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

pub fn decode_request(data: &[u8]) -> Option<Request> {
    let json: Value = serde_json::from_slice(data).ok()?;
    let obj = json.as_object()?;
    let v = obj.get("v")?.as_i64()?;
    if v != i64::from(VERSION) {
        return None;
    }
    let id = obj.get("id")?.as_str()?;
    if !is_request_id(id) {
        return None;
    }
    let token = obj.get("token")?.as_str()?;
    if token.len() > MAX_TOKEN_LEN {
        return None;
    }
    let cmd = obj.get("cmd")?.as_str()?;
    if cmd.is_empty() || cmd.len() > MAX_CMD_LEN {
        return None;
    }
    let mut args = BTreeMap::new();
    if let Some(raw_args) = obj.get("args") {
        let map = raw_args.as_object()?;
        if map.len() > MAX_ARGS {
            return None;
        }
        for (key, value) in map {
            if key.is_empty() || key.len() > MAX_ARG_KEY_LEN {
                return None;
            }
            let string_value = match value {
                Value::String(text) => text.clone(),
                Value::Number(number) => number_to_string(number),
                _ => return None,
            };
            if string_value.chars().count() > MAX_ARG_VALUE_CHARS {
                return None;
            }
            args.insert(key.clone(), string_value);
        }
    }
    let agent_id = match obj.get("agentID") {
        None => None,
        Some(Value::String(text)) if text.is_empty() => None,
        Some(Value::String(text)) if text.len() <= MAX_AGENT_ID_LEN => Some(text.clone()),
        Some(Value::String(_)) => return None,
        Some(_) => return None,
        // absent is fine; null is not a string
    };
    let wants_json = match obj.get("json") {
        None => false,
        Some(Value::Bool(flag)) => *flag,
        Some(_) => return None,
    };
    Some(Request {
        id: id.to_string(),
        token: token.to_string(),
        agent_id,
        cmd: cmd.to_string(),
        args,
        wants_json,
    })
}

pub fn encode_request(request: &Request) -> Vec<u8> {
    let mut obj = Map::new();
    if let Some(agent_id) = &request.agent_id {
        obj.insert("agentID".into(), Value::String(agent_id.clone()));
    }
    let args = request
        .args
        .iter()
        .map(|(k, v)| (k.clone(), Value::String(v.clone())))
        .collect();
    obj.insert("args".into(), Value::Object(args));
    obj.insert("cmd".into(), Value::String(request.cmd.clone()));
    obj.insert("id".into(), Value::String(request.id.clone()));
    obj.insert("json".into(), Value::Bool(request.wants_json));
    obj.insert("token".into(), Value::String(request.token.clone()));
    obj.insert("v".into(), Value::Number(Number::from(VERSION)));
    serde_json::to_vec(&Value::Object(obj)).unwrap_or_default()
}

pub fn encode_response(response: &Response) -> Vec<u8> {
    let payload = match encode_payload(response.data.as_ref()) {
        Payload::Missing => None,
        Payload::Bytes(bytes) => Some(bytes),
        Payload::Invalid => {
            return encode_response_body(
                &Response::unavailable(
                    response.id.clone(),
                    "The response payload was invalid or exceeded the bridge size limit.",
                ),
                None,
            );
        }
    };
    let encoded = encode_response_body(response, payload.as_deref());
    if encoded.len() <= MAXIMUM_RESPONSE_BYTES {
        encoded
    } else {
        encode_response_body(
            &Response::unavailable(
                response.id.clone(),
                "The response exceeded the bridge size limit.",
            ),
            None,
        )
    }
}

pub fn decode_response(data: &[u8]) -> Option<Response> {
    let json: Value = serde_json::from_slice(data).ok()?;
    let obj = json.as_object()?;
    let v = obj.get("v")?.as_i64()?;
    if v != i64::from(VERSION) {
        return None;
    }
    let id = obj.get("id")?.as_str()?.to_string();
    let ok = obj.get("ok")?.as_bool()?;
    let error = match obj.get("error") {
        None => None,
        Some(Value::String(code)) => Some(ErrorCode::parse(code)?),
        Some(_) => return None,
    };
    let message = match obj.get("message") {
        None => None,
        Some(Value::String(text)) => Some(text.clone()),
        Some(_) => return None,
    };
    let data = obj.get("data").cloned();
    Some(Response {
        id,
        ok,
        error,
        message,
        data,
    })
}

enum Payload {
    Missing,
    Bytes(Vec<u8>),
    Invalid,
}

fn encode_payload(data: Option<&Value>) -> Payload {
    let Some(data) = data else {
        return Payload::Missing;
    };
    match bounded_json(data, MAXIMUM_RESPONSE_PAYLOAD_BYTES) {
        Some(bytes) if !bytes.is_empty() => Payload::Bytes(bytes),
        _ => Payload::Invalid,
    }
}

fn encode_response_body(response: &Response, payload: Option<&[u8]>) -> Vec<u8> {
    let mut obj = Map::new();
    if let Some(error) = response.error {
        obj.insert("error".into(), Value::String(error.as_str().to_string()));
    }
    obj.insert("id".into(), Value::String(response.id.clone()));
    if let Some(message) = &response.message {
        obj.insert("message".into(), Value::String(message.clone()));
    }
    obj.insert("ok".into(), Value::Bool(response.ok));
    obj.insert("v".into(), Value::Number(Number::from(VERSION)));
    let mut encoded = serde_json::to_vec(&Value::Object(obj)).unwrap_or_default();
    let Some(payload) = payload else {
        return encoded;
    };
    if encoded.last() != Some(&b'}') {
        return encoded;
    }
    encoded.pop();
    encoded.extend_from_slice(b",\"data\":");
    encoded.extend_from_slice(payload);
    encoded.push(b'}');
    encoded
}

/// Count of leading `items` whose serialized JSON array stays within
/// `budget` bytes. List responses (inbox, memory, agents) truncate to this
/// prefix *before* encoding — an element count alone cannot guarantee the
/// wire size, and a response that cannot be encoded must never be built.
pub fn fitting_prefix_len(items: &[Value], budget: usize) -> usize {
    // '[' + items joined by ',' + ']'
    let mut size = 2usize;
    let mut count = 0usize;
    for item in items {
        let Ok(encoded) = serde_json::to_vec(item) else {
            break;
        };
        let separator = usize::from(count > 0);
        if size + separator + encoded.len() > budget {
            break;
        }
        size += separator + encoded.len();
        count += 1;
    }
    count
}

/// Stops once the byte budget is exhausted so oversized graphs never materialize.
pub fn bounded_json(value: &Value, maximum_bytes: usize) -> Option<Vec<u8>> {
    if maximum_bytes == 0 {
        return None;
    }
    let mut writer = BoundedJsonWriter {
        maximum_bytes,
        data: Vec::new(),
    };
    if writer.append(value, 0) && !writer.data.is_empty() {
        Some(writer.data)
    } else {
        None
    }
}

struct BoundedJsonWriter {
    maximum_bytes: usize,
    data: Vec<u8>,
}

impl BoundedJsonWriter {
    fn append(&mut self, value: &Value, depth: usize) -> bool {
        if depth > 32 {
            return false;
        }
        match value {
            Value::Object(map) => {
                if !self.append_ascii("{") {
                    return false;
                }
                for (index, (key, child)) in map.iter().enumerate() {
                    if index > 0 && !self.append_ascii(",") {
                        return false;
                    }
                    if !self.append_scalar(&Value::String(key.clone()))
                        || !self.append_ascii(":")
                        || !self.append(child, depth + 1)
                    {
                        return false;
                    }
                }
                self.append_ascii("}")
            }
            Value::Array(items) => {
                if !self.append_ascii("[") {
                    return false;
                }
                for (index, child) in items.iter().enumerate() {
                    if index > 0 && !self.append_ascii(",") {
                        return false;
                    }
                    if !self.append(child, depth + 1) {
                        return false;
                    }
                }
                self.append_ascii("]")
            }
            Value::Null => self.append_ascii("null"),
            other => self.append_scalar(other),
        }
    }

    fn append_scalar(&mut self, value: &Value) -> bool {
        let Ok(encoded) = serde_json::to_vec(value) else {
            return false;
        };
        if self.data.len() + encoded.len() > self.maximum_bytes {
            return false;
        }
        self.data.extend_from_slice(&encoded);
        true
    }

    fn append_ascii(&mut self, value: &str) -> bool {
        let encoded = value.as_bytes();
        if self.data.len() + encoded.len() > self.maximum_bytes {
            return false;
        }
        self.data.extend_from_slice(encoded);
        true
    }
}

fn number_to_string(number: &Number) -> String {
    if let Some(value) = number.as_i64() {
        return value.to_string();
    }
    if let Some(value) = number.as_u64() {
        return value.to_string();
    }
    number.to_string()
}

pub fn audit_shape(raw: Option<&str>) -> String {
    let Some(raw) = raw else {
        return String::new();
    };
    let stripped: String = raw.chars().filter(|ch| !ch.is_control()).collect();
    stripped.trim().chars().take(80).collect()
}
