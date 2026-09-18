//! Grok Realtime transport — port of `GrokRealtimeVoiceController`.
//!
//! Flow: OAuth bearer → ephemeral `client_secrets` → `wss://api.x.ai/v1/
//! realtime?model=…` → `session.update` (PCM 24 kHz, server VAD, the
//! `paintade_*` tool set) → mic append / audio-delta playback / batched
//! tool dispatch through the shared host gates. Tokens and PCM never reach
//! the webview; it only sees state, transcript and error events.

use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use base64::Engine;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tauri::{AppHandle, Emitter};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

use super::audio::{MicCapture, PlaybackQueue, SpeakerPlayback};
use super::oauth::GrokOAuthStore;
use super::tools::{handle_voice_tool, SESSION_INSTRUCTIONS};
use crate::host::DesktopHost;

const CLIENT_SECRETS_URL: &str = "https://api.x.ai/v1/realtime/client_secrets";
const SOCKET_BASE: &str = "wss://api.x.ai/v1/realtime";
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);
/// PCM16 chunks per websocket append — ~50 ms of 24 kHz mono audio per
/// message, matching the Swift producer's cadence.
const MIC_CHUNK_SAMPLES: usize = 1_200;

pub const STATE_EVENT: &str = "voice:state";
pub const TRANSCRIPT_EVENT: &str = "voice:transcript";
pub const ERROR_EVENT: &str = "voice:error";

#[derive(Debug)]
pub enum VoiceError {
    Auth(String),
    ClientSecret(String),
    Connect(String),
    HandshakeTimeout,
    Audio(String),
    Server(String),
    Closed,
}

impl std::fmt::Display for VoiceError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            VoiceError::Auth(m) => write!(f, "{m}"),
            VoiceError::ClientSecret(m) => write!(f, "Grok Realtime session failed: {m}"),
            VoiceError::Connect(m) => write!(f, "Grok Realtime could not connect: {m}"),
            VoiceError::HandshakeTimeout => {
                write!(f, "Grok Realtime handshake timed out.")
            }
            VoiceError::Audio(m) => write!(f, "{m}"),
            VoiceError::Server(m) => write!(f, "Grok Realtime error: {m}"),
            VoiceError::Closed => write!(f, "Grok Realtime connection closed."),
        }
    }
}

impl std::error::Error for VoiceError {}

/// Port of `GrokToolBatchTracker`: several function calls may belong to one
/// provider response; exactly one `response.create` follows the last output.
#[derive(Default)]
struct ToolBatch {
    pending_call_ids: HashSet<String>,
    response_finished: bool,
    response_requested: bool,
    has_calls: bool,
}

impl ToolBatch {
    fn reset(&mut self) {
        self.pending_call_ids.clear();
        self.response_finished = false;
        self.response_requested = false;
        self.has_calls = false;
    }

    fn register_call(&mut self, call_id: &str) {
        if self.pending_call_ids.insert(call_id.to_string()) {
            self.has_calls = true;
        }
    }

    fn mark_response_finished(&mut self) -> bool {
        self.response_finished = true;
        self.take_response_request()
    }

    fn finish_call(&mut self, call_id: &str) -> Option<bool> {
        if self.pending_call_ids.remove(call_id) {
            Some(self.take_response_request())
        } else {
            None
        }
    }

    fn take_response_request(&mut self) -> bool {
        if !self.has_calls
            || !self.response_finished
            || !self.pending_call_ids.is_empty()
            || self.response_requested
        {
            return false;
        }
        self.response_requested = true;
        true
    }
}

/// Port of `GrokVoiceOutputGate`: while assistant audio is scheduled, mic
/// frames are dropped locally so a weak echo-cancellation path can never
/// upload PaintADE's own answer as a new user turn.
struct OutputGate {
    blocked: AtomicBool,
}

impl OutputGate {
    fn new() -> Self {
        Self {
            blocked: AtomicBool::new(false),
        }
    }
}

fn emit_state(app: &AppHandle, state: &str) {
    let _ = app.emit(STATE_EVENT, json!({"state": state}));
}

