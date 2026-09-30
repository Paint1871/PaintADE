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
use std::sync::Mutex;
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

/// Serializes the probe→pick→mutate sequences in [`prepare`], [`merge`]
/// and [`prune`]. Slot choice and the managed check are snapshots of the
/// `worktree list` at one instant — a second caller in this process could
/// otherwise pick the same free slot or roll back a checkout the first
/// caller just created. Git invocations from *other* processes still
/// race; this only orders our own threads.
static WORKTREE_OP_LOCK: Mutex<()> = Mutex::new(());

fn worktree_op_guard() -> std::sync::MutexGuard<'static, ()> {
    WORKTREE_OP_LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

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
    // Separator-unify only: `\`→`/` is 1:1 in bytes, so offsets into
    // `unified` are valid slice boundaries in `trimmed`. Full Unicode
    // lowercasing is NOT safe here — `İ`/`ẞ` change byte length and would
    // misalign `pos`, panicking the slice on non-boundary offsets. The
    // marker is pure ASCII, so a byte-window compare covers case.
    let unified = trimmed.replace('\\', "/");
    let marker = WORKTREE_MARKER.as_bytes();
    let Some(pos) = unified
        .as_bytes()
        .windows(marker.len())
        .rposition(|w| w.eq_ignore_ascii_case(marker))
    else {
        return trimmed;
    };
    let rest = &unified[pos + marker.len()..];
    if rest.is_empty() || rest.contains('/') {
        return trimmed;
    }
    &trimmed[..pos]
}

/// `OpenOptions` that refuse to traverse a final-component symlink
/// (`O_NOFOLLOW` on unix; other platforms fall back to the
/// `symlink_metadata` check the caller performs first).
fn nofollow_options() -> std::fs::OpenOptions {
    let mut options = std::fs::OpenOptions::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    options
}

fn ensure_excluded(common_dir: &Path) -> Result<(), String> {
    let info = common_dir.join("info");
    std::fs::create_dir_all(&info).map_err(|_| "cannot create .git/info".to_string())?;
    let exclude = info.join("exclude");
    // Only a regular file may be appended to — a symlinked `exclude` would
    // turn the write below into a write through to an arbitrary target.
    // `symlink_metadata` inspects the link itself, not its target.
    match std::fs::symlink_metadata(&exclude) {
        Ok(meta) if !meta.file_type().is_file() => {
            return Err(".git/info/exclude is not a regular file".to_string());
        }
        Ok(_) => {}
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(format!("cannot stat .git/info/exclude: {err}")),
    }
    // Only a missing file means "no rules yet" — a real read error must not
    // masquerade as an empty file or the append below would clobber every
    // exclude rule the user already had.
    let existing = match nofollow_options()
        .read(true)
        .open(&exclude)
        .and_then(|mut file| {
            let mut content = String::new();
            std::io::Read::read_to_string(&mut file, &mut content).map(|_| content)
        }) {
        Ok(content) => content,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(err) => return Err(format!("cannot read .git/info/exclude: {err}")),
    };
    if existing.lines().any(|line| line.trim() == EXCLUDE_LINE) {
        return Ok(());
    }
    let mut content = existing;
    if !content.is_empty() && !content.ends_with('\n') {
        content.push('\n');
    }
    content.push_str(EXCLUDE_LINE);
    content.push('\n');
    nofollow_options()
        .write(true)
        .create(true)
        .truncate(true)
        .open(&exclude)
        .and_then(|mut file| std::io::Write::write_all(&mut file, content.as_bytes()))
        .map_err(|_| "cannot update .git/info/exclude".to_string())
}

/// Creates an isolated worktree for `callsign` and returns its path.
/// The new branch starts at the *source workspace's* HEAD, so an agent
/// delegating from inside its own worktree branches off its committed
/// state. Occupied branch/dir slots get `-2`, `-3`, … suffixes; a stale
/// slot never silently clobbers an existing checkout.
pub fn prepare(workspace: &Path, callsign: &str) -> Result<PathBuf, String> {
    let _guard = worktree_op_guard();
    let slug_base = slugify(callsign);
    if slug_base.is_empty() {
        return Err(format!("{callsign:?} produces no usable worktree name"));
    }
    let context = detect(workspace)?;
    let base = git_stdout(workspace, &["rev-parse", "--verify", "HEAD"]).map_err(|_| {
        "the repository has no commits yet — worktrees need a base commit".to_string()
    })?;

    check_managed_root(&context.main_root, true)?;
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
    match git_stdout(
        &context.main_root,
        &["worktree", "add", &path_arg, "-b", &branch, &base],
    ) {
        Ok(_) => {
            if let Err(err) = ensure_excluded(&context.common_dir) {
                // `add` succeeded, so the checkout and branch are provably
                // this call's own — a spawn error must not leak git state.
                // `worktree remove` takes the clean checkout, `branch -D`
                // the freed ref.
                let _ = git_stdout(&context.main_root, &["worktree", "remove", &path_arg]);
                let _ = git_stdout(&context.main_root, &["branch", "-D", &branch]);
                return Err(err);
            }
        }
        Err(err) => {
            // `add` died halfway (it reads info/exclude itself and can
            // leave `paintade/<slug>` behind). Git already reaps its own
            // admin entry and checkout dir on this path — only the
            // dangling ref is ours to delete. A worktree still registered
            // at `path` may belong to a concurrent prepare that won this
            // slot, so `worktree remove` must not run here; `branch -D`
            // refuses while the ref is checked out anywhere, which keeps
            // that winner's checkout safe.
            let _ = git_stdout(&context.main_root, &["branch", "-D", &branch]);
            return Err(err);
        }
    }
    Ok(path)
}

