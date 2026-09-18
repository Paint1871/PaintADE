import { useEffect, useRef } from "react";
import { FitAddon } from "@xterm/addon-fit";
import { Terminal } from "@xterm/xterm";
import "@xterm/xterm/css/xterm.css";
import type { AgentStatusEvent } from "@paintade/protocol";
import { decodePtyData, listenAgentStatus, listenPtyData, ptyResize, ptyScrollback, ptyWrite } from "./pty";

type XtermViewProps = {
  agentId: string;
  onStatus: (status: AgentStatusEvent) => void;
};

/// Live terminals by agent id so the shell can hand keyboard focus back to
/// the last agent after Esc (CommandCenterPopup.onRequestKeyReturn parity).
const terminalRegistry = new Map<string, Terminal>();

export function focusTerminal(agentId: string): void {
  terminalRegistry.get(agentId)?.focus();
}

export function XtermView({
  agentId,
  onStatus,
}: XtermViewProps) {
  const hostRef = useRef<HTMLDivElement>(null);
  const termRef = useRef<Terminal | null>(null);
  const onStatusRef = useRef(onStatus);
  onStatusRef.current = onStatus;

  useEffect(() => {
    const host = hostRef.current;
    if (!host) return;

    const term = new Terminal({
      convertEol: false,
      cursorBlink: true,
      fontFamily: "Menlo, SFMono-Regular, ui-monospace, monospace",
      fontSize: 12,
      allowTransparency: true,
      theme: {
        background: "#00000000",
        foreground: "#dfe3e9",
        cursor: "#6fb3c7",
        cursorAccent: "#09141d",
      },
      scrollback: 5000,
    });
    const fit = new FitAddon();
    term.loadAddon(fit);
    term.open(host);
    termRef.current = term;
    terminalRegistry.set(agentId, term);
    let disposed = false;
    // Canvas renderer only: the WebGL addon rasterizes written default-bg
    // cells with the opaque theme background, which turns e.g. the Codex
    // header padding into a black slab over the transparent card glass.
    // SwiftTerm parity requires alpha-true default cells.
    const unlisteners: Array<() => void> = [];
    const dataDisposable = term.onData((data) => {
      void ptyWrite(agentId, data).catch(() => undefined);
    });
    const resizeDisposable = term.onResize(({ cols, rows }) => {
      void ptyResize(agentId, cols, rows).catch(() => undefined);
    });

    const applyFit = () => {
      try {
        fit.fit();
      } catch {
        // Container may be hidden during a layout pass.
      }
    };

    const observer = new ResizeObserver(() => applyFit());
    observer.observe(host);

    const start = async () => {
      // Subscribe first, then replay the host-owned scrollback tail. Events
      // emitted before the snapshot are covered by it and dropped via seq.
      let lastSeq = 0;
      let replayed = false;
      const pending: { seq: number; bytes: Uint8Array }[] = [];
      const unlistenData = await listenPtyData((payload) => {
        if (payload.agent_id !== agentId) return;
        if (payload.seq > 0 && payload.seq <= lastSeq) return;
        const bytes = decodePtyData(payload.data);
        if (!replayed) {
          pending.push({ seq: payload.seq, bytes });
          return;
        }
        term.write(bytes);
      });
      try {
        const scroll = await ptyScrollback(agentId);
        if (scroll.data) term.write(decodePtyData(scroll.data));
        lastSeq = scroll.last_seq;
      } catch {
        // No host scrollback — live events still flow.
      }
      replayed = true;
      for (const chunk of pending) {
        if (chunk.seq === 0 || chunk.seq > lastSeq) term.write(chunk.bytes);
      }
      pending.length = 0;
      const unlistenStatus = await listenAgentStatus((payload) => {
        if (payload.agent_id !== agentId) return;
        onStatusRef.current(payload);
      });
      if (disposed) {
        unlistenData();
        unlistenStatus();
        return;
      }
      unlisteners.push(unlistenData, unlistenStatus);
      applyFit();
      if (term.cols > 1 && term.rows > 1) void ptyResize(agentId, term.cols, term.rows).catch(() => undefined);
    };

    void start();

    return () => {
      disposed = true;
      observer.disconnect();
      dataDisposable.dispose();
      resizeDisposable.dispose();
      for (const unlisten of unlisteners) unlisten();
      if (terminalRegistry.get(agentId) === term) terminalRegistry.delete(agentId);
      term.dispose();
      termRef.current = null;
    };
  }, [agentId]);

  return (
    <div
      ref={hostRef}
      className="pty-view"
      onKeyDown={(event) => event.stopPropagation()}
    />
  );
}

