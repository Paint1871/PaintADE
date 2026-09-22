import { describe, expect, it } from "vitest";
import { providerShowsActivity, showsWaiting } from "./activity";

describe("providerShowsActivity", () => {
  it("badges provider cards but never a plain shell", () => {
    expect(providerShowsActivity("codex")).toBe(true);
    expect(providerShowsActivity("claude")).toBe(true);
    expect(providerShowsActivity("terminal")).toBe(false);
  });
});

describe("showsWaiting", () => {
  it("is true only for a provider card sitting at a prompt", () => {
    expect(showsWaiting("codex", "waiting")).toBe(true);
    expect(showsWaiting("codex", "busy")).toBe(false);
    expect(showsWaiting("codex", "idle")).toBe(false);
    expect(showsWaiting("codex", undefined)).toBe(false);
  });

  it("stays quiet for shells — an idle `$` prompt is not a provider wait", () => {
    expect(showsWaiting("terminal", "waiting")).toBe(false);
  });
});
