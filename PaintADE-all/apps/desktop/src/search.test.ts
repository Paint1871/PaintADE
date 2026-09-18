import { describe, expect, it } from "vitest";
import { fold, fuzzyRank, fuzzyScore } from "./search";

describe("fuzzy search (FuzzyMatcher parity)", () => {
  it("folds diacritics and case", () => {
    expect(fold("Ångström ÉXTÉNT")).toBe("angstrom extent");
  });

  it("scores every candidate for an empty query", () => {
    expect(fuzzyScore("", "anything")).toBe(0);
  });

  it("returns null when the query is not a subsequence", () => {
    expect(fuzzyScore("zzz", "codex")).toBeNull();
  });

  it("prefers contiguous matches over scattered non-boundary ones", () => {
    const contiguous = fuzzyScore("codex", "codex agent")!;
    const scattered = fuzzyScore("codex", "cxoxdxexx")!;
    expect(contiguous).toBeGreaterThan(scattered);
  });

  it("rewards matches at word boundaries", () => {
    const boundary = fuzzyScore("codex", "open codex")!;
    const buried = fuzzyScore("codex", "opencodexx")!;
    expect(boundary).toBeGreaterThan(buried);
  });

  it("keeps catalog order on ties and ranks best first", () => {
    const items = ["open codex", "open claude", "codex notes"];
    const ranked = fuzzyRank("codex", items, (title) => title);
    expect(ranked[0]).toBe("codex notes");
    expect(fuzzyRank("", items, (title) => title)).toEqual(items);
  });
});
