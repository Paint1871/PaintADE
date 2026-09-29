//! Unix spawn matrix: exec-after-output, fake provider chrome, missing CLI, tree kill.

#![cfg(unix)]

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::mpsc::RecvTimeoutError;
use std::time::{Duration, Instant};

use paintade_pty::{
    spawn, terminate_tree, FailureKind, LaunchState, ProgrammaticInput, ProgrammaticOutcome,
    PtyEvent, SpawnRequest, StatusSnapshot,
};
use tempfile::TempDir;

fn write_exec(path: &Path, body: &str) {
    fs::write(path, body).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
}

fn fake_shell(dir: &Path) -> PathBuf {
    let path = dir.join("fake-shell");
    write_exec(
        &path,
        r#"#!/bin/sh
printf 'bootstrap\n'
IFS= read -r line || exit 1
line=$(printf '%s' "$line" | tr -d '\r')
if [ -n "$PAINTADE_TEST_EXEC_LOG" ]; then
  printf '%s\n' "$line" > "$PAINTADE_TEST_EXEC_LOG"
fi
eval "$line"
"#,
    );
    path
}

fn fake_provider(dir: &Path) -> PathBuf {
    let path = dir.join("fake-provider");
    write_exec(
        &path,
        r#"#!/bin/sh
printf 'New worktree\nComing from Codex? Resume your session\nGrok Build 1.0.0 [stable]\n'
trap 'exit 0' TERM
while true; do sleep 1; done
"#,
    );
    path
}

fn recv_until<F>(
    rx: &std::sync::mpsc::Receiver<PtyEvent>,
    timeout: Duration,
    mut pred: F,
) -> Vec<PtyEvent>
where
    F: FnMut(&PtyEvent) -> bool,
{
    let deadline = Instant::now() + timeout;
    let mut events = Vec::new();
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            break;
        }
        match rx.recv_timeout(remaining) {
            Ok(event) => {
                let done = pred(&event);
                events.push(event);
                if done {
                    break;
                }
            }
            Err(RecvTimeoutError::Timeout) | Err(RecvTimeoutError::Disconnected) => break,
        }
    }
    events
}

fn statuses(events: &[PtyEvent]) -> Vec<&StatusSnapshot> {
    events
        .iter()
        .filter_map(|event| match event {
            PtyEvent::Status(status) => Some(status),
            _ => None,
        })
        .collect()
}

#[test]
fn exec_is_sent_after_any_shell_output_and_grok_footer_is_ready() {
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = fake_provider(dir.path());
    let log = dir.path().join("exec.log");

    let request = SpawnRequest {
        agent_id: "agent-grok".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        extra_env: vec![("PAINTADE_TEST_EXEC_LOG".into(), log.display().to_string())],
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    let events = recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.launch_state == LaunchState::Ready
        )
    });
    let ready = statuses(&events)
        .iter()
        .any(|status| status.launch_state == LaunchState::Ready);
    assert!(ready, "expected AGENT · READY, events={events:?}");

    let recorded = fs::read_to_string(&log).unwrap_or_default();
    assert!(
        recorded.trim_start().starts_with("exec "),
        "exec line missing: {recorded:?}"
    );
    assert!(
        recorded.contains(&provider.display().to_string()),
        "provider path missing from exec: {recorded:?}"
    );
    session.close();
}

#[test]
fn missing_cli_three_phrases_fail_the_card() {
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let request = SpawnRequest {
        agent_id: "agent-missing".into(),
        command: Some("definitely-not-a-paintade-binary-xyz".into()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    let events = recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.failure_kind == Some(FailureKind::CliMissing)
        )
    });
    let snapshots = statuses(&events);
    let failed = snapshots.iter().find(|status| {
        status.launch_state == LaunchState::Failed
            && status.failure_kind == Some(FailureKind::CliMissing)
    });
    assert!(failed.is_some(), "expected CLI missing, events={events:?}");
    assert_eq!(failed.unwrap().title, "AGENT · ERROR");
    session.close();
}

