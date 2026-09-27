/// DOM `KeyboardEvent.code` → global-shortcut accelerator token. `code` is
/// layout-stable (KeyA stays KeyA on a German keyboard), which is what the
/// host-side `hotkey` parser expects.
export const ACCELERATOR_KEYS: Record<string, string> = (() => {
  const map: Record<string, string> = {};
  for (let n = 1; n <= 24; n += 1) map[`F${n}`] = `F${n}`;
  for (const c of "ABCDEFGHIJKLMNOPQRSTUVWXYZ") map[`Key${c}`] = c;
  for (let n = 0; n <= 9; n += 1) map[`Digit${n}`] = `${n}`;
  // Numpad names are identical in the DOM `code` spec and the hotkey
  // parser. NumpadComma/Backspace/Clear stay unmapped — the parser has
  // no token for them, so those presses keep listening like any other
  // unmappable key.
  for (let n = 0; n <= 9; n += 1) map[`Numpad${n}`] = `Numpad${n}`;
  Object.assign(map, {
    NumLock: "NumLock",
    NumpadAdd: "NumpadAdd", NumpadSubtract: "NumpadSubtract",
    NumpadMultiply: "NumpadMultiply", NumpadDivide: "NumpadDivide",
    NumpadDecimal: "NumpadDecimal", NumpadEnter: "NumpadEnter",
    NumpadEqual: "NumpadEqual",
    Space: "Space", Enter: "Enter", Tab: "Tab", Backspace: "Backspace",
    Delete: "Delete", Insert: "Insert", Home: "Home", End: "End",
    PageUp: "PageUp", PageDown: "PageDown",
    ArrowUp: "Up", ArrowDown: "Down", ArrowLeft: "Left", ArrowRight: "Right",
    Minus: "Minus", Equal: "Equal", Comma: "Comma", Period: "Period",
    Slash: "Slash", Backslash: "Backslash", Semicolon: "Semicolon",
    Quote: "Quote", Backquote: "Backquote",
    BracketLeft: "BracketLeft", BracketRight: "BracketRight",
  });
  return map;
})();

export type AcceleratorKeyEvent = Pick<
  KeyboardEvent,
  "code" | "ctrlKey" | "metaKey" | "altKey" | "shiftKey"
>;

/// F-keys are the only keys safe to bind bare: every other unmodified key
/// produces text or editing actions, so a global hotkey on e.g. `Enter`
/// or `V` would swallow normal typing everywhere while the app runs.
const SAFE_BARE_KEY = /^F([1-9]|1\d|2[0-4])$/;

/// Build the global-shortcut accelerator string for a captured keydown.
/// Returns null while only modifiers are held, the key has no token, or
/// the press is a bare non-function key (Shift alone does not qualify —
/// Shift+V still types a letter). The capture field keeps listening for
/// a completing combo.
export function acceleratorFromKeyEvent(event: AcceleratorKeyEvent): string | null {
  const key = ACCELERATOR_KEYS[event.code];
  if (!key) return null;
  const hasModifier = event.ctrlKey || event.metaKey || event.altKey;
  if (!hasModifier && !SAFE_BARE_KEY.test(key)) return null;
  const mods: string[] = [];
  if (event.ctrlKey) mods.push("Control");
  if (event.metaKey) mods.push("CommandOrControl");
  if (event.altKey) mods.push("Alt");
  if (event.shiftKey) mods.push("Shift");
  return [...mods, key].join("+");
}

/// Modifier `code`s — only half a combo. A modifier keydown keeps the
/// capture listening; a modifier *keyup* without a partner key means the
/// user tried to bind a bare modifier, which the global-shortcut parser
/// cannot register (it requires a non-modifier key).
export const MODIFIER_CODES = new Set([
  "ControlLeft", "ControlRight", "ShiftLeft", "ShiftRight",
  "AltLeft", "AltRight", "MetaLeft", "MetaRight", "OSLeft", "OSRight",
]);

export type CaptureVerdict =
  | { kind: "bind"; accelerator: string }
  /// A mappable key without Ctrl/Alt/Command — binding it bare would
  /// swallow normal typing, so it needs a modifier.
  | { kind: "needs-modifier" }
  /// A key with no accelerator token (media keys, IntlBackslash, …).
  | { kind: "unmappable" }
  /// A bare modifier press — the first half of a valid combo.
  | { kind: "modifier" };

/// Classifies a captured keydown so the capture field can say *why* a
/// press did not bind instead of silently keeping "Press a key…".
export function captureKeyVerdict(event: AcceleratorKeyEvent): CaptureVerdict {
  const accelerator = acceleratorFromKeyEvent(event);
  if (accelerator) return { kind: "bind", accelerator };
  if (MODIFIER_CODES.has(event.code)) return { kind: "modifier" };
  if (ACCELERATOR_KEYS[event.code]) return { kind: "needs-modifier" };
  return { kind: "unmappable" };
}
