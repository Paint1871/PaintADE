//! Port of `ProviderLaunchReadiness` / prompt evidence / input permit.

use std::sync::OnceLock;

use regex::Regex;

/// Events produced while feeding PTY output through the launch state machine.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LaunchEvent {
    None,
    SendProviderCommand,
    Ready,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
    Unconfigured,
    WaitingForShell,
    WaitingToSendProvider,
    WaitingForProviderOutput,
    Ready,
}

/// Pure launch gate for a PTY-backed provider. A shell prompt only proves the
/// shell is alive; queued work may flow only after the provider itself has
/// produced interactive chrome.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderLaunchReadiness {
    state: State,
    needs_provider: bool,
    provider_command: String,
    post_command_buffer: String,
    observed_command_echo: bool,
}

impl Default for ProviderLaunchReadiness {
    fn default() -> Self {
        Self {
            state: State::Unconfigured,
            needs_provider: false,
            provider_command: String::new(),
            post_command_buffer: String::new(),
            observed_command_echo: false,
        }
    }
}

impl ProviderLaunchReadiness {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn configure(&mut self, command: Option<&str>) {
        self.needs_provider = command
            .map(|value| !value.trim().is_empty())
            .unwrap_or(false);
        self.provider_command = visible_text(command.unwrap_or("")).trim().to_string();
        self.post_command_buffer.clear();
        self.observed_command_echo = false;
        self.state = State::WaitingForShell;
    }

    /// Any output, including an empty decode, advances `waitingForShell`.
    pub fn received_output(&mut self, raw_output: &str) -> LaunchEvent {
        match self.state {
            State::WaitingForShell => {
                if self.needs_provider {
                    self.state = State::WaitingToSendProvider;
                    LaunchEvent::SendProviderCommand
                } else {
                    self.state = State::Ready;
                    LaunchEvent::Ready
                }
            }
            State::WaitingForProviderOutput => {
                let output = visible_text(raw_output);
                if output.is_empty() {
                    return LaunchEvent::None;
                }
                self.post_command_buffer.push_str(&output);
                truncate_tail(&mut self.post_command_buffer, 4096);
                if !self.observed_command_echo && !self.provider_command.is_empty() {
                    if let Some(index) =
                        find_ignore_ascii_case(&self.post_command_buffer, &self.provider_command)
                    {
                        self.observed_command_echo = true;
                        // `to_lowercase` can shift byte offsets for non-ASCII
                        // text, so `end` is only a valid cut when it lands on
                        // a real char boundary; otherwise drop the tail.
                        let end = index + self.provider_command.len();
                        if end <= self.post_command_buffer.len()
                            && self.post_command_buffer.is_char_boundary(end)
                        {
                            self.post_command_buffer = self.post_command_buffer[end..].to_string();
                        } else {
                            self.post_command_buffer.clear();
                        }
                    }
                }
                if has_interactive_prompt(&self.post_command_buffer) {
                    self.state = State::Ready;
                    LaunchEvent::Ready
                } else {
                    LaunchEvent::None
                }
            }
            State::Unconfigured | State::WaitingToSendProvider | State::Ready => LaunchEvent::None,
        }
    }

    pub fn provider_command_did_send(&mut self) {
        if self.state != State::WaitingToSendProvider {
            return;
        }
        self.state = State::WaitingForProviderOutput;
        self.post_command_buffer.clear();
        self.observed_command_echo = false;
    }

    /// Direct provider roots (Windows ConPTY) spawn the provider itself as
    /// the PTY root — there is no shell handoff and no `exec` line to send.
    /// Skips the send phase so the first provider output can satisfy
    /// readiness; without this the machine parks in `WaitingToSendProvider`
    /// forever and the launch timeout kills the card.
    pub fn provider_command_prelaunched(&mut self) {
        if self.state != State::WaitingForShell || !self.needs_provider {
            return;
        }
        self.state = State::WaitingForProviderOutput;
        self.post_command_buffer.clear();
        self.observed_command_echo = false;
    }

    pub fn is_ready(&self) -> bool {
        self.state == State::Ready
    }
}

fn ansi_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    // CSI, OSC, and keypad-mode sequences — TerminalRecorder.stripANSI parity.
    RE.get_or_init(|| {
        Regex::new("\u{001b}\\[[0-?]*[ -/]*[@-~]|\u{001b}\\][^\u{0007}\u{001b}]*(\u{0007}|\u{001b}\\\\)|\u{001b}[=>]")
            .expect("ansi regex")
    })
}