/// Outcome of [`prune`]: which managed worktrees were removed and which
/// were deliberately kept (with a one-word reason for the feedback line).
#[derive(Debug, Default, Clone, serde::Serialize)]
pub struct PruneReport {
    /// Slugs whose checkout was removed. The `paintade/<slug>` branch is
    /// deleted only via `git branch -d` — an unmerged tip (work the agent
    /// committed but nobody merged) keeps its branch.
    pub removed: Vec<String>,
    /// `(slug, reason)` — "open card", "dirty or locked", "not managed".
    pub kept: Vec<(String, String)>,
}

/// `git worktree list --porcelain` as `(path, branch)` pairs. Porcelain
/// blocks start with `worktree <path>`; a `branch` line follows unless the
/// checkout is detached. A new block or EOF flushes the pending entry
/// either way.
fn worktree_entries(list: &str) -> Vec<(PathBuf, Option<String>)> {
    let mut entries: Vec<(PathBuf, Option<String>)> = Vec::new();
    let mut current: Option<PathBuf> = None;
    for line in list.lines() {
        if let Some(path) = line.strip_prefix("worktree ") {
            if let Some(prev) = current.take() {
                entries.push((prev, None));
            }
            current = Some(PathBuf::from(path));
        } else if let Some(branch) = line.strip_prefix("branch ") {
            if let Some(path) = current.take() {
                entries.push((path, Some(branch.to_string())));
            }
        }
    }
    if let Some(path) = current.take() {
        entries.push((path, None));
    }
    entries
}

/// Verifies `.paintade` and `.paintade/worktrees` are real directories
/// inside the repository (never symlinks or junctions), creating them when
/// `create` is set. A symlinked root would let `git worktree add` place
/// checkouts outside the repo, where `prune` could later delete them.
fn check_managed_root(main_root: &Path, create: bool) -> Result<(), String> {
    let mut current = main_root.to_path_buf();
    for part in WORKTREE_DIR.split('/') {
        current.push(part);
        match std::fs::symlink_metadata(&current) {
            Ok(meta) if meta.is_dir() && !meta.file_type().is_symlink() => {}
            Ok(_) => return Err(format!("{} is not a plain directory", current.display())),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                if !create {
                    return Ok(());
                }
                std::fs::create_dir(&current)
                    .map_err(|_| format!("cannot create {}", current.display()))?;
            }
            Err(_) => return Err(format!("cannot inspect {}", current.display())),
        }
    }
    let root = main_root
        .canonicalize()
        .map_err(|_| "cannot resolve the repository root".to_string())?;
    let managed = current
        .canonicalize()
        .map_err(|_| "cannot resolve the worktree root".to_string())?;
    if managed.starts_with(&root) {
        Ok(())
    } else {
        Err("the managed worktree root resolves outside the repository".into())
    }
}

/// Canonical managed-worktrees root for a resolved context.
fn managed_root(context: &GitContext) -> PathBuf {
    context
        .main_root
        .join(WORKTREE_DIR)
        .canonicalize()
        .unwrap_or_else(|_| context.main_root.join(WORKTREE_DIR))
}

/// Slugs of managed checkouts: directly under `.paintade/worktrees/` AND
/// checked out on the matching `paintade/<slug>` branch.
fn managed_slugs(context: &GitContext) -> Result<Vec<String>, String> {
    let worktrees_root = managed_root(context);
    let list = git_stdout(&context.main_root, &["worktree", "list", "--porcelain"])?;
    let mut slugs = Vec::new();
    for (path, branch) in worktree_entries(&list) {
        let canonical = path.canonicalize().unwrap_or_else(|_| path.clone());
        if canonical.parent() != Some(worktrees_root.as_path()) {
            continue;
        }
        let slug = canonical
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default();
        if slug.is_empty() {
            continue;
        }
        let managed = branch
            .as_deref()
            .is_some_and(|b| b == format!("refs/heads/{BRANCH_PREFIX}{slug}"));
        if managed {
            slugs.push(slug);
        }
    }
    Ok(slugs)
}

