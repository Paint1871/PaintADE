import { describe, expect, it } from "vitest";
import { parseDockIntent, resolveProviderShortcut } from "./intent";

// IntentParser.swift parity tests — the German cases are the phonetic/STT
// shapes the parser was built for, the English ones are the typed surface.
describe("parseDockIntent — send task (DE)", () => {
  it("parses the canonical 'Gib Pico die Aufgabe' form", () => {
    expect(parseDockIntent("Gib Pico die Aufgabe zu recherchieren", ["Piko", "Keno"]))
      .toEqual({ kind: "send", name: "Piko", text: "recherchieren" });
  });

  it("parses 'Sag Keno er soll …' with a connector", () => {
    expect(parseDockIntent("Sag Keno er soll die Tests laufen lassen", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "die Tests laufen lassen" });
  });

  it("resolves legacy pool names that are not open", () => {
    expect(parseDockIntent("Schick Marshall die Tests schreiben", []))
      .toEqual({ kind: "send", name: "Marshall", text: "die Tests schreiben" });
  });

  it("keeps the task between trigger and a late recipient", () => {
    expect(parseDockIntent("Schick das gleiche Briefing an Skye", []))
      .toEqual({ kind: "send", name: "Skye", text: "das gleiche Briefing" });
  });

  it("parses 'Gib dem Rocky den Ball' with an article before the name", () => {
    expect(parseDockIntent("Gib dem Rocky den Ball", []))
      .toEqual({ kind: "send", name: "Rocky", text: "den Ball" });
  });

  it("finds the recipient before a separable verb", () => {
    expect(parseDockIntent("Kannst du bei Marshall mal reintippen dass er die Tests prüft", []))
      .toEqual({ kind: "send", name: "Marshall", text: "die Tests prüft" });
  });

  it("routes a bare pronoun to the focused agent", () => {
    // Leading pronouns AND articles after the trigger are stripped
    // (textAfterTrigger parity), leaving the bare task.
    expect(parseDockIntent("Sag ihm die Tests", ["Keno"]))
      .toEqual({ kind: "sendFocused", text: "Tests" });
  });

  it("does not invent work for 'Gib Pico die Aufgabe' without content", () => {
    expect(parseDockIntent("Gib Pico die Aufgabe", ["Piko"])).toBeNull();
  });

  it("accepts a custom name right after the trigger", () => {
    expect(parseDockIntent("Sag Zephyrus die Wahrheit", []))
      .toEqual({ kind: "send", name: "Zephyrus", text: "die Wahrheit" });
  });
});

describe("parseDockIntent — send task (EN)", () => {
  it("parses 'Tell Pico to check the build'", () => {
    expect(parseDockIntent("Tell Pico to check the build", ["Piko"]))
      .toEqual({ kind: "send", name: "Piko", text: "check the build" });
  });

  it("parses 'give X the task to …'", () => {
    expect(parseDockIntent("Give Keno the task to review the diff", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "review the diff" });
  });

  it("parses 'ask X to …'", () => {
    expect(parseDockIntent("Ask Keno to run the tests", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "run the tests" });
  });
});

describe("parseDockIntent — negation", () => {
  it("cancels a negated send", () => {
    expect(parseDockIntent("Gib Pico nicht die Aufgabe zu recherchieren", ["Piko"]))
      .toEqual({ kind: "cancelled" });
  });

  it("cancels a negated close", () => {
    expect(parseDockIntent("Beende nicht Chase", []))
      .toEqual({ kind: "cancelled" });
  });

  it("keeps a negation after the connector as task content", () => {
    expect(parseDockIntent("Tell Chase to never push", []))
      .toEqual({ kind: "send", name: "Chase", text: "never push" });
  });
});

