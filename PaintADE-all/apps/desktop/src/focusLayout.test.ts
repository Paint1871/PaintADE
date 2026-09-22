import { describe, expect, it } from "vitest";
import type { AgentCard, StoredBrowser } from "@paintade/protocol";
import { PROVIDER_ACCENT } from "@paintade/ui";
import { focusFrames, railGroups, FOCUS_CANVAS_BOTTOM, FOCUS_CANVAS_MARGIN, FOCUS_GAP, FOCUS_INSET } from "./focusLayout";

describe("focusFrames", () => {
  it("returns null for an empty canvas", () => {
    expect(focusFrames(0, 1440, 900)).toBeNull();
  });

  it("centres a single card at 76%×88% of the usable canvas", () => {
    const frames = focusFrames(1, 1440, 900);
    expect(frames).not.toBeNull();
    const { primary, rail } = frames!;
    // usable = canvas(32,32,1376,780) inset by 22 → (54,54,1332,736)
    expect(primary.width).toBeCloseTo(1332 * 0.76, 6);
    expect(primary.height).toBeCloseTo(736 * 0.88, 6);
    expect(primary.x).toBeCloseTo(54 + (1332 - primary.width) / 2, 6);
    expect(primary.y).toBeCloseTo(54 + (736 - primary.height) / 2, 6);
    expect(rail).toBeNull();
  });

  it("places primary left of the rail with one layout gap", () => {
    const frames = focusFrames(3, 1440, 900)!;
    const { primary, rail } = frames;
    expect(rail).not.toBeNull();
    expect(primary.x).toBeCloseTo(FOCUS_CANVAS_MARGIN + FOCUS_INSET, 6);
    expect(primary.y).toBeCloseTo(FOCUS_CANVAS_MARGIN + FOCUS_INSET, 6);
    expect(primary.width + rail!.width + FOCUS_GAP).toBeCloseTo(1440 - FOCUS_CANVAS_MARGIN * 2 - FOCUS_INSET * 2, 6);
    expect(rail!.x).toBeCloseTo(primary.x + primary.width + FOCUS_GAP, 6);
    expect(rail!.y).toBeCloseTo(primary.y, 6);
    expect(rail!.height).toBeCloseTo(primary.height, 6);
    expect(rail!.width).toBeGreaterThanOrEqual(236);
    expect(rail!.width).toBeLessThanOrEqual(320);
  });

  it("keeps the rail capped on wide viewports", () => {
    const frames = focusFrames(4, 2560, 1440)!;
    expect(frames.rail!.width).toBeLessThanOrEqual(320);
  });

  it("shrinks the rail rather than the primary below the 160px floor", () => {
    const frames = focusFrames(2, 700, 500)!;
    const { primary, rail } = frames;
    expect(primary.width).toBeGreaterThanOrEqual(1);
    expect(rail!.width).toBeGreaterThanOrEqual(1);
    expect(primary.x + primary.width + FOCUS_GAP + rail!.width)
      .toBeCloseTo(FOCUS_CANVAS_MARGIN + FOCUS_INSET + Math.max(380, 700 - FOCUS_CANVAS_MARGIN * 2) - FOCUS_INSET * 2, 6);
  });

  it("reserves the dock inset at the bottom", () => {
    const frames = focusFrames(1, 1440, 900)!;
    const bottom = frames.primary.y + frames.primary.height;
    expect(bottom).toBeLessThanOrEqual(900 - FOCUS_CANVAS_BOTTOM - FOCUS_INSET + 1);
  });
});

const agent = (id: string, provider: string): AgentCard => ({
  id,
  name: id,
  provider,
  capability: "native-mcp",
  permission: "normal",
  lifecycle: "AGENT · READY",
  detail: "",
  task_status: "",
  task_detail: "",
  workspace: null,
  frame: { x: 0, y: 0, width: 0, height: 0 },
});

const browser = (id: string): StoredBrowser => ({
  id,
  url: "https://example.com",
  title: id,
  source_name: null,
  is_local_preview: false,
  x: 0,
  y: 0,
  width: 0,
  height: 0,
  world_x: null,
  world_y: null,
  world_width: null,
  world_height: null,
});

describe("railGroups", () => {
  it("returns no groups for an empty workspace", () => {
    expect(railGroups([], [])).toEqual([]);
  });

  it("groups terminals by provider, sorted alphabetically", () => {
    const groups = railGroups(
      [agent("k", "codex"), agent("r", "claude"), agent("f", "codex")],
      [],
    );
    expect(groups.map((group) => group.key)).toEqual(["claude", "codex"]);
    expect(groups[0].items.map((item) => item.card.id)).toEqual(["r"]);
    expect(groups[1].items.map((item) => item.card.id)).toEqual(["k", "f"]);
  });

  it("keeps canvas order inside a provider group", () => {
    const groups = railGroups(
      [agent("z", "grok"), agent("a", "grok"), agent("m", "grok")],
      [],
    );
    expect(groups).toHaveLength(1);
    expect(groups[0].items.map((item) => item.card.id)).toEqual(["z", "a", "m"]);
  });

  it("collects browsers in a trailing research group", () => {
    const groups = railGroups([agent("k", "codex")], [browser("b1"), browser("b2")]);
    expect(groups.map((group) => group.key)).toEqual(["codex", "research"]);
    expect(groups[1].label).toBe("Research");
    expect(groups[1].items.every((item) => item.kind === "browser")).toBe(true);
  });

  it("falls back to the terminal accent for an unknown provider", () => {
    const groups = railGroups([agent("k", "mystery")], []);
    expect(groups[0].accent).toBe(PROVIDER_ACCENT.terminal);
    expect(groups[0].label).toBe("mystery");
  });
});