/// A failed session is terminal: provider output that arrives after the
/// failure — the surviving shell reprinting its prompt — must not flip the
/// card back to READY, and programmatic input must be refused outright
/// instead of queueing a body for a dead provider.
#[test]
fn failed_session_cannot_re_ready_or_accept_input() {
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = dir.path().join("missing-then-ready");
    write_exec(
        &provider,
        r#"#!/bin/sh
printf '%s: command not found\n' "$0"
printf 'Grok Build 1.0.0 [stable]\n'
trap 'exit 0' TERM
while true; do sleep 1; done
"#,
    );
    let request = SpawnRequest {
        agent_id: "agent-dead".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    let mut events = recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.failure_kind == Some(FailureKind::CliMissing)
        )
    });
    // Drain the post-failure window — the footer line above would emit
    // READY here if the read loop still honoured it.
    events.extend(recv_until(&rx, Duration::from_millis(800), |_| false));
    let snapshots = statuses(&events);
    assert!(
        snapshots
            .iter()
            .any(|status| status.launch_state == LaunchState::Failed
                && status.failure_kind == Some(FailureKind::CliMissing)),
        "expected CLI missing, events={events:?}"
    );
    assert!(
        !snapshots
            .iter()
            .any(|status| status.launch_state == LaunchState::Ready),
        "post-failure output must not re-ready the session, events={events:?}"
    );
    let outcome = session.deliver_programmatic(
        b"follow-up task\r",
        Some("m-after-fail"),
        ProgrammaticInput::UserTask,
        None,
    );
    assert!(
        matches!(outcome, Ok(ProgrammaticOutcome::Failed)),
        "failed session must refuse programmatic input, outcome={outcome:?}"
    );
    session.close();
}

/// Programmatic bodies must be one line of text — an embedded CR submits
/// the composer mid-body, ESC interrupts it, and NUL/LF/TAB arrive as raw
/// key semantics. Only the caller's own terminating CR is allowed.
#[test]
fn programmatic_input_with_control_bytes_is_rejected() {
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = fake_provider(dir.path());
    let request = SpawnRequest {
        agent_id: "agent-ctl".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.launch_state == LaunchState::Ready
        )
    });
    for body in [
        b"two\nlines\r".as_slice(),
        b"tab\there\r".as_slice(),
        b"esc\x1b[3~seq\r".as_slice(),
        b"nul\0byte\r".as_slice(),
        b"double\rsubmit\r".as_slice(),
    ] {
        let outcome = session.deliver_programmatic(body, None, ProgrammaticInput::UserTask, None);
        assert!(
            matches!(outcome, Ok(ProgrammaticOutcome::Failed)),
            "control bytes must be refused: {body:?} -> {outcome:?}"
        );
    }
    let ok = session.deliver_programmatic(
        "plain task — ünïcode ✓\r".as_bytes(),
        None,
        ProgrammaticInput::UserTask,
        None,
    );
    assert!(
        matches!(
            ok,
            Ok(ProgrammaticOutcome::Written) | Ok(ProgrammaticOutcome::Queued)
        ),
        "a clean single-line body must still be accepted: {ok:?}"
    );
    session.close();
}

#[test]
fn unexpected_exit_is_agent_error_not_success() {
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = dir.path().join("exiting-provider");
    write_exec(
        &provider,
        r#"#!/bin/sh
printf 'New worktree\nGrok Build 1.0.0 [stable]\n'
exit 7
"#,
    );
    let request = SpawnRequest {
        agent_id: "agent-exit".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    let events = recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(event, PtyEvent::Exit { .. })
    });
    let snapshots = statuses(&events);
    let error = snapshots.iter().rev().find(|status| {
        status.launch_state == LaunchState::Failed
            && status.failure_kind == Some(FailureKind::ProcessExited)
    });
    assert!(
        error.is_some(),
        "unexpected exit must be AGENT · ERROR, events={events:?}"
    );
    assert_eq!(error.unwrap().title, "AGENT · ERROR");
    assert!(events
        .iter()
        .any(|event| matches!(event, PtyEvent::Exit { code: Some(7) })));
    session.close();
}

#[test]
fn devin_agent_child_death_is_agent_error_while_tui_stays_alive() {
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = dir.path().join("devin-like-provider");
    write_exec(
        &provider,
        r#"#!/bin/sh
printf 'Devin CLI\n----------\n❭ Ask Devin to build features, fix bugs, or work on your code\n----------\nSWE-2 Max  Use Shift+Tab to cycle permission modes\n'
sleep 1
printf '\033[31m✗ Agent connection lost: agent child exited: exit status: 0\033[0m\n'
sleep 30
"#,
    );
    let request = SpawnRequest {
        agent_id: "agent-lost".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("devin".into()),
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    let events = recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(event, PtyEvent::Status(status)
            if status.launch_state == LaunchState::Failed)
    });
    let error = statuses(&events)
        .into_iter()
        .rev()
        .find(|status| status.launch_state == LaunchState::Failed)
        .expect("a lost agent child must surface as AGENT · ERROR");
    assert_eq!(error.failure_kind, Some(FailureKind::ProcessExited));
    assert!(error.detail.contains("Agent connection lost"));
    session.close();
}