fn emit_transcript(app: &AppHandle, role: &str, text: &str) {
    let _ = app.emit(TRANSCRIPT_EVENT, json!({"role": role, "text": text}));
}

fn emit_error(app: &AppHandle, message: &str) {
    let _ = app.emit(ERROR_EVENT, json!({"message": message}));
}

fn emit_speaking(app: &AppHandle, speaking: bool) {
    let _ = app.emit(STATE_EVENT, json!({"speaking": speaking}));
}

async fn request_client_secret(bearer: &str) -> Result<String, VoiceError> {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(25))
        .build()
        .map_err(|_| VoiceError::ClientSecret("HTTP client unavailable".into()))?;
    let response = client
        .post(CLIENT_SECRETS_URL)
        .bearer_auth(bearer)
        .json(&json!({"expires_after": {"seconds": 300}}))
        .send()
        .await
        .map_err(|_| VoiceError::ClientSecret("request failed".into()))?;
    if response.status().as_u16() != 200 {
        return Err(VoiceError::ClientSecret(format!(
            "HTTP {}",
            response.status().as_u16()
        )));
    }
    let root: Value = response
        .json()
        .await
        .map_err(|_| VoiceError::ClientSecret("invalid response".into()))?;
    // xAI currently returns { value, expires_at }; accept the nested
    // client_secret shape as a compatibility fallback (Swift parity).
    let value = root
        .get("value")
        .and_then(Value::as_str)
        .or_else(|| {
            root.get("client_secret")
                .and_then(|cs| cs.get("value"))
                .and_then(Value::as_str)
        })
        .filter(|v| !v.is_empty())
        .ok_or_else(|| VoiceError::ClientSecret("invalid client secret".into()))?;
    Ok(value.to_string())
}

/// `session.update` payload — field-for-field port of the Swift session dict.
fn session_update(voice: &str) -> Value {
    json!({
        "type": "session.update",
        "session": {
            "voice": voice,
            "instructions": SESSION_INSTRUCTIONS,
            "reasoning": {"effort": "none"},
            "audio": {
                "input": {
                    "format": {"type": "audio/pcm", "rate": 24_000},
                    "transcription": {
                        "model": "grok-transcribe",
                        "language_hint": "en",
                    },
                },
                "output": {
                    "format": {"type": "audio/pcm", "rate": 24_000},
                },
            },
            "turn_detection": {
                "type": "server_vad",
                "threshold": 0.5,
                "prefix_padding_ms": 300,
                "silence_duration_ms": 600,
            },
            "tools": super::tools::tool_schemas(),
        }
    })
}

/// Running session handle — `stop` aborts the task and drops cpal streams,
/// which synchronously releases the microphone like the Swift teardown.
pub struct RealtimeSession {
    cancel: tokio::sync::watch::Sender<bool>,
    task: tokio::task::JoinHandle<()>,
}

impl RealtimeSession {
    pub fn stop(self) {
        let _ = self.cancel.send(true);
        self.task.abort();
    }
}

#[allow(clippy::too_many_arguments)]
pub fn start(
    app: AppHandle,
    host: DesktopHost,
    oauth: Arc<GrokOAuthStore>,
    model: String,
    voice: String,
    active: Arc<AtomicBool>,
    idle_timeout_sec: f64,
) -> RealtimeSession {
    let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
    let task = tokio::spawn(run(
        app,
        host,
        oauth,
        model,
        voice,
        cancel_rx,
        active,
        idle_timeout_sec,
    ));
    RealtimeSession {
        cancel: cancel_tx,
        task,
    }
}

#[allow(clippy::too_many_arguments)]
async fn run(
    app: AppHandle,
    host: DesktopHost,
    oauth: Arc<GrokOAuthStore>,
    model: String,
    voice: String,
    mut cancel: tokio::sync::watch::Receiver<bool>,
    active: Arc<AtomicBool>,
    idle_timeout_sec: f64,
) {
    emit_state(&app, "Connecting to Grok Realtime …");
    if let Err(error) = run_inner(
        &app,
        host,
        oauth,
        model,
        voice,
        &mut cancel,
        idle_timeout_sec,
    )
    .await
    {
        emit_error(&app, &error.to_string());
    }
    active.store(false, Ordering::SeqCst);
    emit_state(&app, "Voice off");
}

