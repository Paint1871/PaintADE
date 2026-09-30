import { useEffect, useMemo, useRef, useState, type CSSProperties } from "react";
import { openUrl } from "@tauri-apps/plugin-opener";
import { open as openDialog, save as saveDialog } from "@tauri-apps/plugin-dialog";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { isPermissionGranted, requestPermission, sendNotification } from "@tauri-apps/plugin-notification";
import { check as checkForUpdate, type Update } from "@tauri-apps/plugin-updater";
import { CommandDock, DispatchTrails, DockMenu, FeedbackStrip, GlassCard, PROVIDER_ACCENT, type Capability, type DispatchTrailSpec, type DockMenuEntry, type FeedbackEntry, type VoiceDockState, type WorldFrame } from "@paintade/ui";
import type { AgentActivity, AgentCard, AgentDiff, AgentProgress, AgentStatusEvent, CommandResult, WorkspaceSnapshot, WorktreeMergeResult, WorktreePruneResult } from "@paintade/protocol";
import { XtermView, focusTerminal, termZoomKey, type TermZoomAction } from "./XtermView";
import { NowPlayingChip } from "./NowPlayingChip";
import { AgendaChip } from "./AgendaChip";
import { BrowserCard } from "./BrowserCard";
import { Onboarding } from "./Onboarding";
import { Settings } from "./Settings";
import { EditorView } from "./EditorView";
import { TitleBar } from "./TitleBar";
import { AttentionInbox } from "./AttentionInbox";
import { pushAttention, type AttentionItem } from "./attention";
import { providerShowsActivity, showsWaiting } from "./activity";
import { fuzzyRank } from "./search";
import { parseDockIntent, phoneticsResolve, resolveProviderShortcut, PROVIDERS, PLAIN_TERMINAL_ID } from "./intent";
import { resolveWallpaper } from "./wallpapers";
import { quoteDroppedPath } from "./shellQuote";
import { patchConfig, agentActivities, agentClose, agentDiffs, agentDiffText, agentRename, agentRestart, agentSpawn, arrangeNow, browserViewHistory, browserViewNavigate, browserViewReload, closeBrowser, confirmAnswer, confirmNo, confirmYes, createProject, exitFocus, exportTranscript, focusAgent, focusBrowser, forgetProject, getConfig, getOnboardingState, isTauri, agentProgress, listenAgentActivity, listenAgentDiff, listenAgentNotify, listenAgentProgress, listenConfirmation, listenConfirmationExpired, listenMenuAction, listenPeerMessage, listenVoiceError, listenVoiceState, listenVoiceTranscript, listenVoiceTts, listenVoiceTtsStop, listenVoicePtt, listenVoiceDictate, listenWorkspaceSnapshot, memoryWrite, openEditor, openPreview, openProject, peerBroadcast, ptyWrite, reportViewport, revealWorkspace, selectProject, sendPeer, setOnboardingState, updateBrowserLayout, updateEditorLayout, updateLayout, voiceDictateBind, voiceDictateStart, voiceDictateStop, voicePttBind, voiceStart, voiceStatus, voiceStop, wallpaperData, wallpaperImport, worktreeMerge, worktreePrune, workspaceSnapshot } from "./pty";
import { resolveBrowserInput } from "./browserNav";
import { focusFrames, railGroups } from "./focusLayout";
import { agentVisibleInProject } from "./projectScope";
import { cardIds, mergeCardOrder } from "./cardOrder";
import { DEFAULT_DICTATE_KEY, DEFAULT_PTT_KEY } from "./accelerator";
import "./App.css";

const EMPTY_SNAPSHOT: WorkspaceSnapshot = { agents: [], browsers: [], editors: [], projects: [], current_project: null, current_project_path: null, focused_agent: null, focused_browser: null, persistence_ok: true, pty_supported: false };

const DOCK_PROVIDERS = PROVIDERS;

const PROVIDER_LABEL: Record<string, string> = {
  ...Object.fromEntries(DOCK_PROVIDERS.map((provider) => [provider.id, provider.label])),
  terminal: "Terminal",
};

const IS_MAC = typeof navigator !== "undefined" && /mac/i.test(navigator.platform ?? "");
const SEND_KEY_HINT = IS_MAC ? "⌘Return" : "Ctrl+Return";

/// Structured dock suggestion — CommandCenterPopup PopupResult parity.
type Suggestion = {
  kind: "agent" | "action" | "project" | "provider";
  title: string;
  subtitle: string;
  hint: string;
  accent?: string;
  run: () => void;
};

const MAX_SUGGESTION_ROWS = 6;

type CardGhost = { id: string; name: string; frame: WorldFrame; zIndex: number };

function lifecycleFromStatus(status: AgentStatusEvent): string {
  if (status.launch_state === "failed") return "AGENT · ERROR";
  if (status.launch_state === "ready") return "AGENT · READY";
  return "AGENT · STARTING";
}

function StaticTerminal({ supported }: { supported: boolean }) {
  return <div className="dummy-tty" role="status"><span className="dummy-tty-prompt">{supported ? "connecting to host session…" : "PTY unavailable on this platform"}</span><span className="dummy-tty-caret" aria-hidden="true" /></div>;
}

const FEEDBACK_STATE_WORDS = new Set(["routing", "confirmation", "queued", "delivering", "delivered", "working", "complete", "completed", "closed", "done", "failed", "error", "cancelled", "expired", "starting", "partial", "renamed", "restarted"]);

function stateForStatus(status: string) {
  const key = status.toLowerCase();
  if (key === "closed" || key === "complete" || key === "completed" || key === "done" || key === "renamed" || key === "restarted") return "completed";
  if (key === "starting") return "routing";
  if (key === "error") return "failed";
  return key;
}

// PeerMessageStatus → CommandFeedbackState, mirroring InputDispatch.state(for:).
function peerStateFor(status: string) {
  switch (status) {
    case "queued": return "queued";
    case "delivered": return "delivered";
    case "processing": return "working";
    case "complete": return "completed";
    default: return "failed";
  }
}

function peerDetailFor(message: { status: string; error: string | null }) {
  switch (message.status) {
    case "queued": return "Message is queued in the peer inbox";
    case "delivered": return "Agent picked up the message";
    case "processing": return "Agent is processing the message";
    case "complete": return "Agent completed the message";
    default: return message.error || "Agent could not complete the message";
  }
}

/// OS notification for events that need the user while they are elsewhere —
/// the visual half of the spoken "needs your attention" path. Fires only
/// while the window is unfocused, so it never doubles as noise.
const attentionNotify = (title: string, body: string) => {
  if (!isTauri()) return;
  void (async () => {
    try {
      if (await getCurrentWindow().isFocused()) return;
      const granted = (await isPermissionGranted()) || (await requestPermission()) === "granted";
      if (granted) await sendNotification({ title, body });
    } catch {
      // Best-effort surface — a denied or unsupported notification must
      // never break the event path that produced it.
    }
  })();
};

/// Lazy AudioContext for the completion chime — created on first use so
/// autoplay policies see it after a user gesture exists.
let chimeContext: AudioContext | null = null;

/// POSIX single-quote a dropped path — safe to type into any shell without
/// executing: the path lands as literal text, the user presses Enter.

