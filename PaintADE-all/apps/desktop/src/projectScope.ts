/// `ProjectWindowScope::is_visible` parity: on the projectless default page
/// every card stays visible; on a project page only cards whose workspace
/// resolves to that project are shown. Project paths are canonicalized when
/// the host registers them, so a normalized string compare is enough — the
/// host applies the same lowercase comparison.
import { scopeWorkspacePath } from "@paintade/ui";

export function normalizeProjectPath(value: string | null | undefined): string {
  return (value ?? "")
    .replace(/\\/g, "/")
    .replace(/\/+$/, "")
    .toLocaleLowerCase();
}

export function agentVisibleInProject(
  workspace: string | null | undefined,
  current: string | null | undefined,
): boolean {
  if (current == null) return true;
  // A managed git worktree (`<repo>/.paintade/worktrees/<slug>`) scopes to
  // its parent project — `worktree::scope_path` applies the same strip
  // host-side.
  return (
    normalizeProjectPath(scopeWorkspacePath(workspace))
    === normalizeProjectPath(scopeWorkspacePath(current))
  );
}