fn whitespace_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\s+").expect("whitespace regex"))
}

fn generic_prompt_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?m)(^|[\r\n])\s*(?:>|›|❯)\s*$").expect("generic prompt regex"))
}

fn visible_text(raw: &str) -> String {
    ansi_re().replace_all(raw, "").into_owned()
}

fn compact_visible_text(raw: &str) -> String {
    let stripped = visible_text(raw).replace(['\u{0008}', '\u{0007}'], "");
    whitespace_re()
        .replace_all(&stripped, " ")
        .trim()
        .to_lowercase()
}

fn recent_lines(lower: &str) -> Vec<String> {
    let mut lines: Vec<String> = lower
        .split(['\n', '\r', '\u{2028}', '\u{2029}'])
        .map(|line| line.trim().to_string())
        .filter(|line| !line.is_empty())
        .collect();
    if lines.len() > 10 {
        lines = lines.split_off(lines.len() - 10);
    }
    lines
}

fn find_ignore_ascii_case(haystack: &str, needle: &str) -> Option<usize> {
    if needle.is_empty() {
        return Some(0);
    }
    haystack
        .to_lowercase()
        .find(&needle.to_lowercase())
        .and_then(|lower_index| {
            haystack
                .get(lower_index..)
                .map(|_| lower_index)
                .filter(|_| haystack.is_char_boundary(lower_index))
        })
}

/// Deliberately conservative prompt detector shared by launch and later task
/// delivery. A provider is allowed exactly one automatic input per observed
/// prompt; arbitrary banner/prose output must never unlock it.
pub fn has_interactive_prompt(output: &str) -> bool {
    let lower = visible_text(output).to_lowercase();
    let compact = compact_visible_text(output);
    let recent = recent_lines(&lower);

    if recent.iter().any(|line| {
        line.starts_with("? for shortcuts")
            || line.starts_with("shift+tab:mode")
            || line.ends_with("ctrl+x:shortcuts")
    }) {
        return true;
    }

    if recent.iter().any(|line| {
        line.starts_with("use /skills")
            || (line.starts_with("tip:") && (line.contains("/fast") || line.contains("/skills")))
            || (line.starts_with("gpt-")
                && (line.contains(" high")
                    || line.contains("xhigh")
                    || line.contains(" medium")
                    || line.contains(" low"))
                && (line.contains('·') || line.contains("~/") || line.contains("/documents/")))
            || line.contains("openai codex")
            || (line.starts_with("permissions:")
                && (line.contains("yolo") || line.contains("mode")))
    }) {
        return true;
    }

    if recent.iter().any(|line| {
        line.starts_with("bypass permissions")
            || line.starts_with("shift+tab to cycle")
            || (line.contains("shift+tab to cycle") && line.contains("permissions"))
    }) {
        return true;
    }

    if recent
        .iter()
        .any(|line| line.contains("grok build") && line.contains("[stable]"))
    {
        return true;
    }

    let qwen_input = compact.contains("type your message or @path/to/file")
        && (compact.contains("qwen code")
            || compact.contains("qwen3.")
            || compact.contains("shift + tab to cycle"));
    if qwen_input {
        return true;
    }

    let open_code_input = (compact.contains("ask anything...")
        || compact.contains("ask anything…"))
        && compact.contains("tab agents")
        && compact.contains("ctrl+p")
        && compact.contains("commands");
    if open_code_input {
        return true;
    }

    let antigravity_input =
        compact.contains("antigravity cli") && compact.contains("gemini") && compact.contains('>');
    if antigravity_input {
        return true;
    }

    // Devin CLI idle chrome: the persistent input placeholder plus the
    // rotating hint lines the REPL draws beneath it. These phrasings are
    // Devin-specific and only ever emitted by the authenticated REPL — the
    // pre-login picker ("Log in with browser", a `❭` picker cursor) prints
    // none of them, so a task typed there can never navigate the login menu
    // instead of reaching an agent. Picker text still sitting in the
    // evidence tail after a completed login does not veto readiness.
    let devin_hint = compact.contains("type @ to mention files")
        || compact.contains("see all keyboard shortcuts: /shortcuts")
        || compact.contains("run in devin cloud: /cloud")
        || compact.contains("alt+enter for multiline prompts")
        || compact.contains("use shift+tab to cycle permission modes")
        || compact.contains("type while the agent works to queue messages")
        || compact.contains("looking for plan mode? /plan")
        || compact.contains("looking for modes and permissions? /help");
    if devin_hint {
        return true;
    }

    generic_prompt_re().is_match(&lower)
}

