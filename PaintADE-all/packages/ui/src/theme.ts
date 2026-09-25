/** Callsigns from Theme.swift `namePool`. Display names only. */
export const NAME_POOL = [
  "Piko",
  "Keno",
  "Tavi",
  "Rumi",
  "Zeno",
  "Nemi",
  "Lumo",
  "Bimo",
  "Arlo",
  "Nova",
  "Cleo",
  "Otis",
  "Piper",
  "Atlas",
  "Rowan",
  "Vega",
  "Pixel",
  "Sable",
  "Echo",
  "Hazel",
  "Jasper",
  "Willow",
  "Clover",
  "Indigo",
] as const;

export type Callsign = (typeof NAME_POOL)[number];

export const ACCENT = {
  mint: "#79b08c",
  blue: "#6f9fc7",
  amber: "#c9a35c",
  red: "#b36262",
  cyan: "#6fb3c7",
  purple: "#a882c7",
  slate: "#8a93a3",
  teal: "#4fae96",
} as const;

export type AccentName = keyof typeof ACCENT;

export const PROVIDER_ACCENT: Record<string, string> = {
  codex: ACCENT.mint,
  claude: ACCENT.blue,
  gemini: ACCENT.amber,
  grok: ACCENT.red,
  qwen: ACCENT.purple,
  opencode: ACCENT.cyan,
  devin: ACCENT.teal,
  terminal: ACCENT.slate,
};

export type Capability = "native-mcp" | "cli-fallback" | "unavailable";
export type PermissionMode = "normal" | "auto" | "yolo";

export const MIN_CARD_SIZE = { width: 380, height: 260 } as const;

export type WorldFrame = {
  x: number;
  y: number;
  width: number;
  height: number;
};

export function formatStatusLine(parts: readonly string[]): string {
  return parts.join("  ·  ");
}
