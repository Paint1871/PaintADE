//! Identity is looked up from the presented secret. Missing grants nothing.

use std::collections::HashMap;

use sha2::{Digest, Sha256};

use crate::codec::TOKEN_HEX_LEN;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentIdentity {
    pub agent_id: String,
    pub name: String,
    pub is_orchestrator: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CallerAuthority {
    User,
    Agent(AgentIdentity),
    None,
}

impl CallerAuthority {
    pub fn agent_id(&self) -> Option<&str> {
        match self {
            Self::Agent(identity) => Some(identity.agent_id.as_str()),
            Self::User | Self::None => None,
        }
    }

    pub fn audit_name(&self) -> &str {
        match self {
            Self::Agent(identity) => identity.name.as_str(),
            Self::User => "user",
            Self::None => "extern",
        }
    }

    pub fn is_none(&self) -> bool {
        matches!(self, Self::None)
    }
}

#[derive(Debug, Default)]
pub struct BridgeAgentRegistry {
    identity_by_hash: HashMap<String, AgentIdentity>,
    hash_by_agent_id: HashMap<String, String>,
}

impl BridgeAgentRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn register(&mut self, agent_id: &str, name: &str, is_orchestrator: bool) -> String {
        let token = make_token();
        let hash = sha256_hex(&token);
        self.identity_by_hash.insert(
            hash.clone(),
            AgentIdentity {
                agent_id: agent_id.to_string(),
                name: name.to_string(),
                is_orchestrator,
            },
        );
        self.hash_by_agent_id.insert(agent_id.to_string(), hash);
        token
    }

    pub fn resolve(&self, token: &str) -> Option<AgentIdentity> {
        if token.is_empty() {
            return None;
        }
        self.identity_by_hash.get(&sha256_hex(token)).cloned()
    }

    pub fn revoke(&mut self, agent_id: &str) {
        if let Some(hash) = self.hash_by_agent_id.remove(agent_id) {
            self.identity_by_hash.remove(&hash);
        }
    }

    pub fn set_orchestrator(&mut self, agent_id: &str, is_orchestrator: bool) {
        let Some(hash) = self.hash_by_agent_id.get(agent_id) else {
            return;
        };
        if let Some(identity) = self.identity_by_hash.get_mut(hash) {
            identity.is_orchestrator = is_orchestrator;
        }
    }

    /// Display-name change: the token stays valid — only the identity's
    /// name (what peers resolve and cards display) is updated.
    pub fn rename(&mut self, agent_id: &str, name: &str) {
        let Some(hash) = self.hash_by_agent_id.get(agent_id) else {
            return;
        };
        if let Some(identity) = self.identity_by_hash.get_mut(hash) {
            identity.name = name.to_string();
        }
    }

    pub fn stored_values_exclude_raw_token(&self, token: &str) -> bool {
        let hash = sha256_hex(token);
        self.identity_by_hash.contains_key(&hash) && !self.identity_by_hash.contains_key(token)
    }
}

pub fn make_token() -> String {
    let mut bytes = [0u8; 32];
    if getrandom::getrandom(&mut bytes).is_ok() {
        return hex_encode(&bytes);
    }
    let fallback = format!(
        "{}{}",
        uuid::Uuid::new_v4().simple(),
        uuid::Uuid::new_v4().simple()
    );
    fallback.chars().take(TOKEN_HEX_LEN).collect()
}

pub fn token_matches(presented: &str, expected: &str) -> bool {
    let presented = presented.as_bytes();
    let expected = expected.as_bytes();
    if expected.is_empty() || presented.len() != expected.len() {
        return false;
    }
    let mut difference = 0u8;
    for index in 0..expected.len() {
        difference |= presented[index] ^ expected[index];
    }
    difference == 0
}

pub fn is_hex_token(token: &str) -> bool {
    token.len() == TOKEN_HEX_LEN && token.bytes().all(|b| b.is_ascii_hexdigit())
}

pub fn resolve_authority(
    token: &str,
    user_token: &str,
    registry: &BridgeAgentRegistry,
) -> CallerAuthority {
    if !is_hex_token(token) {
        return CallerAuthority::None;
    }
    let normalized = token.to_ascii_lowercase();
    if token_matches(&normalized, user_token) {
        return CallerAuthority::User;
    }
    if let Some(identity) = registry.resolve(&normalized) {
        return CallerAuthority::Agent(identity);
    }
    CallerAuthority::None
}

pub fn sha256_hex(value: &str) -> String {
    hex_encode(&Sha256::digest(value.as_bytes()))
}

pub fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push(HEX[(byte >> 4) as usize] as char);
        out.push(HEX[(byte & 0x0f) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_token_is_none_not_user() {
        let registry = BridgeAgentRegistry::new();
        let user = make_token();
        assert_eq!(
            resolve_authority("", &user, &registry),
            CallerAuthority::None
        );
        assert_eq!(
            resolve_authority("bad", &user, &registry),
            CallerAuthority::None
        );
    }

    #[test]
    fn registry_stores_hashes_not_raw_tokens() {
        let mut registry = BridgeAgentRegistry::new();
        let token = registry.register("agent-1", "Keno", false);
        assert!(registry.stored_values_exclude_raw_token(&token));
        assert_eq!(
            registry.resolve(&token).map(|id| id.agent_id),
            Some("agent-1".into())
        );
    }

    #[test]
    fn user_token_wins_constant_time() {
        let mut registry = BridgeAgentRegistry::new();
        let user = make_token();
        let agent = registry.register("agent-1", "Keno", false);
        assert_eq!(
            resolve_authority(&user, &user, &registry),
            CallerAuthority::User
        );
        match resolve_authority(&agent, &user, &registry) {
            CallerAuthority::Agent(identity) => assert_eq!(identity.agent_id, "agent-1"),
            other => panic!("expected agent, got {other:?}"),
        }
    }

    #[test]
    fn rename_keeps_the_token_and_swaps_the_name() {
        let mut registry = BridgeAgentRegistry::new();
        let token = registry.register("agent-1", "Keno", false);
        registry.rename("agent-1", "Foxtrot");
        match registry.resolve(&token) {
            Some(identity) => {
                assert_eq!(identity.agent_id, "agent-1");
                assert_eq!(identity.name, "Foxtrot");
            }
            None => panic!("token must still resolve after a rename"),
        }
        // An unknown agent id is a no-op, not a panic.
        registry.rename("agent-404", "Nobody");
    }
}
