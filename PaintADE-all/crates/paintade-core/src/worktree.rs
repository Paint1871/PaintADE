//! Git worktree isolation for agent sessions.
//!
//! A worktree spawn gives an agent its own checkout on branch
//! `paintade/<callsign>` under `<main repo>/.paintade/worktrees/<callsign>`.
//! The directory convention is deliberately self-describing: any tool that
//! sees the workspace path can strip [`WORKTREE_MARKER`] to recover the
//! project the card belongs to — `ProjectWindowScope::is_visible` and the
//! webview's `agentVisibleInProject` both apply [`scope_path`] before
//! comparing, so worktree cards stay visible on their parent project page.
//!
//! Safety: every git invocation is an explicit argv vector (no shell),
//! bounded by [`GIT_TIMEOUT`], and the callsign is reduced to a `[a-z0-9-]`
//! slug so the worktree path can never escape the managed directory.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use crate::process::bounded_command_output;

/// Directory (relative to the main repository root) that owns every
/// PaintADE worktree. Also the marker [`scope_path`] strips.
pub const WORKTREE_DIR: &str = ".paintade/worktrees";
/// Path marker used by both scope comparators. Kept slash-normalized;
/// callers unify separators before matching.
pub const WORKTREE_MARKER: &str = "/.paintade/worktrees/";
/// Git branch namespace for worktree agents.
pub const BRANCH_PREFIX: &str = "paintade/";
/// `.git/info/exclude` entry hiding the managed directory from status.
pub const EXCLUDE_LINE: &str = "/.paintade/";

/// Per-command bound. Local worktree ops are normally <100 ms; the cap only
/// guards against wedged filesystems and credential-helper prompts.
const GIT_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_SLOTS: u32 = 64;

/// Resolved git context for a workspace that lives inside a work tree.
pub struct GitContext {
    /// Main worktree root — the directory users think of as "the repo".
    pub main_root: PathBuf,
    /// Shared `.git` dir (the main repo's, even when probed from a linked
    /// worktree). Hosts `info/exclude`.
    pub common_dir: PathBuf,
}

fn git(cwd: &Path, args: &[&str]) -> Result<std::process::Output, String> {
    let mut command = Command::new("git");
    command.args(args).current_dir(cwd);
    bounded_command_output(&mut command, GIT_TIMEOUT)
        .ok_or_else(|| "git did not answer in time or is not installed".to_string())
}

