import { describe, expect, it } from "vitest";
import { isWebUrl, resolveBrowserInput } from "./browserNav";

describe("resolveBrowserInput", () => {
  it("keeps explicit web URLs", () => {
    expect(resolveBrowserInput("https://example.com/a?b=1")).toBe("https://example.com/a?b=1");
    expect(resolveBrowserInput("http://localhost:3000/dev")).toBe("http://localhost:3000/dev");
  });
  it("rejects non-web schemes", () => {
    expect(resolveBrowserInput("file:///etc/passwd")).toBeNull();
    expect(resolveBrowserInput("javascript:alert(1)")).toBeNull();
    expect(resolveBrowserInput("mailto:a@b.c")).toBeNull();
    expect(resolveBrowserInput("ftp://example.com")).toBeNull();
  });
  it("coerces bare names to https", () => {
    expect(resolveBrowserInput("github.com")).toBe("https://github.com");
    expect(resolveBrowserInput("docs.rs/crate/tauri")).toBe("https://docs.rs/crate/tauri");
  });
  it("turns plain language into a Google query", () => {
    expect(resolveBrowserInput("paintade review notes")).toBe(
      "https://www.google.com/search?q=paintade%20review%20notes",
    );
    expect(resolveBrowserInput("  two  words ")).toBe(
      "https://www.google.com/search?q=two%20%20words",
    );
  });
  it("rejects empty input", () => {
    expect(resolveBrowserInput("")).toBeNull();
    expect(resolveBrowserInput("   ")).toBeNull();
  });
  it("rejects web URLs without a host", () => {
    expect(isWebUrl("https://")).toBe(false);
    expect(isWebUrl("notaurl")).toBe(false);
  });
});
