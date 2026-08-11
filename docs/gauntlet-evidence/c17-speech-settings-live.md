# C17 speech settings live run

Date: 2026-08-11

The current signed debug bundle was copied to an isolated bundle identifier
and support root. The run started with `voiceInterfaceEnabled=true`,
`sttEngine=grok`, and `ttsEngine=off`, without using normal PaintADE defaults
or workspace data.

Visible runtime evidence:

- Overview showed `Voice controls on`, `Speech output: Off`, `Realtime:
  Available`, and a connected Grok OAuth state.
- Voice settings showed `Speech input: Grok STT`, `Output: Off`, and the
  independent `Text only` / `Voice controls` interaction choices.
- Selecting `Text only` changed the live status to `Realtime: Disabled` and
  hid the microphone/Grok controls.
- Selecting `Voice controls` again restored `Realtime: Available` while
  keeping `Speech input: Grok STT` and `Output: Off` unchanged.

The run intentionally produced no spoken content and no TTS audio. Provider
selection, local/on-device fallback, bounded transcription, microphone
permission, and TTS provider behavior remain source/test-verified; the live
captures prove the independent settings state transition and the native
Realtime availability presentation.
