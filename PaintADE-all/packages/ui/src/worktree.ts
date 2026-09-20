/// Git worktree convention — TS mirror of `paintade-core::worktree`.
/// A worktree spawn checks out `<main repo>/.paintade/worktrees/<slug>` on
/// branch `paintade/<slug>`. The marker is deliberately self-describing so
/// project scoping and card chrome can recover the parent project without
/// extra metadata.
export const WORKTREE_MARKER = "/.paintade/worktrees/";

/// Returns the workspace path with a trailing managed-worktree segment
/// removed, so a worktree card scopes to its parent project. Only a
/// single-component remainder counts — deeper paths are left alone.
/// `worktree::scope_path` in paintade-core mirrors this exactly.
export function scopeWorkspacePath(path: string | null | undefined): string {
  if (!path) return "";
  const trimmed = path.replace(/[/\\]+$/, "");
  const unified = trimmed.replace(/\\/g, "/").toLowerCase();
  const pos = unified.lastIndexOf(WORKTREE_MARKER);
  if (pos === -1) return trimmed;
  const rest = unified.slice(pos + WORKTREE_MARKER.length);
  if (rest === "" || rest.includes("/")) return trimmed;
  return trimmed.slice(0, pos);
}

/// The worktree slug of a workspace path, or `null` when the path is not a
/// managed PaintADE worktree. Used for the card-chrome indicator.
export function worktreeSlug(workspace: string | null | undefined): string | null {
  if (!workspace) return null;
  const trimmed = workspace.replace(/[/\\]+$/, "");
  const unified = trimmed.replace(/\\/g, "/");
  const pos = unified.toLowerCase().lastIndexOf(WORKTREE_MARKER);
  if (pos === -1) return null;
  const rest = unified.slice(pos + WORKTREE_MARKER.length);
  return rest !== "" && !rest.includes("/") ? rest : null;
}
