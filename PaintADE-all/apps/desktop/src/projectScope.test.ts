import { describe, expect, it } from "vitest";
import { agentVisibleInProject, normalizeProjectPath } from "./projectScope";

describe("agentVisibleInProject (ProjectWindowScope parity)", () => {
  it("shows every card on the projectless default page", () => {
    expect(agentVisibleInProject(undefined, null)).toBe(true);
    expect(agentVisibleInProject("/tmp/work", null)).toBe(true);
  });

  it("shows only the selected project's cards on a project page", () => {
    expect(agentVisibleInProject("/tmp/work", "/tmp/work")).toBe(true);
    expect(agentVisibleInProject("/tmp/other", "/tmp/work")).toBe(false);
    expect(agentVisibleInProject(undefined, "/tmp/work")).toBe(false);
  });

  it("normalizes separators, trailing slashes and case like the host", () => {
    expect(normalizeProjectPath("/Tmp/Work/")).toBe("/tmp/work");
    expect(normalizeProjectPath("C:\\Users\\Paintade\\")).toBe("c:/users/paintade");
    expect(agentVisibleInProject("/tmp/work/", "/tmp/work")).toBe(true);
    expect(agentVisibleInProject("/tmp/WORK", "/tmp/work")).toBe(true);
  });

  it("keeps managed git worktrees on their parent project page", () => {
    // `<repo>/.paintade/worktrees/<slug>` scopes to <repo> — same strip as
    // `worktree::scope_path` in paintade-core.
    expect(
      agentVisibleInProject("/tmp/work/.paintade/worktrees/keno", "/tmp/work"),
    ).toBe(true);
    expect(
      agentVisibleInProject("C:\\Repo\\.paintade\\worktrees\\keno", "c:/repo"),
    ).toBe(true);
    expect(
      agentVisibleInProject("/tmp/work/.paintade/worktrees/keno", "/tmp/other"),
    ).toBe(false);
    // A nested path below the worktree root does not strip mid-path.
    expect(
      agentVisibleInProject("/tmp/work/.paintade/worktrees/keno/sub", "/tmp/work"),
    ).toBe(false);
    // A directory merely named .paintade is not a worktree.
    expect(agentVisibleInProject("/tmp/work/.paintade", "/tmp/work")).toBe(false);
  });

  it("strips correctly under non-ASCII prefixes", () => {
    // Unicode lowercasing can change string length ("İ".toLowerCase() is
    // two code units) — a match index taken from a transformed copy would
    // misalign the slice. The marker compare must not shift the boundary.
    expect(
      agentVisibleInProject("/Users/İnanç/repo/.paintade/worktrees/keno", "/Users/İnanç/repo"),
    ).toBe(true);
  });
});
