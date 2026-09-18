//! Owns the voice runtime for the host: one shared OAuth store, at most one
//! Realtime session, and standalone TTS as the non-realtime speech path.
//!
//! Gate rule ported from `SpeechFeedback`: standalone TTS never speaks while
//! a Realtime session owns the conversation, and starting Realtime cancels
//! any in-flight utterance first.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use tauri::AppHandle;

use super::oauth::{ConnectionState, GrokOAuthStore};
use super::realtime::{self, RealtimeSession};
use super::tts::GrokTts;
use crate::host::DesktopHost;

pub struct VoiceManager {
    pub oauth: Arc<GrokOAuthStore>,
    realtime: Mutex<Option<RealtimeSession>>,
    realtime_active: Arc<AtomicBool>,
    tts: Mutex<Option<Arc<GrokTts>>>,
}

impl VoiceManager {
    pub fn new() -> Self {
        Self {
            oauth: Arc::new(GrokOAuthStore::new()),
            realtime: Mutex::new(None),
            realtime_active: Arc::new(AtomicBool::new(false)),
            tts: Mutex::new(None),
        }
    }

    pub fn oauth_state(&self) -> ConnectionState {
        self.oauth.state()
    }

    pub fn realtime_running(&self) -> bool {
        self.realtime_active.load(Ordering::SeqCst)
    }

    /// Standalone status speech — no-op while Realtime is active, matching
    /// the non-overlapping speech contract.
    pub fn speak(&self, app: &AppHandle, text: String, voice: String) {
        if self.realtime_active.load(Ordering::SeqCst) {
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
        let app = app.clone();
        tokio::spawn(async move {
            let _ = tts.speak(&app, &text).await;
        });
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
        if self.realtime_active.load(Ordering::SeqCst) {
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
        self.stop_speaking(&app);
        self.realtime_active.store(true, Ordering::SeqCst);
        let session = realtime::start(
            app,
            host,
            Arc::clone(&self.oauth),
            model,
            voice,
            Arc::clone(&self.realtime_active),
            idle_timeout_sec,
        );
        *self.realtime.lock().unwrap_or_else(|e| e.into_inner()) = Some(session);
        Ok(())
    }

    pub fn stop_realtime(&self, app: &AppHandle) {
        if let Some(session) = self
            .realtime
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            session.stop();
        }
        self.realtime_active.store(false, Ordering::SeqCst);
        self.stop_speaking(app);
    }
}

impl Default for VoiceManager {
    fn default() -> Self {
        Self::new()
    }
}
