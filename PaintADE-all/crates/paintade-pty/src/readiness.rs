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

/// Provider startup/picker chrome that programmatic input must never touch.
/// A task body typed at a menu is swallowed, and a stray Return activates
/// whichever option is focused — observed live: a wake notice's CR confirmed
/// Devin's "Yes, trust" picker on a fresh workspace (and "No, exit" would
/// have ended the provider). Codex paints the same class of dialog with the
/// REPL banner still above it, so this veto must run before the anchors.
pub fn has_blocking_dialog(raw: &str) -> bool {
    let lower = visible_text(raw).to_lowercase();
    let recent = recent_lines(&lower);
    // The veto only looks at the last two lines — picker footers live at the
    // bottom of the screen, and menu text that scrolled up (a picker the user
    // already answered while REPL chrome printed below) must not block
    // readiness forever.
    let Some(tail_end) = recent.len().checked_sub(2).map(|i| &recent[i..]) else {
        return false;
    };
    tail_end.iter().any(|line| {
        line.contains("(y/n")
            || line.contains("y/n)")
            || line.contains("↵ confirm")
            || line.contains("↵ to choose")
            || line.contains("enter continue")
            || (line.contains("esc")
                && (line.contains("quit") || line.contains("back") || line.contains("cancel")))
    })
}

/// Deliberately conservative prompt detector shared by launch and later task
/// delivery. A provider is allowed exactly one automatic input per observed
/// prompt; arbitrary banner/prose output must never unlock it.
pub fn has_interactive_prompt(output: &str) -> bool {
    if has_blocking_dialog(output) {
        return false;
    }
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
        || compact.contains("looking for modes and permissions? /help")
        // The idle composer placeholder and the busy input line are drawn on
        // every frame — the rotating hints alone leave readiness gaps while
        // a non-anchored hint ("Press opt+m …") is on screen. Devin accepts
        // composer input while working (its queue hint says so), so the busy
        // footer is a legitimate input surface, not a busy veto.
        || compact.contains("ask devin to build features")
        || compact.contains("guide devin while it works");
    if devin_hint {
        return true;
    }

    generic_prompt_re().is_match(&lower)
}

/// Result of checking the output tail after a programmatic write.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SubmitProbe {
    /// Provider busy chrome appeared, or the composer frame is simply gone —
    /// the Return was consumed.
    Submitted,
    /// The interactive composer is still on screen without any working
    /// indicator — the text was typed but the Return never landed.
    ComposerVisible,
    /// A trust/login/confirm dialog is up. Retrying Return there would
    /// answer the menu instead of submitting the composer.
    DialogBlocked,
}

/// Verify that a programmatic submit actually landed. Pure look at the
/// bounded output tail: busy indicators and a vanished composer count as
/// consumed; dialog chrome blocks the retry entirely. Used by the writer's
/// verify-and-retry pass — a false `ComposerVisible` only costs one extra
/// Return keypress on an already-idle input line.
pub fn probe_submission(tail: &str) -> SubmitProbe {
    if has_blocking_dialog(tail) {
        return SubmitProbe::DialogBlocked;
    }
    if tail_shows_working(tail) {
        return SubmitProbe::Submitted;
    }
    if has_interactive_prompt(tail) {
        return SubmitProbe::ComposerVisible;
    }
    SubmitProbe::Submitted
}

/// Bottom slice of a frame where the interactive composer echoes its
/// contents — roughly three terminal rows. Scrollback keeps submitted text
/// higher up, so a body match inside this window means the composer still
/// holds it while the same match outside it proves nothing.
const COMPOSER_ECHO_WINDOW: usize = 240;

/// Build the echo marker for a delivered body: the first 24
/// whitespace-normalized characters. Terminal composers hard-wrap input,
/// so whitespace must be collapsed on both sides before matching. Bodies
/// shorter than 8 normalized chars are too ambiguous to probe for.
pub fn echo_probe(body: &str) -> Option<String> {
    let squashed: String = body.split_whitespace().collect();
    let probe: String = squashed.chars().take(24).collect();
    (probe.chars().count() >= 8).then_some(probe)
}

/// True when the delivered body still echoes inside the composer region at
/// the bottom of the tail — the submit key never landed even though the
/// provider may also be drawing busy chrome (busy + still-visible input is
/// exactly the queued-but-unsubmitted state).
pub fn body_still_in_composer(tail: &str, probe: &str) -> bool {
    let visible = visible_text(tail);
    let squashed: String = visible.split_whitespace().collect();
    let region: String = squashed
        .chars()
        .rev()
        .take(COMPOSER_ECHO_WINDOW)
        .collect::<String>()
        .chars()
        .rev()
        .collect();
    region.contains(probe)
}

