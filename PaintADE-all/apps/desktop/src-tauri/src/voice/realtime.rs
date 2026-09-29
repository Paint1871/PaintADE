//! Realtime voice transport — port of `GrokRealtimeVoiceController`, with a
//! selectable backend.
//!
//! Grok: OAuth bearer → ephemeral `client_secrets` → `wss://api.x.ai/v1/
//! realtime?model=…`. OpenAI: stored API key → `wss://api.openai.com/v1/
//! realtime?model=…` (GA interface). Both then run the same loop:
//! `session.update` (PCM 24 kHz, server VAD, the `paintade_*` tool set) →
//! mic append / audio-delta playback / batched tool dispatch through the
//! shared host gates — the server event names are shared. Tokens, keys and
//! PCM never reach the webview; it only sees state, transcript and errors.

use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use base64::Engine;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tauri::{AppHandle, Emitter};
use tokio::net::TcpStream;
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream};

use super::audio::{MicCapture, PlaybackQueue, SpeakerPlayback};
use super::oauth::GrokOAuthStore;
use super::tools::{handle_voice_tool, session_instructions, SLEEP_TOOL};
use crate::host::DesktopHost;

const CLIENT_SECRETS_URL: &str = "https://api.x.ai/v1/realtime/client_secrets";
const SOCKET_BASE: &str = "wss://api.x.ai/v1/realtime";
const OPENAI_SOCKET_BASE: &str = "wss://api.openai.com/v1/realtime";
/// Input transcription for OpenAI sessions — it feeds the transcript lines
/// and the spoken yes/no of the shared confirmation gate.
const OPENAI_TRANSCRIBE_MODEL: &str = "gpt-4o-mini-transcribe";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RealtimeProvider {
    Grok,
    OpenAi,
}

impl RealtimeProvider {
    pub fn parse(id: &str) -> Option<Self> {
        match id {
            "grok" => Some(Self::Grok),
            "openai" => Some(Self::OpenAi),
            _ => None,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Grok => "Grok Realtime",
            Self::OpenAi => "OpenAI Realtime",
        }
    }
}

/// Credentials for one session, resolved before the task starts.
pub enum RealtimeAuth {
    Grok(Arc<GrokOAuthStore>),
    OpenAi { key: String },
}

impl RealtimeAuth {
    fn provider(&self) -> RealtimeProvider {
        match self {
            Self::Grok(_) => RealtimeProvider::Grok,
            Self::OpenAi { .. } => RealtimeProvider::OpenAi,
        }
    }
}
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);
/// After "go to sleep" the goodbye gets this long to arrive and play before
/// the session is closed regardless — a model that never answers must not
/// keep the microphone open.
const SLEEP_GRACE: Duration = Duration::from_secs(8);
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

impl VoiceError {
    /// User-facing text naming the backend that failed.
    fn message(&self, label: &str) -> String {
        match self {
            VoiceError::Auth(m) | VoiceError::Audio(m) => m.clone(),
            VoiceError::ClientSecret(m) => format!("{label} session failed: {m}"),
            VoiceError::Connect(m) => format!("{label} could not connect: {m}"),
            VoiceError::HandshakeTimeout => format!("{label} handshake timed out."),
            VoiceError::Server(m) => format!("{label} error: {m}"),
            VoiceError::Closed => format!("{label} connection closed."),
        }
    }
}

