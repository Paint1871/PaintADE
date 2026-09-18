import { useEffect, useRef, useState, type PointerEvent } from "react";
import type { StoredBrowser, WorldFrame } from "@paintade/protocol";
import { browserViewHide, browserViewSync, isTauri } from "./pty";
import { resolveBrowserInput } from "./browserNav";

const MIN_WIDTH = 220;
const MIN_HEIGHT = 140;
// Card chrome above the page view: 1px card border + 26px header + 34px
// toolbar. The resize grip moves into a 24px footer because the native page
// view always paints above the card's DOM content — a corner handle inside
// the content area would be unclickable.
const WEBVIEW_TOP = 61;
const WEBVIEW_BOTTOM = 25;

type Props = {
  browser: StoredBrowser;
  frame?: WorldFrame;
  zIndex?: number;
  interactive?: boolean;
  focused?: boolean;
  /// Modal surfaces (settings, confirmation, project dialog, onboarding)
  /// render below the native page view, so cards park their views while one
  /// is open.
  suppressed?: boolean;
  onActivate: (id: string) => void;
  onFrameChange: (id: string, frame: WorldFrame) => void;
  onClose: (id: string) => void;
  onOpen: (url: string) => void;
  onNavigate: (id: string, url: string) => void;
  onHistory: (id: string, delta: -1 | 1) => void;
  onReload: (id: string) => void;
};

type DragState = {
  kind: "move" | "resize";
  pointerId: number;
  startX: number;
  startY: number;
  origin: WorldFrame;
};

