import { useCallback, useEffect, useRef, useState } from "react";
import type { ReactNode } from "react";
import { open as openDialog } from "@tauri-apps/plugin-dialog";
import { check as checkForUpdate, type Update } from "@tauri-apps/plugin-updater";
import { getConfig, isTauri, providerProbe, setConfig, voiceHotkeysSuspend, voiceKeyClear, voiceKeySet, voiceSpeak, voiceStatus, wallpaperImport, workspaceSnapshot } from "./pty";
import type { KeyProviderId, ProviderProbeRow, VoiceStatus } from "./pty";
import type { AgentCard } from "@paintade/protocol";
import { WALLPAPERS, resolveWallpaper } from "./wallpapers";
import { captureKeyVerdict, DEFAULT_DICTATE_KEY, DEFAULT_PTT_KEY, formatShortcut, holdKeyVerdict, isBareFunctionKey, MODIFIER_CODES, PLATFORM } from "./accelerator";

type Config = {
  confirmMode: string;
  agentPermissionMode: string;
  voiceInterfaceEnabled: boolean;
  acpEnabled: boolean;
  editorCardsEnabled: boolean;
  canvasNavigationEnabled: boolean;
  feedbackStripEnabled: boolean;
  nowPlayingEnabled: boolean;
  voicePttEnabled: boolean;
  voicePttKey: string;
  voiceDictateEnabled: boolean;
  voiceDictateKey: string;
  screenReaderEnabled: boolean;
  completionSoundEnabled: boolean;
  agendaEnabled: boolean;
  ttsEngine: string;
  realtimeProvider: string;
  sttProvider: string;
  openaiVoice: string;
  openaiRealtimeModel: string;
  grokRealtimeVoice: string;
  grokRealtimeModel: string;
  grokRealtimeIdleTimeoutSec: number;
  autoArrangeMode: string;
  scrim: number;
  wallpaper: string | null;
};

const DEFAULT_CONFIG: Config = {
  confirmMode: "dangerous",
  agentPermissionMode: "normal",
  voiceInterfaceEnabled: false,
  acpEnabled: false,
  editorCardsEnabled: false,
  canvasNavigationEnabled: false,
  feedbackStripEnabled: true,
  nowPlayingEnabled: true,
  voicePttEnabled: false,
  voicePttKey: DEFAULT_PTT_KEY,
  voiceDictateEnabled: false,
  voiceDictateKey: DEFAULT_DICTATE_KEY,
  screenReaderEnabled: false,
  completionSoundEnabled: true,
  agendaEnabled: false,
  ttsEngine: "off",
  realtimeProvider: "grok",
  sttProvider: "grok",
  openaiVoice: "marin",
  openaiRealtimeModel: "gpt-realtime",
  grokRealtimeVoice: "eve",
  grokRealtimeModel: "grok-voice-latest",
  grokRealtimeIdleTimeoutSec: 120,
  autoArrangeMode: "manual",
  scrim: 0.14,
  wallpaper: null,
};

type Page = "Overview" | "Voice & connections" | "Workspace" | "Safety" | "Shortcuts" | "Activity";
const PAGES: Page[] = ["Overview", "Voice & connections", "Workspace", "Safety", "Shortcuts", "Activity"];

const PAGE_META: Record<Page, { icon: string; subtitle: string }> = {
  Overview: { icon: "▦", subtitle: "Live status and quick jumps into each area." },
  "Voice & connections": { icon: "◖", subtitle: "Provider access, Grok sign-in, and realtime voice." },
  Workspace: { icon: "▱", subtitle: "Wallpaper, cards, and how the workspace behaves." },
  Safety: { icon: "◇", subtitle: "Agent permissions and PaintADE confirmations." },
  Shortcuts: { icon: "⌨", subtitle: "Keyboard access across the workspace." },
  Activity: { icon: "▤", subtitle: "A read-only view of this workspace." },
};

type Tone = "cyan" | "mint" | "amber" | "violet" | "blue";

type Props = {
  onClose: () => void;
  onFeedback: (text: string) => void;
  onWallpaperChange: (value: string | null) => void;
  onScrimChange: (value: number) => void;
  onFeedbackStripChange: (value: boolean) => void;
  onNowPlayingChange: (value: boolean) => void;
  onVoiceEnabledChange: (value: boolean) => void;
  onPttChange: (enabled: boolean, key: string) => void;
  onDictateChange: (enabled: boolean, key: string) => void;
  onScreenReaderChange: (value: boolean) => void;
  onCompletionSoundChange: (value: boolean) => void;
  onAgendaChange: (value: boolean) => void;
  /// An update the background check already fetched — the row switches to
  /// a direct install instead of re-checking.
  pendingUpdate: Update | null;
  onUpdateInstalled: () => void;
};

type SegOption<V extends string | number = string | number> = { value: V; title: string; detail?: string; destructive?: boolean };

const PERMISSION_ROWS: SegOption<string>[] = [
  { value: "normal", title: "Normal", detail: "Provider decides — the safe default" },
  { value: "auto", title: "Auto", detail: "Provider auto-accept mode" },
  { value: "yolo", title: "CLI YOLO", detail: "Skips provider confirmations", destructive: true },
];

const ARRANGE_ROWS: SegOption<string>[] = [
  { value: "manual", title: "Manual", detail: "Keep positions" },
  { value: "newCards", title: "New cards", detail: "Place new cards only" },
  { value: "automatic", title: "Automatic", detail: "On open/close" },
];

const SCRIM_ROWS: SegOption<number>[] = [
  { value: 0.08, title: "Light", detail: "More wallpaper visible" },
  { value: 0.14, title: "Balanced", detail: "A readable middle ground" },
  { value: 0.24, title: "Dim", detail: "More contrast behind cards" },
  { value: 0.34, title: "Dark", detail: "Maximum focus on the UI" },
];

// Swift SettingsPanel parity: three real modes. The legacy "never" file
// value is a bypass alias the host normalizes to "yolo" on load — it is
// never a distinct "decline" mode.
const CONFIRM_ROWS: SegOption<string>[] = [
  { value: "dangerous", title: "Standard", detail: "Confirm dangerous actions only" },
  { value: "always", title: "Strict", detail: "Ask before every provider task" },
  { value: "yolo", title: "YOLO", detail: "Skips confirmations entirely", destructive: true },
];

// Swift `GrokRealtimeVoice` allowed voices — the host validates the same set.
const GROK_VOICE_ROWS: SegOption<string>[] = [
  { value: "eve", title: "Eve", detail: "Default Grok voice" },
  { value: "ara", title: "Ara", detail: "Warm alto" },
  { value: "leo", title: "Leo", detail: "Calm baritone" },
  { value: "rex", title: "Rex", detail: "Bright tenor" },
  { value: "sal", title: "Sal", detail: "Soft neutral" },
];

