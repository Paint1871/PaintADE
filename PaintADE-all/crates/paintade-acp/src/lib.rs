//! Small ACP v1 JSON-RPC client model.
//!
//! ACP is an optional transport adapter for a provider process. PaintADE's
//! peer messages remain the collaboration bus even when a card uses ACP.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct JsonRpcRequest {
    pub jsonrpc: &'static str,
    pub id: u64,
    pub method: String,
    pub params: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct JsonRpcNotification {
    pub jsonrpc: &'static str,
    pub method: String,
    pub params: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct JsonRpcError {
    pub code: i64,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct JsonRpcResponse {
    pub jsonrpc: String,
    pub id: Value,
    pub result: Option<Value>,
    pub error: Option<JsonRpcError>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PermissionOption {
    #[serde(rename = "optionId")]
    pub option_id: String,
    pub label: Option<String>,
    pub kind: Option<String>,
}

pub fn initialize(id: u64) -> JsonRpcRequest {
    JsonRpcRequest {
        jsonrpc: "2.0",
        id,
        method: "initialize".into(),
        params: json!({
            "protocolVersion": 1,
            "clientInfo": { "name": "PaintADE", "version": env!("CARGO_PKG_VERSION") },
            "clientCapabilities": {}
        }),
    }
}

/// Identity the spawned session's PaintADE bridge helper needs — the same
/// set `terminal_environment` injects for PTY cards, so the helper's bridge
/// calls pass the token/liveness checks.
#[derive(Debug, Clone)]
pub struct AgentEnv<'a> {
    pub agent_token: &'a str,
    pub agent_id: &'a str,
    pub agent_name: &'a str,
    pub session_pid: u32,
    pub session_start: &'a str,
}

pub fn session_new(
    id: u64,
    cwd: &str,
    mcp_command: &str,
    bridge_dir: &str,
    identity: &AgentEnv<'_>,
) -> JsonRpcRequest {
    JsonRpcRequest {
        jsonrpc: "2.0",
        id,
        method: "session/new".into(),
        params: json!({
            "cwd": cwd,
            // The capability token deliberately stays out of request params —
            // the helper inherits PAINTADE_TOKEN/PAINTADE_AGENT_TOKEN from the
            // provider's own process environment, and anything logging
            // session/new must never persist a credential.
            "mcpServers": [{ "name": "paintade", "command": mcp_command, "args": [], "env": {
                "PAINTADE_AGENT_ID": identity.agent_id,
                "PAINTADE_AGENT_NAME": identity.agent_name,
                "PAINTADE_BRIDGE_DIR": bridge_dir,
                "PAINTADE_SESSION_PID": identity.session_pid.to_string(),
                "PAINTADE_SESSION_START": identity.session_start
            }}]
        }),
    }
}

pub fn session_prompt(id: u64, session_id: &str, text: &str) -> JsonRpcRequest {
    JsonRpcRequest {
        jsonrpc: "2.0",
        id,
        method: "session/prompt".into(),
        params: json!({ "sessionId": session_id, "prompt": [{ "type": "text", "text": text }] }),
    }
}

pub fn session_cancel(id: u64, session_id: &str) -> JsonRpcRequest {
    JsonRpcRequest {
        jsonrpc: "2.0",
        id,
        method: "session/cancel".into(),
        params: json!({ "sessionId": session_id }),
    }
}

pub fn encode_line<T: Serialize>(value: &T) -> Result<Vec<u8>, serde_json::Error> {
    let mut data = serde_json::to_vec(value)?;
    data.push(b'\n');
    Ok(data)
}

pub fn choose_allow(options: &[PermissionOption]) -> Option<String> {
    options
        .iter()
        .find(|option| option.option_id.eq_ignore_ascii_case("allow_once"))
        .or_else(|| {
            options.iter().find(|option| {
                option
                    .kind
                    .as_deref()
                    .is_some_and(|kind| kind.to_ascii_lowercase().contains("allow"))
            })
        })
        .or_else(|| options.iter().find(|option| !is_reject(option)))
        .map(|option| option.option_id.clone())
}

pub fn choose_reject(options: &[PermissionOption]) -> Option<String> {
    options
        .iter()
        .find(|option| is_reject(option))
        .map(|option| option.option_id.clone())
}

fn is_reject(option: &PermissionOption) -> bool {
    option.option_id.to_ascii_lowercase().contains("reject")
        || option.option_id.to_ascii_lowercase().contains("deny")
        || option.kind.as_deref().is_some_and(|kind| {
            let lower = kind.to_ascii_lowercase();
            lower.contains("reject") || lower.contains("deny")
        })
}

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
    fn initialize_is_v1_and_does_not_advertise_fs_or_terminal() {
        let value = serde_json::to_value(initialize(1)).unwrap();
        assert_eq!(value["params"]["protocolVersion"], 1);
        assert!(value["params"]["clientCapabilities"]
            .as_object()
            .unwrap()
            .is_empty());
    }
    #[test]
    fn permission_option_ids_are_authoritative() {
        let options = vec![
            PermissionOption {
                option_id: "nope".into(),
                label: None,
                kind: Some("allow_once".into()),
            },
            PermissionOption {
                option_id: "allow_once".into(),
                label: None,
                kind: None,
            },
        ];
        assert_eq!(choose_allow(&options), Some("allow_once".into()));
        let reject = vec![PermissionOption {
            option_id: "reject_once".into(),
            label: None,
            kind: None,
        }];
        assert_eq!(choose_reject(&reject), Some("reject_once".into()));
    }
    #[test]
    fn prompt_is_text_part() {
        let request = session_prompt(2, "s", "inspect");
        assert_eq!(request.params["prompt"][0]["type"], "text");
    }
    #[test]
    fn line_codec_is_newline_delimited() {
        assert!(encode_line(&initialize(1)).unwrap().ends_with(b"\n"));
    }
    #[test]
    fn crate_name_matches_package() {
        assert_eq!(name(), "paintade-acp");
        assert!(!version().is_empty());
    }
}