#[test]
fn provider_identity_vars_are_injected_plain_shells_are_not() {
    let dir = TempDir::new().unwrap();
    let provider_shell = dir.path().join("env-shell");
    write_exec(
        &provider_shell,
        r#"#!/bin/sh
printf 'TOKEN=%s\n' "${PAINTADE_TOKEN-}"
printf 'AGENT_TOKEN=%s\n' "${PAINTADE_AGENT_TOKEN-}"
printf 'AGENT_ID=%s\n' "${PAINTADE_AGENT_ID-}"
printf 'AGENT_NAME=%s\n' "${PAINTADE_AGENT_NAME-}"
printf 'SESSION_PID=%s\n' "${PAINTADE_SESSION_PID-}"
printf 'SESSION_START=%s\n' "${PAINTADE_SESSION_START-}"
printf 'Grok Build 1.0.0 [stable]\n'
exec sleep 30
"#,
    );
    let token = "ab".repeat(32);
    let request = SpawnRequest {
        agent_id: "agent-id".into(),
        agent_name: Some("Piko".into()),
        command: None,
        workspace: Some(dir.path().to_path_buf()),
        agent_token: Some(token.clone()),
        session_pid: Some(99),
        session_start: Some("Wed Sep  3 09:00:00 2026".into()),
        shell: Some(provider_shell),
        cols: 120,
        rows: 24,
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    let events = recv_until(&rx, Duration::from_secs(3), |event| match event {
        PtyEvent::Data(bytes) => String::from_utf8_lossy(bytes).contains("SESSION_START="),
        _ => false,
    });
    let output: String = events
        .iter()
        .filter_map(|event| match event {
            PtyEvent::Data(bytes) => Some(String::from_utf8_lossy(bytes).replace('\r', "")),
            _ => None,
        })
        .collect();
    assert!(output.contains(&format!("TOKEN={token}")), "{output:?}");
    assert!(output.contains("AGENT_ID=agent-id"), "{output:?}");
    assert!(output.contains("AGENT_NAME=Piko"), "{output:?}");
    assert!(output.contains("SESSION_PID=99"), "{output:?}");
    session.close();

    let plain_shell = dir.path().join("plain-shell");
    write_exec(
        &plain_shell,
        r#"#!/bin/sh
if [ -n "${PAINTADE_TOKEN+x}" ] || [ -n "${PAINTADE_AGENT_TOKEN+x}" ]; then
  printf 'LEAKED\n'
else
  printf 'NO_TOKEN\n'
fi
exec sleep 30
"#,
    );
    let request = SpawnRequest {
        agent_id: "plain".into(),
        command: None,
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(plain_shell),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    let events = recv_until(&rx, Duration::from_secs(3), |event| match event {
        PtyEvent::Data(bytes) => {
            let text = String::from_utf8_lossy(bytes);
            text.contains("NO_TOKEN") || text.contains("LEAKED")
        }
        _ => false,
    });
    let output: String = events
        .iter()
        .filter_map(|event| match event {
            PtyEvent::Data(bytes) => Some(String::from_utf8_lossy(bytes).replace('\r', "")),
            _ => None,
        })
        .collect();
    assert!(
        output.contains("NO_TOKEN"),
        "plain shell leaked identity: {output:?}"
    );
    assert!(!output.contains("LEAKED"), "{output:?}");
    session.close();
}

#[test]
fn identity_pinned_tree_kill_reaps_direct_child() {
    let mut child = std::process::Command::new("/bin/sleep")
        .arg("30")
        .spawn()
        .unwrap();
    let pid = child.id();
    let start = paintade_pty::capture_start_time(pid);
    assert!(paintade_pty::is_direct_child(pid));
    terminate_tree(pid, start.as_deref(), true);
    let status = child.wait().unwrap();
    assert!(!status.success() || !paintade_pty::is_current(pid, start.as_deref()));
}

#[test]
fn queued_body_flushes_when_the_provider_paints_a_prompt() {
    // Swift `deliver` → queued → `flushNextPendingInputIfSafe`: a body sent
    // while the provider is busy waits for the next prompt, then lands as a
    // payload write plus a separate carriage return. The launch prompt arms
    // the strict permit once, so the first body writes immediately and the
    // second is the one that exercises the queue path.
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = dir.path().join("prompt-provider");
    write_exec(
        &provider,
        r#"#!/bin/sh
printf 'Grok Build 1.0.0 [stable]\n'
# Canonical mode would line-buffer the delivery forever, and ICRNL would
# rewrite the trailing CR to LF — a real provider TUI reads raw bytes.
stty -icanon -echo -icrnl min 1 time 0
sleep 1
printf '> '
dd bs=1 count=17 of="$PAINTADE_TEST_IN" 2>/dev/null
line=$(od -An -tx1 < "$PAINTADE_TEST_IN" | tr -d ' \n')
printf 'GOT:%s\n' "$line"
exec sleep 30
"#,
    );
    let captured = dir.path().join("delivered.bin");
    let request = SpawnRequest {
        agent_id: "agent-queue".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        extra_env: vec![("PAINTADE_TEST_IN".into(), captured.display().to_string())],
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.launch_state == LaunchState::Ready
        )
    });
    // The Ready transition arms the permit before the status event — the
    // first body consumes it and writes without waiting for more output.
    let (first_tx, first_rx) = std::sync::mpsc::channel();
    let first = session
        .deliver_programmatic(
            b"queued task body\r",
            Some("msg-queue-1"),
            ProgrammaticInput::PeerWake,
            Some(Box::new(move |delivered| {
                let _ = first_tx.send(delivered);
            })),
        )
        .unwrap();
    assert_eq!(
        first,
        paintade_pty::ProgrammaticOutcome::Written,
        "the launch prompt's armed permit must deliver the first body"
    );
    // With the permit consumed and the provider still busy, a second body
    // queues until the next settled prompt or the peer force window.
    let (flush_tx, flush_rx) = std::sync::mpsc::channel();
    let outcome = session
        .deliver_programmatic(
            b"second task body\r",
            Some("msg-queue-2"),
            ProgrammaticInput::PeerWake,
            Some(Box::new(move |delivered| {
                let _ = flush_tx.send(delivered);
            })),
        )
        .unwrap();
    assert_eq!(
        outcome,
        paintade_pty::ProgrammaticOutcome::Queued,
        "busy provider must queue, not force"
    );
    // Poll the capture file: `dd` writes each byte unbuffered, so a partial
    // delivery is visible too (payload without the delayed CR, for example).
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut bytes = Vec::new();
    while Instant::now() < deadline {
        bytes = fs::read(&captured).unwrap_or_default();
        if bytes.len() >= 17 {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    // "queued task body" + CR — the provider reads only the first 17 bytes.
    assert_eq!(
        bytes, b"queued task body\r",
        "first body must reach the provider"
    );
    assert_eq!(
        first_rx.recv_timeout(Duration::from_secs(2)).ok(),
        Some(true),
        "flush receipt must report delivered=true"
    );
    // The `> ` prompt feeds evidence, settles after the quiet period, and the
    // janitor arms the permit — the queued body flushes without another call.
    assert_eq!(
        flush_rx.recv_timeout(Duration::from_secs(10)).ok(),
        Some(true),
        "queued body must flush at the next settled prompt"
    );
    session.close();
}

#[test]
fn kitty_flagged_provider_gets_csi_u_submit() {
    // Devin's composer pushes kitty keyboard flags (`ESC[>1u`) and then
    // ignores a bare CR — the observed "task text visible, never submitted"
    // failure. Once the push is seen, the programmatic Return must arrive
    // as `CSI 13 u` instead.
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = dir.path().join("kitty-provider");
    write_exec(
        &provider,
        r#"#!/bin/sh
printf 'Grok Build 1.0.0 [stable]\n'
printf '\033[>1u'
stty -icanon -echo -icrnl min 1 time 0
sleep 1
printf '> '
dd bs=1 count=14 of="$PAINTADE_TEST_IN" 2>/dev/null
exec sleep 30
"#,
    );
    let captured = dir.path().join("delivered.bin");
    let request = SpawnRequest {
        agent_id: "agent-kitty".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        extra_env: vec![("PAINTADE_TEST_IN".into(), captured.display().to_string())],
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.launch_state == LaunchState::Ready
        )
    });
    let outcome = session
        .deliver_programmatic(
            b"wake body\r",
            Some("msg-kitty-1"),
            ProgrammaticInput::PeerWake,
            None,
        )
        .unwrap();
    assert_eq!(outcome, paintade_pty::ProgrammaticOutcome::Written);
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut bytes = Vec::new();
    while Instant::now() < deadline {
        bytes = fs::read(&captured).unwrap_or_default();
        if bytes.len() >= 14 {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert_eq!(
        bytes, b"wake body\x1b[13u",
        "kitty-flagged composer must receive CSI-u Enter, not CR"
    );
    session.close();
}

/// Live smoke test against a real `devin` install — needs the binary on
/// PATH, valid credentials and a *trusted* working directory (otherwise the
/// trust picker correctly blocks readiness forever). Point
/// `PAINTADE_LIVE_DIR` at a directory devin already trusts; runs only on
/// demand: `PAINTADE_LIVE_DIR=… cargo test -p paintade-pty devin_real -- --ignored`.
#[test]
#[ignore]
fn devin_real_wake_submits_through_kitty_enter() {
    let dir = TempDir::new().unwrap();
    let workspace = std::env::var("PAINTADE_LIVE_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| dir.path().to_path_buf());
    let shell = fake_shell(dir.path());
    let request = SpawnRequest {
        agent_id: "agent-devin-live".into(),
        command: Some("devin".into()),
        provider_label: Some("Devin".into()),
        workspace: Some(workspace.clone()),
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(60),
        ..SpawnRequest::default()
    };
    let (session, rx) = match spawn(request) {
        Ok(pair) => pair,
        Err(_) => return,
    };
    let ready = recv_until(&rx, Duration::from_secs(45), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.launch_state == LaunchState::Ready
        )
    });
    if statuses(&ready).is_empty() {
        session.close();
        panic!(
            "devin never reached Ready — check login/trust for {}",
            workspace.display()
        );
    }
    let outcome = session
        .deliver_programmatic(
            b"reply with exactly the word pong\r",
            Some("msg-devin-live"),
            ProgrammaticInput::UserTask,
            None,
        )
        .unwrap();
    assert_eq!(outcome, paintade_pty::ProgrammaticOutcome::Written);
    // Submission shows Devin's busy chrome — the kata the original bug
    // could not reach.
    let events = recv_until(&rx, Duration::from_secs(20), |event| {
        matches!(event, PtyEvent::Data(bytes) if {
            let text = String::from_utf8_lossy(bytes);
            text.contains("Thinking") || text.contains("esc twice") || text.contains("Guide Devin")
        })
    });
    session.close();
    assert!(
        !events.is_empty(),
        "devin must show working chrome after the programmatic submit"
    );
}

#[test]
fn user_task_never_takes_the_peer_force_window() {
    // Contract: only the fixed inbox wake-up may force-send on the
    // "provider looks idle" heuristic. A user task body carries a message
    // id too — for dedupe and the receipt — but must queue behind a real
    // prompt permit like before the gate existed.
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = dir.path().join("quiet-provider");
    write_exec(
        &provider,
        r#"#!/bin/sh
printf 'Grok Build 1.0.0 [stable]\n'
IFS= read -r line
printf 'A:%s\n' "$line" >> "$PAINTADE_TEST_IN"
printf 'processing\n'
IFS= read -r line
printf 'B:%s\n' "$line" >> "$PAINTADE_TEST_IN"
exec sleep 30
"#,
    );
    let captured = dir.path().join("delivered.bin");
    let request = SpawnRequest {
        agent_id: "agent-gate".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        extra_env: vec![("PAINTADE_TEST_IN".into(), captured.display().to_string())],
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.launch_state == LaunchState::Ready
        )
    });
    // The launch-armed permit delivers the first user task immediately —
    // the strict path is still preferred for both input kinds.
    let first = session
        .deliver_programmatic(
            b"first\r",
            Some("msg-gate-1"),
            ProgrammaticInput::UserTask,
            None,
        )
        .unwrap();
    assert_eq!(first, paintade_pty::ProgrammaticOutcome::Written);
    // "processing" is the provider's last output; once the busy window
    // passes the session is quiet but no prompt ever re-arms the permit.
    recv_until(
        &rx,
        Duration::from_secs(10),
        |event| matches!(event, PtyEvent::Data(bytes) if String::from_utf8_lossy(bytes).contains("processing")),
    );
    std::thread::sleep(Duration::from_secs(6));
    // A peer wake on the empty queue takes the force window — the provider
    // is launched and no longer busy.
    let wake = session
        .deliver_programmatic(
            b"wake\r",
            Some("msg-gate-2"),
            ProgrammaticInput::PeerWake,
            None,
        )
        .unwrap();
    assert_eq!(
        wake,
        paintade_pty::ProgrammaticOutcome::Written,
        "the inbox wake-up may force-send to a launched, quiet provider"
    );
    // The same quiet provider must refuse a user task body — it queues and
    // nothing reaches the PTY until a real prompt appears.
    let (user_tx, user_rx) = std::sync::mpsc::channel();
    let queued = session
        .deliver_programmatic(
            b"user body\r",
            Some("msg-gate-3"),
            ProgrammaticInput::UserTask,
            Some(Box::new(move |delivered| {
                let _ = user_tx.send(delivered);
            })),
        )
        .unwrap();
    assert_eq!(
        queued,
        paintade_pty::ProgrammaticOutcome::Queued,
        "a user task must wait for a real prompt permit, not the force window"
    );
    std::thread::sleep(Duration::from_millis(1200));
    let bytes = fs::read(&captured).unwrap_or_default();
    let text = String::from_utf8_lossy(&bytes);
    assert!(text.contains("A:first"), "first body delivered: {text:?}");
    assert!(text.contains("B:wake"), "peer wake force-sent: {text:?}");
    assert!(
        !text.contains("user body"),
        "user task body must never be force-written: {text:?}"
    );
    assert!(
        user_rx.recv_timeout(Duration::from_millis(300)).is_err(),
        "the queued task's receipt must stay pending"
    );
    session.close();
}