export function BrowserCard({
  browser,
  frame = browser,
  zIndex,
  interactive = true,
  focused = false,
  suppressed = false,
  onActivate,
  onFrameChange,
  onClose,
  onOpen,
  onNavigate,
  onHistory,
  onReload,
}: Props) {
  const drag = useRef<DragState | null>(null);
  const [dragging, setDragging] = useState(false);
  const isWebCard = !browser.is_local_preview;
  let host = browser.url;
  try {
    host = new URL(browser.url).hostname.replace(/^www\./, "");
  } catch {
    // The host persists only validated web URLs; keep the stored URL readable if it is historical.
  }

  // The page view is a host-owned child webview laid over the card's content
  // rect. It is hidden (not closed) when the card unmounts, so in-page
  // navigation state survives focus-mode switches and overlay opens. A
  // suppression that lands while the attach is still in flight would be
  // swallowed by the insert order on the host — re-check after the sync
  // resolves so the view can never stay visible over a modal.
  const suppressedRef = useRef(suppressed);
  suppressedRef.current = suppressed;
  useEffect(() => {
    if (!isWebCard || !isTauri()) return;
    if (suppressed) {
      void browserViewHide(browser.id).catch(() => undefined);
      return;
    }
    const rect = {
      x: frame.x + 1,
      y: frame.y + WEBVIEW_TOP,
      width: frame.width - 2,
      height: frame.height - WEBVIEW_TOP - WEBVIEW_BOTTOM,
    };
    const handle = requestAnimationFrame(() => {
      void browserViewSync(browser.id, rect)
        .then(() => {
          if (suppressedRef.current) {
            void browserViewHide(browser.id).catch(() => undefined);
          }
        })
        .catch(() => undefined);
    });
    return () => cancelAnimationFrame(handle);
  }, [isWebCard, suppressed, browser.id, frame.x, frame.y, frame.width, frame.height]);

  useEffect(
    () => () => {
      if (isWebCard && isTauri()) void browserViewHide(browser.id).catch(() => undefined);
    },
    [isWebCard, browser.id],
  );

  // Address field: the committed URL is what the host persisted — editing
  // resets to it on blur, and a committed page load (links included) flows
  // back through the workspace snapshot.
  const [address, setAddress] = useState(browser.url);
  useEffect(() => setAddress(browser.url), [browser.url]);

  const submitAddress = () => {
    const resolved = resolveBrowserInput(address);
    if (resolved) {
      onNavigate(browser.id, resolved);
    } else {
      setAddress(browser.url);
    }
  };

  const beginDrag = (event: PointerEvent<HTMLElement>, kind: DragState["kind"]) => {
    if (!interactive || event.button !== 0) return;
    event.preventDefault();
    event.stopPropagation();
    event.currentTarget.setPointerCapture(event.pointerId);
    drag.current = {
      kind,
      pointerId: event.pointerId,
      startX: event.clientX,
      startY: event.clientY,
      origin: frame,
    };
    setDragging(true);
    onActivate(browser.id);
  };

  const onPointerMove = (event: PointerEvent<HTMLElement>) => {
    const state = drag.current;
    if (!state || state.pointerId !== event.pointerId) return;
    const dx = event.clientX - state.startX;
    const dy = event.clientY - state.startY;
    onFrameChange(browser.id, state.kind === "move"
      ? { ...state.origin, x: state.origin.x + dx, y: state.origin.y + dy }
      : {
          ...state.origin,
          width: Math.max(MIN_WIDTH, state.origin.width + dx),
          height: Math.max(MIN_HEIGHT, state.origin.height + dy),
        });
  };

  const endDrag = (event: PointerEvent<HTMLElement>) => {
    if (!drag.current || drag.current.pointerId !== event.pointerId) return;
    drag.current = null;
    setDragging(false);
    if (event.currentTarget.hasPointerCapture(event.pointerId)) {
      event.currentTarget.releasePointerCapture(event.pointerId);
    }
  };

  // Swift `titleText`: `browser · site · SOURCE`, one whispered mono run.
  const site = browser.is_local_preview
    ? browser.title.trim() || "preview"
    : host !== browser.url ? host : browser.title.trim() || "research";

  const resizeGrip = (
    <button
      type="button"
      className="research-card-resize"
      aria-label={`Resize ${browser.title}`}
      onPointerDown={(event) => beginDrag(event, "resize")}
      onPointerMove={onPointerMove}
      onPointerUp={endDrag}
      onPointerCancel={endDrag}
    >
      <svg viewBox="0 0 12 12" aria-hidden="true"><path d="M0 12 L12 0 M5 12 L12 5" fill="none" stroke="currentColor" strokeWidth="1.2" /></svg>
    </button>
  );

  return (
    <article
      className={`research-card${focused ? " is-focused-browser" : ""}${dragging ? " is-dragging" : ""}`}
      style={{ left: frame.x, top: frame.y, width: frame.width, height: frame.height, zIndex }}
      aria-label={`${browser.title}, ${browser.url}`}
      onPointerDown={() => onActivate(browser.id)}
    >
      <header
        className="research-card-header"
        onPointerDown={(event) => beginDrag(event, "move")}
        onPointerMove={onPointerMove}
        onPointerUp={endDrag}
        onPointerCancel={endDrag}
        title={browser.url}
      >
        <span className="research-card-dot" aria-hidden="true" />
        <span className="research-card-title-line">
          <span className="pa-t-name">browser</span>
          <i className="pa-t-sep" aria-hidden="true">·</i>
          <span className="pa-t-provider">{site}</span>
          {browser.source_name ? (
            <>
              <i className="pa-t-sep" aria-hidden="true">·</i>
              <span className="research-card-source">{browser.source_name}</span>
            </>
          ) : null}
          {browser.is_local_preview ? (
            <>
              <i className="pa-t-sep" aria-hidden="true">·</i>
              <span className="pa-t-perm">local preview</span>
            </>
          ) : null}
        </span>
        <button
          type="button"
          className="research-card-close"
          aria-label={`Close ${browser.title}`}
          title={`Close ${browser.title}`}
          onPointerDown={(event) => event.stopPropagation()}
          onClick={(event) => { event.stopPropagation(); onClose(browser.id); }}
        >
          <svg viewBox="0 0 8 8" aria-hidden="true"><path d="M1 1 L7 7 M7 1 L1 7" fill="none" stroke="currentColor" strokeWidth="1.2" /></svg>
        </button>
      </header>
      <div className="research-card-toolbar">
        {isWebCard ? (
          <span className="research-card-nav-group">
            <button type="button" className="research-card-nav" aria-label="Back" title="Back" onClick={() => onHistory(browser.id, -1)}>‹</button>
            <button type="button" className="research-card-nav" aria-label="Forward" title="Forward" onClick={() => onHistory(browser.id, 1)}>›</button>
            <button type="button" className="research-card-nav" aria-label="Reload" title="Reload" onClick={() => onReload(browser.id)}>⟳</button>
          </span>
        ) : null}
        {isWebCard ? (
          <input
            className="research-card-address-input"
            value={address}
            aria-label="Address"
            spellCheck={false}
            onChange={(event) => setAddress(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") {
                event.preventDefault();
                submitAddress();
                event.currentTarget.blur();
              } else if (event.key === "Escape") {
                setAddress(browser.url);
                event.currentTarget.blur();
              }
            }}
            onBlur={() => setAddress(browser.url)}
          />
        ) : (
          <span className="research-card-address" title={browser.url}>{browser.title}</span>
        )}
        {isWebCard ? (
          <button
            type="button"
            className="research-card-open"
            title="Open in system browser"
            onPointerDown={(event) => event.stopPropagation()}
            onClick={(event) => { event.stopPropagation(); onOpen(browser.url); }}
          >
            ↗
          </button>
        ) : null}
      </div>
      {browser.is_local_preview ? (
        <iframe
          className="research-card-preview"
          title={browser.title}
          src={browser.url}
          sandbox="allow-scripts allow-same-origin"
        />
      ) : (
        // The host-owned page view paints over this area; the text below is
        // the attach-in-progress and non-desktop fallback.
        <div className="research-card-content">
          <p>{isTauri() ? `Opening ${site}…` : "In-app browsing needs the desktop shell."}</p>
        </div>
      )}
      {isWebCard ? (
        <footer className="research-card-footer">
          <span className="research-card-footer-url" title={browser.url}>{host}</span>
          {interactive ? resizeGrip : null}
        </footer>
      ) : interactive ? (
        resizeGrip
      ) : null}
    </article>
  );
}
