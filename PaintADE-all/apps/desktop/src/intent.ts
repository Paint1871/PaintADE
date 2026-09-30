import { NAME_POOL } from "@paintade/ui";

/// IntentParser.swift parity for the command dock — an English+German
/// keyword/heuristic parser for agent commands. It handles polite wrappers,
/// recipients anywhere in the sentence, and fuzzy name matching including
/// Kölner phonetics ("Ski" → Skye). It is deliberately not full NLU — input it
/// cannot resolve deterministically falls through to the typed fallback.
///
/// `knownNames` are the names of the currently open cards (agents and
/// browser titles); they are matched in addition to the built-in name pool,
/// so custom-named agents understand commands too.

export type DockProvider = { id: string; label: string; command: string };

/// The provider ids/labels the dock can launch — Theme.swift `providers`.
export const PROVIDERS: DockProvider[] = [
  { id: "codex", label: "Codex", command: "codex" },
  { id: "claude", label: "Claude", command: "claude" },
  { id: "gemini", label: "Gemini", command: "gemini" },
  { id: "grok", label: "Grok", command: "grok" },
  { id: "qwen", label: "Qwen", command: "qwen" },
  { id: "opencode", label: "OpenCode", command: "opencode" },
  { id: "devin", label: "Devin", command: "devin" },
];

export const PLAIN_TERMINAL_ID = "terminal";

/// ProviderShortcut terminalAliases parity — a bare alias opens a plain shell.
const TERMINAL_ALIASES = new Set(["terminal", "shell", "konsole", "term", "zsh", "bash"]);

/// Names from older PaintADE sessions stay parseable (Theme.swift
/// `legacyNamePool`); they are never selected for new agents.
const LEGACY_NAME_POOL = ["Chase", "Marshall", "Skye", "Rocky", "Zuma", "Rubble", "Everest", "Tracker"];
const RECOGNIZED_NAME_POOL: string[] = [...NAME_POOL, ...LEGACY_NAME_POOL];

export type DockIntent =
  | { kind: "send"; name: string; text: string }
  /// "Tell them to …" — address the most recently focused/open agent.
  | { kind: "sendFocused"; text: string }
  /// `task` carries an optional first assignment ("codex: fix the tests",
  /// "open grok named Rex: review the diff") — the peer spawn contract
  /// accepts it and safety-gates it like any user send. `worktree` runs
  /// the agent in an isolated git worktree (`wt: codex: fix the tests`).
  | { kind: "open"; provider: string | null; name: string | null; task: string | null; worktree?: boolean }
  | { kind: "openBrowser" }
  /// Reveal an agent's workspace folder in the system file manager.
  | { kind: "reveal"; name: string }
  /// Open an editor card — `path` is a workspace-relative file or `null`
  /// for an untitled session-only card.
  | { kind: "openEditor"; path: string | null }
  /// "remember: …" — write a user-authored shared-memory entry agents can
  /// read back through `paintade_memory_read`.
  | { kind: "remember"; key: string; value: string }
  | { kind: "focus"; name: string }
  | { kind: "close"; name: string }
  | { kind: "showAll" }
  | { kind: "arrange" }
  /// "clean worktrees" / "wt: clean" — prune stale managed checkouts.
  /// The host-side prune is fail-closed (dirty checkouts, open cards and
  /// unmerged branches are kept), so no confirmation slot is needed.
  | { kind: "pruneWorktrees" }
  /// "merge worktree keno" / "wt: merge keno" — land `paintade/<slug>` on
  /// the project checkout. `slug` null lets the host pick the only
  /// candidate; a conflict aborts with the tree restored.
  | { kind: "mergeWorktree"; slug: string | null }
  /// `all: <body>` / `broadcast: <body>` — fan the same user task out to
  /// every open provider card under one shared confirmation slot.
  | { kind: "sendAll"; text: string }
  /// "restart keno" — respawn the card's provider in the same workspace
  /// (the error-card dead-end otherwise forces a manual respawn).
  | { kind: "restart"; name: string }
  /// "rename keno to foxtrot" — display-name change on a live card.
  | { kind: "rename"; name: string; newName: string }
  /// "export keno" — write the card's ANSI-stripped scrollback to a file.
  | { kind: "export"; name: string }
  /// A negation before the task content cancels the command.
  | { kind: "cancelled" };

// MARK: - Word lists (IntentParser.swift)

/// Send-task triggers include common English commands plus the German verb
/// families retained as input aliases. Deliberately EXCLUDES declarative
/// forms like "gibt"/"gab" (a status question is not a task).
const SEND_TRIGGERS = new Set([
  // sagen
  "sag", "sage", "sagt", "sagen", "sagst", "sagte", "sagten", "gesagt",
  // schicken
  "schick", "schicke", "schickst", "schickt", "schicken", "schickte", "geschickt",
  // geben (incl. the "die Aufgabe geben" construction)
  "gib", "gebe", "gebt", "geben",
  // tippen / reintippen / eintippen
  "tipp", "tippe", "tippst", "tippt", "tippen", "tippte", "getippt",
  "reintippen", "eintippen", "lostippen",
  // English — "give"/"have" extend the Swift list for typed parity with
  // "gib"/"lass" phrasings ("give Pico the task to …", "have Pico check …").
  "ask", "tell", "send", "give", "have",
]);

const OPEN_TRIGGERS = new Set([
  "öffne", "offne", "open", "launch", "starte", "start", "erstelle", "create", "neuer", "neue", "new",
  // "spawn" is what agents and the MCP tool call it — users say it too,
  // in English and Germanized ("spawne einen Codex-Agent").
  "spawn", "spawne", "spawnen", "spawnt",
]);
/// Infinitives from questions and polite forms ("kannst du einen Codex-Agent
/// starten?"). Weak: "den Server starten" is task prose, so these only open
/// a card when the spec also names a provider, an agent noun or a name.
const WEAK_OPEN_TRIGGERS = new Set([
  "starten", "öffnen", "oeffnen", "offnen", "erstellen", "aufmachen", "launchen",
]);
const AGENT_NOUNS = new Set(["agent", "agenten", "agents", "subagent", "subagenten", "subagents"]);
/// Where a spoken spawn request turns into its first task when there is no
/// colon: "… und gib ihm (dann) die Aufgabe, X", "… mit der Aufgabe X",
/// "…, der X" (relative clause), "… that/which/who X", "… to X". The task
/// side goes through `cleanTask`, which drops the "die Aufgabe," scaffold.
const SPAWN_TASK_MARKERS: RegExp[] = [
  /\s*,?\s*\b(?:und|and)\s+(?:gib|gebe|give)\s+(?:ihm|ihr|it|him|her)\s+(?:dann\s+|then\s+)?/iu,
  /\s*,?\s*\b(?:und|and)\s+(?:sag|sage|tell)\s+(?:ihm|ihr|it|him|her)\s+(?:dann\s+|then\s+)?/iu,
  /\s*,?\s*\b(?:mit\s+der\s+aufgabe|mit\s+dem\s+auftrag|with\s+the\s+task)\b[\s,:]*/iu,
  /\s*,\s*(?:der|die|das|welcher|welche|welches)\s+/iu,
  /\s+(?:that|which|who)\s+/iu,
  /\s+to\s+/iu,
];

/// Split a colon-less spawn utterance into spec and task at the first task
/// marker. Returns null when no marker is present.
function splitSpawnTask(original: string): { spec: string; task: string } | null {
  let best: { index: number; end: number } | null = null;
  for (const marker of SPAWN_TASK_MARKERS) {
    const match = marker.exec(original);
    if (match && (best === null || match.index < best.index)) {
      best = { index: match.index, end: match.index + match[0].length };
    }
  }
  if (!best) return null;
  return { spec: original.slice(0, best.index), task: original.slice(best.end) };
}
/// Exact spoken/typed variants only — the browser is a canvas card, not a
/// provider, so it must never fall through to the default-provider path.
const BROWSER_WORDS = new Set(["browser", "webbrowser", "browzer", "brower"]);
const CLOSE_TRIGGERS = new Set([
  "schließe", "schliesse", "close", "beende", "beenden", "stoppe", "stop", "kill",
]);
const FOCUS_TRIGGERS = new Set([
  "fokussiere", "fokus", "focus", "select", "vorne", "front", "bring", "bringe",
  "wechsle", "wechsel", "switch", "zeig", "show", "vordergrund",
  "hol", "hole", "holen", "ran", "her", "herholen",
]);
/// Dock addition: the arrange verb is an app command in the port (Swift
/// exposes it as a menu/shortcut), so it needs its own trigger family.
const ARRANGE_TRIGGERS = new Set([
  "arrange", "arrangiere", "arrangieren", "anordnen", "ordne", "ordnen", "neuordnen", "tile", "kacheln",
]);

