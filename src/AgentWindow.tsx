import { useRef } from "react";
import { X } from "lucide-react";
import type { Provider } from "./providers";

export type AgentStatus = "running" | "waiting" | "done" | "error";

export interface AgentWindowData {
  id: string;
  provider: Provider;
  name: string;
  x: number;
  y: number;
  width: number;
  height: number;
  z: number;
  status: AgentStatus;
  output: string[];
}

interface AgentWindowProps {
  win: AgentWindowData;
  focused: boolean;
  onFocus: (id: string) => void;
  onClose: (id: string) => void;
  onMove: (id: string, x: number, y: number) => void;
  onResize: (id: string, width: number, height: number) => void;
}

export function AgentWindow({
  win,
  focused,
  onFocus,
  onClose,
  onMove,
  onResize,
}: AgentWindowProps) {
  const Icon = win.provider.icon;

  const dragState = useRef<{
    startX: number;
    startY: number;
    origX: number;
    origY: number;
  } | null>(null);

  const resizeState = useRef<{
    startX: number;
    startY: number;
    origW: number;
    origH: number;
  } | null>(null);

  function handleTitlePointerDown(e: React.PointerEvent<HTMLElement>) {
    dragState.current = {
      startX: e.clientX,
      startY: e.clientY,
      origX: win.x,
      origY: win.y,
    };
    e.currentTarget.setPointerCapture(e.pointerId);
  }

  function handleTitlePointerMove(e: React.PointerEvent<HTMLElement>) {
    if (!dragState.current) return;
    onMove(
      win.id,
      dragState.current.origX + (e.clientX - dragState.current.startX),
      dragState.current.origY + (e.clientY - dragState.current.startY),
    );
  }

  function handleTitlePointerUp(e: React.PointerEvent<HTMLElement>) {
    dragState.current = null;
    e.currentTarget.releasePointerCapture(e.pointerId);
  }

  function handleResizePointerDown(e: React.PointerEvent<HTMLElement>) {
    e.stopPropagation();
    resizeState.current = {
      startX: e.clientX,
      startY: e.clientY,
      origW: win.width,
      origH: win.height,
    };
    e.currentTarget.setPointerCapture(e.pointerId);
  }

  function handleResizePointerMove(e: React.PointerEvent<HTMLElement>) {
    if (!resizeState.current) return;
    onResize(
      win.id,
      resizeState.current.origW + (e.clientX - resizeState.current.startX),
      resizeState.current.origH + (e.clientY - resizeState.current.startY),
    );
  }

  function handleResizePointerUp(e: React.PointerEvent<HTMLElement>) {
    resizeState.current = null;
    e.currentTarget.releasePointerCapture(e.pointerId);
  }

  return (
    <section
      className={`agent-window accent-${win.provider.accent} ${focused ? "focused" : ""}`}
      style={{
        left: win.x,
        top: win.y,
        width: win.width,
        height: win.height,
        zIndex: win.z,
      }}
      onPointerDown={() => onFocus(win.id)}
      aria-label={`${win.name} window`}
    >
      <header
        className="window-titlebar"
        onPointerDown={handleTitlePointerDown}
        onPointerMove={handleTitlePointerMove}
        onPointerUp={handleTitlePointerUp}
      >
        <div className="window-title-id">
          <span className="window-accent-dot" aria-hidden="true" />
          <span className="window-name">{win.name}</span>
          <span className="titlebar-sep">·</span>
          <span className="window-provider">{win.provider.label.toLowerCase()}</span>
        </div>
        <div className="window-controls">
          <span className={`status-dot status-${win.status}`} aria-hidden="true" />
          <button
            type="button"
            className="window-close"
            title="Close window"
            onPointerDown={(e) => e.stopPropagation()}
            onClick={() => onClose(win.id)}
          >
            <X size={12} />
          </button>
        </div>
      </header>

      <div className="terminal window-body" role="log" aria-label={`${win.name} terminal`}>
        <p className="term-line term-prompt">
          <span className="term-symbol">$</span>
          {win.provider.command} --workspace /Users/lennox/Documents/PaintADE
        </p>
        {win.output.map((line) => (
          <p className="term-line" key={line}>
            {line}
          </p>
        ))}
        <p className="term-line term-input">
          <span className="term-symbol term-symbol-accent">›</span>
          <span className="term-cursor" aria-hidden="true" />
        </p>
      </div>

      <footer className="window-statusbar">
        <span className="status-item">
          <Icon size={11} />
          {win.provider.command}
        </span>
        <span className={`status-item status-${win.status}`}>{win.status}</span>
      </footer>

      <div
        className="resize-handle"
        onPointerDown={handleResizePointerDown}
        onPointerMove={handleResizePointerMove}
        onPointerUp={handleResizePointerUp}
        aria-hidden="true"
      />
    </section>
  );
}
