//! Reads the OAuth session created by the installed Grok CLI.
//!
//! Port of `GrokOAuthStore.swift`: PaintADE deliberately does not copy the
//! refresh token into its own config.json — the CLI remains the credential
//! owner; this adapter only refreshes the same owner-only `~/.grok/auth.json`
//! when xAI asks for a fresh bearer. The refresh write goes through the
//! bridge's restricted atomic writer so the file keeps 0600 semantics.

use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

use paintade_bridge::atomic_write_restricted;
use serde::Deserialize;
use serde_json::{json, Map, Value};

/// Root key inside `auth.json` that carries the xAI session — the CLI writes
/// provider-prefixed keys such as `oauth:auth.x.ai`; matching is
/// case-insensitive like the Swift `localizedCaseInsensitiveContains`.
const AUTH_ROOT_MATCH: &str = "auth.x.ai";

#[derive(Debug)]
pub enum OAuthError {
    AuthFileMissing,
    InvalidAuthFile,
    TokenMissing,
    RefreshUnavailable,
    RefreshFailed(String),
    InvalidResponse,
}

impl std::fmt::Display for OAuthError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            OAuthError::AuthFileMissing => write!(f, "No Grok OAuth session was found."),
            OAuthError::InvalidAuthFile => {
                write!(f, "The local Grok OAuth file could not be read.")
            }
            OAuthError::TokenMissing => {
                write!(f, "The Grok OAuth session contains no usable token.")
            }
            OAuthError::RefreshUnavailable => {
                write!(
                    f,
                    "The Grok OAuth session cannot be refreshed automatically."
                )
            }
            OAuthError::RefreshFailed(reason) => {
                write!(f, "Grok OAuth could not be refreshed: {reason}")
            }
            OAuthError::InvalidResponse => write!(f, "xAI returned an invalid OAuth response."),
        }
    }
}

impl std::error::Error for OAuthError {}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConnectionState {
    Connected { expires_at: Option<SystemTime> },
    Missing,
    Expired,
    Invalid,
}

impl ConnectionState {
    pub fn label(&self) -> String {
        match self {
            ConnectionState::Connected {
                expires_at: Some(at),
            } => {
                format!("Connected · token until {} UTC", short_date_label(*at))
            }
            ConnectionState::Connected { expires_at: None } => "Connected".to_string(),
            ConnectionState::Missing => "Not connected · Grok OAuth missing".to_string(),
            ConnectionState::Expired => "Refresh needed · Grok OAuth expired".to_string(),
            ConnectionState::Invalid => "Grok OAuth file unreadable".to_string(),
        }
    }
}

/// Parsed view of one `auth.json` entry — the token values stay in memory
/// only and are never logged or persisted anywhere else.
#[derive(Debug, Clone)]
struct Session {
    root_key: String,
    access_token: Option<String>,
    refresh_token: Option<String>,
    issuer: Option<String>,
    client_id: Option<String>,
    expires_at: Option<SystemTime>,
}

impl Session {
    /// Pull the first `*auth.x.ai*` root entry out of the parsed JSON tree.
    fn from_json(json: &Value) -> Option<(Self, Map<String, Value>)> {
        let root = json.as_object()?;
        let (root_key, entry) = root
            .iter()
            .find(|(key, value)| key.to_lowercase().contains(AUTH_ROOT_MATCH) && value.is_object())
            .map(|(key, value)| (key.clone(), value.as_object().unwrap().clone()))?;
        let session = Session {
            root_key,
            access_token: entry.get("key").and_then(Value::as_str).map(str::to_string),
            refresh_token: entry
                .get("refresh_token")
                .and_then(Value::as_str)
                .map(str::to_string),
            issuer: entry
                .get("oidc_issuer")
                .and_then(Value::as_str)
                .map(str::to_string),
            client_id: entry
                .get("oidc_client_id")
                .and_then(Value::as_str)
                .map(str::to_string),
            expires_at: entry
                .get("expires_at")
                .and_then(Value::as_str)
                .and_then(parse_iso8601),
        };
        Some((session, root.clone()))
    }
}

#[derive(Debug, Deserialize)]
struct Discovery {
    token_endpoint: Option<String>,
}

