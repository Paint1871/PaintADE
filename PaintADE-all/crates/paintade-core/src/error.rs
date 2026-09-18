//! Content-free error types for the control plane.

use std::fmt;

/// Failures from opening, migrating, or querying `sessions.db`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StoreError {
    Unavailable,
    Migration,
    /// A `BEGIN`/`COMMIT`/`ROLLBACK` failed but the connection was left in a
    /// known-clean state (the post-failure rollback succeeded).
    Transaction,
    Query,
    /// A transaction could neither commit nor roll back — the pooled
    /// connection may still be inside it, so the store is permanently dead.
    Wedged,
}

impl fmt::Display for StoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Unavailable => "unavailable",
            Self::Migration => "migration",
            Self::Transaction => "transaction",
            Self::Query => "query",
            Self::Wedged => "wedged",
        })
    }
}

impl std::error::Error for StoreError {}

/// Wire-facing peer API errors. A query failure is never `NotFound`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PeerError {
    Unauthorized,
    InvalidArgs(String),
    NotFound,
    Conflict(String),
    Persistence,
    /// The durable row was fine but the provider terminal rejected the write —
    /// mapped to `unavailable` on the wire with a delivery-specific message.
    Delivery(&'static str),
}

impl fmt::Display for PeerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Unauthorized => f.write_str("unauthorized"),
            Self::InvalidArgs(message) => write!(f, "invalidArgs: {message}"),
            Self::NotFound => f.write_str("notFound"),
            Self::Conflict(message) => write!(f, "conflict: {message}"),
            Self::Persistence => f.write_str("persistence"),
            Self::Delivery(message) => write!(f, "unavailable: {message}"),
        }
    }
}

impl std::error::Error for PeerError {}

impl From<StoreError> for PeerError {
    fn from(_value: StoreError) -> Self {
        Self::Persistence
    }
}

/// Maps store outcomes onto the peer API so a broken store cannot look empty.
pub enum PeerStoreOutcome {}

impl PeerStoreOutcome {
    pub fn load_miss(store_operational: bool) -> PeerError {
        if store_operational {
            PeerError::NotFound
        } else {
            PeerError::Persistence
        }
    }

    pub fn update_miss(
        store_operational: bool,
        current: Option<&crate::peer::PeerMessage>,
        requested_status: crate::peer::PeerMessageStatus,
    ) -> Result<crate::peer::PeerMessage, PeerError> {
        if !store_operational {
            return Err(PeerError::Persistence);
        }
        match current {
            None => Err(PeerError::NotFound),
            Some(message) if message.status == requested_status => Ok(message.clone()),
            Some(message) => Err(PeerError::Conflict(format!(
                "Peer message status changed concurrently (now {}; wanted {}).",
                message.status.as_str(),
                requested_status.as_str()
            ))),
        }
    }
}
