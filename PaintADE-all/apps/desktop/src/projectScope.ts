/// `ProjectWindowScope::is_visible` parity: on the projectless default page
/// every card stays visible; on a project page only cards whose workspace
/// resolves to that project are shown. Project paths are canonicalized when
/// the host registers them, so a normalized string compare is enough — the
/// host applies the same lowercase comparison.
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
  return normalizeProjectPath(workspace) === normalizeProjectPath(current);
}