#[derive(Debug, Deserialize)]
struct TokenResponse {
    access_token: Option<String>,
    refresh_token: Option<String>,
    expires_in: Option<i64>,
}

/// `MMM d, HH:mm` label matching the Swift `shortDate` shape — rendered in
/// UTC (the caller says so) since std offers no local-offset lookup.
fn short_date_label(time: SystemTime) -> String {
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    let secs = time
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let (_, month, day) = unix_to_civil(days);
    let month = MONTHS[(month.clamp(1, 12) - 1) as usize];
    format!(
        "{} {}, {:02}:{:02}",
        month,
        day,
        rem / 3_600,
        (rem % 3_600) / 60
    )
}

/// Parse an ISO-8601 timestamp with or without fractional seconds — the CLI
/// writes both spellings (Swift `isoFormatter` + fallback parity). Numeric
/// `±HH[:MM]` offsets are applied like `ISO8601DateFormatter` instead of
/// silently treated as UTC.
fn parse_iso8601(raw: &str) -> Option<SystemTime> {
    let trimmed = raw.trim();
    let (date_part, time_part) = trimmed.split_once('T')?;
    let mut date = date_part.split('-');
    let year: i64 = date.next()?.parse().ok()?;
    let month: i64 = date.next()?.parse().ok()?;
    let day: i64 = date.next()?.parse().ok()?;
    // Split the wall-clock part from an explicit `Z`/`z` or numeric offset.
    let (hms_part, offset_secs) = match time_part.strip_suffix(|c| c == 'Z' || c == 'z') {
        Some(head) => (head, 0i64),
        None => match time_part.find(['+', '-']) {
            Some(idx) => (&time_part[..idx], parse_tz_offset(&time_part[idx..])?),
            None => (time_part, 0),
        },
    };
    let (hms, _frac) = hms_part.split_once('.').unwrap_or((hms_part, ""));
    let mut hms_parts = hms.split(':');
    let hour: i64 = hms_parts.next()?.parse().ok()?;
    let minute: i64 = hms_parts.next()?.parse().ok()?;
    let second: i64 = hms_parts.next().unwrap_or("0").parse().ok()?;
    let local = civil_to_unix(year, month, day, hour, minute, second);
    // `12:00+02:00` means UTC = local − 2 h; `12:00−05:00` means UTC = local + 5 h.
    if offset_secs >= 0 {
        local.checked_sub(Duration::from_secs(offset_secs as u64))
    } else {
        local.checked_add(Duration::from_secs((-offset_secs) as u64))
    }
}

/// Signed seconds for `±HH:MM`, `±HHMM` or `±HH` zone offsets.
fn parse_tz_offset(raw: &str) -> Option<i64> {
    let (sign, digits) = match raw.as_bytes().first()? {
        b'+' => (1i64, &raw[1..]),
        b'-' => (-1i64, &raw[1..]),
        _ => return None,
    };
    // Offsets are ASCII digits; without this guard the byte-index slice of
    // `±HHMM` below panics on a multi-byte char straddling the split.
    if !digits.is_ascii() {
        return None;
    }
    let (hours, minutes): (i64, i64) = match digits.split_once(':') {
        Some((h, m)) => (h.parse().ok()?, m.parse().ok()?),
        None => match digits.len() {
            2 => (digits.parse().ok()?, 0),
            4 => (digits[..2].parse().ok()?, digits[2..].parse().ok()?),
            _ => return None,
        },
    };
    if !(0..=23).contains(&hours) || !(0..=59).contains(&minutes) {
        return None;
    }
    Some(sign * (hours * 3_600 + minutes * 60))
}

/// Days-from-civil conversion (Howard Hinnant's algorithm) so the OAuth store
/// needs no chrono/time dependency.
fn civil_to_unix(
    year: i64,
    month: i64,
    day: i64,
    hour: i64,
    minute: i64,
    second: i64,
) -> SystemTime {
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = (month + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    let secs = days * 86_400 + hour * 3_600 + minute * 60 + second;
    SystemTime::UNIX_EPOCH + Duration::from_secs(secs.max(0) as u64)
}

fn iso8601_of(time: SystemTime) -> String {
    let secs = time
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    // Write the plain second-precision ISO form; the CLI accepts it.
    let days = secs / 86_400;
    let rem = secs % 86_400;
    let (year, month, day) = unix_to_civil(days as i64);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        rem / 3_600,
        (rem % 3_600) / 60,
        rem % 60
    )
}