/// Spoken "go to sleep" — the deterministic half of the sleep command. The
/// model normally calls `paintade_sleep`, but a transcript match ends the
/// session even when it only answers "good night". Short utterances only,
/// and never one that hands a task to someone else ("sag Piko, er soll
/// schlafen gehen" is a peer task, not a command to the voice layer).
pub(crate) fn is_sleep_request(transcript: &str) -> bool {
    let lower = transcript.to_lowercase();
    let words: Vec<&str> = lower
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();
    if words.is_empty() || words.len() > 8 {
        return false;
    }
    const DELEGATING: &[&str] = &[
        "sag", "sage", "sagt", "schick", "schicke", "tell", "ask", "send", "gib", "give", "soll",
        "should",
    ];
    if words.iter().any(|w| DELEGATING.contains(w)) {
        return false;
    }
    const PHRASES: &[&str] = &[
        "geh schlafen",
        "gehe schlafen",
        "geh jetzt schlafen",
        "schlafen gehen",
        "schlaf jetzt",
        "schlaf gut",
        "leg dich schlafen",
        "gute nacht",
        "hör auf zuzuhören",
        "hör auf zu zuhören",
        "go to sleep",
        "go sleep",
        "sleep now",
        "good night",
        "goodnight",
        "stop listening",
    ];
    let joined = words.join(" ");
    PHRASES.iter().any(|phrase| {
        joined == *phrase
            || joined.starts_with(&format!("{phrase} "))
            || joined.ends_with(&format!(" {phrase}"))
            || joined.contains(&format!(" {phrase} "))
    }) || words == ["schlaf"]
        || words == ["sleep"]
}

/// Port of `GrokToolBatchTracker`: several function calls may belong to one
/// provider response; exactly one `response.create` follows the last output.
/// The epoch mirrors Swift's `toolBatchGeneration`: a `response.created`
/// supersedes still-running tool calls so their outputs are dropped instead
/// of being sent against a dead response.
#[derive(Default)]
struct ToolBatch {
    pending_call_ids: HashSet<String>,
    response_finished: bool,
    response_requested: bool,
    has_calls: bool,
    epoch: u64,
}

impl ToolBatch {
    fn reset(&mut self) {
        self.pending_call_ids.clear();
        self.response_finished = false;
        self.response_requested = false;
        self.has_calls = false;
        self.epoch = self.epoch.wrapping_add(1);
    }

    fn epoch(&self) -> u64 {
        self.epoch
    }

