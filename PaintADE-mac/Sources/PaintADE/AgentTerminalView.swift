import AppKit
import SwiftTerm

/// A terminal view that launches a provider CLI inside its shell once the shell is
/// alive and has started drawing its prompt. For provider CLIs we then wait for
/// the provider's *own* first output before releasing queued work. A shell
/// prompt proves only that zsh is ready, not that `codex`, `agy`, etc. is.
final class AgentTerminalView: LocalProcessTerminalView {
    private var launchCommand: String?
    private var readiness = ProviderLaunchReadiness()
    /// Captured immediately after forkpty. This pins process-tree cleanup to
    /// the exact shell instance, not merely a PID that macOS may later reuse.
    private var rootProcessStart: String?

    /// SwiftTerm draws over a photo-backed desktop. Opt out of AppKit's opaque
    /// compositing path so its intentionally translucent background can reveal
    /// the glass/window layers underneath.
    override var isOpaque: Bool { false }

    /// Keeps glyphs fully opaque while making only SwiftTerm's *default cell
    /// background* translucent. SwiftTerm maps that default through
    /// `nativeBackgroundColor` (including alpha); its backing CALayer must be
    /// cleared separately or it paints a black slab underneath every cell.
    func applyTextPreservingGlass(background: NSColor) {
        nativeBackgroundColor = background
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.opacity = 1
        alphaValue = 1
    }

    /// Fired once the plain shell is ready, or once the launched provider CLI
    /// has emitted its first output.
    var onLaunchSent: (() -> Void)?
    /// Raw PTY output, mirrored for the TerminalRecorder (status answers).
    var onOutput: ((ArraySlice<UInt8>) -> Void)?
    /// Changes whenever the provider's visible terminal state crosses a
    /// conservative input boundary.  This is separate from launch readiness:
    /// a CLI can be launched yet busy rendering/tool-calling.
    var onInputReadinessChanged: ((Bool) -> Void)?
    private var providerHasLaunched = false
    private var automaticInputPermit = ProviderInputPermit()
    private var promptEvidence = ProviderPromptEvidence()
    /// OpenCode paints static shortcut chrome while a model/tool call is
    /// running. Its DEC cursor visibility is a stronger terminal-level fact
    /// than those words, so later automatic input requires the visible editor
    /// cursor as well as a fresh structured prompt signature.
    private var terminalCursorIsVisible = true
    private var requiresVisibleCursorForAutomaticInput = false
    private var promptEpoch = 0
    private var settledPromptWork: DispatchWorkItem?
    /// A recurring TUI footer can look like a prompt while the provider is
    /// still rendering.  Require a short quiet window before it becomes a
    /// usable input permit.
    private let promptQuietPeriod: TimeInterval = 0.75

    /// nil = plain shell (no CLI to launch).
    func setLaunchCommand(_ command: String?) {
        launchCommand = command
        readiness.configure(command: command)
        promptEvidence.reset()
        requiresVisibleCursorForAutomaticInput = command?.lowercased().contains("opencode") == true
    }

    override func showCursor(source: Terminal) {
        super.showCursor(source: source)
        terminalCursorIsVisible = true
    }

    override func hideCursor(source: Terminal) {
        super.hideCursor(source: source)
        terminalCursorIsVisible = false
    }

