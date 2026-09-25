//! Fixtures ported from `ProviderReadinessTests.swift`.

use paintade_pty::{
    command_for_pty, has_interactive_prompt, is_missing_provider_command_output, LaunchEvent,
    ProviderInputPermit, ProviderLaunchReadiness, ProviderPromptEvidence,
};

#[test]
fn test_codex_chrome_unlocks_after_ansi_is_stripped() {
    let output = "\u{001B}[2J\u{001B}[H╭─ OpenAI Codex ─╮\n>_ OpenAI Codex\nTip: use /fast for faster answers and /skills for more tools.\ngpt-5.6 high · ~/Documents/PaintADE\n";
    assert!(has_interactive_prompt(output));
}

#[test]
fn test_claude_permission_chrome_is_interactive_prompt() {
    let output = "Claude Code\nShift+Tab to cycle permission modes\n";
    assert!(has_interactive_prompt(output));
}

#[test]
fn test_grok_stable_build_footer_unlocks_bordered_composer() {
    let output =
        "New worktree\nComing from Codex? Resume your session\nGrok Build 1.0.0 [stable]\n";
    assert!(has_interactive_prompt(output));
    assert!(!has_interactive_prompt(
        "The Grok build is stable in this example."
    ));
}

#[test]
fn test_missing_provider_output_recognizes_zsh_and_sh_forms() {
    assert!(is_missing_provider_command_output(
        "zsh: command not found: agy",
        "agy"
    ));
    assert!(is_missing_provider_command_output(
        "sh: exec: agy: not found",
        "agy"
    ));
    assert!(is_missing_provider_command_output(
        "bash: agy: No such file or directory",
        "agy"
    ));
    assert!(!is_missing_provider_command_output(
        "The provider explains that agy was not found in the workspace.",
        "agy"
    ));
}

#[test]
fn test_open_code_requires_both_input_chrome_pieces() {
    assert!(!has_interactive_prompt("The guide says to ask anything…"));
    assert!(!has_interactive_prompt("> ask anything..."));
    assert!(!has_interactive_prompt("ask anything..."));
    assert!(has_interactive_prompt(
        "ask anything...\nTab agents · Ctrl+P commands"
    ));
}

#[test]
fn test_open_code_cursor_addressed_chrome_unlocks_prompt() {
    let output = "\u{001B}[13;7HAsk anything... \"Fix a TODO in the codebase\"\n\u{001B}[17;4Htab \u{001B}[17;8Hagents\u{001B}[17;16Hctrl+p \u{001B}[17;23Hcommands";
    assert!(has_interactive_prompt(output));
}

#[test]
fn test_qwen_composer_chrome_unlocks_prompt() {
    let output = "\u{001B}[2J│ >_ Qwen Code (v0.21.4) │\n*   Type your message or @path/to/file\n";
    assert!(has_interactive_prompt(output));
}

#[test]
fn test_antigravity_gemini_composer_chrome_unlocks_prompt() {
    let output = "Antigravity CLI 1.1.12\nstierlennox@gmail.com (Antigravity Starter Quota)\nGemini 3.6 Flash (High)\n>\n";
    assert!(has_interactive_prompt(output));
}

#[test]
fn test_devin_idle_hint_chrome_unlocks_prompt() {
    // The REPL's persistent input placeholder and the rotating hint lines
    // below it are Devin-specific — any of them is enough on its own.
    for output in [
        "Devin CLI 3000.11.3\nType @ to mention files and add them as context\n",
        "Devin CLI\nSee all keyboard shortcuts: /shortcuts\nAlt+Enter for multiline prompts\n",
        "Use Shift+Tab to cycle permission modes, and /plan and /ask to switch profiles\n",
        "Run in Devin Cloud: /cloud\n",
        "Type while the agent works to queue messages; press Enter on an empty input to send them now\n",
        "Looking for plan mode? /plan\n",
    ] {
        assert!(has_interactive_prompt(output), "{output:?}");
    }
}

