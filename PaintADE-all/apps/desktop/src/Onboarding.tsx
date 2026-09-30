import { useEffect, useMemo, useRef, useState } from "react";
import type { AgentCard, CommandResult, WorkspaceSnapshot } from "@paintade/protocol";
import { open as openDialog } from "@tauri-apps/plugin-dialog";
import {
  agentSpawn,
  createProject,
  getOnboardingState,
  openProject,
  providerProbe,
  selectProject,
  sendPeer,
  patchConfig,
  setOnboardingState,
  voiceStatus,
  type ProviderProbeRow,
} from "./pty";

const SAMPLE_TASK = "Inspect the current PaintADE workspace and name three important files.";
// A hung invoke must never wedge the panel: `busy` clears via `finally` and
// the step stays retryable. Generous bounds — spawns/deliveries legitimately
// take seconds while a provider TUI boots.
const INVOKE_TIMEOUT_MS = 30_000;
function withTimeout<T>(promise: Promise<T>, label: string): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`${label} timed out`)), INVOKE_TIMEOUT_MS);
    promise.then(
      (value) => { clearTimeout(timer); resolve(value); },
      (error) => { clearTimeout(timer); reject(error); },
    );
  });
}
const STEP_KEYS = ["welcome", "provider", "workspace", "permissions", "voice", "firstTask", "finish"] as const;
const STEP_TITLES = ["Orientation", "Provider", "Workspace", "Permissions", "Optional voice", "First task", "Ready"] as const;
type StepKey = (typeof STEP_KEYS)[number];
type VoiceChoice = "undecided" | "connect" | "later";
type PermissionMode = "normal" | "automatic" | "yolo";

const PERMISSION_MODES: { id: PermissionMode; button: string; menuTitle: string; detail: string }[] = [
  { id: "normal", button: "Normal", menuTitle: "Normal — the CLI asks when needed", detail: "Normal: Providers ask for their own actions." },
  { id: "automatic", button: "Auto", menuTitle: "Auto — when supported by the provider", detail: "Auto: PaintADE uses the documented automatic mode when supported by the provider." },
  { id: "yolo", button: "YOLO", menuTitle: "YOLO — skip provider confirmations", detail: "YOLO: Provider confirmations are skipped. This is intentionally riskier and can be changed later." },
];

type Props = {
  snapshot: WorkspaceSnapshot;
  onFinished: () => void;
  onFeedback: (text: string) => void;
  onConfirm: (question: { handle: string; text: string; target?: string | null; ttl_secs?: number }) => void;
};

function stepIndex(key: string): number {
  const index = STEP_KEYS.indexOf(key as StepKey);
  return index >= 0 ? index : 0;
}

function capabilityLabel(capability: string): string {
  switch (capability) {
    case "native-mcp": return "MCP + CLI";
    case "cli-fallback": return "CLI fallback";
    default: return "No peer channel";
  }
}

function agentState(agent: AgentCard | undefined): "created" | "ready" | "failed" | null {
  if (!agent) return null;
  if (agent.lifecycle === "AGENT · READY") return "ready";
  if (agent.lifecycle === "AGENT · ERROR") return "failed";
  return "created";
}

function InfoCard({ title, detail, warning }: { title: string; detail: string; warning?: boolean }) {
  return (
    <div className={`onboarding-status${warning ? " is-warning" : ""}`}>
      <span className="onboarding-status-title">{title}</span>
      <p className="onboarding-status-detail">{detail}</p>
    </div>
  );
}