describe("parseDockIntent — open / focus / close / layout", () => {
  it("opens a provider in German and English", () => {
    expect(parseDockIntent("öffne codex", [])).toEqual({ kind: "open", provider: "codex", name: null });
    expect(parseDockIntent("open claude", [])).toEqual({ kind: "open", provider: "claude", name: null });
  });

  it("opens a provider under an explicit name", () => {
    expect(parseDockIntent("open claude named Rumi", []))
      .toEqual({ kind: "open", provider: "claude", name: "Rumi" });
    expect(parseDockIntent("öffne codex als Zephyrus", []))
      .toEqual({ kind: "open", provider: "codex", name: "Zephyrus" });
  });

  it("opens a plain terminal for the terminal noun", () => {
    expect(parseDockIntent("starte ein neues terminal", []))
      .toEqual({ kind: "open", provider: "terminal", name: null });
    expect(parseDockIntent("open terminal", []))
      .toEqual({ kind: "open", provider: "terminal", name: null });
  });

  it("treats 'mach X auf' as open only when the provider is the target", () => {
    expect(parseDockIntent("mach codex auf", []))
      .toEqual({ kind: "open", provider: "codex", name: null });
    expect(parseDockIntent("mach das im terminal", [])).toBeNull();
  });

  it("opens a pool-named agent without a provider word", () => {
    expect(parseDockIntent("open Skye", [])).toEqual({ kind: "open", provider: null, name: "Skye" });
  });

  it("focuses an open agent instead of opening when named", () => {
    expect(parseDockIntent("starte Keno", ["Keno"])).toEqual({ kind: "focus", name: "Keno" });
  });

  it("focuses via 'zeig'/'focus' triggers and bare names", () => {
    expect(parseDockIntent("zeig Pico", ["Piko"])).toEqual({ kind: "focus", name: "Piko" });
    expect(parseDockIntent("focus Keno", ["Keno"])).toEqual({ kind: "focus", name: "Keno" });
    expect(parseDockIntent("Piko", ["Piko"])).toEqual({ kind: "focus", name: "Piko" });
    expect(parseDockIntent("Sky bitte", ["Skye"])).toEqual({ kind: "focus", name: "Skye" });
    // A bare near-miss tolerates insertions/deletions only, not
    // substitutions — it falls through to the typed fallback.
    expect(parseDockIntent("Pico", ["Piko"])).toBeNull();
  });

  it("closes a named agent", () => {
    expect(parseDockIntent("close Keno", ["Keno"])).toEqual({ kind: "close", name: "Keno" });
    expect(parseDockIntent("beende Pico", ["Piko"])).toEqual({ kind: "close", name: "Piko" });
  });

  it("returns to the overview", () => {
    expect(parseDockIntent("zeig alle", [])).toEqual({ kind: "showAll" });
    expect(parseDockIntent("show all agents", [])).toEqual({ kind: "showAll" });
  });

  it("arranges the windows", () => {
    expect(parseDockIntent("arrange", [])).toEqual({ kind: "arrange" });
    expect(parseDockIntent("arrangiere die fenster", [])).toEqual({ kind: "arrange" });
    expect(parseDockIntent("ordne die fenster neu an", [])).toEqual({ kind: "arrange" });
  });

  it("opens a browser card", () => {
    expect(parseDockIntent("browser", [])).toEqual({ kind: "openBrowser" });
    expect(parseDockIntent("öffne den browser", [])).toEqual({ kind: "openBrowser" });
  });
});

describe("parseDockIntent — name resolution", () => {
  it("resolves a phonetic spelling of an open name", () => {
    expect(parseDockIntent("sag Ski hallo", ["Skye"]))
      .toEqual({ kind: "send", name: "Skye", text: "hallo" });
  });

  it("prefers open names over the static pool", () => {
    // "Pico" is one edit from pool name "Piko", but the open agent wins.
    expect(parseDockIntent("sag pico hallo", ["Pico"]))
      .toEqual({ kind: "send", name: "Pico", text: "hallo" });
  });

  it("ignores trigger words hiding inside longer words", () => {
    expect(parseDockIntent("Versagen ist ok", [])).toBeNull();
  });

  it("does not treat scaffolding as a recipient", () => {
    expect(parseDockIntent("gib aufgabe den text", [])).toBeNull();
  });
});

describe("parseDockIntent — non-commands", () => {
  it("returns null for small talk so it falls through to the focused agent", () => {
    expect(parseDockIntent("wie geht es dir", [])).toBeNull();
    expect(parseDockIntent("check the build", [])).toBeNull();
  });
});

describe("resolveProviderShortcut", () => {
  it("opens a provider for a bare id or label", () => {
    expect(resolveProviderShortcut("codex")).toBe("codex");
    expect(resolveProviderShortcut("Qwen")).toBe("qwen");
    expect(resolveProviderShortcut("gemini")).toBe("gemini");
  });

  it("opens a plain terminal for shell aliases", () => {
    expect(resolveProviderShortcut("shell")).toBe("terminal");
    expect(resolveProviderShortcut("zsh")).toBe("terminal");
  });

  it("rejects non-exact input", () => {
    expect(resolveProviderShortcut("codex now")).toBeNull();
    expect(resolveProviderShortcut("")).toBeNull();
  });
});
