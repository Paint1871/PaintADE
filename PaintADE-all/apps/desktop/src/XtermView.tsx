import { useEffect, useRef, useState } from "react";
import { FitAddon } from "@xterm/addon-fit";
import { SearchAddon } from "@xterm/addon-search";
import { WebLinksAddon } from "@xterm/addon-web-links";
import { Terminal } from "@xterm/xterm";
import "@xterm/xterm/css/xterm.css";
import type { AgentStatusEvent } from "@paintade/protocol";
import { decodePtyData, listenAgentStatus, listenPtyData, openPreview, ptyResize, ptyScrollback, ptyWrite } from "./pty";

const IS_MAC = typeof navigator !== "undefined" && /mac/i.test(navigator.platform ?? "");

/// Terminal zoom actions — the browser convention: ⌘= (the unshifted +
/// key) or ⌘+ grow, ⌘− shrinks, ⌘0 resets. Shared by App's window key
/// handler (chrome focus) and the xterm keyboard interception below
/// (terminal focus — `.pty-view` stops propagation, so window never
/// sees keys typed inside a terminal). The modifier follows the same
/// platform split as ⌘F below: only ⌘ counts on macOS, so Ctrl+=/Ctrl+−/
/// Ctrl+0 keep reaching the PTY there (readline undo & friends) instead
/// of being eaten as zoom.
export type TermZoomAction = "in" | "out" | "reset";

export function termZoomKey(event: KeyboardEvent): TermZoomAction | null {
  if ((IS_MAC ? !event.metaKey : !event.ctrlKey) || event.altKey) return null;
  if (event.key === "=" || event.key === "+") return "in";
  if (event.key === "-") return "out";
  if (event.key === "0") return "reset";
  return null;
}

type XtermViewProps = {
  agentId: string;
  onStatus: (status: AgentStatusEvent) => void;
  /// xterm `screenReaderMode` — a live-region mirror so assistive tech can
  /// read terminal output. Toggled live via `term.options`.
  screenReader?: boolean;
  /// ⌘+/⌘−/⌘0 zoom target — a live xterm option like screenReaderMode;
  /// changing it refits the terminal so cols/rows follow the new metrics.
  fontSize?: number;
  /// Zoom keys intercepted while this terminal holds focus — same callback
  /// the window handler uses, so both paths share the one font-size state.
  onZoomKey?: (action: TermZoomAction) => void;
};

/// Live terminals by agent id so the shell can hand keyboard focus back to
/// the last agent after Esc (CommandCenterPopup.onRequestKeyReturn parity).
const terminalRegistry = new Map<string, Terminal>();

export function focusTerminal(agentId: string): void {
  terminalRegistry.get(agentId)?.focus();
}

/// Scrollback find decorations — dim glass for matches, accent cyan for the
/// active hit, so results read inside the dark terminal instead of fighting it.
const FIND_DECORATIONS = {
  matchBackground: "#3d56614d",
  matchBorder: "#3d5661",
  matchOverviewRuler: "#3d5661",
  activeMatchBackground: "#6fb3c766",
  activeMatchBorder: "#6fb3c7",
  activeMatchColorOverviewRuler: "#6fb3c7",
} as const;

