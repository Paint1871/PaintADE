//! Per-workspace git change summary for the card-chrome diff chip.
//! Provider-agnostic: any workspace inside a work tree reports its dirty
//! state, so parallel agents (worktree-isolated or not) stay visible at a
//! glance. Pure reads only — the probes never mutate the repository.

use std::path::Path;
use std::process::Command;
use std::time::Duration;

use crate::process::bounded_command_output;

/// 6 s per probe: `git status` is normally well under 100 ms; the cap only
/// guards pathological filesystems.
const PROBE_TIMEOUT: Duration = Duration::from_secs(6);

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize)]
pub struct DiffSummary {
    /// Changed paths incl. untracked (`git status --porcelain` line count).
    pub files: u32,
    /// Insertions vs HEAD (`git diff --numstat HEAD`); 0 on unborn HEAD.
    pub added: u32,
    /// Deletions vs HEAD; 0 on unborn HEAD.
    pub removed: u32,
}

fn git_stdout(cwd: &Path, args: &[&str]) -> Option<String> {
    let output = bounded_command_output(
        Command::new("git").args(args).current_dir(cwd),
        PROBE_TIMEOUT,
    )?;
    if !output.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&output.stdout).into_owned())
}

/// Cap for [`diff_text`] — a huge diff is still one string across IPC, so
/// the tail is truncated rather than streamed.
const DIFF_TEXT_CAP: usize = 256 * 1024;

/// The actual `git diff HEAD` text of `workspace` plus a list of untracked
/// files (which `git diff` never covers) — what the `±` chip summarizes.
/// `None` outside a work tree; `Some("")` means clean.
pub fn diff_text(workspace: &Path) -> Option<String> {
    if !workspace.is_dir() {
        return None;
    }
    if git_stdout(workspace, &["rev-parse", "--is-inside-work-tree"])?.trim() != "true" {
        return None;
    }
    let mut out = git_stdout(workspace, &["diff", "--no-color", "HEAD"]).unwrap_or_default();
    if let Some(untracked) = git_stdout(workspace, &["ls-files", "--others", "--exclude-standard"])
    {
        for path in untracked.lines().filter(|line| !line.is_empty()) {
            if !out.is_empty() && !out.ends_with('\n') {
                out.push('\n');
            }
            out.push_str("? ");
            out.push_str(path);
            out.push_str(" (untracked)\n");
        }
    }
    if out.len() > DIFF_TEXT_CAP {
        // `String::truncate` panics off a char boundary — a diff line can
        // carry multi-byte UTF-8 exactly at the cap, so step back to one.
        let mut end = DIFF_TEXT_CAP;
        while !out.is_char_boundary(end) {
            end -= 1;
        }
        out.truncate(end);
        out.push_str("\n… diff truncated\n");
    }
    Some(out)
}