// OpenAI voices valid for both Realtime and TTS — the host validates the
// same set (`OPENAI_VOICES`), so one choice serves every OpenAI surface.
const OPENAI_VOICES: { value: string; title: string }[] = [
  { value: "marin", title: "Marin" },
  { value: "cedar", title: "Cedar" },
  { value: "alloy", title: "Alloy" },
  { value: "ash", title: "Ash" },
  { value: "ballad", title: "Ballad" },
  { value: "coral", title: "Coral" },
  { value: "echo", title: "Echo" },
  { value: "sage", title: "Sage" },
  { value: "shimmer", title: "Shimmer" },
  { value: "verse", title: "Verse" },
];

const TTS_ROWS: SegOption<string>[] = [
  { value: "off", title: "Off", detail: "No spoken status output" },
  { value: "grok", title: "Grok", detail: "xAI voices for status phrases — uses your Grok sign-in" },
  { value: "openai", title: "OpenAI", detail: "OpenAI voices for status phrases — uses your OpenAI API key" },
];

const REALTIME_ROWS: SegOption<string>[] = [
  { value: "grok", title: "Grok", detail: "Grok Realtime over your Grok CLI sign-in (SuperGrok)" },
  { value: "openai", title: "OpenAI", detail: "OpenAI Realtime (gpt-realtime) billed to your OpenAI API key" },
];

const STT_ROWS: SegOption<string>[] = [
  { value: "grok", title: "Grok", detail: "xAI speech-to-text over your Grok CLI sign-in" },
  { value: "openai", title: "OpenAI", detail: "gpt-4o-mini-transcribe billed to your OpenAI API key" },
  { value: "groq", title: "Groq Whisper", detail: "Whisper large-v3-turbo on Groq — very fast and cheap, needs a Groq API key" },
];

/// Which credential a backend needs, or null when it is ready to use.
function backendNeeds(backend: string, voice: VoiceStatus | null): string | null {
  if (backend === "off") return null;
  if (backend === "grok") return voice && (voice.oauth === "missing" || voice.oauth === "invalid") ? "Needs a Grok CLI sign-in." : null;
  if (backend === "openai") return voice?.keys?.openai ? null : "Needs an OpenAI API key — add it under Provider access.";
  if (backend === "groq") return voice?.keys?.groq ? null : "Needs a Groq API key — add it under Provider access.";
  return null;
}

function backendTitle(rows: SegOption<string>[], value: string): string {
  return rows.find((row) => row.value === value)?.title ?? value;
}

// `grok_realtime_idle_timeout_sec`: mic silence before a Realtime session
// ends itself — 0 disables the guard. The host clamps to 0…3600 s.
const IDLE_ROWS: SegOption<number>[] = [
  { value: 60, title: "1 min", detail: "Aggressive — saves voice budget" },
  { value: 120, title: "2 min", detail: "Default balance" },
  { value: 300, title: "5 min", detail: "Relaxed pauses between turns" },
  { value: 900, title: "15 min", detail: "Long thinking gaps" },
  { value: 0, title: "Never", detail: "The session stays open until you stop it" },
];

const SHORTCUT_GROUPS: { title: string; subtitle: string; rows: { key: string; title: string; detail: string; live?: "ptt" | "dictate" }[] }[] = [
  {
    title: "App-wide",
    subtitle: "Works even when an agent card is active",
    rows: [
      { key: "⌥ SPACE", title: "Command search", detail: "Search agents and actions" },
      { key: "⌘ ,", title: "Settings", detail: "Open this panel" },
      { key: "⌥⌘ V", title: "Toggle voice", detail: "Start or stop a Realtime session" },
      { key: "", live: "ptt", title: "Push-to-talk", detail: "Hold to talk, release to stop — global, set on the Voice page" },
      { key: "", live: "dictate", title: "Dictate", detail: "Hold to dictate a prompt, release to send it — transcribed, no spoken reply — set on the Voice page" },
      { key: "CTRL TAB", title: "Next card", detail: "Cycle agent, browser, and editor cards — works even while a terminal is focused; Shift reverses" },
      { key: "⌘ T", title: "New terminal", detail: "Open a plain shell card" },
      { key: "⌘ B", title: "New browser", detail: "Open a research card" },
      { key: "⌃⌘ F", title: "Full screen", detail: "Toggle the window" },
    ],
  },
  {
    title: "Terminal",
    subtitle: "While an agent card is focused",
    rows: [
      { key: "⌘ F", title: "Find in scrollback", detail: "Search the terminal output" },
      { key: "ESC", title: "Close find bar", detail: "Clear matches and refocus the shell" },
    ],
  },
  {
    title: "Command field",
    subtitle: "While the dock field is focused",
    rows: [
      { key: "⌘ ↵", title: "Send raw text", detail: "Send the dock field to the active agent" },
      { key: "TAB", title: "Autocomplete", detail: "Accept the highlighted suggestion" },
      { key: "ESC", title: "Close overlay", detail: "Dismiss search, settings, and panels" },
    ],
  },
];

/// Voice hold keys render their configured binding, not a hard-coded default.
function liveShortcutKey(row: { key: string; live?: "ptt" | "dictate" }, config: Config): string {
  if (row.live === "ptt") return config.voicePttEnabled ? formatShortcut(config.voicePttKey).toUpperCase() : "OFF";
  if (row.live === "dictate") return config.voiceDictateEnabled ? formatShortcut(config.voiceDictateKey).toUpperCase() : "OFF";
  return row.key;
}

// Discoverable dock commands — the parser ships no help surface of its own,
// so the settings panel is the one place that teaches the grammar.
const DOCK_EXAMPLES: { key: string; detail: string }[] = [
  { key: "codex: fix the tests", detail: "Open a provider with a first task" },
  { key: "tell Keno: check the build", detail: "Send a task to an open agent" },
  { key: "remember: builds use pnpm", detail: "Store a note agents can read" },
  { key: "edit src/main.ts", detail: "Open a workspace file in an editor card" },
  { key: "reveal Keno", detail: "Show an agent's folder in the file manager" },
];

function permissionTitle(mode: string): string {
  return { normal: "Normal", auto: "Auto", automatic: "Auto", yolo: "CLI YOLO" }[mode] ?? mode;
}

function confirmTitle(mode: string): string {
  return { dangerous: "Standard", always: "Strict", yolo: "YOLO" }[mode] ?? mode;
}

function scrimTitle(value: number): string {
  return SCRIM_ROWS.find((row) => Math.abs(row.value - value) < 0.035)?.title ?? "Custom";
}

function wallpaperTitle(value: string | null): string {
  if (value === "none") return "None";
  if (value === "custom") return "Custom";
  return resolveWallpaper(value).name;
}