/// Shells phrase a missing executable differently. Keep this detector narrow
/// so ordinary startup prose cannot be mistaken for a launch failure.
pub fn is_missing_provider_command_output(output: &str, command: &str) -> bool {
    let lower = visible_text(output).to_lowercase();
    let token = command
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_lowercase();
    if token.is_empty() {
        return false;
    }
    if lower.contains("command not found") && lower.contains(&token) {
        return true;
    }
    if lower.contains(&format!("{token}: not found")) {
        return true;
    }
    lower.contains("no such file or directory") && lower.contains(&token)
}

/// Bounded prompt evidence across PTY chunks. The buffer is reset after
/// every programmatic write so a stale prompt cannot re-arm the permit while
/// the provider is still rendering — `promptEvidence.reset()` parity.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ProviderPromptEvidence {
    buffer: String,
}

impl ProviderPromptEvidence {
    pub fn observe(&mut self, output: &str) -> bool {
        self.feed(output);
        self.has_prompt()
    }

    /// Accumulate output without deciding — the settle window decides when
    /// the buffered evidence is allowed to arm the input permit.
    pub fn feed(&mut self, output: &str) {
        self.buffer.push_str(output);
        truncate_tail(&mut self.buffer, 4096);
    }

    /// True when the buffered tail currently shows interactive prompt chrome.
    pub fn has_prompt(&self) -> bool {
        has_interactive_prompt(&self.buffer)
    }

    pub fn reset(&mut self) {
        self.buffer.clear();
    }
}

/// One explicit, consumable permit for programmatic terminal input.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ProviderInputPermit {
    is_available: bool,
}

impl ProviderInputPermit {
    pub fn observe_prompt(&mut self) -> bool {
        if self.is_available {
            return false;
        }
        self.is_available = true;
        true
    }

    pub fn observe_output(&mut self) -> bool {
        if !self.is_available {
            return false;
        }
        self.is_available = false;
        true
    }

    pub fn consume(&mut self) -> bool {
        if !self.is_available {
            return false;
        }
        self.is_available = false;
        true
    }

    pub fn is_available(&self) -> bool {
        self.is_available
    }
}

/// What an agent is currently doing, derived from its terminal output.
/// `TerminalRecorder.activity` parity: busy = output within 5s, waiting =
/// silent with a prompt-like last line, idle = silent without a prompt.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum AgentActivity {
    Busy,
    Waiting,
    Idle,
}

/// Rolling 4KB output tail + last-output timestamp for peer-wake policy.
#[derive(Debug, Default)]
pub struct ActivityRecorder {
    tail: String,
    last_output_at: Option<std::time::Instant>,
}

impl ActivityRecorder {
    const BUSY_WINDOW: std::time::Duration = std::time::Duration::from_secs(5);

    pub fn append(&mut self, raw: &str) {
        self.tail.push_str(raw);
        truncate_tail(&mut self.tail, 4096);
        self.last_output_at = Some(std::time::Instant::now());
    }

    /// Time since the most recent output chunk — the settle gate arms the
    /// input permit only once output has been quiet for `promptQuietPeriod`.
    pub fn last_output_elapsed(&self) -> Option<std::time::Duration> {
        self.last_output_at.map(|at| at.elapsed())
    }

    /// The last non-empty output line, ANSI-stripped and clipped to ~12 words.
    pub fn last_line(&self) -> Option<String> {
        let stripped = visible_text(&self.tail);
        let last = stripped
            .lines()
            .map(str::trim)
            .rfind(|line| !line.is_empty())?;
        let clipped: Vec<&str> = last.split(' ').filter(|w| !w.is_empty()).take(12).collect();
        let joined = clipped.join(" ");
        Some(if last.split(' ').filter(|w| !w.is_empty()).count() > 12 {
            format!("{joined} …")
        } else {
            joined
        })
    }

