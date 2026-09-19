import { useEffect, useState } from "react";
import { agendaNext, isTauri } from "./pty";

/// Ambient agenda chip in the bottom-right canvas corner — the next
/// calendar event from the host probe (EventKit on macOS, `khal` on
/// Linux), polled on a slow 90s cadence while `agendaEnabled` is on.
/// Hides entirely when the setting is off, no source exists, or nothing
/// is scheduled.
const POLL_MS = 90_000;

export function AgendaChip({ enabled }: { enabled: boolean }) {
  const [line, setLine] = useState<string | null>(null);

  useEffect(() => {
    if (!isTauri() || !enabled) {
      setLine(null);
      return;
    }
    let disposed = false;
    const poll = () => {
      void agendaNext()
        .then((next) => { if (!disposed) setLine(next); })
        .catch(() => { if (!disposed) setLine(null); });
    };
    poll();
    const timer = window.setInterval(poll, POLL_MS);
    return () => { disposed = true; window.clearInterval(timer); };
  }, [enabled]);

  if (!line) return null;
  return (
    <div className="agenda-chip" role="note" aria-label={`Next event: ${line}`} title={line}>
      <span className="agenda-chip-icon" aria-hidden="true">◷</span>
      <span className="agenda-chip-text">{line}</span>
    </div>
  );
}
