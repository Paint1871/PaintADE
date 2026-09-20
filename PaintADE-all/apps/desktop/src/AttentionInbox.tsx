import { useEffect, useState } from "react";
import type { AgentCard } from "@paintade/protocol";
import type { AttentionItem } from "./attention";

type Props = {
  waiting: AgentCard[];
  items: AttentionItem[];
  onFocus: (agentId: string) => void;
  onDismiss: (id: string) => void;
  onClear: () => void;
};

const timeLabel = (time: number) =>
  new Date(time).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });

/// Aggregated attention surface — the per-card waiting badge plus
/// agent-raised OSC notifications in one place (Warp's notification
/// mailbox, adapted to cards instead of tabs). Renders only while at
/// least one row needs attention; click a row to jump to its card.
export function AttentionInbox({ waiting, items, onFocus, onDismiss, onClear }: Props) {
  const [open, setOpen] = useState(false);
  const count = waiting.length + items.length;

  useEffect(() => {
    if (count === 0) setOpen(false);
  }, [count]);

  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") setOpen(false);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [open]);

  if (count === 0) return null;
  return (
    <>
      {open ? <div className="attention-backdrop" role="presentation" onMouseDown={() => setOpen(false)} /> : null}
      <button
        type="button"
        className="attention-chip"
        aria-label={`${count} card${count === 1 ? "" : "s"} need attention`}
        aria-expanded={open}
        onClick={() => setOpen((value) => !value)}
      >
        <span className="attention-chip-dot" aria-hidden="true" />
        {count}
      </button>
      {open ? (
        <div className="attention-popover" role="dialog" aria-label="Attention inbox">
          <div className="attention-popover-head">
            <span>NEEDS ATTENTION</span>
            {items.length > 0 ? (
              <button type="button" className="attention-clear" onClick={onClear}>Clear all</button>
            ) : null}
          </div>
          <div className="attention-list">
            {waiting.map((agent) => (
              <button
                type="button"
                key={`waiting:${agent.id}`}
                className="attention-item"
                onClick={() => { onFocus(agent.id); setOpen(false); }}
              >
                <span className="attention-item-dot" aria-hidden="true" />
                <span className="attention-item-text">
                  <span className="attention-item-title">{agent.name}</span>
                  <span className="attention-item-body">waiting for input</span>
                </span>
              </button>
            ))}
            {items.map((item) => (
              <button
                type="button"
                key={item.id}
                className="attention-item"
                onClick={() => { onFocus(item.agentId); onDismiss(item.id); setOpen(false); }}
              >
                <span className="attention-item-dot" aria-hidden="true" />
                <span className="attention-item-text">
                  <span className="attention-item-title">{item.title || item.agentName}</span>
                  <span className="attention-item-body">{item.body || "sent a notification"}</span>
                </span>
                <span className="attention-item-time">{timeLabel(item.time)}</span>
              </button>
            ))}
          </div>
        </div>
      ) : null}
    </>
  );
}
