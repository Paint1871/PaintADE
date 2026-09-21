import { useRef, useState, type CSSProperties, type KeyboardEvent, type PointerEvent, type ReactNode } from "react";
import { MIN_CARD_SIZE, type Capability, type WorldFrame } from "./theme";
import { worktreeSlug } from "./worktree";

export type GlassCardProps = {
  id: string;
  name: string;
  provider: string;
  capability: Capability;
  permission: string;
  lifecycle: string;
  taskStatus?: string;
  taskDetail?: string;
  accent: string;
  frame: WorldFrame;
  zIndex: number;
  active?: boolean;
  detail?: string;
  /// Host-derived terminal activity (`agent://activity`). `waiting` means
  /// the provider is silent at a prompt — surfaced as an amber run so a
  /// stuck permission prompt is visible without opening the card.
  activity?: "busy" | "waiting" | "idle";
  /// A dragged file is hovering this card — accent outline affordance.
  dropTarget?: boolean;
  // Resolved workspace dir — shown on the tooltip so the user can tell
  // where this agent actually works without opening the card.
  workspace?: string | null;
  /// Host-swept git dirty state (`agent://diff`): changed paths incl.
  /// untracked + line counts vs HEAD. Absent/zero renders no chip.
  diff?: { files: number; added: number; removed: number } | null;
  /// `±` chip click — the app opens the card's real `git diff` text.
  onDiffClick?: (id: string) => void;
  /// Right-click on the card header — the app renders the card menu at
  /// these viewport coordinates (focus / reveal / export / restart /
  /// close). Deliberately header-only: a right-click inside the terminal
  /// must keep its own meaning (copy/paste, TUI mouse reporting).
  onContextMenu?: (id: string, x: number, y: number) => void;
  /// `OSC 9;4` progress (`agent://progress`): state 1 normal, 2 error,
  /// 3 indeterminate, 4 warning; `progress` is 0-100 when determinate.
  /// `state 0` never reaches the card (the host hides + clears).
  progress?: { state: number; progress: number } | null;
  /// Session age stamp (ms epoch) — the BitLife-style "Age: N" on the
  /// character panel. Keyed to the stable agent id, so it survives a
  /// restart: a restart is the same life continuing, not a new one.
  openedAt?: number;
  children?: ReactNode;
  onActivate: (id: string) => void;
  onFrameChange: (id: string, frame: WorldFrame) => void;
  onClose?: (id: string) => void;
};

type DragKind = "move" | "resize";

type DragState = {
  kind: DragKind;
  pointerId: number;
  startX: number;
  startY: number;
  origin: WorldFrame;
};

function capabilityClass(capability: Capability): string {
  switch (capability) {
    case "native-mcp":
      return "pa-cap-native";
    case "unavailable":
      return "pa-cap-unavailable";
    default:
      return "pa-cap-fallback";
  }
}

/// ProviderDelivery.capabilityGuidance parity — risk detail lives on the
/// tooltip so the chip stays a whisper.
function capabilityTooltip(provider: string, capability: Capability): string | undefined {
  if (capability === "cli-fallback") {
    return provider === "opencode"
      ? "CLI fallback is active. OpenCode needs a structured PaintADE MCP server for native-mcp."
      : "CLI fallback is active. Native MCP is not configured for this card.";
  }
  if (capability === "unavailable") {
    return provider === "opencode"
      ? "Peer channel unavailable. OpenCode needs a structured PaintADE MCP server and a working CLI fallback."
      : "Peer channel unavailable. Configure the provider CLI or PaintADE MCP helper.";
  }
  return undefined;
}

function permissionTooltip(permission: string): string {
  return permission.startsWith("yolo")
    ? "CLI-YOLO · provider confirmations skipped"
    : `Agent permissions: ${permission}`;
}

