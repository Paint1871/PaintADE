//! Voice stack: Realtime conversation, hold-to-dictate transcription and
//! standalone TTS, each with a selectable backend — Grok over the shared
//! Grok CLI OAuth session (mirrors `PaintADE-mac/Sources/PaintADE/Grok*.swift`)
//! or OpenAI/Groq over API keys. Credentials and audio stay host-side so the
//! webview never sees tokens, keys or raw PCM.

pub mod audio;
pub mod keys;
pub mod manager;
pub mod oauth;
pub mod realtime;
pub mod stt;
pub mod tools;
pub mod tts;
