import { describe, expect, it } from "vitest";
import { ACCELERATOR_KEYS, acceleratorFromKeyEvent } from "./accelerator";

const event = (code: string, mods: Partial<{ ctrlKey: boolean; metaKey: boolean; altKey: boolean; shiftKey: boolean }> = {}) => ({
  code,
  ctrlKey: false,
  metaKey: false,
  altKey: false,
  shiftKey: false,
  ...mods,
});

describe("acceleratorFromKeyEvent", () => {
  it("maps plain keys", () => {
    expect(acceleratorFromKeyEvent(event("F6"))).toBe("F6");
    expect(acceleratorFromKeyEvent(event("KeyV"))).toBe("V");
    expect(acceleratorFromKeyEvent(event("Digit3"))).toBe("3");
    expect(acceleratorFromKeyEvent(event("Space"))).toBe("Space");
    expect(acceleratorFromKeyEvent(event("ArrowUp"))).toBe("Up");
  });

  it("maps numpad keys to hotkey-parser tokens", () => {
    expect(acceleratorFromKeyEvent(event("Numpad5"))).toBe("Numpad5");
    expect(acceleratorFromKeyEvent(event("Numpad0"))).toBe("Numpad0");
    expect(acceleratorFromKeyEvent(event("NumpadAdd"))).toBe("NumpadAdd");
    expect(acceleratorFromKeyEvent(event("NumpadEnter"))).toBe("NumpadEnter");
    expect(acceleratorFromKeyEvent(event("NumpadDivide"))).toBe("NumpadDivide");
    expect(acceleratorFromKeyEvent(event("NumLock"))).toBe("NumLock");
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
