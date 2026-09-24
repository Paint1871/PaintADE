//! Owns the voice runtime for the host: one shared OAuth store, at most one
//! Realtime session, and standalone TTS as the non-realtime speech path.
//!
//! Gate rule ported from `SpeechFeedback`: standalone TTS never speaks while
//! a Realtime session owns the conversation, and starting Realtime cancels
//! any in-flight utterance first.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use tauri::AppHandle;
use tokio::runtime::Handle;

use super::audio::MicCapture;
use super::oauth::{ConnectionState, GrokOAuthStore};
use super::realtime::{self, RealtimeSession};
use super::stt::{GrokStt, MAX_DICTATION_SAMPLES};
use super::tts::GrokTts;
use crate::host::DesktopHost;

/// One session generation. The `active` flag is per-session on purpose: a
/// dying task's epilogue can only ever clear its own flag, so a
/// stop-and-restart can never leave a live mic session reading as "off" —
/// invisible to `voice_status` and the TTS gate — or have its handle
/// dropped while the task still runs.
struct RealtimeSlot {
    active: Arc<AtomicBool>,
    session: RealtimeSession,
}

/// A live dictation hold: the capture stream plus the shared sample buffer
/// it fills. Dropping the slot stops the microphone immediately.
struct DictationSlot {
    _capture: MicCapture,
    pcm: Arc<Mutex<Vec<i16>>>,
}

pub struct VoiceManager {
    pub oauth: Arc<GrokOAuthStore>,
    /// Host runtime for voice tasks. Spawning here instead of through
    /// `tokio::spawn` works from any calling thread: `speak` is reached by
    /// bridge dispatch, which runs inside a `block_on` on a current-thread
    /// runtime — an ambient `tokio::spawn` would bind there and freeze the
    /// moment dispatch returns, silently dropping the utterance.
    runtime: Handle,
    realtime: Mutex<Option<RealtimeSlot>>,
    tts: Mutex<Option<Arc<GrokTts>>>,
    dictation: Mutex<Option<DictationSlot>>,
    stt: GrokStt,
}

impl VoiceManager {
    pub fn new(runtime: Handle) -> Self {
        let oauth = Arc::new(GrokOAuthStore::new());
        Self {
            stt: GrokStt::new(Arc::clone(&oauth)),
            oauth,
            runtime,
            realtime: Mutex::new(None),
            tts: Mutex::new(None),
            dictation: Mutex::new(None),
        }
    }

    pub fn oauth_state(&self) -> ConnectionState {
        self.oauth.state()
    }

    pub fn realtime_running(&self) -> bool {
        self.realtime
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(|slot| slot.active.load(Ordering::SeqCst))
    }

    /// Standalone status speech — no-op while Realtime is active, matching
    /// the non-overlapping speech contract.
    pub fn speak(&self, app: &AppHandle, text: String, voice: String) {
        if text.trim().is_empty() {
            return;
        }
        // The realtime lock covers the liveness check AND the generation
        // reservation: `start_realtime` installs its session and bumps the
        // generation while holding this lock, so a session start can never
        // slip between check and reservation — standalone speech can never
        // talk over a live session.
        let realtime = self.realtime.lock().unwrap_or_else(|e| e.into_inner());
        if realtime
            .as_ref()
            .is_some_and(|slot| slot.active.load(Ordering::SeqCst))
        {
            return;
        }
        let tts = {
            let mut slot = self.tts.lock().unwrap_or_else(|e| e.into_inner());
            match slot.as_ref() {
                Some(existing) if existing.voice() == voice => existing.clone(),
                _ => {
                    let built = Arc::new(GrokTts::new(Arc::clone(&self.oauth), voice));
                    *slot = Some(built.clone());
                    built
                }
            }
        };
        // Reserved before the task exists: a `stop` landing between this
        // enqueue and the task's first poll still invalidates the utterance.
        let generation = tts.next_generation();
        drop(realtime);
        let app = app.clone();
        drop(self.runtime.spawn(async move {
            let _ = tts.speak(&app, &text, generation).await;
        }));
    }

