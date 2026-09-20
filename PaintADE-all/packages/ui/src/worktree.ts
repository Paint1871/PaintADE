/// Git worktree convention — TS mirror of `paintade-core::worktree`.
/// A worktree spawn checks out `<main repo>/.paintade/worktrees/<slug>` on
/// branch `paintade/<slug>`. The marker is deliberately self-describing so
/// project scoping and card chrome can recover the parent project without
/// extra metadata. The marker itself lives in MANAGED_TAIL below.

/// A trailing `/.paintade/worktrees/<slug>` segment — case-insensitive on
/// the marker, slug captured verbatim. Anchored to the end, which matches
/// the Rust mirror's "single-component remainder" rule exactly.
/// `String#toLowerCase` is deliberately not used for matching: Unicode
/// folding can change string length ("İ".toLowerCase() is two code units),
/// which would misalign indices taken from the transformed copy.
const MANAGED_TAIL = /\/\.paintade\/worktrees\/([^/]+)$/i;

/// Returns the workspace path with a trailing managed-worktree segment
/// removed, so a worktree card scopes to its parent project. Only a
/// single-component remainder counts — deeper paths are left alone.
/// `worktree::scope_path` in paintade-core mirrors this exactly.
export function scopeWorkspacePath(path: string | null | undefined): string {
  if (!path) return "";
  const trimmed = path.replace(/[/\\]+$/, "");
  const match = MANAGED_TAIL.exec(trimmed.replace(/\\/g, "/"));
  return match ? trimmed.slice(0, match.index) : trimmed;
}

/// The worktree slug of a workspace path, or `null` when the path is not a
/// managed PaintADE worktree. Used for the card-chrome indicator.
export function worktreeSlug(workspace: string | null | undefined): string | null {
  if (!workspace) return null;
  const trimmed = workspace.replace(/[/\\]+$/, "");
  const match = MANAGED_TAIL.exec(trimmed.replace(/\\/g, "/"));
  return match ? match[1] : null;
}
