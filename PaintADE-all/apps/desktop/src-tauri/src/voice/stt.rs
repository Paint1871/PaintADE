//! One-shot speech-to-text over the xAI REST endpoint (`GrokTranscriber.swift`
//! port). This is the dictate path — a bounded mic clip becomes a transcript
//! that enters the dock intent path as if it were typed. It sits alongside
//! Realtime, not as a replacement: no session, no tools, no reply speech.

use std::time::Duration;

use serde_json::Value;

use super::audio::WIRE_RATE;
use super::keys::KeyProvider;
use super::oauth::{GrokOAuthStore, OAuthError};

const ENDPOINT: &str = "https://api.x.ai/v1/stt";
/// Upper bound for the OpenAI-compatible vocabulary prompt.
const PROMPT_MAX_CHARS: usize = 600;

/// `SpeechVocabulary.grokSTTKeytermLimit` parity — the keyterm bias list
/// stays bounded even though the service allows 100.
const KEY_TERM_LIMIT: usize = 30;
/// xAI caps a keyterm at 50 characters (`sanitizedKeyTerm` parity).
const KEY_TERM_MAX_CHARS: usize = 50;
/// `SpeechController.maxRecordingDuration` parity — 60s at the 24 kHz wire
/// rate. The capture buffer truncates here so a stuck release can never
/// grow the upload unboundedly.
pub const MAX_DICTATION_SAMPLES: usize = WIRE_RATE as usize * 60;
/// Below this the clip is a key tap, not an utterance — mirrors the
/// `noSpeech` failure without spending a request on silence.
pub const MIN_DICTATION_SAMPLES: usize = WIRE_RATE as usize / 4;

#[derive(Debug)]
pub enum SttError {
    Auth(OAuthError),
    MissingKey(KeyProvider),
    Network,
    Http(u16, Option<String>),
    NoText,
}

impl std::fmt::Display for SttError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SttError::Auth(error) => write!(f, "Grok sign-in unavailable: {error}"),
            SttError::MissingKey(provider) => {
                f.write_str(&super::keys::missing_key_message(*provider))
            }
            SttError::Network => write!(f, "Transcription request failed"),
            SttError::Http(status, Some(reason)) => write!(f, "STT HTTP {status}: {reason}"),
            SttError::Http(status, None) => write!(f, "STT HTTP {status}"),
            SttError::NoText => write!(f, "No speech detected"),
        }
    }
}

/// PCM s16le mono → RIFF/WAVE container. The capture side already delivers
/// the 24 kHz wire format, so the upload needs no resampling.
fn wav_wrap(pcm: &[i16], sample_rate: u32) -> Vec<u8> {
    let data_len = (pcm.len() * 2) as u32;
    let mut wav = Vec::with_capacity(44 + data_len as usize);
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&(36 + data_len).to_le_bytes());
    wav.extend_from_slice(b"WAVEfmt ");
    wav.extend_from_slice(&16u32.to_le_bytes()); // PCM chunk size
    wav.extend_from_slice(&1u16.to_le_bytes()); // PCM format tag
    wav.extend_from_slice(&1u16.to_le_bytes()); // mono
    wav.extend_from_slice(&sample_rate.to_le_bytes());
    wav.extend_from_slice(&(sample_rate * 2).to_le_bytes()); // byte rate
    wav.extend_from_slice(&2u16.to_le_bytes()); // block align
    wav.extend_from_slice(&16u16.to_le_bytes()); // bits per sample
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&data_len.to_le_bytes());
    for sample in pcm {
        wav.extend_from_slice(&sample.to_le_bytes());
    }
    wav
}

fn sanitized_key_term(raw: &str) -> Option<String> {
    let term = raw.trim();
    if term.is_empty() {
        return None;
    }
    Some(term.chars().take(KEY_TERM_MAX_CHARS).collect())
}

