//! Grok Realtime tool surface — the `paintade_*` function set the voice model
//! may call. Ported from `GrokRealtimeVoice.swift` minus the image-tray
//! surface, which is unsupported in this build; every handler funnels into
//! the same host methods as typed commands and MCP, so the shared
//! confirmation slot and all gates apply unchanged.

use serde_json::{json, Map, Value};
use tauri::AppHandle;

use crate::host::{DesktopHost, PreviewArgs, SendArgs};

/// Port of `GrokRealtimeVoiceController.sessionInstructions` — the model
/// contract (never invent state, never self-approve, confirm gates), minus
/// the image-tray sentences: image references are unsupported in this build
/// and the schema no longer advertises them.
pub const SESSION_INSTRUCTIONS: &str = "You are the PaintADE Voice Concierge: the natural voice interface between the user and their PaintADE agent fleet. You are not an orchestrator and not a worker. Opening an agent only starts an idle card. Omit task on paintade_spawn_agent and do not call paintade_send unless the user explicitly assigned work in this same request. Never invent a welcome, inbox-check, initialize, or PaintADE-peer briefing. Do not call tools at session start, and do not poll list_agents, inbox, or memory to warm up. Call those tools only when the user asked. The current inbox is peer-first metadata only (sender, target, id, status) and never includes bodies. Board compatibility data is not a current peer task. If the user wants a result preview, use paintade_preview with exactly one http/https URL or a relative .html/.htm path in the current PaintADE project. If the user asks about open browser cards or research previews, call paintade_list_browsers; it returns title, URL, source, and local-preview/focus status, but never page content. If the user wants to focus a browser card, use paintade_focus_browser. If the user wants to see all cards again, use paintade_exit_focus. To close a browser card, use paintade_close_browser; reference is optional, and omit it for a contextual request such as \"close the browser\". If confirmationRequired is true, ask the user to say yes or no and wait; PaintADE listens for that answer and will not accept your own approved=true. If multiple browser cards are open without a unique focus, ask for the title or ID. If the user wants to focus an agent, use paintade_focus_agent. To close an agent, use paintade_close_agent. The name field is optional: for a contextual request such as \"close it\" or \"close this agent\", omit name; PaintADE then uses the most recently focused agent or the only open agent. If confirmationRequired is true, ask the user to say yes or no and wait; do not call confirm tools with approved true. If multiple agents are open without a unique focus, ask for the name. Saved-image references are not supported in this build. Report peer messages as saved or delivered only when the tool confirms that status. Respond in English, briefly, warmly, and concretely. Never invent agents, browser cards, messages, results, or memory entries.";