fn git_stdout(cwd: &Path, args: &[&str]) -> Result<String, String> {
    let output = git(cwd, args)?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let detail = stderr.trim().chars().take(200).collect::<String>();
        return Err(if detail.is_empty() {
            format!("git {} failed", args.join(" "))
        } else {
            format!("git {}: {detail}", args.join(" "))
        });
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

/// Detects the git context of `workspace`, following linked worktrees back
/// to the main repository. Fails closed on non-repos, bare repos, and any
/// repository state git itself cannot describe.
pub fn detect(workspace: &Path) -> Result<GitContext, String> {
    if !workspace.is_dir() {
        return Err("workspace directory does not exist".to_string());
    }
    let inside = git_stdout(workspace, &["rev-parse", "--is-inside-work-tree"])?;
    if inside != "true" {
        return Err("workspace is not inside a git work tree".to_string());
    }
    // `--git-common-dir` resolves to the shared git dir even when probed
    // from a linked worktree (where `--git-dir` would be a per-worktree
    // metadata dir). Relative output is relative to `cwd`.
    let common_raw = git_stdout(workspace, &["rev-parse", "--git-common-dir"])?;
    let common_dir = std::fs::canonicalize(workspace.join(common_raw))
        .map_err(|_| "cannot resolve the repository's git directory".to_string())?;
    // The first `worktree` line of the porcelain list is always the main
    // worktree — correct from any linked worktree and for repos whose git
    // dir lives outside the checkout.
    let list = git_stdout(workspace, &["worktree", "list", "--porcelain"])?;
    let main_root = list
        .lines()
        .find_map(|line| line.strip_prefix("worktree "))
        .ok_or_else(|| "git reported no main worktree".to_string())?;
    let main_root = std::fs::canonicalize(main_root)
        .map_err(|_| "cannot resolve the repository root".to_string())?;
    Ok(GitContext {
        main_root,
        common_dir,
    })
}

/// Reduces a display name to a `[a-z0-9-]` slug usable as branch and
/// directory component — the only charset guaranteed safe as a single path
/// segment on every filesystem.
pub fn slugify(callsign: &str) -> String {
    let mut slug = String::with_capacity(callsign.len());
    let mut last_dash = true; // leading dashes are dropped
    for ch in callsign.chars().flat_map(char::to_lowercase) {
        if ch.is_ascii_alphanumeric() {
            slug.push(ch);
            last_dash = false;
        } else if !last_dash {
            slug.push('-');
            last_dash = true;
        }
    }
    while slug.ends_with('-') {
        slug.pop();
    }
    slug
}

/// Returns the path with a trailing `/.paintade/worktrees/<slug>` segment
/// removed, so a worktree workspace scopes to its parent project. Only a
/// single-component remainder counts as a managed worktree path — deeper
/// paths and bare `.paintade` prefixes are left alone. Separators are
/// unified for matching; the returned slice keeps the input's spelling.
/// `projectScope.ts` mirrors this exactly.
pub fn scope_path(path: &str) -> &str {
    let trimmed = path.trim_end_matches(['/', '\\']);
    let unified: String = trimmed.replace('\\', "/").to_lowercase();
    let Some(pos) = unified.rfind(WORKTREE_MARKER) else {
        return trimmed;
    };
    let rest = &unified[pos + WORKTREE_MARKER.len()..];
    if rest.is_empty() || rest.contains('/') {
        return trimmed;
    }
    &trimmed[..pos]
}

fn ensure_excluded(common_dir: &Path) -> Result<(), String> {
    let info = common_dir.join("info");
    std::fs::create_dir_all(&info).map_err(|_| "cannot create .git/info".to_string())?;
    let exclude = info.join("exclude");
    let existing = std::fs::read_to_string(&exclude).unwrap_or_default();
    if existing.lines().any(|line| line.trim() == EXCLUDE_LINE) {
        return Ok(());
    }
    let mut content = existing;
    if !content.is_empty() && !content.ends_with('\n') {
        content.push('\n');
    }
    content.push_str(EXCLUDE_LINE);
    content.push('\n');
    std::fs::write(&exclude, content).map_err(|_| "cannot update .git/info/exclude".to_string())
}

/// Creates an isolated worktree for `callsign` and returns its path.
/// The new branch starts at the *source workspace's* HEAD, so an agent
/// delegating from inside its own worktree branches off its committed
/// state. Occupied branch/dir slots get `-2`, `-3`, … suffixes; a stale
/// slot never silently clobbers an existing checkout.
pub fn prepare(workspace: &Path, callsign: &str) -> Result<PathBuf, String> {
    let slug_base = slugify(callsign);
    if slug_base.is_empty() {
        return Err(format!("{callsign:?} produces no usable worktree name"));
    }
    let context = detect(workspace)?;
    let base = git_stdout(workspace, &["rev-parse", "--verify", "HEAD"]).map_err(|_| {
        "the repository has no commits yet — worktrees need a base commit".to_string()
    })?;

    let worktrees_root = context.main_root.join(WORKTREE_DIR);
    let mut picked: Option<(String, PathBuf)> = None;
    for n in 0..MAX_SLOTS {
        let slug = if n == 0 {
            slug_base.clone()
        } else {
            format!("{slug_base}-{}", n + 1)
        };
        let branch = format!("{BRANCH_PREFIX}{slug}");
        let branch_taken = git(
            workspace,
            &[
                "rev-parse",
                "--verify",
                "--quiet",
                &format!("refs/heads/{branch}"),
            ],
        )
        .map(|output| output.status.success())
        .unwrap_or(true); // an unanswerable probe must not reuse a slot
        if branch_taken {
            continue;
        }
        let path = worktrees_root.join(&slug);
        if path.exists() {
            continue;
        }
        picked = Some((branch, path));
        break;
    }
    let Some((branch, path)) = picked else {
        return Err(format!("no free worktree slot for {callsign:?}"));
    };

    let path_arg = path.to_string_lossy().to_string();
    git_stdout(
        &context.main_root,
        &["worktree", "add", &path_arg, "-b", &branch, &base],
    )?;
    ensure_excluded(&context.common_dir)?;
    Ok(path)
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
            let status = Command::new("git")
                .args(&args)
                .current_dir(dir)
                .status()
                .unwrap();
            assert!(status.success());
        }
        std::fs::write(dir.join("README.md"), "test").unwrap();
        for args in [vec!["add", "README.md"], vec!["commit", "-qm", "init"]] {
            let status = Command::new("git")
                .args(&args)
                .current_dir(dir)
                .status()
                .unwrap();
            assert!(status.success());
        }
    }

    #[test]
    fn slugify_keeps_alnum_and_dashes() {
        assert_eq!(slugify("Keno"), "keno");
        assert_eq!(slugify("Keno 2"), "keno-2");
        assert_eq!(slugify("  --weird/Name.. "), "weird-name");
        assert_eq!(slugify("..."), "");
    }

    #[test]
    fn scope_path_strips_managed_suffix() {
        assert_eq!(scope_path("/repo/.paintade/worktrees/keno"), "/repo");
        assert_eq!(scope_path("/repo/.paintade/worktrees/keno/"), "/repo");
        assert_eq!(
            scope_path("C:\\Repo\\.paintade\\worktrees\\keno"),
            "C:\\Repo"
        );
        // deeper nesting or a bare .paintade dir is not a worktree root
        assert_eq!(
            scope_path("/repo/.paintade/worktrees/keno/sub"),
            "/repo/.paintade/worktrees/keno/sub"
        );
        assert_eq!(scope_path("/repo/.paintade"), "/repo/.paintade");
        assert_eq!(scope_path("/repo"), "/repo");
    }

    #[test]
    fn prepare_creates_worktree_branch_and_exclude() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let path = prepare(tmp.path(), "Keno").unwrap();
        assert_eq!(
            path,
            tmp.path()
                .canonicalize()
                .unwrap()
                .join(".paintade/worktrees/keno")
        );
        assert!(path.join("README.md").is_file());
        // branch exists at the base commit
        let branch = git_stdout(tmp.path(), &["rev-parse", "paintade/keno"]).unwrap();
        let head = git_stdout(tmp.path(), &["rev-parse", "HEAD"]).unwrap();
        assert_eq!(branch, head);
        let exclude = std::fs::read_to_string(tmp.path().join(".git/info/exclude")).unwrap();
        assert!(exclude.lines().any(|line| line == EXCLUDE_LINE));
        // the managed dir stays out of git status
        let status = git_stdout(tmp.path(), &["status", "--porcelain"]).unwrap();
        assert!(status.is_empty());
    }

    #[test]
    fn prepare_suffixes_taken_slots() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let first = prepare(tmp.path(), "Keno").unwrap();
        let second = prepare(tmp.path(), "Keno").unwrap();
        assert!(second.ends_with("keno-2"));
        assert_ne!(first, second);
    }

    #[test]
    fn prepare_rejects_non_repo() {
        let tmp = TempDir::new().unwrap();
        let err = prepare(tmp.path(), "Keno").unwrap_err();
        assert!(err.contains("git"), "unexpected error: {err}");
    }

    #[test]
    fn prepare_rejects_unborn_head() {
        let tmp = TempDir::new().unwrap();
        let status = Command::new("git")
            .args(["init", "-q"])
            .current_dir(tmp.path())
            .status()
            .unwrap();
        assert!(status.success());
        let err = prepare(tmp.path(), "Keno").unwrap_err();
        assert!(err.contains("no commits"), "unexpected error: {err}");
    }

    #[test]
    fn prepare_inside_worktree_uses_main_repo() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let first = prepare(tmp.path(), "Keno").unwrap();
        // a spawn delegated from inside the first worktree lands beside it
        let second = prepare(&first, "Pico").unwrap();
        assert_eq!(
            second,
            tmp.path()
                .canonicalize()
                .unwrap()
                .join(".paintade/worktrees/pico")
        );
    }
}
