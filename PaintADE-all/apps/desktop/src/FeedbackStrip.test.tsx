// @vitest-environment jsdom
import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";
import { FeedbackStrip, type FeedbackEntry } from "@paintade/ui";

function entry(state: string, detail = "did a thing"): FeedbackEntry {
  return { id: `e-${state}`, input: "dock input", source: "dock", state, detail, createdAt: Date.now() };
}

afterEach(cleanup);

describe("FeedbackStrip state glyphs", () => {
  it("prefixes the summary line with the state's kind glyph", () => {
    const cases: Array<[string, string]> = [
      ["failed", "✕ FAILED"],
      ["confirmation", "? CONFIRMATION"],
      ["partial", "! PARTIAL"],
      ["delivered", "→ DELIVERED"],
      ["working", "… WORKING"],
      ["cancelled", "– CANCELLED"],
      ["complete", "✓ COMPLETE"],
    ];
    for (const [state, expected] of cases) {
      const { unmount } = render(<FeedbackStrip entries={[entry(state)]} />);
      expect(screen.getByRole("button", { name: "Show command feedback" }).textContent).toMatch(
        new RegExp(`^${expected.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")} `),
      );
      unmount();
    }
  });

  it("shows the ready placeholder with no glyph when empty", () => {
    render(<FeedbackStrip entries={[]} />);
    expect(screen.getByRole("button", { name: "Show command feedback" }).textContent).toBe(
      "COMMAND FEEDBACK  ·  ready",
    );
  });
});
