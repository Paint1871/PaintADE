import "./paintade.css";

export {
  ACCENT,
  MIN_CARD_SIZE,
  NAME_POOL,
  PROVIDER_ACCENT,
  formatStatusLine,
} from "./theme";
export type {
  AccentName,
  Callsign,
  Capability,
  PermissionMode,
  WorldFrame,
} from "./theme";

export { GlassCard } from "./GlassCard";
export type { GlassCardProps } from "./GlassCard";

export { scopeWorkspacePath, worktreeSlug } from "./worktree";

export { CommandDock } from "./CommandDock";
export type { CommandDockProps, VoiceDockState } from "./CommandDock";

export { DockMenu } from "./DockMenu";
export type { DockMenuEntry, DockMenuProps } from "./DockMenu";

export { DispatchTrails, dispatchTrailPlan } from "./DispatchTrail";
export type { DispatchTrailSpec } from "./DispatchTrail";

export { FeedbackStrip } from "./FeedbackStrip";
export type { FeedbackEntry, FeedbackStripProps } from "./FeedbackStrip";
