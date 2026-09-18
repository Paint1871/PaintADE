# C05 launch-failure live evidence

Generated 2026-08-11 from the current signed debug bundle, with a copied
temporary bundle identifier and isolated PaintADE support roots. The normal
PaintADE defaults and workspace were not used.

## Missing CLI

Environment: `PATH=/usr/bin:/bin SHELL=/bin/sh`.

Command:

```text
PAINTADE_APP_SUPPORT_DIR=<isolated-root> paintade peer_spawn gemini Piko --json
```

After two seconds, the user-facing bridge response was:

```json
{"capability":"unavailable","failureKind":"cli-missing","failureReason":"Gemini CLI is missing","id":"89963322-5696-4015-A753-A4A6D9C74798","name":"Piko","provider":"gemini","state":"failed"}
```

The matching screenshot is `c05-gemini-cli-missing-live.png`. The PTY showed
`sh: exec: agy: not found`, and the card remained open with the concrete
`cli missing` status.

## Bounded no-prompt timeout

With the provider present but not producing recognized interactive chrome,
the same isolated signed-bundle flow was allowed to run for the configured
30-second launch deadline. The bridge then returned:

```json
{"capability":"unavailable","failureKind":"launch-timeout","failureReason":"Gemini did not provide an interactive prompt within 30s.","id":"2A7C577E-163C-43BC-8AF9-BF5E7700AD2E","name":"Piko","provider":"gemini","state":"failed"}
```

PaintADE stayed alive after the timeout and terminated the isolated PTY.
