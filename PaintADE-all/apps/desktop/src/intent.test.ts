import { describe, expect, it } from "vitest";
import { parseDockIntent, phoneticsResolve, resolveProviderShortcut } from "./intent";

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

  it("does not treat 'whenever' as a negation", () => {
    // Word-boundary matching: "whenever" embeds "never" but is not one.
    expect(parseDockIntent("Tell Chase whenever you can fix it", ["Chase"]))
      .toEqual({ kind: "send", name: "Chase", text: "whenever you can fix it" });
  });

  it("keeps a negation after the spec colon as task content", () => {
    // The colon ends the command spec — "don't" inside the body is what the
    // user wants sent or stored, not a cancel signal.
    expect(parseDockIntent("Tell Keno: don't push", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "don't push" });
    expect(parseDockIntent("remember: don't push on Fridays", []))
      .toEqual({ kind: "remember", key: "note.don-t-push-on-fridays", value: "don't push on Fridays" });
  });

  it("still cancels a negation before the spec colon", () => {
    expect(parseDockIntent("don't tell Keno: push", ["Keno"]))
      .toEqual({ kind: "cancelled" });
  });
});

describe("parseDockIntent — open / focus / close / layout", () => {
  it("opens a provider in German and English", () => {
    expect(parseDockIntent("öffne codex", [])).toEqual({ kind: "open", provider: "codex", name: null, task: null });
    expect(parseDockIntent("open claude", [])).toEqual({ kind: "open", provider: "claude", name: null, task: null });
    expect(parseDockIntent("open devin", [])).toEqual({ kind: "open", provider: "devin", name: null, task: null });
    expect(parseDockIntent("devin: check the build", []))
      .toEqual({ kind: "open", provider: "devin", name: null, task: "check the build" });
  });

  it("opens a provider under an explicit name", () => {
    expect(parseDockIntent("open claude named Rumi", []))
      .toEqual({ kind: "open", provider: "claude", name: "Rumi", task: null });
    expect(parseDockIntent("öffne codex als Zephyrus", []))
      .toEqual({ kind: "open", provider: "codex", name: "Zephyrus", task: null });
  });

  it("opens a plain terminal for the terminal noun", () => {
    expect(parseDockIntent("starte ein neues terminal", []))
      .toEqual({ kind: "open", provider: "terminal", name: null, task: null });
    expect(parseDockIntent("open terminal", []))
      .toEqual({ kind: "open", provider: "terminal", name: null, task: null });
  });

  it("treats 'mach X auf' as open only when the provider is the target", () => {
    expect(parseDockIntent("mach codex auf", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: null });
    expect(parseDockIntent("mach das im terminal", [])).toBeNull();
  });

  it("opens a pool-named agent without a provider word", () => {
    expect(parseDockIntent("open Skye", [])).toEqual({ kind: "open", provider: null, name: "Skye", task: null });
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

describe("parseDockIntent — spawn with first task", () => {
  it("parses 'provider: task' as spawn with an initial assignment", () => {
    expect(parseDockIntent("codex: fix the failing tests", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: "fix the failing tests" });
    expect(parseDockIntent("claude: review the diff", []))
      .toEqual({ kind: "open", provider: "claude", name: null, task: "review the diff" });
  });

  it("parses 'open provider: task' the same way", () => {
    expect(parseDockIntent("open grok: summarize the logs", []))
      .toEqual({ kind: "open", provider: "grok", name: null, task: "summarize the logs" });
  });

  it("keeps the explicit name with a task", () => {
    expect(parseDockIntent("open codex named Rex: check the build", []))
      .toEqual({ kind: "open", provider: "codex", name: "Rex", task: "check the build" });
  });

  it("accepts provider aliases and the terminal head", () => {
    expect(parseDockIntent("kodex: run lint", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: "run lint" });
    expect(parseDockIntent("shell: ls -la", []))
      .toEqual({ kind: "open", provider: "terminal", name: null, task: "ls -la" });
  });

  it("does not steal 'tell <open agent>: task' from the send path", () => {
    expect(parseDockIntent("tell Keno: check the build", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "check the build" });
  });

  it("delegates 'provider: task' to an open agent literally named like the provider", () => {
    // `Name: body` addresses an open agent everywhere in this grammar — a
    // card named "Codex" keeps that meaning instead of being shadowed by
    // the provider-spawn interpretation (matches `open Codex: fix it`).
    expect(parseDockIntent("Codex: fix the failing tests", ["Codex"]))
      .toEqual({ kind: "send", name: "Codex", text: "fix the failing tests" });
    expect(parseDockIntent("codex: fix the failing tests", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: "fix the failing tests" });
  });

  it("delegates 'open <open agent>: task' as a send instead of dropping it", () => {
    // The card is already open — there is nothing to spawn, so the colon
    // task routes to the agent like a typed send.
    expect(parseDockIntent("open Keno: fix the build", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "fix the build" });
  });

  it("delegates 'focus <agent>: task' the same way", () => {
    expect(parseDockIntent("focus Keno: fix the build", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "fix the build" });
  });

  it("still only focuses for a colon before the name", () => {
    expect(parseDockIntent("focus: Keno", ["Keno"]))
      .toEqual({ kind: "focus", name: "Keno" });
  });

  it("still fails a non-provider colon head honestly", () => {
    // "keno: fix it" stays on the Name: body fallback (null intent), not a
    // guessed provider.
    expect(parseDockIntent("zephyrus: fix it", [])).toBeNull();
  });

  it("folds a lone spec word after the colon back into the spec", () => {
    // "open: codex" is "open codex" with a stray colon — the provider word
    // must not double as the first task's text.
    expect(parseDockIntent("open: codex", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: null });
    expect(parseDockIntent("open: terminal", []))
      .toEqual({ kind: "open", provider: "terminal", name: null, task: null });
    expect(parseDockIntent("open: Skye", ["Skye"]))
      .toEqual({ kind: "focus", name: "Skye" });
  });

  it("keeps a real multi-word task after an empty spec", () => {
    // "open: fix the tests" is the colon grammar with an implied default
    // provider — the body stays the task.
    expect(parseDockIntent("open: fix the tests", []))
      .toEqual({ kind: "open", provider: null, name: null, task: "fix the tests" });
  });

  it("cancels a negated spawn-with-task", () => {
    expect(parseDockIntent("don't open codex: rm -rf build", []))
      .toEqual({ kind: "cancelled" });
  });
});

describe("parseDockIntent — reveal workspace", () => {
  it("parses 'reveal <name>'", () => {
    expect(parseDockIntent("reveal Keno", ["Keno"]))
      .toEqual({ kind: "reveal", name: "Keno" });
  });

  it("parses folder/workspace phrasings", () => {
    expect(parseDockIntent("open Keno folder", ["Keno"]))
      .toEqual({ kind: "reveal", name: "Keno" });
    expect(parseDockIntent("zeig Keno ordner", ["Keno"]))
      .toEqual({ kind: "reveal", name: "Keno" });
    expect(parseDockIntent("show Piko workspace", ["Piko"]))
      .toEqual({ kind: "reveal", name: "Piko" });
  });

  it("does not claim a plain 'open <name>' without a folder noun", () => {
    expect(parseDockIntent("open Skye", []))
      .toEqual({ kind: "open", provider: null, name: "Skye", task: null });
  });
});

describe("parseDockIntent — editor", () => {
  it("parses 'edit <file>' with a workspace path", () => {
    expect(parseDockIntent("edit src/main.ts", []))
      .toEqual({ kind: "openEditor", path: "src/main.ts" });
    expect(parseDockIntent("editor notes.md", []))
      .toEqual({ kind: "openEditor", path: "notes.md" });
  });

  it("opens an untitled editor for a bare trigger", () => {
    expect(parseDockIntent("editor", []))
      .toEqual({ kind: "openEditor", path: null });
  });

  it("strips article/politeness noise but keeps literal paths", () => {
    expect(parseDockIntent("edit a file", []))
      .toEqual({ kind: "openEditor", path: null });
    expect(parseDockIntent("edit the config", []))
      .toEqual({ kind: "openEditor", path: "config" });
    expect(parseDockIntent("edit Makefile", []))
      .toEqual({ kind: "openEditor", path: "Makefile" });
  });

  it("strips German articles the same way", () => {
    expect(parseDockIntent("bearbeite die datei", []))
      .toEqual({ kind: "openEditor", path: null });
    expect(parseDockIntent("bearbeite die config", []))
      .toEqual({ kind: "openEditor", path: "config" });
  });

  it("keeps noise words that are part of the filename", () => {
    // A leading noise word only strips as a standalone token — inside a
    // filename it is the path, not an article.
    expect(parseDockIntent("edit die-hard.md", []))
      .toEqual({ kind: "openEditor", path: "die-hard.md" });
    expect(parseDockIntent("edit the.config", []))
      .toEqual({ kind: "openEditor", path: "the.config" });
    expect(parseDockIntent("edit ~/the file", []))
      .toEqual({ kind: "openEditor", path: "~/the file" });
  });
});

describe("parseDockIntent — remember", () => {
  it("parses 'remember: <note>' under a content-derived note key", () => {
    expect(parseDockIntent("remember: the build uses pnpm", []))
      .toEqual({ kind: "remember", key: "note.the-build-uses-pnpm", value: "the build uses pnpm" });
  });

  it("splits an explicit 'key = value' pair", () => {
    expect(parseDockIntent("remember deploy = npm run deploy", []))
      .toEqual({ kind: "remember", key: "deploy", value: "npm run deploy" });
    expect(parseDockIntent("remember deploy command = npm run deploy", []))
      .toEqual({ kind: "remember", key: "deploy command", value: "npm run deploy" });
  });

  it("keeps a sentence containing '=' as one note instead of a mangled key", () => {
    expect(parseDockIntent("remember the url is x?a=b", []))
      .toEqual({ kind: "remember", key: "note.the-url-is-x-a-b", value: "the url is x?a=b" });
  });

  it("gives distinct bare notes distinct keys so they accumulate", () => {
    const first = parseDockIntent("remember: tests use vitest", []);
    const second = parseDockIntent("remember: deploy is friday", []);
    if (first?.kind !== "remember" || second?.kind !== "remember") throw new Error("expected remember");
    expect(first.key).not.toBe(second.key);
    // Repeating the same sentence dedupes onto the same key.
    expect(parseDockIntent("remember: tests use vitest", [])).toEqual(first);
  });

  it("parses 'remember that …' and the German alias", () => {
    expect(parseDockIntent("remember that the release is friday", []))
      .toEqual({ kind: "remember", key: "note.the-release-is-friday", value: "the release is friday" });
    expect(parseDockIntent("merke: tests laufen mit vitest", []))
      .toEqual({ kind: "remember", key: "note.tests-laufen-mit-vitest", value: "tests laufen mit vitest" });
  });
});

describe("parseDockIntent — colon body is task content, not a command", () => {
  // A trigger word inside the `X: body` task slot must not fire its own
  // command — the same boundary parseOpen/isNegated/parseFocus use.
  it("keeps 'remember' inside a provider task a task, not a memory write", () => {
    expect(parseDockIntent("codex: remember to run the tests", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: "remember to run the tests" });
    expect(parseDockIntent("open codex: remember the api is v2", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: "remember the api is v2" });
  });

  it("keeps 'remember' inside a delegated task to an open agent", () => {
    expect(parseDockIntent("focus Keno: remember to push", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "remember to push" });
    // `Name: body` falls through to the routed send in submitCommand.
    expect(parseDockIntent("Keno: remember the deploy", ["Keno"])).toBeNull();
  });

  it("keeps 'edit' inside a provider or delegated task", () => {
    expect(parseDockIntent("open codex: edit src/main.ts", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: "edit src/main.ts" });
    expect(parseDockIntent("focus Keno: edit the config", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "edit the config" });
    expect(parseDockIntent("Keno: edit the config", ["Keno"])).toBeNull();
  });

  it("keeps 'reveal' and folder words inside a delegated task", () => {
    expect(parseDockIntent("focus Keno: reveal the folder", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "reveal the folder" });
    expect(parseDockIntent("open Keno: reveal the folder", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "reveal the folder" });
    expect(parseDockIntent("Keno: reveal the folder", ["Keno"])).toBeNull();
    expect(parseDockIntent("open codex: reveal the folder", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: "reveal the folder" });
  });

  it("still parses the trigger when it leads the spec", () => {
    expect(parseDockIntent("reveal: Keno", ["Keno"]))
      .toEqual({ kind: "reveal", name: "Keno" });
    expect(parseDockIntent("editor: notes.md", []))
      .toEqual({ kind: "openEditor", path: "notes.md" });
    expect(parseDockIntent("remember: the build uses pnpm", []))
      .toEqual({ kind: "remember", key: "note.the-build-uses-pnpm", value: "the build uses pnpm" });
  });

  it("keeps close/arrange/browser triggers inside a delegated task", () => {
    // Regression: these parsers read the whole input, so a command word in
    // the body fired its action — "Keno: close the ticket" closed Keno.
    // Now every trigger is spec-side and `Name: body` returns null so the
    // routed send in submitCommand delivers the task instead.
    for (const input of [
      "Keno: close the ticket",
      "Keno: stop the watcher",
      "Keno: kill the orphan process",
      "Keno: check the browser console",
      "Keno: arrange the fixtures",
      "Keno: ordne die fixtures an",
    ]) {
      expect(parseDockIntent(input, ["Keno"])).toBeNull();
    }
  });

  it("delegates a 'show all' body as a task, never as the show-all command", () => {
    // "show" is also a focus trigger, so parseFocus's name+colon rule turns
    // the input into a send — either way the body reaches Keno and
    // exitFocus never fires.
    expect(parseDockIntent("Keno: show all the failing tests", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "show all the failing tests" });
    expect(parseDockIntent("Keno: zeig alle fehler", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "zeig alle fehler" });
  });

  it("converts 'close <name>: <task>' into a send like 'focus' does", () => {
    expect(parseDockIntent("close Keno: fix the build", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "fix the build" });
    expect(parseDockIntent("schließe Keno: fix den build", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "fix den build" });
    // Bare and spec-leading closes still close.
    expect(parseDockIntent("close Keno", ["Keno"]))
      .toEqual({ kind: "close", name: "Keno" });
    expect(parseDockIntent("close: Keno", ["Keno"]))
      .toEqual({ kind: "close", name: "Keno" });
    expect(parseDockIntent("close Keno:", ["Keno"]))
      .toEqual({ kind: "close", name: "Keno" });
  });

  it("keeps send verbs inside a delegated task from rerouting the send", () => {
    // Regression: the send-task trigger scanned the whole input, so
    // "Pico: tell Keno to show all" sliced a send to Keno out of the body.
    // With the trigger spec-side, "show" (a focus trigger) converts the
    // input to a send to the addressed agent — Pico gets the whole body.
    expect(parseDockIntent("Pico: tell Keno to show all", ["Pico", "Keno"]))
      .toEqual({ kind: "send", name: "Pico", text: "tell Keno to show all" });
    // Without a focus trigger in the body the intent is null and the
    // routed `Name: body` fallback delivers the task to Pico.
    for (const input of [
      "Pico: tell Keno the results",
      "Pico: sag Keno die Tests",
      "Pico: ask Keno about the build",
    ]) {
      expect(parseDockIntent(input, ["Pico", "Keno"])).toBeNull();
    }
    // A spec-led send keeps working — the recipient may sit in the body.
    expect(parseDockIntent("tell: Keno run the tests", ["Keno"]))
      .toEqual({ kind: "send", name: "Keno", text: "run the tests" });
  });

  it("does not focus a body name when the spec addresses another agent", () => {
    // Regression: parseFocus resolved its name over the whole input, so
    // "Deploy: show Skye the logs" focused Skye and dropped the task.
    // Deploy is not open — the routed fallback reports it instead.
    expect(parseDockIntent("Deploy: show Skye the logs", ["Skye"])).toBeNull();
    expect(parseDockIntent("Deploy: zeig Skye die logs", ["Skye"])).toBeNull();
    // Spec-led focus still reads its name from the body.
    expect(parseDockIntent("focus: Keno", ["Keno"]))
      .toEqual({ kind: "focus", name: "Keno" });
  });

  it("requires a body name to stand alone for spec-led close/focus", () => {
    // "close: nicht Keno" must not close Keno — the body is not just the
    // name, so nothing fires and the line falls through harmlessly.
    expect(parseDockIntent("close: nicht Keno", ["Keno"])).toBeNull();
    expect(parseDockIntent("focus: nicht Skye", ["Skye"])).toBeNull();
    expect(parseDockIntent("close: bitte Keno", ["Keno"]))
      .toEqual({ kind: "close", name: "Keno" });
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

describe("phoneticsResolve — dispatch-time rescue", () => {
  it("rescues a Germanized callsign through the phonetic tier", () => {
    // "Ski" is two edits from "Skye" — only the shared Kölner code rescues it.
    expect(phoneticsResolve("SKI", ["Skye", "Keno"])).toBe("Skye");
  });

  it("rescues a one-letter STT drift through the distance tier", () => {
    expect(phoneticsResolve("kino", ["Keno", "Tavi"])).toBe("Keno");
  });

  it("keeps exact and case-insensitive matches deterministic", () => {
    expect(phoneticsResolve("keno", ["Keno", "Kino"])).toBe("Keno");
    expect(phoneticsResolve("Kino", ["Keno", "Kino"])).toBe("Kino");
  });

  it("refuses to guess when the phonetic code is ambiguous", () => {
    // Nemi and Nemo share a code — a phonetic-only hit resolves nothing.
    expect(phoneticsResolve("nummy", ["Nemi", "Nemo"])).toBeNull();
  });

  it("rejects unrelated words and single characters", () => {
    expect(phoneticsResolve("rockt", ["Keno", "Skye"])).toBeNull();
    expect(phoneticsResolve("k", ["Keno"])).toBeNull();
  });
});

describe("parseDockIntent — non-commands", () => {
  it("returns null for small talk so it falls through to the focused agent", () => {
    expect(parseDockIntent("wie geht es dir", [])).toBeNull();
    expect(parseDockIntent("check the build", [])).toBeNull();
  });
});

describe("parseDockIntent — worktree prefix", () => {
  it("upgrades a provider:task command to a worktree spawn", () => {
    expect(parseDockIntent("wt:codex: fix the tests", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: "fix the tests", worktree: true });
    expect(parseDockIntent("worktree: open claude", []))
      .toEqual({ kind: "open", provider: "claude", name: null, task: null, worktree: true });
    expect(parseDockIntent("iso:open gemini named Rumi", []))
      .toEqual({ kind: "open", provider: "gemini", name: "Rumi", task: null, worktree: true });
  });

  it("opens a bare provider word isolated — wt:codex, wt:shell", () => {
    // The provider-shortcut fallback in the caller never sees the prefixed
    // form, so the prefix block resolves it itself.
    expect(parseDockIntent("wt: codex", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: null, worktree: true });
    expect(parseDockIntent("wt:shell", []))
      .toEqual({ kind: "open", provider: "terminal", name: null, task: null, worktree: true });
  });

  it("leaves non-open intents untouched so names like 'wt' stay addressable", () => {
    // The prefix only applies when the remainder parses as `open` —
    // otherwise the text falls through unchanged, so a card literally
    // named "wt" keeps its `Name: body` routing (null intent, handled by
    // the typed fallback downstream).
    expect(parseDockIntent("wt:check the logs", ["wt"])).toBeNull();
    // Plain opens carry no worktree flag.
    expect(parseDockIntent("codex: fix the tests", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: "fix the tests" });
  });
});

describe("parseDockIntent — prune worktrees", () => {
  it("parses the wt-prefix clean commands", () => {
    expect(parseDockIntent("wt: clean", [])).toEqual({ kind: "pruneWorktrees" });
    expect(parseDockIntent("worktree: prune", [])).toEqual({ kind: "pruneWorktrees" });
    expect(parseDockIntent("iso:cleanup", [])).toEqual({ kind: "pruneWorktrees" });
  });

  it("parses natural cleanup commands", () => {
    expect(parseDockIntent("clean worktrees", [])).toEqual({ kind: "pruneWorktrees" });
    expect(parseDockIntent("prune stale worktrees", [])).toEqual({ kind: "pruneWorktrees" });
    expect(parseDockIntent("räum die worktrees auf", [])).toEqual({ kind: "pruneWorktrees" });
  });

  it("does not fire on clean without a worktree noun or in a task body", () => {
    // No worktree noun → stays plain text (typed fallback).
    expect(parseDockIntent("clean the project", [])).toBeNull();
    // Spec-side only — "Keno: clean the worktrees" keeps its `Name: body`
    // routing (null intent, delegated by the typed fallback downstream).
    expect(parseDockIntent("Keno: clean the worktrees", ["Keno"])).toBeNull();
    // Long-form body inside the prefix still prunes.
    expect(parseDockIntent("wt: clean the worktrees", [])).toEqual({ kind: "pruneWorktrees" });
  });

  it("respects negation", () => {
    expect(parseDockIntent("don't clean the worktrees", [])).toEqual({ kind: "cancelled" });
  });
});

describe("parseDockIntent — merge worktree", () => {
  it("parses the wt-prefix merge commands", () => {
    expect(parseDockIntent("wt: merge", [])).toEqual({ kind: "mergeWorktree", slug: null });
    expect(parseDockIntent("wt: merge keno", [])).toEqual({ kind: "mergeWorktree", slug: "keno" });
    expect(parseDockIntent("worktree: merge rocky dean", []))
      .toEqual({ kind: "mergeWorktree", slug: "rocky dean" });
    expect(parseDockIntent("iso: merge the worktree", [])).toEqual({ kind: "mergeWorktree", slug: null });
  });

  it("parses natural merge commands", () => {
    expect(parseDockIntent("merge worktree", [])).toEqual({ kind: "mergeWorktree", slug: null });
    expect(parseDockIntent("merge the worktree", [])).toEqual({ kind: "mergeWorktree", slug: null });
    expect(parseDockIntent("merge worktree keno", [])).toEqual({ kind: "mergeWorktree", slug: "keno" });
  });

  it("does not fire without a worktree noun or in a task body", () => {
    expect(parseDockIntent("merge the branches", [])).toBeNull();
    expect(parseDockIntent("Keno: merge the worktree", ["Keno"])).toBeNull();
  });

  it("respects negation", () => {
    expect(parseDockIntent("don't merge the worktree", [])).toEqual({ kind: "cancelled" });
  });
});

describe("parseDockIntent — broadcast / restart / rename / export", () => {
  it("parses the broadcast colon forms", () => {
    expect(parseDockIntent("all: standup in 5 minutes", []))
      .toEqual({ kind: "sendAll", text: "standup in 5 minutes" });
    expect(parseDockIntent("broadcast: commit your work", []))
      .toEqual({ kind: "sendAll", text: "commit your work" });
    expect(parseDockIntent("all the agents: report status", []))
      .toEqual({ kind: "sendAll", text: "report status" });
    // A `Name:` route is unaffected — "Keno: all the things" is a task.
    expect(parseDockIntent("Keno: all the things", ["Keno"])).toBeNull();
  });

  it("respects broadcast negation", () => {
    expect(parseDockIntent("don't broadcast: rm -rf /", [])).toEqual({ kind: "cancelled" });
  });

  it("lets a card literally named All keep its routed form", () => {
    // `All: fix it` addresses the card (routed downstream), it must not
    // fan out to every agent — a spec of exactly the name wins over the
    // broadcast reading.
    expect(parseDockIntent("All: fix it", ["All"])).toBeNull();
    // A spec with content beyond the name is still a fanout.
    expect(parseDockIntent("all agents: fix it", ["All"]))
      .toEqual({ kind: "sendAll", text: "fix it" });
    // And without such a card the broadcast is untouched.
    expect(parseDockIntent("all: fix it", ["Keno"]))
      .toEqual({ kind: "sendAll", text: "fix it" });
  });

  it("lets a multi-word broadcast-sounding name keep its routed form", () => {
    // "all agents" reads as broadcast AND as the show-all phrase — for a
    // card literally named "All Agents" the routed form still wins.
    expect(parseDockIntent("all agents: fix it", ["All Agents"])).toBeNull();
    // A lone "all" is not the full name — the fanout still applies.
    expect(parseDockIntent("all: fix it", ["All Agents"]))
      .toEqual({ kind: "sendAll", text: "fix it" });
  });

  it("parses restart commands", () => {
    expect(parseDockIntent("restart keno", ["Keno"])).toEqual({ kind: "restart", name: "Keno" });
    expect(parseDockIntent("restart: keno", ["Keno"])).toEqual({ kind: "restart", name: "Keno" });
    // No resolvable name → typed fallback (unchanged behaviour).
    expect(parseDockIntent("restart nothing", [])).toBeNull();
  });

  it("parses rename commands", () => {
    expect(parseDockIntent("rename keno to foxtrot", ["Keno"]))
      .toEqual({ kind: "rename", name: "Keno", newName: "Foxtrot" });
    expect(parseDockIntent("rename keno foxtrot", ["Keno"]))
      .toEqual({ kind: "rename", name: "Keno", newName: "Foxtrot" });
    expect(parseDockIntent("nenne keno rocky dean", ["Keno"]))
      .toEqual({ kind: "rename", name: "Keno", newName: "Rocky dean" });
    // Articles are not part of the new display name.
    expect(parseDockIntent("rename keno to a fox", ["Keno"]))
      .toEqual({ kind: "rename", name: "Keno", newName: "Fox" });
    expect(parseDockIntent("rename keno to an owl", ["Keno"]))
      .toEqual({ kind: "rename", name: "Keno", newName: "Owl" });
    // Renaming to an open name stays a rename intent — the host answers
    // with the duplicate-name error instead of a typed fallback.
    expect(parseDockIntent("rename keno to rocky", ["Keno", "Rocky"]))
      .toEqual({ kind: "rename", name: "Keno", newName: "Rocky" });
    // An unresolvable old name is kept too — the dispatcher reports the
    // missing agent rather than typing the line into a terminal.
    expect(parseDockIntent("rename typo to rocky", ["Keno", "Rocky"]))
      .toEqual({ kind: "rename", name: "Typo", newName: "Rocky" });
    // No new name at all: the dispatcher asks for it explicitly.
    expect(parseDockIntent("rename keno to", ["Keno"]))
      .toEqual({ kind: "rename", name: "Keno", newName: "" });
  });

  it("renames cards whose names collide with stop words", () => {
    // "rename keno to all" produces a card named "All" — an exact
    // open-name hit must win over the stop-word skip, or that card can
    // never be renamed again (and the error would blame the new name).
    expect(parseDockIntent("rename all to fox", ["All", "Keno"]))
      .toEqual({ kind: "rename", name: "All", newName: "Fox" });
    expect(parseDockIntent("rename the to fox", ["The", "Keno"]))
      .toEqual({ kind: "rename", name: "The", newName: "Fox" });
    expect(parseDockIntent("rename status to fox", ["Status", "Keno"]))
      .toEqual({ kind: "rename", name: "Status", newName: "Fox" });
    // A multi-word callsign whose head is a stop word is not split.
    expect(parseDockIntent("rename in keno to fox", ["In Keno"]))
      .toEqual({ kind: "rename", name: "In Keno", newName: "Fox" });
    // Without such a card open the same words degrade as before — the
    // first content word still becomes the name slot.
    expect(parseDockIntent("rename all to fox", ["Keno"]))
      .toEqual({ kind: "rename", name: "Fox", newName: "" });
    // Names that collide with EARLIER cascade triggers stay shadowed —
    // "start" is an open trigger long before rename parses (pre-existing).
    expect(parseDockIntent("rename start to fox", ["Start", "Keno"]))
      .toEqual({ kind: "open", provider: null, name: null, task: null });
  });

  it("slices the new name after a repeated word in the old name", () => {
    // A card literally named "Fox Fox": the name scan must bind the SECOND
    // "fox" as the slice end — binding the first leaves "fox to ray"
    // inside the new name.
    expect(parseDockIntent("rename fox fox to ray", ["Fox Fox"]))
      .toEqual({ kind: "rename", name: "Fox Fox", newName: "Ray" });
    // The same twin earlier in the spec: a skipped filler word identical
    // to the name's head must not shift the slice.
    expect(parseDockIntent("rename in in keno to ray", ["In Keno"]))
      .toEqual({ kind: "rename", name: "In Keno", newName: "Ray" });
  });

  it("parses export commands", () => {
    expect(parseDockIntent("export keno", ["Keno"])).toEqual({ kind: "export", name: "Keno" });
    expect(parseDockIntent("export transcript keno", ["Keno"])).toEqual({ kind: "export", name: "Keno" });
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

describe("parseDockIntent — spoken spawn requests", () => {
  it("treats 'spawn' (English and Germanized) as an open verb", () => {
    expect(parseDockIntent("Spawne einen Codex-Agent.", ["Piko"]))
      .toEqual({ kind: "open", provider: "codex", name: null, task: null });
    expect(parseDockIntent("spawn a codex agent", ["Piko"]))
      .toEqual({ kind: "open", provider: "codex", name: null, task: null });
  });

  it("opens from polite infinitive questions only with a provider or agent noun", () => {
    expect(parseDockIntent("Kannst du einen Codex-Agent starten?", ["Piko"]))
      .toEqual({ kind: "open", provider: "codex", name: null, task: null });
    // Task prose with the same infinitive must not spawn a card.
    expect(parseDockIntent("den Server starten", ["Piko"])).toBeNull();
    expect(parseDockIntent("Piko soll den Build starten", ["Piko"])).toBeNull();
    expect(parseDockIntent("sag Piko, er soll den Server starten", ["Piko"]))
      .toEqual({ kind: "send", name: "Piko", text: "den Server starten" });
  });

  it("keeps the first task of a colon-less spawn sentence", () => {
    expect(parseDockIntent("Spawn einen Devin Subagent und gib ihm dann die Aufgabe, über Deutschland zu recherchieren.", ["Piko"]))
      .toEqual({ kind: "open", provider: "devin", name: null, task: "über Deutschland zu recherchieren" });
    expect(parseDockIntent("Starte einen Codex-Agent mit der Aufgabe, die Tests zu fixen.", []))
      .toEqual({ kind: "open", provider: "codex", name: null, task: "die Tests zu fixen" });
    expect(parseDockIntent("Erstelle einen Devin Agent, der Deutschland recherchiert.", []))
      .toEqual({ kind: "open", provider: "devin", name: null, task: "Deutschland recherchiert" });
    expect(parseDockIntent("spawn a claude agent to review the diff", []))
      .toEqual({ kind: "open", provider: "claude", name: null, task: "review the diff" });
    expect(parseDockIntent("open codex named Rex with the task fix the tests", []))
      .toEqual({ kind: "open", provider: "codex", name: "Rex", task: "fix the tests" });
  });
});
