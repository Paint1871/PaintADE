import Foundation

/// Pure launch gate for a PTY-backed provider. A shell prompt only proves the
/// shell is alive; queued work may flow only after the provider itself has
/// produced output. This prevents a slow (or missing) CLI from receiving a
/// task in the raw shell instead of its own prompt.
struct ProviderLaunchReadiness: Equatable {
    enum Event: Equatable {
        case none
        case sendProviderCommand
        case ready
    }

    private enum State: Equatable {
        case unconfigured
        case waitingForShell
        case waitingToSendProvider
        case waitingForProviderOutput
        case ready
    }

    private var state: State = .unconfigured
    private var needsProvider = false
    /// zsh echoes `agy`, `codex`, … before the provider accepts a message.
    /// That echo is never evidence that a queued assignment is deliverable.
    private var providerCommand = ""
    private var postCommandBuffer = ""
    private var observedCommandEcho = false

    mutating func configure(command: String?) {
        needsProvider = command?.isEmpty == false
        providerCommand = Self.visibleText(command ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        postCommandBuffer = ""
        observedCommandEcho = false
        state = .waitingForShell
    }

    mutating func receivedOutput(_ rawOutput: String = "") -> Event {
        switch state {
        case .waitingForShell:
            if needsProvider {
                state = .waitingToSendProvider
                return .sendProviderCommand
            }
            state = .ready
            return .ready
        case .waitingForProviderOutput:
            let output = Self.visibleText(rawOutput)
            guard !output.isEmpty else { return .none }

            // A normal shell sends the command text back through the PTY.
            // Neither that echo nor a provider banner proves an input field
            // exists. Release queued work only on an actual interactive
            // provider prompt; otherwise the task stays safely queued and
            // eventually fails visibly rather than being pasted into a TUI
            // banner, login question, or raw shell.
            postCommandBuffer = String((postCommandBuffer + output).suffix(4_096))
            if !observedCommandEcho, !providerCommand.isEmpty,
               let range = postCommandBuffer.range(of: providerCommand, options: .caseInsensitive) {
                observedCommandEcho = true
                postCommandBuffer = String(postCommandBuffer[range.upperBound...])
            }
            if Self.hasInteractivePrompt(postCommandBuffer) {
                state = .ready
                return .ready
            }
            return .none
        case .unconfigured, .waitingToSendProvider, .ready:
            return .none
        }
    }

    mutating func providerCommandDidSend() {
        guard state == .waitingToSendProvider else { return }
        state = .waitingForProviderOutput
        postCommandBuffer = ""
        observedCommandEcho = false
    }

    private static func visibleText(_ raw: String) -> String {
        raw.replacingOccurrences(
            of: "\u{001B}\\[[0-?]*[ -/]*[@-~]",
            with: "",
            options: .regularExpression
        )
    }

    /// Cursor-addressed TUIs often draw a screen without emitting line
    /// breaks. After ANSI controls are removed, adjacent cells can therefore
    /// become `tab agentsctrl+p commands`. Collapse the remaining control
    /// whitespace for provider-owned chrome checks while keeping the stricter
    /// line-based checks below for ordinary prompts and prose.
    private static func compactVisibleText(_ raw: String) -> String {
        visibleText(raw)
            .replacingOccurrences(of: "\u{0008}", with: "")
            .replacingOccurrences(of: "\u{0007}", with: "")
            .replacingOccurrences(
                of: "\\s+",
                with: " ",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// Deliberately conservative prompt detector shared by launch and later
    /// task delivery.  A provider is allowed exactly one automatic input per
    /// observed prompt; arbitrary banner/prose output must never unlock it.
    static func hasInteractivePrompt(_ output: String) -> Bool {
        let lower = visibleText(output).lowercased()
        let compact = compactVisibleText(output)
        // Footer labels count only when they occupy a recent terminal line;
        // a model repeating the same phrase in prose must not unlock input.
        let recentLines = lower
            .split(whereSeparator: { $0.isNewline })
            .suffix(10)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // Prompt/footer forms emitted by the supported interactive CLIs. A
        // bare `>` must be at the end of a line so prose/Markdown cannot
        // unlock queued work accidentally.
        if recentLines.contains(where: {
            $0.hasPrefix("? for shortcuts") ||
            $0.hasPrefix("shift+tab:mode") ||
            $0.hasSuffix("ctrl+x:shortcuts")
        }) {
            return true
        }
        // Codex CLI (OpenAI, ~0.14x+): idle tip + model·path footer, no classic "> ".
        // Prefer line prefixes so prose "how to use /skills…" mid-paragraph stays locked.
        if recentLines.contains(where: {
            $0.hasPrefix("use /skills") ||
            ($0.hasPrefix("tip:") && ($0.contains("/fast") || $0.contains("/skills"))) ||
            // Footer e.g. "gpt-5.6-luna high/xhigh · ~/Documents/…"
            ($0.hasPrefix("gpt-") &&
                ($0.contains(" high") || $0.contains("xhigh") || $0.contains(" medium") || $0.contains(" low")) &&
                ($0.contains("·") || $0.contains("~/") || $0.contains("/documents/"))) ||
            // Header box: ">_ openai codex" / "permissions: yolo mode"
            $0.contains("openai codex") ||
            $0.hasPrefix("permissions:") && ($0.contains("yolo") || $0.contains("mode"))
        }) {
            return true
        }
        // Claude Code (~2.x): permission footer when the composer is idle.
        if recentLines.contains(where: {
            $0.hasPrefix("bypass permissions") ||
            $0.hasPrefix("shift+tab to cycle") ||
            ($0.contains("shift+tab to cycle") && $0.contains("permissions"))
        }) {
            return true
        }
        // Grok CLI keeps its prompt inside a bordered composer and exposes
        // the stable build footer instead of a line-leading `>` marker.
        // The footer is provider-owned chrome; require both its version label
        // and stable-channel marker so ordinary prose cannot unlock input.
        if recentLines.contains(where: {
            $0.contains("grok build") && $0.contains("[stable]")
        }) {
            return true
        }
        // Qwen Code 0.21 keeps a stable composer hint in the idle screen.
        // Pair it with Qwen-owned startup chrome so a model mentioning the
        // hint in ordinary output cannot unlock the terminal by itself.
        let qwenInput = compact.contains("type your message or @path/to/file")
            && (compact.contains("qwen code")
                || compact.contains("qwen3.")
                || compact.contains("shift + tab to cycle"))
        if qwenInput { return true }
        // OpenCode 1.18's OpenTUI input field has no line-leading prompt.
        // Its placeholder and footer are rendered independently, so require
        // BOTH stable pieces of chrome. A model merely discussing the phrase
        // "ask anything" must never unlock programmatic terminal input.
        // OpenTUI positions each fragment with CSI cursor coordinates, so
        // the raw stream may contain `tab agentsctrl+p commands` instead of
        // the visually separate footer lines.
        let openCodeInput = (compact.contains("ask anything...") || compact.contains("ask anything…"))
            && compact.contains("tab agents")
            && compact.contains("ctrl+p")
            && compact.contains("commands")
        if openCodeInput { return true }
        // Antigravity's Gemini surface prints its banner and then exposes a
        // bare `>` composer. The banner anchors the marker to the provider;
        // matching a naked `>` in arbitrary output remains intentionally
        // disallowed by the generic detector below.
        let antigravityInput = compact.contains("antigravity cli")
            && compact.contains("gemini")
            && compact.contains(">")
        if antigravityInput { return true }
        return lower.range(
            of: "(?m)(^|[\\r\\n])\\s*(?:>|›|❯)\\s*$",
            options: .regularExpression
        ) != nil
    }

    /// Shells phrase a missing executable differently (`command not found`
    /// versus `exec: <name>: not found`). Keep this detector narrow so a
    /// provider's ordinary startup prose cannot be mistaken for a launch
    /// failure, while still handling the shells PaintADE can use for a PTY.
    static func isMissingProviderCommandOutput(_ output: String, command: String) -> Bool {
        let lower = visibleText(output).lowercased()
        let token = command
            .split(whereSeparator: \.isWhitespace)
            .first
            .map(String.init) ?? ""
        guard !token.isEmpty else { return false }
        if lower.contains("command not found") && lower.contains(token) {
            return true
        }
        if lower.contains("\(token): not found") {
            return true
        }
        return lower.contains("no such file or directory") && lower.contains(token)
    }
}

/// Bounded prompt evidence across PTY chunks.  Modern TUIs frequently paint
/// an input placeholder and its footer in separate writes; checking each
/// fragment in isolation loses that fact.  Consumers reset after every
/// automatic write, so prior chrome can never authorize a later write.
struct ProviderPromptEvidence: Equatable {
    private var buffer = ""
    private static let maximumLength = 4_096

    mutating func observe(_ output: String) -> Bool {
        buffer = String((buffer + output).suffix(Self.maximumLength))
        return ProviderLaunchReadiness.hasInteractivePrompt(buffer)
    }

    mutating func reset() {
        buffer = ""
    }
}

/// One explicit, consumable permit for programmatic terminal input.  It
/// keeps the UI callback order irrelevant: a prompt may notify readiness more
/// than once, but only one queued message can consume that prompt.
struct ProviderInputPermit: Equatable {
    private(set) var isAvailable = false

    mutating func observePrompt() -> Bool {
        guard !isAvailable else { return false }
        isAvailable = true
        return true
    }

    mutating func observeOutput() -> Bool {
        guard isAvailable else { return false }
        isAvailable = false
        return true
    }

    mutating func consume() -> Bool {
        guard isAvailable else { return false }
        isAvailable = false
        return true
    }
}

/// PRECISE provider state for the UI — a PARALLEL field beside
/// AgentLaunchState (whose allCases stays EXACTLY [.created, .ready,
/// .failed] and still gates the one-time pendingInputs flush).
enum ProviderReadinessDetail: String, Equatable, CaseIterable {
    case starting        // PTY booting, provider not confirmed yet
    case cliMissing      // "command not found"
    case loginNeeded     // output asks for auth/login
    case awaitingInput   // the CLI sits at its prompt — ready for tasks
    case ready           // running/idle without a prompt in sight

    var label: String {
        switch self {
        case .starting: return "starting"
        case .cliMissing: return "CLI missing"
        case .loginNeeded: return "login required"
        case .awaitingInput: return "waiting for input"
        case .ready: return "ready"
        }
    }
}

/// Pure classifier — no I/O, testable headlessly. Conservative login
/// markers: substrings only, lowercased; a false login marker is cheaper
/// than a missed one, and the label is advisory display, never a gate.
enum ProviderReadiness {
    static let loginMarkers = [
        "not logged in", "please log in", "please login", "login required",
        "log in to", "authenticate", "authentication required",
        "run `codex login", "run `claude", "codex login", "claude login",
        "gemini auth", "not logged in", "please log in", "log in to",
    ]

    static func classify(
        launchState: AgentLaunchState,
        activity: AgentActivity,
        lastLine: String?
    ) -> ProviderReadinessDetail {
        switch launchState {
        case .failed:
            return .cliMissing
        case .created:
            return .starting
        case .ready:
            break
        }
        let line = (lastLine ?? "").lowercased()
        if loginMarkers.contains(where: { line.contains($0) }) {
            return .loginNeeded
        }
        if activity == .waiting {
            // The CLI sits at its prompt — exactly the state where a task
            // can be typed in safely.
            return .awaitingInput
        }
        return .ready
    }
}