/// Merge refreshed token fields into the session entry of a freshly read
/// `auth.json` root — sibling entries and every other key are preserved.
/// Returns `None` when the session entry no longer exists (e.g. the user
/// logged the provider out while the refresh was in flight).
fn merge_refresh(
    root: &mut Map<String, Value>,
    root_key: &str,
    access_token: &str,
    refresh_token: Option<&str>,
    expires_at: SystemTime,
) -> Option<()> {
    let entry = root.get_mut(root_key)?.as_object_mut()?;
    entry.insert("key".into(), json!(access_token));
    if let Some(refresh) = refresh_token.filter(|t| !t.is_empty()) {
        entry.insert("refresh_token".into(), json!(refresh));
    }
    entry.insert("expires_at".into(), json!(iso8601_of(expires_at)));
    Some(())
}

fn unix_to_civil(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    (if month <= 2 { y + 1 } else { y }, month, day)
}

/// Shared reader/refresher for the Grok CLI's `auth.json`.
pub struct GrokOAuthStore {
    path: PathBuf,
    lock: Mutex<()>,
}

impl GrokOAuthStore {
    pub fn new() -> Self {
        let home = std::env::var_os("HOME")
            .or_else(|| std::env::var_os("USERPROFILE"))
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("."));
        Self {
            path: home.join(".grok").join("auth.json"),
            lock: Mutex::new(()),
        }
    }

    #[cfg(test)]
    pub fn with_path(path: PathBuf) -> Self {
        Self {
            path,
            lock: Mutex::new(()),
        }
    }

    pub fn state(&self) -> ConnectionState {
        match self.load_session() {
            Some((session, _)) => match session.access_token.as_deref() {
                Some(token) if !token.is_empty() => match session.expires_at {
                    Some(at) if at <= SystemTime::now() => ConnectionState::Expired,
                    other => ConnectionState::Connected { expires_at: other },
                },
                _ => ConnectionState::Missing,
            },
            None => {
                if self.path.exists() {
                    ConnectionState::Invalid
                } else {
                    ConnectionState::Missing
                }
            }
        }
    }

    /// Fresh xAI bearer token — refreshes with a 60s safety margin so an
    /// ephemeral client-secret request never starts on a dying token.
    pub async fn bearer_token(&self) -> Result<String, OAuthError> {
        let (session, _root) = self.load_session().ok_or_else(|| {
            if self.path.exists() {
                OAuthError::InvalidAuthFile
            } else {
                OAuthError::AuthFileMissing
            }
        })?;
        let token = session
            .access_token
            .as_deref()
            .filter(|t| !t.is_empty())
            .ok_or(OAuthError::TokenMissing)?;
        let still_fresh = session
            .expires_at
            .map(|at| at > SystemTime::now() + Duration::from_secs(60))
            .unwrap_or(false);
        if still_fresh {
            return Ok(token.to_string());
        }
        self.refresh(&session).await
    }

    fn load_session(&self) -> Option<(Session, Map<String, Value>)> {
        let _guard = self.lock.lock().ok()?;
        let data = std::fs::read(&self.path).ok()?;
        let json: Value = serde_json::from_slice(&data).ok()?;
        Session::from_json(&json)
    }

    async fn refresh(&self, session: &Session) -> Result<String, OAuthError> {
        let refresh_token = session.refresh_token.as_deref().filter(|t| !t.is_empty());
        let issuer = session.issuer.as_deref().filter(|t| !t.is_empty());
        let client_id = session.client_id.as_deref().filter(|t| !t.is_empty());
        let (refresh_token, issuer, client_id) = match (refresh_token, issuer, client_id) {
            (Some(r), Some(i), Some(c)) => (r, i, c),
            _ => {
                // Some CLI auth files do not expose refresh metadata. A still
                // usable token is preferable to a needless failure, but an
                // expired one must be reported honestly (Swift parity).
                let usable = session
                    .expires_at
                    .map(|at| at > SystemTime::now())
                    .unwrap_or(false);
                if usable {
                    if let Some(token) = session.access_token.as_deref() {
                        return Ok(token.to_string());
                    }
                }
                return Err(OAuthError::RefreshUnavailable);
            }
        };

        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(25))
            .build()
            .map_err(|_| OAuthError::InvalidResponse)?;
        let issuer = issuer.trim_end_matches('/');
        let discovery: Discovery = client
            .get(format!("{issuer}/.well-known/openid-configuration"))
            .send()
            .await
            .map_err(|_| OAuthError::RefreshFailed("Discovery network error".into()))?
            .error_for_status()
            .map_err(|_| OAuthError::RefreshFailed("OIDC discovery unavailable".into()))?
            .json()
            .await
            .map_err(|_| OAuthError::RefreshFailed("OIDC discovery unavailable".into()))?;
        let token_endpoint =
            discovery
                .token_endpoint
                .filter(|t| !t.is_empty())
                .ok_or(OAuthError::RefreshFailed(
                    "OIDC discovery unavailable".into(),
                ))?;

        let body = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refresh_token),
            ("client_id", client_id),
        ];
        let response = client
            .post(&token_endpoint)
            .form(&body)
            .send()
            .await
            .map_err(|_| OAuthError::RefreshFailed("Token endpoint unavailable".into()))?;
        let token_response: TokenResponse = response
            .error_for_status()
            .map_err(|_| OAuthError::RefreshFailed("Refresh was rejected".into()))?
            .json()
            .await
            .map_err(|_| OAuthError::InvalidResponse)?;
        let access_token = token_response
            .access_token
            .filter(|t| !t.is_empty())
            .ok_or(OAuthError::RefreshFailed("Refresh was rejected".into()))?;

        // Merge into a FRESH read, not the snapshot from `load_session` —
        // that one predates the network call, and writing it back would
        // clobber any auth.json rewrite that landed meanwhile (e.g. the
        // Grok CLI updating a sibling entry or rotating the same session).
        let _guard = self.lock.lock().map_err(|_| OAuthError::InvalidResponse)?;
        let data = std::fs::read(&self.path).map_err(|_| OAuthError::InvalidAuthFile)?;
        let file: Value = serde_json::from_slice(&data).map_err(|_| OAuthError::InvalidAuthFile)?;
        let mut root = file
            .as_object()
            .cloned()
            .ok_or(OAuthError::InvalidAuthFile)?;
        let expiry = SystemTime::now()
            + Duration::from_secs(token_response.expires_in.unwrap_or(604_800).max(0) as u64);
        merge_refresh(
            &mut root,
            &session.root_key,
            &access_token,
            token_response.refresh_token.as_deref(),
            expiry,
        )
        .ok_or(OAuthError::InvalidAuthFile)?;
        let encoded = serde_json::to_vec_pretty(&Value::Object(root))
            .map_err(|_| OAuthError::InvalidResponse)?;
        if !atomic_write_restricted(&encoded, &self.path) {
            return Err(OAuthError::RefreshFailed(
                "Auth file could not be updated safely".into(),
            ));
        }
        Ok(access_token)
    }
}