/// Post-submit working indicators. A lone braille cell is a spinner frame
/// (Codex and Devin animate with them); the "to interrupt" phrasing is
/// shared by Claude/Codex busy footers. Wordy markers stay narrow so task
/// echo text like "check the working tree" cannot fake a submit.
fn tail_shows_working(raw: &str) -> bool {
    let lower = visible_text(raw).to_lowercase();
    lower.contains("to interrupt")
        || lower.contains("guide devin")
        || lower.contains("thinking ·")
        || lower.contains("thinking·")
        || has_braille_spinner(&lower)
}

/// A spinner frame is a single braille cell between non-braille text. Runs
/// of braille are pixel art — Devin's startup logo stays in the tail for
/// the whole session and used to read as "working", which hid every
/// swallowed Return from the submit verifier.
fn has_braille_spinner(text: &str) -> bool {
    let is_braille = |c: char| ('\u{2800}'..='\u{28ff}').contains(&c);
    let chars: Vec<char> = text.chars().collect();
    chars.iter().enumerate().any(|(i, &c)| {
        is_braille(c)
            && !i.checked_sub(1).is_some_and(|p| is_braille(chars[p]))
            && !chars.get(i + 1).is_some_and(|&n| is_braille(n))
    })
}

/// Kitty keyboard protocol tracking from the provider's own output stream.
/// `ESC [ > flags u` pushes enhancement flags, `ESC [ < n u` pops them; the
/// last directive wins. While active, strict TUIs (observed: Devin's
/// composer) only accept Enter as `CSI 13 u` — a bare CR is ignored.
pub fn kitty_keyboard_update(active: bool, chunk: &[u8]) -> bool {
    let mut active = active;
    let mut i = 0;
    while i + 3 <= chunk.len() {
        if chunk[i] == 0x1b
            && chunk[i + 1] == b'['
            && i + 2 < chunk.len()
            && (chunk[i + 2] == b'>' || chunk[i + 2] == b'<')
        {
            let push = chunk[i + 2] == b'>';
            let mut j = i + 3;
            let mut flags: u32 = 0;
            let mut digits = false;
            while j < chunk.len() && chunk[j].is_ascii_digit() {
                flags = flags
                    .saturating_mul(10)
                    .saturating_add(u32::from(chunk[j] - b'0'));
                digits = true;
                j += 1;
            }
            if j < chunk.len() && chunk[j] == b'u' {
                // `>u` without flags pushes an empty entry — off either way.
                active = push && digits && flags != 0;
                i = j + 1;
                continue;
            }
            i = j.max(i + 3);
            continue;
        }
        i += 1;
    }
    active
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

/// The Devin TUI survives the death of its internal ACP agent child and
/// paints `✗ Agent connection lost: agent child exited: exit status: N`, but
/// no longer accepts work — the PTY process itself never exits, so the card
/// would otherwise keep reading as healthy. Returns the provider's own reason
/// line. Anchored on the error glyph so prose that merely quotes the phrase
/// (an agent discussing this very bug) is not mistaken for the fault.
pub fn provider_agent_lost_reason(output: &str) -> Option<String> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(r"(?i)[✗✘×]\s*(agent connection lost[^\r\n]*)").expect("agent lost regex")
    });
    re.captures(&visible_text(output))
        .map(|captures| captures[1].trim().to_string())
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
    /// Monotonic count of appended bytes that survive ANSI stripping — the
    /// submit verifier samples it to tell "the provider reacted to the
    /// write" (echo, response, repaint) apart from a tail that went quiet.
    /// Raw byte counts would work too, but a spinner animating only the
    /// window title (Codex emits OSC frames while idle) must not read as
    /// provider activity.
    visible_bytes: u64,
}

impl ActivityRecorder {
    const BUSY_WINDOW: std::time::Duration = std::time::Duration::from_secs(5);

    pub fn append(&mut self, raw: &str) {
        self.tail.push_str(raw);
        truncate_tail(&mut self.tail, 4096);
        self.last_output_at = Some(std::time::Instant::now());
        self.visible_bytes = self
            .visible_bytes
            .saturating_add(visible_text(raw).trim().len() as u64);
    }

    /// Total ANSI-stripped bytes observed since session start — sample
    /// before a programmatic write and again after the verify window.
    pub fn visible_bytes(&self) -> u64 {
        self.visible_bytes
    }

    /// Time since the most recent output chunk — the settle gate arms the
    /// input permit only once output has been quiet for `promptQuietPeriod`.
    pub fn last_output_elapsed(&self) -> Option<std::time::Duration> {
        self.last_output_at.map(|at| at.elapsed())
    }