/// `Some(reason)` when a managed checkout must be kept because it holds
/// ignored files. `git worktree remove` refuses tracked/untracked dirt on
/// its own, but *ignored* files pass that check and are silently deleted —
/// `.env` files and local credentials are exactly the data that must not
/// disappear with a cleanup. `-d` is deliberately absent: ignored
/// *directories* (`node_modules/`, `target/`, build output) are
/// regenerable, and counting them would pin nearly every used worktree —
/// the residual hole is a directory whose entire content is ignored,
/// which is accepted because real secrets overwhelmingly live as files in
/// the tracked tree. An unanswerable probe fails closed.
fn ignored_files_keep_reason(path: &Path) -> Option<&'static str> {
    match git_stdout(path, &["clean", "-nX"]) {
        Ok(out) => (!out.trim().is_empty()).then_some("ignored files"),
        Err(_) => Some("state unknown"),
    }
}

/// Removes managed worktrees under `<main repo>/.paintade/worktrees/` that
/// are clean and not backing a live card. `git worktree remove` itself
/// refuses dirty or locked checkouts, so the default path is fail-closed;
/// stale admin metadata is pruned afterwards. `live` is the set of
/// workspaces currently hosting cards — their checkouts are skipped even
/// when clean.
pub fn prune(workspace: &Path, live: &[PathBuf]) -> Result<PruneReport, String> {
    let _guard = worktree_op_guard();
    let context = detect(workspace)?;
    check_managed_root(&context.main_root, false)?;
    let worktrees_root = managed_root(&context);
    let live: Vec<PathBuf> = live
        .iter()
        .map(|p| p.canonicalize().unwrap_or_else(|_| p.clone()))
        .collect();

    let list = git_stdout(&context.main_root, &["worktree", "list", "--porcelain"])?;
    let mut report = PruneReport::default();
    for (path, branch) in worktree_entries(&list) {
        let canonical = path.canonicalize().unwrap_or_else(|_| path.clone());
        if canonical.parent() != Some(worktrees_root.as_path()) {
            continue; // not a managed checkout — never touch it
        }
        let slug = canonical
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default();
        if slug.is_empty() {
            continue;
        }
        let managed_branch = branch
            .as_deref()
            .is_some_and(|b| b == format!("refs/heads/{BRANCH_PREFIX}{slug}"));
        if !managed_branch {
            report.kept.push((slug, "not managed".to_string()));
            continue;
        }
        if live.contains(&canonical) {
            report.kept.push((slug, "open card".to_string()));
            continue;
        }
        let path_arg = canonical.to_string_lossy().to_string();
        if canonical.is_dir() {
            if let Some(reason) = ignored_files_keep_reason(&canonical) {
                report.kept.push((slug, reason.to_string()));
                continue;
            }
        }
        match git_stdout(&context.main_root, &["worktree", "remove", &path_arg]) {
            Ok(_) => {
                // Branch delete is advisory: `-d` refuses unmerged tips so
                // committed-but-unmerged agent work is never destroyed.
                let _ = git_stdout(
                    &context.main_root,
                    &["branch", "-d", &format!("{BRANCH_PREFIX}{slug}")],
                );
                report.removed.push(slug);
            }
            Err(_) => report.kept.push((slug, "dirty or locked".to_string())),
        }
    }
    // Clear stale administrative entries (dirs deleted outside git).
    let _ = git_stdout(&context.main_root, &["worktree", "prune"]);
    Ok(report)
}

/// Outcome of [`merge`]: how much landed on the main checkout and what
/// cleanup survived afterwards.
#[derive(Debug, Clone, serde::Serialize)]
pub struct MergeReport {
    /// Worktree slug whose `paintade/<slug>` branch was merged.
    pub slug: String,
    /// Commits the branch carried ahead of the main checkout (0 = the
    /// branch was already up to date).
    pub commits_merged: u32,
    /// Whether the managed checkout was removed. `false` when it backs a
    /// live card ("open card") or git refused it ("dirty or locked").
    pub worktree_removed: bool,
    /// Whether the `paintade/<slug>` branch was deleted (`-d` only — a
    /// branch still checked out somewhere stays).
    pub branch_deleted: bool,
    /// One-word reason something was kept, if anything was.
    pub kept: Option<String>,
}

