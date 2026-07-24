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

Key files:

- `PaintADE-mac/Package.swift` — SwiftPM manifest (depends on SwiftTerm)
- `PaintADE-mac/Sources/PaintADE/main.swift` — app bootstrap
- `PaintADE-mac/Sources/PaintADE/AppDelegate.swift` — window/delegate setup, full-screen, menu
- `PaintADE-mac/Sources/PaintADE/DesktopBackground.swift` — full-screen background window + ambient rendering
- `PaintADE-mac/Sources/PaintADE/WindowManager.swift` — open/close/cascade windows, persistence + speech wiring
- `PaintADE-mac/Sources/PaintADE/AgentWindowController.swift` — one agent window (chrome + terminal)
- `PaintADE-mac/Sources/PaintADE/AgentTerminalView.swift` — terminal that auto-launches the provider CLI
- `PaintADE-mac/Sources/PaintADE/DockController.swift` — dock panel + items
- `PaintADE-mac/Sources/PaintADE/SessionStore.swift` — SQLite persistence for the desktop layout
- `PaintADE-mac/Sources/PaintADE/SpeechFeedback.swift` — spoken confirmations (AVSpeechSynthesizer)
- `PaintADE-mac/Sources/PaintADE/Theme.swift` — colors, accents, provider definitions, glass helper
- `PaintADE-mac/Sources/PaintADE/Windows.swift` — window/title-bar/resize-handle views

## Verified Commands

```bash
cd PaintADE-mac
swift build      # compiles
swift run        # builds + launches the app (enters full-screen)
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

- **Voice input (STT) — the big one:** push-to-talk via `SFSpeechRecognizer` + an intent parser (open / focus / close / send-task). NOTE: speech recognition + microphone need usage-description keys in an `Info.plist`, which a plain SwiftPM executable does not have. This likely requires packaging PaintADE as a proper `.app` bundle (with `NSSpeechRecognitionUsageDescription` + `NSMicrophoneUsageDescription`) before STT will work. TTS (spoken feedback) already works without this.
- Lightweight agent awareness: track latest task / status per agent (running / waiting / done) from terminal activity; answer status questions via voice.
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