/// Folder/workspace nouns that disambiguate "open Keno folder" (reveal the
/// workspace) from "open Keno" (spawn a card named Keno).
const FOLDER_WORDS = new Set([
  "folder", "ordner", "verzeichnis", "directory", "workspace", "arbeitsordner",
  "finder", "dateimanager", "files", "dateien",
]);
const REVEAL_TRIGGERS = new Set([
  "reveal", "show", "zeig", "zeige", "open", "öffne", "offne",
]);
const EDITOR_TRIGGERS = new Set(["edit", "editor", "editiere", "bearbeite", "bearbeiten"]);
const REMEMBER_TRIGGERS = new Set(["remember", "merke", "merk", "notiere"]);

/// ProviderShortcut parity — typed only, exact match on the whole input.
/// A bare provider word ("codex", "gemini", "shell") opens its card.
export function resolveProviderShortcut(rawText: string): string | null {
  const t = rawText.trim().toLowerCase();
  if (!t) return null;
  if (TERMINAL_ALIASES.has(t)) return PLAIN_TERMINAL_ID;
  return PROVIDERS.find((p) => p.id === t || p.label.toLowerCase() === t || p.command === t)?.id ?? null;
}

/// Provider id aliases for the keyword parser (whole words, lowercase) —
/// SpeechVocabulary.providerWordAliases.
const PROVIDER_WORD_ALIASES: Record<string, string> = {
  quen: "qwen",
  kwen: "qwen",
  gwen: "qwen",
  quinn: "qwen",
  chwen: "qwen",
  kodex: "codex",
  claud: "claude",
  gemeni: "gemini",
  jemini: "gemini",
  groc: "grok",
  groke: "grok",
};

/// Command/filler words that must never be mistaken for an agent name.
const STOP_WORDS = new Set([
  // focus/window
  "fokussiere", "fokus", "focus", "bring", "bringe", "vorne", "front", "wechsle", "wechsel",
  "switch", "select", "vordergrund", "hintergrund", "hol", "hole", "holen", "ran", "her", "herholen",
  // close
  "schließe", "schliesse", "close", "beende", "beenden", "stoppe", "stop", "kill",
  // open
  "öffne", "offne", "open", "launch", "starte", "start", "erstelle", "create", "neuer", "neue", "new",
  "spawn", "spawne", "spawnen", "spawnt", "starten", "öffnen", "oeffnen", "offnen", "erstellen",
  "aufmachen", "launchen", "subagent", "subagenten", "subagents",
  // send — all trigger forms
  "sag", "sage", "sagt", "sagen", "sagst", "sagte", "sagten", "gesagt",
  "schick", "schicke", "schickst", "schickt", "schicken", "schickte", "geschickt",
  "gib", "gebe", "gebt", "geben",
  "tipp", "tippe", "tippst", "tippt", "tippen", "tippte", "getippt",
  "reintippen", "eintippen", "lostippen", "rein", "ein", "los",
  "ask", "tell", "send", "give", "have",
  // arrange
  "arrange", "arrangiere", "arrangieren", "anordnen", "ordne", "ordnen", "neuordnen", "tile", "kacheln",
  // restart / rename / export
  "restart", "neustart", "reboot",
  "rename", "nenne", "nenn", "umbenenne", "umbenennen",
  "export", "exportiere", "transcript", "transkript",
  // reveal / editor / remember
  "reveal", "folder", "ordner", "verzeichnis", "directory", "workspace", "arbeitsordner",
  "finder", "dateimanager", "files", "dateien",
  "edit", "editor", "editiere", "bearbeite", "bearbeiten",
  "remember", "merke", "merk", "notiere",
  // status / showAll
  "zeig", "zeige", "show", "alle", "all", "agenten", "agents", "agent", "status",
  "working", "done", "complete", "completed", "macht", "doing", "fertig", "what", "which", "who", "are", "is", "does", "how", "was", "wer", "ist", "wie", "soll", "sollte", "sollten",
  "tut", "tun", "arbeitet", "woran", "beschäftigt", "fortschritt",
  "fenster", "windows", "karten", "cards",
  // articles, prepositions, conjunctions
  "er", "to", "that", "should", "could", "would", "dass", "daß", "nach", "in", "on", "from", "with", "for", "von", "of", "bei", "über", "für",
  "den", "die", "das", "dem", "der", "des", "the", "ein", "einen", "eine", "a", "an",
  "auf", "zu", "und", "oder", "im", "am", "vorm",
  // name keys
  "namens", "named", "genannt", "called", "als", "as",
  // politeness / wrappers
  "bitte", "please", "running", "open", "here", "you", "your", "can", "do", "it", "they", "läuft", "laeuft", "gerade", "mal", "mir", "me", "my",
  "zum", "zur", "kannst", "kann", "könntest", "könnte", "würde", "würden", "würdest",
  "du", "dich", "dir", "uns", "einmal", "eben", "halt", "einfach", "doch", "ruhig",
  "zwar", "nämlich", "schnell", "kurz",
  // pronouns
  "ihm", "ihn", "ihr", "sie", "him", "her", "them", "it", "they",
  // fillers
  "hey", "ok", "okay",
]);

/// Dock-command nouns and verbs that must never fuzzy-match an agent name,
/// so they sit in STOP_WORDS — but unlike pure function words they ARE
/// task content: "focus Keno: reveal the folder" must not collapse to an
/// empty task just because every word heads a command.
const COMMAND_WORDS = new Set([
  "reveal", "folder", "ordner", "verzeichnis", "directory", "workspace", "arbeitsordner",
  "finder", "dateimanager", "files", "dateien",
  "edit", "editor", "editiere", "bearbeite", "bearbeiten",
  "remember", "merke", "merk", "notiere",
]);

/// Fillers that may surround a bare-name invocation ("Sky bitte", "hey Marshall").
const BARE_NAME_FILLERS = new Set([
  "bitte", "please", "mal", "hey", "ok", "okay", "hi", "hallo", "hello", "jo", "yo", "ähm", "hmm",
]);

/// Pronouns that refer to the focused agent instead of naming one.
const PRONOUNS = new Set(["er", "ihm", "ihn", "ihr", "sie", "him", "her", "them", "it", "they"]);

const TASK_SCAFFOLD_WORDS = new Set(["aufgabe", "aufgaben", "auftrag", "auftraege", "aufträge"]);

const TASK_SCAFFOLDS = [
  "die aufgabe", "eine aufgabe", "den auftrag", "einen auftrag",
  "die aufgaben", "den job", "einen job",
];

const LEADING_PRONOUNS = new Set(["er", "sie", "es", "du", "ihr", "ihn", "ihm"]);
const LEADING_FILLERS = new Set([
  "bitte", "mal", "doch", "ruhig", "einfach", "kurz", "halt", "eben",
  "einmal", "zwar", "und", "noch", "schon", "zuerst", "jetzt", "gleich", "nämlich",
]);

const TASK_TRIM_CHARS = " ,.!?;:-–\"'";

// MARK: - Token helpers

function wordsOf(s: string): string[] {
  return s.split(/[^\p{L}\p{N}]+/u).filter((w) => w.length > 0);
}

function firstWordOf(s: string): string | undefined {
  return wordsOf(s)[0];
}

function isWordChar(ch: string | undefined): boolean {
  return ch !== undefined && /[\p{L}\p{N}]/u.test(ch);
}

/// Whole-word, case-insensitive range of `word` in `text`, optionally starting
/// at `from` (a UTF-16 offset). JS `\b` is ASCII-only, so boundaries are
/// checked manually — keeps a trigger/name from matching inside a longer
/// word ("sag" in "Versage") or latching onto an earlier occurrence.
function wordRange(word: string, text: string, from = 0): [number, number] | null {
  const lower = text.toLowerCase();
  const needle = word.toLowerCase();
  let pos = lower.indexOf(needle, from);
  while (pos !== -1) {
    const before = pos === 0 || !isWordChar(lower[pos - 1]);
    const end = pos + needle.length;
    const after = end >= lower.length || !isWordChar(lower[end]);
    if (before && after) return [pos, end];
    pos = lower.indexOf(needle, pos + 1);
  }
  return null;
}

function trimTask(s: string): string {
  let start = 0;
  let end = s.length;
  while (start < end && TASK_TRIM_CHARS.includes(s[start])) start += 1;
  while (end > start && TASK_TRIM_CHARS.includes(s[end - 1])) end -= 1;
  return s.slice(start, end);
}

function capitalize(s: string): string {
  return s.length === 0 ? s : s[0].toUpperCase() + s.slice(1);
}

function isInfinitive(word: string): boolean {
  const w = word.toLowerCase();
  return w.endsWith("en") || w.endsWith("ern") || w.endsWith("eln") || w.endsWith("ieren");
}

// MARK: - Name resolution

