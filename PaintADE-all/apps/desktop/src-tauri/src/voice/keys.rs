//! API keys for the key-based voice providers (OpenAI, Groq).
//!
//! Kept in their own owner-only file next to `config.json` instead of inside
//! it: `config_get` hands the whole config to the webview, while a key is
//! write-only from the UI's point of view — it can be saved, cleared and
//! reported as present, but never read back out of the host.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Mutex;

const KEYS_FILE: &str = "voice-keys.json";
const MAX_KEY_LEN: usize = 512;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyProvider {
    OpenAi,
    Groq,
}

impl KeyProvider {
    pub const ALL: [KeyProvider; 2] = [KeyProvider::OpenAi, KeyProvider::Groq];

    pub fn parse(id: &str) -> Option<Self> {
        match id {
            "openai" => Some(Self::OpenAi),
            "groq" => Some(Self::Groq),
            _ => None,
        }
    }

    pub fn id(self) -> &'static str {
        match self {
            Self::OpenAi => "openai",
            Self::Groq => "groq",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::OpenAi => "OpenAI",
            Self::Groq => "Groq",
        }
    }
}

pub struct ApiKeys {
    path: PathBuf,
    /// Serializes read-modify-write of the file.
    lock: Mutex<()>,
}

impl ApiKeys {
    pub fn new(root: PathBuf) -> Self {
        Self {
            path: root.join(KEYS_FILE),
            lock: Mutex::new(()),
        }
    }

    fn load(&self) -> BTreeMap<String, String> {
        paintade_bridge::read_restricted(&self.path, 16 * 1024, false)
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    fn store(&self, keys: &BTreeMap<String, String>) -> Result<(), String> {
        let data = serde_json::to_vec_pretty(keys)
            .map_err(|_| "Keys could not be encoded.".to_string())?;
        if paintade_bridge::atomic_write_restricted(&data, &self.path) {
            Ok(())
        } else {
            Err("The API key could not be saved.".into())
        }
    }

    pub fn get(&self, provider: KeyProvider) -> Option<String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        self.load()
            .remove(provider.id())
            .filter(|key| !key.is_empty())
    }

    pub fn has(&self, provider: KeyProvider) -> bool {
        self.get(provider).is_some()
    }

    pub fn set(&self, provider: KeyProvider, key: &str) -> Result<(), String> {
        let key = validate_key(key)?;
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut keys = self.load();
        keys.insert(provider.id().to_string(), key.to_string());
        self.store(&keys)
    }

    pub fn clear(&self, provider: KeyProvider) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut keys = self.load();
        if keys.remove(provider.id()).is_none() {
            return Ok(());
        }
        self.store(&keys)
    }
}

/// A pasted key is one opaque visible-ASCII token; anything else (spaces,
/// newlines, a whole pasted sentence) is a paste mistake, not a key.
fn validate_key(raw: &str) -> Result<&str, String> {
    let key = raw.trim();
    if key.is_empty() {
        return Err("Paste an API key first.".into());
    }
    if key.len() > MAX_KEY_LEN || !key.bytes().all(|b| b.is_ascii_graphic()) {
        return Err("That does not look like an API key.".into());
    }
    Ok(key)
}

/// Uniform "key missing" message for every key-based voice surface.
pub fn missing_key_message(provider: KeyProvider) -> String {
    format!(
        "{} API key missing — add it in Settings → Voice & connections.",
        provider.label()
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_root(name: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("paintade-keys-{name}-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn keys_round_trip_per_provider_and_clear() {
        let root = temp_root("roundtrip");
        let keys = ApiKeys::new(root.clone());
        assert!(!keys.has(KeyProvider::OpenAi));
        keys.set(KeyProvider::OpenAi, "  sk-test-123  ").unwrap();
        keys.set(KeyProvider::Groq, "gsk_abc").unwrap();
        assert_eq!(
            keys.get(KeyProvider::OpenAi).as_deref(),
            Some("sk-test-123")
        );
        assert_eq!(keys.get(KeyProvider::Groq).as_deref(), Some("gsk_abc"));
        keys.clear(KeyProvider::OpenAi).unwrap();
        assert!(!keys.has(KeyProvider::OpenAi));
        assert!(keys.has(KeyProvider::Groq));
        // Survives a fresh instance (persisted, not cached).
        assert!(ApiKeys::new(root.clone()).has(KeyProvider::Groq));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[cfg(unix)]
    #[test]
    fn key_file_is_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let root = temp_root("mode");
        ApiKeys::new(root.clone())
            .set(KeyProvider::OpenAi, "sk-x")
            .unwrap();
        let mode = std::fs::metadata(root.join(KEYS_FILE))
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o600);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn paste_mistakes_are_rejected() {
        assert!(validate_key("").is_err());
        assert!(validate_key("   ").is_err());
        assert!(validate_key("sk-abc def").is_err());
        assert!(validate_key("sk-abc\nsk-def").is_err());
        assert!(validate_key(&"x".repeat(600)).is_err());
        assert_eq!(validate_key(" sk-proj-AbC_12 ").unwrap(), "sk-proj-AbC_12");
    }

    #[test]
    fn provider_ids_round_trip() {
        for provider in KeyProvider::ALL {
            assert_eq!(KeyProvider::parse(provider.id()), Some(provider));
        }
        assert_eq!(KeyProvider::parse("grok"), None);
    }
}
