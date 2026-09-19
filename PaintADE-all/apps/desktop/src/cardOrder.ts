import type { WorkspaceSnapshot } from "@paintade/protocol";

/// Z-order merge for `workspace://snapshot`: cards keep their relative raise
/// order, vanished cards drop out, and new cards append on top. Agents,
/// browsers and editors share one stacking order — leaving out a card kind
/// used to evict a raised editor from `order` on every host snapshot, which
/// silently dropped it behind the agent cards.
export function cardIds(snapshot: WorkspaceSnapshot): string[] {
  return [
    ...snapshot.agents.map((agent) => agent.id),
    ...snapshot.browsers.map((browser) => browser.id),
    ...snapshot.editors.map((editor) => editor.id),
  ];
}

export function mergeCardOrder(current: string[], snapshot: WorkspaceSnapshot): string[] {
  const ids = cardIds(snapshot);
  const live = new Set(ids);
  return [...current.filter((id) => live.has(id)), ...ids.filter((id) => !current.includes(id))];
}