function levenshtein(a: string, b: string): number {
  const av = Array.from(a);
  const bv = Array.from(b);
  const m = av.length;
  const n = bv.length;
  if (m === 0) return n;
  if (n === 0) return m;
  let previous = Array.from({ length: n + 1 }, (_, i) => i);
  let current = new Array<number>(n + 1).fill(0);
  for (let i = 1; i <= m; i += 1) {
    current[0] = i;
    for (let j = 1; j <= n; j += 1) {
      const cost = av[i - 1] === bv[j - 1] ? 0 : 1;
      current[j] = Math.min(current[j - 1] + 1, previous[j] + 1, previous[j - 1] + cost);
    }
    [previous, current] = [current, previous];
  }
  return previous[n];
}

/// Match a word against a pool of names: exact case-insensitive match first,
/// otherwise the closest name within edit distance ≤ 2 (names of 6+ chars)
/// or ≤ 1 (shorter names).
export function fuzzyMatch(word: string, pool: string[]): string | null {
  const w = word.toLowerCase();
  if (w.length < 2) return null;
  const exact = pool.find((name) => name.toLowerCase() === w);
  if (exact) return exact;
  return uniqueClosest(pool, (name) => {
    const distance = levenshtein(w, name.toLowerCase());
    return distance <= (name.length >= 6 ? 2 : 1) ? distance : null;
  });
}

/// The pool entry with the strictly smallest score; a tie for the minimum
/// is ambiguous and yields null so a task never goes to a guessed agent.
function uniqueClosest(pool: string[], score: (name: string) => number | null): string | null {
  let best: { name: string; distance: number } | null = null;
  let tied = false;
  for (const name of pool) {
    const distance = score(name);
    if (distance === null) continue;
    if (!best || distance < best.distance) {
      best = { name, distance };
      tied = false;
    } else if (distance === best.distance && name.toLowerCase() !== best.name.toLowerCase()) {
      tied = true;
    }
  }
  return best && !tied ? best.name : null;
}

function isSubsequence(short: string, long: string): boolean {
  let index = 0;
  for (const ch of long) {
    if (ch === short[index]) index += 1;
    if (index === short.length) return true;
  }
  return index === short.length;
}

/// Stricter fuzzy match for bare-name utterances (no trigger word present):
/// only insertions/deletions are tolerated — the typical STT letter drop
/// ("Sky" → Skye, "Marshal" → Marshall) — not substitutions, so unrelated
/// words like "rockt" do not focus Rocky.
function bareFuzzyMatch(word: string, pool: string[]): string | null {
  const w = word.toLowerCase();
  if (w.length < 2) return null;
  const exact = pool.find((name) => name.toLowerCase() === w);
  if (exact) return exact;
  return uniqueClosest(pool, (name) => {
    const n = name.toLowerCase();
    if (!isSubsequence(w, n) && !isSubsequence(n, w)) return null;
    const distance = levenshtein(w, n);
    return distance <= (name.length >= 6 ? 2 : 1) ? distance : null;
  });
}

/// Kölner Phonetik — maps a word to a digit code describing how it *sounds*
/// in German. Speech recognition regularly Germanizes the English agent
/// names ("Ski" for "Skye", "Marshal" for "Marshall"); the phonetic codes of
/// those pairs are identical (both 84).
function cologneCode(input: string): string {
  const normalized = input
    .toLowerCase()
    .replace(/ä/g, "a")
    .replace(/ö/g, "o")
    .replace(/ü/g, "u")
    .replace(/ß/g, "ss");
  const letters = Array.from(normalized).filter((ch) => /\p{L}/u.test(ch));
  let raw = "";
  let previous = "";
  for (let i = 0; i < letters.length; i += 1) {
    const c = letters[i];
    const next = i + 1 < letters.length ? letters[i + 1] : "";
    let digit: string;
    switch (c) {
      case "a": case "e": case "i": case "j": case "o": case "u": case "y":
        digit = "0";
        break;
      case "b":
        digit = "1";
        break;
      case "p":
        digit = next === "h" ? "3" : "1";
        break;
      case "d": case "t":
        digit = next === "c" || next === "s" || next === "z" ? "2" : "3";
        break;
      case "f": case "v": case "w":
        digit = "3";
        break;
      case "g": case "k": case "q":
        digit = "4";
        break;
      case "c": {
        const soft = ["a", "h", "k", "l", "o", "q", "r", "u", "x"];
        if (i === 0) {
          digit = soft.includes(next) ? "4" : "8";
        } else {
          digit = soft.includes(next) && previous !== "s" && previous !== "z" ? "4" : "8";
        }
        break;
      }
      case "x":
        digit = previous === "k" || previous === "q" ? "8" : "48";
        break;
      case "l":
        digit = "5";
        break;
      case "m": case "n":
        digit = "6";
        break;
      case "r":
        digit = "7";
        break;
      case "s": case "z":
        digit = "8";
        break;
      default:
        digit = "";
    }
    raw += digit;
    if (c !== "h") previous = c;
  }
  let code = "";
  let last = "";
  for (const ch of raw) {
    if (ch === "0") continue;
    if (ch !== last) code += ch;
    last = ch;
  }
  return code;
}

/// Tiered name resolution: exact match → Levenshtein → Kölner code, where
/// the phonetic tier only fires if exactly one candidate shares the code.
/// The parser uses it for trigger-bearing commands; dispatch uses it to
/// rescue a raw name the transcript passed through un-resolved ("Kino" for
/// Keno).
export function phoneticsResolve(word: string, pool: string[]): string | null {
  const w = word.toLowerCase();
  if (w.length < 2) return null;
  const exact = pool.find((name) => name.toLowerCase() === w);
  if (exact) return exact;
  const byDistance = fuzzyMatch(w, pool);
  if (byDistance) return byDistance;
  const code = cologneCode(w);
  if (!code) return null;
  const matches = pool.filter((name) => cologneCode(name) === code);
  return matches.length === 1 ? matches[0] : null;
}

/// Open cards (`knownNames`) win over the static name pool so a closed pool
/// name cannot steal the match when only other agents are actually open.
function resolveName(word: string, knownNames: string[]): string | null {
  const open = phoneticsResolve(word, knownNames);
  if (open) return open;
  return phoneticsResolve(word, RECOGNIZED_NAME_POOL);
}

/// Exact two-token match against open agent names only ("Rocky Dean").
function resolveMultiWordName(a: string, b: string, knownNames: string[]): string | null {
  if (knownNames.length === 0) return null;
  const compound = `${a} ${b}`.toLowerCase();
  return knownNames.find((name) => name.toLowerCase() === compound) ?? null;
}

/// The whole spec (before the colon) spells exactly one open card's
/// name — word tokens joined, so multi-word callsigns like "All Agents"
/// count too, which a single-token `findName` cannot see. Command
/// readings that would shadow the routed `Name: body` form (the
/// broadcast fanout, the show-all phrase) must yield to it.
function specIsExactlyName(specWords: string[], knownNames: string[]): boolean {
  if (specWords.length === 0) return false;
  const spec = specWords.join(" ");
  return knownNames.some((known) => known.toLowerCase() === spec);
}

/// Find the first word that names an agent. An exact hit on an open card
/// name wins over everything (keeps custom names that collide with command
/// words — "Status", "Start" — addressable); otherwise the first non-stop
/// word that resolves against the pool.
function findName(words: string[], knownNames: string[]): string | null {
  for (const word of words) {
    const exact = knownNames.find((name) => name.toLowerCase() === word);
    if (exact) return exact;
  }
  for (const word of words) {
    if (STOP_WORDS.has(word)) continue;
    const match = resolveName(word, knownNames);
    if (match) return match;
  }
  return null;
}

/// The addressed agent of a `trigger …` command sits in the spec before
/// the colon. A spec with content beyond command/filler words addresses
/// something — resolvable or not — so a body name must not rescue it:
/// "close Deploy: Skye" reports the unresolvable Deploy through the
/// routed fallback instead of silently closing Skye. Only a spec of pure
/// triggers and fillers leaves the name slot to the body ("focus: Keno"),
/// and then only when the body IS the name plus fillers — "close: nicht
/// Keno" is not a close command.
function commandName(words: string[], specWords: string[], knownNames: string[]): string | null {
  const specName = findName(specWords, knownNames);
  if (specName) return specName;
  if (specWords.some((w) => !STOP_WORDS.has(w))) return null;
  const bodyWords = words.slice(specWords.length);
  const name = findName(bodyWords, knownNames);
  if (name === null) return null;
  const nameWords = new Set(wordsOf(name.toLowerCase()));
  return bodyWords.every((w) => nameWords.has(w) || STOP_WORDS.has(w) || BARE_NAME_FILLERS.has(w))
    ? name
    : null;
}

// MARK: - Task slicing

