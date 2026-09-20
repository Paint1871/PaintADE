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
}