function idleTitle(seconds: number): string {
  if (seconds === 0) return "Never";
  return IDLE_ROWS.find((row) => row.value === seconds)?.title ?? `${Math.round(seconds)} s`;
}

/// Click-to-capture hold-key field: press a combo — or tap a right-hand
/// modifier alone — and the stored value is written for you. Esc cancels.
/// Every hold key is suspended while recording so the pressed key reaches
/// the field instead of firing its own global hotkey, and rejected presses
/// say why instead of leaving a dead-looking "Press a key…".
function ShortcutCapture({ value, taken, takenBy, onPick }: { value: string; taken: string | null; takenBy: string; onPick: (shortcut: string) => void }) {
  const [capturing, setCapturing] = useState(false);
  const [hint, setHint] = useState<string | null>(null);
  // The modifier that started the current chord, while nothing else joined it.
  const loneModifier = useRef<string | null>(null);
  const finish = () => { setCapturing(false); setHint(null); loneModifier.current = null; };

  useEffect(() => {
    if (!capturing) return;
    void voiceHotkeysSuspend(true).catch(() => undefined);
    return () => { void voiceHotkeysSuspend(false).catch(() => undefined); };
  }, [capturing]);

  const pick = (shortcut: string) => {
    if (taken && shortcut === taken) {
      setHint(`${formatShortcut(shortcut)} is already the ${takenBy} key.`);
      return;
    }
    onPick(shortcut);
    finish();
  };

  return (
    <span className="settings-shortcut">
      <button
        type="button"
        className={`settings-row-btn settings-shortcut-capture${capturing ? " is-capturing" : ""}`}
        aria-label={capturing ? "Press a key combination, or tap a right-hand modifier alone. Escape cancels." : `Hold key, currently ${formatShortcut(value)}. Activate to record a new one.`}
        onClick={() => { setCapturing(true); setHint(null); }}
        onBlur={finish}
        onKeyDown={(event) => {
          if (!capturing) return;
          event.preventDefault();
          event.stopPropagation();
          // Escape always cancels — it has no accelerator token, so a
          // modified Escape could never bind and would otherwise dead-end.
          if (event.key === "Escape") {
            finish();
            return;
          }
          if (MODIFIER_CODES.has(event.code)) {
            // Only the first modifier of a chord can become a lone hold key.
            const othersHeld = [event.ctrlKey && !event.code.startsWith("Control"), event.altKey && !event.code.startsWith("Alt"), event.metaKey && !/^(Meta|OS)/.test(event.code), event.shiftKey && !event.code.startsWith("Shift")].some(Boolean);
            loneModifier.current = othersHeld ? null : event.code;
            setHint(null);
            return;
          }
          loneModifier.current = null;
          const verdict = captureKeyVerdict(event);
          if (verdict.kind === "bind") pick(verdict.accelerator);
          else if (verdict.kind === "needs-modifier") setHint("Add Ctrl, ⌥ or ⌘ — or tap a right-hand modifier alone.");
          else setHint("That key cannot be a global shortcut.");
        }}
        onKeyUp={(event) => {
          if (!capturing || !MODIFIER_CODES.has(event.code)) return;
          const lone = loneModifier.current === event.code && !event.ctrlKey && !event.altKey && !event.metaKey && !event.shiftKey;
          loneModifier.current = null;
          if (!lone) return;
          const verdict = holdKeyVerdict(event.code);
          if (verdict.kind === "bind") pick(verdict.token);
          else if (verdict.kind === "left-hand") setHint("Use the right-hand key — the left one is busy with everyday shortcuts.");
          else setHint("That modifier cannot be a hold key on this system.");
        }}
      >
        {capturing ? "Press a key…" : formatShortcut(value)}
      </button>
      {hint ? <small className="settings-shortcut-hint" role="status">{hint}</small> : null}
    </span>
  );
}

/// Row copy for a hold key: how to record one, plus the one trap that makes
/// a bound key look dead — bare F-keys on a Mac keyboard are media keys.
function holdKeyDesc(value: string): string {
  const base = PLATFORM === "linux"
    ? "Click, then press a combo — bare F-keys bind directly, letters need Ctrl or Alt. Works anywhere, even outside the app."
    : "Click, then tap a right-hand modifier alone (Right ⌘, Right ⌥ …) or press a combo. Works anywhere, even outside the app.";
  if (PLATFORM === "mac" && isBareFunctionKey(value)) {
    return `${base} ${value} is a media key on Mac keyboards — hold fn with it, or pick a right-hand modifier.`;
  }
  return base;
}

/// Write-only API key field: paste, save, or remove. The saved key is never
/// shown again — the host only reports whether one is stored. Lives at
/// module scope so the input keeps its state and focus across re-renders.
function ApiKeyField({ provider, label, saved, onChanged, onFeedback }: { provider: KeyProviderId; label: string; saved: boolean; onChanged: () => void; onFeedback: (message: string) => void }) {
  const [draft, setDraft] = useState("");
  const [busy, setBusy] = useState(false);
  const save = () => {
    if (!draft.trim() || busy) return;
    setBusy(true);
    void voiceKeySet(provider, draft)
      .then(() => { setDraft(""); onFeedback(`${label} API key saved.`); onChanged(); })
      .catch((error: unknown) => onFeedback(`ERROR · ${String(error)}`))
      .finally(() => setBusy(false));
  };
  return (
    <span className="settings-key-field">
      <input
        type="password"
        className="settings-key-input"
        placeholder={saved ? "Saved — paste to replace" : "Paste API key"}
        value={draft}
        autoComplete="off"
        spellCheck={false}
        aria-label={`${label} API key`}
        onChange={(event) => setDraft(event.target.value)}
        onKeyDown={(event) => { if (event.key === "Enter") save(); }}
      />
      <button type="button" className="settings-row-btn" disabled={!draft.trim() || busy} onClick={save}>Save</button>
      {saved ? (
        <button
          type="button"
          className="settings-row-btn"
          disabled={busy}
          onClick={() => {
            setBusy(true);
            void voiceKeyClear(provider)
              .then(() => { onFeedback(`${label} API key removed.`); onChanged(); })
              .catch((error: unknown) => onFeedback(`ERROR · ${String(error)}`))
              .finally(() => setBusy(false));
          }}
        >
          Remove
        </button>
      ) : null}
    </span>
  );
}

function oauthBadge(status: VoiceStatus | null): string {
  if (!status) return "Checking…";
  return { connected: "Connected", missing: "Missing", expired: "Expired", invalid: "Invalid" }[status.oauth] ?? status.oauth;
}