/// AgentCardStatusTone parity: the single trailing status run is colored by
/// tone, whispered at 0.52 alpha (failed reads louder at 0.84).
function statusTone(value: string): string {
  const status = value.toLocaleUpperCase();
  if (status.includes("ERROR") || status.includes("FAIL") || status.includes("EXITED") || status.includes("MISSING") || status.includes("UNAVAILABLE")) return "failed";
  if (status.includes("COMPLETE")) return "complete";
  if (status.includes("IN PROGRESS") || status.includes("PROCESSING") || status.includes("WORKING")) return "processing";
  if (status.includes("DELIVERED")) return "delivered";
  if (status.includes("CREATED") || status.includes("QUEUED")) return "queued";
  if (status.includes("STARTING") || status.includes("WAITING")) return "starting";
  return "ready";
}

/// Swift `compactStatusTitle`: known agent lines collapse to their state word
/// ("AGENT · READY" → "ready"), task lines keep their "task ·" prefix and the
/// peer channel error compacts to "peer error".
function compactStatusTitle(line: string): string {
  const trimmed = line.trim();
  const upper = trimmed.toLocaleUpperCase();
  if (upper.startsWith("PEER CHANNEL")) return "peer error";
  if (upper.startsWith("AGENT ·")) return trimmed.slice(7).trim().toLowerCase();
  return trimmed.toLowerCase();
}

/// Session age in the header's own compact units — "42s", "7m",
/// "2h 15m". Same resolution ladder as the feedback strip's row ages.
function cardAge(openedAt: number, now: number): string {
  const seconds = Math.max(0, Math.round((now - openedAt) / 1000));
  if (seconds < 60) return `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m`;
  const rest = minutes % 60;
  return rest ? `${Math.floor(minutes / 60)}h ${rest}m` : `${Math.floor(minutes / 60)}h`;
}

/// AgentCardStatus.primary parity: a launch failure owns the line; an
/// unavailable peer channel is `PEER CHANNEL · ERROR`, never folded into
/// `AGENT · ERROR` — the provider itself still runs. An active peer task
/// outranks the plain lifecycle line.
function primaryStatus(lifecycle: string, provider: string, capability: Capability, taskStatus: string | undefined, taskDetail: string | undefined): { line: string; detail: string | undefined } {
  if (lifecycle.toLocaleUpperCase().includes("ERROR")) {
    return { line: lifecycle, detail: undefined };
  }
  if (capability === "unavailable") {
    return { line: "PEER CHANNEL · ERROR", detail: capabilityTooltip(provider, capability) };
  }
  if (taskStatus && !/^TASK\s*·\s*IDLE$/i.test(taskStatus.trim())) {
    return { line: taskStatus, detail: taskDetail };
  }
  return { line: lifecycle, detail: undefined };
}

