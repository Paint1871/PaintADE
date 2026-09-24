//! Peer message status machine, limits, and delivery helpers.

pub const MAX_MESSAGE_LENGTH: usize = 12_000;
pub const MAX_MEMORY_VALUE_LENGTH: usize = 20_000;
pub const MAX_KEY_LENGTH: usize = 160;
pub const MAX_CONVERSATION_ID_LENGTH: usize = 160;
pub const MAX_REPLY_TO_LENGTH: usize = 160;
pub const DEFAULT_INBOX_LIMIT: i32 = 20;
pub const MAX_INBOX_LIMIT: i32 = 50;
pub const MEMORY_QUERY_LIMIT_MIN: i32 = 1;
pub const MEMORY_QUERY_LIMIT_MAX: i32 = 200;
pub const MEMORY_READ_DEFAULT_LIMIT: i32 = 50;
pub const RESERVED_MEMORY_KEYS: &[&str] =
    &["paintade.progress", "paintade.sticky", "paintade.pins"];
pub const SHARED_MEMORY_SCOPE_ID: &str = "workspace";

/// Agent-to-agent only. User/Voice type the real task body into the PTY.
pub const INBOX_WAKEUP: &str =
    "PaintADE: New peer message in the inbox. Use paintade_inbox or paintade peer_inbox and reply directly.";

pub const WAKE_FAILURE_MESSAGE: &str = "Peer wake-up could not be delivered.";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeerMessageStatus {
    Queued,
    Delivered,
    Processing,
    Complete,
    Failed,
}

