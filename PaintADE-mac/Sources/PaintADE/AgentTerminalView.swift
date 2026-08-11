import AppKit
import SwiftTerm

/// Removes explicit ANSI background attributes from Codex output before it
/// reaches SwiftTerm. SwiftTerm's public color model is intentionally opaque,
/// so a transparent `nativeBackgroundColor` cannot affect a `48;...` cell
/// background after parsing. Rewriting the provider's own SGR stream keeps the
/// terminal text and foreground colors intact while letting PaintADE's pixel
/// surface show through.
struct CodexANSIBackgroundRewriter {
    private var pendingSequence: [UInt8] = []

    mutating func reset() {
        pendingSequence.removeAll(keepingCapacity: true)
    }

    mutating func rewrite(_ input: ArraySlice<UInt8>) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(input.count)

        for byte in input {
            consume(byte, into: &output)
        }
        return output
    }

    private mutating func consume(_ byte: UInt8, into output: inout [UInt8]) {
        if pendingSequence.isEmpty {
            if byte == 0x1B {
                pendingSequence = [byte]
            } else {
                output.append(byte)
            }
            return
        }

        if pendingSequence.count == 1 {
            if byte == 0x5B { // CSI introducer: ESC [
                pendingSequence.append(byte)
            } else {
                output.append(contentsOf: pendingSequence)
                pendingSequence.removeAll(keepingCapacity: true)
                consume(byte, into: &output)
            }
            return
        }

        pendingSequence.append(byte)
        guard byte >= 0x40 && byte <= 0x7E else {
            // A malformed/unbounded control sequence must never become a
            // memory sink. Preserve it verbatim and resume normal output.
            if pendingSequence.count > 256 {
                output.append(contentsOf: pendingSequence)
                pendingSequence.removeAll(keepingCapacity: true)
            }
            return
        }

        if byte == 0x6D { // SGR
            output.append(contentsOf: Self.rewriteSGR(pendingSequence))
        } else {
            output.append(contentsOf: pendingSequence)
        }
        pendingSequence.removeAll(keepingCapacity: true)
    }

    private static func rewriteSGR(_ sequence: [UInt8]) -> [UInt8] {
        guard sequence.count >= 3 else { return sequence }
        let body = String(decoding: sequence[2..<(sequence.count - 1)], as: UTF8.self)
        guard !body.isEmpty else { return sequence }

        let rawParameters = body.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        var parameters: [String] = []
        parameters.reserveCapacity(rawParameters.count)

        var index = 0
        while index < rawParameters.count {
            let parameter = rawParameters[index]
            let colonParts = parameter.split(separator: ":", omittingEmptySubsequences: false)
            if parameter.contains(":"),
               let first = Int(colonParts.first ?? ""), first == 48 {
                // Colon form: 48:5:n or 48:2:r:g:b.
                index += 1
                continue
            }

            guard let code = Int(parameter) else {
                parameters.append(parameter)
                index += 1
                continue
            }

            switch code {
            case 40...49, 100...107:
                // 40–49 and 100–107 are the ANSI background/reset family.
                if code == 48 {
                    if index + 1 < rawParameters.count,
                       rawParameters[index + 1] == "5" {
                        index += 3 // 48;5;n
                    } else if index + 1 < rawParameters.count,
                              rawParameters[index + 1] == "2" {
                        index += 5 // 48;2;r;g;b
                    } else {
                        index += 1
                    }
                } else {
                    index += 1
                }
            default:
                parameters.append(parameter)
                index += 1
            }
        }

        guard !parameters.isEmpty else { return [] }
        return Array("\u{001B}[\(parameters.joined(separator: ";"))m".utf8)
    }
}

/// A terminal view that launches a provider CLI through a bootstrap shell once
/// the shell is alive and has started drawing its prompt. The handoff uses
/// `exec`, so the provider becomes the PTY root and an unexpected provider exit
/// cannot leave a healthy-looking shell behind. For provider CLIs we then wait
/// for the provider's *own* first output before releasing queued work. A shell
/// prompt proves only that zsh is ready, not that `codex`, `agy`, etc. is.
final class AgentTerminalView: LocalProcessTerminalView {
    private var launchCommand: String?
    private var codexANSIRewriter = CodexANSIBackgroundRewriter()
    private var readiness = ProviderLaunchReadiness()
    /// Captured immediately after forkpty. This pins process-tree cleanup to
    /// the exact shell instance, not merely a PID that macOS may later reuse.
    private var rootProcessStart: String?
    private var rootProcessPID: Int32?
    private var rootIdentityGeneration = 0
    private var providerLaunchTimeoutWork: DispatchWorkItem?
    static let providerLaunchTimeout: TimeInterval = 30
    var onImageDrop: ((URL) -> Bool)?
    private var isImageDropTarget = false

    /// SwiftTerm draws over a photo-backed desktop. Opt out of AppKit's opaque
    /// compositing path so its intentionally translucent background can reveal
    /// the glass/window layers underneath.
    override var isOpaque: Bool { false }

    /// Codex paints its editor/composer as a full-width ANSI background row.
    /// That row is meaningful inside a conventional opaque terminal, but it
    /// reads as a gray stripe when the terminal is composited over PaintADE's
    /// pixel surface. Keep this narrowly scoped to Codex; other providers may
    /// use full-width background rows as part of their own UI.
    private var shouldRewriteCodexBackgrounds: Bool {
        launchCommand?.localizedCaseInsensitiveContains("codex") == true
    }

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

