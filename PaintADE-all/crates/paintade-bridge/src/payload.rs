//! JSON payloads matching the Swift bridge field names.

use paintade_core::{PeerMemoryEntry, PeerMessage};
use serde_json::{Map, Number, Value};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentSnapshot {
    pub id: String,
    pub name: String,
    pub provider: String,
    pub state: String,
    pub capability: String,
    pub orchestrator: bool,
    pub workspace: Option<String>,
    pub failure_kind: Option<String>,
    pub failure_reason: Option<String>,
}

pub fn agent_object(agent: &AgentSnapshot) -> Value {
    let mut obj = Map::new();
    obj.insert("capability".into(), Value::String(agent.capability.clone()));
    if let Some(kind) = &agent.failure_kind {
        obj.insert("failureKind".into(), Value::String(kind.clone()));
    }
    if let Some(reason) = &agent.failure_reason {
        obj.insert("failureReason".into(), Value::String(reason.clone()));
    }
    obj.insert("id".into(), Value::String(agent.id.clone()));
    obj.insert("name".into(), Value::String(agent.name.clone()));
    obj.insert("orchestrator".into(), Value::Bool(agent.orchestrator));
    obj.insert("provider".into(), Value::String(agent.provider.clone()));
    obj.insert("state".into(), Value::String(agent.state.clone()));
    if let Some(workspace) = &agent.workspace {
        obj.insert("workspace".into(), Value::String(workspace.clone()));
    }
    Value::Object(obj)
}

pub fn message_object(message: &PeerMessage) -> Value {
    let mut obj = Map::new();
    obj.insert("body".into(), Value::String(message.body.clone()));
    obj.insert("createdAt".into(), number(message.created_at));
    if let Some(completed) = message.completed_at {
        obj.insert("completedAt".into(), number(completed));
    }
    if let Some(conversation) = &message.conversation_id {
        obj.insert("conversationID".into(), Value::String(conversation.clone()));
    }
    if let Some(delivered) = message.delivered_at {
        obj.insert("deliveredAt".into(), number(delivered));
    }
    if let Some(error) = &message.error {
        obj.insert("error".into(), Value::String(error.clone()));
    }
    obj.insert("id".into(), Value::String(message.id.clone()));
    if let Some(read) = message.inbox_read_at {
        obj.insert("inboxReadAt".into(), number(read));
    }
    if let Some(reply) = &message.reply_to_id {
        obj.insert("replyToID".into(), Value::String(reply.clone()));
    }
    obj.insert("sender".into(), Value::String(message.sender_name.clone()));
    if let Some(sender_id) = &message.sender_agent_id {
        obj.insert("senderAgentID".into(), Value::String(sender_id.clone()));
    }
    obj.insert(
        "status".into(),
        Value::String(message.status.as_str().to_string()),
    );
    obj.insert("target".into(), Value::String(message.target_name.clone()));
    obj.insert(
        "targetAgentID".into(),
        Value::String(message.target_agent_id.clone()),
    );
    Value::Object(obj)
}

pub fn memory_object(entry: &PeerMemoryEntry) -> Value {
    let mut obj = Map::new();
    if let Some(author_id) = &entry.author_agent_id {
        obj.insert("authorAgentID".into(), Value::String(author_id.clone()));
    }
    obj.insert("author".into(), Value::String(entry.author_name.clone()));
    obj.insert("createdAt".into(), number(entry.created_at));
    obj.insert("id".into(), Value::String(entry.id.clone()));
    obj.insert("key".into(), Value::String(entry.key.clone()));
    obj.insert(
        "scope".into(),
        Value::String(entry.scope.as_str().to_string()),
    );
    obj.insert("scopeID".into(), Value::String(entry.scope_id.clone()));
    obj.insert("updatedAt".into(), number(entry.updated_at));
    obj.insert("value".into(), Value::String(entry.value.clone()));
    Value::Object(obj)
}

fn number(value: f64) -> Value {
    Number::from_f64(value)
        .map(Value::Number)
        .unwrap_or(Value::Number(Number::from(0)))
}
