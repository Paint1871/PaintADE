import { describe, expect, it } from "vitest";
import { quoteDroppedPath } from "./shellQuote";
import { fuzzyMatch } from "./intent";

describe("quoteDroppedPath", () => {
  it("single-quotes POSIX paths and escapes embedded quotes", () => {
    expect(quoteDroppedPath("/a b/it's", false)).toBe("'/a b/it'\\''s'");
  });
  it("double-quotes Windows paths so & stays literal", () => {
    expect(quoteDroppedPath("C:\\a & b\\c.txt", true)).toBe('"C:\\a & b\\c.txt"');
  });
  it("refuses Windows paths that still expand inside double quotes", () => {
    for (const bad of ["C:\\100%\\x", "C:\\a!b", "C:\\a^b", "C:\\$x", "C:\\a`b"]) {
      expect(quoteDroppedPath(bad, true)).toBeNull();
    }
  });
});

describe("fuzzyMatch ties", () => {
  it("rejects an equidistant tie instead of picking the first name", () => {
    expect(fuzzyMatch("kena", ["Keno", "Kent"])).toBeNull();
  });
  it("still resolves a unique closest name", () => {
    expect(fuzzyMatch("kena", ["Keno", "Rocky"])).toBe("Keno");
  });
});
