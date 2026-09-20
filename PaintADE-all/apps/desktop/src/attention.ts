/// Session-only attention inbox state: agent-raised OSC notifications.
/// Waiting agents are not items here — they are derived live from
/// `agent://activity` and clear themselves when the agent moves on.

export type AttentionItem = {
  id: string;
  agentId: string;
  agentName: string;
  title: string;
  body: string;
  time: number;
};

const MAX_ITEMS = 20;
const DEDUPE_MS = 5_000;

/// Newest-first list. An identical agent+body within a few seconds
/// collapses into one row — a loop printing `OSC 9` must not flood the
/// inbox. Old rows drop off the tail past the cap.
export function pushAttention(items: AttentionItem[], item: AttentionItem): AttentionItem[] {
  const rest = items.filter(
    (existing) =>
      existing.agentId !== item.agentId ||
      existing.body !== item.body ||
      item.time - existing.time >= DEDUPE_MS,
  );
  return [item, ...rest].slice(0, MAX_ITEMS);
}