/// The task slice starting after the LEFTMOST connector in the sentence
/// ("dass" beats "soll" when both occur: "… dass sie recherchieren soll …").
function leftmostConnectorSlice(original: string): string | null {
  const connectors = [
    "er solltest ", "er sollte ", "er sollten ", "er soll",
    " solltest ", " sollte ", " sollen ", " soll ", " to ", "dass ", "daß ",
  ];
  const lower = original.toLowerCase();
  let best: { start: number; end: number; length: number } | null = null;
  for (const connector of connectors) {
    const index = lower.indexOf(connector);
    if (index === -1) continue;
    if (
      best === null ||
      index < best.start ||
      (index === best.start && connector.length > best.length)
    ) {
      best = { start: index, end: index + connector.length, length: connector.length };
    }
  }
  if (!best) return null;
  return original.slice(best.end);
}

/// For pronoun commands without a connector: everything after the trigger,
/// minus leading pronouns/stop words ("Sag ihm die Tests" → "die Tests").
function textAfterTrigger(original: string, triggerWord: string): string {
  const range = wordRange(triggerWord, original);
  if (!range) return "";
  let rest = original.slice(range[1]).trim();
  for (;;) {
    const first = wordsOf(rest)[0]?.toLowerCase();
    if (!first || (!PRONOUNS.has(first) && !STOP_WORDS.has(first))) break;
    const firstRange = wordRange(first, rest);
    if (!firstRange) break;
    rest = rest.slice(firstRange[1]).trim();
  }
  return rest;
}

/// If the slice is only `«orphan» die Aufgabe` / `eine Aufgabe`, drop it.
/// Keeps real tasks like "Dean die Architektur prüfen".
function stripOrphanBeforeBareScaffold(raw: string): string {
  const ws = wordsOf(raw).map((w) => w.toLowerCase());
  if (ws.length < 2) return raw;
  const articles = ["die", "eine", "den", "einen"];
  if (ws.length === 3 && articles.includes(ws[1]) && TASK_SCAFFOLD_WORDS.has(ws[2])) {
    return "";
  }
  if (ws.length === 2 && articles.includes(ws[0]) && TASK_SCAFFOLD_WORDS.has(ws[1])) {
    return "";
  }
  return raw;
}

function stripLeadingPronounsAndFillers(raw: string): string {
  let task = raw;
  for (let i = 0; i < 2; i += 1) {
    const first = firstWordOf(task)?.toLowerCase();
    if (!first || !LEADING_PRONOUNS.has(first)) break;
    const range = wordRange(first, task);
    if (!range) break;
    task = trimTask(task.slice(range[1]));
  }
  for (;;) {
    const first = firstWordOf(task)?.toLowerCase();
    if (!first) break;
    if (LEADING_FILLERS.has(first)) {
      const range = wordRange(first, task);
      if (!range) break;
      task = trimTask(task.slice(range[1]));
      continue;
    }
    if (first === "zu") {
      const ws = wordsOf(task);
      if (ws.length >= 2 && isInfinitive(ws[1])) {
        const range = wordRange(first, task);
        if (!range) break;
        task = trimTask(task.slice(range[1]));
        continue;
      }
    }
    if (first === "dass" || first === "daß") {
      const range = wordRange(first, task);
      if (!range) break;
      task = trimTask(task.slice(range[1]));
      continue;
    }
    break;
  }
  return task;
}

/// Strip task scaffolding ("die Aufgabe, …" / "den Auftrag zu …") — but only
/// on a word boundary, so "die Aufgabenliste" survives untouched.
function stripScaffolding(raw: string): string {
  let task = raw;
  for (;;) {
    const lower = task.toLowerCase();
    const scaffold = TASK_SCAFFOLDS.find((s) => {
      if (!lower.startsWith(s)) return false;
      const after = task[s.length];
      return after === undefined || !/\p{L}/u.test(after);
    });
    if (!scaffold) break;
    task = trimTask(task.slice(scaffold.length));
  }
  return task;
}

/// Trim a task slice: strip leading pronouns/fillers and task scaffolding
/// ("die Aufgabe, …" — the recipient's CLI already knows it's a task), then
/// reject slices that contain nothing but function words.
function cleanTask(raw: string): string {
  let task = trimTask(raw);
  task = stripLeadingPronounsAndFillers(task);
  task = stripScaffolding(task);
  task = stripLeadingPronounsAndFillers(task); // again: "die Aufgabe, dass er … soll"
  // STT often invents a filler noun before pure scaffolding:
  // "gib Rocky Dean die Aufgabe" (Dean ≈ den/mal) → nothing left to send.
  task = stripOrphanBeforeBareScaffold(task);
  task = stripScaffolding(task);
  const rest = wordsOf(task).map((w) => w.toLowerCase());
  const hasContent = rest.some(
    (w) => (!STOP_WORDS.has(w) || COMMAND_WORDS.has(w)) && !PRONOUNS.has(w) && !TASK_SCAFFOLD_WORDS.has(w),
  );
  if (rest.length === 0 || !hasContent) {
    return "";
  }
  return task;
}

// MARK: - Negation

/// A negation BEFORE the task content cancels the action ("Beende nicht
/// Chase"), while a negation after the connector stays task content
/// ("Tell Chase not to push" keeps the negation in the task body).
function isNegated(transcript: string): boolean {
  const lower = transcript.toLowerCase();
  const negations = ["nicht", "kein", "keine", "keinen", "niemals", "never", "don't", "dont"];
  // Whole-word matching only — "whenever" embeds "never" and must not
  // cancel a command it merely sits inside of.
  let first: number | null = null;
  for (const word of negations) {
    const range = wordRange(word, lower);
    if (range && (first === null || range[0] < first)) first = range[0];
  }
  if (first === null) return false;
  // An explicit colon ends the command spec everywhere in this grammar —
  // a negation inside the body is task content, not a command-level cancel
  // ("remember: don't push on Fridays" stores the note as written).
  const colon = lower.indexOf(":");
  if (colon !== -1 && colon < first) return false;
  for (const connector of ["er soll", " soll ", " to ", "dass ", "daß "]) {
    const index = lower.indexOf(connector);
    if (index !== -1 && index < first) return false;
  }
  return true;
}

// MARK: - Sub-parsers