/// True while the main checkout sits inside an unfinished sequencer
/// operation — a merge (`MERGE_HEAD`), cherry-pick or revert
/// (`CHERRY_PICK_HEAD`/`REVERT_HEAD`), a rebase or `git am` (the
/// `rebase-merge`/`rebase-apply` state dirs) or an uncommitted
/// `merge --squash` (`SQUASH_MSG`). `merge --abort`'s `reset --merge`
/// would discard the staged resolution those states protect, so `merge`
/// refuses while any is present. An unanswerable probe fails closed —
/// refusing is always safe.
fn sequencer_in_progress(main_root: &Path) -> bool {
    for head in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"] {
        if git(main_root, &["rev-parse", "--verify", "--quiet", head])
            .map(|output| output.status.success())
            .unwrap_or(true)
        {
            return true;
        }
    }
    for state_path in ["rebase-merge", "rebase-apply", "SQUASH_MSG"] {
        // `--git-path` resolves inside the worktree's own git dir, so the
        // probe stays correct from a linked checkout too.
        match git_stdout(main_root, &["rev-parse", "--git-path", state_path]) {
            Ok(path) => {
                if main_root.join(path).exists() {
                    return true;
                }
            }
            Err(_) => return true,
        }
    }
    false
}

/// Merges `paintade/<slug>` into the main checkout's current branch — the
/// "land it" step of the worktree lifecycle. `slug` may be omitted when
/// exactly one managed worktree exists. Safety is git's own: a merge
/// conflict or a dirty-checkout overlap aborts the merge and restores the
/// pre-merge state, the worktree removal refuses dirty/locked checkouts,
/// live card workspaces are never touched, and the branch is deleted via
/// `-d` only.
pub fn merge(
    workspace: &Path,
    slug: Option<&str>,
    live: &[PathBuf],
) -> Result<MergeReport, String> {
    let _guard = worktree_op_guard();
    let context = detect(workspace)?;
    check_managed_root(&context.main_root, false)?;
    let slug = match slug {
        Some(raw) => {
            let slug = slugify(raw);
            if slug.is_empty() {
                return Err(format!("{raw:?} produces no usable worktree name"));
            }
            // An explicit name must still resolve to a managed checkout —
            // otherwise any hand-made `paintade/<slug>` branch would enter
            // the merge-and-cleanup pipeline without a worktree behind it.
            let managed = managed_slugs(&context)?;
            if !managed.iter().any(|candidate| candidate == &slug) {
                return Err(format!(
                    "no managed worktree named {slug}{}",
                    if managed.is_empty() {
                        String::new()
                    } else {
                        format!(" — managed: {}", managed.join(", "))
                    }
                ));
            }
            slug
        }
        None => {
            let candidates = managed_slugs(&context)?;
            match candidates.len() {
                0 => return Err("no managed worktrees to merge".to_string()),
                1 => candidates.into_iter().next().unwrap_or_default(),
                _ => {
                    return Err(format!(
                        "more than one worktree — name one: {}",
                        candidates.join(", ")
                    ))
                }
            }
        }
    };
    let branch = format!("{BRANCH_PREFIX}{slug}");
    git_stdout(
        &context.main_root,
        &["rev-parse", "--verify", &format!("refs/heads/{branch}")],
    )
    .map_err(|_| format!("no paintade branch named {branch}"))?;
    let commits_merged = git_stdout(
        &context.main_root,
        &["rev-list", "--count", &format!("HEAD..{branch}")],
    )
    .ok()
    .and_then(|s| s.parse::<u32>().ok())
    .unwrap_or(0);

    // A sequencer operation already in progress must never reach the
    // `--abort` cleanup below: aborting would discard the user's own
    // staged resolution. Refuse while merge/cherry-pick/revert/rebase
    // state exists; an unanswerable probe fails closed.
    if sequencer_in_progress(&context.main_root) {
        return Err(
            "a git operation is already in progress in the checkout — finish or abort it first"
                .to_string(),
        );
    }

    // `--no-edit`: no tty ever exists behind the dock. On any failure —
    // conflict, dirty-overlap refusal — `--abort` restores the pre-merge
    // tree so the checkout never sits in a half-merged state. This abort is
    // only safe because the probe above guarantees the merge state, when
    // present, belongs to THIS merge — and that no foreign staged work sits
    // in the index for `reset --merge` to eat.
    if let Err(err) = git_stdout(&context.main_root, &["merge", "--no-edit", &branch]) {
        let _ = git_stdout(&context.main_root, &["merge", "--abort"]);
        return Err(format!("merge failed, working tree restored: {err}"));
    }

    // The merge landed. Now clean up what it made redundant: remove the
    // managed checkout unless it backs a live card or is dirty/locked,
    // then drop the merged branch (`-d` also refuses while the branch is
    // still checked out anywhere).
    let live: Vec<PathBuf> = live
        .iter()
        .map(|p| p.canonicalize().unwrap_or_else(|_| p.clone()))
        .collect();
    let wt_path = managed_root(&context).join(&slug);
    let canonical_wt = wt_path.canonicalize().unwrap_or_else(|_| wt_path.clone());
    let mut worktree_removed = false;
    let mut kept: Option<String> = None;
    if canonical_wt.is_dir() {
        if live.contains(&canonical_wt) {
            kept = Some("open card".to_string());
        } else if let Some(reason) = ignored_files_keep_reason(&canonical_wt) {
            kept = Some(reason.to_string());
        } else {
            let path_arg = canonical_wt.to_string_lossy().to_string();
            match git_stdout(&context.main_root, &["worktree", "remove", &path_arg]) {
                Ok(_) => worktree_removed = true,
                Err(_) => kept = Some("dirty or locked".to_string()),
            }
        }
    }
    let branch_deleted = git_stdout(&context.main_root, &["branch", "-d", &branch]).is_ok();
    if !branch_deleted && kept.is_none() {
        kept = Some("branch kept".to_string());
    }
    let _ = git_stdout(&context.main_root, &["worktree", "prune"]);
    Ok(MergeReport {
        slug,
        commits_merged,
        worktree_removed,
        branch_deleted,
        kept,
    })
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
        // Non-ASCII prefixes must not shift the slice boundary — a naive
        // `to_lowercase()` copy would misalign `pos` (İ folds to two
        // codepoints) and panic on a non-char-boundary slice.
        assert_eq!(
            scope_path("/Users/İnanç/repo/.paintade/worktrees/keno"),
            "/Users/İnanç/repo"
        );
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
    fn concurrent_prepares_take_distinct_slots() {
        // The pick→add sequence runs under a process-wide lock: racing
        // prepares for the same callsign must serialize into suffixed
        // slots instead of failing on "branch exists" — or worse,
        // rolling back the winner's fresh checkout.
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let mut handles = Vec::new();
        for _ in 0..4 {
            let repo = tmp.path().to_path_buf();
            handles.push(std::thread::spawn(move || prepare(&repo, "Keno")));
        }
        let mut names: Vec<String> = handles
            .into_iter()
            .map(|handle| {
                handle
                    .join()
                    .unwrap()
                    .unwrap()
                    .file_name()
                    .unwrap()
                    .to_string_lossy()
                    .to_string()
            })
            .collect();
        names.sort();
        assert_eq!(names, ["keno", "keno-2", "keno-3", "keno-4"]);
    }

    #[cfg(unix)]
    #[test]
    fn prepare_rejects_symlinked_managed_root() {
        let tmp = tempfile::tempdir().unwrap();
        init_repo(tmp.path());
        let outside = tempfile::tempdir().unwrap();
        std::fs::create_dir(tmp.path().join(".paintade")).unwrap();
        std::os::unix::fs::symlink(outside.path(), tmp.path().join(".paintade/worktrees")).unwrap();
        assert!(prepare(tmp.path(), "Keno").is_err());
        assert!(prune(tmp.path(), &[]).is_err());
        assert_eq!(std::fs::read_dir(outside.path()).unwrap().count(), 0);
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

    #[test]
    fn prune_removes_clean_keeps_dirty_and_live() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let clean = prepare(tmp.path(), "Keno").unwrap();
        let dirty = prepare(tmp.path(), "Pico").unwrap();
        std::fs::write(dirty.join("dirty.txt"), "x").unwrap();
        let live = prepare(tmp.path(), "Rumi").unwrap();

        let report = prune(tmp.path(), std::slice::from_ref(&live)).unwrap();
        assert_eq!(report.removed, vec!["keno".to_string()]);
        let kept: Vec<(&str, &str)> = report
            .kept
            .iter()
            .map(|(s, r)| (s.as_str(), r.as_str()))
            .collect();
        assert!(kept.contains(&("pico", "dirty or locked")));
        assert!(kept.contains(&("rumi", "open card")));
        assert!(!clean.exists());
        assert!(dirty.exists());
        assert!(live.exists());
        // The merged branch goes with the checkout; the dirty one's stays.
        assert!(git_stdout(
            tmp.path(),
            &[
                "rev-parse",
                "--verify",
                "--quiet",
                "refs/heads/paintade/keno"
            ]
        )
        .is_err());
        assert!(git_stdout(
            tmp.path(),
            &[
                "rev-parse",
                "--verify",
                "--quiet",
                "refs/heads/paintade/pico"
            ]
        )
        .is_ok());
    }

    #[test]
    fn prune_ignores_foreign_worktrees() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        // A worktree outside .paintade/worktrees — same branch prefix must
        // not be enough to manage it.
        let foreign = tmp.path().join("elsewhere");
        assert!(Command::new("git")
            .args([
                "worktree",
                "add",
                foreign.to_str().unwrap(),
                "-b",
                "paintade/foreign"
            ])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());
        let report = prune(tmp.path(), &[]).unwrap();
        assert!(report.removed.is_empty() && report.kept.is_empty());
        assert!(foreign.exists());
    }

    #[test]
    fn prune_rejects_non_repo() {
        let tmp = TempDir::new().unwrap();
        assert!(prune(tmp.path(), &[]).is_err());
    }

    /// `git worktree remove` only refuses tracked/untracked dirt — ignored
    /// files (`.env`, local credentials) would be deleted without a word.
    /// Prune must keep a checkout that still holds any.
    #[test]
    fn prune_and_merge_keep_worktrees_with_ignored_files() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        commit_file(tmp.path(), ".gitignore", "secret.env\nbuild-out/\n");
        let ignored = prepare(tmp.path(), "Keno").unwrap();
        std::fs::write(ignored.join("secret.env"), "TOKEN=1").unwrap();
        let clean = prepare(tmp.path(), "Pico").unwrap();
        // An ignored *directory* of regenerable output is not a keep
        // reason — counting it would pin every checkout that ran a build.
        let artifacts = prepare(tmp.path(), "Rex").unwrap();
        std::fs::create_dir_all(artifacts.join("build-out")).unwrap();
        std::fs::write(artifacts.join("build-out/app.o"), "obj").unwrap();

        let report = prune(tmp.path(), &[]).unwrap();
        let mut removed = report.removed.clone();
        removed.sort();
        assert_eq!(removed, vec!["pico".to_string(), "rex".to_string()]);
        let kept: Vec<(&str, &str)> = report
            .kept
            .iter()
            .map(|(s, r)| (s.as_str(), r.as_str()))
            .collect();
        assert!(kept.contains(&("keno", "ignored files")), "kept={kept:?}");
        assert!(ignored.join("secret.env").is_file());
        assert!(!clean.exists());
        assert!(!artifacts.exists());

        // `wt: merge` lands the branch but must not delete the checkout
        // holding the ignored file either.
        commit_file(&ignored, "agent.txt", "work");
        let report = merge(tmp.path(), Some("keno"), &[]).unwrap();
        assert_eq!(report.commits_merged, 1);
        assert!(!report.worktree_removed);
        assert_eq!(report.kept.as_deref(), Some("ignored files"));
        assert!(ignored.join("secret.env").is_file());
    }

    fn commit_file(dir: &Path, name: &str, content: &str) {
        std::fs::write(dir.join(name), content).unwrap();
        for args in [vec!["add", name], vec!["commit", "-qm", name]] {
            assert!(Command::new("git")
                .args(&args)
                .current_dir(dir)
                .status()
                .unwrap()
                .success());
        }
    }

    #[test]
    fn merge_lands_commits_then_removes_checkout_and_branch() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let wt = prepare(tmp.path(), "Keno").unwrap();
        commit_file(&wt, "agent.txt", "work");

        let report = merge(tmp.path(), Some("keno"), &[]).unwrap();
        assert_eq!(report.slug, "keno");
        assert_eq!(report.commits_merged, 1);
        assert!(report.worktree_removed && report.branch_deleted);
        assert!(report.kept.is_none());
        assert_eq!(
            std::fs::read_to_string(tmp.path().join("agent.txt")).unwrap(),
            "work"
        );
        assert!(!wt.exists());
        assert!(git_stdout(
            tmp.path(),
            &[
                "rev-parse",
                "--verify",
                "--quiet",
                "refs/heads/paintade/keno"
            ]
        )
        .is_err());
    }

    #[test]
    fn merge_conflict_aborts_and_keeps_everything() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let wt = prepare(tmp.path(), "Keno").unwrap();
        commit_file(&wt, "README.md", "agent version");
        commit_file(tmp.path(), "README.md", "main version");

        let err = merge(tmp.path(), Some("keno"), &[]).unwrap_err();
        assert!(err.contains("merge failed"), "unexpected error: {err}");
        // `--abort` restored the pre-merge tree — no conflict markers, no
        // merge state, and the branch plus checkout survive untouched.
        assert_eq!(
            std::fs::read_to_string(tmp.path().join("README.md")).unwrap(),
            "main version"
        );
        assert!(wt.exists());
        assert!(git_stdout(
            tmp.path(),
            &[
                "rev-parse",
                "--verify",
                "--quiet",
                "refs/heads/paintade/keno"
            ]
        )
        .is_ok());
        let status = git_stdout(tmp.path(), &["status", "--porcelain"]).unwrap();
        assert!(status.is_empty(), "left-over merge state: {status}");
    }

    #[test]
    fn merge_refuses_while_a_merge_is_in_progress() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let wt = prepare(tmp.path(), "Keno").unwrap();
        commit_file(&wt, "agent.txt", "work");
        // The user's own in-progress merge: a conflicting `other` branch,
        // conflicted `git merge`, then a staged resolution that must not
        // be discarded by a failed `wt: merge`.
        let main = git_stdout(tmp.path(), &["branch", "--show-current"]).unwrap();
        assert!(Command::new("git")
            .args(["checkout", "-qb", "other"])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());
        commit_file(tmp.path(), "README.md", "other version");
        assert!(Command::new("git")
            .args(["checkout", "-q", &main])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());
        commit_file(tmp.path(), "README.md", "main version");
        assert!(!Command::new("git")
            .args(["merge", "--no-edit", "other"])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());
        std::fs::write(tmp.path().join("README.md"), "user resolution").unwrap();
        assert!(Command::new("git")
            .args(["add", "README.md"])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());

        let err = merge(tmp.path(), Some("keno"), &[]).unwrap_err();
        assert!(err.contains("in progress"), "unexpected error: {err}");
        // Nothing was aborted: MERGE_HEAD and the staged resolution
        // survive exactly as the user left them.
        assert!(git_stdout(
            tmp.path(),
            &["rev-parse", "--verify", "--quiet", "MERGE_HEAD"]
        )
        .is_ok());
        assert_eq!(
            std::fs::read_to_string(tmp.path().join("README.md")).unwrap(),
            "user resolution"
        );
        assert!(wt.exists());
    }

    #[test]
    fn merge_refuses_while_a_cherry_pick_is_in_progress() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let wt = prepare(tmp.path(), "Keno").unwrap();
        commit_file(&wt, "agent.txt", "work");
        // The same hazard through a different state: a conflicting
        // cherry-pick with a staged resolution must not be eaten by the
        // merge's `--abort` cleanup either.
        let main = git_stdout(tmp.path(), &["branch", "--show-current"]).unwrap();
        assert!(Command::new("git")
            .args(["checkout", "-qb", "side"])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());
        commit_file(tmp.path(), "README.md", "side version");
        let side_head = git_stdout(tmp.path(), &["rev-parse", "HEAD"]).unwrap();
        assert!(Command::new("git")
            .args(["checkout", "-q", &main])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());
        commit_file(tmp.path(), "README.md", "main version");
        assert!(!Command::new("git")
            .args(["cherry-pick", side_head.as_str()])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());
        std::fs::write(tmp.path().join("README.md"), "user resolution").unwrap();
        assert!(Command::new("git")
            .args(["add", "README.md"])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());

        let err = merge(tmp.path(), Some("keno"), &[]).unwrap_err();
        assert!(err.contains("in progress"), "unexpected error: {err}");
        assert!(git_stdout(
            tmp.path(),
            &["rev-parse", "--verify", "--quiet", "CHERRY_PICK_HEAD"]
        )
        .is_ok());
        assert_eq!(
            std::fs::read_to_string(tmp.path().join("README.md")).unwrap(),
            "user resolution"
        );
        assert!(wt.exists());
    }

    #[test]
    fn merge_keeps_live_card_worktree() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let wt = prepare(tmp.path(), "Keno").unwrap();
        commit_file(&wt, "agent.txt", "work");

        let report = merge(tmp.path(), Some("keno"), std::slice::from_ref(&wt)).unwrap();
        assert_eq!(report.commits_merged, 1);
        assert!(!report.worktree_removed);
        assert!(!report.branch_deleted); // still checked out in the live card
        assert_eq!(report.kept.as_deref(), Some("open card"));
        assert!(wt.join("agent.txt").is_file());
    }

    #[test]
    fn merge_without_slug_uses_the_single_candidate() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        prepare(tmp.path(), "Keno").unwrap();
        let report = merge(tmp.path(), None, &[]).unwrap();
        assert_eq!(report.slug, "keno");

        prepare(tmp.path(), "Pico").unwrap();
        prepare(tmp.path(), "Rumi").unwrap();
        let err = merge(tmp.path(), None, &[]).unwrap_err();
        assert!(
            err.contains("pico") && err.contains("rumi"),
            "unexpected error: {err}"
        );
    }

    #[test]
    fn merge_rejects_unknown_and_dirty_input() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        assert!(merge(tmp.path(), None, &[]).is_err());
        let err = merge(tmp.path(), Some("!!!"), &[]).unwrap_err();
        assert!(err.contains("no usable"), "unexpected error: {err}");
        let err = merge(tmp.path(), Some("nope"), &[]).unwrap_err();
        assert!(
            err.contains("no managed worktree"),
            "unexpected error: {err}"
        );
    }

    #[test]
    fn merge_rejects_hand_made_paintade_branch() {
        // A `paintade/<slug>` branch without a managed checkout must not
        // enter the merge-and-cleanup pipeline — the branch prefix alone is
        // not proof the worktree is ours.
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        assert!(Command::new("git")
            .args(["branch", "paintade/rogue"])
            .current_dir(tmp.path())
            .status()
            .unwrap()
            .success());
        let err = merge(tmp.path(), Some("rogue"), &[]).unwrap_err();
        assert!(
            err.contains("no managed worktree"),
            "unexpected error: {err}"
        );
    }

    #[test]
    fn prepare_rolls_back_branch_when_add_fails_midway() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        // `.git/info/exclude` as a directory makes `git worktree add` itself
        // die after it already created `paintade/keno` — prepare must not
        // leave that branch behind.
        let exclude = tmp.path().join(".git/info/exclude");
        if exclude.is_file() {
            std::fs::remove_file(&exclude).unwrap();
        }
        std::fs::create_dir(&exclude).unwrap();
        let err = prepare(tmp.path(), "Keno").unwrap_err();
        assert!(err.contains("git"), "unexpected error: {err}");
        assert!(!tmp.path().join(".paintade/worktrees/keno").exists());
        assert!(git_stdout(
            tmp.path(),
            &[
                "rev-parse",
                "--verify",
                "--quiet",
                "refs/heads/paintade/keno"
            ]
        )
        .is_err());
    }

    #[cfg(unix)]
    #[test]
    fn prepare_rolls_back_checkout_when_exclude_update_fails() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        // A read-only exclude lets `worktree add` (which only reads it)
        // succeed but fails our append — prepare must remove the fresh
        // checkout and branch instead of leaving them behind.
        let exclude = tmp.path().join(".git/info/exclude");
        std::fs::write(&exclude, "# user rules\n").unwrap();
        std::fs::set_permissions(&exclude, std::fs::Permissions::from_mode(0o444)).unwrap();
        let err = prepare(tmp.path(), "Keno").unwrap_err();
        std::fs::set_permissions(&exclude, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(err.contains("exclude"), "unexpected error: {err}");
        assert!(!tmp.path().join(".paintade/worktrees/keno").exists());
        assert!(git_stdout(
            tmp.path(),
            &[
                "rev-parse",
                "--verify",
                "--quiet",
                "refs/heads/paintade/keno"
            ]
        )
        .is_err());
        // and the user's file content survived untouched
        assert_eq!(std::fs::read_to_string(&exclude).unwrap(), "# user rules\n");
    }

    #[cfg(unix)]
    #[test]
    fn ensure_excluded_preserves_file_on_read_error() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let exclude = tmp.path().join(".git/info/exclude");
        std::fs::write(&exclude, "*.secret\n").unwrap();
        std::fs::set_permissions(&exclude, std::fs::Permissions::from_mode(0o000)).unwrap();
        let err = ensure_excluded(&tmp.path().join(".git")).unwrap_err();
        std::fs::set_permissions(&exclude, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(err.contains("cannot read"), "unexpected error: {err}");
        // A read failure must not rewrite the file as if it were empty.
        assert_eq!(std::fs::read_to_string(&exclude).unwrap(), "*.secret\n");
    }

    #[cfg(unix)]
    #[test]
    fn ensure_excluded_refuses_a_symlink() {
        let tmp = TempDir::new().unwrap();
        init_repo(tmp.path());
        let victim = tmp.path().join("victim.txt");
        std::fs::write(&victim, "victim\n").unwrap();
        // `git init` ships a default info/exclude — replace it with a link.
        let exclude = tmp.path().join(".git/info/exclude");
        std::fs::remove_file(&exclude).unwrap();
        std::os::unix::fs::symlink(&victim, &exclude).unwrap();

        let err = ensure_excluded(&tmp.path().join(".git")).unwrap_err();
        assert!(err.contains("regular file"), "unexpected error: {err}");
        // The append must never travel through the link to the target.
        assert_eq!(std::fs::read_to_string(&victim).unwrap(), "victim\n");
        assert!(exclude.symlink_metadata().unwrap().file_type().is_symlink());
    }
}
