import { useEffect, useRef, useState } from "react";

export type FeedbackEntry = {
  id: string;
  input: string;
  source: string;
  state: string;
  detail: string;
  targetName?: string;
  peerMessageID?: string;
  createdAt: number;
};

export type FeedbackStripProps = {
  entries: FeedbackEntry[];
  initiallyExpanded?: boolean;
};

function stateLabel(state: string) {
  return state.toLocaleUpperCase() || "READY";
}

/// BitLife's event log is the model: every line carries a small kind icon
/// so the feed scans by shape, not only by color. Mono glyphs keep the
/// terminal register — deliberately no emoji.
function stateGlyph(state: string) {
  switch (state) {
    case "routing":
    case "starting":
      return "▸";
    case "queued":
    case "delivering":
    case "delivered":
      return "→";
    case "working":
      return "…";
    case "confirmation":
      return "?";
    case "partial":
      return "!";
    case "failed":
    case "error":
      return "✕";
    case "cancelled":
    case "expired":
      return "–";
    case "info":
    case "voice":
    case "voice-you":
      return "·";
    default:
      return "✓";
  }
}

function stateTone(state: string) {
  switch (state) {
    case "routing":
    case "delivering":
      return "var(--pa-accent-cyan)";
    case "confirmation":
    case "cancelled":
    case "expired":
    case "partial":
      return "var(--pa-accent-amber)";
    case "queued":
    case "delivered":
      return "var(--pa-accent-blue)";
    case "working":
      return "var(--pa-accent-purple)";
    case "failed":
    case "error":
      return "var(--pa-accent-red)";
    default:
      return "var(--pa-accent-mint)";
  }
}

function short(value: string, limit: number) {
  const oneLine = value.replace(/\n/g, " ");
  return oneLine.length > limit ? `${oneLine.slice(0, limit - 1)}…` : oneLine;
}

function age(createdAt: number) {
  const seconds = Math.max(0, Math.round((Date.now() - createdAt) / 1000));
  return seconds < 60 ? `${seconds}s` : `${Math.floor(seconds / 60)}m`;
}

export function FeedbackStrip({ entries, initiallyExpanded = false }: FeedbackStripProps) {
  const [expanded, setExpanded] = useState(initiallyExpanded);
  const wrapRef = useRef<HTMLDivElement>(null);
  const latest = entries[0];
  const summary = latest
    ? `${stateGlyph(latest.state)} ${stateLabel(latest.state)}  ·  ${latest.source}${latest.targetName ? ` → ${latest.targetName}` : ""}  ·  ${short(latest.detail, 58)}`
    : "COMMAND FEEDBACK  ·  ready";
  const tone = latest ? stateTone(latest.state) : undefined;

  // Esc or a click anywhere outside the strip collapses the history —
  // same dismiss contract as the command-suggestions surface.
  useEffect(() => {
    if (!expanded) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") setExpanded(false);
    };
    const onPointerDown = (event: PointerEvent) => {
      const wrap = wrapRef.current;
      if (wrap && !wrap.contains(event.target as Node)) setExpanded(false);
    };
    window.addEventListener("keydown", onKey);
    window.addEventListener("pointerdown", onPointerDown, true);
    return () => {
      window.removeEventListener("keydown", onKey);
      window.removeEventListener("pointerdown", onPointerDown, true);
    };
  }, [expanded]);

  // Row ages read off Date.now() — re-render on a slow tick while the
  // history is open so the "…s/…m" column cannot go stale.
  const [, setAgeTick] = useState(0);
  useEffect(() => {
    if (!expanded) return;
    const timer = window.setInterval(() => setAgeTick((tick) => tick + 1), 15_000);
    return () => window.clearInterval(timer);
  }, [expanded]);

  return (
    <div className={`pa-feedback-wrap${expanded ? " is-expanded" : ""}`} ref={wrapRef}>
      {expanded ? (
        <div className="pa-feedback-history" role="log" aria-label="Command feedback history">
          {entries.slice(0, 8).map((entry) => (
            <div className="pa-feedback-row" key={entry.id}>
              <span className="pa-feedback-dot" style={{ background: stateTone(entry.state) }} />
              <span className="pa-feedback-row-text">
                {`${stateGlyph(entry.state)} ${stateLabel(entry.state).padEnd(14, " ")} ${entry.source.padEnd(12, " ")} ${short(entry.detail, 48)}${entry.targetName ? ` → ${entry.targetName}` : ""}`}
              </span>
              <span className="pa-feedback-age">{age(entry.createdAt)}</span>
            </div>
          ))}
          {entries.length > 8 ? <div className="pa-feedback-more">+ {entries.length - 8} more entries</div> : null}
        </div>
      ) : null}
      <button
        type="button"
        className={`pa-feedback${expanded ? " is-expanded" : ""}`}
        style={tone ? { color: tone } : undefined}
        title={latest?.input || undefined}
        aria-expanded={expanded}
        aria-label="Show command feedback"
        onClick={() => setExpanded((current) => !current)}
      >
        {summary}
      </button>
    </div>
  );
}
