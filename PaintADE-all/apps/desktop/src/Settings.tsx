import { useCallback, useEffect, useRef, useState } from "react";
import { open as openDialog } from "@tauri-apps/plugin-dialog";
import { getConfig, providerProbe, setConfig, voiceSpeak, voiceStatus, wallpaperImport, workspaceSnapshot } from "./pty";
import type { ProviderProbeRow } from "./pty";
import type { AgentCard } from "@paintade/protocol";
import { WALLPAPERS, resolveWallpaper } from "./wallpapers";

type Config = {
  confirmMode: string;
  agentPermissionMode: string;
  voiceInterfaceEnabled: boolean;
  acpEnabled: boolean;
  editorCardsEnabled: boolean;
  canvasNavigationEnabled: boolean;
  feedbackStripEnabled: boolean;
  ttsEngine: string;
  grokRealtimeVoice: string;
  grokRealtimeModel: string;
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
  ttsEngine: "off",
  grokRealtimeVoice: "eve",
  grokRealtimeModel: "grok-voice-latest",
  autoArrangeMode: "manual",
  scrim: 0.14,
  wallpaper: null,
};

type Page = "Overview" | "Connections" | "Voice" | "Agent rights" | "Workspace" | "Shortcuts" | "App safety" | "Activity";
const PAGES: Page[] = ["Overview", "Connections", "Voice", "Agent rights", "Workspace", "Shortcuts", "App safety", "Activity"];

// Swift SettingsPanel.SettingsCategory — same titles, order and grouping.
const PAGE_META: Record<Page, { icon: string; subtitle: string; group: string }> = {
  Overview: { icon: "▦", subtitle: "Your current mode, provider paths, and cost guidance.", group: "SETUP" },
  Connections: { icon: "⌘", subtitle: "Provider access and local credentials.", group: "SETUP" },
  Voice: { icon: "◖", subtitle: "Realtime Voice, speech output, and your pixel Buddy.", group: "SETUP" },
  "Agent rights": { icon: "◇", subtitle: "Permissions for new provider windows and peer work.", group: "WORKSPACE" },
  Workspace: { icon: "▱", subtitle: "Wallpaper, readability, and card arrangement.", group: "WORKSPACE" },
  Shortcuts: { icon: "⌨", subtitle: "Keyboard shortcuts and command-center access.", group: "APP" },
  "App safety": { icon: "⬡", subtitle: "PaintADE confirmations for risky actions.", group: "APP" },
  Activity: { icon: "▤", subtitle: "A read-only view of this workspace.", group: "APP" },
};

type Tone = "cyan" | "mint" | "amber" | "violet" | "blue";

type Props = {
  onClose: () => void;
  onFeedback: (text: string) => void;
  onWallpaperChange: (value: string | null) => void;
  onScrimChange: (value: number) => void;
  onFeedbackStripChange: (value: boolean) => void;
  onVoiceEnabledChange: (value: boolean) => void;
};

const PERMISSION_ROWS: { value: string; title: string; detail: string }[] = [
  { value: "normal", title: "Normal", detail: "Provider decides; safe default for new cards" },
  { value: "auto", title: "Auto", detail: "Provider auto-accept mode for new cards" },
  { value: "yolo", title: "CLI YOLO", detail: "Skip provider confirmations for new cards" },
];

const ARRANGE_ROWS: { value: string; title: string; detail: string }[] = [
  { value: "manual", title: "Manual", detail: "Keep positions" },
  { value: "newCards", title: "New cards", detail: "Place new cards only" },
  { value: "automatic", title: "Automatic", detail: "On open/close" },
];

const SCRIM_ROWS: { value: number; title: string; detail: string }[] = [
  { value: 0.08, title: "Light", detail: "More wallpaper visible" },
  { value: 0.14, title: "Balanced", detail: "A readable middle ground" },
  { value: 0.24, title: "Dim", detail: "More contrast behind cards" },
  { value: 0.34, title: "Dark", detail: "Maximum focus on the UI" },
];

// Swift SettingsPanel parity: three real modes. The legacy "never" file
// value is a bypass alias the host normalizes to "yolo" on load — it is
// never a distinct "decline" mode.
const CONFIRM_ROWS: { value: string; title: string; detail: string; destructive?: boolean }[] = [
  { value: "dangerous", title: "Standard", detail: "Confirm dangerous actions only" },
  { value: "always", title: "Strict", detail: "Ask before every provider task" },
  { value: "yolo", title: "YOLO", detail: "Skip confirmations entirely", destructive: true },
];