export function Onboarding({ snapshot, onFinished, onFeedback, onConfirm }: Props) {
  const [step, setStep] = useState(0);
  const [providers, setProviders] = useState<ProviderProbeRow[]>([]);
  const [provider, setProvider] = useState<string | null>(null);
  const [permission, setPermission] = useState<PermissionMode>("normal");
  const [voiceChoice, setVoiceChoice] = useState<VoiceChoice>("undecided");
  const [voiceOauth, setVoiceOauth] = useState<"connected" | "other" | null>(null);
  const [agentID, setAgentID] = useState<string | null>(null);
  const [pendingAgent, setPendingAgent] = useState<{ id: string; name: string; provider: string } | null>(null);
  const [sampleMessageID, setSampleMessageID] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [yoloConfirm, setYoloConfirm] = useState(false);
  const [projectDraft, setProjectDraft] = useState("");
  const [newProjectOpen, setNewProjectOpen] = useState(false);

  useEffect(() => {
    let disposed = false;
    void getOnboardingState().catch(() => null).then((state) => {
      if (disposed) return;
      // Dev-only: `?onboarding=<step>` jumps to a step for visual preview.
      const preview = import.meta.env.DEV
        ? new URLSearchParams(window.location.search).get("onboarding")
        : null;
      if (preview) setStep(stepIndex(preview));
      if (!state) return;
      if (state.status === "inProgress" && typeof state.step === "string") setStep(stepIndex(state.step));
      if (typeof state.selectedProviderId === "string") setProvider(state.selectedProviderId);
      if (state.selectedPermissionMode === "automatic" || state.selectedPermissionMode === "yolo") setPermission(state.selectedPermissionMode);
      if (state.voiceChoice === "connect" || state.voiceChoice === "later") setVoiceChoice(state.voiceChoice);
      if (typeof state.agentId === "string") setAgentID(state.agentId);
      if (typeof state.sampleMessageId === "string") setSampleMessageID(state.sampleMessageId);
    });
    void providerProbe()
      .then((rows) => { if (!disposed) setProviders(rows); })
      .catch(() => undefined);
    return () => { disposed = true; };
  }, []);

  // Enable Voice stays gated on the Grok CLI session — re-check whenever the
  // voice step is shown so a CLI sign-in between steps is picked up.
  useEffect(() => {
    if (STEP_KEYS[step] !== "voice") return;
    let disposed = false;
    void voiceStatus()
      .then((status) => { if (!disposed) setVoiceOauth(status.oauth === "connected" ? "connected" : "other"); })
      .catch(() => { if (!disposed) setVoiceOauth("other"); });
    return () => { disposed = true; };
  }, [step]);

  const persistChain = useRef<Promise<unknown>>(Promise.resolve());
  const persist = (patch: { status?: string; step?: number; provider?: string | null; permission?: PermissionMode; voice?: VoiceChoice; agent?: string | null; sample?: string | null }) => {
    const nextStep = patch.step ?? step;
    const nextAgent = patch.agent !== undefined ? patch.agent : agentID;
    const write = persistChain.current.then(() => setOnboardingState({
      version: 2,
      status: patch.status ?? "inProgress",
      step: STEP_KEYS[nextStep],
      selectedProviderId: patch.provider !== undefined ? patch.provider : provider,
      selectedPermissionMode: patch.permission ?? permission,
      voiceChoice: patch.voice ?? voiceChoice,
      agentId: nextAgent,
      sampleMessageId: patch.sample !== undefined ? patch.sample : nextAgent ? sampleMessageID : null,
      updatedAt: Date.now() / 1000,
    })).catch(() => undefined);
    persistChain.current = write;
  };

  const selectedOption = useMemo(
    () => providers.find((row) => row.id === provider) ?? providers.find((row) => row.installed) ?? providers[0] ?? null,
    [providers, provider],
  );
  const selectedInstalled = selectedOption?.installed ?? false;
  const agent = useMemo<AgentCard | undefined>(
    () => snapshot.agents.find((card) => card.id === agentID)
      ?? (pendingAgent && pendingAgent.id === agentID ? {
        id: pendingAgent.id,
        name: pendingAgent.name,
        provider: pendingAgent.provider,
        capability: "cli-fallback",
        permission,
        lifecycle: "AGENT · STARTING",
        detail: "Preparing provider",
        task_status: "TASK · IDLE",
        task_detail: "No task assigned",
        workspace: snapshot.current_project_path,
        frame: { x: 0, y: 0, width: 0, height: 0 },
      } : undefined),
    [snapshot.agents, snapshot.current_project_path, agentID, pendingAgent, permission],
  );
  const launchState = agentState(agent);
  // A task row exists once `sendPeer` lands — even if the invoke timed out
  // after the host already recorded it — so a slow delivery can't wedge the
  // step or double-send on retry.
  const sampleSent = sampleMessageID !== null
    || (agent !== undefined && agent.task_status !== "TASK · IDLE" && agent.task_status !== "TASK · ERROR");
  const projectName = snapshot.projects.find((project) => project.id === snapshot.current_project)?.name ?? "(Default)";
  const projectFolder = snapshot.current_project_path?.split(/[\\/]/).filter(Boolean).pop() ?? "No project folder selected";

  const refreshProviders = () => {
    setError(null);
    void providerProbe()
      .then(setProviders)
      .catch((probeError: unknown) => setError(String(probeError)));
  };

  const startSelectedAgent = () => {
    if (!snapshot.persistence_ok) {
      setError("Local persistence is unavailable; the agent was not started.");
      return;
    }
    const option = selectedOption;
    if (!option || !option.installed) {
      setError("The selected CLI was not found.");
      return;
    }
    if (agent && launchState !== "failed") {
      setError(null);
      setStep(5);
      persist({ step: 5 });
      return;
    }
    setBusy(true);
    // The chosen permission mode must be on disk before the card launches.
    void persistChain.current
      .then(() => withTimeout(agentSpawn(option.id), "agent_spawn"))
      .then((card) => {
        setAgentID(card.id);
        setPendingAgent({ id: card.id, name: card.name, provider: card.provider });
        setSampleMessageID(null);
        setError(null);
        setStep(5);
        persist({ step: 5, agent: card.id, sample: null });
      })
      .catch(() => setError("The agent could not be started safely."))
      .finally(() => setBusy(false));
  };

  const sendExampleTask = () => {
    if (!agent) {
      setError("The agent is no longer open.");
      return;
    }
    if (launchState !== "ready") {
      setError("The provider is still starting. Wait until the agent is ready.");
      return;
    }
    setBusy(true);
    void withTimeout(sendPeer(agent.name, SAMPLE_TASK), "peer_send_user")
      .then((result: CommandResult) => {
        if (result.confirmation) {
          onConfirm(result.confirmation);
          return;
        }
        if (result.message_id) {
          setSampleMessageID(result.message_id);
          persist({ sample: result.message_id });
        }
        setError(null);
      })
      .catch(() => {
        setError("The example message could not be added to the peer inbox.");
      })
      .finally(() => setBusy(false));
  };

  const primary = () => {
    switch (STEP_KEYS[step]) {
      case "welcome":
      case "workspace":
      case "permissions": {
        setError(null);
        setStep(step + 1);
        persist({ step: step + 1 });
        return;
      }
      case "provider": {
        if (!selectedInstalled) {
          setError("Install a provider CLI first, or skip onboarding and open a terminal later.");
          return;
        }
        setError(null);
        setStep(2);
        persist({ step: 2, provider: selectedOption?.id ?? provider });
        return;
      }
      case "voice": {
        if (voiceChoice === "undecided") {
          setError("Choose Voice or Text only before starting the agent.");
          return;
        }
        startSelectedAgent();
        return;
      }
      case "firstTask": {
        if (sampleSent) {
          setError(null);
          setStep(6);
          persist({ step: 6 });
        } else if (launchState === "failed") {
          startSelectedAgent();
        } else {
          sendExampleTask();
        }
        return;
      }
      case "finish": {
        void setOnboardingState({
          version: 2,
          status: "completed",
          step: "finish",
          selectedProviderId: provider,
          selectedPermissionMode: permission,
          voiceChoice,
          agentId: agentID,
          sampleMessageId: sampleMessageID,
          updatedAt: Date.now() / 1000,
        }).catch(() => undefined).finally(onFinished);
      }
    }
  };

  const back = () => {
    if (step === 0) return;
    setError(null);
    setYoloConfirm(false);
    setStep(step - 1);
    persist({ step: step - 1 });
  };

  const skip = () => {
    void setOnboardingState({
      version: 2,
      status: "skipped",
      step: STEP_KEYS[step],
      selectedProviderId: provider,
      selectedPermissionMode: permission,
      voiceChoice,
      agentId: agentID,
      sampleMessageId: sampleMessageID,
      updatedAt: Date.now() / 1000,
    }).catch(() => undefined).finally(onFinished);
  };

  const pickPermission = (mode: PermissionMode) => {
    if (mode === permission) return;
    if (mode === "yolo" && !yoloConfirm) {
      setYoloConfirm(true);
      return;
    }
    setYoloConfirm(false);
    setPermission(mode);
    setError(null);
    persist({ permission: mode });
  };

  const pickVoice = (choice: VoiceChoice) => {
    setVoiceChoice(choice);
    setError(null);
    persist({ voice: choice });
    // The choice lands in AppConfig immediately — surviving a later Skip.
    void patchConfig({ voiceInterfaceEnabled: choice === "connect" })
      .catch(() => undefined);
  };

  const makeProject = () => {
    const name = projectDraft.trim();
    if (!name) return;
    setBusy(true);
    void createProject(name)
      .then((project) => selectProject(project.id))
      .then(() => {
        setProjectDraft("");
        setNewProjectOpen(false);
        setError(null);
        onFeedback("Project created and selected.");
      })
      .catch((projectError: unknown) => setError(String(projectError)))
      .finally(() => setBusy(false));
  };

  const pickProjectFolder = () => {
    setBusy(true);
    void openDialog({
      directory: true,
      multiple: false,
      title: "Choose a project folder — new agents start there.",
    })
      .then((picked) => (typeof picked === "string" ? openProject(picked) : null))
      .then((project) => {
        if (project) {
          setError(null);
          onFeedback("Project opened and selected.");
        }
      })
      .catch((projectError: unknown) => setError(String(projectError)))
      .finally(() => setBusy(false));
  };

  const primaryTitle = (() => {
    switch (STEP_KEYS[step]) {
      case "welcome": return "Get started";
      case "voice": return busy ? "Starting agent…" : "Start agent";
      case "firstTask":
        if (sampleSent) return "Go to workspace";
        if (launchState === "failed") return busy ? "Restarting agent…" : "Restart agent";
        return busy ? "Sending…" : "Send example task";
      case "finish": return "Open PaintADE";
      default: return "Next";
    }
  })();

  const primaryEnabled = (() => {
    if (busy) return false;
    switch (STEP_KEYS[step]) {
      case "provider":
      case "workspace": return selectedInstalled;
      case "voice": return voiceChoice !== "undecided";
      case "firstTask": return sampleSent || launchState === "ready" || launchState === "failed";
      default: return true;
    }
  })();

  const sampleStatusCard = agent && sampleSent ? (() => {
    const status = agent.task_status;
    const title = status === "TASK · DELIVERED" ? "Message delivered"
      : status === "TASK · IN PROGRESS" ? "Agent working"
      : status === "TASK · COMPLETE" ? "Example task complete"
      : status === "TASK · ERROR" ? "Delivery failed"
      : "Message queued";
    const detail = status === "TASK · DELIVERED" ? `${agent.name} picked up the message.`
      : status === "TASK · IN PROGRESS" ? `${agent.name} is processing the example task.`
      : status === "TASK · COMPLETE" ? "The agent reports a completed first run."
      : status === "TASK · ERROR" ? (agent.task_detail || "The message could not be completed.")
      : `The PeerMessage is waiting in ${agent.name}’s inbox.`;
    return <InfoCard title={title} detail={detail} warning={status === "TASK · ERROR"} />;
  })() : null;

  return (
    <div className="onboarding-backdrop" role="presentation">
      <section className="onboarding-card" role="dialog" aria-modal="true" aria-label="PaintADE first session">
        <header className="onboarding-header">
          <div className="onboarding-header-text">
            <span className="onboarding-title">PAINTADE&nbsp;&nbsp;//&nbsp;&nbsp;FIRST START</span>
            <span className="onboarding-subtitle">Shared workspace for your agents</span>
          </div>
          <button type="button" className="onboarding-close" onClick={skip} title="Continue onboarding later" aria-label="Later">×</button>
        </header>
        <div className="onboarding-progress">
          <span>STEP {step + 1} / {STEP_KEYS.length}</span>
          <strong>{STEP_TITLES[step].toUpperCase()}</strong>
        </div>
        <div className="onboarding-divider" aria-hidden="true" />
        <div className="onboarding-body">
          {STEP_KEYS[step] === "welcome" ? <>
            <h1>Welcome to PaintADE</h1>
            <p>PaintADE connects your local agents on one shared workspace. We will set up a first agent in a few steps and send a harmless example message through the normal peer channel.</p>
            <InfoCard title="What to expect" detail="Check provider  ·  choose workspace  ·  start agent  ·  track first peer message" />
            <p>Text-only work is the default. PaintADE has no subscription: provider usage follows the services you choose. Microphone access, cloud speech services, and Grok Voice are optional and are not requested automatically here.</p>
            {!snapshot.persistence_ok ? <InfoCard warning title="Note" detail="Local persistence is currently unavailable. Resolve this in the logs or Settings first." /> : null}
          </> : null}

          {STEP_KEYS[step] === "provider" ? <>
            <h1>Which agent should start?</h1>
            <p>PaintADE checks whether a local provider CLI is on the current PATH. It does not change provider configuration or require a PaintADE subscription.</p>
            <div className="onboarding-provider-list">
              {providers.map((row) => (
                <button
                  type="button"
                  key={row.id}
                  className={`onboarding-provider-row${row.id === selectedOption?.id ? " is-selected" : ""}`}
                  onClick={() => { setProvider(row.id); setError(null); persist({ provider: row.id }); }}
                  title={row.path ?? `Select ${row.label}`}
                >
                  <span className="onboarding-provider-name">{row.label}</span>
                  <span className={`onboarding-provider-detail${row.installed ? "" : " is-missing"}`}>
                    {row.installed ? "CLI found" : "CLI not on PATH"}&nbsp;&nbsp;·&nbsp;&nbsp;{capabilityLabel(row.capability)}
                  </span>
                  {row.id === selectedOption?.id ? <span className="onboarding-provider-check" aria-hidden="true">✓</span> : null}
                </button>
              ))}
            </div>
            <button type="button" className="onboarding-secondary is-small" onClick={refreshProviders}>Check providers again</button>
            {!providers.some((row) => row.installed) ? <InfoCard warning title="Note" detail="No provider CLI found. A provider CLI is required to start an agent. You can skip onboarding and install one later." /> : null}
          </> : null}

          {STEP_KEYS[step] === "workspace" ? <>
            <h1>Your workspace</h1>
            <p>New agents start in the active project folder. The default page is enough for a first test; you can create or open projects later.</p>
            <InfoCard title="Active" detail={`${projectName}  ·  ${projectFolder}`} />
            <div className="onboarding-row">
              <button type="button" className="onboarding-secondary" onClick={() => setNewProjectOpen((open) => !open)}>New project…</button>
              <button type="button" className="onboarding-secondary" onClick={pickProjectFolder} disabled={busy}>Open project…</button>
              {snapshot.projects.length > 0 ? (
                <select
                  className="onboarding-select"
                  value={snapshot.current_project ?? ""}
                  aria-label="Switch project"
                  onChange={(event) => {
                    if (!event.target.value) return;
                    void selectProject(event.target.value).catch((projectError: unknown) => setError(String(projectError)));
                  }}
                >
                  <option value="">Switch project…</option>
                  {snapshot.projects.map((project) => <option key={project.id} value={project.id}>{project.name}</option>)}
                </select>
              ) : null}
            </div>
            {newProjectOpen ? (
              <div className="onboarding-row">
                <input
                  className="onboarding-input"
                  value={projectDraft}
                  onChange={(event) => setProjectDraft(event.target.value)}
                  onKeyDown={(event) => { if (event.key === "Enter") makeProject(); }}
                  placeholder="Project name"
                  aria-label="Project name"
                />
                <button type="button" className="onboarding-secondary" onClick={makeProject} disabled={busy || !projectDraft.trim()}>Create</button>
              </div>
            ) : null}
            <p>The selected folder is only the working context. Credentials stay in local configuration or the designated OAuth store.</p>
          </> : null}

          {STEP_KEYS[step] === "permissions" ? <>
            <h1>How much may the agent decide on its own?</h1>
            <p>This setting applies only to newly started agents. PaintADE does not change provider configuration; the choice is passed as a startup argument to the CLI.</p>
            <div className="onboarding-row">
              {PERMISSION_MODES.map((mode) => (
                <button
                  type="button"
                  key={mode.id}
                  className={`onboarding-secondary${mode.id === permission ? " is-primary" : ""}`}
                  title={mode.menuTitle}
                  onClick={() => pickPermission(mode.id)}
                >
                  {mode.id === permission ? `✓ ${mode.button}` : mode.button}
                </button>
              ))}
            </div>
            {yoloConfirm ? (
              <div className="onboarding-status is-warning">
                <span className="onboarding-status-title">Enable CLI YOLO for new windows?</span>
                <p className="onboarding-status-detail">New agents will skip provider confirmations. Codex also starts without a sandbox. This mode applies only to new windows and does not change provider configuration.</p>
                <div className="onboarding-row">
                  <button type="button" className="onboarding-secondary is-small" onClick={() => pickPermission("yolo")}>Enable CLI YOLO</button>
                  <button type="button" className="onboarding-secondary is-small" onClick={() => setYoloConfirm(false)}>Cancel</button>
                </div>
              </div>
            ) : null}
            <InfoCard title={`Current: ${PERMISSION_MODES.find((mode) => mode.id === permission)?.menuTitle ?? permission}`} detail={PERMISSION_MODES.find((mode) => mode.id === permission)?.detail ?? ""} />
            <p>We recommend Normal for the first start.</p>
          </> : null}

          {STEP_KEYS[step] === "voice" ? <>
            <h1>Choose your interaction mode</h1>
            <p>Text only keeps the microphone and voice controls off. Enable Voice for Grok Realtime speech and spoken status updates. No microphone permission is requested until you use Voice.</p>
            <InfoCard title="Voice" detail={voiceOauth === "connected" ? "Grok sign-in found — Realtime voice and spoken status updates are ready." : "Voice needs the Grok CLI sign-in first — run `grok` once and authorize. Text only stays on meanwhile."} />
            <div className="onboarding-row">
              <button type="button" className={`onboarding-secondary${voiceChoice === "connect" ? " is-primary" : ""}`} disabled={voiceOauth !== "connected"} title={voiceOauth === "connected" ? "Enable Grok Realtime voice" : "Sign in to the Grok CLI first (run `grok` once)"} onClick={() => pickVoice("connect")}>{voiceChoice === "connect" ? "✓ Voice" : "Enable Voice"}</button>
              <button type="button" className={`onboarding-secondary${voiceChoice === "later" ? " is-primary" : ""}`} onClick={() => pickVoice("later")}>{voiceChoice === "later" ? "✓ Text only" : "Text only"}</button>
            </div>
            {voiceChoice === "connect" ? <p>Voice controls are on. Manage Grok voice and TTS under Settings → Voice.</p> : null}
            {voiceChoice === "later" ? <p>Text only is active. You can enable Voice later under Settings → Voice.</p> : null}
          </> : null}

          {STEP_KEYS[step] === "firstTask" ? <>
            <h1>The first peer task</h1>
            {agent ? <>
              <p>Your agent {agent.name} is now open as a real PaintADE card. The status below separates startup readiness from message delivery.</p>
              <InfoCard
                title={launchState === "ready" ? "Agent ready" : launchState === "failed" ? "Failed" : "Starting"}
                detail={launchState === "failed" ? (agent.detail || "The provider could not be started.") : `Provider: ${agent.detail || agent.lifecycle}`}
                warning={launchState === "failed"}
              />
              {sampleSent ? <>
                {sampleStatusCard}
                <p>The message remains a normal, addressable PeerMessage. The Command dock history stays session-only.</p>
              </> : <p>Send a small example task. PaintADE then shows separately whether it was queued, delivered, processed, or completed.</p>}
            </> : <InfoCard warning title="Note" detail="The agent is no longer open. Go back one step and start it again." />}
          </> : null}

          {STEP_KEYS[step] === "finish" ? <>
            <h1>Your workspace is ready</h1>
            <p>You can now open more agents and browser cards, switch projects, or follow the first peer exchange in the Command dock.</p>
            <InfoCard title="Tip" detail="⌥Space opens search · use the dock below to write directly to an agent" />
          </> : null}

          {error ? <InfoCard warning title="Note" detail={error} /> : null}
        </div>
        <footer className="onboarding-footer">
          <button type="button" className="onboarding-secondary" onClick={skip}>Later</button>
          {step > 0 ? <button type="button" className="onboarding-secondary" onClick={back}>Back</button> : null}
          <span className="onboarding-footer-spacer" />
          <button type="button" className="onboarding-primary" disabled={!primaryEnabled} onClick={primary}>{primaryTitle}</button>
        </footer>
      </section>
    </div>
  );
}