/// `SpeechVocabulary.transcriptAliases` parity — whole-word repairs applied
/// after STT. Keys are lowercase; values carry the canonical casing the
/// intent layer should see. Callsign casing repairs come from `NAME_POOL`
/// so the table cannot drift from the pool.
fn transcript_alias(lower: &str) -> Option<&'static str> {
    const STATIC: &[(&str, &str)] = &[
        // Qwen (/kwɛn/ — Whisper invents many German spellings).
        ("quen", "Qwen"),
        ("kwen", "Qwen"),
        ("gwen", "Qwen"),
        ("quinn", "Qwen"),
        ("chwen", "Qwen"),
        ("kven", "Qwen"),
        ("qwen", "Qwen"),
        ("cuen", "Qwen"),
        ("qvan", "Qwen"),
        ("kwenn", "Qwen"),
        ("quenn", "Qwen"),
        // Providers.
        ("kodex", "Codex"),
        ("claud", "Claude"),
        ("cloud", "Claude"), // gated on providerContextHints below
        ("gemeni", "Gemini"),
        ("jemini", "Gemini"),
        ("groc", "Grok"),
        ("groke", "Grok"),
        ("opencode", "OpenCode"),
        ("devin", "Devin"),
        ("devon", "Devin"),
        ("dewin", "Devin"),
        ("paintade", "PaintADE"),
        // Callsigns STT Germanizes beyond plain casing.
        ("marshal", "Marshall"),
        ("marschall", "Marshall"),
        ("ski", "Skye"),
        ("sky", "Skye"),
        ("skai", "Skye"),
    ];
    if let Some((_, fixed)) = STATIC.iter().find(|(key, _)| *key == lower) {
        return Some(fixed);
    }
    paintade_core::NAME_POOL
        .iter()
        .find(|name| name.eq_ignore_ascii_case(lower))
        .copied()
}

/// Aliases that only apply when the utterance is about opening/focusing a
/// provider — avoids rewriting "cloud" in normal German.
const PROVIDER_CONTEXT_HINTS: &[&str] = &[
    "öffne",
    "oeffne",
    "open",
    "starte",
    "start",
    "neues",
    "neuen",
    "neuer",
    "agent",
    "agenten",
    "cli",
    "fenster",
    "window",
    "fokus",
    "fokussiere",
    "focus",
    "mach",
    "mache",
];

/// `SpeechVocabulary.normalizeTranscript` parity: token-wise alias repair
/// that keeps punctuation and all-caps style, then multi-word phrase fixes.
fn normalize_transcript(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let mut result = String::with_capacity(trimmed.len());
    let mut word = String::new();
    let flush_word = |word: &mut String, result: &mut String| {
        if word.is_empty() {
            return;
        }
        let lower = word.to_lowercase();
        match transcript_alias(&lower) {
            // "cloud" → Claude only in provider-ish utterances.
            Some("Claude") if lower == "cloud" => {
                let so_far = result.to_lowercase();
                let hinted = PROVIDER_CONTEXT_HINTS
                    .iter()
                    .any(|hint| so_far.contains(hint));
                result.push_str(if hinted { "Claude" } else { word });
            }
            Some(fixed) => {
                // Preserve all-caps style ("SKI" → "SKYE").
                if word.len() > 1 && word.chars().all(|ch| !ch.is_lowercase()) {
                    result.push_str(&fixed.to_uppercase());
                } else {
                    result.push_str(fixed);
                }
            }
            None => result.push_str(word),
        }
        word.clear();
    };
    for ch in trimmed.chars() {
        if ch.is_alphabetic() || ch == '\'' {
            word.push(ch);
        } else {
            flush_word(&mut word, &mut result);
            result.push(ch);
        }
    }
    flush_word(&mut word, &mut result);

    let mut text = result;
    for (from, to) in [
        ("open code", "OpenCode"),
        ("open-code", "OpenCode"),
        ("paint ade", "PaintADE"),
        ("code x", "Codex"),
        // Whisper turns "den"/"mal" before "die Aufgabe" into "Dean".
        (" dean die aufgabe", " die Aufgabe"),
        (" Dean die Aufgabe", " die Aufgabe"),
        (" dean die Aufgabe", " die Aufgabe"),
    ] {
        text = replace_case_insensitive(&text, from, to);
    }
    text
}

/// `replacingOccurrences(of:options:.caseInsensitive)` — matches `from`
/// regardless of case, splices `to` in verbatim.
fn replace_case_insensitive(text: &str, from: &str, to: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let needle: Vec<char> = from.chars().flat_map(char::to_lowercase).collect();
    let mut cursor = 0;
    while cursor < text.len() {
        match match_len_ci(&text[cursor..], &needle) {
            Some(len) if !needle.is_empty() => {
                out.push_str(to);
                cursor += len;
            }
            _ => {
                let ch = text[cursor..].chars().next().unwrap_or_default();
                out.push(ch);
                cursor += ch.len_utf8().max(1);
            }
        }
    }
    out
}

