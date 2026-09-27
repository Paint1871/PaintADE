//! Standalone Text-to-Speech for short PaintADE status phrases.
//!
//! Port of `GrokTTS.swift`: separate transport from Realtime Voice. The
//! backend is xAI (shared Grok CLI OAuth session) or OpenAI `/audio/speech`
//! (stored API key). The MP3 response stays in memory and is forwarded to
//! the webview as a `voice:tts` event — no speech file is ever persisted and
//! no token or key ever leaves the host.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use base64::Engine;
use serde_json::{json, Value};
use tauri::{AppHandle, Emitter};

use super::keys::{ApiKeys, KeyProvider};
use super::oauth::{GrokOAuthStore, OAuthError};

const ENDPOINT: &str = "https://api.x.ai/v1/tts";
const OPENAI_ENDPOINT: &str = "https://api.openai.com/v1/audio/speech";
const OPENAI_MODEL: &str = "gpt-4o-mini-tts";
const TEXT_CAP: usize = 1_000;
/// Content-free event names; audio is base64 MP3 in the payload.
pub const TTS_EVENT: &str = "voice:tts";
pub const TTS_STOP_EVENT: &str = "voice:tts-stop";

#[derive(Debug)]
pub enum TtsError {
    Auth(OAuthError),
    MissingKey(KeyProvider),
    HttpStatus(u16),
    InvalidAudio,
    Network,
}

impl std::fmt::Display for TtsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            TtsError::Auth(error) => write!(f, "{error}"),
            TtsError::MissingKey(provider) => {
                f.write_str(&super::keys::missing_key_message(*provider))
            }
            TtsError::HttpStatus(code) => write!(f, "TTS HTTP {code}"),
            TtsError::InvalidAudio => write!(f, "TTS returned no playable audio"),
            TtsError::Network => write!(f, "TTS request failed"),
        }
    }
}

impl std::error::Error for TtsError {}

/// Request body — kept as a function so tests pin the wire format against the
/// Swift payload (`voice_id`, `language`, nested `output_format`).
fn request_payload(text: &str, voice: &str) -> Value {
    let capped: String = text.chars().take(TEXT_CAP).collect();
    json!({
        "text": capped,
        "voice_id": voice,
        "language": "en",
        "output_format": {
            "codec": "mp3",
            "sample_rate": 24_000,
            "bit_rate": 128_000,
        },
        "text_normalization": true,
    })
}

/// OpenAI `/audio/speech` body. Same text cap as the xAI path — these are
/// short status phrases, and the cap bounds cost on both services.
fn openai_payload(text: &str, voice: &str) -> Value {
    let capped: String = text.chars().take(TEXT_CAP).collect();
    json!({
        "model": OPENAI_MODEL,
        "input": capped,
        "voice": voice,
        "response_format": "mp3",
    })
}

/// Which service synthesizes speech.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TtsProvider {
    Grok,
    OpenAi,
}

impl TtsProvider {
    /// `ttsEngine` config value → backend; `off` (or anything else) is none.
    pub fn from_engine(engine: &str) -> Option<Self> {
        match engine {
            "grok" => Some(Self::Grok),
            "openai" => Some(Self::OpenAi),
            _ => None,
        }
    }
}

/// Swift parity: 200 + an `audio/*` content type + more than a trivial header
/// worth of bytes before the payload is treated as playable.
fn validate_response(
    status: u16,
    content_type: Option<&str>,
    bytes: usize,
) -> Result<(), TtsError> {
    if status != 200 {
        return Err(TtsError::HttpStatus(status));
    }
    let audio_type = content_type
        .map(|ct| ct.to_lowercase().contains("audio"))
        .unwrap_or(false);
    if bytes <= 128 || !audio_type {
        return Err(TtsError::InvalidAudio);
    }
    Ok(())
}

pub struct Tts {
    provider: TtsProvider,
    oauth: Arc<GrokOAuthStore>,
    keys: Arc<ApiKeys>,
    voice: String,
    client: reqwest::Client,
    /// Bumped on every speak/stop so a late response cannot play after a
    /// newer utterance or a barge-in (Swift `generation`).
    generation: AtomicU64,
}