// A stored value outside the preset list stays visible as its own segment
// instead of silently showing nothing selected. Preset order is kept;
// "Never"/last entries that are not plain numbers stay at the end.
function withCustom<V extends string | number>(options: SegOption<V>[], current: V, title: string): SegOption<V>[] {
  if (options.some((row) => row.value === current)) return options;
  const custom: SegOption<V> = { value: current, title, detail: "Set outside the presets" };
  const rows = [...options];
  const insertAt = typeof current === "number" && current !== 0
    ? rows.findIndex((row) => typeof row.value === "number" && row.value !== 0 && (row.value as number) > (current as number))
    : -1;
  rows.splice(insertAt === -1 ? rows.length - 1 : insertAt, 0, custom);
  return rows;
}

export function Settings({ onClose, onFeedback, onWallpaperChange, onScrimChange, onFeedbackStripChange, onNowPlayingChange, onVoiceEnabledChange, onPttChange, onDictateChange, onScreenReaderChange, onCompletionSoundChange, onAgendaChange, pendingUpdate, onUpdateInstalled }: Props) {
  const [page, setPage] = useState<Page>(() => {
    // Dev-only: `?settings=<page>` deep-links a page for visual preview.
    const requested = import.meta.env.DEV
      ? new URLSearchParams(window.location.search).get("settings")
      : null;
    return (PAGES as string[]).includes(requested ?? "") ? requested as Page : "Overview";
  });
  const [config, setConfigState] = useState<Config>(DEFAULT_CONFIG);
  const [probes, setProbes] = useState<ProviderProbeRow[]>([]);
  const [activity, setActivity] = useState<{ agents: AgentCard[]; browsers: number; persistenceOk: boolean } | null | undefined>(undefined);
  const [voice, setVoice] = useState<VoiceStatus | null>(null);
  // Re-read after a key is saved/removed so readiness hints update at once.
  const refreshVoice = useCallback(() => { void voiceStatus().then(setVoice).catch(() => undefined); }, []);
  const [updateStatus, setUpdateStatus] = useState<string | null>(null);
  const [offset, setOffset] = useState<{ x: number; y: number } | null>(null);
  const cardRef = useRef<HTMLElement>(null);
  const dragRef = useRef<{ pointer: number; startX: number; startY: number; baseX: number; baseY: number } | null>(null);

  useEffect(() => {
    let disposed = false;
    void getConfig()
      .then((value) => {
        if (!disposed) {
          setConfigState({
            ...DEFAULT_CONFIG,
            ...value,
            wallpaper: typeof value.wallpaper === "string" ? value.wallpaper : null,
          } as Config);
        }
      })
      .catch(() => onFeedback("Settings could not be loaded."));
    return () => { disposed = true; };
  }, [onFeedback]);

  useEffect(() => {
    let alive = true;
    if (page === "Overview" || page === "Voice & connections") void providerProbe().then((list) => { if (alive) setProbes(list); }).catch(() => {});
    if (page === "Overview" || page === "Voice & connections") refreshVoice();
    if (page === "Activity") {
      setActivity(undefined);
      void workspaceSnapshot()
        .then((snap) => { if (alive) setActivity({ agents: snap.agents, browsers: snap.browsers.length, persistenceOk: snap.persistence_ok }); })
        .catch(() => { if (alive) setActivity(null); });
    }
    return () => { alive = false; };
  }, [page, refreshVoice]);

  // Esc dismisses like the Swift panel's keyDownMonitor.
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => { if (event.key === "Escape") onClose(); };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose]);

  const update = (key: keyof Config, value: string | boolean | number | null) => {
    const next = { ...config, [key]: value };
    setConfigState(next);
    void setConfig(next as unknown as Record<string, unknown>)
      .then(() => {
        if (key === "wallpaper") onWallpaperChange(typeof value === "string" ? value : null);
        if (key === "scrim" && typeof value === "number") onScrimChange(value);
        if (key === "feedbackStripEnabled" && typeof value === "boolean") onFeedbackStripChange(value);
        if (key === "nowPlayingEnabled" && typeof value === "boolean") onNowPlayingChange(value);
        if (key === "voiceInterfaceEnabled" && typeof value === "boolean") onVoiceEnabledChange(value);
        if (key === "voicePttEnabled" || key === "voicePttKey") onPttChange(next.voicePttEnabled, next.voicePttKey);
        if (key === "voiceDictateEnabled" || key === "voiceDictateKey") onDictateChange(next.voiceDictateEnabled, next.voiceDictateKey);
        if (key === "screenReaderEnabled" && typeof value === "boolean") onScreenReaderChange(value);
        if (key === "completionSoundEnabled" && typeof value === "boolean") onCompletionSoundChange(value);
        if (key === "agendaEnabled" && typeof value === "boolean") onAgendaChange(value);
        onFeedback("Settings saved.");
      })
      .catch((error: unknown) => onFeedback(`ERROR · ${String(error)}`));
  };

  // Swift: the settings panel is a floating, draggable surface.
  const onDragStart = useCallback((event: React.PointerEvent) => {
    if ((event.target as HTMLElement).closest("button, a, input, select, textarea")) return;
    if (event.button !== 0) return;
    if (!cardRef.current) return;
    const base = offset ?? { x: 0, y: 0 };
    dragRef.current = { pointer: event.pointerId, startX: event.clientX, startY: event.clientY, baseX: base.x, baseY: base.y };
    (event.currentTarget as HTMLElement).setPointerCapture(event.pointerId);
  }, [offset]);

  const onDragMove = useCallback((event: React.PointerEvent) => {
    const drag = dragRef.current;
    const card = cardRef.current;
    if (!drag || drag.pointer !== event.pointerId || !card) return;
    const nextX = drag.baseX + event.clientX - drag.startX;
    const nextY = drag.baseY + event.clientY - drag.startY;
    const rect = card.getBoundingClientRect();
    // Keep at least a strip of the panel reachable inside the viewport.
    const margin = 60;
    const maxX = Math.max(0, (window.innerWidth - rect.width) / 2 - margin);
    const maxY = Math.max(0, (window.innerHeight - rect.height) / 2 - margin);
    setOffset({ x: Math.min(maxX, Math.max(-maxX, nextX)), y: Math.min(maxY, Math.max(-maxY, nextY)) });
  }, []);

  const onDragEnd = useCallback((event: React.PointerEvent) => {
    if (dragRef.current?.pointer === event.pointerId) dragRef.current = null;
  }, []);

  const installedCount = probes.filter((probe) => probe.installed).length;
  const shortcutCount = SHORTCUT_GROUPS.reduce((count, group) => count + group.rows.length, 0);
  const arrangeTitle = ARRANGE_ROWS.find((row) => row.value === config.autoArrangeMode)?.title ?? config.autoArrangeMode;

  // Per-page tinted strip — every value is derived from live config/status,
  // so the strip never claims a state the workspace is not actually in.
  const summary = (() => {
    switch (page) {
      case "Overview": {
        const mode = config.voiceInterfaceEnabled ? "Voice controls on" : "Text only";
        const tts = config.ttsEngine === "off" ? "TTS off" : `${backendTitle(TTS_ROWS, config.ttsEngine)} TTS`;
        const tone: Tone = voice?.realtime ? "mint" : config.confirmMode === "yolo" || config.agentPermissionMode === "yolo" ? "amber" : "cyan";
        return { icon: "▦", title: mode, detail: `${tts} · ${installedCount}/${probes.length || "…"} providers · ${confirmTitle(config.confirmMode)} confirmations`, tone };
      }
      case "Voice & connections": {
        const access = probes.length === 0 ? "Checking…" : `${installedCount}/${probes.length} provider CLIs`;
        const mode = voice?.realtime ? "Realtime live" : config.voiceInterfaceEnabled ? "Voice controls" : "Text only";
        const blocked = [config.realtimeProvider, config.sttProvider, config.ttsEngine].some((backend) => backendNeeds(backend, voice));
        const tone: Tone = voice?.realtime ? "mint" : blocked ? "amber" : "cyan";
        return { icon: "◖", title: mode, detail: `${access} · Realtime ${backendTitle(REALTIME_ROWS, config.realtimeProvider)} · Dictation ${backendTitle(STT_ROWS, config.sttProvider)}`, tone };
      }
      case "Workspace":
        return {
          icon: "▱",
          title: "Workspace",
          detail: `Wallpaper: ${wallpaperTitle(config.wallpaper)} · Dimming: ${scrimTitle(config.scrim)} · Layout: ${arrangeTitle}`,
          tone: "cyan" as Tone,
        };
      case "Safety": {
        const risky = config.confirmMode === "yolo" || config.agentPermissionMode === "yolo";
        return {
          icon: "◇",
          title: "Two separate scopes",
          detail: `Agent rights: ${permissionTitle(config.agentPermissionMode)} · Confirmations: ${confirmTitle(config.confirmMode)}`,
          tone: (risky ? "amber" : "mint") as Tone,
        };
      }
      case "Shortcuts":
        return { icon: "⌨", title: `${shortcutCount} shortcuts`, detail: "⌥Space Search · ⌘, Settings · ⌥⌘V Voice", tone: "blue" as Tone };
      case "Activity":
        return { icon: "▤", title: "Read-only workspace view", detail: "Visible agents and research cards", tone: "cyan" as Tone };
    }
  })();

  // A group of related settings rendered as one card with hairline rows.
  const Rows = ({ children }: { children: ReactNode }) => <div className="settings-rows">{children}</div>;

  const Row = ({ title, desc, children }: { title: string; desc?: string; children?: ReactNode }) => (
    <div className="settings-row">
      <span className="settings-row-text"><strong>{title}</strong>{desc ? <small>{desc}</small> : null}</span>
      {children}
    </div>
  );

  const Seg = ({ value, options, onPick, label }: { value: string | number; options: SegOption[]; onPick: (value: string | number) => void; label: string }) => (
    <div className="settings-seg" role="radiogroup" aria-label={label}>
      {options.map((option) => (
        <button
          type="button"
          key={String(option.value)}
          className={`settings-seg-item${option.value === value ? " is-selected" : ""}${option.destructive ? " is-destructive" : ""}`}
          role="radio"
          aria-checked={option.value === value}
          onClick={() => onPick(option.value)}
        >
          {option.title}
        </button>
      ))}
    </div>
  );

  // One row per setting: the description shows what the selected option does.
  const SegRow = ({ title, desc, value, options, onPick }: { title: string; desc?: string; value: string | number; options: SegOption[]; onPick: (value: string | number) => void }) => {
    const selected = options.find((option) => option.value === value);
    return <Row title={title} desc={selected?.detail ?? desc}><Seg value={value} options={options} onPick={onPick} label={title} /></Row>;
  };

  const Toggle = ({ on, onChange, label }: { on: boolean; onChange: (value: boolean) => void; label: string }) => (
    <button type="button" className={`settings-toggle${on ? " is-on" : ""}`} role="switch" aria-checked={on} aria-label={label} onClick={() => onChange(!on)}><i /></button>
  );

  const StatRow = ({ icon, tone: rowTone, title, detail, badge }: { icon: string; tone?: Tone; title: string; detail: string; badge?: string }) => (
    <div className="settings-row">
      <span className={`settings-info-icon is-${rowTone ?? "cyan"}`} aria-hidden="true">{icon}</span>
      <span className="settings-row-text"><strong>{title}</strong><small>{detail}</small></span>
      {badge ? <span className="settings-badge">{badge}</span> : null}
    </div>
  );

  const SectionLabel = ({ title, subtitle }: { title: string; subtitle?: string }) => (
    <div className="settings-section-label"><strong>{title}</strong>{subtitle ? <small>{subtitle}</small> : null}</div>
  );

  return (
    <div className="settings-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) onClose(); }}>
      <section
        className="settings-card"
        role="dialog"
        aria-modal="true"
        aria-label="PaintADE settings"
        ref={cardRef}
        style={offset ? { transform: `translate(${offset.x}px, ${offset.y}px)` } : undefined}
      >
        <div className="settings-body">
          <nav
            className="settings-side"
            aria-label="Settings navigation"
            onPointerDown={onDragStart}
            onPointerMove={onDragMove}
            onPointerUp={onDragEnd}
          >
            <div className="settings-side-lockup">
              <strong>PAINTADE</strong>
              <span>SETTINGS</span>
            </div>
            <div className="settings-side-scroll">
              {PAGES.map((item) => (
                <button
                  type="button"
                  className={`settings-side-item${page === item ? " is-selected" : ""}`}
                  key={item}
                  onClick={() => setPage(item)}
                  aria-current={page === item ? "page" : undefined}
                >
                  <span className="settings-side-icon" aria-hidden="true">{PAGE_META[item].icon}</span>
                  {item}
                  {item === "Voice & connections" && voice?.realtime ? <span className="settings-live-dot settings-side-live" title="Realtime session live" /> : null}
                </button>
              ))}
            </div>
            <div className="settings-side-foot"><span className="settings-live-dot" /> LOCAL DESKTOP</div>
          </nav>

          <div className="settings-divider" aria-hidden="true" />

          <main className="settings-detail">
            <header
              className="settings-detail-head"
              onPointerDown={onDragStart}
              onPointerMove={onDragMove}
              onPointerUp={onDragEnd}
            >
              <h2>{page}</h2>
              <p>{PAGE_META[page].subtitle}</p>
              <button type="button" className="settings-close" aria-label="Close settings" onClick={onClose}>×</button>
            </header>

            {page !== "Overview" && (
              <div className={`settings-summary is-${summary.tone}`}>
                <span className="settings-summary-icon" aria-hidden="true">{summary.icon}</span>
                <span className="settings-summary-text"><strong>{summary.title}</strong><small>{summary.detail}</small></span>
              </div>
            )}

            <div className="settings-scroll" key={page}>
              {page === "Overview" ? (
                <>
                  <section className="settings-section">
                    <SectionLabel title="Current setup" subtitle="A quick read of what PaintADE will use right now" />
                    <div className="settings-metric-grid">
                      <div className="settings-metric"><span className="settings-info-icon is-cyan">⌘</span><strong>Interaction</strong><small>{config.voiceInterfaceEnabled ? (voice?.realtime ? "Voice · session live" : "Voice controls in the dock") : "Text only"}</small></div>
                      <div className="settings-metric"><span className={`settings-info-icon ${config.ttsEngine !== "off" ? "is-mint" : "is-cyan"}`}>◍</span><strong>Speech output</strong><small>{TTS_ROWS.find((row) => row.value === config.ttsEngine)?.title ?? config.ttsEngine}</small></div>
                      <div className="settings-metric"><span className={`settings-info-icon ${installedCount > 0 ? "is-mint" : "is-amber"}`}>✓</span><strong>Provider CLIs</strong><small>{probes.length === 0 ? "Checking…" : `${installedCount}/${probes.length} on PATH`}</small></div>
                      <div className="settings-metric"><span className="settings-info-icon is-cyan">▱</span><strong>Layout</strong><small>{arrangeTitle} arrangement</small></div>
                      <div className="settings-metric"><span className={`settings-info-icon ${config.confirmMode === "yolo" ? "is-amber" : "is-mint"}`}>⬡</span><strong>Confirmations</strong><small>{confirmTitle(config.confirmMode)}</small></div>
                      <div className="settings-metric"><span className={`settings-info-icon ${config.agentPermissionMode === "yolo" ? "is-amber" : "is-mint"}`}>◇</span><strong>Agent rights</strong><small>{permissionTitle(config.agentPermissionMode)}</small></div>
                    </div>
                    <div className="settings-pill-row">
                      <button type="button" className="settings-pill is-emphasis" onClick={() => setPage("Voice & connections")}>Voice & connections</button>
                      <button type="button" className="settings-pill" onClick={() => setPage("Workspace")}>Workspace</button>
                      <button type="button" className="settings-pill" onClick={() => setPage("Safety")}>Safety</button>
                    </div>
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="Provider paths" subtitle="PaintADE builds on the provider CLIs already on this machine" />
                    {probes.length === 0 ? <p className="settings-empty">Probing provider paths…</p> : (
                      <div className="settings-provider-strip">
                        {probes.map((probe) => (
                          <span className="settings-provider-row" key={probe.id}>
                            <i className={probe.installed ? "is-on" : "is-off"} />
                            <strong>{probe.label}</strong>
                            <em>{probe.installed ? (probe.path ?? "on PATH") : "not on PATH"}</em>
                          </span>
                        ))}
                      </div>
                    )}
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="App" subtitle="Signed updates over GitHub Releases" />
                    <Rows>
                      <Row title="Updates" desc={updateStatus ?? (pendingUpdate ? `v${pendingUpdate.version} is ready to install.` : "Check the latest release and install it in place.")}>
                        <button
                          type="button"
                          className="settings-row-btn"
                          disabled={updateStatus === "Checking…" || updateStatus?.endsWith("downloading…")}
                          onClick={() => {
                            if (!isTauri()) { setUpdateStatus("Only the desktop build can self-update."); return; }
                            if (pendingUpdate) {
                              setUpdateStatus(`v${pendingUpdate.version} downloading…`);
                              void pendingUpdate.downloadAndInstall()
                                .then(() => { setUpdateStatus(`v${pendingUpdate.version} installed — restart PaintADE to finish.`); onUpdateInstalled(); })
                                .catch((error: unknown) => setUpdateStatus(`Install failed: ${String(error)}`));
                              return;
                            }
                            setUpdateStatus("Checking…");
                            void checkForUpdate()
                              .then(async (update) => {
                                if (!update) { setUpdateStatus("You are on the latest version."); return; }
                                setUpdateStatus(`v${update.version} available — downloading…`);
                                await update.downloadAndInstall();
                                setUpdateStatus(`v${update.version} installed — restart PaintADE to finish.`);
                              })
                              .catch((error: unknown) => setUpdateStatus(`Check failed: ${String(error)}`));
                          }}
                        >
                          {pendingUpdate ? "Install" : "Check"}
                        </button>
                      </Row>
                    </Rows>
                  </section>

                  <div className="settings-callout is-cyan"><span className="settings-callout-icon" aria-hidden="true">ⓘ</span><div><strong>Voice providers</strong><p>Realtime, dictation and speech output each pick their own backend — Grok over your Grok CLI sign-in, or OpenAI and Groq with an API key. Usage is billed by the provider you choose.</p></div></div>
                </>
              ) : null}

              {page === "Voice & connections" ? (
                <>
                  <section className="settings-section">
                    <SectionLabel title="Provider access" subtitle="Grok uses its CLI sign-in; OpenAI and Groq use API keys that never leave this machine" />
                    <Rows>
                      <StatRow icon="✓" tone={installedCount > 0 ? "mint" : "amber"} title="Provider CLIs" detail={probes.length === 0 ? "Checking provider paths…" : "Verified again when a card starts"} badge={probes.length === 0 ? undefined : `${installedCount}/${probes.length} on PATH`} />
                      <StatRow icon="◍" tone={voice?.oauth === "connected" ? "mint" : voice ? "amber" : "violet"} title="Grok sign-in" detail={voice ? voice.detail : "Managed by the Grok CLI; PaintADE does not copy tokens."} badge={oauthBadge(voice)} />
                      <Row title="OpenAI API key" desc={voice?.keys?.openai ? "Saved on this machine — Realtime, dictation and speech output can use OpenAI." : "Needed for OpenAI Realtime, dictation or speech output. Stored locally, owner-only."}>
                        <ApiKeyField provider="openai" label="OpenAI" saved={voice?.keys?.openai === true} onChanged={refreshVoice} onFeedback={onFeedback} />
                      </Row>
                      <Row title="Groq API key" desc={voice?.keys?.groq ? "Saved on this machine — dictation can use Groq Whisper." : "Needed for Groq Whisper dictation. Stored locally, owner-only."}>
                        <ApiKeyField provider="groq" label="Groq" saved={voice?.keys?.groq === true} onChanged={refreshVoice} onFeedback={onFeedback} />
                      </Row>
                      <Row title="ACP adapter" desc="Provider-specific transport is still being verified — PTY cards and the peer bridge stay active."><span className="settings-badge">Later</span></Row>
                    </Rows>
                    {voice && voice.oauth !== "connected" ? (
                      <p className="settings-footnote">Authorize once in the Grok CLI — PaintADE reads <code>~/.grok/auth.json</code> and refreshes it; expired sessions still recover via the refresh token.</p>
                    ) : null}
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="Voice backends" subtitle="Pick a provider per capability — mix freely" />
                    <Rows>
                      <Row title="Realtime conversation" desc={backendNeeds(config.realtimeProvider, voice) ?? REALTIME_ROWS.find((row) => row.value === config.realtimeProvider)?.detail}>
                        <Seg value={config.realtimeProvider} options={REALTIME_ROWS} onPick={(value) => update("realtimeProvider", String(value))} label="Realtime conversation" />
                      </Row>
                      <Row title="Dictation" desc={backendNeeds(config.sttProvider, voice) ?? STT_ROWS.find((row) => row.value === config.sttProvider)?.detail}>
                        <Seg value={config.sttProvider} options={STT_ROWS} onPick={(value) => update("sttProvider", String(value))} label="Dictation" />
                      </Row>
                      <Row title="Speech output" desc={backendNeeds(config.ttsEngine, voice) ?? TTS_ROWS.find((row) => row.value === config.ttsEngine)?.detail}>
                        <Seg value={config.ttsEngine} options={TTS_ROWS} onPick={(value) => update("ttsEngine", String(value))} label="Speech output" />
                        <button
                          type="button"
                          className="settings-row-btn"
                          disabled={config.ttsEngine === "off" || backendNeeds(config.ttsEngine, voice) !== null}
                          title={config.ttsEngine === "off" ? "Pick a speech output first" : backendNeeds(config.ttsEngine, voice) ?? "Play a short sample"}
                          onClick={() => { void voiceSpeak("PaintADE. The voice is ready.").catch((error: unknown) => onFeedback(String(error))); }}
                        >
                          Test
                        </button>
                      </Row>
                      {config.realtimeProvider === "grok" || config.ttsEngine === "grok" ? (
                        <SegRow title="Grok voice" desc={config.grokRealtimeModel} value={config.grokRealtimeVoice} options={GROK_VOICE_ROWS} onPick={(value) => update("grokRealtimeVoice", value)} />
                      ) : null}
                      {config.realtimeProvider === "openai" || config.ttsEngine === "openai" ? (
                        <Row title="OpenAI voice" desc={`Shared by OpenAI Realtime (${config.openaiRealtimeModel}) and speech output — Marin and Cedar sound most natural.`}>
                          <select className="settings-select" value={config.openaiVoice} aria-label="OpenAI voice" onChange={(event) => update("openaiVoice", event.target.value)}>
                            {OPENAI_VOICES.map((option) => <option key={option.value} value={option.value}>{option.title}</option>)}
                          </select>
                        </Row>
                      ) : null}
                    </Rows>
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="Voice" subtitle="How you talk to PaintADE" />
                    <Rows>
                      <Row title="Voice controls" desc="Mic button in the dock starts a Realtime session that can assign tasks to agents.">
                        <Toggle on={config.voiceInterfaceEnabled} onChange={(value) => update("voiceInterfaceEnabled", value)} label="Voice controls" />
                      </Row>
                      <Row title="Push-to-talk" desc="Hold the key anywhere — even outside the app — to run a Realtime session; releasing stops it. Needs voice controls on.">
                        <Toggle on={config.voicePttEnabled} onChange={(value) => update("voicePttEnabled", value)} label="Push-to-talk" />
                      </Row>
                      {config.voicePttEnabled ? (
                        <Row title="Talk key" desc={holdKeyDesc(config.voicePttKey)}>
                          <ShortcutCapture
                            value={config.voicePttKey}
                            taken={config.voiceDictateEnabled ? config.voiceDictateKey : null}
                            takenBy="dictation"
                            onPick={(shortcut) => { if (shortcut !== config.voicePttKey) update("voicePttKey", shortcut); }}
                          />
                        </Row>
                      ) : null}
                      <Row title="Dictate key" desc="Hold to dictate a prompt, release to run it — the transcript goes through the command dock like typed text ('Keno: check the build' sends to Keno). No Realtime session, no spoken reply. Needs voice controls on.">
                        <Toggle on={config.voiceDictateEnabled} onChange={(value) => update("voiceDictateEnabled", value)} label="Dictate key" />
                      </Row>
                      {config.voiceDictateEnabled ? (
                        <Row title="Dictation shortcut" desc={holdKeyDesc(config.voiceDictateKey)}>
                          <ShortcutCapture
                            value={config.voiceDictateKey}
                            taken={config.voicePttEnabled ? config.voicePttKey : null}
                            takenBy="push-to-talk"
                            onPick={(shortcut) => { if (shortcut !== config.voiceDictateKey) update("voiceDictateKey", shortcut); }}
                          />
                        </Row>
                      ) : null}
                      <SegRow title="Idle timeout" value={config.grokRealtimeIdleTimeoutSec} options={withCustom(IDLE_ROWS, config.grokRealtimeIdleTimeoutSec, idleTitle(config.grokRealtimeIdleTimeoutSec))} onPick={(value) => update("grokRealtimeIdleTimeoutSec", value)} />
                    </Rows>
                    <p className="settings-footnote">Realtime asks for microphone permission on first start. Gated actions still wait for your spoken or typed yes — the voice layer can never approve its own requests.</p>
                  </section>
                </>
              ) : null}

              {page === "Workspace" ? (
                <>
                  <section className="settings-section">
                    <SectionLabel title="Wallpaper" subtitle="Choose a motif for the canvas" />
                    <div className="wallpaper-options" role="group" aria-label="Canvas wallpaper">
                      {WALLPAPERS.map((wallpaper) => (
                        <button
                          type="button"
                          key={wallpaper.id}
                          className={`wallpaper-option${config.wallpaper !== "none" && resolveWallpaper(config.wallpaper).id === wallpaper.id ? " is-selected" : ""}`}
                          style={{ backgroundImage: `linear-gradient(180deg, transparent 55%, rgba(4, 9, 17, .85)), url("${wallpaper.src}")` }}
                          aria-pressed={config.wallpaper !== "none" && resolveWallpaper(config.wallpaper).id === wallpaper.id}
                          onClick={() => update("wallpaper", wallpaper.id)}
                        >
                          <span>{wallpaper.name}</span>
                        </button>
                      ))}
                    </div>
                    <div className="settings-pill-row">
                      <button
                        type="button"
                        className="settings-pill is-emphasis"
                        onClick={() => void openDialog({ multiple: false, directory: false, filters: [{ name: "Images", extensions: ["png", "jpg", "jpeg", "webp", "gif"] }] })
                          .then((path) => { if (typeof path === "string" && path) return wallpaperImport(path); })
                          .then((marker) => { if (marker) update("wallpaper", marker); })
                          .catch((error: unknown) => onFeedback(`ERROR · ${String(error)}`))}
                      >
                        Choose custom image
                      </button>
                      <button type="button" className="settings-pill" onClick={() => update("wallpaper", "none")}>Remove wallpaper</button>
                    </div>
                    <p className="settings-footnote">{config.wallpaper === "none" ? "No wallpaper — the flat canvas color shows." : config.wallpaper === "custom" ? "Your image, stored in the PaintADE data folder." : resolveWallpaper(config.wallpaper).description}</p>
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="Cards & appearance" subtitle="How the canvas looks and arranges itself" />
                    <Rows>
                      <SegRow title="Wallpaper dimming" value={config.scrim} options={withCustom(SCRIM_ROWS, config.scrim, scrimTitle(config.scrim))} onPick={(value) => update("scrim", value)} />
                      <SegRow title="Card arrangement" value={config.autoArrangeMode} options={ARRANGE_ROWS} onPick={(value) => update("autoArrangeMode", value)} />
                      <Row title="Editor cards" desc="Session-only scratch documents — not restored after restart.">
                        <Toggle on={config.editorCardsEnabled} onChange={(value) => update("editorCardsEnabled", value)} label="Editor cards" />
                      </Row>
                      <Row title="Command feedback strip" desc="Status line and short history above the dock — commands still run when hidden.">
                        <Toggle on={config.feedbackStripEnabled} onChange={(value) => update("feedbackStripEnabled", value)} label="Command feedback strip" />
                      </Row>
                      <Row title="Now playing chip" desc="Shows the current track — Spotify, Music or an MPRIS player — in the canvas corner.">
                        <Toggle on={config.nowPlayingEnabled} onChange={(value) => update("nowPlayingEnabled", value)} label="Now playing chip" />
                      </Row>
                      <Row title="Agenda chip" desc="Shows your next calendar event in the canvas corner — macOS Calendar (EventKit) or khal on Linux. Turning this on asks for calendar access on macOS.">
                        <Toggle on={config.agendaEnabled} onChange={(value) => update("agendaEnabled", value)} label="Agenda chip" />
                      </Row>
                      <Row title="Completion chime" desc="A short tone when an agent finishes or fails a task while the window is unfocused.">
                        <Toggle on={config.completionSoundEnabled} onChange={(value) => update("completionSoundEnabled", value)} label="Completion chime" />
                      </Row>
                      <Row title="Screen reader" desc="Mirrors terminal output into an accessible live region so VoiceOver and friends can read it. Applies to every card.">
                        <Toggle on={config.screenReaderEnabled} onChange={(value) => update("screenReaderEnabled", value)} label="Screen reader" />
                      </Row>
                    </Rows>
                    <p className="settings-footnote">Arrange remains available from the command dock.</p>
                  </section>
                </>
              ) : null}

              {page === "Safety" ? (
                <>
                  <div className="settings-callout is-cyan"><span className="settings-callout-icon" aria-hidden="true">ⓘ</span><div><strong>Two separate scopes</strong><p>Agent rights decide what provider CLIs may do on their own. App confirmations are PaintADE's own prompts for risky actions — one does not change the other.</p></div></div>
                  <section className="settings-section">
                    <SectionLabel title="Agent rights" subtitle="Provider permissions — captured when a card opens; existing cards keep their mode" />
                    <Rows>
                      <SegRow title="New card permissions" value={config.agentPermissionMode} options={PERMISSION_ROWS} onPick={(value) => update("agentPermissionMode", value)} />
                    </Rows>
                  </section>
                  <section className="settings-section">
                    <SectionLabel title="App safety" subtitle="PaintADE confirmations for risky tasks and closing cards" />
                    <Rows>
                      <SegRow title="App confirmations" value={config.confirmMode} options={CONFIRM_ROWS} onPick={(value) => update("confirmMode", value)} />
                    </Rows>
                    <p className="settings-footnote">Gated actions share a single 20-second confirmation slot.</p>
                  </section>
                </>
              ) : null}

              {page === "Shortcuts" ? (
                <>
                  {SHORTCUT_GROUPS.map((group) => (
                    <section className="settings-section" key={group.title}>
                      <SectionLabel title={group.title} subtitle={group.subtitle} />
                      <Rows>
                        {group.rows.map((row) => (
                          <div className="settings-row" key={row.title}>
                            <kbd className="settings-key">{liveShortcutKey(row, config)}</kbd>
                            <span className="settings-row-text"><strong>{row.title}</strong><small>{row.detail}</small></span>
                          </div>
                        ))}
                      </Rows>
                    </section>
                  ))}
                  <section className="settings-section">
                    <SectionLabel title="Try in the dock" subtitle="Things you can type straight into the command field" />
                    <Rows>
                      {DOCK_EXAMPLES.map((row) => (
                        <div className="settings-row" key={row.key}>
                          <span className="settings-row-text"><strong>{row.key}</strong><small>{row.detail}</small></span>
                        </div>
                      ))}
                    </Rows>
                  </section>
                  <p className="settings-footnote">Cross-platform builds use Ctrl where ⌘ is unavailable.</p>
                </>
              ) : null}

              {page === "Activity" ? (
                <section className="settings-section">
                  <SectionLabel title="Workspace status" subtitle="A read-only snapshot of the open workspace" />
                  <Rows>
                    <StatRow
                      icon="◉"
                      tone={activity && !activity.persistenceOk ? "amber" : "cyan"}
                      title={activity === undefined ? "Loading…" : activity === null ? "Snapshot unavailable" : "Persistence"}
                      detail="PaintADE Desktop uses its own data folder and does not open the Swift app's database."
                      badge={activity ? (activity.persistenceOk ? "Healthy" : "Error") : undefined}
                    />
                    {activity ? (
                      <>
                        <StatRow icon="◈" title="Agent cards" detail={activity.agents.length === 0 ? "No active agents" : "Visible in this workspace"} badge={String(activity.agents.length)} />
                        <StatRow icon="▱" title="Research cards" detail={activity.browsers === 0 ? "No browser cards" : "Browser card" + (activity.browsers === 1 ? "" : "s")} badge={String(activity.browsers)} />
                      </>
                    ) : null}
                  </Rows>
                  {activity && activity.agents.length > 0 ? (
                    <div className="settings-activity-list">
                      {activity.agents.map((agent) => (
                        <div className="settings-activity-row" key={agent.id}>
                          <strong>{agent.name}</strong>
                          <span>{agent.provider}</span>
                          <em>{agent.lifecycle.toUpperCase()}{agent.task_status ? ` · ${agent.task_status.toUpperCase()}` : ""}</em>
                        </div>
                      ))}
                    </div>
                  ) : activity ? (
                    <p className="settings-empty">No cards are open on this workspace page.</p>
                  ) : null}
                </section>
              ) : null}
            </div>
          </main>
        </div>
      </section>
    </div>
  );
}
