# Live gauntlet evidence

These captures were generated on 2026-08-11 from the current signed debug
bundle copied to an isolated temporary bundle identifier and support root.
They are supplemental evidence for the reviewers; they do not contain task
text, secrets, or user-workspace data.

- `c01-onboarding-live.png` — fresh empty support root, English onboarding at
  step 1 of 7.
- `c01-interrupted-relaunch-live.png` — same root after terminating the first
  run during onboarding and relaunching; onboarding is absent.
- `c01-browser-restored-after-relaunch-live.png` — the `https://example.com`
  browser card after opening it through the isolated CLI and relaunching the
  app; the card is restored.

The temporary bundle and support root were outside the repository. The normal
PaintADE defaults and workspace were not used.

## C05 provider live evidence

The following captures were generated from the same signed debug build on
2026-08-11, using a separate temporary bundle and support root:

- `c05-grok-ready-live.png` — Grok provider reached the real interactive
  composer and the card projected `AGENT · READY`.
- `c05-grok-peer-complete-live.png` — the peer wake-up was pulled by Grok;
  the durable message reached `complete`.
- `c05-grok-exit-error-live.png` — killing the isolated provider produced a
  visible `AGENT · ERROR` card with the concrete exit code, while PaintADE
  stayed open.
- `c05-gemini-cli-missing-live.png` — an isolated `/bin/sh` PTY with the
  provider CLI removed from `PATH` projected `mcp? · cli missing` after the
  shell reported `agy: not found`.

The bounded timeout and missing-CLI JSON responses are recorded without
provider account chrome in `c05-launch-failure-live.md`; the temporary
provider runs and support roots were outside the repository.

## C14 command dock live evidence

These captures come from an isolated signed bundle on 2026-08-11:

- `c14-command-search-live.png` — `⌥Space` focused the single dock field;
  the suggestion surface grew upward and selected Settings.
- `c14-settings-opened-from-search-live.png` — `Return` opened Settings from
  the selected suggestion and the same command produced a `COMPLETE · COMMAND
  SEARCH` feedback line.
- `c14-esc-closed-live.png` — `Esc` closed the Settings child window while
  leaving the dock attached to the PaintADE workspace.
- `c14-tab-autocomplete-live.png` — `Tab` completed the selected Settings
  result in the dock field.

## C16 Grok Realtime live evidence

These captures come from a separate isolated signed bundle and support root
on 2026-08-11. The run used the existing local Grok OAuth connection with
voice controls explicitly enabled; no token, account identifier, transcript,
or workspace content was copied into the repository.

- `c16-grok-realtime-start-live.png` — the native Voice toggle opened the
  Realtime surface and made the Buddy visible.
- `c16-grok-realtime-running-live.png` — the same run remained active with the
  native Voice affordance visible.
- `c16-grok-realtime-live.md` — sanitized content-free transport/audio log
  evidence from the app process.

## C17 speech settings live evidence

These captures come from an isolated signed bundle and support root on
2026-08-11. The run used voice controls explicitly enabled, Grok STT selected,
and TTS set to `Off`; no account identifier, token, transcript, or workspace
content was copied.

- `c17-voice-overview-live.png` — Overview reports Voice controls on, Speech
  output Off, Realtime Available, and Grok OAuth Connected.
- `c17-voice-settings-live.png` — Voice settings reports the selected Grok STT
  path, TTS Off, the independent Voice controls mode, and the available STT
  alternatives.
- `c17-text-only-live.png` — selecting Text only disables Realtime and hides
  voice controls while leaving the speech-path selection visible.
- `c17-voice-controls-restored-live.png` — selecting Voice controls again
  restores the runtime state and Realtime availability.

## C20 Settings and activity live evidence

These captures come from the same isolated signed bundle and support root on
2026-08-11. They contain only empty-workspace UI state.

- `c20-activity-settings-live.png` — Settings → Activity renders the
  read-only workspace view and its labelled `Open activity overview` action.
- `c20-activity-overview-live.png` — the action opens the workspace-owned
  Activity overview child window with an empty-state summary.
- `c20-settings-activity-live.md` — sanitized provenance and scope notes.

## C11 CLI and MCP live evidence

`c11-cli-mcp-live.md` records a fresh isolated signed-bundle run covering the
user CLI facade, the authenticated agent MCP stdio facade, a durable loopback
peer delivery, structured MCP results, and URL preview forwarding. Capability
tokens, account identifiers, and normal workspace data were not copied.