#[test]
fn bounded_queue_rejects_past_capacity_and_dedupes_message_ids() {
    // `maximumPendingInputs` = 32; a duplicate peer message id is a no-op,
    // and the 33rd distinct body fails the receipt with `false`.
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = dir.path().join("silent-provider");
    write_exec(
        &provider,
        r#"#!/bin/sh
printf 'Grok Build 1.0.0 [stable]\n'
exec sleep 30
"#,
    );
    let request = SpawnRequest {
        agent_id: "agent-cap".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(30),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.launch_state == LaunchState::Ready
        )
    });
    // The launch prompt arms the strict permit once — the first body writes
    // immediately; everything after it queues behind a busy provider.
    let (first_tx, first_rx) = std::sync::mpsc::channel();
    let first = session
        .deliver_programmatic(
            b"body 0\r",
            Some("msg-0"),
            ProgrammaticInput::PeerWake,
            Some(Box::new(move |delivered| {
                let _ = first_tx.send(delivered);
            })),
        )
        .unwrap();
    assert_eq!(
        first,
        paintade_pty::ProgrammaticOutcome::Written,
        "the armed launch permit must deliver the first body"
    );
    // The delivered-id is recorded when the write completes — waiting on the
    // receipt makes the later redelivery check deterministic.
    assert_eq!(
        first_rx.recv_timeout(Duration::from_secs(2)).ok(),
        Some(true)
    );
    for index in 1..=32 {
        let outcome = session
            .deliver_programmatic(
                format!("body {index}\r").as_bytes(),
                Some(&format!("msg-{index}")),
                ProgrammaticInput::PeerWake,
                None,
            )
            .unwrap();
        assert_eq!(
            outcome,
            paintade_pty::ProgrammaticOutcome::Queued,
            "entry {index} must queue"
        );
    }
    // Same message id does not queue a second PTY line.
    let deduped = session
        .deliver_programmatic(
            b"body again\r",
            Some("msg-1"),
            ProgrammaticInput::PeerWake,
            None,
        )
        .unwrap();
    assert_eq!(deduped, paintade_pty::ProgrammaticOutcome::Queued);
    // A redelivery of an already-written message reports the prior outcome
    // instead of typing a second line.
    let (delivered_tx, delivered_rx) = std::sync::mpsc::channel();
    let redelivered = session
        .deliver_programmatic(
            b"body 0 again\r",
            Some("msg-0"),
            ProgrammaticInput::PeerWake,
            Some(Box::new(move |delivered| {
                let _ = delivered_tx.send(delivered);
            })),
        )
        .unwrap();
    assert_eq!(
        redelivered,
        paintade_pty::ProgrammaticOutcome::Written,
        "a delivered message id must not write a second line"
    );
    assert_eq!(
        delivered_rx.recv_timeout(Duration::from_secs(1)).ok(),
        Some(true)
    );
    let (flush_tx, flush_rx) = std::sync::mpsc::channel();
    let rejected = session
        .deliver_programmatic(
            b"body 33\r",
            Some("msg-33"),
            ProgrammaticInput::PeerWake,
            Some(Box::new(move |delivered| {
                let _ = flush_tx.send(delivered);
            })),
        )
        .unwrap();
    assert_eq!(rejected, paintade_pty::ProgrammaticOutcome::Failed);
    assert_eq!(
        flush_rx.recv_timeout(Duration::from_secs(1)).ok(),
        Some(false),
        "a rejected receipt must report delivered=false"
    );
    session.close();
}

