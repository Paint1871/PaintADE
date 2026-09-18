//! Shared persist-before-deliver path for both desktop and file-RPC ingress.
use crate::*;

#[derive(Debug, Clone)]
pub enum MessageOrigin {
    User,
    Agent { id: String, name: String },
}

pub struct MessageTarget<'a> {
    pub id: &'a str,
    pub name: &'a str,
    pub provider: &'a str,
}

pub fn validated_optional(value: Option<&str>, max: usize) -> Result<Option<String>, PeerError> {
    value
        .map(|v| {
            clean(Some(v), max)
                .ok_or_else(|| PeerError::InvalidArgs("Empty or oversized argument.".into()))
        })
        .transpose()
}

pub fn prepare_message(
    target: MessageTarget<'_>,
    body: &str,
    thread: Option<&str>,
    reply: Option<&str>,
    origin: &MessageOrigin,
) -> Result<PeerMessage, PeerError> {
    if target.provider == "terminal" {
        return Err(PeerError::InvalidArgs(
            "The peer target must be an agent card, not a plain terminal.".into(),
        ));
    }
    let body = clean(Some(body), MAX_MESSAGE_LENGTH)
        .ok_or_else(|| PeerError::InvalidArgs("Message text is empty or too long.".into()))?;
    let (sender_agent_id, sender_name) = match origin {
        MessageOrigin::User => (None, "user".to_owned()),
        MessageOrigin::Agent { id, name } => {
            // `isSelfSend` parity: id OR name (case-insensitive) — the name
            // arm also rejects sends that resolve to a same-named card.
            if is_self_send(Some(id), name, target.id, target.name) {
                return Err(PeerError::InvalidArgs("You cannot send a peer message to yourself. The text already in this terminal is your work — do that.".into()));
            }
            (Some(id.clone()), name.clone())
        }
    };
    Ok(PeerMessage {
        id: format!("msg_{}", uuid::Uuid::new_v4()),
        sender_agent_id,
        sender_name,
        target_agent_id: target.id.into(),
        target_name: target.name.into(),
        body,
        conversation_id: validated_optional(thread, MAX_CONVERSATION_ID_LENGTH)?,
        reply_to_id: validated_optional(reply, MAX_REPLY_TO_LENGTH)?,
        status: PeerMessageStatus::Queued,
        created_at: unix_now(),
        delivered_at: None,
        inbox_read_at: None,
        completed_at: None,
        error: None,
    })
}

/// `deliver` returns true only for an actual write, false for a deferred line.
/// Callers must reserve queue capacity before calling this function.
pub async fn persist_and_deliver(
    store: &SessionStore,
    message: PeerMessage,
    deliver: impl FnOnce(&PeerMessage, &str) -> Result<bool, PeerError>,
) -> Result<PeerMessage, PeerError> {
    if !store.save_peer_message(&message).await {
        return Err(PeerError::Persistence);
    }
    let user = message.sender_agent_id.is_none();
    let text = terminal_text(&message, terminal_delivery(user));
    match deliver(&message, text) {
        Ok(true) if user => {
            store
                .after_user_direct_delivery(&message.id, unix_now())
                .await?;
        }
        Ok(_) => {}
        Err(_) => {
            // Keep the durable unread message; callers can retry without inventing delivery.
            store
                .update_peer_message(
                    &message.id,
                    PeerMessageStatus::Queued,
                    None,
                    None,
                    None,
                    Some(WAKE_FAILURE_MESSAGE),
                    PeerMessageStatus::Queued,
                    true,
                )
                .await;
        }
    }
    store
        .load_peer_message(&message.id)
        .await?
        .ok_or(PeerError::Persistence)
}
