import { describe, expect, it } from "vitest";
import { scopeWorkspacePath, worktreeSlug } from "./worktree";

// Mirrors `worktree::scope_path` / `scope_path_strips_managed_suffix` in
// paintade-core — the double implementation must agree byte-for-byte on the
// managed-worktree marker or cards silently scope to the wrong project page.
describe("scopeWorkspacePath (worktree::scope_path parity)", () => {
  it("strips a trailing managed-worktree segment", () => {
    expect(scopeWorkspacePath("/repo/.paintade/worktrees/keno")).toBe("/repo");
    expect(scopeWorkspacePath("/repo/.paintade/worktrees/keno/")).toBe("/repo");
    expect(scopeWorkspacePath("C:\\Repo\\.paintade\\worktrees\\keno")).toBe("C:\\Repo");
  });

  it("matches the marker case-insensitively but keeps the input's spelling", () => {
    expect(scopeWorkspacePath("/Repo/.PAINTADE/WORKTREES/Keno")).toBe("/Repo");
    expect(scopeWorkspacePath("/Repo/.Paintade/Worktrees/keno/")).toBe("/Repo");
  });

  it("leaves deeper paths and bare .paintade prefixes alone", () => {
    expect(
      scopeWorkspacePath("/repo/.paintade/worktrees/keno/sub"),
    ).toBe("/repo/.paintade/worktrees/keno/sub");
    expect(scopeWorkspacePath("/repo/.paintade")).toBe("/repo/.paintade");
    expect(scopeWorkspacePath("/repo")).toBe("/repo");
  });

  it("does not misalign on non-ASCII prefixes", () => {
    // İ folds to two code units under toLowerCase — matching must happen on
    // the separator-unified copy so the slice index stays on a boundary.
    expect(
      scopeWorkspacePath("/Users/İnanç/repo/.paintade/worktrees/keno"),
    ).toBe("/Users/İnanç/repo");
  });

  it("handles empty input", () => {
    expect(scopeWorkspacePath(null)).toBe("");
    expect(scopeWorkspacePath(undefined)).toBe("");
    expect(scopeWorkspacePath("")).toBe("");
    expect(scopeWorkspacePath("///")).toBe("");
  });
});

describe("worktreeSlug", () => {
  it("returns the slug of a managed worktree path", () => {
    expect(worktreeSlug("/repo/.paintade/worktrees/keno")).toBe("keno");
    expect(worktreeSlug("/repo/.paintade/worktrees/keno-2/")).toBe("keno-2");
    expect(worktreeSlug("C:\\Repo\\.paintade\\worktrees\\Tavi")).toBe("Tavi");
  });

  it("returns null for unmanaged paths", () => {
    expect(worktreeSlug("/repo")).toBeNull();
    expect(worktreeSlug("/repo/.paintade/worktrees/keno/sub")).toBeNull();
    expect(worktreeSlug(null)).toBeNull();
    expect(worktreeSlug("")).toBeNull();
  });
});