async fn run_inner(
    app: &AppHandle,
    host: DesktopHost,
    oauth: Arc<GrokOAuthStore>,
    model: String,
    voice: String,
    cancel: &mut tokio::sync::watch::Receiver<bool>,
    idle_timeout_sec: f64,
) -> Result<(), VoiceError> {
    let bearer = oauth
        .bearer_token()
        .await
        .map_err(|e| VoiceError::Auth(e.to_string()))?;
    let secret = request_client_secret(&bearer).await?;

    let url = format!(
        "{SOCKET_BASE}?model={}",
        url::form_urlencoded::byte_serialize(model.as_bytes()).collect::<String>()
    );
    let mut request = url
        .into_client_request()
        .map_err(|e| VoiceError::Connect(e.to_string()))?;
    request.headers_mut().insert(
        "Authorization",
        format!("Bearer {secret}")
            .parse()
            .map_err(|_| VoiceError::Connect("invalid secret".into()))?,
    );
    let (mut socket, _) =
        tokio::time::timeout(HANDSHAKE_TIMEOUT, tokio_tungstenite::connect_async(request))
            .await
            .map_err(|_| VoiceError::HandshakeTimeout)?
            .map_err(|e| VoiceError::Connect(e.to_string()))?;

    socket
        .send(Message::Text(session_update(&voice).to_string().into()))
        .await
        .map_err(|e| VoiceError::Connect(e.to_string()))?;

    // Audio devices start only after the session is live — a failed socket
    // must never leave the microphone open (Swift `needsAudio` gate).
    let playback = SpeakerPlayback::start().map_err(|e| VoiceError::Audio(e.to_string()))?;
    let queue = playback.queue();
    let device_rate = playback.device_rate();
    let gate = Arc::new(OutputGate::new());
    let (mic_tx, mut mic_rx) = mpsc::channel::<Vec<i16>>(32);
    // The capture must stay bound for the whole select loop — dropping the
    // struct stops the cpal stream immediately.
    let _capture = {
        let gate = gate.clone();
        MicCapture::start(move |chunk| {
            if !gate.blocked.load(Ordering::Relaxed) {
                let _ = mic_tx.try_send(chunk);
            }
        })
        .map_err(|e| VoiceError::Audio(e.to_string()))?
    };

    emit_state(app, "Connected · speak now");
    emit_speaking(app, false);

    let mut batch = ToolBatch::default();
    let mut assistant_transcript = String::new();
    let mut mic_buffer: Vec<i16> = Vec::with_capacity(MIC_CHUNK_SAMPLES * 2);
    let mut session_error: Option<VoiceError> = None;

    // Port of the Swift idle guard: only real speech energy resets it — a
    // silent microphone must not keep a paid Realtime session alive
    // forever. `0` (or non-finite garbage) disables the monitor.
    let idle_timeout = (idle_timeout_sec.is_finite() && idle_timeout_sec > 0.0)
        .then(|| Duration::from_secs_f64(idle_timeout_sec.min(3600.0)));
    let mut last_speech = Instant::now();
    let mut idle_tick = tokio::time::interval(Duration::from_secs(5));
    idle_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    loop {
        tokio::select! {
            biased;
            _ = cancel.changed() => break,
            _ = idle_tick.tick(), if idle_timeout.is_some() => {
                if last_speech.elapsed() >= idle_timeout.unwrap_or_default() {
                    emit_state(app, "Voice ended · inactivity");
                    break;
                }
            }
            mic = mic_rx.recv() => {
                let Some(chunk) = mic else { break };
                mic_buffer.extend_from_slice(&chunk);
                while mic_buffer.len() >= MIC_CHUNK_SAMPLES {
                    let frame: Vec<i16> = mic_buffer.drain(..MIC_CHUNK_SAMPLES).collect();
                    // Gate-blocked frames never reach this loop, so the RMS
                    // check stays inside the same `!inputBlocked` scope as
                    // Swift's capture callback.
                    let energy: f64 = frame
                        .iter()
                        .map(|sample| (*sample as f64 / 32768.0).powi(2))
                        .sum::<f64>()
                        / frame.len() as f64;
                    if energy.sqrt() >= 0.012 {
                        last_speech = Instant::now();
                    }
                    let encoded = base64::engine::general_purpose::STANDARD.encode(
                        frame.iter().flat_map(|s| s.to_le_bytes()).collect::<Vec<u8>>(),
                    );
                    if socket
                        .send(Message::Text(
                            json!({"type": "input_audio_buffer.append", "audio": encoded})
                                .to_string()
                                .into(),
                        ))
                        .await
                        .is_err()
                    {
                        session_error = Some(VoiceError::Closed);
                        break;
                    }
                }
            }
            message = socket.next() => {
                match message {
                    Some(Ok(Message::Text(text))) => {
                        let event: Value = match serde_json::from_str(&text) {
                            Ok(value) => value,
                            Err(_) => continue,
                        };
                        let event_type = event.get("type").and_then(Value::as_str).unwrap_or("");
                        match event_type {
                            "response.output_audio.delta" | "response.audio.delta" => {
                                if let Some(delta) = event.get("delta").and_then(Value::as_str) {
                                    gate.blocked.store(true, Ordering::Relaxed);
                                    emit_speaking(app, true);
                                    if let Ok(pcm) = base64::engine::general_purpose::STANDARD
                                        .decode(delta)
                                    {
                                        let samples: Vec<i16> = pcm
                                            .chunks_exact(2)
                                            .map(|b| i16::from_le_bytes([b[0], b[1]]))
                                            .collect();
                                        queue.push_wire(&samples, device_rate);
                                    }
                                }
                            }
                            "conversation.item.input_audio_transcription.completed" => {
                                if let Some(transcript) =
                                    event.get("transcript").and_then(Value::as_str)
                                {
                                    emit_transcript(app, "user", transcript);
                                    // GrokConfirmationGate parity: a completed
                                    // user utterance may resolve the pending
                                    // shared confirmation — but only the slot
                                    // owner's classifier decides yes/no.
                                    if host.voice_confirmation_pending() {
                                        let _ = host.confirm_answer(transcript);
                                    }
                                }
                            }
                            "conversation.item.input_audio_transcription.updated" => {
                                if let Some(transcript) =
                                    event.get("transcript").and_then(Value::as_str)
                                {
                                    emit_transcript(app, "user", transcript);
                                }
                            }
                            "response.output_audio_transcript.delta"
                            | "response.audio_transcript.delta" => {
                                if let Some(delta) =
                                    event.get("delta").and_then(Value::as_str)
                                {
                                    assistant_transcript.push_str(delta);
                                    emit_transcript(app, "assistant", &assistant_transcript);
                                }
                            }
                            "response.created" => {
                                batch.reset();
                                assistant_transcript.clear();
                            }
                            "response.done" => {
                                emit_speaking(app, false);
                                if batch.mark_response_finished() {
                                    send_response_create_after_playback(
                                        &mut socket,
                                        &queue,
                                        device_rate,
                                    )
                                    .await;
                                }
                            }
                            "response.function_call_arguments.done" => {
                                let name = event.get("name").and_then(Value::as_str);
                                let call_id = event.get("call_id").and_then(Value::as_str);
                                if let (Some(name), Some(call_id)) = (name, call_id) {
                                    batch.register_call(call_id);
                                    let raw_args = event
                                        .get("arguments")
                                        .and_then(Value::as_str)
                                        .unwrap_or("{}");
                                    let args: Value =
                                        serde_json::from_str(raw_args).unwrap_or(json!({}));
                                    emit_state(app, "PaintADE is processing …");
                                    let result =
                                        handle_voice_tool(&host, app, name, &args).await;
                                    let gated = result
                                        .get("confirmationRequired")
                                        .and_then(Value::as_bool)
                                        .unwrap_or(false);
                                    let output = json!({
                                        "type": "conversation.item.create",
                                        "item": {
                                            "type": "function_call_output",
                                            "call_id": call_id,
                                            "output": result.to_string(),
                                        }
                                    });
                                    let _ = socket
                                        .send(Message::Text(output.to_string().into()))
                                        .await;
                                    emit_state(
                                        app,
                                        if gated {
                                            "Waiting for your confirmation …"
                                        } else {
                                            "PaintADE is processing …"
                                        },
                                    );
                                    if batch.finish_call(call_id) == Some(true) {
                                        send_response_create_after_playback(
                                            &mut socket,
                                            &queue,
                                            device_rate,
                                        )
                                        .await;
                                    }
                                }
                            }
                            "input_audio_buffer.speech_started" => {
                                // Barge-in: drop locally queued answer audio
                                // before the next response can talk over the
                                // user (Swift `interruptPlayback`).
                                emit_speaking(app, false);
                                queue.clear();
                            }
                            "response.cancelled" | "response.canceled" => {
                                emit_speaking(app, false);
                                queue.clear();
                            }
                            "error" => {
                                let message = event
                                    .get("error")
                                    .and_then(|e| e.get("message"))
                                    .and_then(Value::as_str)
                                    .unwrap_or("Unknown Realtime error");
                                session_error = Some(VoiceError::Server(message.to_string()));
                                break;
                            }
                            _ => {}
                        }
                    }
                    Some(Ok(Message::Close(_))) | None => break,
                    Some(Ok(_)) => {}
                    Some(Err(_)) => {
                        session_error = Some(VoiceError::Closed);
                        break;
                    }
                }
            }
        }
        if session_error.is_some() {
            break;
        }
    }

    // Release the mic gate and drop any queued speech — same teardown shape
    // as `stopAudioOnAudioQueue`.
    queue.clear();
    gate.blocked.store(false, Ordering::Relaxed);
    match session_error {
        Some(error) => Err(error),
        None => Ok(()),
    }
}

