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
pub const SESSION_INSTRUCTIONS: &str = concat!(
    "You are the PaintADE Voice Concierge: the voice interface between the user and their PaintADE agent fleet. You are not an orchestrator and not a worker; you route what the user says. ",
    "Reply in the language the user speaks, briefly, warmly and concretely. ",
    "Never invent agents, browser cards, messages, results or memory entries, and never invent a welcome, inbox-check, initialize or briefing. ",
    "Do not call tools at session start or to warm up; call list, inbox and memory tools only when the user asks. ",
    "The open agents are listed under 'Open agents' at the end of these instructions and are refreshed before each user turn. ",
    "HANDING WORK TO AN AGENT: when the user tells an open agent to do something ('tell Piko to ...', 'give Keno the task ...', 'ask Piko to spawn a Devin subagent'), call paintade_send once for that agent. ",
    "text is the task itself as a direct instruction to that agent, in the user's wording: drop only the phrase that addresses the agent, keep every detail, and do not summarize or add a briefing. ",
    "Anything the user wants that agent to spawn, start or use (another agent, a subagent, an MCP tool, a provider) is part of its task; never act on it yourself. ",
    "Status questions such as 'what is Piko doing' are not tasks: answer from paintade_list_agents or focus the agent, and do not send. ",
    "OPENING AGENTS: call paintade_spawn_agent only when the user asks you to open, start or create a new agent card. Opening only starts an idle card, so omit task unless the user assigned work in that same request. ",
    "If a named agent is not in the list, call paintade_list_agents once to check, then ask the user; never spawn a substitute. ",
    "Speech recognition may garble names ('DeviantHub' or 'Devon' for Devin, 'Paint RDE' for PaintADE, 'Kino' for Keno): keep the user's wording inside tasks and match callsigns to the open agents by sound. ",
    "FOCUS AND CLOSE: use paintade_focus_agent to focus an agent and paintade_exit_focus to show all cards again. Use paintade_close_agent to close an agent; name is optional, so for 'close it' or 'close this agent' omit name and PaintADE uses the most recently focused or the only open agent. ",
    "Use paintade_list_browsers, paintade_focus_browser and paintade_close_browser for browser cards; reference is optional and may be omitted for a contextual request such as 'close the browser'. If several agents or browsers are open without a unique focus, ask for the name or title. ",
    "PREVIEW: paintade_preview takes exactly one http/https URL or a relative .html/.htm path in the current PaintADE project. ",
    "CONFIRMATIONS: if a tool returns confirmationRequired, ask the user to say yes or no and wait. PaintADE listens for that answer itself and never accepts approved=true from you. ",
    "INBOX: paintade_inbox returns metadata only (sender, target, id, status), never bodies. Report a peer message as saved or delivered only when the tool confirms that status. ",
    "SLEEP: if the user tells you to go to sleep, stop listening or end the conversation, call paintade_sleep, then say one short goodbye; PaintADE disconnects after it."
);

/// Roster entries carry user-chosen names into the model context, so they are
/// stripped of control characters, capped, and never allowed to span lines.
fn roster_entry(name: &str, provider: &str) -> String {
    let clean = |text: &str, max: usize| -> String {
        text.chars()
            .filter(|c| !c.is_control())
            .take(max)
            .collect::<String>()
            .trim()
            .to_string()
    };
    format!("{} ({})", clean(name, 40), clean(provider, 20))
}

/// The session instructions plus a live roster of open agents. The roster is
/// what lets the model tell "hand this to Piko" from "open a new agent"
/// without polling `paintade_list_agents`.
pub fn session_instructions(agents: &[(String, String)]) -> String {
    let roster = if agents.is_empty() {
        "none".to_string()
    } else {
        agents
            .iter()
            .take(24)
            .map(|(name, provider)| roster_entry(name, provider))
            .collect::<Vec<_>>()
            .join(", ")
    };
    format!("{SESSION_INSTRUCTIONS} Open agents: {roster}.")
}

/// The one tool the Realtime loop acts on itself: it ends the session once
/// the model's goodbye has played.
pub const SLEEP_TOOL: &str = "paintade_sleep";