#[test]
fn writes_never_block_the_caller_when_the_child_stops_reading() {
    // A provider that is alive but never drains stdin parks a synchronous
    // `write_all` on the master fd forever — the freeze this port had on the
    // first-task send. The session writer thread absorbs the stall now, so
    // `write`, `deliver_programmatic` and `close` must all return promptly.
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = dir.path().join("deaf-provider");
    write_exec(
        &provider,
        r#"#!/bin/sh
printf 'Grok Build 1.0.0 [stable]\n'
exec sleep 60
"#,
    );
    let request = SpawnRequest {
        agent_id: "agent-deaf".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(10),
        ..SpawnRequest::default()
    };
    let (session, rx) = spawn(request).unwrap();
    recv_until(
        &rx,
        Duration::from_secs(6),
        |event| matches!(event, PtyEvent::Status(status) if status.launch_state == LaunchState::Ready),
    );
    let payload = vec![b'x'; 4 * 1024 * 1024];
    let started = Instant::now();
    for _ in 0..16 {
        // Once the kernel input queue fills, the writer thread blocks — but
        // `write` only enqueues, so every call must stay sub-second.
        let _ = session.write(&payload);
    }
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "writes must enqueue, not block on the child"
    );
    // A ready-but-deaf provider force-wakes on the queue: the delivery call
    // enqueues behind the stalled writes and still returns immediately.
    let started = Instant::now();
    let _ = session.deliver_programmatic(
        b"task\r",
        Some("msg-deaf"),
        ProgrammaticInput::PeerWake,
        None,
    );
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "programmatic delivery must not block on a wedged child"
    );
    // Killing the child turns the blocked write into EIO, so close completes
    // instead of hanging behind the in-flight write.
    let started = Instant::now();
    session.close();
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "close must not hang behind a blocked write"
    );
}

