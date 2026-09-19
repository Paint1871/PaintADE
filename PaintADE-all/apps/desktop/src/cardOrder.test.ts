import { describe, expect, it } from "vitest";
import type { WorkspaceSnapshot } from "@paintade/protocol";
import { cardIds, mergeCardOrder } from "./cardOrder";

const snapshot = (agents: string[], browsers: string[], editors: string[]): WorkspaceSnapshot => ({
  agents: agents.map((id) => ({ id }) as WorkspaceSnapshot["agents"][number]),
  browsers: browsers.map((id) => ({ id }) as WorkspaceSnapshot["browsers"][number]),
  editors: editors.map((id) => ({ id }) as WorkspaceSnapshot["editors"][number]),
  projects: [],
  current_project: null,
  current_project_path: null,
  focused_agent: null,
  focused_browser: null,
  persistence_ok: true,
  pty_supported: false,
});

describe("mergeCardOrder", () => {
  it("keeps raised editors in the stacking order across host snapshots", () => {
    // Regression: a snapshot rebuild that only knew agents+browsers evicted
    // editor ids from `order`, dropping a raised editor back behind them.
    const raised = mergeCardOrder(["agent-1", "editor-1"], snapshot(["agent-1"], [], ["editor-1"]));
    expect(raised).toEqual(["agent-1", "editor-1"]);
    const afterSnapshot = mergeCardOrder(raised, snapshot(["agent-1", "agent-2"], [], ["editor-1"]));
    expect(afterSnapshot.indexOf("editor-1")).toBeGreaterThan(afterSnapshot.indexOf("agent-1"));
    expect(afterSnapshot).toEqual(["agent-1", "editor-1", "agent-2"]);
  });

  it("keeps raise order, drops vanished cards and appends new cards on top", () => {
    const merged = mergeCardOrder(
      ["a", "editor-1", "b"],
      snapshot(["b"], ["browser-1"], ["editor-1"]),
    );
    expect(merged).toEqual(["editor-1", "b", "browser-1"]);
  });

  it("cardIds covers agents, browsers and editors", () => {
    expect(cardIds(snapshot(["a"], ["b"], ["e"]))).toEqual(["a", "b", "e"]);
  });
});