impl PeerMessageStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Queued => "queued",
            Self::Delivered => "delivered",
            Self::Processing => "processing",
            Self::Complete => "complete",
            Self::Failed => "failed",
        }
    }

    pub fn from_sql(value: &str) -> Option<Self> {
        match value {
            "queued" => Some(Self::Queued),
            "delivered" => Some(Self::Delivered),
            "processing" => Some(Self::Processing),
            "complete" => Some(Self::Complete),
            "failed" => Some(Self::Failed),
            _ => None,
        }
    }

    pub fn is_terminal(self) -> bool {
        matches!(self, Self::Complete | Self::Failed)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct PeerMessage {
    pub id: String,
    pub sender_agent_id: Option<String>,
    pub sender_name: String,
    pub target_agent_id: String,
    pub target_name: String,
    pub body: String,
    pub conversation_id: Option<String>,
    pub reply_to_id: Option<String>,
    pub status: PeerMessageStatus,
    pub created_at: f64,
    pub delivered_at: Option<f64>,
    pub inbox_read_at: Option<f64>,
    pub completed_at: Option<f64>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeerMemoryScope {
    Shared,
    Thread,
    Agent,
}

impl PeerMemoryScope {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Shared => "shared",
            Self::Thread => "thread",
            Self::Agent => "agent",
        }
    }

    pub fn from_sql(value: &str) -> Option<Self> {
        match value {
            "shared" => Some(Self::Shared),
            "thread" => Some(Self::Thread),
            "agent" => Some(Self::Agent),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct PeerMemoryEntry {
    pub id: String,
    pub scope: PeerMemoryScope,
    pub scope_id: String,
    pub key: String,
    pub value: String,
    pub author_agent_id: Option<String>,
    pub author_name: String,
    pub created_at: f64,
    pub updated_at: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TerminalDelivery {
    DirectBody,
    InboxWake,
}

pub fn terminal_delivery(user_originated: bool) -> TerminalDelivery {
    if user_originated {
        TerminalDelivery::DirectBody
    } else {
        TerminalDelivery::InboxWake
    }
}

pub fn terminal_text(message: &PeerMessage, delivery: TerminalDelivery) -> &str {
    match delivery {
        TerminalDelivery::DirectBody => message.body.as_str(),
        TerminalDelivery::InboxWake => INBOX_WAKEUP,
    }
}

pub fn clamp_inbox_limit(limit: i32) -> i32 {
    limit.clamp(1, MAX_INBOX_LIMIT)
}

pub fn clamp_memory_limit(limit: i32) -> i32 {
    limit.clamp(MEMORY_QUERY_LIMIT_MIN, MEMORY_QUERY_LIMIT_MAX)
}

pub fn clean(value: Option<&str>, max: usize) -> Option<String> {
    let trimmed = value?.trim();
    if trimmed.is_empty() || trimmed.chars().count() > max {
        None
    } else {
        Some(trimmed.to_string())
    }
}

/// Agent ID match or case-insensitive name match. User/Voice is never self-send.
pub fn is_self_send(
    sender_agent_id: Option<&str>,
    sender_name: &str,
    target_id: &str,
    target_name: &str,
) -> bool {
    let Some(sender_agent_id) = sender_agent_id.filter(|id| !id.is_empty()) else {
        return false;
    };
    if sender_agent_id.eq_ignore_ascii_case(target_id) {
        return true;
    }
    crate::naming::display_names_equal(sender_name, target_name)
}

pub fn should_drop_invented_startup_task(text: &str) -> bool {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return true;
    }
    let lowered = trimmed.to_lowercase();
    lowered.contains(&INBOX_WAKEUP.to_lowercase())
        || lowered.contains("use paintade_inbox or paintade peer_inbox")
        || lowered.contains("paintade peer workspace")
        || lowered.contains("opening this card is not a task")
}

pub struct PeerMessageStatusMachine;

impl PeerMessageStatusMachine {
    pub fn allows_transition(from: PeerMessageStatus, to: PeerMessageStatus) -> bool {
        if from == to {
            return true;
        }
        match from {
            PeerMessageStatus::Queued => false,
            PeerMessageStatus::Delivered => matches!(
                to,
                PeerMessageStatus::Processing
                    | PeerMessageStatus::Complete
                    | PeerMessageStatus::Failed
            ),
            PeerMessageStatus::Processing => {
                matches!(to, PeerMessageStatus::Complete | PeerMessageStatus::Failed)
            }
            PeerMessageStatus::Complete | PeerMessageStatus::Failed => false,
        }
    }

    pub fn can_apply_wake_failure(message: &PeerMessage) -> bool {
        message.status == PeerMessageStatus::Queued && message.inbox_read_at.is_none()
    }

    pub fn after_user_direct_delivery(message: &PeerMessage, at: f64) -> Option<PeerMessage> {
        if message.sender_agent_id.is_some()
            || message.status != PeerMessageStatus::Queued
            || message.inbox_read_at.is_some()
        {
            return None;
        }
        let mut updated = message.clone();
        updated.status = PeerMessageStatus::Delivered;
        updated.delivered_at = Some(at);
        updated.inbox_read_at = Some(at);
        updated.error = None;
        Some(updated)
    }

    pub fn after_inbox_pull(message: &PeerMessage, at: f64) -> Option<PeerMessage> {
        // Only agent-originated rows may be consumed by an inbox pull — a
        // user/voice task is delivered by typing its body into the PTY, and
        // its flush callback owns the delivered transition. Letting a pull
        // consume a still-queued user row would mark it read while the body
        // is still waiting for a prompt.
        if message.sender_agent_id.is_none()
            || message.status.is_terminal()
            || message.inbox_read_at.is_some()
        {
            return None;
        }
        let mut updated = message.clone();
        updated.inbox_read_at = Some(at);
        updated.error = None;
        if updated.status == PeerMessageStatus::Queued {
            updated.status = PeerMessageStatus::Delivered;
            if updated.delivered_at.is_none() {
                updated.delivered_at = Some(at);
            }
        }
        Some(updated)
    }
}

#[derive(Debug, Clone, Default)]
pub struct PeerMessageQuery {
    pub target_agent_id: Option<String>,
    pub sender_agent_id: Option<String>,
    pub status: Option<PeerMessageStatus>,
    pub target_agent_ids: Option<Vec<String>>,
    pub limit: Option<i32>,
    pub unread_only: bool,
    pub non_terminal_only: bool,
    pub newest_first: bool,
    /// Agent pulls only ever see peer-originated rows — user/voice messages
    /// are terminal-typed tasks, not inbox items.
    pub agent_origin_only: bool,
}

#[derive(Debug, Clone, Default)]
pub struct PeerMemoryQuery {
    pub scope: Option<PeerMemoryScope>,
    pub scope_id: Option<String>,
    pub key: Option<String>,
    pub query: Option<String>,
    pub limit: Option<i32>,
    /// When set, the query only returns rows an agent with this id may see:
    /// shared and thread scope plus its own agent-scope rows. Applied in
    /// SQL so foreign agent-scope rows cannot consume the `LIMIT` slots.
    pub visible_to_agent: Option<String>,
    /// Reserved `paintade.*` keys are host/UI machinery — agent surfaces
    /// must not list, search, or fetch them even by exact key.
    pub exclude_reserved: bool,
}

pub fn is_reserved_memory_key(key: &str) -> bool {
    RESERVED_MEMORY_KEYS.contains(&key)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn message(id: &str, status: PeerMessageStatus, sender: Option<&str>) -> PeerMessage {
        PeerMessage {
            id: id.to_string(),
            sender_agent_id: sender.map(str::to_string),
            sender_name: if sender.is_none() { "user" } else { "Sender" }.to_string(),
            target_agent_id: "target".to_string(),
            target_name: "Target".to_string(),
            body: "Inspect the project".to_string(),
            conversation_id: Some("thread-1".to_string()),
            reply_to_id: None,
            status,
            created_at: 1_000.0 + id.len() as f64,
            delivered_at: None,
            inbox_read_at: None,
            completed_at: None,
            error: None,
        }
    }

    #[test]
    fn wake_string_is_byte_for_byte() {
        assert_eq!(
            INBOX_WAKEUP,
            "PaintADE: New peer message in the inbox. Use paintade_inbox or paintade peer_inbox and reply directly."
        );
        assert!(!INBOX_WAKEUP.is_empty());
    }

    #[test]
    fn late_wake_failure_cannot_regress_read_or_terminal_messages() {
        for status in [
            PeerMessageStatus::Delivered,
            PeerMessageStatus::Processing,
            PeerMessageStatus::Complete,
            PeerMessageStatus::Failed,
        ] {
            let mut current = message(status.as_str(), status, Some("sender"));
            current.inbox_read_at = Some(1.0);
            assert!(
                !PeerMessageStatusMachine::can_apply_wake_failure(&current),
                "{}",
                status.as_str()
            );
        }
        let queued = message("queued", PeerMessageStatus::Queued, Some("sender"));
        assert!(PeerMessageStatusMachine::can_apply_wake_failure(&queued));
    }

    #[test]
    fn agent_cannot_send_a_peer_message_to_itself() {
        assert!(is_self_send(Some("nemi-id"), "Nemi", "nemi-id", "Nemi"));
        assert!(is_self_send(Some("nemi-id"), "Nemi", "other-id", "nemi"));
        assert!(!is_self_send(Some("nemi-id"), "Nemi", "keno-id", "Keno"));
        assert!(!is_self_send(None, "user", "nemi-id", "Nemi"));
    }

    #[test]
    fn user_and_voice_type_the_task_body_instead_of_an_inbox_wake() {
        let queued = message("direct", PeerMessageStatus::Queued, None);
        assert_eq!(terminal_delivery(true), TerminalDelivery::DirectBody);
        assert_eq!(terminal_delivery(false), TerminalDelivery::InboxWake);
        assert_eq!(
            terminal_text(&queued, TerminalDelivery::DirectBody),
            queued.body
        );
        assert_eq!(
            terminal_text(&queued, TerminalDelivery::InboxWake),
            INBOX_WAKEUP
        );
        let delivered = PeerMessageStatusMachine::after_user_direct_delivery(&queued, 3_000.0)
            .expect("user PTY write should deliver");
        assert_eq!(delivered.status, PeerMessageStatus::Delivered);
        assert_eq!(delivered.delivered_at, Some(3_000.0));
        assert_eq!(delivered.inbox_read_at, Some(3_000.0));
        assert!(PeerMessageStatusMachine::after_user_direct_delivery(
            &message("from-agent", PeerMessageStatus::Queued, Some("sender")),
            3_000.0
        )
        .is_none());
    }

    #[test]
    fn invented_bootstrap_text_is_not_treated_as_first_task() {
        assert!(should_drop_invented_startup_task(INBOX_WAKEUP));
        assert!(should_drop_invented_startup_task(
            "PaintADE peer workspace. Use paintade_inbox or paintade peer_inbox."
        ));
        assert!(!should_drop_invented_startup_task(
            "Review the README and summarize the setup steps."
        ));
    }

    #[test]
    fn inbox_pull_preserves_processing_and_rejects_terminal_rows() {
        let queued = message("queued", PeerMessageStatus::Queued, Some("sender"));
        let processing = message("delivered", PeerMessageStatus::Processing, Some("sender"));
        let complete = message("complete", PeerMessageStatus::Complete, Some("sender"));
        let queued_result = PeerMessageStatusMachine::after_inbox_pull(&queued, 2_000.0).unwrap();
        assert_eq!(queued_result.status, PeerMessageStatus::Delivered);
        assert_eq!(queued_result.inbox_read_at, Some(2_000.0));
        let processing_result =
            PeerMessageStatusMachine::after_inbox_pull(&processing, 2_000.0).unwrap();
        assert_eq!(processing_result.status, PeerMessageStatus::Processing);
        assert!(PeerMessageStatusMachine::after_inbox_pull(&complete, 2_000.0).is_none());
    }

    #[test]
    fn queued_cannot_advance_via_generic_transition() {
        assert!(!PeerMessageStatusMachine::allows_transition(
            PeerMessageStatus::Queued,
            PeerMessageStatus::Delivered
        ));
        assert!(PeerMessageStatusMachine::allows_transition(
            PeerMessageStatus::Queued,
            PeerMessageStatus::Queued
        ));
    }
}
