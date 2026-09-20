---
name: paintade-windows-desktop-testing
description: Run and visually verify the real PaintADE Tauri desktop on Windows, including terminal reflow and conditional media integration.
---

# Windows desktop runtime testing

Work in `PaintADE-all`. Consult `docs/desktop-testing.md` for the hardware pass.

## Launch

- Stop the running executable before rebuilding it on Windows.
- Add the installed Rust MSVC toolchain to PATH (this environment uses `C:\ch\bin`).
- Build the frontend if changed, then `cargo build -p paintade-desktop --release --features custom-protocol`.
- Launch `target\release\paintade-desktop.exe`. A release build without `custom-protocol` can still try the Vite dev URL.
- Verify actual dock/card pixels, not just the existence of a window.
- Background Windows probes must not open visible console windows; exercise the app across multiple media polling intervals.

## Terminal and resizing

- Dismiss onboarding with Later.
- With no existing terminal, enter `terminal` in the dock and Return.
- With an existing terminal, the first search suggestion can focus the existing card instead of opening a new one. Explicitly select **Open Terminal** to spawn another.
- Do not diagnose resize failure while spotlight/focus mode is active: that mode uses computed card geometry. Exit with **Show all cards** (visible in the multi-card focus rail), then drag the bottom-right card handle.
- Run `dir`, print a long identifiable `echo` marker, shrink and expand the card, and print another marker. Verify complete text and prompt alignment.
- In GUI automation, let maximize/restore and focus changes settle before sending input.

## Media

- Check Windows audio services and sound-device availability before claiming live-media coverage.
- On server VMs, Audiosrv/AudioEndpointBuilder may be disabled and no audio device may exist. Browser video pixels alone do not prove a GSMTC session.
- A public browser video may provide a real session without login; verify the chip and actual playback state, not just optimistic play/pause UI.
- `apps/desktop/src-tauri/scripts/now-playing.ps1` is the app's actual Windows probe. Empty successful output can indicate no eligible session; mark media controls untested unless a real session is verified.

## Optional WebDriver

- PATH needs Node/pnpm, `tauri-driver`, and a WebView2-matching `msedgedriver`.
- This machine's Bash PATH already includes Node/pnpm under `C:\hostedtoolcache\node\24.0.1\x64`; PowerShell may not.
- `pnpm --filter @paintade/desktop e2e` drives the release executable.
- If session creation fails with `DevToolsActivePort file doesn't exist`, report it separately from manual rendering. Matching driver/runtime versions alone do not establish the root cause.

## Devin Secrets Needed

None for release launch, terminal, resizing, and public browser-video attempts.
Provider task, waiting/permission, and voice coverage require separately configured provider/voice authentication; do not assume it exists.