    pub fn activity(&self) -> AgentActivity {
        match self.last_output_at {
            None => AgentActivity::Idle,
            Some(at) if at.elapsed() < Self::BUSY_WINDOW => AgentActivity::Busy,
            Some(_) if Self::looks_like_prompt(self.last_line().as_deref()) => {
                AgentActivity::Waiting
            }
            Some(_) => AgentActivity::Idle,
        }
    }

    /// Conservative prompt detection for activity / peer-wake policy. Bare
    /// `:` and box-drawing footers alone are not treated as prompts.
    pub fn looks_like_prompt(line: Option<&str>) -> bool {
        let Some(line) = line else { return false };
        if line.is_empty() || line.chars().count() >= 80 {
            return false;
        }
        if line.contains("(Y/n)") || line.contains("(y/n)") {
            return true;
        }
        ["❯", "›", ">", "?", "Y/n", "y/n", "$", "#"]
            .iter()
            .any(|marker| line.ends_with(marker))
    }
}

/// Pure policy for peer wake force-send — `PeerWakeForcePolicy` parity. The
/// permit path is always preferred; force only runs when the provider looks
/// idle at a prompt, never during a silent thinking stretch.
pub struct PeerWakeForcePolicy;
impl PeerWakeForcePolicy {
    pub fn should_force_wake(
        has_provider_launched: bool,
        is_ready_for_input: bool,
        activity: AgentActivity,
    ) -> bool {
        if !has_provider_launched || activity == AgentActivity::Busy {
            return false;
        }
        is_ready_for_input || activity == AgentActivity::Waiting
    }
}

/// Keep at most the last `max_bytes` of `buffer`, advancing the cut to the
/// next UTF-8 code point boundary so multibyte output never panics.
pub(crate) fn truncate_tail(buffer: &mut String, max_bytes: usize) {
    if buffer.len() <= max_bytes {
        return;
    }
    let mut start = buffer.len() - max_bytes;
    while !buffer.is_char_boundary(start) {
        start += 1;
    }
    buffer.drain(..start);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn looks_like_prompt_matches_swift_markers() {
        for line in [
            "❯",
            "prompt ›",
            "anything?",
            "confirm (Y/n)",
            "ok $",
            "shell #",
        ] {
            assert!(ActivityRecorder::looks_like_prompt(Some(line)), "{line}");
        }
        for line in [
            "",
            "─".repeat(40).as_str(),
            "thinking…",
            "? for shortcuts",
            "x".repeat(81).as_str(),
        ] {
            assert!(!ActivityRecorder::looks_like_prompt(Some(line)), "{line}");
        }
        assert!(!ActivityRecorder::looks_like_prompt(None));
    }

    #[test]
    fn activity_busy_within_five_seconds() {
        let mut recorder = ActivityRecorder::default();
        assert_eq!(recorder.activity(), AgentActivity::Idle);
        recorder.append("provider output\n❯ ");
        assert_eq!(recorder.activity(), AgentActivity::Busy);
    }

    #[test]
    fn force_wake_needs_launch_and_no_busy_activity() {
        use AgentActivity::*;
        use PeerWakeForcePolicy as P;
        assert!(!P::should_force_wake(false, true, Idle));
        assert!(!P::should_force_wake(true, true, Busy));
        assert!(P::should_force_wake(true, true, Idle));
        assert!(P::should_force_wake(true, false, Waiting));
        // Idle silence alone is not enough — long model thinking looks idle.
        assert!(!P::should_force_wake(true, false, Idle));
    }

    #[test]
    fn truncate_tail_never_splits_multibyte_chars() {
        // 900 bytes of '─' (3 bytes each) + 301 'x': the 600-byte cut lands
        // at byte 601, inside a '─' code point, and must advance to 603.
        let mut s = "─".repeat(300) + &"x".repeat(301);
        assert_eq!(s.len(), 1201);
        truncate_tail(&mut s, 600);
        assert_eq!(s.len(), 598);
        assert!(s.ends_with('x'));
        assert!(s.chars().all(|c| c == 'x' || c == '─'));
    }

    #[test]
    fn truncate_tail_leaves_short_buffers_untouched() {
        let mut s = String::from("hello ─ world");
        truncate_tail(&mut s, 4096);
        assert_eq!(s, "hello ─ world");
    }

    #[test]
    fn prompt_evidence_accepts_box_drawing_output() {
        let mut evidence = ProviderPromptEvidence::default();
        let chunk = "─".repeat(5000);
        assert!(!evidence.observe(&chunk));
    }
}