/// Short two-tone chime for terminal task transitions while the user is
/// elsewhere — the audible half of `attentionNotify`. WebAudio-oscillator
/// based, so no audio asset ships; fires only unfocused.
const completionChime = (enabled: boolean) => {
  if (!enabled || !isTauri()) return;
  void (async () => {
    try {
      if (await getCurrentWindow().isFocused()) return;
      const Ctx = window.AudioContext ?? (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
      if (!Ctx) return;
      const ctx = (chimeContext ??= new Ctx());
      if (ctx.state === "suspended") await ctx.resume();
      const start = ctx.currentTime;
      for (const [freq, at] of [[660, 0], [880, 0.09]] as const) {
        const osc = ctx.createOscillator();
        const gain = ctx.createGain();
        osc.frequency.value = freq;
        osc.type = "sine";
        gain.gain.setValueAtTime(0.0001, start + at);
        gain.gain.exponentialRampToValueAtTime(0.08, start + at + 0.02);
        gain.gain.exponentialRampToValueAtTime(0.0001, start + at + 0.28);
        osc.connect(gain).connect(ctx.destination);
        osc.start(start + at);
        osc.stop(start + at + 0.3);
      }
    } catch {
      // Audio is a garnish — a denied or missing context must not break the
      // notification path it accompanies.
    }
  })();
};

/// Fallback TTL only — the card counts down the `ttl_secs` the host armed
/// (`ConfirmationCoordinator::DEFAULT_TTL_SECS`), so the displayed expiry
/// can never drift from the real slot lifetime.
const CONFIRM_TTL_SECS = 20;

function ConfirmationCard({ text, ttl, onYes, onNo }: { text: string; ttl: number; onYes: () => void; onNo: () => void }) {
  const [remaining, setRemaining] = useState(ttl);
  useEffect(() => {
    const started = Date.now();
    const timer = window.setInterval(() => {
      setRemaining(Math.max(0, ttl - (Date.now() - started) / 1000));
    }, 250);
    return () => window.clearInterval(timer);
  }, [ttl]);
  return (
    <div className="confirmation-card" role="dialog" aria-label="Safety confirmation">
      <div className="confirmation-card-head"><span className="confirmation-card-dot" aria-hidden="true" />CONFIRMATION<span className="confirmation-ttl-text">expires in {Math.ceil(remaining)}s</span></div>
      <p>{text}</p>
      <div className="confirmation-ttl" aria-hidden="true"><i style={{ width: `${ttl > 0 ? (remaining / ttl) * 100 : 0}%` }} /></div>
      <div className="confirmation-actions"><button type="button" onClick={onYes}>Yes</button><button type="button" onClick={onNo}>No</button></div>
    </div>
  );
}

function App() {
  const [snapshot, setSnapshot] = useState<WorkspaceSnapshot>(EMPTY_SNAPSHOT);
  const [agentActivity, setAgentActivity] = useState<Record<string, AgentActivity>>({});
  const [agentDiff, setAgentDiff] = useState<Record<string, AgentDiff>>({});
  const [cardProgress, setCardProgress] = useState<Record<string, AgentProgress>>({});
  const [attention, setAttention] = useState<AttentionItem[]>([]);
  const [dropTarget, setDropTarget] = useState<string | null>(null);
  const [activeId, setActiveId] = useState<string | null>(null);
  const [order, setOrder] = useState<string[]>([]);
  const [command, setCommand] = useState("");
  const [feedbackEntries, setFeedbackEntries] = useState<FeedbackEntry[]>([]);
  const [feedbackVisible, setFeedbackVisible] = useState(true);
  const [nowPlayingEnabled, setNowPlayingEnabled] = useState(true);
  const [screenReaderEnabled, setScreenReaderEnabled] = useState(false);
  const [completionSoundEnabled, setCompletionSoundEnabled] = useState(true);
  const [agendaEnabled, setAgendaEnabled] = useState(false);
  /// A downloaded-not-yet-installed update the background check found —
  /// Settings turns it into an "Install" action.
  const [pendingUpdate, setPendingUpdate] = useState<Update | null>(null);
  const [confirmation, setConfirmation] = useState<{ handle: string; text: string; ttl: number } | null>(null);
  const [showOnboarding, setShowOnboarding] = useState(false);
  const [showSettings, setShowSettings] = useState(false);
  const [searchOpen, setSearchOpen] = useState(false);
  const [selectedSuggestion, setSelectedSuggestion] = useState(0);
  const [projectName, setProjectName] = useState("");
  const [newProjectOpen, setNewProjectOpen] = useState(false);
  const [dockMenu, setDockMenu] = useState<"project" | "plus" | null>(null);
  const [snapshotLoaded, setSnapshotLoaded] = useState(false);
  const [wallpaperValue, setWallpaperValue] = useState<string | null>(null);
  const [customWallpaperSrc, setCustomWallpaperSrc] = useState<string | null>(null);
  const [scrim, setScrim] = useState(0.14);
  const [ghosts, setGhosts] = useState<CardGhost[]>([]);
  const [voiceEnabled, setVoiceEnabled] = useState(false);
  const [voiceActive, setVoiceActive] = useState(false);
  const [voiceSpeaking, setVoiceSpeaking] = useState(false);
  const [voiceLabel, setVoiceLabel] = useState("Voice");
  /// `±` chip click — the card's real `git diff` text in a modal sheet.
  const [diffView, setDiffView] = useState<{ name: string; text: string } | null>(null);
  /// Right-click card menu — actions reuse the same helpers the dock
  /// commands call (focus / reveal / export / restart / close).
  const [cardMenu, setCardMenu] = useState<{ x: number; y: number; agent: AgentCard } | null>(null);
  /// ⌘+/⌘−/⌘0 terminal zoom — a live xterm option, session-only.
  const [termFontSize, setTermFontSize] = useState(12);
  // Focus frames are laid out against the live viewport — tracking it in
  // state keeps the memo honest across window resizes.
  const [viewport, setViewport] = useState(() => ({
    width: typeof window === "undefined" ? 1280 : window.innerWidth,
    height: typeof window === "undefined" ? 800 : window.innerHeight,
  }));

  const [lastCommand, setLastCommand] = useState("");
  const commandRef = useRef<HTMLInputElement>(null);
  const chromeRef = useRef<HTMLDivElement>(null);
  const lastCardsRef = useRef<Map<string, CardGhost>>(new Map());
  const feedbackSeq = useRef(0);
  const pendingFeedbackId = useRef<string | null>(null);
  // Dispatch shooting stars: `trailedMessages` dedupes the repeated
  // `peer://message` emits of one delivery so the star fires exactly once.
  const [trails, setTrails] = useState<DispatchTrailSpec[]>([]);
  const trailSeq = useRef(0);
  const trailedMessages = useRef(new Set<string>());
  const fireTrailRef = useRef((targetName: string) => { void targetName; });
  const commandHistory = useRef<string[]>([]);
  const historyIndex = useRef<number | null>(null);
  const historyDraft = useRef("");
  const ttsAudio = useRef<{ element: HTMLAudioElement; url: string } | null>(null);
  const voiceTranscriptEntry = useRef<{ role: string; id: string; text: string } | null>(null);
  const notifiedFailures = useRef(new Set<string>());
  /// One "waiting for input" notification per waiting episode — cleared
  /// when the agent leaves `waiting` so the next stall can alert again.
  const notifiedWaiting = useRef(new Set<string>());
  const completionSoundRef = useRef(true);
  /// Live snapshot mirror for event handlers — listeners subscribe once and
  /// would otherwise read a stale closure.
  const snapshotRef = useRef(snapshot);
  snapshotRef.current = snapshot;
  completionSoundRef.current = completionSoundEnabled;

  const stopTtsPlayback = () => {
    if (!ttsAudio.current) return;
    ttsAudio.current.element.pause();
    URL.revokeObjectURL(ttsAudio.current.url);
    ttsAudio.current = null;
  };

  const playTtsClip = (base64: string) => {
    try {
      const bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
      stopTtsPlayback();
      const url = URL.createObjectURL(new Blob([bytes], { type: "audio/mpeg" }));
      const element = new Audio(url);
      ttsAudio.current = { element, url };
      element.onended = () => { URL.revokeObjectURL(url); if (ttsAudio.current?.element === element) ttsAudio.current = null; };
      void element.play().catch(() => stopTtsPlayback());
    } catch {
      /* malformed clip — the host already reported the failure path */
    }
  };

  const pushFeedback = (state: string, detail: string, opts?: { input?: string; source?: string; targetName?: string }) => {
    const entry: FeedbackEntry = { id: `fb-${++feedbackSeq.current}`, input: opts?.input ?? "", source: opts?.source ?? "TEXT", state, detail, targetName: opts?.targetName, createdAt: Date.now() };
    setFeedbackEntries((current) => [entry, ...current].slice(0, 40));
    return entry.id;
  };
  const updateFeedback = (id: string | null | undefined, state: string, detail: string, targetName?: string, peerMessageID?: string) => {
    if (!id) { pushFeedback(state, detail, { targetName }); return; }
    setFeedbackEntries((current) => current.map((entry) => (entry.id === id ? { ...entry, state, detail, ...(targetName ? { targetName } : {}), ...(peerMessageID ? { peerMessageID } : {}) } : entry)));
  };
  const startVoice = () => {
    setVoiceActive(true);
    setVoiceLabel("Connecting …");
    void voiceStart().catch((error: unknown) => {
      setVoiceActive(false);
      setVoiceLabel("Start voice");
      pushFeedback("error", String(error), { source: "VOICE" });
    });
  };
  const stopVoice = () => {
    void voiceStop().catch((error: unknown) => pushFeedback("error", `Voice could not stop: ${String(error)}`, { source: "VOICE" }));
    setVoiceActive(false);
    setVoiceSpeaking(false);
    setVoiceLabel("Start voice");
  };
  const toggleVoice = () => {
    if (!voiceEnabled) {
      // The dock mic is the single opt-in surface: one click flips the
      // persisted `voiceInterfaceEnabled` config and starts the session —
      // no Settings detour. `config_set` replaces the whole document, so
      // the current config is spread, not a partial patch.
      setVoiceLabel("Enabling …");
      void patchConfig({ voiceInterfaceEnabled: true })
        .then(() => {
          setVoiceEnabled(true);
          startVoice();
        })
        .catch((error: unknown) => {
          setVoiceLabel("Start voice");
          pushFeedback("error", `Voice could not be enabled: ${String(error)}`, { source: "VOICE" });
        });
      return;
    }
    if (voiceActive) stopVoice();
    else startVoice();
  };

  const dockVoice: VoiceDockState = {
    enabled: voiceEnabled,
    active: voiceActive,
    speaking: voiceSpeaking,
    label: voiceEnabled ? voiceLabel : "Enable voice",
    onToggle: toggleVoice,
  };
  // Menu accelerators fire outside the mount effect — route through a ref so
  // ⌥⌘V always sees the current session state instead of a stale closure.
  const toggleVoiceRef = useRef(toggleVoice);
  toggleVoiceRef.current = toggleVoice;
  // Same for the global push-to-talk listener: it must see the live voice
  // flags and the current start/stop closures, not the mount-time ones.
  const voiceEnabledRef = useRef(voiceEnabled);
  voiceEnabledRef.current = voiceEnabled;
  const voiceActiveRef = useRef(voiceActive);
  voiceActiveRef.current = voiceActive;
  const voiceCtlRef = useRef({ start: startVoice, stop: stopVoice });
  voiceCtlRef.current = { start: startVoice, stop: stopVoice };
  /// True while a session was started by holding the PTT key — releasing the
  /// key must not kill a session the user opened through the dock.
  const pttOwnsRef = useRef(false);
  /// Same ownership rule for the dictate hold: a release only transcribes a
  /// recording this key actually started, and the mount-once listener reaches
  /// the live submit closure through `submitRef`.
  const dictateActiveRef = useRef(false);
  const submitRef = useRef((raw: string, source?: string) => { void raw; void source; });

  const setFeedback = (text: string): string => {
    const parts = text.split("·").map((part) => part.trim()).filter(Boolean);
    const index = parts.findIndex((part) => FEEDBACK_STATE_WORDS.has(part.toLowerCase()));
    if (index < 0) return pushFeedback("info", text);
    return pushFeedback(stateForStatus(parts[index]), parts.filter((_, i) => i !== index).join("  ·  ") || text);
  };

  useEffect(() => {
    // Dev-only: `?onboarding` previews the first-run card without a Tauri host,
    // `?search` previews the dock suggestion panel.
    if (import.meta.env.DEV) {
      const params = new URLSearchParams(window.location.search);
      if (params.has("onboarding")) setShowOnboarding(true);
      if (params.has("search")) setSearchOpen(true);
      if (params.has("settings")) setShowSettings(true);
      // `?demo` seeds a populated workspace so card surfaces can be
      // screenshotted without a Tauri host — dev builds only.
      if (params.has("demo")) {
        setSnapshotLoaded(true);
        setSnapshot({
          agents: [
            { id: "demo-piko", name: "Piko", provider: "codex", capability: "native-mcp", permission: "normal", lifecycle: "AGENT · READY", detail: "", task_status: "TASK · COMPLETE", task_detail: "Inspect the workspace and name three files", workspace: "~/Documents/PaintADE-Projekte/Website", frame: { x: 48, y: 64, width: 620, height: 420 } },
            { id: "demo-rumi", name: "Rumi", provider: "claude", capability: "cli-fallback", permission: "auto", lifecycle: "AGENT · READY", detail: "", task_status: "TASK · IN PROGRESS", task_detail: "Refactor the onboarding flow", workspace: "~/Documents/PaintADE-Projekte/Website", frame: { x: 712, y: 88, width: 560, height: 380 } },
            { id: "demo-term", name: "Vega", provider: "terminal", capability: "cli-fallback", permission: "normal", lifecycle: "AGENT · READY", detail: "", task_status: "TASK · IDLE", task_detail: "", workspace: null, frame: { x: 744, y: 512, width: 520, height: 300 } },
          ],
          browsers: [
            { id: "demo-browser", url: "https://docs.rs", title: "docs.rs", source_name: "Piko", is_local_preview: false, x: 88, y: 516, width: 560, height: 330, world_x: null, world_y: null, world_width: null, world_height: null },
          ],
          editors: [
            { id: "demo-editor", path: "notes.md", title: "notes.md", content: "# Scratch\n\nSession-only notes.\n", frame: { x: 400, y: 300, width: 380, height: 280 } },
          ],
          projects: [{ id: "demo-project", name: "Website", path: "~/Documents/PaintADE-Projekte/Website" }],
          current_project: null,
          current_project_path: null,
          focused_agent: params.has("focus") ? "demo-piko" : null,
          focused_browser: null,
          persistence_ok: true,
          pty_supported: true,
        });
        setOrder(["demo-piko", "demo-browser", "demo-editor", "demo-rumi", "demo-term"]);
        setActiveId("demo-piko");
      }
      // `?empty` previews the no-cards compass, `?confirm` the safety card.
      if (params.has("empty")) setSnapshotLoaded(true);
      if (params.has("confirm")) {
        setConfirmation({ handle: "demo", text: "This would send «run sudo rm -rf /tmp/test» as a peer message to Piko. Should I send it?", ttl: 20 });
      }
      if (params.has("feedback")) {
        const now = Date.now();
        setFeedbackEntries([
          { id: "demo-3", input: "open codex", source: "TEXT", state: "failed", detail: "Terminal sessions are not supported on this platform.", createdAt: now - 2_000 },
          { id: "demo-2", input: "tell Piko: check the build", source: "TEXT", state: "delivered", detail: "Agent picked up the message", targetName: "Piko", createdAt: now - 46_000 },
          { id: "demo-1", input: "arrange windows", source: "TEXT", state: "completed", detail: "Windows arranged.", createdAt: now - 190_000 },
        ]);
      }
    }
    if (!isTauri()) return;
    let disposed = false;
    // Snapshots carry a host revision; an older one never replaces a newer.
    let appliedRevision = 0;
    const acceptSnapshot = (value: WorkspaceSnapshot) => {
      if (typeof value.revision !== "number") return true;
      if (value.revision < appliedRevision) return false;
      appliedRevision = value.revision;
      return true;
    };
    // The host lays out cards against the real canvas (Swift's
    // `workspaceVisibleFrame`), so keep it posted on viewport changes.
    const reportViewportSize = () => { void reportViewport(window.innerWidth, window.innerHeight).catch(() => undefined); };
    reportViewportSize();
    window.addEventListener("resize", reportViewportSize);
    void getConfig().then((config) => {
      if (disposed) return;
      setWallpaperValue(typeof config.wallpaper === "string" ? config.wallpaper : null);
      if (typeof config.scrim === "number" && Number.isFinite(config.scrim)) setScrim(Math.min(0.38, Math.max(0.08, config.scrim)));
      if (typeof config.feedbackStripEnabled === "boolean") setFeedbackVisible(config.feedbackStripEnabled);
      if (typeof config.nowPlayingEnabled === "boolean") setNowPlayingEnabled(config.nowPlayingEnabled);
      if (typeof config.screenReaderEnabled === "boolean") setScreenReaderEnabled(config.screenReaderEnabled);
      if (typeof config.completionSoundEnabled === "boolean") setCompletionSoundEnabled(config.completionSoundEnabled);
      if (typeof config.agendaEnabled === "boolean") setAgendaEnabled(config.agendaEnabled);
      if (typeof config.voiceInterfaceEnabled === "boolean") setVoiceEnabled(config.voiceInterfaceEnabled);
      // Bind sequentially: the host refuses a key already held by the other
      // slot, so racing the two binds could reject a valid swap.
      const pttKey = typeof config.voicePttKey === "string" && config.voicePttKey.trim() ? config.voicePttKey : DEFAULT_PTT_KEY;
      const dictateKey = typeof config.voiceDictateKey === "string" && config.voiceDictateKey.trim() ? config.voiceDictateKey : DEFAULT_DICTATE_KEY;
      const reportBind = (label: string) => (error: unknown) => pushFeedback("error", `${label}: ${String(error)}`, { source: "VOICE" });
      void voicePttBind(config.voicePttEnabled === true, pttKey)
        .catch(reportBind("Push-to-talk"))
        .then(() => voiceDictateBind(config.voiceDictateEnabled === true, dictateKey))
        .catch(reportBind("Dictate key"));
    }).catch(() => undefined);
    void workspaceSnapshot().then((value) => {
      if (disposed) return;
      if (!acceptSnapshot(value)) return;
      setSnapshotLoaded(true);
      setSnapshot(value);
      setOrder(cardIds(value));
      setActiveId((current) => current ?? value.agents[0]?.id ?? null);
      void getOnboardingState().then((state) => {
        if (disposed) return;
        if (!value.persistence_ok) { setShowOnboarding(false); return; }
        if (value.agents.length > 0) {
          // A restored workspace migrates the first-run state instead of
          // re-presenting onboarding (OnboardingStartupPolicy / migrateExistingWorkspace).
          if (!state || state.status === "unseen" || state.status === "inProgress") {
            void setOnboardingState({
              version: 2,
              status: "skipped",
              step: typeof state?.step === "string" ? state.step : "welcome",
              selectedProviderId: typeof state?.selectedProviderId === "string" ? state.selectedProviderId : null,
              selectedPermissionMode: typeof state?.selectedPermissionMode === "string" ? state.selectedPermissionMode : "normal",
              voiceChoice: typeof state?.voiceChoice === "string" ? state.voiceChoice : "undecided",
              agentId: null,
              sampleMessageId: null,
              updatedAt: Date.now() / 1000,
            }).catch(() => undefined);
          }
          return;
        }
        setShowOnboarding(!state || state.status === "unseen");
      });
    });
    const unlisteners: Array<() => void> = [];
    void listenWorkspaceSnapshot((value) => {
      if (!acceptSnapshot(value)) return;
      setSnapshotLoaded(true);
      setSnapshot(value);
      setOrder((current) => mergeCardOrder(current, value));
      setActiveId((current) => current && value.agents.some((agent) => agent.id === current) ? current : value.agents[0]?.id ?? null);
    }).then((unlisten) => {
      if (disposed) { unlisten(); return; }
      unlisteners.push(unlisten);
      // An event emitted before this listener existed is lost — re-read
      // once so the view cannot stay on the older initial snapshot.
      void workspaceSnapshot().then((value) => {
        if (disposed || !acceptSnapshot(value)) return;
        setSnapshot(value);
        setOrder((current) => mergeCardOrder(current, value));
      }).catch(() => undefined);
    });
    // Agent activity transitions — `waiting` means a provider is silent at
    // a prompt. The badge shows on every provider card; the OS notification
    // fires only while a task is in flight, so an agent idling at its own
    // prompt stays quiet.
    void listenAgentActivity((event) => {
      setAgentActivity((current) => ({ ...current, [event.agent_id]: event.activity }));
      if (event.activity !== "waiting") {
        notifiedWaiting.current.delete(event.agent_id);
        return;
      }
      const agent = snapshotRef.current.agents.find((entry) => entry.id === event.agent_id);
      if (!agent || !providerShowsActivity(agent.provider) || notifiedWaiting.current.has(event.agent_id)) return;
      if (!/^TASK · (CREATED|DELIVERED|IN PROGRESS)/i.test(agent.task_status.trim())) return;
      notifiedWaiting.current.add(event.agent_id);
      attentionNotify(`${agent.name} is waiting for input`, "The agent is sitting at a prompt — it may be blocked on a decision.");
    }).then((unlisten) => {
      if (disposed) { unlisten(); return; }
      unlisteners.push(unlisten);
      // Events only fire on transitions — seed the map so a webview
      // reload still badges an agent that has been waiting since before
      // it. The seed runs only once the subscription is live: taken
      // earlier, a transition emitted into the attach gap would leave a
      // stale badge until the agent's next transition. Now `current`
      // (event-fed) is always at least as fresh as `seed`.
      void agentActivities()
        .then((seed) => { if (!disposed) setAgentActivity((current) => ({ ...seed, ...current })); })
        .catch(() => undefined);
    });
    // OSC-raised notifications — an agent that prints `ESC ] 9 ; msg` or
    // `ESC ] 777 ; notify ; title ; body` lands in the inbox and (like the
    // waiting badge) raises an OS notification only while unfocused.
    void listenAgentNotify((event) => {
      const agent = snapshotRef.current.agents.find((entry) => entry.id === event.agent_id);
      const name = agent?.name ?? event.agent_id;
      setAttention((current) => pushAttention(current, {
        id: `${event.agent_id}:${Date.now()}`,
        agentId: event.agent_id,
        agentName: name,
        title: event.title,
        body: event.body,
        time: Date.now(),
      }));
      attentionNotify(event.title || name, event.body || `${name} sent a notification`);
    }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    // Per-card git dirty state — the host sweep emits on change; seed
    // after the listener attaches (same ordering rule as the activity
    // map above) so a reload still shows existing changes.
    void listenAgentDiff((event) => {
      const { agent_id, ...diff } = event;
      setAgentDiff((current) => ({ ...current, [agent_id]: diff }));
    }).then((unlisten) => {
      if (disposed) { unlisten(); return; }
      unlisteners.push(unlisten);
      void agentDiffs()
        .then((seed) => { if (!disposed) setAgentDiff((current) => ({ ...seed, ...current })); })
        .catch(() => undefined);
    });
    // `OSC 9;4` card progress — a `state 0` event clears the bar. Same
    // listen-then-seed ordering as the diff map.
    void listenAgentProgress((event) => {
      const { agent_id, ...progress } = event;
      setCardProgress((current) => {
        if (progress.state === 0) {
          const next = { ...current };
          delete next[agent_id];
          return next;
        }
        return { ...current, [agent_id]: progress };
      });
    }).then((unlisten) => {
      if (disposed) { unlisten(); return; }
      unlisteners.push(unlisten);
      void agentProgress()
        .then((seed) => { if (!disposed) setCardProgress((current) => ({ ...seed, ...current })); })
        .catch(() => undefined);
    });
    void listenConfirmation((question) => {
      setConfirmation({ handle: question.handle, text: question.text, ttl: question.ttl_secs ?? CONFIRM_TTL_SECS });
      attentionNotify("PaintADE needs a decision", question.text.length > 140 ? `${question.text.slice(0, 140)}…` : question.text);
    }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    void listenConfirmationExpired(() => { setConfirmation(null); updateFeedback(pendingFeedbackId.current, "expired", "Safety confirmation timed out."); pendingFeedbackId.current = null; }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    void listenMenuAction((id) => {
      if (id === "command-search") { setSelectedSuggestion(0); setSearchOpen(true); commandRef.current?.focus(); }
      else if (id === "settings") setShowSettings(true);
      else if (id === "voice-toggle") toggleVoiceRef.current();
      else if (id === "onboarding") reopenOnboarding();
      else if (id === "new-project") setNewProjectOpen(true);
      else if (id === "open-project") openProjectFolder();
      else if (id === "choose-wallpaper") chooseWallpaperFile();
      else if (id === "remove-wallpaper") applyWallpaper(null);
      else if (id.startsWith("wallpaper:")) applyWallpaper(id.slice("wallpaper:".length));
    }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    // Peer lifecycle events keep typed sends on the same entry as they move
    // queued → delivered → working → complete (CommandFeedbackCenter.update).
    void listenPeerMessage((message) => {
      setFeedbackEntries((current) => current.map((entry) => entry.peerMessageID === message.id
        ? { ...entry, state: peerStateFor(message.status), detail: peerDetailFor(message), targetName: message.target_name }
        : entry));
      // The shooting star is the hand-off for every user/voice send —
      // dispatched once per message id, on the first queued/delivered emit.
      // Agent-internal peer chatter (`user_origin` false) never draws one.
      if (message.user_origin && (message.status === "queued" || message.status === "delivered") && !trailedMessages.current.has(message.id)) {
        trailedMessages.current.add(message.id);
        if (trailedMessages.current.size > 64) trailedMessages.current = new Set([...trailedMessages.current].slice(-32));
        fireTrailRef.current(message.target_name);
      }
      if (message.status === "complete" || message.status === "failed") trailedMessages.current.delete(message.id);
      // Terminal states on user/voice tasks are attention events — even for
      // messages this webview did not send (voice/bridge sends track no
      // peerMessageID here). The host marks exactly the emit that first
      // lands the row on a terminal state, so an idempotent `peer_complete`
      // retry cannot double the notification; agent-internal chatter stays
      // silent.
      if (message.terminal_transition) {
        attentionNotify(
          `${message.target_name} ${message.status === "complete" ? "completed the task" : "could not complete the task"}`,
          peerDetailFor(message),
        );
        completionChime(completionSoundRef.current);
      }
    }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    // Voice surface — session lifecycle, transcripts into the same feedback
    // channel as typed commands, and standalone-TTS playback. A webview
    // reload re-syncs the running flag via voiceStatus.
    void Promise.all([voiceStatus(), getConfig()]).then(([status, config]) => {
      if (disposed) return;
      setVoiceActive(status.realtime);
      // Only the credential of the selected Realtime backend matters here.
      if (config.realtimeProvider === "openai") {
        setVoiceLabel(status.keys?.openai ? (status.realtime ? "Stop voice" : "Start voice") : "Voice — OpenAI API key missing");
      } else if (status.oauth === "missing") setVoiceLabel("Voice — Grok sign-in missing");
      else if (status.oauth === "invalid") setVoiceLabel("Voice — Grok session unreadable");
      else setVoiceLabel(status.realtime ? "Stop voice" : "Start voice");
    }).catch(() => undefined);
    void listenVoiceState((state) => {
      if (state.speaking !== undefined) setVoiceSpeaking(state.speaking);
      if (!state.state) return;
      setVoiceLabel(state.state);
      // "Go to sleep" closes the session for real — say so in the feedback
      // history, since the dock label flips to "Start voice" right after.
      if (state.state === "Voice asleep") pushFeedback("completed", "Voice asleep · microphone and connection closed", { source: "VOICE" });
      if (state.state === "Voice off") { setVoiceActive(false); setVoiceSpeaking(false); setVoiceLabel("Start voice"); voiceTranscriptEntry.current = null; }
      else if (state.state === "Connected · speak now") setVoiceActive(true);
    }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    void listenVoiceTranscript((line) => {
      const text = line.text.trim();
      if (!text) { voiceTranscriptEntry.current = null; return; }
      const current = voiceTranscriptEntry.current;
      if (current && current.role === line.role && text.startsWith(current.text)) {
        current.text = text;
        updateFeedback(current.id, line.role === "user" ? "voice-you" : "voice", text);
        return;
      }
      const id = pushFeedback(line.role === "user" ? "voice-you" : "voice", text, { source: "VOICE" });
      voiceTranscriptEntry.current = { role: line.role, id, text };
    }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    void listenVoiceError((message) => {
      pushFeedback("error", message, { source: "VOICE" });
    }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    void listenVoiceTts((clip) => playTtsClip(clip.audio)).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    void listenVoiceTtsStop(() => stopTtsPlayback()).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    void listenVoicePtt((pressed) => {
      if (!voiceEnabledRef.current) return;
      if (pressed && !voiceActiveRef.current) {
        pttOwnsRef.current = true;
        voiceCtlRef.current.start();
      } else if (!pressed && pttOwnsRef.current) {
        pttOwnsRef.current = false;
        voiceCtlRef.current.stop();
      }
    }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    // Dictate hold: the key records a clip instead of opening a Realtime
    // session, and the release transcript runs through the same dock intent
    // path as typed text — a spoken "Keno: check the build" sends exactly
    // like its typed form, with the heard line shown as a VOICE entry.
    void listenVoiceDictate((pressed) => {
      if (!voiceEnabledRef.current) return;
      if (pressed) {
        if (dictateActiveRef.current || voiceActiveRef.current) return;
        dictateActiveRef.current = true;
        void voiceDictateStart().catch((error: unknown) => {
          dictateActiveRef.current = false;
          pushFeedback("error", `Dictation: ${String(error)}`, { source: "VOICE" });
        });
      } else if (dictateActiveRef.current) {
        dictateActiveRef.current = false;
        void voiceDictateStop()
          .then((transcript) => {
            const text = transcript.trim();
            if (!text) return;
            pushFeedback("voice-you", text, { source: "VOICE" });
            submitRef.current(text, "VOICE");
          })
          .catch((error: unknown) => pushFeedback("error", `Dictation: ${String(error)}`, { source: "VOICE" }));
      }
    }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); });
    // OS file drop onto a card — the path is typed into the terminal (no
    // Enter), so a dropped file can never auto-execute behind the user's
    // back. `over`/`drop` report physical pixels; card frames are CSS px.
    // DOM hit-test against the real layout — the stored world frames do
    // not describe focus-mode positions (primary + rail entries) or
    // overlapping z-order, while `elementFromPoint` always resolves the
    // card actually under the cursor. Rail buttons carry `data-agent-id`
    // so a drop onto a railed card still finds its agent.
    const cardAtPoint = (x: number, y: number): string | null => {
      const id = document.elementFromPoint(x, y)?.closest("[data-agent-id]")?.getAttribute("data-agent-id");
      if (!id) return null;
      const snap = snapshotRef.current;
      const agent = snap.agents.find((entry) => entry.id === id);
      if (!agent || !agentVisibleInProject(agent.workspace, snap.current_project_path)) return null;
      return agent.id;
    };
    void getCurrentWindow().onDragDropEvent((event) => {
      const factor = window.devicePixelRatio || 1;
      const payload = event.payload;
      if (payload.type === "over") {
        setDropTarget(cardAtPoint(payload.position.x / factor, payload.position.y / factor));
      } else if (payload.type === "drop") {
        const hit = cardAtPoint(payload.position.x / factor, payload.position.y / factor);
        setDropTarget(null);
        if (!hit || payload.paths.length === 0) return;
        activate(hit);
        focusTerminal(hit);
        const quoted = payload.paths.map((path) => quoteDroppedPath(path));
        if (quoted.some((path) => path === null)) {
          setFeedback("ERROR  ·  a dropped path contains characters that cannot be typed safely into this shell.");
          return;
        }
        const typed = quoted.join(" ") + " ";
        const name = snapshotRef.current.agents.find((agent) => agent.id === hit)?.name ?? "the agent";
        void ptyWrite(hit, typed)
          .then(() => setFeedback(`FILE  ·  path typed into ${name} — press Enter in the terminal to run.`))
          .catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
      } else if (payload.type === "leave") {
        setDropTarget(null);
      }
    }).then((unlisten) => { if (disposed) unlisten(); else unlisteners.push(unlisten); }).catch(() => undefined);
    // One silent update check ~30s after launch — an available update lands
    // as a quiet feedback line plus an "Install" action in Settings, never
    // a modal.
    const updateTimer = window.setTimeout(() => {
      if (!isTauri()) return;
      void checkForUpdate()
        .then((update) => {
          if (!update || disposed) return;
          setPendingUpdate(update);
          pushFeedback("info", `Update v${update.version} is available — install it from Settings → Overview.`, { source: "APP" });
        })
        .catch(() => undefined);
    }, 30_000);
    return () => { disposed = true; window.clearTimeout(updateTimer); window.removeEventListener("resize", reportViewportSize); stopTtsPlayback(); for (const unlisten of unlisteners) unlisten(); };
  }, []);

  // Custom wallpapers live in the data root; the webview renders them via a
  // host-provided data URL (the asset protocol stays disabled).
  useEffect(() => {
    if (wallpaperValue !== "custom") return;
    let disposed = false;
    void wallpaperData().then((data) => { if (!disposed) setCustomWallpaperSrc(data); }).catch(() => undefined);
    return () => { disposed = true; };
  }, [wallpaperValue]);

  useEffect(() => {
    const onResize = () => setViewport({ width: window.innerWidth, height: window.innerHeight });
    window.addEventListener("resize", onResize);
    return () => window.removeEventListener("resize", onResize);
  }, []);

  // Cards that vanish from the snapshot stay mounted one beat as inert ghost
  // shells so closing animates out instead of the node disappearing instantly.
  useEffect(() => {
    const prev = lastCardsRef.current;
    const next = new Map<string, CardGhost>();
    for (const agent of snapshot.agents) next.set(agent.id, { id: agent.id, name: agent.name, frame: agent.frame, zIndex: 2 + Math.max(0, order.indexOf(agent.id)) });
    for (const browser of snapshot.browsers) next.set(browser.id, { id: browser.id, name: browser.title, frame: { x: browser.x, y: browser.y, width: browser.width, height: browser.height }, zIndex: 2 + Math.max(0, order.indexOf(browser.id)) });
    for (const editor of snapshot.editors) next.set(editor.id, { id: editor.id, name: editor.title, frame: editor.frame, zIndex: 2 + Math.max(0, order.indexOf(editor.id)) });
    const gone = [...prev.keys()].filter((id) => !next.has(id));
    if (gone.length > 0 && prev.size > 0) {
      setGhosts((current) => [...current, ...gone.map((id) => prev.get(id)!)]);
      window.setTimeout(() => setGhosts((current) => current.filter((ghost) => !gone.includes(ghost.id))), 300);
    }
    lastCardsRef.current = next;
  }, [snapshot, order]);

  /// One font-size state behind both zoom paths — the window handler below
  /// (chrome focus) and XtermView's attachCustomKeyEventHandler (terminal
  /// focus). Bounded to 8..24, reset 12.
  const termZoom = (action: TermZoomAction) => {
    setTermFontSize((size) => (action === "in" ? Math.min(24, size + 1) : action === "out" ? Math.max(8, size - 1) : 12));
  };

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if ((event.metaKey || event.ctrlKey) && event.key === ",") {
        event.preventDefault();
        setShowSettings(true);
        return;
      }
      // Terminal zoom — the browser convention (⌘= is the unshifted +
      // key; ⌘− shrink; ⌘0 reset). A live xterm option, not a remount.
      // `termZoomKey` is shared with XtermView's keyboard interception
      // so the same keys work while a terminal holds focus.
      const zoomAction = termZoomKey(event);
      if (zoomAction) {
        event.preventDefault();
        termZoom(zoomAction);
        return;
      }
      if (event.altKey && event.code === "Space") {
        event.preventDefault();
        setSearchOpen(true);
        commandRef.current?.focus();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  // Dismiss the suggestion panel on Esc and outside pointer-down. These live
  // on `window`: a `.workspace` keydown only fires while focus stays inside
  // the workspace tree, so once the field blurs Escape targets <body> and
  // never arrives — the panel was stuck open (CommandCenterPopup Esc parity).
  useEffect(() => {
    if (!searchOpen) return;
    const onKey = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Escape") return;
      setSearchOpen(false);
      commandRef.current?.blur();
      if (activeId) focusTerminal(activeId);
    };
    const onPointerDown = (event: PointerEvent) => {
      if (event.target instanceof Node && chromeRef.current?.contains(event.target)) return;
      setSearchOpen(false);
    };
    window.addEventListener("keydown", onKey);
    window.addEventListener("pointerdown", onPointerDown, true);
    return () => {
      window.removeEventListener("keydown", onKey);
      window.removeEventListener("pointerdown", onPointerDown, true);
    };
  }, [searchOpen, activeId]);

  // Esc closes the diff sheet and the card menu — same dismiss contract
  // as the suggestion panel and the other modal surfaces.
  useEffect(() => {
    if (diffView === null && cardMenu === null) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      setDiffView(null);
      setCardMenu(null);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [diffView, cardMenu]);

  // Host health surfaces through the quiet feedback line, like the macOS
  // command bar — there is no persistent status chrome.
  useEffect(() => {
    if (!snapshotLoaded) return;
    if (!snapshot.persistence_ok) {
      setFeedback("PERSISTENCE  ·  Local storage is unavailable — changes will not be saved.");
    } else if (!snapshot.pty_supported) {
      setFeedback("PTY  ·  Terminal sessions are not supported on this platform.");
    }
  }, [snapshotLoaded, snapshot.persistence_ok, snapshot.pty_supported]);

  // The window title carries a dot while anything needs the user — visible
  // in the task switcher even when the window itself is covered.
  const attentionPending = confirmation !== null || snapshot.agents.some((agent) => agent.lifecycle.toUpperCase().includes("ERROR"));
  useEffect(() => {
    document.title = attentionPending ? "• PaintADE" : "PaintADE";
    return () => { document.title = "PaintADE"; };
  }, [attentionPending]);

  // Activation (raise/z-order) is local — the host `focus_agent` command is
  // the spotlight mode, not a click (WindowManager lastFocused vs focusTarget).
  const activate = (id: string) => { setActiveId(id); setOrder((current) => [...current.filter((item) => item !== id), id]); };
  // Browser cards share the window stack: a click raises them without
  // entering spotlight focus (Swift windows raise on activation).
  const raiseCard = (id: string) => setOrder((current) => [...current.filter((item) => item !== id), id]);
  const updateFrame = (id: string, frame: WorldFrame) => {
    setSnapshot((current) => ({ ...current, agents: current.agents.map((agent) => agent.id === id ? { ...agent, frame } : agent) }));
    // While spotlighted the card shows a computed focus frame — dragging it
    // must not overwrite the persisted layout (focus_exit restores it).
    if (isTauri() && !focusedId) void updateLayout(id, frame);
  };
  const updateBrowserFrame = (id: string, frame: WorldFrame) => { setSnapshot((current) => ({ ...current, browsers: current.browsers.map((browser) => browser.id === id ? { ...browser, ...frame } : browser) })); if (isTauri() && !focusedId) void updateBrowserLayout(id, frame); };
  // Editor cards join the same host-owned frame model: drag/resize updates
  // the host snapshot so the card keeps its place like every other card.
  const updateEditorFrame = (id: string, frame: WorldFrame) => { setSnapshot((current) => ({ ...current, editors: current.editors.map((editor) => editor.id === id ? { ...editor, frame } : editor) })); if (isTauri() && !focusedId) void updateEditorLayout(id, frame); };
  const applyStatus = (id: string, status: AgentStatusEvent) => {
    setSnapshot((current) => ({ ...current, agents: current.agents.map((agent) => agent.id === id ? { ...agent, lifecycle: lifecycleFromStatus(status), detail: status.detail } : agent) }));
    // An unexpected provider exit is an attention event even with the
    // window unfocused — same trigger class as the spoken notice. Each
    // failure notifies once; a recovered card can notify again.
    if (status.launch_state === "failed") {
      if (!notifiedFailures.current.has(id)) {
        notifiedFailures.current.add(id);
        const name = snapshot.agents.find((agent) => agent.id === id)?.name ?? "An agent";
        attentionNotify(`${name} stopped unexpectedly`, status.detail || "The provider session ended.");
      }
    } else {
      notifiedFailures.current.delete(id);
    }
  };
  const openProvider = (provider: string, name?: string, task?: string, worktree?: boolean) => { void agentSpawn(provider, name, task, worktree).then((agent) => { setActiveId(agent.id); setFeedback(`AGENT · STARTING  ·  ${agent.name}`); }).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); };
  // A plain terminal has no peer inbox — a "first task" is literal shell
  // input typed at the prompt (no ⏎): the user reviews and runs it, so a
  // dangerous command can never auto-execute behind the confirmation gate.
  // Embedded newlines are flattened for the same reason — a pasted `\n`
  // would otherwise submit the line without the review beat.
  const openTerminal = (task?: string, name?: string, worktree?: boolean) => { void agentSpawn("terminal", name, undefined, worktree).then((agent) => { setActiveId(agent.id); setFeedback(`AGENT · STARTING  ·  ${agent.name}`); if (task) void ptyWrite(agent.id, task.replace(/[\r\n]+/g, " ")).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); }).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); };
  const addProject = () => { const name = projectName.trim(); if (!name) return; void createProject(name).then((project) => { setProjectName(""); setNewProjectOpen(false); setFeedback(`Project ${project.name} created.`); }).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); };
  const openProjectFolder = () => {
    void openDialog({ directory: true, multiple: false, title: "Choose a project folder — new agents start there." })
      .then((picked) => (typeof picked === "string" ? openProject(picked) : null))
      .then((project) => { if (project) setFeedback(`Project ${project.name} opened.`); })
      .catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
  };
  const openEditorCard = () => { void openEditor({}).then(() => setFeedback("Editor card opened.")).catch((error: unknown) => setFeedback(`ERROR · ${String(error)}`)); };
  /// Shared CommandResult handling for the gated commands (close / restart
  /// / broadcast): the answer lands on the caller's feedback row when an
  /// entryId is passed, or on a fresh row for context-menu calls; an armed
  /// confirmation surfaces the question card either way.
  const applyResult = (result: CommandResult, entryId?: string): string => {
    const id = entryId ?? setFeedback(`${result.status.toUpperCase()}  ·  ${result.message}`);
    if (entryId) updateFeedback(entryId, result.confirmation ? "confirmation" : stateForStatus(result.status), result.message);
    if (result.confirmation) {
      pendingFeedbackId.current = id;
      setConfirmation({ handle: result.confirmation.handle, text: result.confirmation.text, ttl: result.confirmation.ttl_secs ?? CONFIRM_TTL_SECS });
    }
    return id;
  };
  const closeAgent = (id: string) => { void agentClose(id).then((result) => applyResult(result)).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); };
  const closeBrowserCard = (id: string) => { void closeBrowser(id).then((result) => applyResult(result)).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); };
  /// `restart <name>` / context menu — the error-card exit: same provider,
  /// name, workspace and frame respawn under the stable agent id. Restart
  /// kills the live session, so it is confirmation-gated like a close —
  /// the result may be a question instead of the respawn.
  const restartAgent = (id: string) => { void agentRestart(id).then((result) => applyResult(result)).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); };
  /// "export <name>" / context menu — the save dialog picks the path; the
  /// host writes the ANSI-stripped scrollback. Session text leaves the app
  /// only through this explicit user act.
  const exportCardTranscript = (agent: AgentCard) => {
    const fileName = `${agent.name.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "") || "agent"}-transcript.txt`;
    void saveDialog({ title: `Export ${agent.name} transcript`, defaultPath: fileName, filters: [{ name: "Text", extensions: ["txt"] }] })
      .then((path) => (typeof path === "string" ? exportTranscript(agent.id, path).then(() => path) : null))
      .then((path) => { if (path) setFeedback(`Transcript exported to ${path}.`); })
      .catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
  };
  /// `±` chip click — fetch the card's real `git diff HEAD` and show it.
  const openDiffView = (agent: AgentCard) => {
    void agentDiffText(agent.id)
      .then((text) => setDiffView({ name: agent.name, text }))
      .catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
  };
  // ProjectWindowScope::is_visible parity: the default page shows every card;
  // a selected project page shows only cards whose workspace resolves to it.
  const visibleAgents = useMemo(() => snapshot.agents.filter((agent) => agentVisibleInProject(agent.workspace, snapshot.current_project_path)), [snapshot.agents, snapshot.current_project_path]);
  const focused = visibleAgents.find((agent) => agent.id === snapshot.focused_agent) ?? null;
  const focusedBrowserCard = snapshot.browsers.find((browser) => browser.id === snapshot.focused_browser) ?? null;
  const focusedId = focused?.id ?? focusedBrowserCard?.id ?? null;
  // BitLife-style session age: stamp each stable agent id the first time
  // it appears in the snapshot. Restart preserves the id, so the stamp —
  // and the "age" it renders — survives the respawn: the same life
  // continues rather than starting over. Stamps are never pruned: a
  // project switch merely hides cards and must not rewind their age.
  const [cardSeenAt, setCardSeenAt] = useState<Record<string, number>>({});
  useEffect(() => {
    setCardSeenAt((current) => {
      const missing = snapshot.agents.filter((agent) => current[agent.id] === undefined);
      if (missing.length === 0) return current;
      const stamped = Date.now();
      const next = { ...current };
      for (const agent of missing) next[agent.id] = stamped;
      return next;
    });
  }, [snapshot.agents]);
  // Ages tick on their own slow clock — otherwise a quiet card would
  // wear a stale "2m" forever between snapshots.
  const [, setAgeTick] = useState(0);
  useEffect(() => {
    if (snapshot.agents.length === 0) return;
    const timer = window.setInterval(() => setAgeTick((tick) => tick + 1), 15_000);
    return () => window.clearInterval(timer);
  }, [snapshot.agents.length]);
  // FocusLayout.metrics parity over the same canvas `arrange_canvas` uses:
  // 32px margins, an 88px dock inset, then a 22px inset and a 22px gap. The
  // rail rect comes from the same computation so both always align.
  const focus = useMemo(() => {
    if (!focusedId) return null;
    return focusFrames(visibleAgents.length + snapshot.browsers.length, viewport.width, viewport.height);
  }, [focusedId, visibleAgents.length, snapshot.browsers.length, viewport]);
  // VoiceDispatchTrailView parity — the shooting star marks the hand-off of
  // a user/voice task, launched from the dock toward the card's on-screen
  // center. A hidden (other-project) or unknown target simply skips it.
  const fireTrail = (targetName: string) => {
    const agent = snapshot.agents.find((candidate) => candidate.name.toLowerCase() === targetName.toLowerCase());
    if (!agent) return;
    const frame = agent.id === focusedId && focus ? focus.primary : agent.frame;
    const dock = document.querySelector(".pa-dock")?.getBoundingClientRect();
    const from = dock
      ? { x: dock.left + dock.width / 2, y: dock.top }
      : { x: window.innerWidth / 2, y: window.innerHeight - 24 };
    const id = ++trailSeq.current;
    setTrails((current) => [...current.slice(-7), { id, from, to: { x: frame.x + frame.width / 2, y: frame.y + frame.height / 2 } }]);
  };
  // The mount-once peer listener reaches the current frames/names through
  // this ref — same staleness pattern as `submitRef` and `voiceCtlRef`.
  fireTrailRef.current = fireTrail;


  // Ctrl+Tab cycles all cards — browser-tab muscle memory. Capture phase
  // so it works while a terminal is focused (xterm's helper textarea is a
  // real <textarea>, hence the class check instead of a blanket editable
  // guard). Shift reverses. The cycle order is the snapshot order —
  // agents, then research cards, then editors — stable while cycling.
  // Editor cards sit out focus mode entirely, so they join the cycle only
  // while unfocused.
  useEffect(() => {
    if (!isTauri()) return;
    const onKey = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Tab" || !event.ctrlKey || event.metaKey || event.altKey) return;
      const target = event.target as HTMLElement | null;
      const editable = target?.closest("input, textarea, [contenteditable=true], select");
      if (editable && !editable.classList.contains("xterm-helper-textarea")) return;
      const cards: { id: string; kind: "agent" | "browser" | "editor" }[] = [
        ...visibleAgents.map((agent) => ({ id: agent.id, kind: "agent" as const })),
        ...snapshot.browsers.map((browser) => ({ id: browser.id, kind: "browser" as const })),
        ...(focusedId ? [] : snapshot.editors.map((editor) => ({ id: editor.id, kind: "editor" as const }))),
      ];
      if (cards.length < 2) return;
      event.preventDefault();
      event.stopPropagation();
      const dir = event.shiftKey ? -1 : 1;
      const current = cards.findIndex((card) => card.id === (focusedId ?? activeId));
      const next = cards[current < 0 ? (dir > 0 ? 0 : cards.length - 1) : (current + dir + cards.length) % cards.length];
      if (focusedId) {
        // Focus mode has no editor cards — the primary swaps between
        // agents and research cards.
        if (next.kind === "browser") void focusBrowser(next.id).catch(() => undefined);
        else void focusAgent(next.id).catch(() => undefined);
      } else if (next.kind === "agent") {
        activate(next.id);
        focusTerminal(next.id);
      } else {
        raiseCard(next.id);
      }
    };
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [visibleAgents, snapshot.browsers, snapshot.editors, activeId, focusedId]);
  // Native page views always paint above the DOM, so modal surfaces (the
  // confirmation card, project dialog, onboarding, settings) park every
  // research-card view while they are open.
  const browserViewsSuppressed = showSettings || showOnboarding || newProjectOpen || confirmation !== null || diffView !== null || cardMenu !== null;
  const openBrowserCard = () => { void openPreview({ url: "https://www.google.com" }).then((result) => setFeedback(`${result.kind.toUpperCase()}  ·  ${result.title}`)).catch((error: unknown) => setFeedback(`ERROR · ${String(error)}`)); };
  const reopenOnboarding = () => {
    void getConfig().then((config) => setOnboardingState({
      version: 2,
      status: "unseen",
      step: "welcome",
      selectedProviderId: null,
      selectedPermissionMode: typeof config.agentPermissionMode === "string" ? config.agentPermissionMode : "normal",
      voiceChoice: "undecided",
      agentId: null,
      sampleMessageId: null,
      updatedAt: Date.now() / 1000,
    })).catch(() => undefined).finally(() => setShowOnboarding(true));
  };
  const applyWallpaper = (value: string | null) => {
    // Unset (`null` in config) renders the bundled default; removal persists
    // the explicit "none" sentinel so off survives a restart.
    const stored = value ?? "none";
    void patchConfig({ wallpaper: stored })
      .then(() => { setWallpaperValue(stored); setFeedback(value ? "Wallpaper updated." : "Wallpaper removed."); })
      .catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
  };
  const chooseWallpaperFile = () => {
    void openDialog({ multiple: false, directory: false, filters: [{ name: "Images", extensions: ["png", "jpg", "jpeg", "webp", "gif"] }] })
      .then((path) => {
        if (typeof path !== "string" || !path) return;
        void wallpaperImport(path).then((marker) => applyWallpaper(marker)).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
      })
      .catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
  };
  /// `WindowManager.controller(named:)` parity over all open agent cards
  /// (the caller applies project visibility): exact id → a UNIQUE id prefix
  /// of ≥ 8 chars → `Phonetics.resolve` on the names, which rescues a
  /// dictated callsign STT Germanized ("Kino" for Keno).
  const resolveAgentCard = (raw: string): AgentCard | undefined => {
    const trimmed = raw.trim();
    const needle = trimmed.toLocaleLowerCase();
    const byId = snapshot.agents.find((agent) => agent.id === trimmed);
    if (byId) return byId;
    if (needle.length >= 8) {
      const prefixed = snapshot.agents.filter((agent) => agent.id.toLocaleLowerCase().startsWith(needle));
      // An ambiguous prefix deliberately matches nothing — never fall
      // through to name matching with an almost-id.
      if (prefixed.length > 1) return undefined;
      if (prefixed.length === 1) return prefixed[0];
    }
    const name = phoneticsResolve(needle, snapshot.agents.map((agent) => agent.name));
    return name ? snapshot.agents.find((agent) => agent.name === name) : undefined;
  };
  /// VoiceCoordinator.resolve parity: an intent name resolves to a visible
  /// agent card first, then a browser card; a rescued agent match on another
  /// project page is reported separately so the failure stays honest, and
  /// browser titles get the voice resolver's substring tier (≥ 3 chars so a
  /// stray syllable cannot hijack a focus command).
  const resolveFocusTarget = (raw: string) => {
    const trimmed = raw.trim();
    const needle = trimmed.toLocaleLowerCase();
    const agent = visibleAgents.find((agent) => agent.id === trimmed || agent.name.toLocaleLowerCase() === needle);
    const browser = snapshot.browsers.find((card) => card.id === trimmed || card.title.toLocaleLowerCase() === needle);
    if (agent || browser) return { agent, browser, hidden: undefined };
    const rescued = resolveAgentCard(raw);
    if (rescued) {
      return agentVisibleInProject(rescued.workspace, snapshot.current_project_path)
        ? { agent: rescued, browser: undefined, hidden: undefined }
        : { agent: undefined, browser: undefined, hidden: rescued };
    }
    const partial = needle.length >= 3
      ? snapshot.browsers.find((card) => card.title.toLocaleLowerCase().includes(needle))
      : undefined;
    return { agent: undefined, browser: partial, hidden: undefined };
  };
  /// VoiceCoordinator.missingAgentMessage parity — name the open agents so
  /// the user can correct the command instead of guessing.
  const missingAgentMessage = (name: string) => {
    const open = snapshot.agents.map((agent) => agent.name);
    return open.length === 0
      ? `${name} is not open — no agents are running.`
      : `${name} is not open. Open agents: ${open.join(", ")}.`;
  };
  /// `wt: clean` feedback — same wording from the dock command and the
  /// command-search suggestion.
  const worktreeCleanMessage = (report: WorktreePruneResult) => {
    if (report.removed.length === 0 && report.kept.length === 0) {
      return "No managed worktrees to clean.";
    }
    const removed = `Removed ${report.removed.length} worktree${report.removed.length === 1 ? "" : "s"}.`;
    const kept = report.kept.length
      ? ` Kept: ${report.kept.map(([slug, reason]) => `${slug} (${reason})`).join(", ")}.`
      : "";
    return removed + kept;
  };
  const runWorktreeClean = () =>
    void worktreePrune()
      .then((report) => setFeedback(worktreeCleanMessage(report)))
      .catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
  /// `wt: merge` feedback — "Merged 3 commits from keno." plus whatever
  /// survived ("kept: open card").
  const worktreeMergeMessage = (report: WorktreeMergeResult) => {
    const merged =
      report.commits_merged === 0
        ? `${report.slug} was already up to date.`
        : `Merged ${report.commits_merged} commit${report.commits_merged === 1 ? "" : "s"} from ${report.slug}.`;
    return report.kept ? `${merged} Kept: ${report.kept}.` : merged;
  };
  const runWorktreeMerge = () =>
    void worktreeMerge()
      .then((report) => setFeedback(worktreeMergeMessage(report)))
      .catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
  const deliverTask = (targetName: string, body: string, entryId: string) => {
    void sendPeer(targetName, body).then((result) => {
      if (result.confirmation) { updateFeedback(entryId, "confirmation", result.message, targetName, result.message_id ?? undefined); pendingFeedbackId.current = entryId; setConfirmation({ handle: result.confirmation.handle, text: result.confirmation.text, ttl: result.confirmation.ttl_secs ?? CONFIRM_TTL_SECS }); }
      else updateFeedback(entryId, result.message_id ? peerStateFor(result.status) : stateForStatus(result.status), result.message, targetName, result.message_id ?? undefined);
      setCommand("");
    }).catch((error: unknown) => updateFeedback(entryId, "failed", String(error), targetName));
  };
  const runSearchAction = (raw: string) => {
    const value = raw.trim();
    if (!value) return;
    const lower = value.toLocaleLowerCase();
    if (lower === "settings" || lower === "open settings") { setShowSettings(true); setSearchOpen(false); setCommand(""); return; }
    if (lower === "onboarding" || lower === "open onboarding" || lower === "open onboarding again") {
      reopenOnboarding();
      setSearchOpen(false); setCommand(""); return;
    }
    if (lower === "editor" || lower === "open editor") { openEditorCard(); setSearchOpen(false); setCommand(""); return; }
    if (lower === "browser" || lower === "open browser") { openBrowserCard(); setSearchOpen(false); setCommand(""); return; }
    // App-surface phrase the intent parser does not claim; the German
    // equivalents ("zeig alle") are covered by its showAll intent.
    if (lower === "exit focus") { void exitFocus(); setSearchOpen(false); setCommand(""); return; }
    submitCommand(value);
  };
  const submitCommand = (raw: string, source = "TEXT") => {
    const text = raw.trim();
    if (!text) return;
    setLastCommand(text);
    commandHistory.current.push(text);
    if (commandHistory.current.length > 20) commandHistory.current.shift();
    historyIndex.current = null;
    // A pending safety gate owns the typed line first: yes/no resolves it,
    // anything else cancels without ever reaching a PTY (dispatch step 1).
    // The answer updates the original entry — no second row for "yes"/"no".
    if (confirmation) {
      const entryId = pendingFeedbackId.current;
      pendingFeedbackId.current = null;
      void confirmAnswer(text)
        .then((result) => { updateFeedback(entryId, stateForStatus(result.status), result.message); })
        .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)))
        .finally(() => setConfirmation(null));
      setCommand("");
      return;
    }
    const entryId = pushFeedback("routing", "Processing", { input: text, source });
    if (/^preview\s+/i.test(text)) {
      const value = text.replace(/^preview\s+/i, "");
      void openPreview(value.startsWith("http://") || value.startsWith("https://") ? { url: value } : { path: value }).then((result) => updateFeedback(entryId, "completed", `${result.kind.toUpperCase()} PREVIEW  ·  ${result.title}`)).catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
      setCommand("");
      return;
    }
    if (/^(?:open\s+)?browser\s+/i.test(text)) {
      // The card's address field shares `BrowserNavigation.resolve`
      // semantics: bare names become https://…, plain language a query.
      const value = text.replace(/^(?:open\s+)?browser\s+/i, "").trim();
      const resolved = resolveBrowserInput(value);
      if (!resolved) {
        updateFeedback(entryId, "failed", "That is not a web address.");
      } else {
        void openPreview({ url: resolved }).then((result) => updateFeedback(entryId, "completed", `${result.kind.toUpperCase()} PREVIEW  ·  ${result.title}`)).catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
      }
      setCommand("");
      return;
    }
    // IntentParser dispatch parity (VoiceCoordinator step 2): German and
    // English commands resolve to an intent before the structured
    // `Name: body` form and the typed fallback.
    const knownNames = [
      ...snapshot.agents.map((agent) => agent.name),
      ...snapshot.browsers.map((browser) => browser.title),
    ];
    const intent = parseDockIntent(text, knownNames);
    if (intent) {
      switch (intent.kind) {
        case "cancelled":
          updateFeedback(entryId, "cancelled", "Okay, I won't do that.");
          break;
        case "send": {
          // `controller(named:)` parity — id, unique prefix, then
          // `Phonetics.resolve`; the raw transcript spelling ("Kino" for
          // Keno) resolves before `send_user` re-checks the exact tier.
          const agent = resolveAgentCard(intent.name);
          if (agent) deliverTask(agent.name, intent.text, entryId);
          else updateFeedback(entryId, "failed", missingAgentMessage(intent.name));
          break;
        }
        case "sendFocused": {
          const agent = visibleAgents.find((a) => a.id === (focused?.id ?? activeId))
            ?? (visibleAgents.length === 1 ? visibleAgents[0] : undefined);
          if (agent) deliverTask(agent.name, intent.text, entryId);
          else updateFeedback(entryId, "failed", "That did not name an agent, and no agent is focused.");
          break;
        }
        case "open": {
          const provider = intent.provider ?? DOCK_PROVIDERS[0].id;
          if (provider === PLAIN_TERMINAL_ID) openTerminal(intent.task ?? undefined, intent.name ?? undefined, intent.worktree);
          else openProvider(provider, intent.name ?? undefined, intent.task ?? undefined, intent.worktree);
          // "requested" — a gated first task still waits on its
          // confirmation card instead of being delivered already.
          updateFeedback(entryId, "completed", `Opening ${PROVIDER_LABEL[provider] ?? "Terminal"}${intent.name ? ` as ${intent.name}` : ""}${intent.worktree ? " in a git worktree" : ""}${intent.task ? (provider === PLAIN_TERMINAL_ID ? ` — typed “${intent.task}”` : ` — requested task “${intent.task}”`) : ""}`);
          break;
        }
        case "reveal": {
          const { agent, browser, hidden } = resolveFocusTarget(intent.name);
          if (agent) {
            void revealWorkspace(agent.id)
              .then(() => updateFeedback(entryId, "completed", `${agent.name}'s workspace is open in the file manager.`))
              .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
          } else if (browser) {
            updateFeedback(entryId, "failed", `${browser.title} is a research card — it has no workspace folder.`);
          } else {
            updateFeedback(entryId, "failed", hidden ? `${hidden.name} is on another project page.` : missingAgentMessage(intent.name));
          }
          break;
        }
        case "openEditor":
          void openEditor(intent.path ? { path: intent.path } : {})
            .then(() => updateFeedback(entryId, "completed", intent.path ? `Editing ${intent.path}.` : "Editor card opened."))
            .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
          break;
        case "remember":
          void memoryWrite(intent.key, intent.value)
            .then(() => updateFeedback(entryId, "completed", `Remembered — agents can read “${intent.key}” via shared memory.`))
            .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
          break;
        case "openBrowser":
          openBrowserCard();
          updateFeedback(entryId, "completed", "Opening a research card.");
          break;
        case "focus": {
          const { agent, browser, hidden } = resolveFocusTarget(intent.name);
          if (agent) { void focusAgent(agent.id); updateFeedback(entryId, "completed", `${agent.name} is the primary focus card.`); }
          else if (browser) { void focusBrowser(browser.id); updateFeedback(entryId, "completed", `${browser.title} is the primary focus card.`); }
          else updateFeedback(entryId, "failed", hidden ? `${hidden.name} is on another project page.` : `${intent.name} is not open.`);
          break;
        }
        case "close": {
          const { agent, browser, hidden } = resolveFocusTarget(intent.name);
          // Routed through applyResult like restart: a gated close puts the
          // question on this same row instead of a second feedback entry.
          if (agent) {
            void agentClose(agent.id)
              .then((result) => applyResult(result, entryId))
              .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
          } else if (browser) {
            void closeBrowser(browser.id)
              .then((result) => applyResult(result, entryId))
              .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
          } else {
            updateFeedback(entryId, "failed", hidden ? `${hidden.name} is on another project page.` : `${intent.name} is not open.`);
          }
          break;
        }
        case "showAll":
          void exitFocus();
          updateFeedback(entryId, "completed", "Showing all cards.");
          break;
        case "arrange":
          void arrangeNow()
            .then(() => updateFeedback(entryId, "completed", "Windows arranged."))
            .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
          break;
        case "pruneWorktrees":
          void worktreePrune()
            .then((report) => updateFeedback(entryId, "completed", worktreeCleanMessage(report)))
            .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
          break;
        case "mergeWorktree":
          void worktreeMerge(intent.slug ?? undefined)
            .then((report) => updateFeedback(entryId, "completed", worktreeMergeMessage(report)))
            .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
          break;
        case "sendAll":
          void peerBroadcast(intent.text)
            .then((result) => applyResult(result, entryId))
            .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
          break;
        case "restart": {
          const { agent, hidden } = resolveFocusTarget(intent.name);
          if (agent) {
            void agentRestart(agent.id)
              .then((result) => applyResult(result, entryId))
              .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
          } else {
            updateFeedback(entryId, "failed", hidden ? `${hidden.name} is on another project page.` : missingAgentMessage(intent.name));
          }
          break;
        }
        case "rename": {
          const { agent, hidden } = resolveFocusTarget(intent.name);
          if (agent) {
            if (!intent.newName) {
              updateFeedback(entryId, "failed", `Rename ${agent.name} to what? Try “rename ${agent.name} to foxtrot”.`);
            } else {
              void agentRename(agent.id, intent.newName)
                .then((result) => updateFeedback(entryId, stateForStatus(result.status), result.message))
                .catch((error: unknown) => updateFeedback(entryId, "failed", String(error)));
            }
          } else {
            updateFeedback(entryId, "failed", hidden ? `${hidden.name} is on another project page.` : missingAgentMessage(intent.name));
          }
          break;
        }
        case "export": {
          const { agent, hidden } = resolveFocusTarget(intent.name);
          if (agent) {
            exportCardTranscript(agent);
            updateFeedback(entryId, "completed", `Choose where to save ${agent.name}'s transcript.`);
          } else {
            updateFeedback(entryId, "failed", hidden ? `${hidden.name} is on another project page.` : missingAgentMessage(intent.name));
          }
          break;
        }
      }
      setSearchOpen(false);
      setCommand("");
      return;
    }
    // Structured form: `send|ask|tell {Name}: {body}` or a bare
    // `{Name}: {body}` when the head is name-like (IntentParser tell-form).
    const routed = text.match(/^(?:(send|ask|tell)\s+)?([^:\n]{1,80}?):\s+(.+)$/is);
    let target: string | undefined;
    let body = text;
    if (routed) {
      const head = routed[2].trim();
      // `controller(named:)` parity — the head names an agent, so a
      // transcript spelling ("Kino: …") resolves to Keno instead of failing.
      const named = resolveAgentCard(head);
      if (named) {
        target = named.name;
        body = routed[3].trim();
      } else if (routed[1] || /^[a-z][a-z ]*$/i.test(head)) {
        // Explicit verb prefix or a name-like head that did not resolve —
        // fail the row rather than typing into a random PTY.
        updateFeedback(entryId, "failed", `No open PaintADE agent named ${head} was found.`);
        setCommand("");
        return;
      }
    }
    if (!target) {
      // ProviderShortcut parity (dispatch step 3): a bare provider word
      // opens its card; a plain-shell alias opens a terminal.
      const shortcut = resolveProviderShortcut(text);
      if (shortcut) {
        if (shortcut === PLAIN_TERMINAL_ID) openTerminal();
        else openProvider(shortcut);
        updateFeedback(entryId, "completed", `Opening ${PROVIDER_LABEL[shortcut] ?? "Terminal"}`);
        setSearchOpen(false);
        setCommand("");
        return;
      }
      // typedFallback (dispatch step 5): plain text goes to the focused
      // agent — or the only open one — as a task.
      target = visibleAgents.find((agent) => agent.id === (focused?.id ?? activeId))?.name
        ?? (visibleAgents.length === 1 ? visibleAgents[0].name : undefined);
    }
    if (!target) { updateFeedback(entryId, "failed", "Choose an agent before sending a command."); return; }
    deliverTask(target, body, entryId);
  };
  // The mount-once dictate listener submits through this ref so it always
  // reaches the current snapshot/intent closures, not the mount-time ones.
  submitRef.current = submitCommand;

  const suggestions = useMemo<Suggestion[]>(() => {
    const items: Suggestion[] = [];
    for (const agent of visibleAgents) {
      items.push({
        kind: "agent",
        title: agent.name,
        subtitle: `${PROVIDER_LABEL[agent.provider] ?? agent.provider} · ${agent.capability} · ${agent.lifecycle}`,
        hint: "↵ focus",
        accent: PROVIDER_ACCENT[agent.provider],
        run: () => void focusAgent(agent.id),
      });
    }
    for (const browser of snapshot.browsers) {
      items.push({ kind: "agent", title: browser.title, subtitle: "Research card", hint: "↵ focus", run: () => void focusBrowser(browser.id) });
    }
    items.push({ kind: "action", title: "Open browser", subtitle: "Research card", hint: "↵ open", run: openBrowserCard });
    items.push({ kind: "action", title: "Editor", subtitle: "Session-only workspace card", hint: "↵ open", run: openEditorCard });
    const projects = [...snapshot.projects].sort((a, b) => (a.id === snapshot.current_project ? -1 : b.id === snapshot.current_project ? 1 : a.name.localeCompare(b.name)));
    for (const project of projects) {
      items.push({
        kind: "project",
        title: project.name,
        subtitle: project.id === snapshot.current_project ? "Current project" : "Switch project",
        hint: "↵ switch",
        run: () => void selectProject(project.id).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)),
      });
    }
    for (const provider of [...DOCK_PROVIDERS, { id: "terminal", label: "Terminal", command: "shell" }]) {
      items.push({
        kind: "provider",
        title: `Open ${provider.label}`,
        subtitle: `New window · ${provider.command}`,
        hint: "↵ open",
        accent: PROVIDER_ACCENT[provider.id],
        run: () => (provider.id === "terminal" ? openTerminal() : openProvider(provider.id)),
      });
    }
    items.push({ kind: "action", title: "New project…", subtitle: "Create a project folder", hint: "↵ open", run: () => setNewProjectOpen(true) });
    items.push({ kind: "action", title: "Open project…", subtitle: "Use an existing folder", hint: "↵ open", run: openProjectFolder });
    items.push({ kind: "action", title: "Arrange windows now", subtitle: "Auto-arrange all cards", hint: "↵ run", run: () => { void arrangeNow().then(() => setFeedback("Windows arranged.")).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); } });
    if (snapshot.current_project) {
      items.push({ kind: "action", title: "Clean worktrees", subtitle: "Remove stale agent checkouts (keeps dirty ones)", hint: "↵ run", run: runWorktreeClean });
      items.push({ kind: "action", title: "Merge worktree", subtitle: "Land a paintade/<slug> branch on the checkout", hint: "↵ run", run: runWorktreeMerge });
    }
    items.push({ kind: "action", title: "Settings", subtitle: "Security · Layout · Brightness", hint: "↵ open", run: () => setShowSettings(true) });
    items.push({ kind: "action", title: "Open onboarding again", subtitle: "Replay the first-run setup", hint: "↵ open", run: reopenOnboarding });
    if (focusedId) {
      items.push({ kind: "action", title: "Show all cards", subtitle: "Leave focus mode", hint: "↵ run", run: () => void exitFocus() });
    }
    return items;
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [snapshot.browsers, snapshot.projects, snapshot.current_project, visibleAgents, focusedId]);
  const matchingSuggestions = useMemo(() => fuzzyRank(command, suggestions, (item) => `${item.title} ${item.subtitle}`), [command, suggestions]);
  const visibleSuggestions = useMemo(() => matchingSuggestions.slice(0, MAX_SUGGESTION_ROWS), [matchingSuggestions]);
  const projectLabel = snapshot.projects.find((project) => project.id === snapshot.current_project)?.name ?? "";
  const wallpaperSrc = wallpaperValue === "none" ? null : wallpaperValue === "custom" ? customWallpaperSrc : resolveWallpaper(wallpaperValue).src;
  const wallpaperStyle = { "--workspace-wallpaper": wallpaperSrc ? `url("${wallpaperSrc}")` : "none", "--workspace-scrim": scrim } as CSSProperties;
  const currentProject = snapshot.projects.find((project) => project.id === snapshot.current_project) ?? null;
  const projectMenuEntries: DockMenuEntry[] = [
    { type: "item", id: "", label: "(Default)", checked: !snapshot.current_project },
    ...snapshot.projects.map((project): DockMenuEntry => ({ type: "item", id: project.id, label: project.name.length > 24 ? `${project.name.slice(0, 24)}…` : project.name, checked: project.id === snapshot.current_project })),
    { type: "separator" },
    { type: "item", id: "__new", label: "New project…" },
    { type: "item", id: "__open", label: "Open project…" },
    ...(currentProject ? [{ type: "separator" } as DockMenuEntry, { type: "item", id: "__forget", label: `Remove «${currentProject.name}» from list` } as DockMenuEntry] : []),
  ];
  const plusMenuEntries: DockMenuEntry[] = [
    ...DOCK_PROVIDERS.map((provider): DockMenuEntry => ({ type: "item", id: provider.id, label: provider.label, dot: PROVIDER_ACCENT[provider.id] })),
    { type: "separator" },
    { type: "item", id: "terminal", label: "Terminal", dot: PROVIDER_ACCENT.terminal },
    { type: "separator" },
    { type: "item", id: "__browser", label: "Open browser" },
    { type: "item", id: "__editor", label: "Open editor" },
  ];
  const pickProjectMenu = (id: string) => {
    if (id === "__new") { setNewProjectOpen(true); return; }
    if (id === "__open") { openProjectFolder(); return; }
    if (id === "__forget") {
      if (!currentProject) return;
      void forgetProject(currentProject.id).then(() => setFeedback(`Project ${currentProject.name} removed from the list.`)).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
      return;
    }
    void selectProject(id).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`));
  };
  const pickSuggestion = (item: Suggestion) => { setSearchOpen(false); setCommand(""); item.run(); };
  const pickPlusMenu = (id: string) => {
    if (id === "terminal") { openTerminal(); return; }
    if (id === "__browser") { void openPreview({ url: "https://www.google.com" }).then((result) => setFeedback(`${result.kind.toUpperCase()}  ·  ${result.title}`)).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); return; }
    if (id === "__editor") { openEditorCard(); return; }
    openProvider(id);
  };
  // Esc closes the panel and hands keyboard focus back to the last agent's
  // terminal without entering spotlight mode (CommandCenterPopup Esc parity).
  return <div className="workspace">
    <h1 className="pa-sr-only">PaintADE</h1>
    <div className="workspace-photo" style={wallpaperStyle} aria-hidden="true" />
    <div className="workspace-scrim" aria-hidden="true" />
    <div className="workspace-grid" aria-hidden="true" />
    <div className={`world ${focusedId ? "is-focused" : ""}`}>
      {visibleAgents.filter((agent) => !focusedId || agent.id === focused?.id).map((agent: AgentCard) => <GlassCard key={agent.id} id={agent.id} name={agent.name} provider={agent.provider} capability={agent.capability as Capability} permission={agent.permission} lifecycle={agent.lifecycle} taskStatus={agent.task_status} taskDetail={agent.task_detail} accent={PROVIDER_ACCENT[agent.provider as keyof typeof PROVIDER_ACCENT] ?? PROVIDER_ACCENT.terminal} frame={focus ? focus.primary : agent.frame} zIndex={2 + Math.max(0, order.indexOf(agent.id))} active={agent.id === activeId} detail={agent.detail} activity={providerShowsActivity(agent.provider) ? agentActivity[agent.id] : undefined} dropTarget={dropTarget === agent.id} workspace={agent.workspace} diff={agentDiff[agent.id]} progress={cardProgress[agent.id]} openedAt={cardSeenAt[agent.id]} onActivate={activate} onFrameChange={updateFrame} onClose={closeAgent} onDiffClick={() => openDiffView(agent)} onContextMenu={(_id, x, y) => setCardMenu({ x, y, agent })}>{snapshot.pty_supported ? <XtermView agentId={agent.id} onStatus={(status) => applyStatus(agent.id, status)} screenReader={screenReaderEnabled} fontSize={termFontSize} onZoomKey={termZoom} /> : <StaticTerminal supported={false} />}</GlassCard>)}
      {focusedId ? null : snapshot.editors.map((editor) => <EditorView key={editor.id} editor={editor} zIndex={2 + Math.max(0, order.indexOf(editor.id))} onActivate={raiseCard} onClosed={() => setFeedback("Editor closed.")} onFeedback={setFeedback} onFrameChange={updateEditorFrame} />)}
      {snapshot.browsers.filter((browser) => !focusedId || browser.id === focusedBrowserCard?.id).map((browser) => <BrowserCard key={browser.id} browser={browser} zIndex={2 + Math.max(0, order.indexOf(browser.id))} interactive={!focusedId} focused={focusedBrowserCard?.id === browser.id} frame={focus && browser.id === focusedBrowserCard?.id ? focus.primary : undefined} suppressed={browserViewsSuppressed} onActivate={raiseCard} onFrameChange={updateBrowserFrame} onClose={closeBrowserCard} onOpen={(url) => { void openUrl(url); }} onNavigate={(id, url) => { void browserViewNavigate(id, url).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); }} onHistory={(id, delta) => { void browserViewHistory(id, delta).catch(() => undefined); }} onReload={(id) => { void browserViewReload(id).catch(() => undefined); }} />)}
      {ghosts.map((ghost) => (
        <article key={`ghost-${ghost.id}`} className="pa-card pa-card-ghost" style={{ left: ghost.frame.x, top: ghost.frame.y, width: ghost.frame.width, height: ghost.frame.height, zIndex: ghost.zIndex }} aria-hidden="true">
          <header className="pa-card-header"><span className="pa-t-name">{ghost.name}</span></header>
        </article>
      ))}
      {focus?.rail ? <aside className="focus-rail" style={{ left: focus.rail.x, top: focus.rail.y, width: focus.rail.width, height: focus.rail.height }} aria-label="Focused workspace">
        <div className="focus-rail-heading"><span>FOCUS MODE</span><strong>{visibleAgents.length + snapshot.browsers.length} cards</strong></div>
        <div className="focus-rail-list">
          {railGroups(
            visibleAgents.filter((agent) => agent.id !== focused?.id),
            snapshot.browsers.filter((browser) => browser.id !== focusedBrowserCard?.id),
          ).map((group) => (
            <section className="focus-rail-group" key={group.key} aria-label={`${group.label} cards`}>
              <div className="focus-rail-group-label"><i className="focus-rail-dot" style={{ background: group.accent }} aria-hidden="true" />{group.label}<span className="focus-rail-group-count">{group.items.length}</span></div>
              {group.items.map((item) => item.kind === "agent" ? (
                <button type="button" key={item.card.id} data-agent-id={item.card.id} className={dropTarget === item.card.id ? "is-drop-target" : undefined} onClick={() => void focusAgent(item.card.id)}>
                  <span className="focus-rail-name"><i className="focus-rail-dot" style={{ background: PROVIDER_ACCENT[item.card.provider] ?? PROVIDER_ACCENT.terminal }} aria-hidden="true" /><span className="focus-rail-label">{item.card.name}</span>{showsWaiting(item.card.provider, agentActivity[item.card.id]) ? <em className="focus-rail-waiting">waiting</em> : null}</span>
                  <small>{item.card.lifecycle}<br />{item.card.task_status}</small>
                </button>
              ) : (
                <button type="button" key={item.card.id} onClick={() => void focusBrowser(item.card.id)}>
                  <span className="focus-rail-name"><i className="focus-rail-dot" style={{ background: PROVIDER_ACCENT.terminal }} aria-hidden="true" /><span className="focus-rail-label">{item.card.title}</span></span>
                  <small>Research card</small>
                </button>
              ))}
            </section>
          ))}
        </div>
        <button type="button" className="focus-exit" onClick={() => void exitFocus()}>Show all cards <span aria-hidden="true">↗</span></button>
      </aside> : null}
    </div>
    {snapshotLoaded && visibleAgents.length === 0 && snapshot.browsers.length === 0 && snapshot.editors.length === 0 && !showOnboarding ? (
      <div className="empty-hint" aria-hidden="true">
        <span className="empty-hint-mark">▚</span>
        <strong className="empty-hint-title">PAINTADE</strong>
        <span className="empty-hint-line"><kbd>⌥ Space</kbd> command search</span>
        <span className="empty-hint-line"><kbd>+</kbd> new card <i>·</i> <kbd>codex:</kbd> delegate a task</span>
      </div>
    ) : null}
    <DispatchTrails trails={trails} onDone={(id) => setTrails((current) => current.filter((trail) => trail.id !== id))} />
    <NowPlayingChip enabled={nowPlayingEnabled} />
    <AgendaChip enabled={agendaEnabled} />
    <AttentionInbox
      waiting={visibleAgents.filter((agent) => showsWaiting(agent.provider, agentActivity[agent.id]))}
      items={attention}
      onFocus={(id) => void focusAgent(id).catch(() => undefined)}
      onDismiss={(id) => setAttention((current) => current.filter((item) => item.id !== id))}
      onClear={() => setAttention([])}
    />
    <div className="chrome" ref={chromeRef}>
      {feedbackVisible ? <FeedbackStrip entries={feedbackEntries} initiallyExpanded={import.meta.env.DEV && typeof window !== "undefined" && new URLSearchParams(window.location.search).has("feedback")} /> : null}
      {searchOpen ? (
        <div className="command-suggestions" role="listbox" aria-label="Command suggestions">
          <div className="command-suggestions-header">{command.trim() ? "SUGGESTIONS" : "COMMAND SEARCH"}</div>
          {matchingSuggestions.length === 0 ? (
            <span className="command-suggestions-empty">No matching command</span>
          ) : visibleSuggestions.map((item, index) => (
            <button type="button" key={`${item.kind}:${item.title}`} role="option" aria-selected={index === selectedSuggestion} className={`command-suggestion${index === selectedSuggestion ? " is-selected" : ""}`} onMouseDown={(event) => event.preventDefault()} onClick={() => pickSuggestion(item)}>
              <span className="command-suggestion-dot" style={{ background: item.accent ?? "transparent" }} aria-hidden="true" />
              <span className="command-suggestion-text">
                <span className="command-suggestion-title">{item.title}</span>
                <span className="command-suggestion-subtitle">{item.subtitle}</span>
              </span>
              <span className="command-suggestion-hint">{item.hint}</span>
            </button>
          ))}
          <div className="command-suggestions-footer">{matchingSuggestions.length > MAX_SUGGESTION_ROWS ? `${visibleSuggestions.length} shown · keep typing to narrow · Return open · ${SEND_KEY_HINT} send` : `Return open · ${SEND_KEY_HINT} send · Esc close`}</div>
        </div>
      ) : null}
      <CommandDock
        value={command}
        placeholder={lastCommand ? `Last: ${lastCommand}` : undefined}
        onChange={(value) => { setCommand(value); setSelectedSuggestion(0); setSearchOpen(true); }}
        onSubmit={(value) => {
          if (!value.trim()) { setSearchOpen(true); return; }
          if (searchOpen && matchingSuggestions[selectedSuggestion]) { pickSuggestion(matchingSuggestions[selectedSuggestion]); return; }
          setSearchOpen(false);
          runSearchAction(value);
        }}
        inputRef={commandRef}
        onSearch={() => { setSelectedSuggestion(0); setSearchOpen(true); commandRef.current?.focus(); }}
        onPlus={() => setDockMenu((current) => current === "plus" ? null : "plus")}
        onSettings={() => setShowSettings(true)}
        onFocus={() => setSearchOpen(true)}
        projectLabel={projectLabel || "(Default)"}
        onProjectTrigger={() => setDockMenu((current) => current === "project" ? null : "project")}
        onArrange={() => { void arrangeNow().then(() => setFeedback("Windows arranged.")).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); }}
        voice={dockVoice}
        projectMenu={dockMenu === "project" ? <DockMenu align="left" label="Projects" entries={projectMenuEntries} onSelect={pickProjectMenu} onClose={() => setDockMenu(null)} /> : null}
        plusMenu={dockMenu === "plus" ? <DockMenu label="New window" entries={plusMenuEntries} onSelect={pickPlusMenu} onClose={() => setDockMenu(null)} /> : null}
        onKeyDown={(event) => {
          if (event.key === "ArrowDown" || event.key === "ArrowUp") {
            event.preventDefault();
            if (searchOpen && visibleSuggestions.length > 0) {
              setSelectedSuggestion((current) => event.key === "ArrowDown" ? (current + 1) % visibleSuggestions.length : (current - 1 + visibleSuggestions.length) % visibleSuggestions.length);
              return;
            }
            // Suggestions hidden: arrows walk the session input history,
            // like the Swift command field's history recall.
            const history = commandHistory.current;
            if (history.length === 0) return;
            if (event.key === "ArrowUp") {
              const index = (historyIndex.current ?? history.length) - 1;
              if (index < 0) return;
              if (historyIndex.current === null) historyDraft.current = command;
              historyIndex.current = index;
              setCommand(history[index]);
            } else {
              if (historyIndex.current === null) return;
              const next = historyIndex.current + 1;
              if (next >= history.length) { historyIndex.current = null; setCommand(historyDraft.current); return; }
              historyIndex.current = next;
              setCommand(history[next]);
            }
            return;
          }
          if (event.key === "Tab" && matchingSuggestions[selectedSuggestion]) {
            event.preventDefault();
            setCommand(matchingSuggestions[selectedSuggestion].title);
            return;
          }
          if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) {
            event.preventDefault();
            setSearchOpen(false);
            submitCommand(command);
          }
        }}
      />
    </div>
    {newProjectOpen ? <div className="project-dialog-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) setNewProjectOpen(false); }}>
      <section className="project-dialog" role="dialog" aria-modal="true" aria-label="New project">
        <h3>New project</h3>
        <p>Project folder name (under ~/Documents/PaintADE-Projekte):</p>
        <form onSubmit={(event) => { event.preventDefault(); addProject(); }}>
          <input autoFocus className="project-dialog-input" value={projectName} onChange={(event) => setProjectName(event.target.value)} placeholder="e.g. Website Relaunch" aria-label="Project name" />
          <div className="project-dialog-actions">
            <button type="button" className="onboarding-secondary" onClick={() => setNewProjectOpen(false)}>Cancel</button>
            <button type="submit" className="onboarding-primary" disabled={!projectName.trim()}>Create</button>
          </div>
        </form>
      </section>
    </div> : null}
    {confirmation ? <ConfirmationCard key={confirmation.handle} text={confirmation.text} ttl={confirmation.ttl} onYes={() => { const entryId = pendingFeedbackId.current; pendingFeedbackId.current = null; void confirmYes(confirmation.handle).then((result) => { updateFeedback(entryId, stateForStatus(result.status), result.message); setConfirmation(null); }).catch((error: unknown) => updateFeedback(entryId, "failed", String(error))); }} onNo={() => { const entryId = pendingFeedbackId.current; pendingFeedbackId.current = null; void confirmNo(confirmation.handle).then((result) => { updateFeedback(entryId, stateForStatus(result.status), result.message); setConfirmation(null); }).catch((error: unknown) => updateFeedback(entryId, "failed", String(error))); }} /> : null}
    {showOnboarding ? <Onboarding snapshot={snapshot} onFinished={() => { setShowOnboarding(false); void getConfig().then((config) => { if (typeof config.voiceInterfaceEnabled === "boolean") setVoiceEnabled(config.voiceInterfaceEnabled); }).catch(() => undefined); }} onFeedback={setFeedback} onConfirm={(question) => setConfirmation({ handle: question.handle, text: question.text, ttl: question.ttl_secs ?? CONFIRM_TTL_SECS })} /> : null}
    {showSettings ? <Settings onClose={() => setShowSettings(false)} onFeedback={setFeedback} onWallpaperChange={(value) => setWallpaperValue(value)} onScrimChange={(value) => setScrim(Math.min(0.38, Math.max(0.08, value)))} onFeedbackStripChange={setFeedbackVisible} onNowPlayingChange={setNowPlayingEnabled} onVoiceEnabledChange={setVoiceEnabled} onPttChange={(enabled, key) => { void voicePttBind(enabled, key).catch((error: unknown) => pushFeedback("error", `Push-to-talk: ${String(error)}`, { source: "VOICE" })); }} onDictateChange={(enabled, key) => { void voiceDictateBind(enabled, key).catch((error: unknown) => pushFeedback("error", `Dictate key: ${String(error)}`, { source: "VOICE" })); }} onScreenReaderChange={setScreenReaderEnabled} onCompletionSoundChange={setCompletionSoundEnabled} onAgendaChange={setAgendaEnabled} pendingUpdate={pendingUpdate} onUpdateInstalled={() => setPendingUpdate(null)} /> : null}
    {diffView ? <div className="pa-modal-backdrop" role="presentation" onMouseDown={(event) => { if (event.target === event.currentTarget) setDiffView(null); }}>
      <section className="pa-diff-sheet" role="dialog" aria-modal="true" aria-label={`Git diff for ${diffView.name}`}>
        <header className="pa-diff-sheet-head">
          <span className="pa-diff-sheet-title">{diffView.name} · git diff</span>
          <button type="button" className="pa-diff-sheet-close" aria-label="Close diff" onClick={() => setDiffView(null)}>×</button>
        </header>
        {diffView.text ? (
          <pre className="pa-diff-sheet-body">{diffView.text}</pre>
        ) : (
          <p className="pa-diff-sheet-empty">No changes — the workspace is clean.</p>
        )}
      </section>
    </div> : null}
    {cardMenu ? <div className="pa-menu-backdrop" role="presentation" onMouseDown={() => setCardMenu(null)} onContextMenu={(event) => { event.preventDefault(); setCardMenu(null); }}>
      <div className="pa-card-menu" role="menu" aria-label={`${cardMenu.agent.name} actions`} style={{ left: Math.min(cardMenu.x, viewport.width - 180), top: Math.min(cardMenu.y, viewport.height - 190) }}>
        <button type="button" role="menuitem" onClick={() => { setCardMenu(null); void focusAgent(cardMenu.agent.id).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); }}>Focus</button>
        {cardMenu.agent.workspace ? <button type="button" role="menuitem" onClick={() => { setCardMenu(null); void revealWorkspace(cardMenu.agent.id).catch((error: unknown) => setFeedback(`ERROR  ·  ${String(error)}`)); }}>Reveal workspace</button> : null}
        {cardMenu.agent.provider !== "terminal" ? <button type="button" role="menuitem" onClick={() => { setCardMenu(null); exportCardTranscript(cardMenu.agent); }}>Export transcript…</button> : null}
        <button type="button" role="menuitem" onClick={() => { setCardMenu(null); restartAgent(cardMenu.agent.id); }}>Restart</button>
        <button type="button" role="menuitem" className="is-danger" onClick={() => { setCardMenu(null); closeAgent(cardMenu.agent.id); }}>Close</button>
      </div>
    </div> : null}
    <TitleBar />
  </div>;
}

export default App;