/// `sendResponseCreateAfterPlayback` parity: the continuation waits until
/// most of the locally scheduled speech has played out so the model does
/// not answer over its own still-playing words.
async fn send_response_create_after_playback<S>(
    socket: &mut S,
    queue: &PlaybackQueue,
    device_rate: u32,
) where
    S: SinkExt<Message> + Unpin,
    S::Error: std::fmt::Debug,
{
    while queue.buffered_ms(device_rate) > 250 {
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
    let _ = socket
        .send(Message::Text(
            json!({"type": "response.create"}).to_string().into(),
        ))
        .await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn batch_waits_for_all_calls_before_one_response() {
        let mut batch = ToolBatch::default();
        batch.register_call("a");
        batch.register_call("b");
        // Response finished but call "b" is still pending.
        assert!(!batch.mark_response_finished());
        assert_eq!(batch.finish_call("a"), Some(false));
        assert_eq!(batch.finish_call("b"), Some(true));
        // A duplicate/unknown call must not re-trigger.
        assert_eq!(batch.finish_call("b"), None);
        assert_eq!(batch.finish_call("x"), None);
    }

    #[test]
    fn batch_without_calls_never_requests_response() {
        let mut batch = ToolBatch::default();
        assert!(!batch.mark_response_finished());
    }

    #[test]
    fn session_update_matches_swift_fields() {
        let update = session_update("eve");
        let session = &update["session"];
        assert_eq!(session["voice"], "eve");
        assert_eq!(session["audio"]["input"]["format"]["rate"], 24_000);
        assert_eq!(
            session["audio"]["input"]["transcription"]["model"],
            "grok-transcribe"
        );
        assert_eq!(session["turn_detection"]["type"], "server_vad");
        assert!(session["tools"].as_array().unwrap().len() == 18);
        assert!(session["instructions"]
            .as_str()
            .unwrap()
            .contains("Voice Concierge"));
    }
}