/// Byte length of the prefix of `text` whose lowercase form equals `needle`.
fn match_len_ci(text: &str, needle: &[char]) -> Option<usize> {
    let mut matched = 0;
    for (index, ch) in text.char_indices() {
        if matched == needle.len() {
            return Some(index);
        }
        for lower in ch.to_lowercase() {
            if needle.get(matched) != Some(&lower) {
                return None;
            }
            matched += 1;
        }
    }
    (matched == needle.len()).then_some(text.len())
}

/// Text fields of the upload, in order (the file part follows last).
///
/// `language` is deliberately omitted: the endpoint auto-detects the spoken
/// language, and pinning it would force German dictation into English
/// number formatting or back. `format=true` is omitted with it — xAI
/// rejects `format` without `language` (HTTP 400 on every dictation).
fn form_fields(key_terms: &[String]) -> Vec<(&'static str, String)> {
    key_terms
        .iter()
        .filter_map(|term| sanitized_key_term(term))
        .take(KEY_TERM_LIMIT)
        .map(|term| ("keyterm", term))
        .collect()
}

/// The service's own error message (`{"error": "…"}` or
/// `{"error": {"message": "…"}}`), bounded — it names the rejected field,
/// which a bare status code never does. Never contains the user's audio.
fn api_error_reason(body: &str) -> Option<String> {
    let json: Value = serde_json::from_str(body).ok()?;
    let error = json.get("error")?;
    let message = error
        .as_str()
        .or_else(|| error.get("message").and_then(Value::as_str))?
        .trim();
    (!message.is_empty()).then(|| message.chars().take(160).collect())
}

/// `/audio/transcriptions` endpoint and model for the OpenAI-compatible
/// services — OpenAI itself and Groq's hosted Whisper share one wire shape.
fn compat_target(provider: KeyProvider) -> (&'static str, &'static str) {
    match provider {
        KeyProvider::OpenAi => (
            "https://api.openai.com/v1/audio/transcriptions",
            "gpt-4o-mini-transcribe",
        ),
        KeyProvider::Groq => (
            "https://api.groq.com/openai/v1/audio/transcriptions",
            "whisper-large-v3-turbo",
        ),
    }
}

/// Vocabulary bias for the OpenAI-compatible services: they take a free
/// `prompt` instead of repeated keyterms. A comma-separated name list is
/// the documented Whisper prompting style and plain enough for the GPT-4o
/// transcribers; bounded so it stays well inside Whisper's 224-token window.
fn vocabulary_prompt(key_terms: &[String]) -> String {
    let mut prompt = String::new();
    for term in key_terms
        .iter()
        .filter_map(|term| sanitized_key_term(term))
        .take(KEY_TERM_LIMIT)
    {
        if prompt.len() + term.len() + 2 > PROMPT_MAX_CHARS {
            break;
        }
        if !prompt.is_empty() {
            prompt.push_str(", ");
        }
        prompt.push_str(&term);
    }
    prompt
}

/// Text fields for an OpenAI-compatible upload (the file part follows last).
/// No `language`: every service auto-detects, so German and English
/// dictation both work without a setting.
fn compat_form_fields(provider: KeyProvider, key_terms: &[String]) -> Vec<(&'static str, String)> {
    let mut fields = vec![
        ("model", compat_target(provider).1.to_string()),
        ("response_format", "json".to_string()),
    ];
    let prompt = vocabulary_prompt(key_terms);
    if !prompt.is_empty() {
        fields.push(("prompt", prompt));
    }
    fields
}

/// Which service a dictation clip goes to.
pub enum SttBackend<'a> {
    /// xAI STT over the shared Grok CLI OAuth session.
    Grok(&'a GrokOAuthStore),
    /// OpenAI-compatible transcription with a stored API key.
    Keyed { provider: KeyProvider, key: String },
}

pub struct Stt {
    client: reqwest::Client,
}

impl Default for Stt {
    fn default() -> Self {
        Self::new()
    }
}