    func installImageDropSupport() {
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let url = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self])?.first as? URL,
              PaintADEImageArtifactStore.isImage(url) else {
            return []
        }
        isImageDropTarget = true
        layer?.borderWidth = 1.5
        layer?.borderColor = Theme.cursor.withAlphaComponent(0.72).cgColor
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        isImageDropTarget = false
        layer?.borderWidth = 0
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer {
            isImageDropTarget = false
            layer?.borderWidth = 0
        }
        guard let url = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self])?.first as? URL,
              PaintADEImageArtifactStore.isImage(url) else {
            return false
        }
        return onImageDrop?(url) ?? false
    }

    /// SwiftTerm reapplies its native layer colour during some layout passes.
    /// Keep the backing layer clear so the dark-mode default cell plane cannot
    /// turn back into an opaque rectangle after a resize or font recalculation.
    override func layout() {
        super.layout()
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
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
    var onProviderLaunchTimeout: (() -> Void)?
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
        providerLaunchTimeoutWork?.cancel()
        providerLaunchTimeoutWork = nil
        codexANSIRewriter.reset()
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
        rootProcessPID = process.shellPid
        rootProcessStart = nil
        rootIdentityGeneration += 1
        let generation = rootIdentityGeneration
        let pid = process.shellPid
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // forkpty can publish the child a few scheduling turns after
            // returning. Retry for a bounded 1.5s without blocking AppKit.
            for _ in 0..<30 {
                if let start = ProcessTreeTermination.startTime(for: pid) {
                    DispatchQueue.main.async {
                        guard let self, self.rootIdentityGeneration == generation,
                              self.rootProcessPID == pid else { return }
                        self.rootProcessStart = start
                    }
                    return
                }
                usleep(50_000)
            }
            NSLog("[PTY] root process identity unavailable for pid \(pid); direct-child cleanup fallback remains armed")
        }
    }

    func cancelProviderLaunchTimeout() {
        providerLaunchTimeoutWork?.cancel()
        providerLaunchTimeoutWork = nil
    }

    /// Arms the complete startup handshake deadline, including the initial
    /// shell prompt. This is called immediately after forkpty; otherwise a
    /// shell that never produces a prompt could wait forever before the
    /// provider-specific timer is reached.
    func beginProviderLaunchTimeout() {
        guard launchCommand?.isEmpty == false, !providerHasLaunched else { return }
        scheduleProviderLaunchTimeout()
    }

    /// Stop a provider session as a tree, not just its interactive shell.
    /// `LocalProcessTerminalView.terminate()` owns PTY cleanup and sends the
    /// final signal to the shell; we first end the currently attached
    /// provider/MCP descendants while they are still discoverable by PPID.
    func terminateProcessTree() {
        let pid = rootProcessPID ?? process.shellPid
        if let rootProcessStart {
            guard ProcessTreeTermination.isCurrent(pid: pid, expectedStart: rootProcessStart) else { return }
            ProcessTreeTermination.terminateDescendants(of: pid, expectedRootStart: rootProcessStart)
            terminate()
            return
        }
        guard ProcessTreeTermination.isDirectChildOfCurrentProcess(pid) else {
            NSLog("[PTY] refusing unpinned process cleanup for pid \(pid)")
            return
        }
        ProcessTreeTermination.terminateDescendants(
            of: pid,
            expectedRootStart: nil,
            requireDirectChild: true
        )
        terminate()
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        let output = String(decoding: slice, as: UTF8.self)
        onOutput?(slice)
        let renderSlice = shouldRewriteCodexBackgrounds
            ? ArraySlice(codexANSIRewriter.rewrite(slice))
            : slice
        super.dataReceived(slice: renderSlice)
        switch readiness.receivedOutput(output) {
        case .none:
            if providerHasLaunched {
                observeProviderOutput(output)
            }
            break
        case .ready:
            cancelProviderLaunchTimeout()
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
                let ptyCommand = ProviderDelivery.commandForPTY(command) ?? command
                // Move the readiness state first: `exec` can produce the
                // provider's first prompt immediately, before `send` returns
                // on a fast local CLI.  Any output observed in that window
                // must be evaluated as provider output, not discarded while
                // the state still says `waitingToSendProvider`.
                self.readiness.providerCommandDidSend()
                self.process.send(data: ArraySlice(Array((ptyCommand + "\n").utf8)))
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

    /// Insert a user-facing reference without submitting it and without
    /// consuming the automatic-input permit. Manual image drops use this
    /// path so the user can continue composing a prompt in the provider TUI;
    /// it is deliberately not a peer wake-up or an app-authored task.
    @discardableResult
    func insertUserText(_ text: String) -> Bool {
        guard !text.isEmpty, providerHasLaunched || launchCommand == nil else { return false }
        process.send(data: ArraySlice(Array(text.utf8)))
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

    private func scheduleProviderLaunchTimeout() {
        cancelProviderLaunchTimeout()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.providerHasLaunched, self.launchCommand?.isEmpty == false else { return }
            self.onProviderLaunchTimeout?()
        }
        providerLaunchTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.providerLaunchTimeout, execute: timeout)
    }

    deinit {
        providerLaunchTimeoutWork?.cancel()
        rootIdentityGeneration += 1
    }
}
