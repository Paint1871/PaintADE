import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";
import type {
  AgentCard,
  AgentStatusEvent,
  CommandResult,
  PtyDataEvent,
  PtyExitEvent,
  PtyPlatform,
  PtyScrollbackResult,
  WorkspaceSnapshot,
} from "@paintade/protocol";

export const PTY_DATA_EVENT = "pty://data";
export const PTY_EXIT_EVENT = "pty://exit";
export const AGENT_STATUS_EVENT = "agent://status";

export function isTauri(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

export async function ptyPlatform(): Promise<PtyPlatform> {
  return invoke<PtyPlatform>("pty_platform");
}

export async function workspaceSnapshot(): Promise<WorkspaceSnapshot> {
  return invoke<WorkspaceSnapshot>("workspace_snapshot");
}

export async function agentSpawn(provider: string, name?: string, task?: string): Promise<AgentCard> {
  return invoke<AgentCard>("agent_spawn", { args: { provider, name, task } });
}

export async function agentClose(agentId: string): Promise<CommandResult> {
  return invoke<CommandResult>("agent_close", { agentId });
}

export async function sendPeer(target: string, text: string): Promise<CommandResult> {
  return invoke<CommandResult>("peer_send_user", { args: { target, text } });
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

export async function listenWorkspaceSnapshot(
  handler: (snapshot: WorkspaceSnapshot) => void,
): Promise<UnlistenFn> {
  return listen<WorkspaceSnapshot>("workspace://snapshot", (event) => handler(event.payload));
}

export async function listenConfirmation(
  handler: (question: { handle: string; text: string; target?: string | null }) => void,
): Promise<UnlistenFn> {
  return listen("confirm://ask", (event) => handler(event.payload as { handle: string; text: string; target?: string | null }));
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
  handler: (message: { id: string; target_name: string; status: string; error: string | null }) => void,
): Promise<UnlistenFn> {
  return listen("peer://message", (event) => handler(event.payload as { id: string; target_name: string; status: string; error: string | null }));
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

// Voice surface — Grok OAuth state, Realtime session control and the
// standalone-TTS events. Tokens and PCM never cross this boundary.

export type VoiceStatus = {
  oauth: "connected" | "missing" | "expired" | "invalid";
  detail: string;
  realtime: boolean;
};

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