    func captureRootProcessIdentity() {
        // `forkpty` returns before `ps` necessarily observes the child. A
        // short bounded retry avoids downgrading normal shutdown to an
        // unpinned PID while keeping card launch responsive.
        for _ in 0..<5 {
            if let start = ProcessTreeTermination.startTime(for: process.shellPid) {
                rootProcessStart = start
                return
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// Stop a provider session as a tree, not just its interactive shell.
    /// `LocalProcessTerminalView.terminate()` owns PTY cleanup and sends the
    /// final signal to the shell; we first end the currently attached
    /// provider/MCP descendants while they are still discoverable by PPID.
    func terminateProcessTree() {
        // `LocalProcess.terminate()` blindly signals its numeric shellPid.
        // Do not invoke it unless that PID still proves to be the exact
        // forkpty shell we launched; an exited/recycled PID must never cause
        // PaintADE to signal a different user's process.
        guard ProcessTreeTermination.isCurrent(pid: process.shellPid, expectedStart: rootProcessStart) else { return }
        ProcessTreeTermination.terminateDescendants(of: process.shellPid, expectedRootStart: rootProcessStart)
        terminate()
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        let output = String(decoding: slice, as: UTF8.self)
        onOutput?(slice)
        super.dataReceived(slice: slice)
        switch readiness.receivedOutput(output) {
        case .none:
            if providerHasLaunched {
                observeProviderOutput(output)
            }
            break
        case .ready:
            providerHasLaunched = true
            _ = automaticInputPermit.observePrompt()
            notifyInputReadiness(true)
            notifyReady()
        case .sendProviderCommand:
            // Let the shell finish painting its prompt before inserting the
            // provider command. Output during this tiny window is ignored by
            // ProviderLaunchReadiness until the command is physically sent.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, let command = self.launchCommand, !command.isEmpty else { return }
                self.process.send(data: ArraySlice(Array((command + "\n").utf8)))
                self.readiness.providerCommandDidSend()
            }
        }
    }

    /// True once the provider CLI has been observed past launch (not merely zsh).
    var hasProviderLaunched: Bool { providerHasLaunched }

    /// Send a programmatic task nudge only when the owning controller has
    /// observed a fresh provider prompt.  Consume that permit before writing
    /// so two assignments can never land in the same editor.
    /// Returns true only when a currently live prompt permit was consumed.
    /// A stale UI readiness callback must be harmless: it is not permission
    /// to write into the PTY after newer provider output made the editor busy.
    @discardableResult
    func sendAutomaticInput(_ text: String) -> Bool {
        guard automaticInputPermit.consume() else { return false }
        writeProgrammaticInput(text)
        return true
    }

    /// Board / lead-wake path: modern Codex/Claude TUIs repaint footers
    /// continuously, so the quiet-period permit often never re-arms. Once the
    /// provider has launched, board envelopes must still reach the PTY —
    /// otherwise the card strip shows work the CLI never saw (user-visible bug).
    @discardableResult
    func forceSendInput(_ text: String) -> Bool {
        guard providerHasLaunched || launchCommand == nil else { return false }
        _ = automaticInputPermit.consume()
        writeProgrammaticInput(text)
        return true
    }

    private func writeProgrammaticInput(_ text: String) {
        promptEpoch += 1
        promptEvidence.reset()
        settledPromptWork?.cancel()
        settledPromptWork = nil
        notifyInputReadiness(false)
        // Codex's TUI treats a large text+CR burst like pasted composer text:
        // the visible line appears, but the CR is not interpreted as Submit.
        // Send the payload first and the physical Return as a separate PTY
        // event so automatic peer/task wake-ups behave like a real key press.
        if text.hasSuffix("\r") {
            let payload = String(text.dropLast())
            if !payload.isEmpty {
                process.send(data: ArraySlice(Array(payload.utf8)))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self else { return }
                self.process.send(data: ArraySlice([UInt8(ascii: "\r")]))
            }
        } else {
            process.send(data: ArraySlice(Array(text.utf8)))
        }
    }

    private func observeProviderOutput(_ output: String) {
        promptEpoch += 1
        let epoch = promptEpoch
        // A previous prompt's visible chrome is not proof that the editor
        // stays usable after new provider output. OpenCode keeps its footer
        // on screen while thinking; reset old evidence before processing a
        // chunk that invalidates a scheduled or live permit.
        let invalidatedCandidate = settledPromptWork != nil
        settledPromptWork?.cancel()
        settledPromptWork = nil
        let invalidatedPermit = automaticInputPermit.observeOutput()
        if invalidatedCandidate || invalidatedPermit {
            promptEvidence.reset()
        }
        if invalidatedPermit {
            notifyInputReadiness(false)
        }
        guard promptEvidence.observe(output),
              !requiresVisibleCursorForAutomaticInput || terminalCursorIsVisible else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.providerHasLaunched, self.promptEpoch == epoch,
                  self.automaticInputPermit.observePrompt() else { return }
            self.settledPromptWork = nil
            self.notifyInputReadiness(true)
        }
        settledPromptWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + promptQuietPeriod, execute: work)
    }

    private func notifyInputReadiness(_ ready: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.onInputReadinessChanged?(ready)
        }
    }

    private func notifyReady() {
        DispatchQueue.main.async { [weak self] in self?.onLaunchSent?() }
    }
}