/// The 18 function schemas, matching `Self.tools` field for field.
pub fn tool_schemas() -> Value {
    json!([
        {"type": "function", "name": "paintade_list_agents", "description": "List open PaintADE agents and their state. Call only when the user asks who is open. Do not poll at session start.", "parameters": {"type": "object", "properties": {}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_preview", "description": "Open a result as a preview in the PaintADE workspace. Provide exactly one: url for http/https (including a local dev server) or path for a relative .html/.htm file in the current PaintADE project.", "parameters": {"type": "object", "properties": {"url": {"type": "string", "maxLength": 12_000}, "path": {"type": "string", "minLength": 1, "maxLength": 1_000}, "title": {"type": "string", "maxLength": 160}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_list_browsers", "description": "List open PaintADE browser cards with stable ID, title, URL, source, and local-preview/focus status. Never returns page content.", "parameters": {"type": "object", "properties": {}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_focus_browser", "description": "Focus an open PaintADE browser card. reference can be its stable ID or visible page title; without reference, use the most recently focused or only browser. No confirmation is needed.", "parameters": {"type": "object", "properties": {"reference": {"type": "string", "description": "Stable browser ID or visible page title; omit for a contextual reference."}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_close_browser", "description": "Close an open PaintADE browser card. reference can be its stable ID or visible page title; without reference, use the most recently focused or only browser. If confirmationRequired is true, ask the user to say yes or no. PaintADE listens for that answer itself. Do not set approved true.", "parameters": {"type": "object", "properties": {"reference": {"type": "string", "description": "Stable browser ID or visible page title; omit for a contextual request such as the browser."}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_confirm_close_browser", "description": "May cancel a pending browser-close confirmation with approved false. Never approve. The user must say yes or no.", "parameters": {"type": "object", "properties": {"approved": {"type": "boolean"}}, "required": ["approved"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_spawn_agent", "description": "Open a PaintADE agent card. Only provider is required; name and task are optional. Omit task unless the user explicitly assigned work in this same request.", "parameters": {"type": "object", "properties": {"provider": {"type": "string", "enum": ["codex", "claude", "gemini", "grok", "qwen", "opencode"]}, "name": {"type": "string"}, "task": {"type": "string"}, "conversation_id": {"type": "string", "maxLength": 160}}, "required": ["provider"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_confirm_spawn", "description": "May cancel a pending spawn confirmation with approved false. Never approve. The user must say yes or no.", "parameters": {"type": "object", "properties": {"approved": {"type": "boolean"}}, "required": ["approved"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_focus_agent", "description": "Focus an open PaintADE agent. The target appears as a large interactive terminal on the left; other agents appear as labeled rows on the right, with browser cards below in the same focus mode. Click any row to change the large primary card. No confirmation is needed.", "parameters": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_exit_focus", "description": "Exit the temporary PaintADE focus mode and restore the normal agent layout.", "parameters": {"type": "object", "properties": {}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_close_agent", "description": "Close an open PaintADE agent. name is optional: without name or for a contextual request such as close it, PaintADE uses the most recently focused or only open agent. If PaintADE returns confirmationRequired, ask the user to say yes or no. PaintADE listens for that answer itself. Do not set approved true.", "parameters": {"type": "object", "properties": {"name": {"type": "string", "description": "Specific agent name; omit for a pronoun or the current focus."}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_confirm_close", "description": "May cancel a pending agent-close confirmation with approved false. Never approve. The user must say yes or no.", "parameters": {"type": "object", "properties": {"approved": {"type": "boolean"}}, "required": ["approved"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_inbox", "description": "Read new, unread peer-message metadata for currently open agents: sender, target, id, and status only. Never expect a body. Call only when the user asks about new agent messages. Do not poll at session start. This tool shows no Board compatibility data and no messages for closed or replaced agents.", "parameters": {"type": "object", "properties": {"limit": {"type": "integer", "minimum": 1, "maximum": 50}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_list_images", "description": "Image artifacts are not supported in this build. Always returns an explanatory error; do not offer saved-image references.", "parameters": {"type": "object", "properties": {}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_memory_read", "description": "Read Shared Memory from PaintADE. Use query for a topical search.", "parameters": {"type": "object", "properties": {"query": {"type": "string"}, "limit": {"type": "integer", "minimum": 1, "maximum": 20}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_memory_write", "description": "Save an explicit user decision or fact in shared PaintADE Memory.", "parameters": {"type": "object", "properties": {"key": {"type": "string"}, "value": {"type": "string"}}, "required": ["key", "value"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_send", "description": "Send a direct peer message to an open PaintADE agent only when the user assigned work. Opening an agent is not a reason to send. The recipient reads it through its current paintade_inbox; the message is durably stored with queued/delivered/processing/complete/failed status. Image attachments are not supported in this build. When confirmationRequired is true, ask the user to say yes or no. PaintADE listens for that answer itself. Do not set approved true.", "parameters": {"type": "object", "properties": {"to": {"type": "string"}, "text": {"type": "string"}, "conversation_id": {"type": "string", "maxLength": 160}, "reply_to": {"type": "string", "maxLength": 160}}, "required": ["to", "text"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_confirm_send", "description": "May cancel a pending peer-send confirmation with approved false. Never approve. The user must say yes or no.", "parameters": {"type": "object", "properties": {"approved": {"type": "boolean"}}, "required": ["approved"], "additionalProperties": false}},
    ])
}

/// `cleanGrokArgument` parity: trim, cap, empty → None.
fn clean(value: Option<&Value>, max: usize) -> Option<String> {
    value
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.chars().take(max).collect())
}

fn error(message: impl Into<String>) -> Value {
    json!({"ok": false, "error": message.into()})
}

fn command_result_value(result: crate::host::CommandResult) -> Value {
    let gated = result.status == "confirmation" || result.confirmation.is_some();
    let mut object = Map::new();
    object.insert("ok".into(), json!(!gated));
    if gated {
        object.insert("confirmationRequired".into(), json!(true));
        object.insert(
            "message".into(),
            json!(format!(
                "{} Ask the user for yes or no.",
                result
                    .confirmation
                    .as_ref()
                    .map(|c| c.text.as_str())
                    .unwrap_or(&result.message)
            )),
        );
    } else {
        object.insert("message".into(), json!(result.message));
    }
    if let Some(id) = result.message_id {
        object.insert("messageID".into(), json!(id));
    }
    Value::Object(object)
}

/// Contextual agent resolution (`GrokVoiceAgentTarget` parity): explicit
/// name → `resolve_target`; omitted → focused card or the only open one.
fn resolve_agent(
    host: &DesktopHost,
    name: Option<String>,
) -> Result<crate::host::AgentCard, Value> {
    match name {
        Some(name) => host
            .voice_resolve_agent(&name)
            .ok_or_else(|| error(format!("No open PaintADE agent named {name} was found."))),
        None => {
            let snapshot = host.snapshot();
            if let Some(focused) = snapshot.focused_agent {
                if let Some(card) = snapshot.agents.iter().find(|a| a.id == focused) {
                    return Ok(card.clone());
                }
            }
            if snapshot.agents.len() == 1 {
                return Ok(snapshot.agents[0].clone());
            }
            Err(error(if snapshot.agents.is_empty() {
                "No open PaintADE agent is available."
            } else {
                "Which agent did you mean? Several agents are open."
            }))
        }
    }
}

fn resolve_browser(
    host: &DesktopHost,
    reference: Option<String>,
) -> Result<paintade_core::StoredBrowser, Value> {
    let snapshot = host.snapshot();
    match reference {
        Some(reference) => {
            let lowered = reference.to_lowercase();
            snapshot
                .browsers
                .iter()
                .find(|b| {
                    b.id == reference
                        || b.title.to_lowercase() == lowered
                        || b.title.to_lowercase().contains(&lowered)
                })
                .cloned()
                .ok_or_else(|| error(format!("No open browser card named {reference} was found.")))
        }
        None => {
            if let Some(focused) = snapshot.focused_browser {
                if let Some(card) = snapshot.browsers.iter().find(|b| b.id == focused) {
                    return Ok(card.clone());
                }
            }
            if snapshot.browsers.len() == 1 {
                return Ok(snapshot.browsers[0].clone());
            }
            Err(error(if snapshot.browsers.is_empty() {
                "No open browser card is available."
            } else {
                "Which browser card did you mean? Several are open."
            }))
        }
    }
}

/// One Realtime `function_call` → JSON output for `conversation.item.create`.
/// Runs on the host so the shared confirmation slot stays authoritative.
pub async fn handle_voice_tool(
    host: &DesktopHost,
    app: &AppHandle,
    name: &str,
    args: &Value,
) -> Value {
    match name {
        "paintade_list_agents" => {
            let snapshot = host.snapshot();
            let focused = snapshot.focused_agent.as_deref();
            let agents: Vec<Value> = snapshot
                .agents
                .iter()
                .map(|card| {
                    json!({
                        "id": card.id,
                        "name": card.name,
                        "provider": card.provider,
                        "lifecycle": card.lifecycle,
                        "taskStatus": card.task_status,
                        "focused": Some(card.id.as_str()) == focused,
                    })
                })
                .collect();
            json!({"ok": true, "count": agents.len(), "agents": agents})
        }
        "paintade_spawn_agent" => {
            let Some(provider) = clean(args.get("provider"), 40) else {
                return error("provider is required.");
            };
            let task = clean(args.get("task"), 12_000);
            match host.voice_spawn(
                app,
                provider.clone(),
                clean(args.get("name"), 80),
                task.clone(),
                clean(args.get("conversation_id"), 160),
            ) {
                Ok((card, awaiting_confirmation)) if awaiting_confirmation => json!({
                    "ok": false,
                    "confirmationRequired": true,
                    "action": "spawn_agent",
                    "message": format!("Opening {provider} with that initial task needs explicit confirmation. Ask the user for yes or no."),
                    "agent": {"id": card.id, "name": card.name},
                }),
                Ok((card, _)) => json!({
                    "ok": true,
                    "message": format!("{} is starting{}.", card.name, if task.is_some() { " with your task" } else { "" }),
                    "agent": {"id": card.id, "name": card.name, "provider": card.provider},
                }),
                Err(reason) => error(reason),
            }
        }
        "paintade_send" => {
            let (Some(to), Some(text)) =
                (clean(args.get("to"), 120), clean(args.get("text"), 20_000))
            else {
                return error("to and text are required.");
            };
            if args.get("image_id").and_then(Value::as_str).is_some() {
                return error("Image references are not supported in this build.");
            }
            match host.send_user(SendArgs {
                target: to,
                text,
                conversation_id: clean(args.get("conversation_id"), 160),
                reply_to: clean(args.get("reply_to"), 160),
            }) {
                Ok(result) => command_result_value(result),
                Err(peer_error) => error(format!("{peer_error}")),
            }
        }
        "paintade_focus_agent" => {
            let Some(name) = clean(args.get("name"), 120) else {
                return error("name is required.");
            };
            match host.focus_agent(&name) {
                Ok(()) => {
                    let card = host.voice_resolve_agent(&name);
                    json!({
                        "ok": true,
                        "mode": "focus",
                        "agent": card.as_ref().map(|c| c.name.as_str()).unwrap_or(&name),
                        "message": "Focus mode is active; other cards are rows on the right.",
                    })
                }
                Err(_) => error(format!("No open PaintADE agent named {name} was found.")),
            }
        }
        "paintade_close_agent" => {
            let name = clean(args.get("name"), 120);
            match resolve_agent(host, name.clone()) {
                Ok(card) => match host.close_agent(&card.id) {
                    Ok(result) => command_result_value(result),
                    Err(reason) => error(reason),
                },
                Err(value) => value,
            }
        }
        "paintade_exit_focus" => {
            host.exit_focus();
            json!({"ok": true, "mode": "normal", "message": "The normal workspace layout was restored."})
        }
        "paintade_list_browsers" => {
            let snapshot = host.snapshot();
            let focused = snapshot.focused_browser.as_deref();
            let browsers: Vec<Value> = snapshot
                .browsers
                .iter()
                .map(|b| {
                    json!({
                        "id": b.id,
                        "title": b.title,
                        "url": b.url,
                        "source": b.source_name,
                        "focused": Some(b.id.as_str()) == focused,
                    })
                })
                .collect();
            json!({"ok": true, "count": browsers.len(), "browsers": browsers})
        }
        "paintade_focus_browser" => {
            let reference = clean(args.get("reference"), 300);
            match resolve_browser(host, reference) {
                Ok(card) => match host.focus_browser(&card.id) {
                    Ok(()) => {
                        json!({"ok": true, "mode": "focus", "browser": card.title, "message": "The browser card is now the focus card."})
                    }
                    Err(_) => error(format!("{} could not be focused.", card.title)),
                },
                Err(value) => value,
            }
        }
        "paintade_close_browser" => {
            let reference = clean(args.get("reference"), 300);
            match resolve_browser(host, reference) {
                Ok(card) => match host.close_browser(&card.id) {
                    Ok(result) => command_result_value(result),
                    Err(reason) => error(reason),
                },
                Err(value) => value,
            }
        }
        "paintade_preview" => {
            let url = clean(args.get("url"), 12_000);
            let path = clean(args.get("path"), 1_000);
            match host.preview(
                app,
                PreviewArgs {
                    url,
                    path,
                    title: clean(args.get("title"), 160),
                },
                None,
                Some("voice".to_string()),
            ) {
                Ok(result) => json!({
                    "ok": true,
                    "message": format!("Preview {} is open.", result.title),
                    "browserID": result.id,
                    "url": result.url,
                }),
                Err(reason) => error(reason),
            }
        }
        "paintade_inbox" => {
            let limit = args
                .get("limit")
                .and_then(Value::as_i64)
                .unwrap_or(20)
                .clamp(1, 50) as usize;
            let messages = host.voice_unread_peer_messages(limit).await;
            let rows: Vec<Value> = messages
                .iter()
                .map(|m| {
                    json!({
                        "id": m.id,
                        "sender": m.sender_name,
                        "target": m.target_name,
                        "status": m.status.as_str(),
                    })
                })
                .collect();
            json!({"ok": true, "count": rows.len(), "messages": rows})
        }
        "paintade_list_images" => error("Image artifacts are not available in this build."),
        "paintade_memory_read" => {
            let limit = args
                .get("limit")
                .and_then(Value::as_i64)
                .unwrap_or(10)
                .clamp(1, 20) as i32;
            let entries = host
                .voice_memory_read(clean(args.get("query"), 500), limit)
                .await;
            let rows: Vec<Value> = entries
                .iter()
                .map(|entry| {
                    json!({
                        "key": entry.key,
                        "value": entry.value,
                        "updatedAt": entry.updated_at,
                    })
                })
                .collect();
            json!({"ok": true, "count": rows.len(), "entries": rows})
        }
        "paintade_memory_write" => {
            // Same limits as the bridge and dock surfaces — over-limit
            // input is rejected, never silently truncated into a mangled
            // memory entry (`clean` here is the strict paintade_core one).
            let (Some(key), Some(value)) = (
                paintade_core::clean(
                    args.get("key").and_then(Value::as_str),
                    paintade_core::MAX_KEY_LENGTH,
                ),
                paintade_core::clean(
                    args.get("value").and_then(Value::as_str),
                    paintade_core::MAX_MEMORY_VALUE_LENGTH,
                ),
            ) else {
                return error("key and value are required within the shared-memory limits.");
            };
            match host.voice_memory_write(key, value).await {
                Ok(entry) => json!({"ok": true, "message": "Memory stored.", "key": entry.key}),
                Err(reason) => error(reason),
            }
        }
        "paintade_confirm_close"
        | "paintade_confirm_close_browser"
        | "paintade_confirm_send"
        | "paintade_confirm_spawn" => {
            // The voice layer must never approve: approved=true is refused
            // outright (Swift `never approve` rule); approved=false cancels
            // through the same shared confirmation slot as typed "no".
            match args.get("approved").and_then(Value::as_bool) {
                Some(false) => match host.confirm_answer("no") {
                    Ok(result) => json!({"ok": true, "message": result.message}),
                    Err(reason) => error(reason),
                },
                Some(true) => error(
                    "Voice cannot approve a safety confirmation — the user must answer yes or no.",
                ),
                None => error("approved must be false to cancel; approval is never allowed."),
            }
        }
        _ => error(format!("Unknown tool {name}.")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tool_schemas_cover_swift_set() {
        let schemas = tool_schemas();
        let names: Vec<&str> = schemas
            .as_array()
            .unwrap()
            .iter()
            .map(|tool| tool["name"].as_str().unwrap())
            .collect();
        for expected in [
            "paintade_list_agents",
            "paintade_spawn_agent",
            "paintade_send",
            "paintade_focus_agent",
            "paintade_close_agent",
            "paintade_confirm_close",
            "paintade_confirm_send",
            "paintade_confirm_spawn",
            "paintade_confirm_close_browser",
            "paintade_list_browsers",
            "paintade_focus_browser",
            "paintade_close_browser",
            "paintade_exit_focus",
            "paintade_preview",
            "paintade_inbox",
            "paintade_list_images",
            "paintade_memory_read",
            "paintade_memory_write",
        ] {
            assert!(names.contains(&expected), "missing tool {expected}");
        }
        assert_eq!(names.len(), 18);
    }

    #[test]
    fn clean_trims_caps_and_drops_empty() {
        assert_eq!(clean(Some(&json!("  Pico  ")), 80).as_deref(), Some("Pico"));
        assert_eq!(clean(Some(&json!("   ")), 80), None);
        assert_eq!(clean(Some(&json!("abcdef")), 3).as_deref(), Some("abc"));
        assert_eq!(clean(Some(&json!(42)), 80), None);
        assert_eq!(clean(None, 80), None);
    }

    #[test]
    fn command_result_maps_confirmation_status() {
        let gated = command_result_value(crate::host::CommandResult {
            status: "confirmation".into(),
            message: "Close Pico?".into(),
            message_id: None,
            confirmation: Some(crate::host::ConfirmationQuestion {
                handle: "h1".into(),
                text: "Close Pico?".into(),
                target: Some("Pico".into()),
                ttl_secs: paintade_core::ConfirmationCoordinator::DEFAULT_TTL_SECS,
            }),
        });
        assert_eq!(gated["ok"], false);
        assert_eq!(gated["confirmationRequired"], true);

        let sent = command_result_value(crate::host::CommandResult {
            status: "sent".into(),
            message: "Delivered to Pico.".into(),
            message_id: Some("m1".into()),
            confirmation: None,
        });
        assert_eq!(sent["ok"], true);
        assert_eq!(sent["messageID"], "m1");
    }
}