impl Default for GrokOAuthStore {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn auth_json(root_key: &str, entry: Value) -> Value {
        json!({ root_key: entry })
    }

    #[test]
    fn parses_xai_entry_case_insensitively() {
        let json = auth_json(
            "OAuth:Auth.X.AI",
            json!({
                "key": "tok-1",
                "refresh_token": "rt-1",
                "oidc_issuer": "https://auth.x.ai",
                "oidc_client_id": "client-1",
                "expires_at": "2999-01-01T00:00:00Z"
            }),
        );
        let (session, _) = Session::from_json(&json).expect("entry");
        assert_eq!(session.access_token.as_deref(), Some("tok-1"));
        assert_eq!(session.issuer.as_deref(), Some("https://auth.x.ai"));
    }

    #[test]
    fn ignores_unrelated_root_keys() {
        let json = auth_json("oauth:auth.other.example", json!({ "key": "x" }));
        assert!(Session::from_json(&json).is_none());
        assert!(Session::from_json(&json!("[]")).is_none());
    }

    #[test]
    fn parses_iso_with_and_without_fractional_seconds() {
        let a = parse_iso8601("2030-06-15T12:30:45Z").expect("plain");
        let b = parse_iso8601("2030-06-15T12:30:45.123Z").expect("fractional");
        assert_eq!(a, b);
        assert!(parse_iso8601("not a date").is_none());
        assert!(parse_iso8601("2030-06-15").is_none());
    }