#[test]
fn test_devin_login_picker_is_not_a_prompt() {
    // Observed on an unauthenticated machine: `devin` opens a login picker.
    // Delivering a task there would navigate the menu — never send text.
    let picker = "Devin CLI 3000.11.3\nHow would you like to log in?\n\
        ❭ 1 Log in with browser\n  2 Paste a token manually\n\
        \x20 3 Log in with Windsurf for Enterprise\n\n\
        ↑↓ select · ↵ confirm · esc cancel\n";
    assert!(!has_interactive_prompt(picker));
    // After an interactive login the picker text lingers in the evidence
    // tail while the REPL already prints hints — readiness must still fire.
    assert!(has_interactive_prompt(
        "How would you like to log in?\n❭ 1 Log in with browser\n\
         Devin CLI 3000.11.3\nSee all keyboard shortcuts: /shortcuts\n"
    ));
}

#[test]
fn test_prompt_evidence_combines_chunks_and_permit_is_consumable() {
    let mut evidence = ProviderPromptEvidence::default();
    assert!(!evidence.observe("ask anything..."));
    assert!(evidence.observe("\nTab agents · Ctrl+P commands"));

    let mut permit = ProviderInputPermit::default();
    assert!(permit.observe_prompt());
    assert!(!permit.observe_prompt());
    assert!(permit.consume());
    assert!(!permit.consume());
}

#[test]
fn test_provider_launch_waits_for_provider_prompt_after_command_echo() {
    let mut readiness = ProviderLaunchReadiness::new();
    readiness.configure(Some("codex"));
    assert_eq!(
        readiness.received_output(""),
        LaunchEvent::SendProviderCommand
    );

    readiness.provider_command_did_send();
    assert_eq!(
        readiness.received_output("codex\r\nprovider booting\r\n"),
        LaunchEvent::None
    );
    assert_eq!(
        readiness.received_output(
            "Tip: use /skills for more tools.\r\ngpt-5.6 high · ~/Documents/PaintADE"
        ),
        LaunchEvent::Ready
    );
}

#[test]
fn test_provider_handoff_replaces_bootstrap_shell_with_exec() {
    #[cfg(unix)]
    assert_eq!(
        command_for_pty(Some("codex --help")),
        Some("exec codex --help".to_string())
    );
    // Windows ConPTY roots the provider directly — no bootstrap shell exists,
    // so the command passes through unchanged (see command.rs cfg gate).
    #[cfg(windows)]
    assert_eq!(
        command_for_pty(Some("codex --help")),
        Some("codex --help".to_string())
    );
    assert_eq!(command_for_pty(None), None);
    assert_eq!(command_for_pty(Some("  ")), Some("  ".to_string()));
}

#[test]
fn waiting_for_shell_any_output_sends_exec() {
    let mut readiness = ProviderLaunchReadiness::new();
    readiness.configure(Some("grok"));
    assert_eq!(
        readiness.received_output("bootstrap noise"),
        LaunchEvent::SendProviderCommand
    );
    assert_eq!(
        readiness.received_output("more"),
        LaunchEvent::None,
        "output while waiting to send is ignored"
    );
}

#[test]
fn prelaunched_provider_reaches_ready_without_send_phase() {
    // Windows ConPTY roots the provider directly — there is no `exec` line to
    // send, so `provider_command_prelaunched` skips the send phase. Without
    // it the machine would park in `WaitingToSendProvider` forever and the
    // launch timeout would kill every provider card.
    let mut readiness = ProviderLaunchReadiness::new();
    readiness.configure(Some("codex -c model=x"));
    readiness.provider_command_prelaunched();
    assert_eq!(
        readiness.received_output("loading workspace trust…\r\n"),
        LaunchEvent::None,
        "no SendProviderCommand event on a direct spawn"
    );
    assert_eq!(
        readiness.received_output("gpt-5.6 high · ~/Documents/PaintADE"),
        LaunchEvent::Ready
    );
    assert!(readiness.is_ready());
}

#[test]
fn prelaunched_is_a_noop_for_plain_shells() {
    // Plain terminals have no provider to wait for — the prelaunch shortcut
    // must not keep them out of `Ready`.
    let mut readiness = ProviderLaunchReadiness::new();
    readiness.configure(None);
    readiness.provider_command_prelaunched();
    assert_eq!(readiness.received_output("zsh prompt"), LaunchEvent::Ready);
}

#[test]
fn whitespace_command_behaves_like_a_plain_shell() {
    // A whitespace-only command must not wait for provider chrome — and must
    // not leave the card in STARTING without a timeout.
    let mut readiness = ProviderLaunchReadiness::new();
    readiness.configure(Some("   "));
    assert_eq!(readiness.received_output("prompt"), LaunchEvent::Ready);
}
