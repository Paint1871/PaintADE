import { describe, expect, it } from "vitest";
import { ACCELERATOR_KEYS, acceleratorFromKeyEvent, captureKeyVerdict, formatShortcut, holdKeyVerdict, isBareFunctionKey, isHoldKeyToken, MODIFIER_CODES } from "./accelerator";

const event = (code: string, mods: Partial<{ ctrlKey: boolean; metaKey: boolean; altKey: boolean; shiftKey: boolean }> = {}) => ({
  code,
  ctrlKey: false,
  metaKey: false,
  altKey: false,
  shiftKey: false,
  ...mods,
});

describe("acceleratorFromKeyEvent", () => {
  it("binds function keys bare", () => {
    expect(acceleratorFromKeyEvent(event("F6"))).toBe("F6");
    expect(acceleratorFromKeyEvent(event("F1"))).toBe("F1");
    expect(acceleratorFromKeyEvent(event("F24"))).toBe("F24");
    expect(acceleratorFromKeyEvent(event("F9", { shiftKey: true }))).toBe("Shift+F9");
  });

  it("keeps listening for bare non-function keys — a global hotkey must not eat typing", () => {
    for (const code of ["KeyV", "Digit3", "Space", "Enter", "Tab", "Backspace", "Delete", "ArrowUp", "Home", "Numpad5", "NumpadEnter", "NumLock"]) {
      expect(acceleratorFromKeyEvent(event(code))).toBeNull();
    }
    // Shift alone does not qualify — Shift+V still types a letter.
    expect(acceleratorFromKeyEvent(event("KeyV", { shiftKey: true }))).toBeNull();
    expect(acceleratorFromKeyEvent(event("Space", { shiftKey: true }))).toBeNull();
  });

  it("maps modified keys to hotkey-parser tokens", () => {
    expect(acceleratorFromKeyEvent(event("KeyV", { ctrlKey: true }))).toBe("Control+V");
    expect(acceleratorFromKeyEvent(event("Digit3", { altKey: true }))).toBe("Alt+3");
    expect(acceleratorFromKeyEvent(event("Space", { metaKey: true }))).toBe("CommandOrControl+Space");
    expect(acceleratorFromKeyEvent(event("ArrowUp", { ctrlKey: true }))).toBe("Control+Up");
    expect(acceleratorFromKeyEvent(event("Numpad5", { ctrlKey: true }))).toBe("Control+Numpad5");
    expect(acceleratorFromKeyEvent(event("Numpad0", { ctrlKey: true }))).toBe("Control+Numpad0");
    expect(acceleratorFromKeyEvent(event("NumpadAdd", { ctrlKey: true }))).toBe("Control+NumpadAdd");
    expect(acceleratorFromKeyEvent(event("NumpadEnter", { ctrlKey: true }))).toBe("Control+NumpadEnter");
    expect(acceleratorFromKeyEvent(event("NumpadDivide", { ctrlKey: true }))).toBe("Control+NumpadDivide");
    expect(acceleratorFromKeyEvent(event("NumLock", { ctrlKey: true }))).toBe("Control+NumLock");
  });

  it("prefixes modifiers in the parser's order", () => {
    expect(acceleratorFromKeyEvent(event("KeyV", { metaKey: true, altKey: true }))).toBe("CommandOrControl+Alt+V");
    expect(acceleratorFromKeyEvent(event("Numpad9", { ctrlKey: true, shiftKey: true }))).toBe("Control+Shift+Numpad9");
  });

  it("keeps listening for bare modifiers and unmappable keys", () => {
    expect(acceleratorFromKeyEvent(event("ControlLeft"))).toBeNull();
    expect(acceleratorFromKeyEvent(event("ShiftRight"))).toBeNull();
    expect(acceleratorFromKeyEvent(event("NumpadComma"))).toBeNull();
    expect(acceleratorFromKeyEvent(event("IntlBackslash"))).toBeNull();
  });

  it("only emits tokens the hotkey parser knows", () => {
    // Spot-check against the global-hotkey from_str table — every numpad
    // token we emit must exist there.
    for (const token of ["NumLock", "Numpad0", "Numpad9", "NumpadAdd", "NumpadSubtract", "NumpadMultiply", "NumpadDivide", "NumpadDecimal", "NumpadEnter", "NumpadEqual"]) {
      expect(Object.values(ACCELERATOR_KEYS)).toContain(token);
    }
  });
});

