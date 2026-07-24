import {
  Activity,
  Bot,
  ChevronDown,
  Circle,
  Columns3,
  Command,
  Grid3X3,
  Mic,
  PanelLeft,
  Play,
  Plus,
  Search,
  Settings,
  ShieldCheck,
  Terminal,
  Volume2,
} from "lucide-react";

type AgentStatus = "running" | "waiting" | "done" | "error";
type LayoutMode = "focus" | "split" | "grid";

interface AgentSession {
  id: string;
  name: string;
  provider: string;
  status: AgentStatus;
  task: string;
  workspace: string;
  tokens: string;
  accent: string;
  output: string[];
}

const agents: AgentSession[] = [
  {
    id: "chase",
    name: "Chase",
    provider: "Codex",
    status: "running",
    task: "Scaffold desktop shell",
    workspace: "PaintADE",
    tokens: "18.2k",
    accent: "mint",
    output: [
      "Reading product spec and architecture notes...",
      "Planning first workspace frame: sidebar, terminal surface, voice dock.",
      "Ready to hand off PTY runtime after shell skeleton lands.",
    ],
  },
  {
    id: "marshall",
    name: "Marshall",
    provider: "Claude",
    status: "waiting",
    task: "Review voice intent model",
    workspace: "PaintADE",
    tokens: "9.7k",
    accent: "blue",
    output: [
      "Awaiting task details.",
      "Suggested confirmation model: parse, preview, execute, speak.",
    ],
  },
  {
    id: "skye",
    name: "Skye",
    provider: "Gemini",
    status: "done",
    task: "Collect CLI profiles",
    workspace: "Research",
    tokens: "6.4k",
    accent: "amber",
    output: [
      "Codex, Claude, Gemini, Grok, and OpenCode profiles listed.",
      "Next: map launch commands and auth requirements.",
    ],
  },
];

const statusLabels: Record<AgentStatus, string> = {
  running: "running",
  waiting: "waiting",
  done: "done",
  error: "error",
};

export function App() {
  const activeAgent = agents[0];
  const layoutMode: LayoutMode = "focus";

  return (
    <div className="app-shell">
      <aside className="sidebar" aria-label="Agent navigation">
        <div className="brand-row">
          <div className="brand-mark" aria-hidden="true">
            <Bot size={19} />
          </div>
          <div>
            <p className="eyebrow">PaintADE</p>
            <h1>Agent Desktop</h1>
          </div>
        </div>

        <button className="new-agent-button" type="button">
          <Plus size={17} />
          New agent
        </button>

        <div className="sidebar-section">
          <div className="section-header">
            <span>Desktops</span>
            <ChevronDown size={15} />
          </div>
          <button className="desktop-pill active" type="button">
            <Circle size={8} fill="currentColor" />
            PaintADE
          </button>
          <button className="desktop-pill" type="button">
            <Circle size={8} />
            Research
          </button>
          <button className="desktop-pill" type="button">
            <Circle size={8} />
            Review
          </button>
        </div>

        <div className="sidebar-section agents-section">
          <div className="section-header">
            <span>Agents</span>
            <span className="count-label">3 live</span>
          </div>
          <div className="agent-list">
            {agents.map((agent) => (
              <button
                className={`agent-row ${agent.id === activeAgent.id ? "selected" : ""}`}
                key={agent.id}
                type="button"
              >
                <span className={`agent-dot ${agent.accent}`} />
                <span className="agent-copy">
                  <strong>{agent.name}</strong>
                  <span>
                    {agent.provider} · {statusLabels[agent.status]}
                  </span>
                </span>
              </button>
            ))}
          </div>
        </div>

        <div className="safety-panel">
          <ShieldCheck size={17} />
          <div>
            <strong>Safety confirmations</strong>
            <span>Required for destructive voice actions</span>
          </div>
        </div>
      </aside>

      <main className="workspace">
        <header className="topbar">
          <div className="search-box">
            <Search size={17} />
            <span>Search agents, tasks, projects</span>
          </div>
          <div className="layout-controls" aria-label="Layout controls">
            <button className={layoutMode === "focus" ? "active" : ""} type="button" title="Focus layout">
              <PanelLeft size={17} />
            </button>
            <button type="button" title="Split layout">
              <Columns3 size={17} />
            </button>
            <button type="button" title="Grid layout">
              <Grid3X3 size={17} />
            </button>
          </div>
          <button className="icon-button" type="button" title="Settings">
            <Settings size={17} />
          </button>
        </header>

        <section className="command-strip" aria-label="Voice command status">
          <div className="voice-orb">
            <Mic size={20} />
          </div>
          <div className="voice-copy">
            <p>Push-to-talk ready</p>
            <strong>Try: "Tell Chase to plan the terminal runtime."</strong>
          </div>
          <button className="speak-button" type="button">
            <Volume2 size={17} />
            Speak reply
          </button>
        </section>

        <section className="workspace-grid">
          <article className="agent-terminal primary-terminal">
            <div className="terminal-header">
              <div>
                <p className="eyebrow">{activeAgent.provider} agent</p>
                <h2>{activeAgent.name}</h2>
              </div>
              <div className="terminal-actions">
                <span className={`status-chip ${activeAgent.status}`}>
                  <Activity size={14} />
                  {statusLabels[activeAgent.status]}
                </span>
                <button type="button" title="Run command">
                  <Play size={16} />
                </button>
              </div>
            </div>

            <div className="terminal-body" role="log" aria-label={`${activeAgent.name} terminal preview`}>
              <p className="prompt-line">
                <span>$</span> codex --workspace /Users/lennox/Documents/PaintADE
              </p>
              {activeAgent.output.map((line) => (
                <p key={line}>{line}</p>
              ))}
              <p className="thinking-line">K3 thinking: high · {activeAgent.tokens} tokens · context 4%</p>
            </div>
          </article>

          <aside className="inspector" aria-label="Session inspector">
            <div className="inspector-block">
              <p className="eyebrow">Current task</p>
              <h3>{activeAgent.task}</h3>
              <span>{activeAgent.workspace}</span>
            </div>

            <div className="inspector-block">
              <p className="eyebrow">Voice intent preview</p>
              <div className="intent-preview">
                <Command size={16} />
                <code>send_task(target: "Chase")</code>
              </div>
            </div>

            <div className="inspector-block">
              <p className="eyebrow">Other agents</p>
              <div className="mini-terminal-stack">
                {agents.slice(1).map((agent) => (
                  <div className="mini-terminal" key={agent.id}>
                    <div>
                      <strong>{agent.name}</strong>
                      <span>{agent.task}</span>
                    </div>
                    <span className={`agent-dot ${agent.accent}`} />
                  </div>
                ))}
              </div>
            </div>
          </aside>
        </section>

        <footer className="statusbar">
          <span>
            <Terminal size={15} />
            3 agents · 1 running · 1 waiting · 1 done
          </span>
          <span>main · PaintADE</span>
          <span>Voice: local STT pending</span>
        </footer>
      </main>
    </div>
  );
}