export function XtermView({
  agentId,
  onStatus,
  screenReader = false,
  fontSize = 12,
  onZoomKey,
}: XtermViewProps) {
  const hostRef = useRef<HTMLDivElement>(null);
  const termRef = useRef<Terminal | null>(null);
  const fitRef = useRef<FitAddon | null>(null);
  const searchRef = useRef<SearchAddon | null>(null);
  const searchInputRef = useRef<HTMLInputElement>(null);
  const [searchOpen, setSearchOpen] = useState(false);
  const [searchQuery, setSearchQuery] = useState("");
  const onStatusRef = useRef(onStatus);
  onStatusRef.current = onStatus;
  const onZoomKeyRef = useRef(onZoomKey);
  onZoomKeyRef.current = onZoomKey;

  useEffect(() => {
    const host = hostRef.current;
    if (!host) return;

    const term = new Terminal({
      convertEol: false,
      cursorBlink: true,
      fontFamily: "Menlo, SFMono-Regular, ui-monospace, monospace",
      fontSize,
      allowTransparency: true,
      theme: {
        background: "#00000000",
        foreground: "#dfe3e9",
        cursor: "#6fb3c7",
        cursorAccent: "#09141d",
      },
      scrollback: 5000,
      screenReaderMode: screenReader,
    });
    const fit = new FitAddon();
    term.loadAddon(fit);
    fitRef.current = fit;
    const search = new SearchAddon();
    term.loadAddon(search);
    searchRef.current = search;
    // URLs in terminal output open as in-app research cards — the host's
    // `preview_open` allowlist (http/https only) gates what a link can do.
    term.loadAddon(new WebLinksAddon((_event, uri) => {
      void openPreview({ url: uri }).catch(() => undefined);
    }));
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

    // ⌘F (Ctrl+F off-Mac) opens the find bar while this card's terminal is
    // focused — the keystroke is eaten here so it never reaches the shell,
    // where Ctrl+F would otherwise just be readline's forward-char.
    // ⌘=/⌘−/⌘0 zoom joins it: `.pty-view` stops keydown propagation, so a
    // focused terminal swallows the keys before the window handler can see
    // them. Intercepted keys return false — the PTY never receives them.
    term.attachCustomKeyEventHandler((event) => {
      if (event.type !== "keydown") return true;
      if (
        event.key.toLowerCase() === "f" &&
        !event.altKey &&
        !event.shiftKey &&
        (IS_MAC ? event.metaKey : event.ctrlKey)
      ) {
        setSearchOpen(true);
        return false;
      }
      const zoom = termZoomKey(event);
      if (zoom) {
        onZoomKeyRef.current?.(zoom);
        return false;
      }
      return true;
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
      // Outside the Tauri host (dev preview, tests) the event bridge does
      // not exist — a rejected listen must not abort the whole attach.
      const unlistenData = await listenPtyData((payload) => {
        if (payload.agent_id !== agentId) return;
        if (payload.seq > 0 && payload.seq <= lastSeq) return;
        const bytes = decodePtyData(payload.data);
        if (!replayed) {
          pending.push({ seq: payload.seq, bytes });
          return;
        }
        term.write(bytes);
      }).catch(() => () => {});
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
      }).catch(() => () => {});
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
      fitRef.current = null;
      searchRef.current = null;
    };
  }, [agentId]);

  // Focus the field when the bar opens — the terminal keeps its selection,
  // so returning focus on close lands exactly where typing left off.
  useEffect(() => {
    if (searchOpen) searchInputRef.current?.focus();
  }, [searchOpen, agentId]);

  // `screenReaderMode` is a live xterm option — toggling it swaps the
  // hidden live-region without remounting the terminal.
  useEffect(() => {
    if (termRef.current) termRef.current.options.screenReaderMode = screenReader;
  }, [screenReader]);

  // ⌘+/⌘− zoom: fontSize is a live option too — after the change the
  // terminal refits so the PTY's cols/rows track the new cell metrics.
  useEffect(() => {
    const term = termRef.current;
    if (!term || term.options.fontSize === fontSize) return;
    term.options.fontSize = fontSize;
    try {
      fitRef.current?.fit();
    } catch {
      // Container may be hidden during a layout pass.
    }
  }, [fontSize]);

  const findNext = () => {
    if (searchQuery) searchRef.current?.findNext(searchQuery, { incremental: true, decorations: FIND_DECORATIONS });
    else searchRef.current?.clearDecorations();
  };
  const findPrevious = () => {
    if (searchQuery) searchRef.current?.findPrevious(searchQuery, { decorations: FIND_DECORATIONS });
  };
  const closeSearch = () => {
    searchRef.current?.clearDecorations();
    setSearchOpen(false);
    setSearchQuery("");
    termRef.current?.focus();
  };

  return (
    <div className="pty-wrap">
      <div
        ref={hostRef}
        className="pty-view"
        onKeyDown={(event) => event.stopPropagation()}
        // The card menu lives on the header now, but the webview default
        // (Reload/Inspect on WebView2/WebKitGTK) must not surface inside the
        // terminal either — xterm still receives the event for its own
        // meaning (selection, TUI mouse reporting).
        onContextMenu={(event) => event.preventDefault()}
      />
      {searchOpen ? (
        <div className="pty-search" role="search" onKeyDown={(event) => event.stopPropagation()}>
          <input
            ref={searchInputRef}
            type="text"
            value={searchQuery}
            placeholder="Search scrollback"
            aria-label="Search terminal scrollback"
            spellCheck={false}
            onChange={(event) => {
              setSearchQuery(event.target.value);
              if (event.target.value) {
                searchRef.current?.findNext(event.target.value, { incremental: true, decorations: FIND_DECORATIONS });
              } else {
                searchRef.current?.clearDecorations();
              }
            }}
            onKeyDown={(event) => {
              if (event.key === "Enter") { event.preventDefault(); if (event.shiftKey) findPrevious(); else findNext(); }
              if (event.key === "Escape") { event.preventDefault(); closeSearch(); }
            }}
          />
          <button type="button" aria-label="Previous match" title="Previous match (Shift+Enter)" onClick={findPrevious}>↑</button>
          <button type="button" aria-label="Next match" title="Next match (Enter)" onClick={findNext}>↓</button>
          <button type="button" aria-label="Close search" title="Close (Esc)" onClick={closeSearch}>×</button>
        </div>
      ) : null}
    </div>
  );
}
