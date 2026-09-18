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
  | { kind: "open"; provider: string | null; name: string | null }
  | { kind: "openBrowser" }
  | { kind: "focus"; name: string }
  | { kind: "close"; name: string }
  | { kind: "showAll" }
  | { kind: "arrange" }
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
]);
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
  // send — all trigger forms
  "sag", "sage", "sagt", "sagen", "sagst", "sagte", "sagten", "gesagt",
  "schick", "schicke", "schickst", "schickt", "schicken", "schickte", "geschickt",
  "gib", "gebe", "gebt", "geben",
  "tipp", "tippe", "tippst", "tippt", "tippen", "tippte", "getippt",
  "reintippen", "eintippen", "lostippen", "rein", "ein", "los",
  "ask", "tell", "send", "give", "have",
  // arrange
  "arrange", "arrangiere", "arrangieren", "anordnen", "ordne", "ordnen", "neuordnen", "tile", "kacheln",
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
  let best: { name: string; distance: number } | null = null;
  for (const name of pool) {
    const distance = levenshtein(w, name.toLowerCase());
    const threshold = name.length >= 6 ? 2 : 1;
    if (distance <= threshold && distance < (best?.distance ?? Number.MAX_SAFE_INTEGER)) {
      best = { name, distance };
    }
  }
  return best?.name ?? null;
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
  let best: { name: string; distance: number } | null = null;
  for (const name of pool) {
    const n = name.toLowerCase();
    if (!isSubsequence(w, n) && !isSubsequence(n, w)) continue;
    const distance = levenshtein(w, n);
    const threshold = name.length >= 6 ? 2 : 1;
    if (distance <= threshold && distance < (best?.distance ?? Number.MAX_SAFE_INTEGER)) {
      best = { name, distance };
    }
  }
  return best?.name ?? null;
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

