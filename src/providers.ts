import {
  Braces,
  Gem,
  Sparkles,
  Terminal,
  Zap,
  type LucideIcon,
} from "lucide-react";

export type Accent = "mint" | "blue" | "amber" | "red" | "cyan";

export interface Provider {
  id: string;
  label: string;
  command: string;
  accent: Accent;
  icon: LucideIcon;
  blurb: string;
}

export const providers: Provider[] = [
  {
    id: "codex",
    label: "Codex",
    command: "codex",
    accent: "mint",
    icon: Braces,
    blurb: "codex session ready. describe a task to begin.",
  },
  {
    id: "claude",
    label: "Claude",
    command: "claude",
    accent: "blue",
    icon: Sparkles,
    blurb: "claude code started. awaiting instructions.",
  },
  {
    id: "gemini",
    label: "Gemini",
    command: "gemini",
    accent: "amber",
    icon: Gem,
    blurb: "gemini cli online. what are we building?",
  },
  {
    id: "grok",
    label: "Grok",
    command: "grok",
    accent: "red",
    icon: Zap,
    blurb: "grok ready. ask me anything.",
  },
  {
    id: "opencode",
    label: "OpenCode",
    command: "opencode",
    accent: "cyan",
    icon: Terminal,
    blurb: "opencode attached to workspace.",
  },
];

export const namePool = [
  "Chase",
  "Marshall",
  "Skye",
  "Rocky",
  "Zuma",
  "Rubble",
  "Everest",
  "Tracker",
];

export function getProvider(id: string): Provider {
  return providers.find((p) => p.id === id) ?? providers[0];
}
