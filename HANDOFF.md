# PaintADE Handoff

## Context

You are taking over PaintADE, a local Agent Desktop Environment for controlling cloud-based CLI agents from one **native macOS app**.

The product direction is captured in:

- `local-agent-desktop-environment-spec.md`
- `docs/architecture.md`
- `docs/mvp-roadmap.md`

Do not rewrite those docs unless the user asks. Use this handoff as the operational continuation point.

## Important: Stack Pivot

PaintADE was originally scaffolded with Tauri + React. It has been **ported to native Swift** (Mac-only is a firm constraint). The Tauri/React code has been removed from the repo. The native Swift app in `PaintADE-mac/` is now the only implementation.

Reason for the pivot: the product's identity ("a native desktop with real floating windows, terminals, and voice") is best served by native APIs, and the target users are Mac-only.

## Current Repository

- Local path: `/Users/lennox/Documents/PaintADE`
- GitHub repo: `https://github.com/Paint1871/PaintADE`
- Default branch: `main`
- Repo visibility: private

## What Exists Now

The native desktop shell is working (`PaintADE-mac/`, SwiftPM):

- Full-screen agent desktop: an ambient background window (base + soft glows + faint grid) enters native full-screen as its own Space; agent windows + dock live in that Space as auxiliary windows. No flicker on 3-finger Space switch.
- Glassmorphism: windows and dock are dark glass (`NSVisualEffectView` blur + anthracite tint, rounded, thin border); terminal background is slightly translucent.
- Freely draggable (title bar) and resizable (bottom-right corner) agent windows; each runs a real PTY shell via SwiftTerm's `LocalProcessTerminalView`.
- A floating dock with six providers: Codex, Claude, Gemini, Grok, Qwen, OpenCode.
- Provider CLI auto-launch: opening a provider starts a shell and types the provider's CLI command once the shell is ready (robust to slow `.zshrc`; falls back to a usable shell if the CLI is missing).
- Session persistence (SQLite): open windows (provider, name, position, size) are saved to `~/Library/Application Support/PaintADE/sessions.db` and restored on launch; first launch falls back to two default agents. Saves are debounced during drag/resize.
- Spoken feedback (TTS): opening/closing an agent speaks a short German confirmation via `AVSpeechSynthesizer` (no permissions needed). Restored windows stay silent.
- Agent-control primitives: `focus(name:)`, `sendTask(toName:text:)`, `closeAgent(named:)`, `agents()` on `WindowManager`; a window can write input into its PTY.
- Voice input (STT): push-to-talk via `SFSpeechRecognizer` + `AVAudioEngine` (toggle with Ctrl+Shift+Cmd+V or the Voice menu). The transcript is parsed (`IntentParser`, German + English) into an intent and executed, with a spoken confirmation. Requires the bundled app + granted mic/speech permissions.
- `.app` bundle: `PaintADE-mac/build_app.sh` assembles a signed `PaintADE.app` with an `Info.plist` carrying the mic/speech usage descriptions (required for STT).
- Headless self-test: `PaintADE --selftest` verifies the intent parser and a SQLite round-trip (22 checks).

Key files:

- `PaintADE-mac/Package.swift` — SwiftPM manifest (depends on SwiftTerm)
- `PaintADE-mac/build_app.sh` — builds the signed `PaintADE.app` bundle
- `PaintADE-mac/Sources/PaintADE/main.swift` — app bootstrap (+ `--selftest`)
- `PaintADE-mac/Sources/PaintADE/AppDelegate.swift` — window/delegate setup, full-screen, menus, voice wiring
- `PaintADE-mac/Sources/PaintADE/DesktopBackground.swift` — full-screen background window + ambient rendering
- `PaintADE-mac/Sources/PaintADE/WindowManager.swift` — open/close/cascade, persistence, agent-control primitives
- `PaintADE-mac/Sources/PaintADE/AgentWindowController.swift` — one agent window (chrome + terminal + sendInput)
- `PaintADE-mac/Sources/PaintADE/AgentTerminalView.swift` — terminal that auto-launches the provider CLI
- `PaintADE-mac/Sources/PaintADE/DockController.swift` — dock panel + items
- `PaintADE-mac/Sources/PaintADE/SessionStore.swift` — SQLite persistence for the desktop layout
- `PaintADE-mac/Sources/PaintADE/IntentParser.swift` — voice/text command -> `VoiceIntent`
- `PaintADE-mac/Sources/PaintADE/SpeechController.swift` — push-to-talk speech recognition
- `PaintADE-mac/Sources/PaintADE/VoiceCoordinator.swift` — transcript -> intent -> action -> confirmation
- `PaintADE-mac/Sources/PaintADE/SpeechFeedback.swift` — spoken confirmations (AVSpeechSynthesizer)
- `PaintADE-mac/Sources/PaintADE/SelfTest.swift` — headless parser + persistence tests
- `PaintADE-mac/Sources/PaintADE/Theme.swift` — colors, accents, provider definitions, glass helper
- `PaintADE-mac/Sources/PaintADE/Windows.swift` — window/title-bar/resize-handle views

## Verified Commands

```bash
cd PaintADE-mac
swift build                    # compiles
swift run                      # builds + launches the app (enters full-screen)
swift run PaintADE --selftest  # headless parser + persistence tests (22 checks)
./build_app.sh                 # builds the signed PaintADE.app bundle (needed for voice input)
open PaintADE.app              # launch the bundle (prompts for mic/speech permission on first dictation)
```

## Known Environment

- macOS 26.5 (arm64)
- Swift 6.3.3 (Apple)
- Xcode 26.6
- SwiftTerm resolved at 1.15.0

## Provider Commands

The dock launches these CLI commands (edit in `Theme.swift`):

| Provider | Command |
| --- | --- |
| Codex | `codex` |
| Claude | `claude` |
| Gemini | `agy` |
| Grok | `grok` |
| Qwen | `qwen` |
| OpenCode | `opencode` |

## Suggested Next Steps

- **Test + tune voice input:** the STT pipeline is built but needs a human to grant mic/speech permissions (launch `PaintADE.app`, toggle dictation with Ctrl+Shift+Cmd+V) and verify recognition quality. Likely tuning: the `IntentParser` phrasings, push-to-talk *hold* vs the current *toggle*, and a visual "listening" indicator.
- Lightweight agent awareness: track latest task / status per agent (running / waiting / done) from terminal activity; richer spoken status answers.
- Design polish: optional background image instead of the gradient; fine-tune glass transparency.
- A menu toggle to mute spoken feedback.

## Product Decisions Already Made

- Mac-only, native Swift.
- The LLMs remain cloud-based through their existing CLIs.
- The app is the control layer: windows, sessions, layouts, voice, confirmations, local state.
- Multi-agent orchestration stays lightweight at first.
- The first magic moment is voice-controlled named CLI sessions with spoken feedback.

## Repo Hygiene

Ignored (see `.gitignore`): SwiftPM build artifacts (`.build/`, `.swiftpm/`), `.DS_Store`, local env, app state DBs, IDE files.
