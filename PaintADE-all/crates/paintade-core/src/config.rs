use serde::{Deserialize, Serialize};

/// xAI voice ids accepted for Realtime Voice and standalone Grok TTS
/// (Swift `AppConfig.grokRealtimeVoices` parity).
pub const GROK_REALTIME_VOICES: &[&str] = &["ara", "eve", "leo", "rex", "sal"];

/// OpenAI voices valid for BOTH Realtime and `/audio/speech`, so one shared
/// `openaiVoice` works for every OpenAI voice surface (the TTS-only voices
/// `fable`/`onyx`/`nova` would be rejected by a Realtime session).
pub const OPENAI_VOICES: &[&str] = &[
    "marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse",
];

/// Voice backends per capability. Grok runs over the Grok CLI OAuth
/// session; OpenAI and Groq use API keys stored host-side (never in config).
pub const REALTIME_PROVIDERS: &[&str] = &["grok", "openai"];
pub const STT_PROVIDERS: &[&str] = &["grok", "openai", "groq"];
pub const TTS_ENGINES: &[&str] = &["off", "grok", "openai"];

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct AppConfig {
    pub confirm_mode: String,
    pub agent_permission_mode: String,
    pub voice_interface_enabled: bool,
    pub acp_enabled: bool,
    pub editor_cards_enabled: bool,
    pub canvas_navigation_enabled: bool,
    /// The command-feedback strip above the dock can be hidden per workspace
    /// preference; command submission and the suggestions surface keep
    /// working while it is off.
    pub feedback_strip_enabled: bool,
    /// Ambient "now playing" chip in the corner of the canvas — a read-only
    /// local media probe (Spotify/Music via AppleScript, MPRIS via
    /// playerctl). No credentials or network access are involved.
    pub now_playing_enabled: bool,
    /// Global hold-to-talk: while the accelerator is held the webview starts
    /// a Realtime session and stops it on release. The accelerator string
    /// ("F6", "CommandOrControl+Alt+V") is parsed host-side by the
    /// global-shortcut plugin.
    pub voice_ptt_enabled: bool,
    pub voice_ptt_key: String,
    /// Global dictate key: while held the host records the microphone, and on
    /// release the clip is transcribed through the xAI STT endpoint and the
    /// text runs through the same dock intent path as typed input — a second
    /// key alongside push-to-talk, not a replacement for Realtime.
    pub voice_dictate_enabled: bool,
    pub voice_dictate_key: String,
    /// xterm `screenReaderMode` — exposes terminal content to assistive
    /// tech. Off by default since it adds a live-region mirror per card.
    pub screen_reader_enabled: bool,
    /// A short chime when a task reaches a terminal state while the window
    /// is unfocused — the audible half of the attention notification.
    pub completion_sound_enabled: bool,
    /// Ambient "next event" chip — reads the local calendar (EventKit on
    /// macOS, `khal` on Linux). Off by default: enabling it asks macOS for
    /// Calendar access, which should only happen on explicit opt-in.
    pub agenda_enabled: bool,
    /// Standalone speech output: `off`, `grok` or `openai`.
    pub tts_engine: String,
    /// Backend for the conversational Realtime session: `grok` or `openai`.
    pub realtime_provider: String,
    /// Backend for hold-to-dictate transcription: `grok`, `openai`, `groq`.
    pub stt_provider: String,
    /// OpenAI voice shared by OpenAI Realtime and OpenAI TTS.
    pub openai_voice: String,
    /// OpenAI Realtime model for the websocket session.
    pub openai_realtime_model: String,
    /// xAI voice id shared by Realtime Voice and standalone Grok TTS
    /// (Swift `grokRealtimeVoice` parity; `grokRealtimeVoices` allowlist).
    pub grok_realtime_voice: String,
    /// Realtime model identifier for the xAI websocket session
    /// (Swift `grokRealtimeModel` parity).
    pub grok_realtime_model: String,
    /// Seconds of mic silence before a Realtime session ends itself; `0`
    /// disables the guard (Swift `grokRealtimeIdleTimeoutSec` parity).
    pub grok_realtime_idle_timeout_sec: f64,
    pub auto_arrange_mode: String,
    pub scrim: f64,
    pub wallpaper: Option<String>,
}
impl Default for AppConfig {
    fn default() -> Self {
        Self {
            confirm_mode: "dangerous".into(),
            agent_permission_mode: "normal".into(),
            voice_interface_enabled: false,
            acp_enabled: false,
            editor_cards_enabled: false,
            canvas_navigation_enabled: false,
            feedback_strip_enabled: true,
            now_playing_enabled: true,
            voice_ptt_enabled: false,
            voice_ptt_key: "F6".into(),
            voice_dictate_enabled: false,
            // Mac laptop F-keys are media keys without fn; a lone right ⌘
            // is the permission-free hold key that works out of the box.
            voice_dictate_key: if cfg!(target_os = "macos") {
                "RightCommand"
            } else {
                "F7"
            }
            .into(),
            screen_reader_enabled: false,
            completion_sound_enabled: true,
            agenda_enabled: false,
            tts_engine: "off".into(),
            realtime_provider: "grok".into(),
            stt_provider: "grok".into(),
            openai_voice: "marin".into(),
            openai_realtime_model: "gpt-realtime".into(),
            grok_realtime_voice: "eve".into(),
            grok_realtime_model: "grok-voice-latest".into(),
            grok_realtime_idle_timeout_sec: 120.0,
            auto_arrange_mode: "manual".into(),
            scrim: 0.14,
            wallpaper: None,
        }
    }
}
impl AppConfig {
    pub fn validate(&self) -> bool {
        ["dangerous", "always", "yolo", "never"].contains(&self.confirm_mode.as_str())
            && ["normal", "auto", "automatic", "yolo"]
                .contains(&self.agent_permission_mode.as_str())
            && ["manual", "newCards", "automatic"].contains(&self.auto_arrange_mode.as_str())
            && self.scrim.is_finite()
            && (0.0..=1.0).contains(&self.scrim)
            && TTS_ENGINES.contains(&self.tts_engine.as_str())
            && REALTIME_PROVIDERS.contains(&self.realtime_provider.as_str())
            && STT_PROVIDERS.contains(&self.stt_provider.as_str())
            && OPENAI_VOICES.contains(&self.openai_voice.as_str())
            && !self.openai_realtime_model.trim().is_empty()
            && self.openai_realtime_model.len() <= 200
            // The accelerator string never leaves the host's shortcut parser
            // — bound its shape anyway so a malformed config cannot smuggle
            // odd bytes through `config_set`.
            && self.voice_ptt_key.len() <= 64
            && self
                .voice_ptt_key
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | ' '))
            && (!self.voice_ptt_enabled || !self.voice_ptt_key.trim().is_empty())
            && self.voice_dictate_key.len() <= 64
            && self
                .voice_dictate_key
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | ' '))
            && (!self.voice_dictate_enabled || !self.voice_dictate_key.trim().is_empty())
            // Two live holds on the same accelerator would fire both paths —
            // the keys must differ while both are enabled.
            && !(self.voice_ptt_enabled
                && self.voice_dictate_enabled
                && self.voice_ptt_key == self.voice_dictate_key)
            && GROK_REALTIME_VOICES.contains(&self.grok_realtime_voice.as_str())
            && !self.grok_realtime_model.trim().is_empty()
            && self.grok_realtime_model.len() <= 200
            && self.grok_realtime_idle_timeout_sec.is_finite()
            && self
                .wallpaper
                .as_ref()
                .map(|s| !s.is_empty() && !s.contains(['/', '\\']) && s != "." && s != "..")
                .unwrap_or(true)
    }
    /// Surface the older "never" spelling as the explicit UI choice so a
    /// silent no-confirmation state is never hidden (Swift AppConfig parity:
    /// `mode == "never" ? "yolo" : mode`). There is no "decline" mode —
    /// "never" was always a bypass alias, and the settings UI only exposes
    /// the three real modes.
    pub fn normalized(mut self) -> Self {
        if self.confirm_mode == "never" {
            self.confirm_mode = "yolo".into();
        }
        // Out-of-range but finite values clamp like the Swift decode
        // (`min(3600, max(0, timeout))`) instead of failing the whole file.
        if self.grok_realtime_idle_timeout_sec.is_finite() {
            self.grok_realtime_idle_timeout_sec =
                self.grok_realtime_idle_timeout_sec.clamp(0.0, 3600.0);
        }
        self
    }
    /// Voice id for the active TTS engine — each backend has its own set.
    pub fn tts_voice(&self) -> &str {
        match self.tts_engine.as_str() {
            "openai" => &self.openai_voice,
            _ => &self.grok_realtime_voice,
        }
    }
    pub fn bypasses(&self) -> bool {
        ["yolo", "never"].contains(&self.confirm_mode.as_str())
    }
}