#[test]
fn codex_sessions_strip_sgr_backgrounds_other_providers_keep_them() {
    // Swift `CodexANSIBackgroundRewriter` parity: codex paints its composer
    // as a full-width SGR background row, which reads as a gray stripe over
    // the transparent card surface. Emitted bytes (and therefore scrollback)
    // must drop the background family while keeping text and foreground.
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    // The rewriter matches the provider binary's basename exactly — the fake
    // is named `codex` so it exercises the production match.
    let painter = dir.path().join("codex");
    write_exec(
        &painter,
        r#"#!/bin/sh
printf '\033[1;38;5;208;48;5;236mAsk Codex to do anything\033[0m\n'
printf 'Grok Build 1.0.0 [stable]\n'
exec sleep 30
"#,
    );

    let spawn_and_collect = |agent_id: &str, command: String| -> Vec<u8> {
        let (session, rx) = spawn(SpawnRequest {
            agent_id: agent_id.into(),
            command: Some(command),
            provider_label: Some("Codex".into()),
            workspace: Some(dir.path().to_path_buf()),
            shell: Some(shell.clone()),
            exec_delay: Duration::from_millis(20),
            launch_timeout: Duration::from_secs(15),
            ..SpawnRequest::default()
        })
        .unwrap();
        let events = recv_until(
            &rx,
            Duration::from_secs(10),
            |event| matches!(event, PtyEvent::Data(bytes) if String::from_utf8_lossy(bytes).contains("anything")),
        );
        session.close();
        events
            .iter()
            .filter_map(|event| match event {
                PtyEvent::Data(bytes) => Some(bytes.clone()),
                _ => None,
            })
            .flatten()
            .collect()
    };

    let rewritten = spawn_and_collect("agent-codex", format!("{}", painter.display()));
    let text = String::from_utf8_lossy(&rewritten);
    assert!(text.contains("anything"), "composer text lost: {text:?}");
    assert!(
        !rewritten.windows(2).any(|w| w == b"\x1b[") || !text.contains("48;5;236"),
        "codex background SGR must be stripped: {rewritten:?}"
    );
    assert!(
        text.contains("\u{1b}[1;38;5;208m") || text.contains("38;5;208"),
        "foreground must survive: {rewritten:?}"
    );

    let other = dir.path().join("agy-fake");
    write_exec(
        &other,
        r#"#!/bin/sh
printf '\033[48;5;236mkept\033[0m\n'
exec sleep 30
"#,
    );
    let untouched = spawn_and_collect("agent-agy", format!("{}", other.display()));
    let text = String::from_utf8_lossy(&untouched);
    assert!(
        text.contains("48;5;236"),
        "non-codex provider output must pass through verbatim: {untouched:?}"
    );
}