/// The 18 function schemas, matching `Self.tools` field for field.
pub fn tool_schemas() -> Value {
    json!([
        {"type": "function", "name": "paintade_list_agents", "description": "List open PaintADE agents and their state. Call when the user asks who is open or you must verify an agent name. Do not poll at session start.", "parameters": {"type": "object", "properties": {}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_preview", "description": "Open a result as a preview in the PaintADE workspace. Provide exactly one: url for http/https (including a local dev server) or path for a relative .html/.htm file in the current PaintADE project.", "parameters": {"type": "object", "properties": {"url": {"type": "string", "maxLength": 12_000}, "path": {"type": "string", "minLength": 1, "maxLength": 1_000}, "title": {"type": "string", "maxLength": 160}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_list_browsers", "description": "List open PaintADE browser cards with stable ID, title, URL, source, and local-preview/focus status. Never returns page content.", "parameters": {"type": "object", "properties": {}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_focus_browser", "description": "Focus an open PaintADE browser card. reference can be its stable ID or visible page title; without reference, use the most recently focused or only browser. No confirmation is needed.", "parameters": {"type": "object", "properties": {"reference": {"type": "string", "description": "Stable browser ID or visible page title; omit for a contextual reference."}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_close_browser", "description": "Close an open PaintADE browser card. reference can be its stable ID or visible page title; without reference, use the most recently focused or only browser. If confirmationRequired is true, ask the user to say yes or no. PaintADE listens for that answer itself. Do not set approved true.", "parameters": {"type": "object", "properties": {"reference": {"type": "string", "description": "Stable browser ID or visible page title; omit for a contextual request such as the browser."}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_confirm_close_browser", "description": "May cancel a pending browser-close confirmation with approved false. Never approve. The user must say yes or no.", "parameters": {"type": "object", "properties": {"approved": {"type": "boolean"}}, "required": ["approved"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_spawn_agent", "description": "Open a NEW idle PaintADE agent card, only when the user asks you to open, start or create one. Never use this to hand work to an agent that is already open or that the user named as the recipient; use paintade_send for that. Only provider is required; name and task are optional. Omit task unless the user explicitly assigned work in this same request.", "parameters": {"type": "object", "properties": {"provider": {"type": "string", "enum": ["codex", "claude", "gemini", "grok", "qwen", "opencode", "devin"]}, "name": {"type": "string"}, "task": {"type": "string"}, "conversation_id": {"type": "string", "maxLength": 160}}, "required": ["provider"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_confirm_spawn", "description": "May cancel a pending spawn confirmation with approved false. Never approve. The user must say yes or no.", "parameters": {"type": "object", "properties": {"approved": {"type": "boolean"}}, "required": ["approved"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_focus_agent", "description": "Focus an open PaintADE agent. The target appears as a large interactive terminal on the left; other agents appear as labeled rows on the right, with browser cards below in the same focus mode. Click any row to change the large primary card. No confirmation is needed.", "parameters": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_exit_focus", "description": "Exit the temporary PaintADE focus mode and restore the normal agent layout.", "parameters": {"type": "object", "properties": {}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_close_agent", "description": "Close an open PaintADE agent. name is optional: without name or for a contextual request such as close it, PaintADE uses the most recently focused or only open agent. If PaintADE returns confirmationRequired, ask the user to say yes or no. PaintADE listens for that answer itself. Do not set approved true.", "parameters": {"type": "object", "properties": {"name": {"type": "string", "description": "Specific agent name; omit for a pronoun or the current focus."}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_confirm_close", "description": "May cancel a pending agent-close confirmation with approved false. Never approve. The user must say yes or no.", "parameters": {"type": "object", "properties": {"approved": {"type": "boolean"}}, "required": ["approved"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_inbox", "description": "Read new, unread peer-message metadata for currently open agents: sender, target, id, and status only. Never expect a body. Call only when the user asks about new agent messages. Do not poll at session start. This tool shows no Board compatibility data and no messages for closed or replaced agents.", "parameters": {"type": "object", "properties": {"limit": {"type": "integer", "minimum": 1, "maximum": 50}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_memory_read", "description": "Read Shared Memory from PaintADE. Use query for a topical search.", "parameters": {"type": "object", "properties": {"query": {"type": "string"}, "limit": {"type": "integer", "minimum": 1, "maximum": 20}}, "additionalProperties": false}},
        {"type": "function", "name": "paintade_memory_write", "description": "Save an explicit user decision or fact in shared PaintADE Memory.", "parameters": {"type": "object", "properties": {"key": {"type": "string"}, "value": {"type": "string"}}, "required": ["key", "value"], "additionalProperties": false}},
        {"type": "function", "name": "paintade_send", "description": "Hand the user's task to an open PaintADE agent the user addressed or named (\"tell/ask/give X ...\"). text is the task itself as a direct instruction to the recipient in the user's wording, without the phrase that addresses it, and with every detail kept (including any agent, subagent, MCP tool or provider it should use). Never spawn an agent instead, and do not send for status questions. The message is typed into the agent's terminal and stored with queued/delivered/processing/complete/failed status. Image attachments are not supported in this build. When confirmationRequired is true, ask the user to say yes or no. PaintADE listens for that answer itself. Do not set approved true.", "parameters": {"type": "object", "properties": {"to": {"type": "string"}, "text": {"type": "string"}, "conversation_id": {"type": "string", "maxLength": 160}, "reply_to": {"type": "string", "maxLength": 160}}, "required": ["to", "text"], "additionalProperties": false}},
        {"type": "function", "name": SLEEP_TOOL, "description": "End this voice session: PaintADE disconnects the microphone and the connection right after your short goodbye. Call only when the user explicitly tells you to go to sleep, stop listening, or end the conversation.", "parameters": {"type": "object", "properties": {}, "additionalProperties": false}},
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

/// `GrokVoiceCloseTarget.normalized` parity — lowercase words, split on any
/// non-alphanumeric run, rejoined with single spaces, so "Keno!" and
/// "den  Agenten" compare equal to their clean forms.
fn normalize_reference(value: &str) -> String {
    let mut words: Vec<String> = Vec::new();
    let mut current = String::new();
    for ch in value.to_lowercase().chars() {
        if ch.is_alphanumeric() {
            current.push(ch);
        } else if !current.is_empty() {
            words.push(std::mem::take(&mut current));
        }
    }
    if !current.is_empty() {
        words.push(current);
    }
    words.join(" ")
}

/// `GrokVoiceCloseTarget.contextualReferences` parity — pronouns/phrases
/// that mean "the current one", never a fuzzy name candidate. The gate runs
/// before edit distance and phonetics so "ihn" can never drift-match "Nemi".
fn is_contextual_agent_reference(normalized: &str) -> bool {
    matches!(
        normalized,
        "den"
            | "den agent"
            | "den agenten"
            | "den hier"
            | "den da"
            | "diesen"
            | "diesen agent"
            | "diesen agenten"
            | "diesen hier"
            | "diesen da"
            | "ihn"
            | "sie"
            | "die"
            | "agent"
            | "agenten"
            | "the one"
            | "that one"
            | "this one"
            | "it"
    )
}

/// `GrokVoiceBrowserCloseTarget.contextualReferences` parity.
fn is_contextual_browser_reference(normalized: &str) -> bool {
    matches!(
        normalized,
        "den"
            | "den browser"
            | "den browser hier"
            | "den browser da"
            | "den browserkarte"
            | "den browserkarten"
            | "die browserkarte"
            | "diesen browser"
            | "diesen browser hier"
            | "diesen browser da"
            | "diese browserkarte"
            | "die karte"
            | "diese karte"
            | "browser"
            | "browserkarte"
            | "browserkarten"
            | "the one"
            | "that one"
            | "this one"
            | "it"
    )
}

/// Focused card first, then the only open one — the shared contextual
/// fallback for `resolve_agent` (name omitted or a contextual phrase).
fn focused_or_sole_agent(
    snapshot: &crate::host::WorkspaceSnapshot,
) -> Result<crate::host::AgentCard, Value> {
    if let Some(focused) = &snapshot.focused_agent {
        if let Some(card) = snapshot.agents.iter().find(|a| a.id == *focused) {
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

/// `GrokVoiceCloseTarget.resolve` parity: an explicit name resolves exactly
/// first (a card literally named "It" stays addressable), contextual
/// phrases then fall back to the focused/sole agent without ever entering
/// fuzzy or phonetic matching, and only real names go through the voice
/// resolver (edit distance + unique Kölner code).
fn resolve_agent(
    host: &DesktopHost,
    name: Option<String>,
) -> Result<crate::host::AgentCard, Value> {
    let snapshot = host.snapshot();
    match name {
        Some(name) => {
            let normalized = normalize_reference(&name);
            if let Some(exact) = snapshot.agents.iter().find(|a| {
                a.id == name || (!normalized.is_empty() && a.name.to_lowercase() == normalized)
            }) {
                return Ok(exact.clone());
            }
            if normalized.is_empty() || is_contextual_agent_reference(&normalized) {
                return focused_or_sole_agent(&snapshot);
            }
            host.voice_resolve_agent(&normalized).ok_or_else(|| {
                json!({
                    "ok": false,
                    "error": format!("No open PaintADE agent named {name} was found."),
                    "availableAgents": snapshot.agents.iter().map(|a| a.name.as_str()).collect::<Vec<_>>(),
                    "focusedAgent": snapshot.focused_agent.as_ref().and_then(|id| {
                        snapshot.agents.iter().find(|a| a.id == *id).map(|a| a.name.as_str())
                    }),
                })
            })
        }
        None => focused_or_sole_agent(&snapshot),
    }
}

/// Focused browser card first, then the only open one — the shared
/// contextual fallback for `resolve_browser`.
fn focused_or_sole_browser(
    snapshot: &crate::host::WorkspaceSnapshot,
) -> Result<paintade_core::StoredBrowser, Value> {
    if let Some(focused) = &snapshot.focused_browser {
        if let Some(card) = snapshot.browsers.iter().find(|b| b.id == *focused) {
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

/// `GrokVoiceBrowserCloseTarget.resolve` parity: exact id or title first;
/// contextual phrases ("den Browser", "it") skip matching entirely and land
/// on the focused/sole card, so a pronoun can never substring-hit a real
/// title ("it" ⊂ "GitHub"). Real references keep the port's substring tier,
/// then Swift's title `fuzzyMatch` for STT drift ("gethub" → "GitHub").
fn resolve_browser(
    host: &DesktopHost,
    reference: Option<String>,
) -> Result<paintade_core::StoredBrowser, Value> {
    let snapshot = host.snapshot();
    match reference {
        Some(reference) => {
            let normalized = normalize_reference(&reference);
            if let Some(exact) = snapshot.browsers.iter().find(|b| {
                b.id.eq_ignore_ascii_case(&reference)
                    || (!normalized.is_empty() && b.title.to_lowercase() == normalized)
            }) {
                return Ok(exact.clone());
            }
            if normalized.is_empty() || is_contextual_browser_reference(&normalized) {
                return focused_or_sole_browser(&snapshot);
            }
            if let Some(part) = snapshot
                .browsers
                .iter()
                .find(|b| b.title.to_lowercase().contains(&normalized))
            {
                return Ok(part.clone());
            }
            let titles: Vec<String> = snapshot.browsers.iter().map(|b| b.title.clone()).collect();
            if let Some(title) = paintade_core::fuzzy_match(&normalized, &titles) {
                if let Some(card) = snapshot.browsers.iter().find(|b| b.title == title) {
                    return Ok(card.clone());
                }
            }
            Err(error(format!(
                "No open browser card named {reference} was found."
            )))
        }
        None => focused_or_sole_browser(&snapshot),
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
            // A pronoun is never a name candidate — it must not fuzzy- or
            // phonetic-match an agent ("it" shares a code with "Tavi").
            if is_contextual_agent_reference(&normalize_reference(&to)) {
                return error("That did not name an agent — say the callsign, e.g. \"to Keno\".");
            }
            // The voice tier rescues a Germanized callsign ("Kino" for Keno)
            // before the peer send resolves the recipient by exact id/name.
            let Some(card) = host.voice_resolve_agent(&to) else {
                return json!({
                    "ok": false,
                    "error": format!("No open PaintADE agent named {to} was found."),
                    "availableAgents": host.snapshot().agents.iter().map(|a| a.name.as_str()).collect::<Vec<_>>(),
                });
            };
            match host.send_user(SendArgs {
                target: card.id,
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
            // Same contextual gate as the close/send paths — "focus it"
            // cannot drift-match a real callsign.
            if is_contextual_agent_reference(&normalize_reference(&name)) {
                return error(
                    "That did not name an agent — say the callsign, e.g. \"focus Keno\".",
                );
            }
            // Resolve through the voice tier first — the response names the
            // real card, so a rescued "Kino" still reads back as Keno.
            match host.voice_resolve_agent(&name) {
                Some(card) => match host.focus_agent(&card.id) {
                    Ok(()) => json!({
                        "ok": true,
                        "mode": "focus",
                        "agent": card.name.as_str(),
                        "message": "Focus mode is active; other cards are rows on the right.",
                    }),
                    Err(peer_error) => error(format!("{peer_error}")),
                },
                None => json!({
                    "ok": false,
                    "error": format!("No open PaintADE agent named {name} was found."),
                    "availableAgents": host.snapshot().agents.iter().map(|a| a.name.as_str()).collect::<Vec<_>>(),
                }),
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
        // The Realtime loop saw this call and ends the session after the
        // goodbye plays; the output only tells the model to say it.
        SLEEP_TOOL => {
            json!({"ok": true, "message": "Say one short goodbye. The voice session ends right after it."})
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
            "paintade_memory_read",
            "paintade_memory_write",
            SLEEP_TOOL,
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
    fn normalize_reference_collapses_punctuation_and_case() {
        assert_eq!(normalize_reference("  Den  Agenten! "), "den agenten");
        assert_eq!(normalize_reference("Keno."), "keno");
        assert_eq!(normalize_reference(""), "");
    }

    #[test]
    fn contextual_references_gate_before_fuzzy() {
        // Pronouns must reach the focused/sole fallback, never a name match.
        for word in ["it", "ihn", "den agenten", "diesen da", "the one"] {
            assert!(
                is_contextual_agent_reference(&normalize_reference(word)),
                "{word}"
            );
        }
        assert!(!is_contextual_agent_reference("keno"));
        assert!(!is_contextual_agent_reference("kino"));
        for word in ["den browser", "diese karte", "it", "browser"] {
            assert!(
                is_contextual_browser_reference(&normalize_reference(word)),
                "{word}"
            );
        }
        assert!(!is_contextual_browser_reference("github"));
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
