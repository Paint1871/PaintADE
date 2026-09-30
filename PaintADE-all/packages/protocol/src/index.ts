export const PEER_MESSAGE_STATUSES = [
  "queued",
  "delivered",
  "processing",
  "complete",
  "failed",
] as const;

export type PeerMessageStatus = (typeof PEER_MESSAGE_STATUSES)[number];

export const LAUNCH_STATES = ["created", "ready", "failed"] as const;
export type LaunchState = (typeof LAUNCH_STATES)[number];

export const FAILURE_KINDS = [
  "cli-missing",
  "workspace-unavailable",
  "launch-timeout",
  "process-exited",
  "unknown",
] as const;
export type FailureKind = (typeof FAILURE_KINDS)[number];

export type AgentStatusEvent = {
  agent_id: string;
  launch_state: LaunchState;
  failure_kind: FailureKind | null;
  title: string;
  detail: string;
};

/// `agent://activity` — busy/waiting/idle derived host-side from terminal
/// output; emitted only on transitions. `waiting` means the agent is
/// sitting at a prompt and producing nothing.
export type AgentActivity = "busy" | "waiting" | "idle";
export type AgentActivityEvent = {
  agent_id: string;
  activity: AgentActivity;
};

/// `agent://notify` — agent-raised notification from an `OSC 9`/`OSC 777`
/// escape sequence in its own PTY output. `title` is empty for plain
/// `OSC 9`; both fields are host-sanitized (control characters stripped,
/// 200-char cap).
export type AgentNotifyEvent = {
  agent_id: string;
  title: string;
  body: string;
};

/// `agent://diff` — per-card git dirty state from the host sweep, emitted
/// on change. `files` counts changed paths incl. untracked; `added`/
/// `removed` are line counts vs HEAD (0 on unborn HEAD or non-repo
/// workspaces, which never appear in the map).
export type AgentDiff = {
  files: number;
  added: number;
  removed: number;
};
export type AgentDiffEvent = AgentDiff & { agent_id: string };

/// `worktree_prune` result — removed slugs plus kept ones with a
/// one-word reason ("open card" | "dirty or locked" | "not managed").
export type WorktreePruneResult = {
  removed: string[];
  kept: [string, string][];
};

/// `worktree_merge` result — `kept` explains why the checkout/branch
/// survived ("open card" | "dirty or locked" | "branch kept").
export type WorktreeMergeResult = {
  slug: string;
  commits_merged: number;
  worktree_removed: boolean;
  branch_deleted: boolean;
  kept: string | null;
};

/// `OSC 9;4;state;progress` (ConEmu/Windows Terminal) — parsed host-side
/// from the PTY stream; the card chrome renders a bottom-edge strip.
/// `state`: 0 hidden, 1 normal, 2 error, 3 indeterminate, 4 warning.
/// `progress` is 0-100 when determinate.
export type AgentProgress = {
  state: number;
  progress: number;
};
export type AgentProgressEvent = AgentProgress & { agent_id: string };

export type PtyDataEvent = {
  agent_id: string;
  data: string;
  seq: number;
};

export type PtyScrollbackResult = {
  agent_id: string;
  data: string;
  last_seq: number;
};

export type PtyExitEvent = {
  agent_id: string;
  exit_code: number | null;
};

export type PtyPlatform = {
  supported: boolean;
  os: "macos" | "linux" | "windows" | string;
};

export type WorldFrame = { x: number; y: number; width: number; height: number };

export type AgentCard = {
  id: string;
  name: string;
  provider: string;
  capability: "native-mcp" | "cli-fallback" | "unavailable" | string;
  permission: string;
  lifecycle: string;
  detail: string;
  task_status: string;
  task_detail: string;
  workspace: string | null;
  frame: WorldFrame;
};

export type StoredBrowser = {
  id: string;
  url: string;
  title: string;
  source_name: string | null;
  is_local_preview: boolean;
  x: number;
  y: number;
  width: number;
  height: number;
  world_x: number | null;
  world_y: number | null;
  world_width: number | null;
  world_height: number | null;
};

export type WorkspaceSnapshot = {
  agents: AgentCard[];
  browsers: StoredBrowser[];
  editors: EditorCard[];
  projects: { id: string; name: string; path: string }[];
  current_project: string | null;
  current_project_path: string | null;
  focused_agent: string | null;
  focused_browser: string | null;
  persistence_ok: boolean;
  pty_supported: boolean;
  revision?: number;
};

export type EditorCard = {
  id: string;
  path: string | null;
  title: string;
  content: string;
  frame: WorldFrame;
};

export type CommandResult = {
  status: string;
  message: string;
  message_id: string | null;
  confirmation: { handle: string; text: string; target?: string | null; ttl_secs?: number } | null;
};