#[test]
fn workspace_symlink_does_not_spawn() {
    let dir = TempDir::new().unwrap();
    let real = dir.path().join("real");
    let link = dir.path().join("link");
    fs::create_dir(&real).unwrap();
    std::os::unix::fs::symlink(&real, &link).unwrap();
    let err = spawn(SpawnRequest {
        agent_id: "ws".into(),
        workspace: Some(link),
        ..SpawnRequest::default()
    })
    .map(|_| ())
    .unwrap_err();
    assert_eq!(err, paintade_pty::PtyError::WorkspaceUnavailable);
}

#[test]
fn plain_shell_refuses_programmatic_delivery() {
    // `isPlainShell` parity: a task body typed at a bare shell prompt would
    // execute as a command, so programmatic delivery is refused outright and
    // the receipt reports false.
    let dir = TempDir::new().unwrap();
    let plain = dir.path().join("plain-shell");
    write_exec(
        &plain,
        r#"#!/bin/sh
printf 'shell ready\n'
exec sleep 30
"#,
    );
    let (session, rx) = spawn(SpawnRequest {
        agent_id: "plain".into(),
        command: None,
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(plain),
        ..SpawnRequest::default()
    })
    .unwrap();
    recv_until(&rx, Duration::from_secs(3), |event| {
        matches!(event, PtyEvent::Data(_))
    });
    let (flush_tx, flush_rx) = std::sync::mpsc::channel();
    let outcome = session
        .deliver_programmatic(
            b"echo should-not-run\r",
            Some("msg-plain"),
            ProgrammaticInput::PeerWake,
            Some(Box::new(move |delivered| {
                let _ = flush_tx.send(delivered);
            })),
        )
        .unwrap();
    assert_eq!(outcome, paintade_pty::ProgrammaticOutcome::Failed);
    assert_eq!(
        flush_rx.recv_timeout(Duration::from_secs(1)).ok(),
        Some(false),
        "a refused delivery must report delivered=false"
    );
    session.close();
}