/// Tiered name resolution for trigger-bearing commands: exact match →
/// Levenshtein → Kölner code, where the phonetic tier only fires if exactly
/// one candidate shares the code.
function phoneticsResolve(word: string, pool: string[]): string | null {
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
  if (rest.length === 0 || !rest.some((w) => !STOP_WORDS.has(w) && !PRONOUNS.has(w) && !TASK_SCAFFOLD_WORDS.has(w))) {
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
  let first: number | null = null;
  for (const word of negations) {
    const index = lower.indexOf(word);
    if (index !== -1 && (first === null || index < first)) first = index;
  }
  if (first === null) return false;
  for (const connector of ["er soll", " soll ", " to ", "dass ", "daß "]) {
    const index = lower.indexOf(connector);
    if (index !== -1 && index < first) return false;
  }
  return true;
}

// MARK: - Sub-parsers

function parseSendTask(original: string, words: string[], knownNames: string[]): DockIntent | null {
  // Locate the trigger. Separable verbs ("Du tippst das bei Chase rein")
  // are recognized as prefix + tippen-form anywhere in the sentence.
  let triggerIndex = words.findIndex((w) => SEND_TRIGGERS.has(w));
  if (triggerIndex === -1) {
    const prefixes = new Set(["rein", "ein", "los"]);
    const tippForms = new Set(["tipp", "tippe", "tippst", "tippt", "tippen", "getippt"]);
    if (words.some((w) => prefixes.has(w))) {
      const tippIndex = words.findIndex((w) => tippForms.has(w));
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

function parseOpen(words: string[], knownNames: string[]): DockIntent | null {
  const machTrigger = words.some((w) => w === "mach" || w === "mache");
  const hasOpenTrigger = words.some((w) => OPEN_TRIGGERS.has(w));
  if (!hasOpenTrigger && !machTrigger) return null;

  // Match provider ids/labels as whole words only, so an unrelated word
  // that merely contains one (e.g. "qwentool") does not select a provider.
  // A bare "terminal" noun resolves to the plain shell — it must never
  // fall through to the nil → providers[0] (Codex) fallback.
  const realProviderId =
    PROVIDERS.find((p) => words.includes(p.id) || words.includes(p.label.toLowerCase()))?.id ??
    words.map((w) => PROVIDER_WORD_ALIASES[w]).find((id) => id !== undefined) ??
    null;
  const terminalNoun = words.includes("terminal");
  const providerId = realProviderId ?? (terminalNoun ? PLAIN_TERMINAL_ID : null);

  let name: string | null = null;
  const nameKeys = ["namens", "named", "genannt", "called"];
  const keyIndex = words.findIndex((w) => nameKeys.includes(w));
  if (keyIndex !== -1 && keyIndex + 1 < words.length) {
    name = capitalize(words[keyIndex + 1]);
  } else {
    const asIndex = words.findIndex((w) => w === "als" || w === "as");
    if (asIndex !== -1 && asIndex + 1 < words.length) {
      name = capitalize(words[asIndex + 1]);
    }
  }

  // "mach"/"mache" only counts as an open command with an explicit name,
  // an agent noun, a genuine terminal request ("mach EIN Terminal auf"),
  // or a provider that IS the launch target — i.e. the last content word
  // ("mach codex auf"), not a modifier. So "mach das IM Terminal"
  // (referential) and "mach Chase links groß" (layout) do not open stray
  // windows either.
  if (machTrigger && !hasOpenTrigger) {
    const agentNouns = ["agent", "agenten", "agents"];
    const terminalLaunch =
      terminalNoun && (words.includes("ein") || words.includes("neues") || words.includes("neuen") || words.includes("neuer"));
    const providerWordIndex = words.findIndex((w) =>
      PROVIDERS.some((p) => p.id === w || p.label.toLowerCase() === w),
    );
    let providerIsTarget = false;
    if (realProviderId !== null && providerWordIndex !== -1) {
      providerIsTarget = !words.slice(providerWordIndex + 1).some((w) => !STOP_WORDS.has(w));
    }
    const allowed =
      name !== null || words.some((w) => agentNouns.includes(w)) || terminalLaunch || providerIsTarget;
    if (!allowed) return null;
  }

  // "Starte Chase" / "open Skye": an open trigger plus an agent name (no
  // provider, no explicit naming) addresses that agent — focus its card
  // if it is open, otherwise open a card under that name.
  if (providerId === null && name === null) {
    const reserved = new Set([...OPEN_TRIGGERS, "mach", "mache"]);
    for (const word of words) {
      if (STOP_WORDS.has(word) || reserved.has(word)) continue;
      const openName = knownNames.find((known) => known.toLowerCase() === word);
      if (openName) return { kind: "focus", name: openName };
      const poolName = RECOGNIZED_NAME_POOL.find((pool) => pool.toLowerCase() === word);
      if (poolName) return { kind: "open", provider: null, name: poolName };
      break; // only the first content word counts
    }
  }
  return { kind: "open", provider: providerId, name };
}

function parseClose(words: string[], knownNames: string[]): DockIntent | null {
  if (!words.some((w) => CLOSE_TRIGGERS.has(w))) return null;
  const name = findName(words, knownNames);
  if (!name) return null;
  return { kind: "close", name };
}

function parseShowAll(text: string, words: string[], knownNames: string[]): DockIntent | null {
  const phrases = [
    "all agents", "which agents are open", "what agents are open", "what agents are running",
    "who is here", "who is open", "alle agenten", "wer läuft", "wer laeuft", "who is running",
    "show all", "zeig alle", "alle laufenden", "agents laufen", "agenten laufen",
    "which agents", "welche agents", "welche agenten", "wer ist da", "überblick",
  ];
  if (phrases.some((phrase) => text.includes(phrase))) return { kind: "showAll" };
  const hasShow = words.some((w) => ["zeig", "zeige", "show"].includes(w));
  const hasAll = words.some((w) => ["alle", "all"].includes(w));
  // Only when no agent is addressed — otherwise "Zeig mir alle Fenster
  // von Chase" must stay a focus command.
  if (hasShow && hasAll && findName(words, knownNames) === null) {
    return { kind: "showAll" };
  }
  return null;
}

function parseArrange(words: string[]): DockIntent | null {
  if (!words.some((w) => ARRANGE_TRIGGERS.has(w))) return null;
  return { kind: "arrange" };
}

function parseFocus(words: string[], knownNames: string[]): DockIntent | null {
  if (!words.some((w) => FOCUS_TRIGGERS.has(w))) return null;
  const name = findName(words, knownNames);
  if (!name) return null;
  return { kind: "focus", name };
}

/// Least-specific rule, therefore last in the cascade: input that is
/// nothing but an agent name (plus fillers like "bitte") focuses that
/// agent. "Chase" → focus Chase; "Sky bitte" → focus Skye.
function parseBareName(words: string[], knownNames: string[]): DockIntent | null {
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

/// Classify a dock command: an actionable intent or nothing. Named intents
/// that carry a negation before the task content collapse to `cancelled`.
export function parseDockIntent(rawText: string, knownNames: string[] = []): DockIntent | null {
  const original = rawText.trim();
  const text = original.toLowerCase();
  const words = wordsOf(text).map((w) => w.toLowerCase());
  if (words.length === 0) return null;

  const intent =
    parseSendTask(original, words, knownNames) ??
    ([...BROWSER_WORDS].some((w) => words.includes(w)) ? { kind: "openBrowser" } as DockIntent : null) ??
    parseOpen(words, knownNames) ??
    parseClose(words, knownNames) ??
    parseShowAll(text, words, knownNames) ??
    parseArrange(words) ??
    parseFocus(words, knownNames) ??
    parseBareName(words, knownNames);
  if (!intent) return null;
  if (intent.kind === "cancelled") return intent;
  const negatable = intent.kind === "send" || intent.kind === "sendFocused"
    || intent.kind === "focus" || intent.kind === "close" || intent.kind === "open";
  if (negatable && isNegated(original)) return { kind: "cancelled" };
  return intent;
}
