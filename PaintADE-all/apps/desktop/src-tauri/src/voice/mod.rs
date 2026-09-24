//! Grok voice stack: OAuth session sharing, standalone TTS and the Realtime
//! transport. Mirrors `PaintADE-mac/Sources/PaintADE/Grok*.swift`; credentials
//! and audio stay host-side so the webview never sees tokens or raw PCM.

pub mod audio;
pub mod manager;
pub mod oauth;
pub mod realtime;
pub mod stt;
pub mod tools;
pub mod tts;
