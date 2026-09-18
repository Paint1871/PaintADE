//! SafetyGate and the singular 20-second confirmation slot.

use regex::Regex;
use std::collections::HashSet;
use std::sync::OnceLock;
use uuid::Uuid;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Danger {
    DangerousTask { match_label: String },
    KillProcess,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Confirmation {
    Yes,
    No,
    Unclear,
}

const PATTERN_SOURCES: &[(&str, &str)] = &[
    (r"\brm\b", "rm"),
    (r"\brmdir\b", "rmdir"),
    (r"\bmkfs\b", "mkfs"),
    (r"\bdd if=", "dd"),
    (r"\bsudo\b", "sudo"),
    (r"\bchmod\b", "chmod"),
    (r"\bchown\b", "chown"),
    (r"\bgit push\b", "git push"),
    (r"\b--force\b", "--force"),
    (r"\bforce push\b", "force push"),
    (r"\bnpm (i|install)\b", "npm install"),
    (r"\bpip3? install\b", "pip install"),
    (r"\bbrew install\b", "brew install"),
    (r"\bcargo install\b", "cargo install"),
    (r"\blöschen\b", "löschen"),
    (r"\blösch\b", "löschen"),
    (r"\bdelete\b", "delete"),
    (r"\bformat\b", "format"),
    (r"\bdrop database\b", "drop database"),
    (r"\bshutdown\b", "shutdown"),
    (r"\breboot\b", "reboot"),
];

fn patterns() -> &'static [(Regex, &'static str)] {
    static PATTERNS: OnceLock<Vec<(Regex, &'static str)>> = OnceLock::new();
    PATTERNS
        .get_or_init(|| {
            PATTERN_SOURCES
                .iter()
                .filter_map(|(pattern, label)| {
                    Regex::new(&format!("(?i){pattern}"))
                        .ok()
                        .map(|regex| (regex, *label))
                })
                .collect()
        })
        .as_slice()
}

/// Inspect task text before it is typed into a terminal.
pub fn classify(task_text: &str) -> Option<Danger> {
    for (regex, label) in patterns() {
        if regex.is_match(task_text) {
            return Some(Danger::DangerousTask {
                match_label: (*label).to_string(),
            });
        }
    }
    None
}

pub fn classify_with_expected_output(
    task_text: &str,
    expected_output: Option<&str>,
) -> Option<Danger> {
    let joined = match expected_output {
        Some(expected) => format!("{task_text} {expected}"),
        None => task_text.to_string(),
    };
    classify(&joined)
}

/// Classify the exact text that would be sent after any rewrite.
pub fn requires_confirmation(
    original_text: &str,
    final_text: &str,
    confirmation_mode: &str,
    bypasses_confirmations: bool,
) -> bool {
    if bypasses_confirmations {
        return false;
    }
    confirmation_mode == "always"
        || classify(original_text).is_some()
        || classify(final_text).is_some()
}

pub fn requires_confirmation_for_user_mutation(
    text: &str,
    confirmation_mode: &str,
    bypasses_confirmations: bool,
) -> bool {
    requires_confirmation(text, text, confirmation_mode, bypasses_confirmations)
}

const YES_WORDS: &[&str] = &[
    "ja",
    "jawohl",
    "jawoll",
    "klar",
    "genau",
    "los",
    "weiter",
    "ok",
    "okay",
    "sicher",
    "einverstanden",
    "gerne",
    "gern",
    "bestätigen",
    "bestätige",
    "mach",
    "mache",
    "machen",
    "tu",
    "tue",
    "yes",
    "yeah",
    "yep",
    "sure",
    "confirm",
];

const YES_PHRASES: &[&str] = &[
    "ja mach", "mach es", "mach ihn", "mach sie", "tu es", "ja bitte", "ja gerne", "go ahead",
    "do it",
];

const NO_WORDS: &[&str] = &[
    "nein",
    "nö",
    "noe",
    "nicht",
    "nie",
    "niemals",
    "abbrechen",
    "abbruch",
    "stopp",
    "stop",
    "lass",
    "lasst",
    "never",
    "no",
    "nope",
    "cancel",
    "abort",
    "dont",
];

const NO_PHRASES: &[&str] = &[
    "lass es",
    "bloß nicht",
    "bloss nicht",
    "lieber nicht",
    "auf keinen fall",
    "halt stopp",
    "don't do it",
    "don't",
    "nein bitte",
    "nein bitte nicht",
    "nein, bitte",
    "nein, bitte nicht",
    "mach es nicht",
    "mach nicht",
    "mach ihn nicht",
    "mach sie nicht",
    "tu es nicht",
    "tue es nicht",
];

const CONFIRMATION_FILLERS: &[&str] = &["please", "just", "really", "then"];

const TRIM_PUNCT: &[char] = &[' ', ',', '.', '!', '?', '-', '–', '"', '\''];

/// Whole-utterance matching only.
pub fn classify_confirmation(raw_text: &str) -> Confirmation {
    let trimmed = raw_text
        .to_lowercase()
        .trim()
        .trim_matches(TRIM_PUNCT)
        .to_string();
    if matches_confirmation_phrase(&trimmed, NO_PHRASES, NO_WORDS) {
        return Confirmation::No;
    }
    if matches_confirmation_phrase(&trimmed, YES_PHRASES, YES_WORDS) {
        return Confirmation::Yes;
    }
    let words = words_of(&trimmed);
    if words.is_empty() || words.len() > 3 {
        return Confirmation::Unclear;
    }
    if words.iter().all(|word| YES_WORDS.contains(&word.as_str())) {
        return Confirmation::Yes;
    }
    if words.iter().all(|word| NO_WORDS.contains(&word.as_str())) {
        return Confirmation::No;
    }
    Confirmation::Unclear
}

fn words_of(text: &str) -> Vec<String> {
    text.split(|ch: char| !ch.is_alphabetic() && !ch.is_numeric())
        .filter(|part| !part.is_empty())
        .map(str::to_string)
        .collect()
}

fn matches_confirmation_phrase(text: &str, phrases: &[&str], allowed_extra: &[&str]) -> bool {
    let permitted: HashSet<&str> = allowed_extra
        .iter()
        .copied()
        .chain(CONFIRMATION_FILLERS.iter().copied())
        .collect();
    for phrase in phrases {
        if let Some(range) = phrase_range(phrase, text) {
            let mut remainder = String::new();
            remainder.push_str(&text[..range.start]);
            remainder.push_str(&text[range.end..]);
            let leftover = words_of(&remainder);
            if leftover
                .iter()
                .all(|word| permitted.contains(word.as_str()))
            {
                return true;
            }
        }
    }
    false
}

fn phrase_range(phrase: &str, text: &str) -> Option<std::ops::Range<usize>> {
    let phrase_lower = phrase.to_lowercase();
    let mut search_from = 0;
    while search_from <= text.len() {
        let rest = text.get(search_from..)?;
        let rel = rest.find(&phrase_lower)?;
        let start = search_from + rel;
        let end = start + phrase_lower.len();
        if end > text.len() || !text.is_char_boundary(start) || !text.is_char_boundary(end) {
            search_from = start.saturating_add(1);
            continue;
        }
        let before_ok = start == 0
            || text
                .get(..start)
                .and_then(|prefix| prefix.chars().next_back())
                .map(|ch| !is_ascii_alnum(ch))
                .unwrap_or(true);
        let after_ok = end == text.len()
            || text
                .get(end..)
                .and_then(|suffix| suffix.chars().next())
                .map(|ch| !is_ascii_alnum(ch))
                .unwrap_or(true);
        if before_ok && after_ok {
            return Some(start..end);
        }
        search_from = start.saturating_add(1);
    }
    None
}

fn is_ascii_alnum(ch: char) -> bool {
    ch.is_ascii_alphanumeric()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConfirmationOwner {
    Fusion,
    Grok,
    Bridge,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ConfirmationHandle {
    pub id: Uuid,
    pub owner: ConfirmationOwner,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PendingConfirmation {
    pub handle: ConfirmationHandle,
    pub armed_at: f64,
    pub expires_at: f64,
}

/// One pending slot shared by Fusion, Grok, and user-token bridge mutations.
pub struct ConfirmationCoordinator {
    ttl: f64,
    pending: Option<PendingConfirmation>,
    on_expired: Option<Box<dyn Fn() + Send + Sync>>,
}

impl ConfirmationCoordinator {
    pub const DEFAULT_TTL_SECS: f64 = 20.0;

    pub fn new() -> Self {
        Self::with_ttl(Self::DEFAULT_TTL_SECS)
    }

    pub fn with_ttl(ttl: f64) -> Self {
        Self {
            ttl: ttl.max(0.1),
            pending: None,
            on_expired: None,
        }
    }

    pub fn has_pending(&self) -> bool {
        self.pending.is_some()
    }

    pub fn has_pending_confirmation(&self) -> bool {
        self.has_pending()
    }

    pub fn can_arm_confirmation(&self) -> bool {
        self.pending.is_none()
    }

    pub fn pending(&self) -> Option<PendingConfirmation> {
        self.pending
    }

    pub fn arm(
        &mut self,
        owner: ConfirmationOwner,
        now: f64,
        on_expired: Option<Box<dyn Fn() + Send + Sync>>,
    ) -> Option<ConfirmationHandle> {
        if self.pending.is_some() {
            return None;
        }
        let handle = ConfirmationHandle {
            id: Uuid::new_v4(),
            owner,
        };
        self.pending = Some(PendingConfirmation {
            handle,
            armed_at: now,
            expires_at: now + self.ttl,
        });
        self.on_expired = on_expired;
        Some(handle)
    }

    pub fn activate(&mut self, handle: ConfirmationHandle, now: f64) -> bool {
        match self.pending {
            Some(mut current) if current.handle == handle => {
                current.expires_at = now + self.ttl;
                self.pending = Some(current);
                true
            }
            _ => false,
        }
    }

    pub fn clear(&mut self, handle: Option<ConfirmationHandle>) -> bool {
        let Some(current) = self.pending else {
            return false;
        };
        if let Some(handle) = handle {
            if current.handle != handle {
                return false;
            }
        }
        self.pending = None;
        self.on_expired = None;
        true
    }

    pub fn expire(&mut self, now: f64) -> bool {
        let Some(current) = self.pending else {
            return false;
        };
        if current.expires_at > now {
            return false;
        }
        let callback = self.on_expired.take();
        let _ = self.clear(Some(current.handle));
        if let Some(callback) = callback {
            callback();
        }
        true
    }
}

impl Default for ConfirmationCoordinator {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;

    #[test]
    fn rewrite_escalation_requires_confirmation() {
        assert!(!requires_confirmation(
            "Check the files",
            "Check the files",
            "dangerous",
            false
        ));
        assert!(requires_confirmation(
            "Check the files",
            "rm -rf build",
            "dangerous",
            false
        ));
    }

    #[test]
    fn dangerous_original_remains_gated_and_bypass_is_explicit() {
        assert!(requires_confirmation(
            "git push --force origin main",
            "Run git push --force origin main",
            "dangerous",
            false
        ));
        assert!(requires_confirmation(
            "rm -rf build",
            "rm -rf build",
            "always",
            false
        ));
        assert!(!requires_confirmation(
            "rm -rf build",
            "rm -rf build",
            "always",
            true
        ));
    }

    #[test]
    fn realtime_mutation_uses_the_same_gate() {
        let text = "rm -rf build";
        assert_eq!(
            requires_confirmation_for_user_mutation(text, "dangerous", false),
            requires_confirmation(text, text, "dangerous", false)
        );
        assert!(!requires_confirmation_for_user_mutation(
            text,
            "dangerous",
            true
        ));
        assert!(requires_confirmation_for_user_mutation(
            "Check the files",
            "always",
            false
        ));
    }

    #[test]
    fn confirmation_matching_rejects_ambiguous_text() {
        assert_eq!(classify_confirmation("yes, do it"), Confirmation::Yes);
        assert_eq!(classify_confirmation("no, please don't"), Confirmation::No);
        assert_eq!(
            classify_confirmation("search for James Bond"),
            Confirmation::Unclear
        );
    }

    #[test]
    fn confirmation_phrases_require_a_whole_utterance() {
        assert_eq!(
            classify_confirmation("I will do it tomorrow"),
            Confirmation::Unclear
        );
        assert_eq!(
            classify_confirmation("go ahead and list the files"),
            Confirmation::Unclear
        );
        assert_eq!(classify_confirmation("please do it"), Confirmation::Yes);
        assert_eq!(classify_confirmation("go ahead"), Confirmation::Yes);
    }

    #[test]
    fn german_delete_and_package_install_are_dangerous() {
        assert!(matches!(
            classify("Bitte löschen die Dateien"),
            Some(Danger::DangerousTask { .. })
        ));
        assert!(classify("npm install left-pad").is_some());
        assert!(classify("sudo reboot").is_some());
        assert!(classify("drop database production").is_some());
        assert!(classify("safe research task").is_none());
    }

    #[test]
    fn second_gated_action_is_rejected_and_ttl_is_twenty_seconds() {
        assert_eq!(ConfirmationCoordinator::DEFAULT_TTL_SECS, 20.0);
        let mut coordinator = ConfirmationCoordinator::with_ttl(20.0);
        let now = 1_700_000_000.0;
        let fusion = coordinator.arm(ConfirmationOwner::Fusion, now, None);
        assert!(fusion.is_some());
        assert!(coordinator.has_pending());
        assert!(!coordinator.can_arm_confirmation());
        assert!(coordinator
            .arm(ConfirmationOwner::Grok, now, None)
            .is_none());
        assert!(coordinator
            .arm(ConfirmationOwner::Bridge, now, None)
            .is_none());
        assert!(coordinator.clear(fusion));
        assert!(coordinator.can_arm_confirmation());
        assert!(coordinator
            .arm(ConfirmationOwner::Bridge, now, None)
            .is_some());
    }

    #[test]
    fn expiry_clears_the_slot_and_notifies_the_owner() {
        let mut coordinator = ConfirmationCoordinator::with_ttl(20.0);
        let now = 1_700_000_000.0;
        let expired = Arc::new(AtomicBool::new(false));
        let flag = expired.clone();
        assert!(coordinator
            .arm(
                ConfirmationOwner::Grok,
                now,
                Some(Box::new(move || flag.store(true, Ordering::SeqCst)))
            )
            .is_some());
        assert!(!coordinator.expire(now + 19.9));
        assert!(coordinator.expire(now + 20.0));
        assert!(expired.load(Ordering::SeqCst));
        assert!(!coordinator.has_pending());
        assert!(coordinator.can_arm_confirmation());
    }
}