#[test]
fn close_reports_queued_bodies_as_undelivered() {
    // A body still waiting for a prompt when the card closes must not stay
    // `queued` — its receipt fires false so the durable row can be annotated.
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = dir.path().join("busy-provider");
    write_exec(
        &provider,
        r#"#!/bin/sh
printf 'Grok Build 1.0.0 [stable]\n'
read line
printf 'processing\n'
exec sleep 30
"#,
    );
    let (session, rx) = spawn(SpawnRequest {
        agent_id: "agent-close".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    })
    .unwrap();
    recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.launch_state == LaunchState::Ready
        )
    });
    // The first body may take the launch-armed permit (Written) or, when a
    // straggler output chunk lands between Ready and the consume, fall
    // through to the queue — post-launch non-prompt output invalidates a
    // live permit. Both are legal; only a rejection breaks the test's setup.
    let first = session
        .deliver_programmatic(
            b"first\r",
            Some("msg-close-1"),
            ProgrammaticInput::PeerWake,
            None,
        )
        .unwrap();
    assert_ne!(first, paintade_pty::ProgrammaticOutcome::Failed);
    if first == paintade_pty::ProgrammaticOutcome::Written {
        // The provider's `read` unblocked on the delivered line and printed
        // fresh output; once that chunk is recorded the session is provably
        // `Busy` — the only state where a body queues deterministically. A
        // provider that went quiet would instead be force-woken by policy
        // and report `Written`, which is what made this test flaky.
        recv_until(
            &rx,
            Duration::from_secs(10),
            |event| matches!(event, PtyEvent::Data(bytes) if String::from_utf8_lossy(bytes).contains("processing")),
        );
    }
    let (flush_tx, flush_rx) = std::sync::mpsc::channel();
    let queued = session
        .deliver_programmatic(
            b"second\r",
            Some("msg-close-2"),
            ProgrammaticInput::PeerWake,
            Some(Box::new(move |delivered| {
                let _ = flush_tx.send(delivered);
            })),
        )
        .unwrap();
    assert_eq!(queued, paintade_pty::ProgrammaticOutcome::Queued);
    session.close();
    assert_eq!(
        flush_rx.recv_timeout(Duration::from_secs(2)).ok(),
        Some(false),
        "closing with a queued body must fire the receipt with false"
    );
}

#[test]
fn oversized_and_empty_bodies_are_rejected() {
    // `maximumInputCharacters` parity — a runaway or empty body is a delivery
    // failure, not a multi-megabyte composer paste.
    let dir = TempDir::new().unwrap();
    let shell = fake_shell(dir.path());
    let provider = dir.path().join("ready-provider");
    write_exec(
        &provider,
        r#"#!/bin/sh
printf 'Grok Build 1.0.0 [stable]\n'
exec sleep 30
"#,
    );
    let (session, rx) = spawn(SpawnRequest {
        agent_id: "agent-size".into(),
        command: Some(provider.display().to_string()),
        provider_label: Some("Grok".into()),
        workspace: Some(dir.path().to_path_buf()),
        shell: Some(shell),
        exec_delay: Duration::from_millis(20),
        launch_timeout: Duration::from_secs(15),
        ..SpawnRequest::default()
    })
    .unwrap();
    recv_until(&rx, Duration::from_secs(10), |event| {
        matches!(
            event,
            PtyEvent::Status(status) if status.launch_state == LaunchState::Ready
        )
    });
    let huge = "x".repeat(40_000) + "\r";
    let outcome = session
        .deliver_programmatic(
            huge.as_bytes(),
            Some("msg-big"),
            ProgrammaticInput::PeerWake,
            None,
        )
        .unwrap();
    assert_eq!(outcome, paintade_pty::ProgrammaticOutcome::Failed);
    let outcome = session
        .deliver_programmatic(
            b"  \r",
            Some("msg-empty"),
            ProgrammaticInput::PeerWake,
            None,
        )
        .unwrap();
    assert_eq!(outcome, paintade_pty::ProgrammaticOutcome::Failed);
    session.close();
}