    /// Cancel an in-flight utterance — called when Realtime starts so a late
    /// TTS response cannot talk over the live session.
    pub fn stop_speaking(&self, app: &AppHandle) {
        if let Some(tts) = self.tts.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
            tts.stop(app);
        }
    }

    /// Start a Realtime session. OAuth must be usable first — the Swift
    /// gate refuses to open the socket without a session to refresh.
    pub fn start_realtime(
        &self,
        app: AppHandle,
        host: DesktopHost,
        model: String,
        voice: String,
        idle_timeout_sec: f64,
    ) -> Result<(), String> {
        if self.realtime_running() {
            return Ok(());
        }
        match self.oauth_state() {
            ConnectionState::Missing => {
                return Err("Grok OAuth is missing — connect the Grok CLI session first.".into())
            }
            ConnectionState::Invalid => return Err("The Grok OAuth file could not be read.".into()),
            // An expired access token can still be refreshed via refresh_token.
            ConnectionState::Expired | ConnectionState::Connected { .. } => {}
        }
        // The slot lock covers liveness check and session install together:
        // a `stop_realtime` sneaking between them would take a handle the
        // new start then overwrites, and the dying session's epilogue can
        // only touch its own flag — never the fresh one installed below.
        let mut slot = self.realtime.lock().unwrap_or_else(|e| e.into_inner());
        if slot
            .as_ref()
            .is_some_and(|entry| entry.active.load(Ordering::SeqCst))
        {
            return Ok(());
        }
        // A stale entry's flag only reads false after its task finished or
        // was stopped; abort the handle anyway so no detached mic stream
        // can linger past this replacement.
        if let Some(stale) = slot.take() {
            stale.session.stop();
        }
        // Realtime owns the microphone — a dictation hold in progress is
        // cancelled outright, same gate as standalone TTS.
        self.cancel_dictation();
        self.stop_speaking(&app);
        let active = Arc::new(AtomicBool::new(true));
        let session = realtime::start(
            &self.runtime,
            app,
            host,
            Arc::clone(&self.oauth),
            model,
            voice,
            Arc::clone(&active),
            idle_timeout_sec,
        );
        *slot = Some(RealtimeSlot { active, session });
        Ok(())
    }

    pub fn stop_realtime(&self, app: &AppHandle) {
        // Take under the lock so a `start_realtime` either sees the old
        // session still installed (and leaves it for this stop) or finds an
        // empty slot (and installs cleanly). Flag and task belong to the
        // taken generation — a newer session is unreachable here.
        let stale = self
            .realtime
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take();
        if let Some(slot) = stale {
            slot.active.store(false, Ordering::SeqCst);
            slot.session.stop();
            // `task.abort()` can kill `run` before its epilogue emits, so
            // the off-state event is guaranteed here — the UI must never
            // keep showing a stopped session as live.
            realtime::emit_state(app, "Voice off");
        }
        self.stop_speaking(app);
    }

    /// Begin recording for the dictate path. Refuses while Realtime owns the
    /// microphone — the two voice surfaces never share the input device.
    pub fn start_dictation(&self) -> Result<(), String> {
        if self.realtime_running() {
            return Err("Realtime session is active — stop it before dictating.".into());
        }
        let mut slot = self.dictation.lock().unwrap_or_else(|e| e.into_inner());
        if slot.is_some() {
            return Ok(());
        }
        let pcm = Arc::new(Mutex::new(Vec::new()));
        let buffer = Arc::clone(&pcm);
        let capture = MicCapture::start(move |chunk| {
            if let Ok(mut pcm) = buffer.lock() {
                let room = MAX_DICTATION_SAMPLES.saturating_sub(pcm.len());
                pcm.extend_from_slice(&chunk[..chunk.len().min(room)]);
            }
        })
        .map_err(|error| format!("Microphone unavailable: {error}"))?;
        *slot = Some(DictationSlot {
            _capture: capture,
            pcm,
        });
        Ok(())
    }

    /// End a dictation hold and hand back the recorded samples. `None` means
    /// nothing was recording — a release with no matching press is a no-op.
    pub fn take_dictation(&self) -> Option<Vec<i16>> {
        let slot = self
            .dictation
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()?;
        let pcm = slot.pcm.lock().unwrap_or_else(|e| e.into_inner()).clone();
        Some(pcm)
    }

    /// Drop an in-progress dictation without transcribing — used when a
    /// Realtime session takes over the microphone.
    pub fn cancel_dictation(&self) {
        let _ = self
            .dictation
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take();
    }

    /// Transcribe a finished clip through xAI STT.
    pub async fn transcribe_dictation(
        &self,
        pcm: &[i16],
        key_terms: &[String],
    ) -> Result<String, super::stt::SttError> {
        self.stt.transcribe(pcm, key_terms).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_slot_reports_no_running_session() {
        // Construction takes the host runtime handle — speech tasks never
        // rely on an ambient Tokio context (bridge `block_on` callers).
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .unwrap();
        let manager = VoiceManager::new(runtime.handle().clone());
        assert!(!manager.realtime_running());
    }
}