    #[test]
    fn parses_iso_numeric_offsets_as_absolute_instants() {
        // `ISO8601DateFormatter` parity: the offset moves the instant instead
        // of being silently dropped.
        let utc = parse_iso8601("2030-06-15T10:30:45Z").expect("utc");
        assert_eq!(
            parse_iso8601("2030-06-15T12:30:45+02:00").expect("+02:00"),
            utc
        );
        assert_eq!(
            parse_iso8601("2030-06-15T05:30:45-05:00").expect("-05:00"),
            utc
        );
        assert_eq!(
            parse_iso8601("2030-06-15T13:00:45+0230").expect("+0230"),
            utc
        );
        assert_eq!(
            parse_iso8601("2030-06-15T12:30:45.500+02:00").expect("frac+offset"),
            utc
        );
        assert!(parse_iso8601("2030-06-15T12:30:45+99:00").is_none());
    }

    #[test]
    fn tz_offset_rejects_non_ascii_instead_of_panicking() {
        // Regression: a 4-byte `±HHMM` offset with a multi-byte char
        // straddling the byte-index split used to panic the parser.
        assert!(parse_iso8601("2030-06-15T12:30:45+1²3").is_none());
        assert!(parse_iso8601("2030-06-15T12:30:45-0²3").is_none());
    }

    #[test]
    fn merge_refresh_preserves_siblings_and_extra_keys() {
        let mut root = json!({
            "oauth:auth.x.ai": {"key": "old", "oidc_issuer": "https://auth.x.ai"},
            "oauth:auth.other.example": {"key": "sibling"}
        })
        .as_object()
        .unwrap()
        .clone();
        let expiry = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000);
        assert!(
            merge_refresh(&mut root, "oauth:auth.x.ai", "new", Some("rt-new"), expiry).is_some()
        );
        let entry = root["oauth:auth.x.ai"].as_object().unwrap();
        assert_eq!(entry["key"], json!("new"));
        assert_eq!(entry["refresh_token"], json!("rt-new"));
        assert_eq!(entry["oidc_issuer"], json!("https://auth.x.ai"));
        assert_eq!(root["oauth:auth.other.example"]["key"], json!("sibling"));
        // An empty refresh token keeps the stored one.
        assert!(merge_refresh(&mut root, "oauth:auth.x.ai", "n2", Some(""), expiry).is_some());
        assert_eq!(root["oauth:auth.x.ai"]["refresh_token"], json!("rt-new"));
        // A vanished session entry fails rather than recreating it.
        assert!(merge_refresh(&mut root, "oauth:gone", "x", None, expiry).is_none());
    }

    #[test]
    fn state_reports_missing_and_connected() {
        let dir = tempfile::tempdir().unwrap();
        let missing = GrokOAuthStore::with_path(dir.path().join("auth.json"));
        assert_eq!(missing.state(), ConnectionState::Missing);

        let path = dir.path().join("auth.json");
        let mut file = std::fs::File::create(&path).unwrap();
        write!(
            file,
            "{}",
            serde_json::to_string(&auth_json(
                "oauth:auth.x.ai",
                json!({ "key": "tok", "expires_at": "2999-01-01T00:00:00Z" })
            ))
            .unwrap()
        )
        .unwrap();
        drop(file);
        let store = GrokOAuthStore::with_path(path);
        assert!(matches!(store.state(), ConnectionState::Connected { .. }));
    }

    #[test]
    fn state_reports_expired_and_invalid() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("auth.json");
        std::fs::write(
            &path,
            serde_json::to_string(&auth_json(
                "oauth:auth.x.ai",
                json!({ "key": "tok", "expires_at": "2000-01-01T00:00:00Z" }),
            ))
            .unwrap(),
        )
        .unwrap();
        assert_eq!(
            GrokOAuthStore::with_path(path.clone()).state(),
            ConnectionState::Expired
        );
        std::fs::write(&path, "not json").unwrap();
        assert_eq!(
            GrokOAuthStore::with_path(path).state(),
            ConnectionState::Invalid
        );
    }
}