function parseSendTask(original: string, words: string[], specWords: string[], knownNames: string[]): DockIntent | null {
  // Locate the trigger in the spec before the first colon — a send verb
  // inside the body is task content, not a command: "Pico: tell Keno to
  // show all" delegates the whole body to Pico instead of slicing a send
  // to Keno out of it. Separable verbs ("Du tippst das bei Chase rein")
  // are recognized as prefix + tippen-form anywhere in the spec.
  let triggerIndex = specWords.findIndex((w) => SEND_TRIGGERS.has(w));
  if (triggerIndex === -1) {
    const prefixes = new Set(["rein", "ein", "los"]);
    const tippForms = new Set(["tipp", "tippe", "tippst", "tippt", "tippen", "getippt"]);
    if (specWords.some((w) => prefixes.has(w))) {
      const tippIndex = specWords.findIndex((w) => tippForms.has(w));
      if (tippIndex !== -1) triggerIndex = tippIndex;
    }
  }
  if (triggerIndex === -1 || triggerIndex + 1 >= words.length) return null;

  // Pass A — scan forward from the trigger. Prefer OPEN agents, then the
  // name pool. Two-word open names ("Rocky Dean") beat a single-word pool
  // hit on the first token alone.
  let sawPronoun = false;
  let firstContentIndex: number | null = null;
  let name: string | null = null;
  let nameIndex: number | null = null;
  /// Exclusive end index of the recipient span (for task slicing after
  /// multi-word names).
  let nameEndIndex: number | null = null;
  for (let i = triggerIndex + 1; i < words.length; i += 1) {
    const word = words[i];
    if (PRONOUNS.has(word)) {
      sawPronoun = true;
      continue;
    }
    if (STOP_WORDS.has(word)) continue;
    if (firstContentIndex === null) firstContentIndex = i;
    if (i + 1 < words.length) {
      const multi = resolveMultiWordName(words[i], words[i + 1], knownNames);
      if (multi) {
        name = multi;
        nameIndex = i;
        nameEndIndex = i + 2;
        break;
      }
    }
    const match = resolveName(word, knownNames);
    if (match) {
      name = match;
      nameIndex = i;
      nameEndIndex = i + 1;
      break;
    }
  }
  if (name === null && !sawPronoun && firstContentIndex !== null && firstContentIndex === triggerIndex + 1) {
    // Custom name only when it is the word right after the trigger — and
    // never treat pure scaffolding ("aufgabe") as a recipient.
    const candidate = words[firstContentIndex];
    if (!TASK_SCAFFOLD_WORDS.has(candidate)) {
      name = capitalize(candidate);
      nameIndex = firstContentIndex;
      nameEndIndex = firstContentIndex + 1;
    }
  }

  // Pass B — the recipient may stand BEFORE the verb ("Kannst du bei
  // Marshall mal reintippen …", "… die Aufgabe geben"). Scan the whole
  // sentence, pool matches only (no custom fallback — arbitrary content
  // words must not become recipients at a distance).
  if (name === null) {
    for (let j = 0; j < words.length; j += 1) {
      if (j === triggerIndex) continue;
      const word = words[j];
      if (PRONOUNS.has(word)) {
        sawPronoun = true;
        continue;
      }
      if (STOP_WORDS.has(word)) continue;
      if (j + 1 < words.length) {
        const multi = resolveMultiWordName(word, words[j + 1], knownNames);
        if (multi) {
          name = multi;
          nameIndex = j;
          nameEndIndex = j + 2;
          break;
        }
      }
      const match = resolveName(word, knownNames);
      if (match) {
        name = match;
        nameIndex = j;
        nameEndIndex = j + 1;
        break;
      }
    }
  }

  // Task text, in priority order:
  // 1. leftmost connector ("er soll", "dass", "to", …),
  // 2. recipient BEFORE verb → everything after the trigger,
  // 3. recipient right after the trigger → everything after the name,
  // 4. recipient later → the span between trigger and name.
  const triggerRange = wordRange(words[triggerIndex], original);
  let task = leftmostConnectorSlice(original) ?? "";

  if (!task && nameIndex !== null) {
    if (nameIndex < triggerIndex) {
      // Recipient before the verb ("bei Marshall reintippen", "die
      // Aufgabe geben") — the task follows the trigger.
      if (triggerRange) task = original.slice(triggerRange[1]);
    } else {
      const nameRange = wordRange(words[nameIndex], original, triggerRange?.[1] ?? 0);
      if (nameRange) {
        // For multi-word names, task starts after the LAST name token.
        const endIdx = nameEndIndex ?? nameIndex + 1;
        let taskFrom = nameRange[1];
        if (endIdx > nameIndex + 1 && endIdx - 1 < words.length) {
          const endRange = wordRange(words[endIdx - 1], original, nameRange[0]);
          if (endRange) taskFrom = endRange[1];
        }
        if (nameIndex > triggerIndex + 1 && triggerRange) {
          // Recipient named late: prefer the span between trigger and
          // recipient ("Schick das gleiche Briefing an Skye"), but only
          // if it actually carries content.
          const between = original.slice(triggerRange[1], nameRange[0]);
          const betweenWords = wordsOf(between).map((w) => w.toLowerCase());
          if (betweenWords.some((w) => !STOP_WORDS.has(w))) {
            let b = trimTask(between);
            // Drop the trailing preposition that marks the recipient.
            // This strip lives ONLY here so separable prefixes survive
            // elsewhere ("hör zu", "fang … an").
            for (const suffix of [" an", " zu", " to"]) {
              if (b.toLowerCase().endsWith(suffix)) {
                b = trimTask(b.slice(0, b.length - suffix.length));
                break;
              }
            }
            task = b;
          }
        }
        if (!task) {
          // Fallback: everything after the recipient ("schick Marshall
          // die Tests schreiben", "Gib dem Rocky den Ball").
          task = original.slice(taskFrom);
        }
      }
    }
  }

  if (name === null && sawPronoun) {
    // "Sag ihm …" with no name: keep the text after the pronouns and
    // resolve the recipient to the focused agent at execution time.
    if (!task) task = textAfterTrigger(original, words[triggerIndex]);
    task = cleanTask(task);
    if (!task) return null;
    return { kind: "sendFocused", text: task };
  }

  if (name === null) return null;
  task = cleanTask(task);
  // "Gib Rocky die Aufgabe" without actual work content — do not invent a
  // send; the caller falls through to the typed fallback.
  if (!task) return null;
  return { kind: "send", name, text: task };
}

/// "codex: fix the tests" — a bare provider word heading the `Name: body`
/// shape spawns that provider WITH the colon body as its first task (peer
/// spawn contract: the initial task is optional on spawn). Without this
/// rule the input dead-ended in "No open agent named codex".
function parseProviderTask(original: string, knownNames: string[]): DockIntent | null {
  const match = original.match(/^([^\s:]{1,40})\s*:\s*(.+)$/is);
  if (!match) return null;
  const head = match[1].toLowerCase();
  const provider =
    PROVIDERS.find((p) => p.id === head || p.label.toLowerCase() === head || p.command === head)?.id ??
    PROVIDER_WORD_ALIASES[head] ??
    (TERMINAL_ALIASES.has(head) ? PLAIN_TERMINAL_ID : null);
  if (!provider) return null;
  const task = cleanTask(match[2]);
  if (!task) return null;
  // `Name: body` addresses an open agent everywhere in this grammar, so a
  // card literally named like its provider keeps that meaning: "Codex:
  // fix it" delegates to the open Codex card (like `open Codex: fix it`)
  // instead of spawning a second one.
  const openName = knownNames.find((known) => known.toLowerCase() === head);
  if (openName) return { kind: "send", name: openName, text: task };
  return { kind: "open", provider, name: null, task };
}

/// `key = value` only counts as a pair when the left side looks like a
/// memory key — letters, digits, dots, dashes, underscores and spaces. A
/// bare sentence that happens to contain "=" ("the url is x?a=b") stays a
/// single note instead of producing a mangled key.
const MEMORY_KEY_LIKE = /^[\p{L}\p{N}_.\- ]{1,80}$/u;

/// Bare sentences get a content-derived `note.<slug>` key so successive
/// notes accumulate instead of silently overwriting one fixed "note" row —
/// `peer_memory` upserts on (scope, scope_id, memory_key). Repeating the
/// same sentence dedupes onto the same key; non-Latin text falls back to a
/// stable content hash.
function noteKey(text: string): string {
  const slug = text
    .toLowerCase()
    .normalize("NFD")
    .replace(/\p{Diacritic}/gu, "")
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 60)
    .replace(/-+$/g, "");
  return slug ? `note.${slug}` : `note.${stableHash(text)}`;
}

/// FNV-1a — deterministic and dependency-free; only used as a key suffix
/// when a sentence yields no usable slug characters.
function stableHash(text: string): string {
  let hash = 0x811c9dc5;
  for (let i = 0; i < text.length; i++) {
    hash ^= text.charCodeAt(i);
    hash = Math.imul(hash, 0x01000193);
  }
  return (hash >>> 0).toString(16).padStart(8, "0");
}

/// "remember: the build uses pnpm" / "remember deploy = npm run deploy" /
/// "merke …" — a user-authored shared-memory write. `key = value` splits an
/// explicit pair; a bare sentence lands under a content-derived `note.*`
/// key that `paintade_memory_read` query search still finds. The trigger
/// must sit in the spec before the first colon — "codex: remember X"
/// delegates the body as a task instead of silently storing a note.
function parseRemember(original: string, specWords: string[]): DockIntent | null {
  const trigger = specWords.find((w) => REMEMBER_TRIGGERS.has(w));
  if (!trigger) return null;
  const range = wordRange(trigger, original);
  if (!range) return null;
  let rest = original.slice(range[1]).trim();
  if (/^that\s/i.test(rest)) rest = rest.slice(5).trim();
  rest = trimTask(rest);
  if (!rest) return null;
  const eq = rest.indexOf("=");
  if (eq > 0) {
    const key = trimTask(rest.slice(0, eq));
    const value = trimTask(rest.slice(eq + 1));
    if (key && value && MEMORY_KEY_LIKE.test(key)) {
      return { kind: "remember", key, value };
    }
  }
  return { kind: "remember", key: noteKey(rest), value: rest };
}

/// "reveal Keno", "open Keno folder", "zeig Chase Ordner" — show the
/// agent's workspace in the system file manager. The folder noun is the
/// disambiguator that keeps "open Keno" a spawn; a bare "reveal" verb
/// needs none because nothing else claims it. Trigger and folder checks
/// read only the spec before a colon — "Keno: reveal the folder" stays a
/// routed send — and the name resolves through `commandName`, so
/// "reveal: Keno" works while "reveal Deploy: Skye" does not.
function parseReveal(specWords: string[], words: string[], knownNames: string[]): DockIntent | null {
  const explicit = specWords.includes("reveal");
  if (!explicit && !specWords.some((w) => FOLDER_WORDS.has(w))) return null;
  if (!specWords.some((w) => REVEAL_TRIGGERS.has(w))) return null;
  const name = commandName(words, specWords, knownNames);
  if (!name) return null;
  return { kind: "reveal", name };
}