pub fn capability(
    provider: &str,
    workspace: Option<&str>,
    helper: bool,
    cli: bool,
    native: Option<bool>,
) -> &'static str {
    let configured = match provider {
        "claude" | "codex" => helper,
        "opencode" => helper && native == Some(true),
        // Devin is workspace-lease-based like Gemini/Qwen: the managed
        // `.devin/mcp_config.json` only counts when the probe verified it.
        "gemini" | "qwen" | "devin" => {
            helper && workspace.is_some_and(|s| !s.is_empty()) && native == Some(true)
        }
        _ => false,
    };
    if configured {
        "native-mcp"
    } else if cli {
        "cli-fallback"
    } else {
        "unavailable"
    }
}

/// Provider permission flags as structured argv tokens — the launcher builds
/// both the Unix `exec` display line and the direct Windows ConPTY argv from
/// them, so nothing reparses a quoted command string.
pub fn permission_flags(provider: &str, mode: &str) -> &'static [&'static str] {
    match (provider, mode) {
        ("claude" | "grok", "auto" | "automatic") => &["--permission-mode", "auto"],
        ("opencode", "auto" | "automatic" | "yolo") => &["--auto"],
        // Devin's own `auto` is an alias for `normal` — it does not
        // auto-approve anything. PaintADE's auto tier maps to `accept-edits`
        // (edit/apply approvals skipped, everything else still prompts), the
        // closest non-destructive equivalent.
        ("devin", "auto" | "automatic") => &["--permission-mode", "accept-edits"],
        ("claude" | "gemini", "yolo") => &["--dangerously-skip-permissions"],
        ("grok", "yolo") => &["--always-approve"],
        ("codex", "yolo") => &["--dangerously-bypass-approvals-and-sandbox"],
        ("qwen", "yolo") => &["--approval-mode=yolo"],
        ("devin", "yolo") => &["--permission-mode", "bypass"],
        _ => &[],
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn defaults_are_text_only() {
        let config = AppConfig::default();
        assert_eq!(config.confirm_mode, "dangerous");
        assert!(!config.voice_interface_enabled);
        assert_eq!(config.tts_engine, "off");
        assert!(config.validate());
    }
    #[test]
    fn devin_permission_modes_map_to_cli_modes() {
        assert!(permission_flags("devin", "normal").is_empty());
        // Devin's own `auto` alias means `normal` — PaintADE's auto tier is
        // the closest auto-approving mode instead.
        assert_eq!(
            permission_flags("devin", "auto"),
            &["--permission-mode", "accept-edits"]
        );
        assert_eq!(
            permission_flags("devin", "automatic"),
            &["--permission-mode", "accept-edits"]
        );
        assert_eq!(
            permission_flags("devin", "yolo"),
            &["--permission-mode", "bypass"]
        );
    }
    #[test]
    fn voice_choices_are_validated() {
        let config = AppConfig {
            voice_interface_enabled: true,
            tts_engine: "grok".into(),
            ..AppConfig::default()
        };
        assert!(config.validate());
        let bad_engine = AppConfig {
            tts_engine: "cloud".into(),
            ..AppConfig::default()
        };
        assert!(!bad_engine.validate());
        let bad_voice = AppConfig {
            grok_realtime_voice: "zephyr".into(),
            ..AppConfig::default()
        };
        assert!(!bad_voice.validate());
        let empty_model = AppConfig {
            grok_realtime_model: "  ".into(),
            ..AppConfig::default()
        };
        assert!(!empty_model.validate());
    }
    #[test]
    fn voice_providers_are_validated_per_capability() {
        let defaults = AppConfig::default();
        assert_eq!(defaults.realtime_provider, "grok");
        assert_eq!(defaults.stt_provider, "grok");
        let mixed = AppConfig {
            realtime_provider: "openai".into(),
            stt_provider: "groq".into(),
            tts_engine: "openai".into(),
            openai_voice: "cedar".into(),
            ..AppConfig::default()
        };
        assert!(mixed.validate());
        assert_eq!(mixed.tts_voice(), "cedar");
        assert_eq!(AppConfig::default().tts_voice(), "eve");
        for bad in [
            AppConfig {
                realtime_provider: "groq".into(),
                ..AppConfig::default()
            },
            AppConfig {
                stt_provider: "whisper".into(),
                ..AppConfig::default()
            },
            AppConfig {
                tts_engine: "groq".into(),
                ..AppConfig::default()
            },
            // TTS-only voice: a Realtime session would reject it.
            AppConfig {
                openai_voice: "onyx".into(),
                ..AppConfig::default()
            },
            AppConfig {
                openai_realtime_model: " ".into(),
                ..AppConfig::default()
            },
        ] {
            assert!(!bad.validate());
        }
    }
    #[test]
    fn older_config_files_load_with_grok_defaults() {
        let config: AppConfig =
            serde_json::from_str(r#"{"ttsEngine":"grok","grokRealtimeVoice":"eve"}"#).unwrap();
        assert_eq!(config.realtime_provider, "grok");
        assert_eq!(config.stt_provider, "grok");
        assert_eq!(config.openai_voice, "marin");
        assert!(config.validate());
    }
    #[test]
    fn legacy_never_surfaces_as_yolo() {
        let config = AppConfig {
            confirm_mode: "never".into(),
            ..AppConfig::default()
        };
        assert!(config.validate(), "the legacy spelling still loads");
        let config = config.normalized();
        assert_eq!(config.confirm_mode, "yolo");
        assert!(config.bypasses());
        assert_eq!(config.normalized().confirm_mode, "yolo");
    }
    #[test]
    fn capability_requires_verified_native_config() {
        assert_eq!(capability("codex", None, true, true, None), "native-mcp");
        assert_eq!(
            capability("opencode", None, true, true, None),
            "cli-fallback"
        );
        assert_eq!(
            capability("gemini", Some("/tmp/p"), true, true, Some(true)),
            "native-mcp"
        );
        assert_eq!(
            capability("devin", Some("/tmp/p"), true, true, Some(true)),
            "native-mcp"
        );
        assert_eq!(
            capability("devin", Some("/tmp/p"), true, true, None),
            "cli-fallback"
        );
        assert_eq!(
            capability("devin", None, true, true, Some(true)),
            "cli-fallback"
        );
        assert_eq!(
            capability("grok", None, true, true, Some(true)),
            "cli-fallback"
        );
    }
}
