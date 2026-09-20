import { useEffect, useState } from "react";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { isTauri } from "./pty";

/// Custom window chrome. The host strips native decorations on
/// Windows/Linux (the Win32 title bar renders white and its menu row
/// ignores dark mode); macOS keeps its overlay traffic lights. Renders
/// only when the window actually runs undecorated — dragging, double-click
/// maximize and the control buttons mirror the native caption.
export function TitleBar() {
  const [decorated, setDecorated] = useState(true);
  const [maximized, setMaximized] = useState(false);

  useEffect(() => {
    if (!isTauri()) return;
    const win = getCurrentWindow();
    let disposed = false;
    let unlisten: (() => void) | undefined;
    void win
      .isDecorated()
      .then((value) => {
        if (!disposed) setDecorated(value);
      })
      .catch(() => undefined);
    void win
      .isMaximized()
      .then((value) => {
        if (!disposed) setMaximized(value);
      })
      .catch(() => undefined);
    void win
      .onResized(() => {
        void win
          .isMaximized()
          .then((value) => {
            if (!disposed) setMaximized(value);
          })
          .catch(() => undefined);
      })
      .then((fn) => {
        if (disposed) fn();
        else unlisten = fn;
      });
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, []);

  if (decorated) return null;
  const win = getCurrentWindow();
  return (
    <div className="titlebar">
      {/* "deep" so clicks on the title text drag too — a bare attribute
          only drags on direct hits (tauri drag.js composedPath walk). */}
      <div className="titlebar-drag" data-tauri-drag-region="deep">
        <span className="titlebar-title">PAINTADE</span>
      </div>
      <div className="titlebar-controls">
        <button
          type="button"
          className="titlebar-btn"
          aria-label="Minimize window"
          title="Minimize"
          onClick={() => void win.minimize().catch(() => undefined)}
        >
          –
        </button>
        <button
          type="button"
          className="titlebar-btn"
          aria-label={maximized ? "Restore window" : "Maximize window"}
          title={maximized ? "Restore" : "Maximize"}
          onClick={() => void win.toggleMaximize().catch(() => undefined)}
        >
          {maximized ? "❐" : "▢"}
        </button>
        <button
          type="button"
          className="titlebar-btn titlebar-close"
          aria-label="Close window"
          title="Close"
          onClick={() => void win.close().catch(() => undefined)}
        >
          ×
        </button>
      </div>
    </div>
  );
}