impl Stt {
    pub fn new() -> Self {
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(30))
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());
        Self { client }
    }

    /// Transcribe a wire-format clip. `key_terms` biases the recognizer
    /// toward agent callsigns and provider labels — Whisper-class models
    /// mishear exactly those proper nouns.
    pub async fn transcribe(
        &self,
        backend: SttBackend<'_>,
        pcm: &[i16],
        key_terms: &[String],
    ) -> Result<String, SttError> {
        if pcm.len() < MIN_DICTATION_SAMPLES {
            return Err(SttError::NoText);
        }
        let wav = wav_wrap(pcm, WIRE_RATE);
        let (endpoint, bearer, fields) = match backend {
            SttBackend::Grok(oauth) => (
                ENDPOINT,
                oauth.bearer_token().await.map_err(SttError::Auth)?,
                form_fields(key_terms),
            ),
            SttBackend::Keyed { provider, key } => (
                compat_target(provider).0,
                key,
                compat_form_fields(provider, key_terms),
            ),
        };

        let mut form = reqwest::multipart::Form::new();
        for (name, value) in fields {
            form = form.text(name, value);
        }
        // xAI requires the file to be the last multipart field; the
        // OpenAI-compatible services accept any order.
        let file = reqwest::multipart::Part::bytes(wav)
            .file_name("speech.wav")
            .mime_str("audio/wav")
            .map_err(|_| SttError::Network)?;
        form = form.part("file", file);

        let response = self
            .client
            .post(endpoint)
            .bearer_auth(bearer)
            .multipart(form)
            .send()
            .await
            .map_err(|_| SttError::Network)?;
        let status = response.status().as_u16();
        if !(200..300).contains(&status) {
            let body = response.text().await.unwrap_or_default();
            return Err(SttError::Http(status, api_error_reason(&body)));
        }
        const MAX_RESPONSE_BYTES: usize = 1024 * 1024;
        if response
            .content_length()
            .is_some_and(|len| len > MAX_RESPONSE_BYTES as u64)
        {
            return Err(SttError::NoText);
        }
        let mut response = response;
        let mut body = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| SttError::Network)? {
            if body.len() + chunk.len() > MAX_RESPONSE_BYTES {
                return Err(SttError::NoText);
            }
            body.extend_from_slice(&chunk);
        }
        let json: Value = serde_json::from_slice(&body).map_err(|_| SttError::NoText)?;
        let text = json
            .get("text")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .ok_or(SttError::NoText)?;
        // `SpeechController.deliver` parity — repair the command vocabulary
        // before the transcript reaches the intent layer.
        Ok(normalize_transcript(text))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replace_case_insensitive_handles_unicode_without_panicking() {
        assert_eq!(
            replace_case_insensitive("Öffne ÖFFNE x", "öffne", "open"),
            "open open x"
        );
        assert_eq!(
            replace_case_insensitive("İstanbul code X", "code x", "Codex"),
            "İstanbul Codex"
        );
        assert_eq!(replace_case_insensitive("abc", "", "z"), "abc");
        assert_eq!(replace_case_insensitive("ab", "abc", "z"), "ab");
    }

    #[test]
    fn wav_header_describes_the_wire_format() {
        let wav = wav_wrap(&[0i16, 1, -1, i16::MAX, i16::MIN], WIRE_RATE);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(&wav[8..12], b"WAVE");
        assert_eq!(u16::from_le_bytes([wav[22], wav[23]]), 1, "mono");
        assert_eq!(
            u32::from_le_bytes([wav[24], wav[25], wav[26], wav[27]]),
            WIRE_RATE
        );
        assert_eq!(u16::from_le_bytes([wav[34], wav[35]]), 16, "16-bit");
        assert_eq!(&wav[36..40], b"data");
        assert_eq!(
            u32::from_le_bytes([wav[40], wav[41], wav[42], wav[43]]) as usize,
            5 * 2
        );
        assert_eq!(wav.len(), 44 + 10);
        // PCM payload starts at byte 44 — samples are little-endian.
        assert_eq!(&wav[44..46], &[0, 0]);
        assert_eq!(&wav[46..48], &[1, 0]);
        assert_eq!(&wav[48..50], &[255, 255]);
    }

    #[test]
    fn key_terms_are_trimmed_and_capped() {
        assert_eq!(sanitized_key_term("  Keno  ").as_deref(), Some("Keno"));
        assert_eq!(sanitized_key_term("   "), None);
        assert_eq!(sanitized_key_term(""), None);
        let long = sanitized_key_term(&"x".repeat(80)).unwrap();
        assert_eq!(long.chars().count(), KEY_TERM_MAX_CHARS);
    }

    /// xAI answers 400 to `format` without `language`; dictation auto-detects
    /// the language, so neither field may be sent.
    #[test]
    fn upload_never_sends_format_without_language() {
        let fields = form_fields(&["Keno".into(), "  ".into(), "codex".into()]);
        assert_eq!(
            fields,
            vec![
                ("keyterm", "Keno".to_string()),
                ("keyterm", "codex".to_string())
            ]
        );
        assert!(!fields.iter().any(|(name, _)| *name == "format"));
        let many: Vec<String> = (0..50).map(|n| format!("term{n}")).collect();
        assert_eq!(form_fields(&many).len(), KEY_TERM_LIMIT);
    }

    #[test]
    fn api_error_reason_reads_both_shapes_and_bounds_length() {
        assert_eq!(
            api_error_reason(r#"{"error":"format requires language"}"#).as_deref(),
            Some("format requires language")
        );
        assert_eq!(
            api_error_reason(r#"{"error":{"message":"bad audio"}}"#).as_deref(),
            Some("bad audio")
        );
        assert_eq!(api_error_reason("not json"), None);
        assert_eq!(api_error_reason(r#"{"error":""}"#), None);
        let long = format!(r#"{{"error":"{}"}}"#, "x".repeat(400));
        assert_eq!(api_error_reason(&long).unwrap().chars().count(), 160);
    }

    #[test]
    fn normalize_repairs_callsigns_providers_and_phrases() {
        // Callsign casing comes from the pool, not a hand-maintained list.
        assert_eq!(
            normalize_transcript("sag keno: check the build"),
            "sag Keno: check the build"
        );
        // Mishear repairs.
        assert_eq!(normalize_transcript("öffne quen"), "öffne Qwen");
        assert_eq!(normalize_transcript("starte kodex"), "starte Codex");
        assert_eq!(normalize_transcript("open groc"), "open Grok");
        // Multi-word phrases.
        assert_eq!(normalize_transcript("open code bitte"), "OpenCode bitte");
        assert_eq!(normalize_transcript("paint ade status"), "PaintADE status");
        // "cloud" only repairs in a provider context.
        assert_eq!(normalize_transcript("öffne cloud"), "öffne Claude");
        assert_eq!(
            normalize_transcript("die cloud ist grau"),
            "die cloud ist grau"
        );
        // All-caps style is preserved.
        assert_eq!(normalize_transcript("SKI soll das"), "SKYE soll das");
        // Punctuation survives; empty stays empty.
        assert_eq!(normalize_transcript("keno, tavi!"), "Keno, Tavi!");
        assert_eq!(normalize_transcript("   "), "");
    }

    #[tokio::test]
    async fn short_clip_is_rejected_before_any_request() {
        let oauth = GrokOAuthStore::with_path(
            std::env::temp_dir().join("paintade-stt-test-missing-auth.json"),
        );
        let stt = Stt::new();
        let outcome = stt
            .transcribe(SttBackend::Grok(&oauth), &[0i16; 8], &[])
            .await;
        assert!(
            matches!(outcome, Err(SttError::NoText)),
            "a sub-quarter-second clip must never reach the network: {outcome:?}"
        );
        let keyed = SttBackend::Keyed {
            provider: KeyProvider::Groq,
            key: "gsk_test".into(),
        };
        assert!(matches!(
            stt.transcribe(keyed, &[0i16; 8], &[]).await,
            Err(SttError::NoText)
        ));
    }

    #[test]
    fn compat_upload_names_model_and_biases_vocabulary() {
        let terms: Vec<String> = vec!["Keno".into(), " ".into(), "Codex".into()];
        let openai = compat_form_fields(KeyProvider::OpenAi, &terms);
        assert_eq!(openai[0], ("model", "gpt-4o-mini-transcribe".to_string()));
        assert_eq!(openai[1], ("response_format", "json".to_string()));
        assert_eq!(openai[2], ("prompt", "Keno, Codex".to_string()));
        let groq = compat_form_fields(KeyProvider::Groq, &[]);
        assert_eq!(groq[0], ("model", "whisper-large-v3-turbo".to_string()));
        assert!(!groq
            .iter()
            .any(|(name, _)| *name == "prompt" || *name == "language"));
        assert!(compat_target(KeyProvider::Groq)
            .0
            .starts_with("https://api.groq.com/openai/v1/"));
    }

    #[test]
    fn vocabulary_prompt_is_bounded() {
        let many: Vec<String> = (0..200).map(|n| format!("Callsign{n}")).collect();
        let prompt = vocabulary_prompt(&many);
        assert!(prompt.len() <= PROMPT_MAX_CHARS);
        assert!(prompt.split(", ").count() <= KEY_TERM_LIMIT);
        assert!(!prompt.ends_with(", "));
    }
}