export function GlassCard({
  id,
  name,
  provider,
  capability,
  permission,
  lifecycle,
  taskStatus = "TASK · IDLE",
  taskDetail,
  accent,
  frame,
  zIndex,
  active = false,
  detail,
  activity,
  dropTarget = false,
  workspace,
  diff = null,
  onDiffClick,
  onContextMenu,
  progress = null,
  openedAt,
  children,
  onActivate,
  onFrameChange,
  onClose,
}: GlassCardProps) {
  const drag = useRef<DragState | null>(null);
  const [dragging, setDragging] = useState(false);
  const primary = primaryStatus(lifecycle, provider, capability, taskStatus, taskDetail);
  const detailText = primary.detail ?? taskDetail ?? detail;
  // A managed git worktree shows its branch slug — the workspace path is
  // self-describing (`<repo>/.paintade/worktrees/<slug>`).
  const worktree = worktreeSlug(workspace);
  const ageLabel = openedAt ? cardAge(openedAt, Date.now()) : null;
  // Swift keeps risk/status detail off the chrome: the tooltip carries it.
  const tooltip = [
    permission.startsWith("yolo") ? permissionTooltip(permission) : undefined,
    detailText ? `${primary.line} · ${detailText}` : primary.line,
    capabilityTooltip(provider, capability),
    workspace ? `Workspace: ${workspace}` : undefined,
    ageLabel ? `Session age: ${ageLabel}` : undefined,
  ].filter(Boolean).join("\n");
  // `OSC 9;4` states → chrome tone: 1 normal, 2 error, 3 indeterminate,
  // 4 warning; anything unexpected degrades to a normal fill.
  const progressTone =
    progress && progress.state === 2 ? "error"
    : progress && progress.state === 3 ? "indeterminate"
    : progress && progress.state === 4 ? "warning"
    : "normal";
  const progressLabel = progress
    ? progress.state === 3
      ? "progress running"
      : `progress ${Math.min(100, progress.progress)}%`
    : undefined;
  const label = `${name}, ${provider}, ${primary.line}${detailText ? `, ${detailText}` : ""}${activity === "waiting" ? ", waiting for input" : ""}${worktree ? `, git worktree ${worktree}` : ""}${diff && diff.files > 0 ? `, ${diff.files} files changed` : ""}${progressLabel ? `, ${progressLabel}` : ""}${ageLabel ? `, session age ${ageLabel}` : ""}`;
  const cardStyle = {
    left: frame.x,
    top: frame.y,
    width: frame.width,
    height: frame.height,
    zIndex,
    "--pa-card-accent": accent,
  } as CSSProperties;

  const beginDrag = (event: PointerEvent<HTMLElement>, kind: DragKind) => {
    if (event.button !== 0) return;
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
    onActivate(id);
  };

  const onPointerMove = (event: PointerEvent<HTMLElement>) => {
    const state = drag.current;
    if (!state || state.pointerId !== event.pointerId) return;
    const dx = event.clientX - state.startX;
    const dy = event.clientY - state.startY;
    if (state.kind === "move") {
      onFrameChange(id, {
        ...state.origin,
        x: state.origin.x + dx,
        y: state.origin.y + dy,
      });
      return;
    }
    onFrameChange(id, {
      ...state.origin,
      width: Math.max(MIN_CARD_SIZE.width, state.origin.width + dx),
      height: Math.max(MIN_CARD_SIZE.height, state.origin.height + dy),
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

  const onKeyDown = (event: KeyboardEvent<HTMLElement>) => {
    const step = event.shiftKey ? 24 : 8;
    let next: WorldFrame | null = null;
    switch (event.key) {
      case "ArrowLeft":
        next = { ...frame, x: frame.x - step };
        break;
      case "ArrowRight":
        next = { ...frame, x: frame.x + step };
        break;
      case "ArrowUp":
        next = { ...frame, y: frame.y - step };
        break;
      case "ArrowDown":
        next = { ...frame, y: frame.y + step };
        break;
      default:
        return;
    }
    event.preventDefault();
    onActivate(id);
    onFrameChange(id, next);
  };

  const tone = statusTone(primary.line);
  const busy = tone === "processing" || tone === "delivered" || tone === "queued" || tone === "starting";
  const className = [
    "pa-card",
    active ? "is-active" : "",
    dragging ? "is-dragging" : "",
    busy ? "is-busy" : "",
    dropTarget ? "is-drop-target" : "",
  ]
    .filter(Boolean)
    .join(" ");

  return (
    <article
      className={className}
      data-agent-id={id}
      role="group"
      aria-label={label}
      tabIndex={0}
      draggable={false}
      onPointerDown={() => onActivate(id)}
      onKeyDown={onKeyDown}
      // Suppress-only: the header handler additionally opens the card menu;
      // everywhere else on the card the webview default (Reload/Inspect on
      // WebView2/WebKitGTK) must stay hidden.
      onContextMenu={(event) => event.preventDefault()}
      style={cardStyle}
    >
      <header
        className="pa-card-header"
        onContextMenu={onContextMenu ? (event) => { event.preventDefault(); onActivate(id); onContextMenu(id, event.clientX, event.clientY); } : undefined}
        onPointerDown={(event) => beginDrag(event, "move")}
        onPointerMove={onPointerMove}
        onPointerUp={endDrag}
        onPointerCancel={endDrag}
        title={tooltip}
      >
        <span className="pa-card-dot" aria-hidden="true" />
        <span className="pa-card-title">
          <span className="pa-t-name">{name}</span>
          <i className="pa-t-sep" aria-hidden="true">·</i>
          <span className="pa-t-provider">{provider}</span>
          <i className="pa-t-sep" aria-hidden="true">·</i>
          <span className={`pa-t-cap ${capabilityClass(capability)}`}>{capability}</span>
          <i className="pa-t-sep" aria-hidden="true">·</i>
          <span className={`pa-t-perm${permission.startsWith("yolo") ? " is-yolo" : ""}`}>{permission}</span>
          <i className="pa-t-sep" aria-hidden="true">·</i>
          <span className={`pa-t-status is-${statusTone(primary.line)}`}>{compactStatusTitle(primary.line)}</span>
          {worktree ? (
            <>
              <i className="pa-t-sep" aria-hidden="true">·</i>
              <span className="pa-t-worktree" title={`git worktree · branch paintade/${worktree}`}>wt {worktree}</span>
            </>
          ) : null}
          {diff && diff.files > 0 ? (
            <>
              <i className="pa-t-sep" aria-hidden="true">·</i>
              <button
                type="button"
                className="pa-t-diff"
                title={`${diff.files} file${diff.files === 1 ? "" : "s"} changed · +${diff.added} −${diff.removed} — click to view the diff`}
                aria-label={`Show git diff for ${name}`}
                onPointerDown={(event) => event.stopPropagation()}
                onClick={(event) => { event.stopPropagation(); onDiffClick?.(id); }}
              >
                ±{diff.files}
                {diff.added + diff.removed > 0 ? ` +${diff.added} −${diff.removed}` : ""}
              </button>
            </>
          ) : null}
          {activity === "waiting" ? (
            <>
              <i className="pa-t-sep" aria-hidden="true">·</i>
              <span className="pa-t-activity">waiting</span>
            </>
          ) : null}
          {ageLabel ? (
            <>
              <i className="pa-t-sep" aria-hidden="true">·</i>
              <span className="pa-t-age">{`age ${ageLabel}`}</span>
            </>
          ) : null}
        </span>
        {onClose ? (
          <button
            type="button"
            className="pa-card-close"
            aria-label={`Close ${name}`}
            title={`Close ${name}`}
            onPointerDown={(event) => event.stopPropagation()}
            onClick={(event) => {
              event.stopPropagation();
              onClose(id);
            }}
          >
            <svg viewBox="0 0 8 8" aria-hidden="true">
              <path
                d="M1 1 L7 7 M7 1 L1 7"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.2"
              />
            </svg>
          </button>
        ) : null}
      </header>
      <div className="pa-card-rule" aria-hidden="true" />
      <div className="pa-card-body">{children}</div>
      {progress ? (
        <div
          className={`pa-card-progress is-${progressTone}`}
          role="progressbar"
          aria-valuemin={0}
          aria-valuemax={100}
          aria-valuenow={progress.state === 3 ? undefined : Math.min(100, progress.progress)}
          aria-label={progressLabel}
        >
          <i style={progress.state === 3 ? undefined : { width: `${Math.min(100, Math.max(0, progress.progress))}%` }} />
        </div>
      ) : null}
      <button
        type="button"
        className="pa-card-resize"
        aria-label={`Resize ${name}`}
        title={`Resize ${name}`}
        onPointerDown={(event) => beginDrag(event, "resize")}
        onPointerMove={onPointerMove}
        onPointerUp={endDrag}
        onPointerCancel={endDrag}
      >
        <svg viewBox="0 0 12 12" aria-hidden="true">
          <path
            d="M0 12 L12 0 M5 12 L12 5"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.2"
          />
        </svg>
      </button>
    </article>
  );
}

export type { WorldFrame };