/// "edit src/main.ts", "editor notes.md" — open a workspace file in an
/// editor card; a bare trigger opens an untitled one. Leading politeness
/// and article noise ("edit a file", "editor please") strips off so it
/// lands untitled — the remainder stays a literal path, extensionless
/// names like "Makefile" included. The trigger must sit in the spec
/// before the first colon — "open codex: edit foo.ts" hands the body to
/// the spawned agent as its task instead of opening an editor.
const EDITOR_LEADING_NOISE = new Set([
  ...BARE_NAME_FILLERS,
  "a", "an", "the", "ein", "eine", "einen", "einer", "einem", "eines",
  "der", "die", "das", "dem", "den", "des",
  "file", "datei", "card", "karte",
  "new", "neue", "neuen", "neuer",
]);
function parseEditor(original: string, specWords: string[]): DockIntent | null {
  const trigger = specWords.find((w) => EDITOR_TRIGGERS.has(w));
  if (!trigger) return null;
  const range = wordRange(trigger, original);
  if (!range) return null;
  let path = trimTask(original.slice(range[1]));
  for (;;) {
    const first = firstWordOf(path)?.toLowerCase();
    if (!first || !EDITOR_LEADING_NOISE.has(first)) break;
    const firstRange = wordRange(first, path);
    if (!firstRange || firstRange[0] !== 0) break;
    // A noise word only strips as a standalone token at the very start —
    // followed by whitespace or ending the input. Inside a filename
    // ("die-hard.md", "the.config") it is part of the path, not a stray
    // article.
    const separator = path[firstRange[1]];
    if (separator !== undefined && !/\s/.test(separator)) break;
    path = trimTask(path.slice(firstRange[1]));
  }
  path = path.replace(/^["']+|["']+$/g, "");
  return { kind: "openEditor", path: path || null };
}

function parseOpen(words: string[], knownNames: string[], original: string): DockIntent | null {
  // An explicit colon ends the card spec and starts the first task:
  // "open codex: fix the tests" delegates in the same breath it spawns.
  // Trigger, provider and name detection read only the spec side — a word
  // that exists solely inside the task is the task, not the spec.
  const colon = original.indexOf(":");
  // Without a colon, a spoken "… und gib ihm die Aufgabe, X" / "…, der X"
  // still carries the first task — only when the spec side before the
  // marker is itself an open command.
  const clause = colon === -1 ? splitSpawnTask(original) : null;
  const clauseSpecWords = clause ? wordsOf(clause.spec.toLowerCase()) : null;
  // The spec side must be an open command AND say what to open (provider,
  // agent noun or explicit name) — "rename start to fox" is not a spawn
  // whose task is "fox".
  const clauseIsSpawn =
    clauseSpecWords !== null &&
    clauseSpecWords.some((w) => OPEN_TRIGGERS.has(w) || WEAK_OPEN_TRIGGERS.has(w) || w === "mach" || w === "mache") &&
    clauseSpecWords.some(
      (w) =>
        AGENT_NOUNS.has(w) ||
        ["namens", "named", "genannt", "called"].includes(w) ||
        PROVIDERS.some((p) => p.id === w || p.label.toLowerCase() === w) ||
        PROVIDER_WORD_ALIASES[w] !== undefined,
    );
  const specWords =
    colon !== -1 ? wordsOf(original.slice(0, colon).toLowerCase())
      : clauseIsSpawn && clauseSpecWords ? clauseSpecWords
        : words;

  const machTrigger = specWords.some((w) => w === "mach" || w === "mache");
  const strongTrigger = specWords.some((w) => OPEN_TRIGGERS.has(w));
  const weakTrigger = !strongTrigger && specWords.some((w) => WEAK_OPEN_TRIGGERS.has(w));
  const hasOpenTrigger = strongTrigger || weakTrigger;
  if (!hasOpenTrigger && !machTrigger) return null;

  // Match provider ids/labels as whole words only, so an unrelated word
  // that merely contains one (e.g. "qwentool") does not select a provider.
  // A bare "terminal" noun resolves to the plain shell — it must never
  // fall through to the nil → providers[0] (Codex) fallback.
  const realProviderId =
    PROVIDERS.find((p) => specWords.includes(p.id) || specWords.includes(p.label.toLowerCase()))?.id ??
    specWords.map((w) => PROVIDER_WORD_ALIASES[w]).find((id) => id !== undefined) ??
    null;
  const terminalNoun = specWords.includes("terminal");
  let providerId = realProviderId ?? (terminalNoun ? PLAIN_TERMINAL_ID : null);

  let name: string | null = null;
  const nameKeys = ["namens", "named", "genannt", "called"];
  const keyIndex = specWords.findIndex((w) => nameKeys.includes(w));
  if (keyIndex !== -1 && keyIndex + 1 < specWords.length) {
    name = capitalize(specWords[keyIndex + 1]);
  } else {
    const asIndex = specWords.findIndex((w) => w === "als" || w === "as");
    if (asIndex !== -1 && asIndex + 1 < specWords.length) {
      name = capitalize(specWords[asIndex + 1]);
    }
  }

  // "mach"/"mache" only counts as an open command with an explicit name,
  // an agent noun, a genuine terminal request ("mach EIN Terminal auf"),
  // or a provider that IS the launch target — i.e. the last content word
  // ("mach codex auf"), not a modifier. So "mach das IM Terminal"
  // (referential) and "mach Chase links groß" (layout) do not open stray
  // windows either.
  if ((machTrigger && !hasOpenTrigger) || weakTrigger) {
    const terminalLaunch =
      terminalNoun && (specWords.includes("ein") || specWords.includes("neues") || specWords.includes("neuen") || specWords.includes("neuer"));
    const providerWordIndex = specWords.findIndex((w) =>
      PROVIDERS.some((p) => p.id === w || p.label.toLowerCase() === w),
    );
    let providerIsTarget = false;
    if (realProviderId !== null && providerWordIndex !== -1) {
      providerIsTarget = !specWords.slice(providerWordIndex + 1).some((w) => !STOP_WORDS.has(w));
    }
    const allowed =
      name !== null ||
      specWords.some((w) => AGENT_NOUNS.has(w)) ||
      terminalLaunch ||
      providerIsTarget ||
      (weakTrigger && realProviderId !== null);
    if (!allowed) return null;
  }

  let task =
    colon !== -1 ? cleanTask(original.slice(colon + 1)) || null
      : clauseIsSpawn && clause ? cleanTask(clause.task) || null
        : null;

  // A lone spec-like body ("open: codex", "open: Skye") is the spec written
  // with a stray colon, not a task — fold it back so the provider/name is
  // not also shipped as the first task's text.
  if (task !== null && providerId === null && name === null && !task.includes(" ")) {
    const bodyWord = task.toLowerCase();
    const foldedProvider =
      PROVIDERS.find((p) => p.id === bodyWord || p.label.toLowerCase() === bodyWord)?.id ??
      PROVIDER_WORD_ALIASES[bodyWord] ??
      (TERMINAL_ALIASES.has(bodyWord) ? PLAIN_TERMINAL_ID : null);
    if (foldedProvider !== null) {
      providerId = foldedProvider;
      task = null;
    } else {
      const openName = knownNames.find((known) => known.toLowerCase() === bodyWord);
      if (openName) return { kind: "focus", name: openName };
      const poolName = RECOGNIZED_NAME_POOL.find((pool) => pool.toLowerCase() === bodyWord);
      if (poolName) {
        name = poolName;
        task = null;
      }
    }
  }

  // "Starte Chase" / "open Skye": an open trigger plus an agent name (no
  // provider, no explicit naming) addresses that agent — focus its card
  // if it is open, otherwise open a card under that name. With a colon
  // task the card is already open, so the task delegates to it like a
  // send instead of being silently dropped.
  if (providerId === null && name === null) {
    const reserved = new Set([...OPEN_TRIGGERS, ...WEAK_OPEN_TRIGGERS, "mach", "mache"]);
    for (const word of specWords) {
      if (STOP_WORDS.has(word) || reserved.has(word)) continue;
      const openName = knownNames.find((known) => known.toLowerCase() === word);
      if (openName) {
        return task ? { kind: "send", name: openName, text: task } : { kind: "focus", name: openName };
      }
      const poolName = RECOGNIZED_NAME_POOL.find((pool) => pool.toLowerCase() === word);
      if (poolName) return { kind: "open", provider: null, name: poolName, task };
      break; // only the first content word counts
    }
  }
  return { kind: "open", provider: providerId, name, task };
}

function parseClose(words: string[], specWords: string[], knownNames: string[], original: string): DockIntent | null {
  // The trigger must sit in the spec before the first colon — "Keno: close
  // the ticket" delegates the body as a task instead of closing Keno.
  if (!specWords.some((w) => CLOSE_TRIGGERS.has(w))) return null;
  const name = commandName(words, specWords, knownNames);
  if (!name) return null;
  // A colon after the name is the task slot everywhere else in this
  // grammar — "close Keno: fix it" delegates like a send instead of
  // silently dropping the text (same rule `parseFocus` applies).
  const lastNameWord = wordsOf(name.toLowerCase()).pop();
  const nameEnd = lastNameWord ? wordRange(lastNameWord, original)?.[1] : undefined;
  const colon = nameEnd === undefined ? -1 : original.indexOf(":", nameEnd);
  const task = colon === -1 ? "" : cleanTask(original.slice(colon + 1));
  if (task) return { kind: "send", name, text: task };
  return { kind: "close", name };
}

/// `hasColon` — the spec-equality carve-out protects the routed
/// `Name: body` form only. Without a colon the bare "all agents"/"show
/// all" roster command must keep working even while a card happens to
/// carry the phrase as its name.
function parseShowAll(specText: string, specWords: string[], knownNames: string[], hasColon: boolean): DockIntent | null {
  // Phrase and trigger checks read only the spec before a colon — "Keno:
  // show all the failing tests" delegates the body as a task.
  if (hasColon && specIsExactlyName(specWords, knownNames)) return null;
  const phrases = [
    "all agents", "which agents are open", "what agents are open", "what agents are running",
    "who is here", "who is open", "alle agenten", "wer läuft", "wer laeuft", "who is running",
    "show all", "zeig alle", "alle laufenden", "agents laufen", "agenten laufen",
    "which agents", "welche agents", "welche agenten", "wer ist da", "überblick",
  ];
  if (phrases.some((phrase) => specText.includes(phrase))) return { kind: "showAll" };
  const hasShow = specWords.some((w) => ["zeig", "zeige", "show"].includes(w));
  const hasAll = specWords.some((w) => ["alle", "all"].includes(w));
  // Only when no agent is addressed — otherwise "Zeig mir alle Fenster
  // von Chase" must stay a focus command.
  if (hasShow && hasAll && findName(specWords, knownNames) === null) {
    return { kind: "showAll" };
  }
  return null;
}

function parseArrange(specWords: string[]): DockIntent | null {
  // Spec-side trigger only — "Keno: arrange the fixtures" is a task.
  if (!specWords.some((w) => ARRANGE_TRIGGERS.has(w))) return null;
  return { kind: "arrange" };
}

/// "clean worktrees", "prune stale worktrees", "räum die worktrees auf" —
/// lifecycle cleanup for managed checkouts. Needs a worktree noun so
/// "clean the project" stays plain task text.
const WORKTREE_NOUNS = new Set(["worktree", "worktrees", "wt"]);
const WORKTREE_CLEAN_TRIGGERS = new Set([
  "clean", "cleanup", "prune", "remove", "delete",
  "aufräumen", "aufraeumen", "räum", "raeum", "lösche", "löschen", "loeschen", "entferne", "entfernen",
]);
function parseWorktreeClean(specWords: string[]): DockIntent | null {
  if (!specWords.some((w) => WORKTREE_CLEAN_TRIGGERS.has(w))) return null;
  if (!specWords.some((w) => WORKTREE_NOUNS.has(w))) return null;
  return { kind: "pruneWorktrees" };
}

/// "merge worktree keno", "merge the worktree" — land a managed branch on
/// the project checkout. The worktree noun is required for the same reason
/// as clean's ("merge the branches" stays task text); a trailing word
/// after the noun is the slug.
function parseWorktreeMerge(specWords: string[]): DockIntent | null {
  const mergeIndex = specWords.findIndex((w) => w === "merge" || w === "merged" || w === "mergen");
  if (mergeIndex === -1) return null;
  const nounIndex = specWords.findIndex((w, i) => i > mergeIndex && WORKTREE_NOUNS.has(w));
  if (nounIndex === -1) return null;
  // The tail is the slug — joined so multi-word callsigns survive
  // ("merge worktree rocky dean" → slugify("rocky dean") → rocky-dean).
  const tail = specWords.slice(nounIndex + 1).filter((w) => !STOP_WORDS.has(w));
  return { kind: "mergeWorktree", slug: tail.length > 0 ? tail.join(" ") : null };
}

/// "restart keno", "restart: keno", "neustart keno" — respawn a card's
/// provider; mostly the way out of an `AGENT · ERROR` dead end.
const RESTART_TRIGGERS = new Set(["restart", "neustart", "reboot"]);
function parseRestart(words: string[], specWords: string[], knownNames: string[]): DockIntent | null {
  if (!specWords.some((w) => RESTART_TRIGGERS.has(w))) return null;
  const name = commandName(words, specWords, knownNames);
  if (!name) return null;
  return { kind: "restart", name };
}

/// "rename keno to foxtrot", "nenne keno foxtrot" — the new name follows
/// a `to`/`zu`/`als` connector or directly trails the old one.
const RENAME_TRIGGERS = new Set(["rename", "nenne", "nenn", "umbenenne", "umbenennen"]);
const RENAME_CONNECTORS = new Set(["to", "zu", "als", "as", "in", "nach"]);
const RENAME_ARTICLES = new Set(["a", "an", "the", "der", "die", "das", "den", "dem", "ein", "eine", "einen"]);
function parseRename(_words: string[], specWords: string[], knownNames: string[], original: string): DockIntent | null {
  const triggerIndex = specWords.findIndex((w) => RENAME_TRIGGERS.has(w));
  if (triggerIndex === -1) return null;
  // The old name is positional — the first content word(s) after the
  // trigger. `commandName` must not pick here: a NEW name that resolves
  // would otherwise steal the slot — "rename typo to rocky" found Rocky
  // open, left an empty new-name and dropped the whole input into the
  // typed fallback instead of reporting the unresolved old name. A
  // rename trigger therefore always yields a rename intent; the
  // dispatcher surfaces the unresolved name or the empty new-name.
  const lower = original.toLowerCase();
  const triggerRange = wordRange(specWords[triggerIndex], lower);
  const scanFrom = triggerRange?.[1] ?? 0;
  // Every spec word's range, located in order — a repeated word must bind
  // its own occurrence, not an earlier twin: for a card literally named
  // "Fox Fox", "rename fox fox to ray" sliced the FIRST "fox" and kept
  // the second inside the new name.
  const ranges: Array<[number, number] | null> = [];
  let cursor = scanFrom;
  for (let i = triggerIndex + 1; i < specWords.length; i += 1) {
    const range = wordRange(specWords[i], lower, cursor);
    ranges.push(range);
    if (range) cursor = range[1];
  }
  let name: string | null = null;
  let nameEnd: number | undefined;
  for (let i = triggerIndex + 1; i < specWords.length; i += 1) {
    const word = specWords[i];
    // Open-card names outrank the stop-word skip — `findName`'s exact-hit
    // contract keeps command-word names ("Start", "All", "The")
    // addressable, and rename itself can create them, so they must stay
    // renameable. The multi-word check also runs first so a callsign like
    // "In Keno" is not split at its stop-word head.
    if (i + 1 < specWords.length) {
      const multi = resolveMultiWordName(word, specWords[i + 1], knownNames);
      if (multi) {
        name = multi;
        nameEnd = ranges[i - triggerIndex]?.[1];
        break;
      }
    }
    const exact = knownNames.find((known) => known.toLowerCase() === word);
    if (exact) {
      name = exact;
      nameEnd = ranges[i - triggerIndex - 1]?.[1];
      break;
    }
    if (STOP_WORDS.has(word) || RENAME_CONNECTORS.has(word)) continue;
    // Resolved names win; an unresolved word still becomes the name so a
    // typo'd call fails honestly instead of typing into a terminal.
    name = resolveName(word, knownNames) ?? capitalize(word);
    nameEnd = ranges[i - triggerIndex - 1]?.[1];
    break;
  }
  if (!name || nameEnd === undefined) return null;
  let newName = trimTask(original.slice(nameEnd));
  // Strip a leading connector ("to foxtrot") then a leading article.
  for (const set of [RENAME_CONNECTORS, RENAME_ARTICLES]) {
    const first = firstWordOf(newName)?.toLowerCase();
    if (!first || !set.has(first)) continue;
    const range = wordRange(first, newName);
    if (!range || range[0] !== 0) break;
    newName = trimTask(newName.slice(range[1]));
  }
  return { kind: "rename", name, newName: newName ? capitalize(newName) : "" };
}

/// "export keno", "export transcript keno" — write the card's scrollback.
const EXPORT_TRIGGERS = new Set(["export", "exportiere", "transcript", "transkript"]);
function parseExport(words: string[], specWords: string[], knownNames: string[]): DockIntent | null {
  if (!specWords.some((w) => EXPORT_TRIGGERS.has(w))) return null;
  const name = commandName(words, specWords, knownNames);
  if (!name) return null;
  return { kind: "export", name };
}

/// Spec words that mark a broadcast (`all:` fanout) — "the"/fillers may
/// surround them ("all the agents: …").
const BROADCAST_WORDS = new Set(["all", "alle", "everyone", "broadcast", "agents", "agenten"]);

function parseFocus(words: string[], specWords: string[], knownNames: string[], original: string): DockIntent | null {
  if (!words.some((w) => FOCUS_TRIGGERS.has(w))) return null;
  // The addressed agent sits in the spec — "Deploy: show Skye the logs"
  // addresses Deploy, and when that name does not resolve the routed
  // fallback reports it instead of silently focusing Skye and dropping
  // the task. Only a spec of pure triggers and fillers leaves the name
  // slot to the body: "focus: Keno".
  const name = commandName(words, specWords, knownNames);
  if (!name) return null;
  // A colon after the name is the task slot everywhere else in this
  // grammar — "focus Keno: fix it" delegates like a send instead of
  // silently dropping the text. The colon must follow the name's last
  // word so "focus: keno" still just focuses.
  const lastNameWord = wordsOf(name.toLowerCase()).pop();
  const nameEnd = lastNameWord ? wordRange(lastNameWord, original)?.[1] : undefined;
  const colon = nameEnd === undefined ? -1 : original.indexOf(":", nameEnd);
  const task = colon === -1 ? "" : cleanTask(original.slice(colon + 1));
  if (task) return { kind: "send", name, text: task };
  return { kind: "focus", name };
}

/// Least-specific rule, therefore last in the cascade: input that is
/// nothing but an agent name (plus fillers like "bitte") focuses that
/// agent. "Chase" → focus Chase; "Sky bitte" → focus Skye.
function parseBareName(words: string[], knownNames: string[], original: string): DockIntent | null {
  // `X: body` addresses X with content — never a bare-name invocation,
  // even when every body word is a command/stop word ("Keno: reveal the
  // folder" is a routed send, not a focus). A trailing colon with an
  // empty body still reads as the name alone.
  const colon = original.indexOf(":");
  if (colon !== -1 && original.slice(colon + 1).trim() !== "") return null;
  // A card whose name collides with a filler/stop word ("Status", "Hallo")
  // stays addressable: an exact open-name hit wins first. The joined check
  // also covers multi-word names like "Rocky Dean".
  if (words.length <= 2) {
    const joined = words.join(" ");
    const exact = knownNames.find(
      (known) => known.toLowerCase() === joined || words.includes(known.toLowerCase()),
    );
    if (exact) return { kind: "focus", name: exact };
  }
  const pool = [...RECOGNIZED_NAME_POOL, ...knownNames];
  const meaningful = words.filter((w) => !BARE_NAME_FILLERS.has(w) && !STOP_WORDS.has(w));
  if (meaningful.length < 1 || meaningful.length > 2) return null;
  const name = bareFuzzyMatch(meaningful[0], pool);
  if (!name) return null;
  // Two words must resolve to the same name ("Chase Skye" is ambiguous).
  if (meaningful.length === 2 && bareFuzzyMatch(meaningful[1], pool) !== name) {
    return null;
  }
  return { kind: "focus", name };
}

// MARK: - Entry point

/// Worktree prefixes wrap any open command — "wt: codex: fix the tests"
/// spawns the agent in an isolated git worktree on branch
/// `paintade/<callsign>` instead of the project checkout.
const WORKTREE_PREFIXES = ["wt:", "worktree:", "iso:"];

/// `wt: clean` — the prune verb inside a worktree prefix runs lifecycle
/// cleanup instead of trying to spawn a card named "clean".
const WORKTREE_CLEAN_COMMANDS = new Set(["clean", "prune", "cleanup", "clean up", "aufräumen", "aufraeumen"]);

/// Classify a dock command: an actionable intent or nothing. Named intents
/// that carry a negation before the task content collapse to `cancelled`.
export function parseDockIntent(rawText: string, knownNames: string[] = []): DockIntent | null {
  const original = rawText.trim();
  // A worktree prefix upgrades the `open` it wraps; anything else parses
  // as usual, so an agent literally named "wt" stays addressable.
  const prefix = WORKTREE_PREFIXES.find((p) => original.toLowerCase().startsWith(p));
  if (prefix) {
    const inner = original.slice(prefix.length).trim();
    if (WORKTREE_CLEAN_COMMANDS.has(inner.toLowerCase())) {
      return { kind: "pruneWorktrees" };
    }
    // `wt: merge` / `wt: merge keno` — the merge verb inside the prefix
    // needs no worktree noun; the prefix already supplies the context.
    const innerWords = wordsOf(inner.toLowerCase());
    if (innerWords[0] === "merge") {
      const rest = innerWords.slice(1).filter((w) => !STOP_WORDS.has(w) && !WORKTREE_NOUNS.has(w));
      return { kind: "mergeWorktree", slug: rest.length > 0 ? rest.join(" ") : null };
    }
    // A bare provider word after the prefix ("wt: codex", "wt: shell")
    // opens that card isolated — the provider-shortcut fallback in the
    // caller never sees the prefixed form, so resolve it here.
    const shortcut = resolveProviderShortcut(inner);
    if (shortcut) {
      return { kind: "open", provider: shortcut, name: null, task: null, worktree: true };
    }
    const intent = parseDockIntent(inner, knownNames);
    if (intent?.kind === "open") return { ...intent, worktree: true };
    // "wt: clean the worktrees" — the prune command surfaces through the
    // prefix too, not just the bare "wt: clean" shorthand above.
    if (intent?.kind === "pruneWorktrees") return intent;
  }
  const text = original.toLowerCase();
  const words = wordsOf(text).map((w) => w.toLowerCase());
  if (words.length === 0) return null;

  // A colon ends the command spec — everything after it is task content
  // (the same boundary `parseOpen`, `parseFocus` and `isNegated` use), so
  // a trigger word inside the body must not fire a command: "open codex:
  // remember the tests" spawns codex, it does not write a memory note,
  // and "Keno: close the ticket" delegates the text instead of closing
  // Keno. EVERY parser reads its triggers from the spec side only; the
  // routed `Name: body` fallback then sends the body as a task.
  const colon = text.indexOf(":");
  const specText = colon === -1 ? text : text.slice(0, colon);
  const specWords = colon === -1 ? words : wordsOf(specText);

  // `all:` / `broadcast:` / `all agents:` — a spec of only broadcast words
  // fans the body out to every provider card. Sits before the routed
  // `Name: body` fallback, which would otherwise strand "all" as a name.
  // A card literally named like the spec — "All"/"Alle", even "All
  // Agents" (reachable via rename) — keeps its routed `Name: body` form:
  // a spec that is exactly the known name is addressed, not fanned out.
  // Any extra word keeps the broadcast reading.
  if (colon !== -1 && specWords.length > 0) {
    const broadcast = specWords.some((w) => BROADCAST_WORDS.has(w));
    const onlyBroadcast = specWords.every(
      (w) => BROADCAST_WORDS.has(w) || STOP_WORDS.has(w) || BARE_NAME_FILLERS.has(w),
    );
    const specIsJustName = specIsExactlyName(specWords, knownNames);
    if (broadcast && !specIsJustName && (onlyBroadcast || isNegated(original))) {
      const task = cleanTask(original.slice(colon + 1));
      // The early return bypasses the cascade's negated check, so it is
      // applied here — "don't broadcast: …" must still cancel.
      if (task) return isNegated(original) ? { kind: "cancelled" } : { kind: "sendAll", text: task };
    }
  }

  // "Spawn einen Devin-Agent und gib ihm die Aufgabe, …" leads with the
  // spawn verb; the trailing "gib ihm" hands the NEW card its first task,
  // it is not a send to the focused card. Only that exact shape — open verb
  // first, then "und gib/sag ihm" — runs the open grammar ahead of send.
  const spawnWithTask =
    colon === -1 &&
    OPEN_TRIGGERS.has(words[0]) &&
    /\b(?:und|and)\s+(?:gib|gebe|give|sag|sage|tell)\s+(?:ihm|ihr|it|him|her)\b/iu.test(original);
  const intent =
    (spawnWithTask ? parseOpen(words, knownNames, original) : null) ??
    parseSendTask(original, words, specWords, knownNames) ??
    parseRemember(original, specWords) ??
    parseProviderTask(original, knownNames) ??
    (specWords.some((w) => BROWSER_WORDS.has(w)) ? { kind: "openBrowser" } as DockIntent : null) ??
    parseReveal(specWords, words, knownNames) ??
    parseEditor(original, specWords) ??
    parseOpen(words, knownNames, original) ??
    parseClose(words, specWords, knownNames, original) ??
    parseShowAll(specText, specWords, knownNames, colon !== -1) ??
    parseArrange(specWords) ??
    parseWorktreeClean(specWords) ??
    parseWorktreeMerge(specWords) ??
    parseRestart(words, specWords, knownNames) ??
    parseRename(words, specWords, knownNames, original) ??
    parseExport(words, specWords, knownNames) ??
    parseFocus(words, specWords, knownNames, original) ??
    parseBareName(words, knownNames, original);
  if (!intent) return null;
  if (intent.kind === "cancelled") return intent;
  const negatable = intent.kind === "send" || intent.kind === "sendFocused"
    || intent.kind === "focus" || intent.kind === "close" || intent.kind === "open"
    || intent.kind === "reveal" || intent.kind === "openEditor" || intent.kind === "remember"
    || intent.kind === "pruneWorktrees" || intent.kind === "mergeWorktree"
    || intent.kind === "sendAll" || intent.kind === "restart"
    || intent.kind === "rename" || intent.kind === "export";
  if (negatable && isNegated(original)) return { kind: "cancelled" };
  return intent;
}
