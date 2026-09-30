import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";
import type {
  AgentActivity,
  AgentActivityEvent,
  AgentDiff,
  AgentDiffEvent,
  AgentCard,
  AgentNotifyEvent,
  AgentProgress,
  AgentProgressEvent,
  AgentStatusEvent,
  CommandResult,
  PtyDataEvent,
  PtyExitEvent,
  PtyPlatform,
  PtyScrollbackResult,
  WorkspaceSnapshot,
  WorktreeMergeResult,
  WorktreePruneResult,
} from "@paintade/protocol";

export const PTY_DATA_EVENT = "pty://data";
export const PTY_EXIT_EVENT = "pty://exit";
export const AGENT_STATUS_EVENT = "agent://status";
export const AGENT_NOTIFY_EVENT = "agent://notify";

export function isTauri(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

export async function ptyPlatform(): Promise<PtyPlatform> {
  return invoke<PtyPlatform>("pty_platform");
}

export async function workspaceSnapshot(): Promise<WorkspaceSnapshot> {
  return invoke<WorkspaceSnapshot>("workspace_snapshot");
}

export async function agentSpawn(provider: string, name?: string, task?: string, worktree?: boolean): Promise<AgentCard> {
  return invoke<AgentCard>("agent_spawn", { args: { provider, name, task, worktree: worktree === true } });
}

export async function agentClose(agentId: string): Promise<CommandResult> {
  return invoke<CommandResult>("agent_close", { agentId });
}

export async function sendPeer(target: string, text: string): Promise<CommandResult> {
  return invoke<CommandResult>("peer_send_user", { args: { target, text } });
}

/// "remember: …" from the dock — same user-authored shared-memory write
/// voice and the bridge produce.
export async function memoryWrite(key: string, value: string): Promise<void> {
  await invoke("memory_write", { key, value });
}

export async function confirmYes(handle: string): Promise<CommandResult> {
  return invoke<CommandResult>("confirm_yes", { handle });
}

export async function confirmNo(handle: string): Promise<CommandResult> {
  return invoke<CommandResult>("confirm_no", { handle });
}

export async function confirmAnswer(text: string): Promise<CommandResult> {
  return invoke<CommandResult>("confirm_answer", { text });
}

export type ProviderProbeRow = {
  id: string;
  label: string;
  command: string;
  installed: boolean;
  path: string | null;
  capability: "native-mcp" | "cli-fallback" | "unavailable" | string;
};

export async function providerProbe(): Promise<ProviderProbeRow[]> {
  return invoke<ProviderProbeRow[]>("provider_probe");
}

export async function getOnboardingState(): Promise<Record<string, unknown> | null> {
  return invoke<Record<string, unknown> | null>("onboarding_state");
}

export async function setOnboardingState(state: Record<string, unknown>): Promise<void> {
  await invoke("onboarding_set", { state });
}

export async function getConfig(): Promise<Record<string, unknown>> {
  return invoke<Record<string, unknown>>("config_get");
}

let configQueue: Promise<unknown> = Promise.resolve();

/// Read-modify-write of one or more config keys, serialized: overlapping
/// patches each start from the config the previous one wrote, so a slow
/// write can never resurrect stale values of unrelated keys.
export function patchConfig(patch: Record<string, unknown>): Promise<void> {
  const run = configQueue.then(async () => {
    const current = await getConfig();
    await setConfig({ ...current, ...patch });
  });
  configQueue = run.catch(() => undefined);
  return run;
}

export async function setConfig(config: Record<string, unknown>): Promise<void> {
  await invoke("config_set", { config });
}

export async function listProjects(): Promise<{ id: string; name: string; path: string }[]> {
  return invoke("project_list");
}

export async function createProject(name: string): Promise<{ id: string; name: string; path: string }> {
  return invoke("project_create", { name });
}

export async function selectProject(id: string): Promise<void> {
  await invoke("project_select", { id });
}

export async function openProject(path: string): Promise<{ id: string; name: string; path: string }> {
  return invoke("project_open", { path });
}

export async function forgetProject(id: string): Promise<void> {
  await invoke("project_forget", { id });
}

export async function arrangeNow(): Promise<void> {
  await invoke("arrange_now");
}

export async function reportViewport(width: number, height: number): Promise<void> {
  await invoke("canvas_viewport", { width, height });
}

export async function updateLayout(agentId: string, frame: { x: number; y: number; width: number; height: number }): Promise<void> {
  await invoke("layout_update", { agentId, frame });
}

export async function updateBrowserLayout(browserId: string, frame: { x: number; y: number; width: number; height: number }): Promise<void> {
  await invoke("browser_layout_update", { browserId, frame });
}

export async function focusAgent(agentId: string): Promise<void> {
  await invoke("focus_agent", { agentId });
}

export async function focusBrowser(browserId: string): Promise<void> {
  await invoke("focus_browser", { browserId });
}

export async function exitFocus(): Promise<void> {
  await invoke("exit_focus");
}

/// "reveal <agent>" — the host resolves the workspace from its own card
/// record and opens it in the file manager; no webview-side path grant.
export async function revealWorkspace(agentId: string): Promise<void> {
  await invoke("reveal_workspace", { agentId });
}

export async function closeBrowser(browserId: string): Promise<CommandResult> {
  return invoke<CommandResult>("close_browser", { browserId });
}

// In-app page views for persisted research cards. `frame` is the card's
// content rect in window coordinates — the card chrome stays DOM-side.
export async function browserViewSync(browserId: string, frame: { x: number; y: number; width: number; height: number }): Promise<void> {
  await invoke("browser_view_sync", { browserId, frame });
}

export async function browserViewHide(browserId: string): Promise<void> {
  await invoke("browser_view_hide", { browserId });
}

export async function browserViewNavigate(browserId: string, url: string): Promise<void> {
  await invoke("browser_view_navigate", { browserId, url });
}

export async function browserViewHistory(browserId: string, delta: -1 | 1): Promise<void> {
  await invoke("browser_view_history", { browserId, delta });
}

export async function browserViewReload(browserId: string): Promise<void> {
  await invoke("browser_view_reload", { browserId });
}

export async function openEditor(args: { path?: string; title?: string }): Promise<import("@paintade/protocol").EditorCard> {
  return invoke("editor_open", { args });
}

export async function writeEditor(editorId: string, content: string): Promise<void> {
  await invoke("editor_write", { args: { editorId, content } });
}

export async function loadEditor(editorId: string, path: string): Promise<import("@paintade/protocol").EditorCard> {
  return invoke("editor_load", { args: { editorId, path } });
}

export async function closeEditor(editorId: string): Promise<void> {
  await invoke("editor_close", { editorId });
}

export async function updateEditorLayout(editorId: string, frame: { x: number; y: number; width: number; height: number }): Promise<void> {
  await invoke("editor_layout_update", { editorId, frame });
}

export async function openPreview(input: { url?: string; path?: string; title?: string }): Promise<{ kind: string; url: string; title: string }> {
  return invoke("preview_open", { args: input });
}

export async function ptyWrite(agentId: string, data: string): Promise<void> {
  await invoke("pty_write", { agentId, data });
}

export async function ptyResize(agentId: string, cols: number, rows: number): Promise<void> {
  await invoke("pty_resize", { agentId, cols, rows });
}

export async function ptyScrollback(agentId: string): Promise<PtyScrollbackResult> {
  return invoke<PtyScrollbackResult>("pty_scrollback", { agentId });
}

export function decodePtyData(data: string): Uint8Array {
  const binary = atob(data);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

export async function listenPtyData(handler: (event: PtyDataEvent) => void): Promise<UnlistenFn> {
  return listen<PtyDataEvent>(PTY_DATA_EVENT, (event) => handler(event.payload));
}

export async function listenPtyExit(handler: (event: PtyExitEvent) => void): Promise<UnlistenFn> {
  return listen<PtyExitEvent>(PTY_EXIT_EVENT, (event) => handler(event.payload));
}

export async function listenAgentStatus(
  handler: (event: AgentStatusEvent) => void,
): Promise<UnlistenFn> {
  return listen<AgentStatusEvent>(AGENT_STATUS_EVENT, (event) => handler(event.payload));
}

export async function listenAgentActivity(
  handler: (event: AgentActivityEvent) => void,
): Promise<UnlistenFn> {
  return listen<AgentActivityEvent>("agent://activity", (event) => handler(event.payload));
}

/// Agent-raised notifications — an agent that prints `ESC ] 9 ; msg` or
/// `ESC ] 777 ; notify ; title ; body` emits here, independent of provider.
export async function listenAgentNotify(
  handler: (event: AgentNotifyEvent) => void,
): Promise<UnlistenFn> {
  return listen<AgentNotifyEvent>(AGENT_NOTIFY_EVENT, (event) => handler(event.payload));
}

/// Seed for the per-agent activity map — `agent://activity` emits only on
/// transitions, so a webview that (re)loaded while an agent was already
/// waiting at a prompt would otherwise never show its badge.
export async function agentActivities(): Promise<Record<string, AgentActivity>> {
  return invoke<Record<string, AgentActivity>>("agent_activities");
}

/// Per-card git dirty state — the host sweep emits `agent://diff` on
/// change; the seed covers the reload gap like `agent_activities`.
export async function listenAgentDiff(
  handler: (event: AgentDiffEvent) => void,
): Promise<UnlistenFn> {
  return listen<AgentDiffEvent>("agent://diff", (event) => handler(event.payload));
}
export async function agentDiffs(): Promise<Record<string, AgentDiff>> {
  return invoke<Record<string, AgentDiff>>("agent_diffs");
}

/// `wt: clean` — prunes clean managed worktrees of the active project;
/// removed slugs plus kept ones (with the reason) come back for feedback.
export async function worktreePrune(): Promise<WorktreePruneResult> {
  return invoke<WorktreePruneResult>("worktree_prune");
}

/// `wt: merge` — lands `paintade/<slug>` on the project checkout and
/// cleans up what survives. Omitting `slug` merges the only candidate.
export async function worktreeMerge(slug?: string): Promise<WorktreeMergeResult> {
  return invoke<WorktreeMergeResult>("worktree_merge", { slug: slug ?? null });
}

/// `±` chip click — the actual `git diff HEAD` text of the card's
/// workspace ("" = clean). Errors when the workspace is not a repo.
export async function agentDiffText(agentId: string): Promise<string> {
  return invoke<string>("agent_diff_text", { agentId });
}

/// "restart <name>" / context menu — respawns the card's provider in the
/// same workspace + frame under the same agent id. Restart kills the live
/// session, so it may answer with a confirmation question first.
export async function agentRestart(agentId: string): Promise<CommandResult> {
  return invoke<CommandResult>("agent_restart", { agentId });
}

/// `all: <body>` — fanout to every open provider card under one shared
/// confirmation slot.
export async function peerBroadcast(text: string): Promise<CommandResult> {
  return invoke<CommandResult>("peer_broadcast", { text });
}

/// "rename <name> to <new>" — display-name change on a live card.
export async function agentRename(agentId: string, name: string): Promise<CommandResult> {
  return invoke<CommandResult>("agent_rename", { agentId, name });
}

/// "export <name>" / context menu — writes the ANSI-stripped scrollback
/// to the path the user picked in the save dialog.
export async function exportTranscript(agentId: string, path: string): Promise<void> {
  return invoke<void>("export_transcript", { agentId, path });
}

/// `OSC 9;4` card progress — emitted on change; `agent_progress` seeds the
/// last reported value after a webview reload (same pattern as diffs).
export async function listenAgentProgress(
  handler: (event: AgentProgressEvent) => void,
): Promise<UnlistenFn> {
  return listen<AgentProgressEvent>("agent://progress", (event) => handler(event.payload));
}
export async function agentProgress(): Promise<Record<string, AgentProgress>> {
  return invoke<Record<string, AgentProgress>>("agent_progress");
}

export async function listenWorkspaceSnapshot(
  handler: (snapshot: WorkspaceSnapshot) => void,
): Promise<UnlistenFn> {
  return listen<WorkspaceSnapshot>("workspace://snapshot", (event) => handler(event.payload));
}

export async function listenConfirmation(
  handler: (question: { handle: string; text: string; target?: string | null; ttl_secs?: number }) => void,
): Promise<UnlistenFn> {
  return listen("confirm://ask", (event) => handler(event.payload as { handle: string; text: string; target?: string | null; ttl_secs?: number }));
}

export async function listenConfirmationExpired(handler: (handle: string) => void): Promise<UnlistenFn> {
  return listen<string>("confirm://expired", (event) => handler(event.payload));
}

export async function listenPreviewOpened(
  handler: (preview: { kind: string; url: string; title: string }) => void,
): Promise<UnlistenFn> {
  return listen("preview://opened", (event) => handler(event.payload as { kind: string; url: string; title: string }));
}

export async function listenPeerMessage(
  handler: (message: { id: string; target_name: string; status: string; error: string | null; user_origin: boolean; terminal_transition: boolean }) => void,
): Promise<UnlistenFn> {
  return listen("peer://message", (event) => handler(event.payload as { id: string; target_name: string; status: string; error: string | null; user_origin: boolean; terminal_transition: boolean }));
}

export async function listenMenuAction(handler: (id: string) => void): Promise<UnlistenFn> {
  return listen<string>("menu://action", (event) => handler(event.payload));
}

export async function wallpaperImport(path: string): Promise<string> {
  return invoke<string>("wallpaper_import", { path });
}

export async function wallpaperData(): Promise<string | null> {
  return invoke<string | null>("wallpaper_data");
}

/// Read-only local media probe for the ambient chip — macOS Spotify/Music
/// via AppleScript, Linux MPRIS via playerctl, `null` when nothing plays.
/// `playing` distinguishes paused tracks (chip stays visible so the hover
/// controls can resume them); `position_secs`/`duration_secs` are `0` when
/// the player reports no usable metadata.
export type NowPlaying = {
  player: string;
  artist: string;
  title: string;
  playing: boolean;
  position_secs: number;
  duration_secs: number;
  artwork_url: string;
};

export async function mediaNowPlaying(): Promise<NowPlaying | null> {
  return invoke<NowPlaying | null>("media_now_playing");
}

/// Host-side media watcher: while `enabled` it probes adaptively (2s playing
/// / 3s paused / 8s idle) and emits `media://now-playing` on every change —
/// replaces frontend polling so track changes surface almost instantly.
export async function mediaWatch(enabled: boolean): Promise<void> {
  return invoke("media_watch", { enabled });
}

export async function listenNowPlaying(
  handler: (info: NowPlaying | null) => void,
): Promise<UnlistenFn> {
  return listen("media://now-playing", (event) => handler(event.payload as NowPlaying | null));
}

export type MediaAction = "next" | "previous" | "toggle" | "seek";

/// Transport for the hover mini-player. `player` is the probed player name
/// (`Spotify`/`Music` on macOS, the MPRIS name on Linux); the host maps it
/// to a fixed script or a `playerctl -p` argv item, so nothing here can
/// inject into AppleScript or a shell. `seek` needs `positionSecs`.
export async function mediaControl(
  player: string,
  action: MediaAction,
  positionSecs?: number,
): Promise<void> {
  return invoke("media_control", { player, action, positionSecs: positionSecs ?? null });
}

/// Bring the probed player's app window forward (macOS `open -a`, Linux
/// MPRIS `Raise`). Fails quietly on platforms without support — the chip
/// treats it as a no-op.
export async function mediaOpenPlayer(player: string): Promise<void> {
  return invoke("media_open_player", { player });
}

/// Next calendar event line — EventKit via `osascript` on macOS, `khal`
/// on Linux; `null` when no source exists or nothing is scheduled.
/// Ambient agenda chip source, polled only while `agendaEnabled` is on.
export async function agendaNext(): Promise<string | null> {
  return invoke<string | null>("agenda_next");
}

// Voice surface — Grok OAuth state, Realtime session control and the
// standalone-TTS events. Tokens and PCM never cross this boundary.

export type VoiceStatus = {
  oauth: "connected" | "missing" | "expired" | "invalid";
  detail: string;
  realtime: boolean;
  /// Which API keys are stored (e.g. `{ openai: true, groq: false }`) —
  /// presence only; the host never returns a key.
  keys?: Record<string, boolean>;
};

export type KeyProviderId = "openai" | "groq";

/// Store an API key host-side. Write-only: nothing reads it back.
export async function voiceKeySet(provider: KeyProviderId, key: string): Promise<void> {
  return invoke("voice_key_set", { provider, key });
}

export async function voiceKeyClear(provider: KeyProviderId): Promise<void> {
  return invoke("voice_key_clear", { provider });
}

export async function voiceStatus(): Promise<VoiceStatus> {
  return invoke<VoiceStatus>("voice_status");
}

export async function voiceStart(): Promise<void> {
  return invoke<void>("voice_start");
}

export async function voiceStop(): Promise<void> {
  return invoke<void>("voice_stop");
}

export async function voiceSpeak(text: string): Promise<void> {
  return invoke<void>("voice_speak", { text });
}

export async function listenVoiceState(
  handler: (state: { state?: string; speaking?: boolean }) => void,
): Promise<UnlistenFn> {
  return listen("voice:state", (event) => handler(event.payload as { state?: string; speaking?: boolean }));
}

export async function listenVoiceTranscript(
  handler: (line: { role: string; text: string }) => void,
): Promise<UnlistenFn> {
  return listen("voice:transcript", (event) => handler(event.payload as { role: string; text: string }));
}

export async function listenVoiceError(handler: (message: string) => void): Promise<UnlistenFn> {
  return listen("voice:error", (event) => handler((event.payload as { message: string }).message));
}

export async function listenVoiceTts(
  handler: (clip: { id: number; audio: string }) => void,
): Promise<UnlistenFn> {
  return listen("voice:tts", (event) => handler(event.payload as { id: number; audio: string }));
}

export async function listenVoiceTtsStop(handler: () => void): Promise<UnlistenFn> {
  return listen("voice:tts-stop", handler);
}

/// (Re)bind the global hold-to-talk accelerator host-side. `enabled=false`
/// unregisters whatever we registered; an invalid or taken shortcut comes
/// back as an error string for the settings field to show.
export async function voicePttBind(enabled: boolean, shortcut: string): Promise<void> {
  return invoke("voice_ptt_bind", { enabled, shortcut });
}

/// `voice:ptt` — `true` while the global hold-to-talk key is held down.
export async function listenVoicePtt(handler: (pressed: boolean) => void): Promise<UnlistenFn> {
  return listen<boolean>("voice:ptt", (event) => handler(event.payload));
}

/// (Re)bind the global dictate hold key — same mechanics as push-to-talk,
/// but the clip is transcribed through xAI STT on release instead of opening
/// a Realtime session.
export async function voiceDictateBind(enabled: boolean, shortcut: string): Promise<void> {
  return invoke("voice_dictate_bind", { enabled, shortcut });
}

/// Release every hold key while a Settings capture field records, so the
/// combo being recorded is not swallowed by its own global hotkey.
export async function voiceHotkeysSuspend(suspended: boolean): Promise<void> {
  if (!isTauri()) return;
  return invoke("voice_hotkeys_suspend", { suspended });
}

/// Start a dictation hold — the host records the microphone until
/// `voiceDictateStop`. Refuses while a Realtime session owns the mic.
export async function voiceDictateStart(): Promise<void> {
  return invoke("voice_dictate_start");
}

/// End the hold and return the transcript ("" when nothing was recording
/// or the clip was empty).
export async function voiceDictateStop(): Promise<string> {
  return invoke("voice_dictate_stop");
}

/// `voice:dictate` — `true` while the global dictate key is held down.
export async function listenVoiceDictate(handler: (pressed: boolean) => void): Promise<UnlistenFn> {
  return listen<boolean>("voice:dictate", (event) => handler(event.payload));
}