impl Tts {
    pub fn new(
        provider: TtsProvider,
        oauth: Arc<GrokOAuthStore>,
        keys: Arc<ApiKeys>,
        voice: String,
    ) -> Self {
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(25))
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());
        Self {
            provider,
            oauth,
            keys,
            voice,
            client,
            generation: AtomicU64::new(0),
        }
    }

    pub fn voice(&self) -> &str {
        &self.voice
    }

    pub fn provider(&self) -> TtsProvider {
        self.provider
    }

    /// Barge-in: bump the generation so an in-flight synthesis is discarded
    /// and tell the webview to drop any current playback.
    pub fn stop(&self, app: &AppHandle) {
        self.generation.fetch_add(1, Ordering::SeqCst);
        let _ = app.emit(TTS_STOP_EVENT, ());
    }

    /// Reserve a generation for a queued utterance. Callers capture this at
    /// enqueue time — before the async task exists — so a `stop` landing
    /// between enqueue and the task's first poll still invalidates it.
    pub fn next_generation(&self) -> u64 {
        self.generation.fetch_add(1, Ordering::SeqCst) + 1
    }

    /// Whether a reserved generation is still the newest — false once a
    /// later `speak` reservation or a `stop` superseded it.
    fn is_current(&self, generation: u64) -> bool {
        self.generation.load(Ordering::SeqCst) == generation
    }

    /// Synthesize `text` and push the MP3 to the frontend. `generation` must
    /// come from `next_generation` at enqueue time. Returns the generation
    /// that was emitted, or `None` when a newer utterance or a stop
    /// superseded this one (same contract as the Swift guard chain). A
    /// stale generation skips the request entirely — no wasted synthesis.
    pub async fn speak(
        &self,
        app: &AppHandle,
        text: &str,
        generation: u64,
    ) -> Result<Option<u64>, TtsError> {
        let trimmed = text.trim();
        if trimmed.is_empty() || !self.is_current(generation) {
            return Ok(None);
        }
        let audio = self.synthesize(trimmed).await?;
        if !self.is_current(generation) {
            return Ok(None);
        }
        let _ = app.emit(
            TTS_EVENT,
            json!({
                "id": generation,
                "audio": base64::engine::general_purpose::STANDARD.encode(&audio),
            }),
        );
        Ok(Some(generation))
    }

    async fn synthesize(&self, text: &str) -> Result<Vec<u8>, TtsError> {
        let (endpoint, bearer, payload) = match self.provider {
            TtsProvider::Grok => (
                ENDPOINT,
                self.oauth.bearer_token().await.map_err(TtsError::Auth)?,
                request_payload(text, &self.voice),
            ),
            TtsProvider::OpenAi => (
                OPENAI_ENDPOINT,
                self.keys
                    .get(KeyProvider::OpenAi)
                    .ok_or(TtsError::MissingKey(KeyProvider::OpenAi))?,
                openai_payload(text, &self.voice),
            ),
        };
        let response = self
            .client
            .post(endpoint)
            .bearer_auth(bearer)
            .json(&payload)
            .send()
            .await
            .map_err(|_| TtsError::Network)?;
        let status = response.status().as_u16();
        let content_type = response
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .map(str::to_string);
        let bytes = response.bytes().await.map_err(|_| TtsError::Network)?;
        validate_response(status, content_type.as_deref(), bytes.len())?;
        Ok(bytes.to_vec())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn payload_matches_swift_wire_format() {
        let payload = request_payload("hello", "eve");
        assert_eq!(payload["voice_id"], "eve");
        assert_eq!(payload["language"], "en");
        assert_eq!(payload["output_format"]["codec"], "mp3");
        assert_eq!(payload["output_format"]["sample_rate"], 24_000);
        assert_eq!(payload["output_format"]["bit_rate"], 128_000);
        assert_eq!(payload["text_normalization"], true);
    }

    #[test]
    fn payload_caps_text_at_thousand_chars() {
        let long = "x".repeat(1_500);
        let payload = request_payload(&long, "eve");
        assert_eq!(payload["text"].as_str().unwrap().chars().count(), 1_000);
    }

    #[test]
    fn reserved_generations_invalidate_earlier_utterances() {
        // `speak` reserves at enqueue time — a later reservation or a
        // stop's bump must retire every older utterance before it ever
        // reaches the network, so nothing stale can play over a Realtime
        // session or a newer line.
        let tts = Tts::new(
            TtsProvider::Grok,
            Arc::new(GrokOAuthStore::new()),
            Arc::new(ApiKeys::new(std::env::temp_dir())),
            "eve".into(),
        );
        let first = tts.next_generation();
        let second = tts.next_generation();
        assert!(tts.is_current(second));
        assert!(!tts.is_current(first));
        tts.generation.fetch_add(1, Ordering::SeqCst); // a stop's bump
        assert!(!tts.is_current(second));
    }

    #[test]
    fn openai_payload_matches_speech_api() {
        let payload = openai_payload("hello", "marin");
        assert_eq!(payload["model"], OPENAI_MODEL);
        assert_eq!(payload["input"], "hello");
        assert_eq!(payload["voice"], "marin");
        assert_eq!(payload["response_format"], "mp3");
        let long = "x".repeat(1_500);
        assert_eq!(
            openai_payload(&long, "marin")["input"]
                .as_str()
                .unwrap()
                .chars()
                .count(),
            TEXT_CAP
        );
    }

    #[test]
    fn engine_values_map_to_backends() {
        assert_eq!(TtsProvider::from_engine("grok"), Some(TtsProvider::Grok));
        assert_eq!(
            TtsProvider::from_engine("openai"),
            Some(TtsProvider::OpenAi)
        );
        assert_eq!(TtsProvider::from_engine("off"), None);
    }

    #[test]
    fn response_validation_matches_swift_rules() {
        assert!(validate_response(200, Some("audio/mpeg"), 4_096).is_ok());
        assert!(matches!(
            validate_response(401, Some("audio/mpeg"), 4_096),
            Err(TtsError::HttpStatus(401))
        ));
        assert!(matches!(
            validate_response(200, Some("application/json"), 4_096),
            Err(TtsError::InvalidAudio)
        ));
        assert!(matches!(
            validate_response(200, Some("audio/mpeg"), 100),
            Err(TtsError::InvalidAudio)
        ));
        assert!(matches!(
            validate_response(200, None, 4_096),
            Err(TtsError::InvalidAudio)
        ));
    }
}