    fn register_call(&mut self, call_id: &str) -> u64 {
        if self.pending_call_ids.insert(call_id.to_string()) {
            self.has_calls = true;
        }
        self.epoch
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
/// upload PaintADE's own answer as a new user turn. The epoch plays the
/// role of Swift's generation guards: a queued release must not re-open the
/// mic after newer output or a barge-in superseded the turn it belonged to.
struct OutputGate {
    blocked: AtomicBool,
    epoch: AtomicU64,
}

impl OutputGate {
    fn new() -> Self {
        Self {
            blocked: AtomicBool::new(false),
            epoch: AtomicU64::new(0),
        }
    }

    /// First scheduled assistant chunk of a turn — mic frames drop from here.
    fn block(&self) {
        self.epoch.fetch_add(1, Ordering::Relaxed);
        self.blocked.store(true, Ordering::Relaxed);
    }

    /// Barge-in or cancelled response: the queued audio is dropped and the
    /// microphone re-opens immediately (Swift `interruptPlayback` →
    /// `assistantOutputFinished`).
    fn interrupt(&self) {
        self.epoch.fetch_add(1, Ordering::Relaxed);
        self.blocked.store(false, Ordering::Relaxed);
    }

    fn epoch(&self) -> u64 {
        self.epoch.load(Ordering::Relaxed)
    }

    /// Re-open the mic only when no newer block/interrupt superseded the
    /// turn this release was scheduled for.
    fn release_if_current(&self, epoch: u64) {
        if self.epoch() == epoch {
            self.blocked.store(false, Ordering::Relaxed);
        }
    }
}

pub(crate) fn emit_state(app: &AppHandle, state: &str) {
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

fn session_update(provider: RealtimeProvider, voice: &str, instructions: &str) -> Value {
    match provider {
        RealtimeProvider::Grok => grok_session_update(voice, instructions),
        RealtimeProvider::OpenAi => openai_session_update(voice, instructions),
    }
}

/// Instructions-only `session.update`: refreshes the live agent roster
/// between turns without touching voice, audio or tools.
fn instructions_update(provider: RealtimeProvider, instructions: &str) -> Value {
    match provider {
        RealtimeProvider::Grok => json!({
            "type": "session.update",
            "session": {"instructions": instructions},
        }),
        RealtimeProvider::OpenAi => json!({
            "type": "session.update",
            "session": {"type": "realtime", "instructions": instructions},
        }),
    }
}

fn open_agents(host: &DesktopHost) -> Vec<(String, String)> {
    host.snapshot()
        .agents
        .iter()
        .map(|card| (card.name.clone(), card.provider.clone()))
        .collect()
}

/// OpenAI GA `session.update`: `type: "realtime"` is required, and voice
/// and turn detection live under `audio.output` / `audio.input` instead of
/// the session root. Same PCM format, VAD tuning, instructions and tools
/// as the Grok session so both backends behave alike.
fn openai_session_update(voice: &str, instructions: &str) -> Value {
    json!({
        "type": "session.update",
        "session": {
            "type": "realtime",
            "instructions": instructions,
            "output_modalities": ["audio"],
            "audio": {
                "input": {
                    "format": {"type": "audio/pcm", "rate": 24_000},
                    "transcription": {"model": OPENAI_TRANSCRIBE_MODEL},
                    "turn_detection": {
                        "type": "server_vad",
                        "threshold": 0.5,
                        "prefix_padding_ms": 300,
                        "silence_duration_ms": 600,
                    },
                },
                "output": {
                    "format": {"type": "audio/pcm", "rate": 24_000},
                    "voice": voice,
                },
            },
            "tools": super::tools::tool_schemas(),
            "tool_choice": "auto",
        }
    })
}

/// `session.update` payload — field-for-field port of the Swift session dict.
fn grok_session_update(voice: &str, instructions: &str) -> Value {
    json!({
        "type": "session.update",
        "session": {
            "voice": voice,
            "instructions": instructions,
            "reasoning": {"effort": "none"},
            "audio": {
                "input": {
                    "format": {"type": "audio/pcm", "rate": 24_000},
                    "transcription": {
                        "model": "grok-transcribe",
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

/// `session.updated` gate before any audio device opens — Swift's
/// `needsAudio` parity. A rejected `session.update` must never leave the
/// microphone running, so `session.created` alone is not enough: it only
/// proves a session exists, not that our configuration was accepted. The
/// wait shares the socket connect's deadline (one handshake budget, not a
/// second window). Events of other types cannot exist meaningfully before
/// the session is configured, so they are skipped.
async fn wait_for_session(
    socket: &mut WebSocketStream<MaybeTlsStream<TcpStream>>,
    deadline: tokio::time::Instant,
) -> Result<(), VoiceError> {
    let wait = async {
        loop {
            match socket.next().await {
                Some(Ok(Message::Text(text))) => {
                    let event: Value = match serde_json::from_str(&text) {
                        Ok(value) => value,
                        Err(_) => continue,
                    };
                    match event.get("type").and_then(Value::as_str).unwrap_or("") {
                        "session.updated" => return Ok(()),
                        "error" => {
                            let message = event
                                .get("error")
                                .and_then(|e| e.get("message"))
                                .and_then(Value::as_str)
                                .unwrap_or("Unknown Realtime error");
                            return Err(VoiceError::Server(message.to_string()));
                        }
                        _ => {}
                    }
                }
                Some(Ok(Message::Close(_))) | None => return Err(VoiceError::Closed),
                Some(Ok(_)) => {}
                Some(Err(_)) => return Err(VoiceError::Closed),
            }
        }
    };
    tokio::time::timeout_at(deadline, wait)
        .await
        .map_err(|_| VoiceError::HandshakeTimeout)?
}

/// Bounded playback-drain wait: returns once the queue holds ≤250 ms, the
/// session ended, or ~60 s passed — a dead output path must not pin the
/// task forever.
async fn wait_for_playback(queue: &PlaybackQueue, device_rate: u32, active: &AtomicBool) {
    for _ in 0..500 {
        if !active.load(Ordering::Relaxed) || queue.buffered_ms(device_rate) <= 250 {
            return;
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
}

/// `releaseAssistantOutputAfterPlayback` parity: re-open the mic gate once
/// locally queued speech has mostly played out. Runs as a task so the
/// receive loop keeps handling barge-in and server events meanwhile.
fn spawn_gate_release(
    gate: Arc<OutputGate>,
    queue: PlaybackQueue,
    device_rate: u32,
    active: Arc<AtomicBool>,
) {
    let epoch = gate.epoch();
    tokio::spawn(async move {
        wait_for_playback(&queue, device_rate, &active).await;
        if active.load(Ordering::Relaxed) {
            gate.release_if_current(epoch);
        }
    });
}

/// One outbound websocket message tagged with the `ToolBatch` epoch it
/// belongs to. The receive loop drops a message whose epoch a newer
/// `response.created` superseded before the socket send — the worker-side
/// check alone leaves a window between its lock release and the channel
/// landing.
struct OutboundMessage {
    text: String,
    epoch: u64,
}

/// `sendResponseCreateAfterPlayback` parity: the continuation waits until
/// most of the locally scheduled speech has played out so the model does
/// not answer over its own still-playing words. Runs as a task so the
/// receive loop keeps handling barge-in and server events meanwhile.
fn spawn_response_create(
    outbound: mpsc::Sender<OutboundMessage>,
    queue: PlaybackQueue,
    device_rate: u32,
    active: Arc<AtomicBool>,
    epoch: u64,
) {
    tokio::spawn(async move {
        wait_for_playback(&queue, device_rate, &active).await;
        if active.load(Ordering::Relaxed) {
            let _ = outbound
                .send(OutboundMessage {
                    text: json!({"type": "response.create"}).to_string(),
                    epoch,
                })
                .await;
        }
    });
}

/// One `response.function_call_arguments.done` handed to the serial tool
/// worker. The epoch mirrors the batch's response generation so a queued
/// job can be dropped after a newer `response.created` superseded it.
struct ToolJob {
    name: String,
    call_id: String,
    args: Value,
    epoch: u64,
}

/// Serial tool-dispatch worker — parity with Swift's `toolQueue`, which is
/// a serial `DispatchQueue`: calls in one batch run in order instead of
/// racing each other's side effects and outputs. The receive loop only
/// enqueues, so a multi-second `handle_voice_tool` (e.g. an agent spawn)
/// can never freeze barge-in or server-event handling.
#[allow(clippy::too_many_arguments)]
fn spawn_tool_worker(
    mut jobs: mpsc::Receiver<ToolJob>,
    host: DesktopHost,
    app: AppHandle,
    outbound: mpsc::Sender<OutboundMessage>,
    batch: Arc<Mutex<ToolBatch>>,
    queue: PlaybackQueue,
    device_rate: u32,
    active: Arc<AtomicBool>,
) {
    tokio::spawn(async move {
        while let Some(job) = jobs.recv().await {
            let result = handle_voice_tool(&host, &app, &job.name, &job.args).await;
            // A newer `response.created` superseded this batch — drop the
            // output entirely (Swift `isCurrent`). The epoch check is
            // repeated at the socket send so a reset racing the channel
            // landing cannot slip a stale output through.
            let current = batch.lock().unwrap_or_else(|e| e.into_inner()).epoch();
            if current != job.epoch {
                continue;
            }
            let gated = result
                .get("confirmationRequired")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let output = json!({
                "type": "conversation.item.create",
                "item": {
                    "type": "function_call_output",
                    "call_id": job.call_id,
                    "output": result.to_string(),
                }
            });
            let _ = outbound
                .send(OutboundMessage {
                    text: output.to_string(),
                    epoch: job.epoch,
                })
                .await;
            emit_state(
                &app,
                if gated {
                    "Waiting for your confirmation …"
                } else {
                    "PaintADE is processing …"
                },
            );
            let (request, epoch) = {
                let mut batch = batch.lock().unwrap_or_else(|e| e.into_inner());
                (
                    batch.finish_call(&job.call_id).unwrap_or(false),
                    batch.epoch(),
                )
            };
            if request {
                spawn_response_create(
                    outbound.clone(),
                    queue.clone(),
                    device_rate,
                    Arc::clone(&active),
                    epoch,
                );
            }
        }
    });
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
    runtime: &tokio::runtime::Handle,
    app: AppHandle,
    host: DesktopHost,
    auth: RealtimeAuth,
    model: String,
    voice: String,
    active: Arc<AtomicBool>,
    idle_timeout_sec: f64,
) -> RealtimeSession {
    let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
    // Spawn on the host runtime, not the ambient one: callers are not
    // guaranteed to run inside a driving Tokio context (bridge dispatch
    // runs on a current-thread `block_on`), and `tokio::spawn` would panic
    // or freeze there.
    let task = runtime.spawn(run(
        app,
        host,
        auth,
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
    auth: RealtimeAuth,
    model: String,
    voice: String,
    mut cancel: tokio::sync::watch::Receiver<bool>,
    active: Arc<AtomicBool>,
    idle_timeout_sec: f64,
) {
    let label = auth.provider().label();
    emit_state(&app, &format!("Connecting to {label} …"));
    if let Err(error) = run_inner(
        &app,
        host,
        auth,
        model,
        voice,
        &mut cancel,
        &active,
        idle_timeout_sec,
    )
    .await
    {
        emit_error(&app, &error.message(label));
    }
    active.store(false, Ordering::SeqCst);
    emit_state(&app, "Voice off");
}

#[allow(clippy::too_many_arguments)]
async fn run_inner(
    app: &AppHandle,
    host: DesktopHost,
    auth: RealtimeAuth,
    model: String,
    voice: String,
    cancel: &mut tokio::sync::watch::Receiver<bool>,
    active: &Arc<AtomicBool>,
    idle_timeout_sec: f64,
) -> Result<(), VoiceError> {
    let provider = auth.provider();
    // Grok mints an ephemeral client secret from the OAuth bearer; OpenAI
    // accepts the API key directly — this is the host process, not a
    // browser, so there is no client to hide the key from.
    let (socket_base, secret) = match auth {
        RealtimeAuth::Grok(oauth) => {
            let bearer = oauth
                .bearer_token()
                .await
                .map_err(|e| VoiceError::Auth(e.to_string()))?;
            (SOCKET_BASE, request_client_secret(&bearer).await?)
        }
        RealtimeAuth::OpenAi { key } => (OPENAI_SOCKET_BASE, key),
    };

    let url = format!(
        "{socket_base}?model={}",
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
    // One deadline covers socket connect and session setup alike — Swift's
    // single `handshakeTimeoutWork` budget, so a slow connect cannot grant
    // the session wait a second full timeout window.
    let handshake_deadline = tokio::time::Instant::now() + HANDSHAKE_TIMEOUT;
    let (mut socket, _) = tokio::time::timeout_at(
        handshake_deadline,
        tokio_tungstenite::connect_async(request),
    )
    .await
    .map_err(|_| VoiceError::HandshakeTimeout)?
    .map_err(|e| VoiceError::Connect(e.to_string()))?;

    let mut roster = open_agents(&host);
    socket
        .send(Message::Text(
            session_update(provider, &voice, &session_instructions(&roster))
                .to_string()
                .into(),
        ))
        .await
        .map_err(|e| VoiceError::Connect(e.to_string()))?;

    // Audio devices start only after the session is confirmed live — a
    // rejected session.update must never leave the microphone open
    // (Swift `needsAudio` gate on session.updated).
    wait_for_session(&mut socket, handshake_deadline).await?;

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

    // Outbound channel: tool outputs and delayed `response.create` sends are
    // produced by spawned tasks (Swift's `toolHandler` completion /
    // `audioQueue.async` parity) so a multi-second tool dispatch or playback
    // drain can never freeze the receive loop.
    let (outbound_tx, mut outbound_rx) = mpsc::channel::<OutboundMessage>(32);
    let batch = Arc::new(Mutex::new(ToolBatch::default()));
    let (tool_tx, tool_rx) = mpsc::channel::<ToolJob>(32);
    spawn_tool_worker(
        tool_rx,
        host.clone(),
        app.clone(),
        outbound_tx.clone(),
        Arc::clone(&batch),
        queue.clone(),
        device_rate,
        Arc::clone(active),
    );
    let mut assistant_transcript = String::new();
    let mut mic_buffer: Vec<i16> = Vec::with_capacity(MIC_CHUNK_SAMPLES * 2);
    let mut session_error: Option<VoiceError> = None;

    // Port of the Swift idle guard: only real speech energy resets it — a
    // silent microphone must not keep a paid Realtime session alive
    // forever. `0` (or non-finite garbage) disables the monitor.
    let idle_timeout = (idle_timeout_sec.is_finite() && idle_timeout_sec > 0.0)
        .then(|| Duration::from_secs_f64(idle_timeout_sec.min(3600.0)));
    let mut last_speech = Instant::now();
    // Set once the user asked the voice layer to sleep: the session closes
    // after the next spoken answer has played, or at the deadline.
    let mut sleep_deadline: Option<Instant> = None;
    let mut turn_had_audio = false;
    let mut idle_tick = tokio::time::interval(Duration::from_secs(1));
    idle_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    loop {
        tokio::select! {
            biased;
            _ = cancel.changed() => break,
            _ = idle_tick.tick(), if idle_timeout.is_some() || sleep_deadline.is_some() => {
                if sleep_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
                    emit_state(app, "Voice asleep");
                    break;
                }
                if idle_timeout.is_some_and(|timeout| last_speech.elapsed() >= timeout) {
                    emit_state(app, "Voice ended · inactivity");
                    break;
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
                                    turn_had_audio = true;
                                    gate.block();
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
                                    if !host.voice_confirmation_pending()
                                        && is_sleep_request(transcript)
                                    {
                                        sleep_deadline.get_or_insert(Instant::now() + SLEEP_GRACE);
                                    }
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
                                batch.lock().unwrap_or_else(|e| e.into_inner()).reset();
                                assistant_transcript.clear();
                                turn_had_audio = false;
                            }
                            "response.done" => {
                                emit_speaking(app, false);
                                // `releaseAssistantOutputAfterPlayback`:
                                // re-open the mic gate once the queued
                                // answer has mostly played out.
                                spawn_gate_release(
                                    Arc::clone(&gate),
                                    queue.clone(),
                                    device_rate,
                                    Arc::clone(active),
                                );
                                let (finished, epoch) = {
                                    let mut batch =
                                        batch.lock().unwrap_or_else(|e| e.into_inner());
                                    (batch.mark_response_finished(), batch.epoch())
                                };
                                if finished {
                                    spawn_response_create(
                                        outbound_tx.clone(),
                                        queue.clone(),
                                        device_rate,
                                        Arc::clone(active),
                                        epoch,
                                    );
                                }
                                // Asleep once the goodbye has been spoken: a
                                // response that only carried the sleep tool
                                // call has no audio, so its continuation is
                                // the one that closes the session.
                                if sleep_deadline.is_some() && turn_had_audio {
                                    wait_for_playback(&queue, device_rate, active).await;
                                    emit_state(app, "Voice asleep");
                                    break;
                                }
                            }
                            "response.function_call_arguments.done" => {
                                let name = event.get("name").and_then(Value::as_str);
                                let call_id = event.get("call_id").and_then(Value::as_str);
                                if let (Some(name), Some(call_id)) = (name, call_id) {
                                    if name == SLEEP_TOOL {
                                        sleep_deadline.get_or_insert(Instant::now() + SLEEP_GRACE);
                                    }
                                    let epoch = batch
                                        .lock()
                                        .unwrap_or_else(|e| e.into_inner())
                                        .register_call(call_id);
                                    let raw_args = event
                                        .get("arguments")
                                        .and_then(Value::as_str)
                                        .unwrap_or("{}");
                                    let args: Value =
                                        serde_json::from_str(raw_args).unwrap_or(json!({}));
                                    emit_state(app, "PaintADE is processing …");
                                    // Tool dispatch runs on the serial worker
                                    // (Swift `toolQueue` parity): a multi-second
                                    // spawn must not freeze the receive loop,
                                    // and batched calls must not reorder.
                                    let job = ToolJob {
                                        name: name.to_string(),
                                        call_id: call_id.to_string(),
                                        args,
                                        epoch,
                                    };
                                    if let Err(mpsc::error::SendError(job)) = tool_tx.send(job).await
                                    {
                                        // Worker gone (session teardown):
                                        // release the pending slot so the
                                        // batch can still close instead of
                                        // hanging on a call that never runs.
                                        let (request, epoch) = {
                                            let mut batch = batch
                                                .lock()
                                                .unwrap_or_else(|e| e.into_inner());
                                            (
                                                batch.finish_call(&job.call_id).unwrap_or(false),
                                                batch.epoch(),
                                            )
                                        };
                                        if request {
                                            spawn_response_create(
                                                outbound_tx.clone(),
                                                queue.clone(),
                                                device_rate,
                                                Arc::clone(active),
                                                epoch,
                                            );
                                        }
                                    }
                                }
                            }
                            "input_audio_buffer.speech_started" => {
                                // Barge-in: drop locally queued answer audio
                                // and re-open the mic immediately so the next
                                // response cannot talk over the user (Swift
                                // `interruptPlayback`).
                                emit_speaking(app, false);
                                queue.clear();
                                gate.interrupt();
                                // Refresh the roster before the model plans
                                // this turn, so it knows who is open now.
                                let current = open_agents(&host);
                                if current != roster {
                                    roster = current;
                                    let _ = socket
                                        .send(Message::Text(
                                            instructions_update(
                                                provider,
                                                &session_instructions(&roster),
                                            )
                                            .to_string()
                                            .into(),
                                        ))
                                        .await;
                                }
                            }
                            "response.cancelled" | "response.canceled" => {
                                emit_speaking(app, false);
                                queue.clear();
                                gate.interrupt();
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
            outbound = outbound_rx.recv() => {
                let Some(message) = outbound else { break };
                // A newer `response.created` already superseded the batch
                // this output/continuation belongs to — drop it here at the
                // send point so no stale wire message escapes.
                let current = batch.lock().unwrap_or_else(|e| e.into_inner()).epoch();
                if current != message.epoch {
                    continue;
                }
                if socket
                    .send(Message::Text(message.text.into()))
                    .await
                    .is_err()
                {
                    session_error = Some(VoiceError::Closed);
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
        }
        if session_error.is_some() {
            break;
        }
    }

    // Release the mic gate and drop any queued speech — same teardown shape
    // as `stopAudioOnAudioQueue`.
    queue.clear();
    gate.interrupt();
    match session_error {
        Some(error) => Err(error),
        None => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sleep_phrases_end_the_session_but_delegations_do_not() {
        for phrase in [
            "Geh schlafen.",
            "Okay, geh jetzt schlafen",
            "Du kannst schlafen gehen",
            "Gute Nacht!",
            "Schlaf.",
            "Go to sleep",
            "Thanks, good night",
            "Stop listening.",
            "Hör auf zuzuhören",
        ] {
            assert!(is_sleep_request(phrase), "{phrase}");
        }
        for phrase in [
            "Sag Piko, er soll schlafen gehen",
            "Tell Keno to go to sleep",
            "Piko soll schlafen gehen",
            "Mach eine Pause und schlaf dann bitte nicht ein, sondern prüfe noch den Build",
            "Wie hast du geschlafen?",
            "Schlafzimmer aufräumen",
            "",
        ] {
            assert!(!is_sleep_request(phrase), "{phrase}");
        }
    }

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
    fn batch_epoch_supersedes_stale_calls() {
        let mut batch = ToolBatch::default();
        let stale_epoch = batch.register_call("a");
        // A new response resets the tracker — the captured epoch must now
        // read as stale so the late tool output is dropped.
        batch.reset();
        assert_ne!(batch.epoch(), stale_epoch);
        assert_eq!(batch.finish_call("a"), None);
    }

    #[test]
    fn gate_reopens_only_for_current_epoch() {
        let gate = OutputGate::new();
        gate.block();
        let epoch = gate.epoch();
        // A newer block (next assistant turn) supersedes the queued release.
        gate.block();
        gate.release_if_current(epoch);
        assert!(gate.blocked.load(Ordering::Relaxed));
        // The current epoch's release still re-opens the mic.
        gate.release_if_current(gate.epoch());
        assert!(!gate.blocked.load(Ordering::Relaxed));
    }

    #[test]
    fn gate_interrupt_reopens_and_invalidates_releases() {
        let gate = OutputGate::new();
        gate.block();
        let epoch = gate.epoch();
        gate.interrupt();
        assert!(!gate.blocked.load(Ordering::Relaxed));
        gate.release_if_current(epoch);
        assert!(!gate.blocked.load(Ordering::Relaxed));
    }

    #[test]
    fn openai_session_update_uses_ga_shape() {
        let update = session_update(RealtimeProvider::OpenAi, "marin", "test instructions");
        assert_eq!(update["type"], "session.update");
        let session = &update["session"];
        assert_eq!(session["type"], "realtime");
        assert_eq!(session["audio"]["output"]["voice"], "marin");
        assert_eq!(session["audio"]["input"]["format"]["rate"], 24_000);
        assert_eq!(session["audio"]["output"]["format"]["type"], "audio/pcm");
        assert_eq!(
            session["audio"]["input"]["turn_detection"]["type"],
            "server_vad"
        );
        assert_eq!(
            session["audio"]["input"]["transcription"]["model"],
            OPENAI_TRANSCRIBE_MODEL
        );
        // GA rejects the beta/xAI root-level fields.
        assert!(session.get("voice").is_none());
        assert!(session.get("turn_detection").is_none());
        assert!(session.get("reasoning").is_none());
        assert_eq!(session["tools"], super::super::tools::tool_schemas());
    }

    #[test]
    fn providers_parse_and_label_errors() {
        assert_eq!(
            RealtimeProvider::parse("openai"),
            Some(RealtimeProvider::OpenAi)
        );
        assert_eq!(RealtimeProvider::parse("groq"), None);
        let label = RealtimeProvider::OpenAi.label();
        assert_eq!(
            VoiceError::Closed.message(label),
            "OpenAI Realtime connection closed."
        );
        assert_eq!(
            VoiceError::Auth("key missing".into()).message(label),
            "key missing"
        );
    }

    #[test]
    fn session_update_matches_swift_fields() {
        let update = session_update(
            RealtimeProvider::Grok,
            "eve",
            &super::super::tools::session_instructions(&[("Piko".into(), "codex".into())]),
        );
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
        assert!(session["instructions"]
            .as_str()
            .unwrap()
            .ends_with("Open agents: Piko (codex)."));
        assert!(session["audio"]["input"]["transcription"]
            .get("language_hint")
            .is_none());
    }
}