    /// Snapshot of the raw output tail — the submit verifier inspects it for
    /// composer-vs-busy-vs-dialog state after writing a task body.
    pub fn tail_snapshot(&self) -> String {
        self.tail.clone()
    }

    /// Whether the output tail currently shows a trust/login/confirm picker.
    /// The peer force-wake path checks this separately from `activity()` —
    /// a `(y/n)` confirm counts as Waiting but must never see a wake body:
    /// its fixed text contains `y` and would answer the prompt.
    pub fn has_blocking_dialog(&self) -> bool {
        has_blocking_dialog(&self.tail)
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
    fn devin_agent_lost_needs_the_error_glyph() {
        let frame =
            "\x1b[31m✗ Agent connection lost: agent child exited: exit status: 0\x1b[0m\r\n";
        assert_eq!(
            provider_agent_lost_reason(frame).as_deref(),
            Some("Agent connection lost: agent child exited: exit status: 0")
        );
        assert_eq!(
            provider_agent_lost_reason("the log said Agent connection lost: agent child exited"),
            None
        );
        assert_eq!(provider_agent_lost_reason("✗ Some other error"), None);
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

    // Real frames captured from live PTY probes (ANSI stripped here the same
    // way `visible_text` would leave them).
    const DEVIN_TRUST: &str = "✱ Do you trust the authors of this directory?\n   For security, devin should not be run in directories with untrusted content.\n /private/tmp/pa-devin-probe\n ❭ 1 Yes, trust\n   2 No, exit\n ↓↑ to select · ↵ to choose · esc to quit";
    const DEVIN_LOGIN: &str = "How would you like to log in?\n❭ 1 Log in with browser\n    Recommended for most users\n  2 Paste a token manually\n    For SSH or remote sessions without browser access\n↑↓ select · ↵ confirm · esc cancel";
    const CODEX_TRUST: &str = "│ >_ OpenAI Codex (v0.157.0)\nTrust this folder? Codex can read, edit,\nand run files here, subject to your permission\nsettings.\n› 1. Trust and continue\n  2. Back to Agent Command Center\nenter continue · esc back";
    const DEVIN_IDLE: &str = "Devin CLI\n────────────────────────────────────\n❭ Ask Devin to build features, fix bugs, or work on your code\n────────────────────────────────────\nSWE-2 Max  Use Shift+Tab to cycle permission modes  Pro · 100% remaining";
    const DEVIN_BUSY: &str = "❭ echo-probe-task-42\n⡆ Thinking · 0s (esc twice to interrupt)\n────────────────────────────────────\n❭ Guide Devin while it works";
    const CODEX_IDLE: &str = "› Ask Codex to do anything\nTip: You can resume a previous conversation by running codex resume\nGPT-6-Sol medium · /private/tmp/x";
    const CODEX_BUSY: &str =
        "› probe-task-77\nAsk Codex to do anything\n• Working (0s • esc to interrupt)";

    #[test]
    fn blocking_dialog_catches_startup_pickers() {
        for frame in [DEVIN_TRUST, DEVIN_LOGIN, CODEX_TRUST] {
            assert!(has_blocking_dialog(frame), "{frame}");
            // The picker also vetoes prompt detection even though banner
            // chrome like "OpenAI Codex" is still on screen.
            assert!(!has_interactive_prompt(frame), "{frame}");
        }
    }

    #[test]
    fn dialog_veto_fades_once_picker_scrolls_out_of_recent_lines() {
        // After the user answers, the REPL repaints below the stale dialog —
        // a full composer frame pushes the picker out of the recent window.
        let repaint = (0..3).fold(String::new(), |acc, _| acc + "\n" + DEVIN_IDLE);
        let tail = format!("{DEVIN_TRUST}{repaint}");
        assert!(!has_blocking_dialog(&tail));
        assert!(has_interactive_prompt(&tail));
    }

    #[test]
    fn echo_probe_normalizes_whitespace_and_rejects_tiny_bodies() {
        assert_eq!(
            echo_probe("PaintADE: New peer message in the inbox."),
            Some("PaintADE:Newpeermessagei".to_string())
        );
        // Hard-wrapped echo still matches: whitespace is collapsed on both
        // sides before comparison.
        assert_eq!(
            echo_probe("a  b\tc\nd e f g h"),
            Some("abcdefgh".to_string())
        );
        assert_eq!(echo_probe("short"), None);
        assert_eq!(echo_probe(""), None);
    }

    #[test]
    fn body_still_in_composer_scopes_to_the_bottom_region() {
        let probe = echo_probe("PaintADE: New peer message in the inbox.").unwrap();
        // Unsubmitted: body sits in the composer at the bottom of the frame.
        let unsubmitted =
            "Devin CLI\n❭ PaintADE: New peer message\n  in the inbox.\nGuide Devin while it works";
        assert!(body_still_in_composer(unsubmitted, &probe));
        // Submitted: the same text scrolls up while working chrome and a
        // fresh composer push it out of the bottom window.
        let submitted = format!(
            "❭ PaintADE: New peer message in the inbox.\n{}\n{}",
            "  agent output line\n".repeat(20),
            DEVIN_BUSY.lines().skip(1).collect::<Vec<_>>().join("\n")
        );
        assert!(!body_still_in_composer(&submitted, &probe));
        // Busy chrome does not rescue a miss: text queued while the
        // provider works still echoes in the bottom composer.
        let queued_while_busy =
            "⡆ Thinking · 40s\n❭ PaintADE: New peer\n  message in the inbox.\nGuide Devin while it works";
        assert!(body_still_in_composer(queued_while_busy, &probe));
    }

    #[test]
    fn devin_logo_is_not_a_working_spinner() {
        // Live tail after a swallowed Return: the braille logo from startup
        // is still in the buffer, the composer and footer below it.
        let tail = "⠀⣴⣾⣶⡄⠀⠀⠀⠀\n⠀⠛⠿⠟⠻⣶⣾⣶⡄  Devin CLI\n⠀⠻⢿⠿⠃⠀⠀⠀⠀\n────────\n❭ PaintADE: New peer message in the inbox.\n────────\nSWE-2 Max  Use Shift+Tab to cycle permission modes";
        assert_eq!(probe_submission(tail), SubmitProbe::ComposerVisible);
        // A real spinner frame still counts as working.
        assert_eq!(
            probe_submission("⡆ Working on it\n❭ "),
            SubmitProbe::Submitted
        );
        assert!(has_braille_spinner("x ⠋ loading"));
        assert!(!has_braille_spinner("⣴⣾⣶"));
    }

    #[test]
    fn devin_idle_composer_and_busy_line_count_as_prompts() {
        // The persistent placeholder and the busy input line are always on
        // screen — rotating hints alone left readiness gaps.
        assert!(has_interactive_prompt(DEVIN_IDLE));
        assert!(has_interactive_prompt(DEVIN_BUSY));
    }

    #[test]
    fn probe_submission_distinguishes_states() {
        // Composer still up, no busy chrome → the Return never landed.
        let unsubmitted = format!("{DEVIN_IDLE}\n❭ a wake notice sits here");
        assert_eq!(probe_submission(&unsubmitted), SubmitProbe::ComposerVisible);
        // Busy chrome after the write → consumed.
        assert_eq!(probe_submission(DEVIN_BUSY), SubmitProbe::Submitted);
        assert_eq!(probe_submission(CODEX_BUSY), SubmitProbe::Submitted);
        // A picker vetoes the retry instead of eating a stray Return.
        assert_eq!(probe_submission(DEVIN_TRUST), SubmitProbe::DialogBlocked);
        assert_eq!(probe_submission(CODEX_TRUST), SubmitProbe::DialogBlocked);
        // Unrecognised post-submit screen counts as consumed — poking an
        // unknown frame with another Return is the riskier option.
        assert_eq!(probe_submission("some opaque text"), SubmitProbe::Submitted);
        assert_eq!(probe_submission(CODEX_IDLE), SubmitProbe::ComposerVisible);
    }

    #[test]
    fn kitty_keyboard_tracking_follows_push_and_pop() {
        // Devin pushes `>1u`, Codex `>7u` — either activates CSI-u keys.
        assert!(kitty_keyboard_update(false, b"\x1b[>1u"));
        assert!(kitty_keyboard_update(false, b"\x1b[>7u"));
        // Pop disables again; the last directive in a chunk wins.
        assert!(!kitty_keyboard_update(true, b"\x1b[<1u"));
        assert!(!kitty_keyboard_update(false, b"\x1b[>1u...\x1b[<1u"));
        assert!(kitty_keyboard_update(false, b"\x1b[<1u...\x1b[>1u"));
        // Pushing zero flags disables too; unrelated output keeps state.
        assert!(!kitty_keyboard_update(true, b"\x1b[>0u"));
        assert!(kitty_keyboard_update(true, b"plain redraw text"));
        assert!(!kitty_keyboard_update(false, b"plain redraw text"));
        // `>4;0m` is modifyOtherKeys (`m` final), not kitty — ignored.
        assert!(!kitty_keyboard_update(false, b"\x1b[>4;0m"));
        // A chunk cut mid-sequence simply doesn't match.
        assert!(!kitty_keyboard_update(false, b"\x1b[>"));
    }
}
