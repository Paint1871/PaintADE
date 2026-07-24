import { useRef, useState } from "react";
import { AgentWindow, type AgentWindowData } from "./AgentWindow";
import { getProvider, namePool, providers } from "./providers";

const WINDOW_W = 620;
const WINDOW_H = 400;
const CASCADE = 36;
const MIN_W = 340;
const MIN_H = 240;

function cascadePos(spawnIndex: number) {
  const vw = window.innerWidth;
  const vh = window.innerHeight;
  const rangeX = Math.max(1, vw - WINDOW_W - 72);
  const rangeY = Math.max(1, vh - WINDOW_H - 140);
  return {
    x: 48 + ((spawnIndex * CASCADE) % rangeX),
    y: 40 + ((spawnIndex * CASCADE) % rangeY),
  };
}

function createWindow(
  providerId: string,
  spawnIndex: number,
  z: number,
  status: AgentWindowData["status"] = "running",
): AgentWindowData {
  const provider = getProvider(providerId);
  const { x, y } = cascadePos(spawnIndex);
  return {
    id: `win-${providerId}-${spawnIndex}`,
    provider,
    name: namePool[spawnIndex % namePool.length] ?? `Agent ${spawnIndex + 1}`,
    x,
    y,
    width: WINDOW_W,
    height: WINDOW_H,
    z,
    status,
    output: [provider.blurb],
  };
}

export function App() {
  const [windows, setWindows] = useState<AgentWindowData[]>(() => [
    createWindow("codex", 0, 1, "running"),
    createWindow("claude", 1, 2, "waiting"),
  ]);
  const topZRef = useRef(2);
  const spawnRef = useRef(2);

  function openWindow(providerId: string) {
    const spawn = spawnRef.current++;
    const z = ++topZRef.current;
    setWindows((ws) => [...ws, createWindow(providerId, spawn, z)]);
  }

  function closeWindow(id: string) {
    setWindows((ws) => ws.filter((w) => w.id !== id));
  }

  function focusWindow(id: string) {
    const z = ++topZRef.current;
    setWindows((ws) => ws.map((w) => (w.id === id ? { ...w, z } : w)));
  }

  function moveWindow(id: string, x: number, y: number) {
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    setWindows((ws) =>
      ws.map((w) => {
        if (w.id !== id) return w;
        const nx = Math.min(Math.max(x, -(w.width - 120)), vw - 120);
        const ny = Math.min(Math.max(y, 0), vh - 64);
        return { ...w, x: nx, y: ny };
      }),
    );
  }

  function resizeWindow(id: string, width: number, height: number) {
    setWindows((ws) =>
      ws.map((w) =>
        w.id === id
          ? { ...w, width: Math.max(MIN_W, width), height: Math.max(MIN_H, height) }
          : w,
      ),
    );
  }

  const focusedId = windows.length
    ? windows.reduce((a, b) => (a.z > b.z ? a : b)).id
    : null;

  return (
    <div className="desktop">
      {windows.length === 0 && (
        <div className="desktop-hint">
          <p>desktop is empty</p>
          <span>open an agent from the dock below</span>
        </div>
      )}

      {windows.map((w) => (
        <AgentWindow
          key={w.id}
          win={w}
          focused={w.id === focusedId}
          onFocus={focusWindow}
          onClose={closeWindow}
          onMove={moveWindow}
          onResize={resizeWindow}
        />
      ))}

      <nav className="dock" aria-label="Open agent CLI">
        {providers.map((p) => {
          const ProviderIcon = p.icon;
          const isOpen = windows.some((w) => w.provider.id === p.id);
          return (
            <button
              key={p.id}
              type="button"
              className={`dock-item accent-${p.accent}`}
              title={`Open ${p.label}`}
              onClick={() => openWindow(p.id)}
            >
              <span className="dock-icon">
                <ProviderIcon size={17} />
              </span>
              <span className="dock-label">{p.label}</span>
              <span className={`dock-indicator ${isOpen ? "on" : ""}`} aria-hidden="true" />
            </button>
          );
        })}
      </nav>
    </div>
  );
}