// Swift `GrokRealtimeVoice` allowed voices — the host validates the same set.
const GROK_VOICE_ROWS: { value: string; title: string; detail: string }[] = [
  { value: "eve", title: "Eve", detail: "Default Grok voice" },
  { value: "ara", title: "Ara", detail: "Warm alto" },
  { value: "leo", title: "Leo", detail: "Calm baritone" },
  { value: "rex", title: "Rex", detail: "Bright tenor" },
  { value: "sal", title: "Sal", detail: "Soft neutral" },
];

const TTS_ROWS: { value: string; title: string; detail: string }[] = [
  { value: "off", title: "Off", detail: "No spoken status output" },
  { value: "grok", title: "Grok TTS", detail: "xAI voices for status phrases such as “Pico needs your attention”" },
];

const SHORTCUTS: { key: string; title: string; detail: string }[] = [
  { key: "⌥ SPACE", title: "Command search", detail: "Search agents and actions" },
  { key: "⌘ ,", title: "Settings", detail: "Open this panel" },
  { key: "⌘ ↵", title: "Send raw text", detail: "Send the dock field to the active agent" },
  { key: "TAB", title: "Autocomplete", detail: "Accept the highlighted suggestion" },
  { key: "ESC", title: "Close overlay", detail: "Dismiss search, settings, and panels" },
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

export function Settings({ onClose, onFeedback, onWallpaperChange, onScrimChange, onFeedbackStripChange, onVoiceEnabledChange }: Props) {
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
  const [voice, setVoice] = useState<{ oauth: string; detail: string; realtime: boolean } | null>(null);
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
    if (page === "Overview" || page === "Connections") void providerProbe().then((list) => { if (alive) setProbes(list); }).catch(() => {});
    if (page === "Voice" || page === "Connections") void voiceStatus().then((status) => { if (alive) setVoice(status); }).catch(() => {});
    if (page === "Activity") {
      setActivity(undefined);
      void workspaceSnapshot()
        .then((snap) => { if (alive) setActivity({ agents: snap.agents, browsers: snap.browsers.length, persistenceOk: snap.persistence_ok }); })
        .catch(() => { if (alive) setActivity(null); });
    }
    return () => { alive = false; };
  }, [page]);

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
        if (key === "voiceInterfaceEnabled" && typeof value === "boolean") onVoiceEnabledChange(value);
        onFeedback("Settings saved.");
      })
      .catch((error: unknown) => onFeedback(`ERROR · ${String(error)}`));
  };

  // Swift: the settings panel is a floating, draggable surface.
  const onDragStart = useCallback((event: React.PointerEvent) => {
    if ((event.target as HTMLElement).closest("button, a, input, select, textarea")) return;
    if (event.button !== 0) return;
    const card = cardRef.current;
    if (!card) return;
    const rect = card.getBoundingClientRect();
    const base = offset ?? { x: 0, y: 0 };
    dragRef.current = { pointer: event.pointerId, startX: event.clientX, startY: event.clientY, baseX: base.x, baseY: base.y };
    (event.currentTarget as HTMLElement).setPointerCapture(event.pointerId);
    void rect;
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

  // Swift `statusSummary(for:)` — one tinted strip per page.
  const summary = (() => {
    switch (page) {
      case "Overview":
        return { icon: "▦", title: "Text only", detail: "Speech output: Off · Realtime: Disabled", tone: "cyan" as Tone };
      case "Connections": {
        if (probes.length === 0) return { icon: "✓", title: "Checking provider paths…", detail: "Provider CLIs are probed on demand", tone: "cyan" as Tone };
        const ok = installedCount > 0;
        return {
          icon: "✓",
          title: ok ? "Provider access ready" : "No provider CLI found",
          detail: `Cloud access is optional · ${installedCount}/${probes.length} provider CLIs on PATH`,
          tone: (ok ? "mint" : "amber") as Tone,
        };
      }
      case "Voice":
        return { icon: "◖", title: "Text only", detail: "Speech input: Off · Output: Off · Realtime: Disabled · Buddy off", tone: "cyan" as Tone };
      case "Agent rights": {
        const mode = config.agentPermissionMode;
        return {
          icon: "◇",
          title: `Agent rights: ${permissionTitle(mode)}`,
          detail: "Session-scoped · applies to new provider cards only",
          tone: (mode === "yolo" ? "amber" : "cyan") as Tone,
        };
      }
      case "Workspace":
        return {
          icon: "▱",
          title: "Workspace status",
          detail: `Wallpaper: ${wallpaperTitle(config.wallpaper)} · Dimming: ${scrimTitle(config.scrim)} · Layout: ${{ manual: "Manual", newCards: "New cards", automatic: "Automatic" }[config.autoArrangeMode] ?? config.autoArrangeMode}`,
          tone: "cyan" as Tone,
        };
      case "Shortcuts":
        return { icon: "⌨", title: "2 active shortcuts", detail: "Voice controls off · ⌥Space Search · ⌘, Settings", tone: "blue" as Tone };
      case "App safety":
        return {
          icon: "⬡",
          title: `App confirmations: ${confirmTitle(config.confirmMode)}`,
          detail: "PaintADE only · agent rights are configured separately",
          tone: (config.confirmMode === "yolo" ? "amber" : "mint") as Tone,
        };
      case "Activity":
        return { icon: "▤", title: "Read-only workspace view", detail: "Visible agents and research cards", tone: "cyan" as Tone };
    }
  })();

  const groups: { title: string; items: Page[] }[] = [];
  for (const item of PAGES) {
    const group = PAGE_META[item].group;
    if (groups[groups.length - 1]?.title === group) groups[groups.length - 1].items.push(item);
    else groups.push({ title: group, items: [item] });
  }

  const OptionRow = ({ title, detail, selected, destructive, onPick, disabled }: { title: string; detail?: string; selected: boolean; destructive?: boolean; disabled?: boolean; onPick: () => void }) => (
    <button
      type="button"
      className={`settings-option${selected ? " is-selected" : ""}${destructive ? " is-destructive" : ""}`}
      role="radio"
      aria-checked={selected}
      disabled={disabled}
      onClick={onPick}
    >
      <span className="settings-option-marker" aria-hidden="true">{selected ? "◉" : "○"}</span>
      <span className="settings-option-text"><strong>{title}</strong>{detail ? <small>{detail}</small> : null}</span>
    </button>
  );

  const InfoRow = ({ icon, tone: rowTone, title, detail }: { icon: string; tone?: Tone; title: string; detail: string }) => (
    <div className="settings-info-row">
      <span className={`settings-info-icon is-${rowTone ?? "cyan"}`} aria-hidden="true">{icon}</span>
      <span className="settings-info-text"><strong>{title}</strong><small>{detail}</small></span>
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
              {groups.map((group) => (
                <div className="settings-side-group" key={group.title}>
                  <span className="settings-side-label">{group.title}</span>
                  {group.items.map((item) => (
                    <button
                      type="button"
                      className={`settings-side-item${page === item ? " is-selected" : ""}`}
                      key={item}
                      onClick={() => setPage(item)}
                      aria-current={page === item ? "page" : undefined}
                    >
                      <span className="settings-side-icon" aria-hidden="true">{PAGE_META[item].icon}</span>
                      {item}
                    </button>
                  ))}
                </div>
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

            <div className={`settings-summary is-${summary.tone}`}>
              <span className="settings-summary-icon" aria-hidden="true">{summary.icon}</span>
              <span className="settings-summary-text"><strong>{summary.title}</strong><small>{summary.detail}</small></span>
            </div>

            <div className="settings-scroll" key={page}>
              {page === "Overview" ? (
                <>
                  <section className="settings-section">
                    <SectionLabel title="Current setup" subtitle="A quick read of what PaintADE will use right now" />
                    <div className="settings-metric-grid">
                      <div className="settings-metric"><span className="settings-info-icon is-cyan">⌘</span><strong>Interaction</strong><small>Text only · Buddy hidden</small></div>
                      <div className="settings-metric"><span className="settings-info-icon is-mint">◍</span><strong>Speech output</strong><small>Off · visual feedback only</small></div>
                      <div className="settings-metric"><span className={`settings-info-icon ${installedCount > 0 ? "is-mint" : "is-amber"}`}>✓</span><strong>Provider CLIs</strong><small>{probes.length === 0 ? "Checking…" : `${installedCount}/${probes.length} on PATH`}</small></div>
                      <div className="settings-metric"><span className="settings-info-icon is-cyan">▱</span><strong>Layout</strong><small>{ARRANGE_ROWS.find((row) => row.value === config.autoArrangeMode)?.title ?? config.autoArrangeMode} arrangement</small></div>
                    </div>
                    <div className="settings-pill-row">
                      <button type="button" className="settings-pill is-emphasis" onClick={() => setPage("Voice")}>Voice settings</button>
                      <button type="button" className="settings-pill" onClick={() => setPage("Connections")}>Connections</button>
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

                  <div className="settings-callout is-cyan"><span className="settings-callout-icon" aria-hidden="true">ⓘ</span><div><strong>About this port</strong><p>Realtime API-key voice is not connected in this desktop build. Voice and TTS stay off unless a later release adds their runtime.</p></div></div>
                </>
              ) : null}

              {page === "Connections" ? (
                <>
                  <section className="settings-section">
                    <SectionLabel title="Provider access" subtitle="Sign-in and tokens stay in each provider's own setup" />
                    <InfoRow icon="✓" tone={installedCount > 0 ? "mint" : "amber"} title="Provider CLIs" detail={probes.length === 0 ? "Checking provider paths…" : `${installedCount}/${probes.length} found on PATH — verified again when a card starts`} />
                    <InfoRow icon="◍" tone="violet" title="Grok sign-in" detail="Managed by the Grok CLI; PaintADE does not copy tokens." />
                    <OptionRow title="ACP adapter" detail="Provider-specific transport selection is still being verified. Standard PTY cards and the peer bridge remain active." selected={config.acpEnabled} disabled onPick={() => {}} />
                  </section>
                </>
              ) : null}

              {page === "Voice" ? (
                <>
                  <section className="settings-section">
                    <SectionLabel title="Grok sign-in" subtitle="PaintADE uses the Grok CLI OAuth session — no separate token is stored" />
                    <InfoRow
                      icon={voice?.oauth === "connected" ? "✓" : voice?.oauth === "expired" ? "↻" : "◍"}
                      tone={voice?.oauth === "connected" ? "mint" : voice ? "amber" : "violet"}
                      title={voice?.realtime ? "Realtime active" : "Grok OAuth"}
                      detail={voice ? voice.detail : "Checking the Grok session…"}
                    />
                    {voice && voice.oauth !== "connected" ? (
                      <p className="settings-footnote">Authorize once in the Grok CLI — PaintADE reads <code>~/.grok/auth.json</code> and refreshes it; expired sessions still recover via the refresh token.</p>
                    ) : null}
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="Interaction mode" subtitle="Voice is optional; the command field always remains available" />
                    <OptionRow title="Text only" detail="No microphone, no Realtime session. The mic button stays hidden." selected={!config.voiceInterfaceEnabled} onPick={() => update("voiceInterfaceEnabled", false)} />
                    <OptionRow title="Voice controls" detail="Mic button in the dock starts a Grok Realtime session that can assign tasks to agents." selected={config.voiceInterfaceEnabled} onPick={() => update("voiceInterfaceEnabled", true)} />
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="Speech output" subtitle="Standalone TTS speaks status phrases while Realtime is not running" />
                    {TTS_ROWS.map((row) => (
                      <OptionRow key={row.value} title={row.title} detail={row.detail} selected={config.ttsEngine === row.value} onPick={() => update("ttsEngine", row.value)} />
                    ))}
                    <button
                      type="button"
                      className="settings-pill"
                      disabled={config.ttsEngine !== "grok" || voice?.oauth !== "connected"}
                      title={config.ttsEngine !== "grok" ? "Pick the Grok TTS engine first" : voice?.oauth !== "connected" ? "Grok sign-in required" : "Play a short Grok TTS sample"}
                      onClick={() => { void voiceSpeak("PaintADE. The voice is ready.").catch((error: unknown) => onFeedback(String(error))); }}
                    >
                      Test voice
                    </button>
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="Grok voice" subtitle={`${config.grokRealtimeModel} · shared by Realtime and TTS`} />
                    {GROK_VOICE_ROWS.map((row) => (
                      <OptionRow key={row.value} title={row.title} detail={row.detail} selected={config.grokRealtimeVoice === row.value} onPick={() => update("grokRealtimeVoice", row.value)} />
                    ))}
                  </section>

                  <p className="settings-footnote">Realtime asks for microphone permission on first start. Voice commands that need safety confirmation still wait for your spoken or typed yes — the voice layer can never approve its own requests.</p>
                </>
              ) : null}

              {page === "Agent rights" ? (
                <>
                  <div className="settings-callout is-cyan"><span className="settings-callout-icon" aria-hidden="true">ⓘ</span><div><strong>New cards only</strong><p>This setting is captured when a provider card opens. Existing cards keep their current permission mode.</p></div></div>
                  <section className="settings-section">
                    <SectionLabel title="Agent rights" subtitle="Provider permissions for new cards" />
                    {PERMISSION_ROWS.map((row) => (
                      <OptionRow key={row.value} title={row.title} detail={row.detail} selected={config.agentPermissionMode === row.value} destructive={row.value === "yolo"} onPick={() => update("agentPermissionMode", row.value)} />
                    ))}
                  </section>
                </>
              ) : null}

              {page === "Workspace" ? (
                <>
                  <section className="settings-section">
                    <SectionLabel title="Wallpaper dimming" subtitle="Adjust how much the wallpaper recedes behind the UI" />
                    {SCRIM_ROWS.map((row) => (
                      <OptionRow key={row.value} title={row.title} detail={row.detail} selected={Math.abs(config.scrim - row.value) < 0.035} onPick={() => update("scrim", row.value)} />
                    ))}
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="Pixel wallpaper" subtitle="Choose a motif for the canvas" />
                    <div className="wallpaper-options" role="group" aria-label="Canvas wallpaper">
                      {WALLPAPERS.map((wallpaper) => (
                        <button
                          type="button"
                          key={wallpaper.id}
                          className={`wallpaper-option${config.wallpaper !== "none" && resolveWallpaper(config.wallpaper).id === wallpaper.id ? " is-selected" : ""}`}
                          style={{ backgroundImage: `linear-gradient(180deg, transparent 20%, rgba(4, 9, 17, .9)), url("${wallpaper.src}")` }}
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
                    <SectionLabel title="Card arrangement" subtitle="How new and existing agents are placed" />
                    {ARRANGE_ROWS.map((row) => (
                      <OptionRow key={row.value} title={row.title} detail={row.detail} selected={config.autoArrangeMode === row.value} onPick={() => update("autoArrangeMode", row.value)} />
                    ))}
                    <p className="settings-footnote">Arrange remains available from the command dock.</p>
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="Editor cards" subtitle="Session-only scratch documents" />
                    <OptionRow title="Session-only editor cards" detail="Editor documents are not restored after restart." selected={config.editorCardsEnabled} onPick={() => update("editorCardsEnabled", !config.editorCardsEnabled)} />
                  </section>

                  <section className="settings-section">
                    <SectionLabel title="Command feedback" subtitle="The status line and short history above the dock" />
                    <OptionRow title="Command feedback strip" detail="When off, commands still run — the dock just stops showing the status line." selected={config.feedbackStripEnabled} onPick={() => update("feedbackStripEnabled", !config.feedbackStripEnabled)} />
                  </section>
                </>
              ) : null}

              {page === "Shortcuts" ? (
                <section className="settings-section">
                  <SectionLabel title="Keyboard shortcuts" subtitle="Works even when an agent card is active" />
                  {SHORTCUTS.map((row) => (
                    <div className="settings-shortcut-row" key={row.key}>
                      <kbd>{row.key}</kbd>
                      <span className="settings-shortcut-text"><strong>{row.title}</strong><small>{row.detail}</small></span>
                    </div>
                  ))}
                  <p className="settings-footnote">Shortcuts are collected here intentionally. Cross-platform builds use Ctrl where ⌘ is unavailable.</p>
                </section>
              ) : null}

              {page === "App safety" ? (
                <>
                  <div className="settings-callout is-amber"><span className="settings-callout-icon" aria-hidden="true">ⓘ</span><div><strong>PaintADE confirmations only</strong><p>These confirmations are separate from provider permissions. Configure new-agent rights under Agent rights.</p></div></div>
                  <section className="settings-section">
                    <SectionLabel title="App confirmations" subtitle="For risky tasks and closing cards" />
                    {CONFIRM_ROWS.map((row) => (
                      <OptionRow key={row.value} title={row.title} detail={row.detail} selected={config.confirmMode === row.value} destructive={row.destructive} onPick={() => update("confirmMode", row.value)} />
                    ))}
                    <p className="settings-footnote">Gated actions share a single 20-second confirmation slot.</p>
                  </section>
                </>
              ) : null}

              {page === "Activity" ? (
                <section className="settings-section">
                  <SectionLabel title="Workspace status" subtitle="A read-only snapshot of the open workspace" />
                  <InfoRow
                    icon="◉"
                    tone={activity && !activity.persistenceOk ? "amber" : "cyan"}
                    title={activity === undefined ? "Loading…" : activity === null ? "Snapshot unavailable" : activity.persistenceOk ? "Persistence healthy" : "Persistence error"}
                    detail="PaintADE Desktop uses its own data folder and does not open the Swift app's database."
                  />
                  {activity ? (
                    <>
                      <InfoRow icon="◈" title="Agent cards" detail={activity.agents.length === 0 ? "No active agents" : `${activity.agents.length} visible in this workspace`} />
                      <InfoRow icon="▱" title="Research cards" detail={activity.browsers === 0 ? "No browser cards" : `${activity.browsers} browser card${activity.browsers === 1 ? "" : "s"}`} />
                    </>
                  ) : null}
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