describe("captureKeyVerdict", () => {
  it("binds mappable combos and bare F-keys", () => {
    expect(captureKeyVerdict(event("F6"))).toEqual({ kind: "bind", accelerator: "F6" });
    expect(captureKeyVerdict(event("KeyV", { ctrlKey: true }))).toEqual({ kind: "bind", accelerator: "Control+V" });
  });

  it("names bare non-function keys as needing a modifier", () => {
    for (const code of ["KeyV", "Space", "Enter", "Digit3", "Numpad5"]) {
      expect(captureKeyVerdict(event(code))).toEqual({ kind: "needs-modifier" });
    }
    // Shift alone does not qualify either — Shift+V still types a letter.
    expect(captureKeyVerdict(event("KeyV", { shiftKey: true }))).toEqual({ kind: "needs-modifier" });
  });

  it("keeps bare modifier presses listening for the partner key", () => {
    for (const code of MODIFIER_CODES) {
      expect(captureKeyVerdict(event(code))).toEqual({ kind: "modifier" });
    }
    // A held modifier still reports "modifier" — the combo lands later.
    expect(captureKeyVerdict(event("ControlLeft", { ctrlKey: true }))).toEqual({ kind: "modifier" });
  });

  it("flags keys with no accelerator token as unmappable", () => {
    expect(captureKeyVerdict(event("IntlBackslash"))).toEqual({ kind: "unmappable" });
    expect(captureKeyVerdict(event("NumpadComma"))).toEqual({ kind: "unmappable" });
    expect(captureKeyVerdict(event("MediaPlayPause"))).toEqual({ kind: "unmappable" });
  });
});

describe("holdKeyVerdict", () => {
  it("binds right-hand modifiers as hold tokens", () => {
    expect(holdKeyVerdict("MetaRight", "mac")).toEqual({ kind: "bind", token: "RightCommand" });
    expect(holdKeyVerdict("AltRight", "mac")).toEqual({ kind: "bind", token: "RightOption" });
    expect(holdKeyVerdict("ControlRight", "windows")).toEqual({ kind: "bind", token: "RightControl" });
    expect(holdKeyVerdict("ShiftRight", "windows")).toEqual({ kind: "bind", token: "RightShift" });
  });

  it("refuses left-hand modifiers — they carry everyday shortcuts", () => {
    for (const code of ["MetaLeft", "AltLeft", "ControlLeft", "ShiftLeft"]) {
      expect(holdKeyVerdict(code, "mac")).toEqual({ kind: "left-hand" });
    }
  });

  it("gates by what the host can watch", () => {
    expect(holdKeyVerdict("MetaRight", "windows")).toEqual({ kind: "unsupported" });
    expect(holdKeyVerdict("ControlRight", "linux")).toEqual({ kind: "unsupported" });
  });

  it("recognizes stored hold tokens", () => {
    expect(isHoldKeyToken("RightCommand")).toBe(true);
    expect(isHoldKeyToken("F7")).toBe(false);
  });
});

describe("formatShortcut", () => {
  it("labels hold tokens per platform", () => {
    expect(formatShortcut("RightCommand", "mac")).toBe("Right ⌘");
    expect(formatShortcut("RightOption", "mac")).toBe("Right ⌥");
    expect(formatShortcut("RightOption", "windows")).toBe("Right Alt");
  });

  it("renders accelerators with platform glyphs", () => {
    expect(formatShortcut("CommandOrControl+Alt+V", "mac")).toBe("⌘⌥V");
    expect(formatShortcut("Control+Shift+F9", "windows")).toBe("Ctrl+Shift+F9");
    expect(formatShortcut("F6", "mac")).toBe("F6");
  });

  it("flags bare F-keys for the Mac media-key warning", () => {
    expect(isBareFunctionKey("F7")).toBe(true);
    expect(isBareFunctionKey("Control+F7")).toBe(false);
    expect(isBareFunctionKey("RightCommand")).toBe(false);
  });
});