/// Summarizes the dirty state of `workspace`, or `None` when it is not
/// inside a git work tree (or git cannot answer). A clean repo returns
/// `Some(Default)` — the caller distinguishes "clean" from "not a repo".
pub fn diff_summary(workspace: &Path) -> Option<DiffSummary> {
    if !workspace.is_dir() {
        return None;
    }
    if git_stdout(workspace, &["rev-parse", "--is-inside-work-tree"])?.trim() != "true" {
        return None;
    }
    let status = git_stdout(workspace, &["status", "--porcelain=v1"])?;
    let files = status
        .lines()
        .filter(|line| !line.trim().is_empty())
        .count() as u32;
    // `numstat HEAD` covers staged + unstaged tracked changes in one shot;
    // on an unborn HEAD there is no base, so line counts stay 0 and only
    // the (untracked) file count is meaningful.
    let mut summary = DiffSummary {
        files,
        ..Default::default()
    };
    if let Some(numstat) = git_stdout(workspace, &["diff", "--numstat", "HEAD"]) {
        for line in numstat.lines() {
            let mut cols = line.split('\t');
            // Binary files report `-` for both counters.
            if let (Some(Ok(added)), Some(Ok(removed))) = (
                cols.next().map(str::parse::<u32>),
                cols.next().map(str::parse::<u32>),
            ) {
                summary.added = summary.added.saturating_add(added);
                summary.removed = summary.removed.saturating_add(removed);
            }
        }
    }
    Some(summary)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    fn init_repo(dir: &Path) {
        for args in [
            vec!["init", "-q"],
            vec!["config", "user.email", "test@paintade.dev"],
            vec!["config", "user.name", "PaintADE Test"],
        ] {
            assert!(Command::new("git")
                .args(&args)
                .current_dir(dir)
                .status()
                .unwrap()
                .success());
        }
        std::fs::write(dir.join("a.txt"), "one\ntwo\n").unwrap();
        for args in [vec!["add", "a.txt"], vec!["commit", "-qm", "init"]] {
            assert!(Command::new("git")
                .args(&args)
                .current_dir(dir)
                .status()
                .unwrap()
                .success());
        }
    }

    #[test]
    fn clean_repo_reports_zero() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        assert_eq!(diff_summary(tmp.path()), Some(DiffSummary::default()));
    }

    #[test]
    fn non_repo_reports_none() {
        let tmp = TempDir::new().unwrap();
        assert_eq!(diff_summary(tmp.path()), None);
    }

    #[test]
    fn modified_and_untracked_count() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        std::fs::write(tmp.path().join("a.txt"), "one\ntwo\nthree\n").unwrap();
        std::fs::write(tmp.path().join("new.txt"), "x\n").unwrap();
        let summary = diff_summary(tmp.path()).unwrap();
        assert_eq!(summary.files, 2);
        assert_eq!(summary.added, 1);
        assert_eq!(summary.removed, 0);
    }

    #[test]
    fn staged_changes_count_too() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        std::fs::write(tmp.path().join("a.txt"), "one\n").unwrap();
        assert!(Command::new("git")
            .args(["add", "a.txt"])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());
        let summary = diff_summary(tmp.path()).unwrap();
        assert_eq!(summary.files, 1);
        assert_eq!(summary.removed, 1);
    }

    #[test]
    fn unborn_head_reports_files_without_line_counts() {
        let tmp = TempDir::new().unwrap();
        assert!(Command::new("git")
            .args(["init", "-q"])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());
        std::fs::write(tmp.path().join("new.txt"), "x\n").unwrap();
        let summary = diff_summary(tmp.path()).unwrap();
        assert_eq!(summary.files, 1);
        assert_eq!((summary.added, summary.removed), (0, 0));
    }

    #[test]
    fn diff_text_lists_tracked_and_untracked_changes() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        std::fs::write(tmp.path().join("a.txt"), "one\ntwo\nthree\n").unwrap();
        std::fs::write(tmp.path().join("new.txt"), "x\n").unwrap();
        let text = diff_text(tmp.path()).unwrap();
        assert!(text.contains("diff --git a/a.txt"));
        assert!(text.contains("+three"));
        assert!(text.contains("? new.txt (untracked)"));
    }

    #[test]
    fn diff_text_is_none_outside_a_repo_and_empty_when_clean() {
        let tmp = TempDir::new().unwrap();
        assert_eq!(diff_text(tmp.path()), None);
        init_repo(tmp.path());
        assert_eq!(diff_text(tmp.path()), Some(String::new()));
    }

    #[test]
    fn large_diff_survives_a_full_pipe_buffer() {
        // Regression: bounded_command_output once waited for the child to
        // exit before reading its pipes — a diff past the ~64 KiB OS buffer
        // blocked git mid-write, timed out, and reported an empty diff.
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let mut big = String::new();
        for index in 0..5000 {
            big.push_str(&format!("line {index} with some extra content\n"));
        }
        std::fs::write(tmp.path().join("a.txt"), &big).unwrap();
        let text = diff_text(tmp.path()).unwrap();
        // ~150 KiB of diff — over the pipe buffer, under the 256 KiB cap.
        assert!(
            text.contains("+line 4999 with some extra content"),
            "diff lost its tail: {} bytes",
            text.len()
        );
    }
}
