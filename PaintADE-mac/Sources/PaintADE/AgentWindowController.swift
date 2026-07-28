import AppKit
import SwiftTerm

/// PTY-backed interactive CLIs treat carriage return as the physical Return
/// key. A line-feed can appear in the editor without committing its prompt.
enum TerminalInput {
    static func submitting(_ text: String) -> String {
        text.hasSuffix("\r") ? text : text + "\r"
    }
}

/// Keeps a first Gemini task out of the terminal emulator entirely. Gemini's
/// `--prompt-interactive` hands the prompt to the provider at process start,
/// so a launch banner, focus change or terminal escape sequence cannot eat
/// the assignment before the provider is ready.
enum ProviderCommandBuilder {
    static func launchCommand(base: String?, providerID: String, initialPrompt: String?) -> String? {
        guard let base, !base.isEmpty else { return nil }
        guard providerID == "gemini",
              let initialPrompt,
              !initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return base
        }
        return "\(base) --prompt-interactive \(shellQuote(initialPrompt))"
    }

    /// A POSIX single-quoted literal. The prompt remains one argument even
    /// when it contains quotes, newlines or shell metacharacters.
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

final class AgentWindowController: NSObject, LocalProcessTerminalViewDelegate, NSWindowDelegate {
    let provider: Provider
    /// Stable identity for agent-to-agent addressing, independent of the
    /// visible name. Persisted with the window layout and injected into the
    /// PTY environment (PAINTADE_AGENT_ID) so bridge calls can attribute
    /// themselves exactly.
    let agentID: String
    let name: String
    /// The folder this window's shell runs in (nil = home). Persisted per
    /// window — the restore source of truth, independent of project switches.
    let workspace: String?
    /// Captured on creation: changing Settings affects only subsequently
    /// opened cards, never a running provider process.
    let permissionMode: AgentPermissionMode
    private let launchConfiguration: ProviderLaunchConfiguration
    private var initialProviderPrompt: String?
    private(set) var window: FloatingWindow!
    private var terminal: AgentTerminalView!
    private var titleLabel: NSTextField!
    private var workStatusLabel: NSTextField!
    private var titleBarHeightConstraint: NSLayoutConstraint!
    private var closeButton: WindowCloseButton!
    private var orchestratorButton: NSButton!
    private var isClosed = false
    private var expectsProviderLaunch = false
    private var didReportMissingProviderCLI = false
    private var recentLaunchOutput = ""
    private var didSendOrchestratorBriefing = false
    private var displayedCanvasScale: CGFloat = 1
    private var presentationState: AgentPresentationState = .starting
    private(set) var isOrchestrator = false
    var onClose: ((AgentWindowController) -> Void)?
    /// User-initiated close requests can be confirmed by the app shell before
    /// they terminate the underlying CLI process. Process termination itself
    /// still calls `close()` directly.
    var onCloseRequest: ((AgentWindowController) -> Void)?
    var onFrameChanged: ((AgentWindowController) -> Void)?
    var onDidBecomeKey: ((AgentWindowController) -> Void)?
    var onToggleOrchestrator: ((AgentWindowController) -> Void)?
    var onProviderUnavailable: ((AgentWindowController) -> Void)?
    /// A queued task must never remain silently "assigned" forever when a
    /// provider gets stuck during launch. The manager marks these tasks as a
    /// visible failure and keeps their original payload for a later retry.
    var onPendingInputTimedOut: ((AgentWindowController, [String]) -> Void)?
    /// Lifecycle observations for the session registry (created happens
    /// implicitly at init; ready/failed are terminal-observed best effort).
    var onLaunchStateChanged: ((AgentLaunchState) -> Void)?
    /// Emits when visible terminal activity changes so the product-level
    /// status can stay truthful without exposing raw terminal heuristics.
    var onTerminalActivityChanged: ((AgentWindowController) -> Void)?
    /// The provider is ready and a task's complete payload was physically
    /// submitted to its terminal. This is the app-owned acknowledgement
    /// boundary — not an LLM promise embedded in terminal prose.
    var onTaskInputDelivered: ((AgentWindowController, [String]) -> Void)?
    /// Builds the orchestrator contract at SEND time with the live team —
    /// wired by the WindowManager, which owns the registry.
    var orchestratorBriefingProvider: (() -> String)?

    /// Rolling tail of this agent's terminal output (status answers).
    let recorder = TerminalRecorder()
    /// The last task handed to this agent by voice — reported with status.
    var lastTask: String?
    /// The provider CLI reported missing — this card will never accept
    /// provider work in this session; new deliveries are refused.
    var isProviderMissing: Bool { didReportMissingProviderCLI }
    /// Run badge in the title bar ("R3·2" = run label + open task count);
    /// nil removes the segment (byte-identical title, pinned).
    private var runBadge: String?

    func setRunBadge(_ badge: String?) {
        guard badge != runBadge else { return }
        runBadge = badge
        setWindowTitle(missingCLI: didReportMissingProviderCLI)
    }

    func setPresentationState(_ state: AgentPresentationState) {
        guard state != presentationState else { return }
        presentationState = state
        workStatusLabel.stringValue = state.title
        workStatusLabel.textColor = state.color.withAlphaComponent(0.86)
        workStatusLabel.setAccessibilityLabel(state.accessibilityTitle)
        // Status motion is a state-change cue, never ambient decoration.
        workStatusLabel.alphaValue = 0.45
        Theme.animate(.stateChange) { [weak self] in
            self?.workStatusLabel.animator().alphaValue = 1
        }
    }
    /// Per-card capability token minted by the app's agent registry; set by
    /// the WindowManager before launch. Provider cards only — plain shells
    /// stay user-equivalent (no identity vars in their PTY).
    var agentToken: String?

    init(
        provider: Provider,
        name: String,
        agentID: String = UUID().uuidString,
        workspace: String? = nil,
        permissionMode: AgentPermissionMode = .defaultMode
    ) {
        self.provider = provider
        self.agentID = agentID
        self.name = name
        self.workspace = workspace
        self.permissionMode = permissionMode
        self.launchConfiguration = provider.launchConfiguration(for: permissionMode)
        super.init()
        build()
    }

    private func build() {
        window = FloatingWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 700, height: 440)),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.delegate = self
        window.onUserKeyDown = { [weak self] event in
            guard let self else { return }
            // Enter/Return is the explicit submit gesture across the
            // provider trust dialogs we support. Merely typing a choice does
            // not hide the amber state until it has actually been submitted.
            guard event.keyCode == 36 || event.keyCode == 76 else { return }
            self.recorder.userSubmittedDecision()
            self.terminal.clearProviderDecisionMarker()
            self.onTerminalActivityChanged?(self)
        }

        let contentView = window.contentView!

        // Card (liquid glass floating over the desktop background)
        let card = Theme.makeGlass(.card)
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)

        // Title bar (drag handle)
        let titleBar = TitleBar()
        titleBar.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(titleBar)

        closeButton = WindowCloseButton()
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.onClose = { [weak self] in
            guard let self else { return }
            if let onCloseRequest {
                onCloseRequest(self)
            } else {
                close()
            }
        }
        titleBar.addSubview(closeButton)

        orchestratorButton = NSButton(
            image: NSImage(systemSymbolName: "person.3", accessibilityDescription: "Orchestrator umschalten")!
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))!,
            target: self,
            action: #selector(toggleOrchestrator)
        )
        orchestratorButton.isBordered = false
        orchestratorButton.bezelStyle = .regularSquare
        orchestratorButton.contentTintColor = Theme.textDim.withAlphaComponent(0.72)
        orchestratorButton.toolTip = "Als Orchestrator festlegen"
        orchestratorButton.setAccessibilityLabel("Als Orchestrator festlegen")
        orchestratorButton.isHidden = provider.isPlainShell
        orchestratorButton.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(orchestratorButton)

        let providerDot = NSView()
        providerDot.wantsLayer = true
        providerDot.layer?.cornerRadius = 2.5
        providerDot.layer?.backgroundColor = provider.accent.color.withAlphaComponent(0.90).cgColor
        providerDot.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(providerDot)

        // Name and provider are styled as separate pieces of metadata rather
        // than one uniformly coloured sentence. It reads quieter and makes
        // the provider recognisable at a glance without Mac-style traffic UI.
        titleLabel = NSTextField(labelWithString: "")
        titleLabel.font = Theme.font(.agentName)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleLabel)
        setWindowTitle(missingCLI: didReportMissingProviderCLI)

        workStatusLabel = NSTextField(labelWithString: presentationState.title)
        workStatusLabel.font = Theme.font(.status)
        workStatusLabel.textColor = presentationState.color.withAlphaComponent(0.86)
        workStatusLabel.alignment = .right
        workStatusLabel.lineBreakMode = .byTruncatingTail
        workStatusLabel.setAccessibilityLabel(presentationState.accessibilityTitle)
        workStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(workStatusLabel)

        let titleDivider = NSView()
        titleDivider.wantsLayer = true
        titleDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.075).cgColor
        titleDivider.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleDivider)

        // A faint ink layer. The terminal is composited above it, so code can
        // stay legible without returning to a solid black slab.
        let scrim = NSView()
        scrim.wantsLayer = true
        scrim.layer?.backgroundColor = Theme.terminalInk.withAlphaComponent(0.10).cgColor
        scrim.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(scrim)

        // Terminal (PTY-backed)
        terminal = AgentTerminalView(frame: .zero)
        terminal.font = Theme.font(.terminal)
        terminal.nativeBackgroundColor = Theme.terminalInk
        terminal.nativeForegroundColor = Theme.text
        terminal.caretColor = Theme.cursor
        // SwiftTerm's terminal Color model drops alpha for individual cell
        // backgrounds. Compositing the complete renderer is the stable point
        // at which blank cells and ANSI-painted rows both reveal the glass.
        terminal.alphaValue = 0.86
        terminal.processDelegate = self
        terminal.onOutput = { [weak self] slice in
            guard let self else { return }
            self.recorder.append(slice)
            self.inspectProviderLaunchOutput(slice)
            self.onTerminalActivityChanged?(self)
        }
        terminal.onProviderDecision = { [weak self] in
            guard let self else { return }
            self.recorder.markUserDecisionRequired()
            self.onTerminalActivityChanged?(self)
        }
        terminal.onLaunchSent = { [weak self] in
            guard let self else { return }
            guard !self.didReportMissingProviderCLI else {
                self.pendingInputs.removeAll()
                return
            }
            self.isReadyForInput = true
            self.flushPendingInputs()
            self.onLaunchStateChanged?(.ready)
        }
        terminal.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(terminal)

        // Resize handle (bottom-right corner)
        let resizeHandle = ResizeHandle()
        resizeHandle.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(resizeHandle)

        titleBarHeightConstraint = titleBar.heightAnchor.constraint(equalToConstant: 30)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.topAnchor),
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            titleBar.topAnchor.constraint(equalTo: card.topAnchor),
            titleBar.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            titleBar.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            titleBarHeightConstraint,

            providerDot.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 14),
            providerDot.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            providerDot.widthAnchor.constraint(equalToConstant: 5),
            providerDot.heightAnchor.constraint(equalToConstant: 5),

            titleLabel.leadingAnchor.constraint(equalTo: providerDot.trailingAnchor, constant: 7),
            titleLabel.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: workStatusLabel.leadingAnchor, constant: -8),

            workStatusLabel.trailingAnchor.constraint(equalTo: orchestratorButton.leadingAnchor, constant: -7),
            workStatusLabel.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            workStatusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 122),

            orchestratorButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -3),
            orchestratorButton.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            orchestratorButton.widthAnchor.constraint(equalToConstant: 20),
            orchestratorButton.heightAnchor.constraint(equalToConstant: 20),

            closeButton.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -7),
            closeButton.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            closeButton.heightAnchor.constraint(equalToConstant: 20),

            titleDivider.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 10),
            titleDivider.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -10),
            titleDivider.bottomAnchor.constraint(equalTo: titleBar.bottomAnchor),
            titleDivider.heightAnchor.constraint(equalToConstant: 1),

            scrim.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            scrim.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scrim.bottomAnchor.constraint(equalTo: card.bottomAnchor),

            terminal.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            terminal.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            terminal.bottomAnchor.constraint(equalTo: card.bottomAnchor),

            resizeHandle.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            resizeHandle.widthAnchor.constraint(equalToConstant: 18),
            resizeHandle.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    func show(at origin: NSPoint) {
        window.setFrameOrigin(origin)
        launch()
    }

    func show(frame: NSRect) {
        window.setFrame(frame, display: true)
        launch()
    }

    /// Must be set before `show`; only Gemini uses it today. Other providers
    /// keep their existing interactive launch behaviour.
    func setInitialProviderPrompt(_ prompt: String) {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        initialProviderPrompt = prompt
    }

    /// Native terminal windows cannot be layer-scaled like regular Canvas
    /// views. At overview zoom levels, compact their chrome and glyph size so
    /// a tiny card no longer reads like a full-size terminal.
    func setCanvasZoom(_ zoom: CGFloat) {
        let scale = min(1, max(0.35, zoom))
        guard abs(scale - displayedCanvasScale) > 0.001 else { return }
        displayedCanvasScale = scale
        titleBarHeightConstraint.constant = max(20, 30 * scale)
        terminal.font = Theme.mono(max(8, 13 * scale)) // scaled terminal token
        setWindowTitle(missingCLI: didReportMissingProviderCLI)
    }

    private func launch() {
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        activateApp()
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        // Project cwd — a missing/trashed folder falls back to home, never
        // refuses the window.
        var directory = NSHomeDirectory()
        if let workspace {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: workspace, isDirectory: &isDir), isDir.boolValue {
                directory = workspace
            } else {
                NSLog("[Window] workspace missing, falling back to home: \(workspace)")
            }
        }
        let command = ProviderCommandBuilder.launchCommand(
            base: launchConfiguration.command,
            providerID: provider.id,
            initialPrompt: initialProviderPrompt
        )
        expectsProviderLaunch = command?.isEmpty == false
        terminal.setLaunchCommand(command)
        terminal.startProcess(
            executable: shell,
            environment: PaintADETooling.terminalEnvironment(agentName: name, agentID: agentID, agentToken: provider.isPlainShell ? nil : agentToken),
            currentDirectory: directory
        )
        // A provider that never becomes interactive used to leave queued
        // assignments looking delivered forever. Give slow CLIs ample room,
        // then fail the queued hand-offs explicitly instead of losing them.
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
            self?.failStalledPendingInputs()
        }
        if expectsProviderLaunch {
            // Only interpret the shell response directly after our own launch
            // command. A later user command must not relabel the whole window.
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                self?.expectsProviderLaunch = false
                self?.recentLaunchOutput = ""
            }
        }
        window.makeFirstResponder(terminal)
        // Gentle fade-in (Reduce Motion: appear instantly).
        Theme.animate(.appear) { [weak self] in self?.window.animator().alphaValue = 1 }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        terminal.terminate()
        window.close()
        onClose?(self)
    }

    /// Write text into this agent's terminal exactly as given (no newline added).
    /// If the provider CLI has not been launched yet, the input is queued and
    /// flushed once the launch command has been sent — this keeps an early
    /// voice task from being interpreted by the raw login shell. Queued
    /// entries carry their task id so a cancel arriving during boot can
    /// withdraw the payload before it is ever typed.
    private struct PendingInput {
        let taskID: String?
        let text: String
    }
    private var isReadyForInput = false
    private var pendingInputs: [PendingInput] = []

    func sendInput(_ text: String, taskID: String? = nil) {
        // FIFO: while a pre-launch backlog is awaiting its deferred flush,
        // new input queues behind it instead of cutting ahead.
        guard isReadyForInput, pendingInputs.isEmpty else {
            pendingInputs.append(PendingInput(taskID: taskID, text: text))
            return
        }
        terminal.process.send(data: ArraySlice(Array(text.utf8)))
        if let taskID { onTaskInputDelivered?(self, [taskID]) }
    }

    /// Withdraws a still-queued payload (task cancelled during provider boot).
    /// Already-flushed input cannot be untyped — the cancel record is the
    /// source of truth there.
    func dropPendingInput(taskID: String) {
        pendingInputs.removeAll { $0.taskID == taskID }
    }

    func setOrchestrator(_ enabled: Bool, sendBriefing: Bool = true) {
        guard !provider.isPlainShell else { return }
        isOrchestrator = enabled
        if !enabled {
            // Re-election must re-brief: the contract may have changed and
            // the team certainly has.
            didSendOrchestratorBriefing = false
        }
        orchestratorButton.contentTintColor = enabled
            ? provider.accent.color.withAlphaComponent(0.95)
            : Theme.textDim.withAlphaComponent(0.72)
        orchestratorButton.toolTip = enabled ? "Orchestrator deaktivieren" : "Als Orchestrator festlegen"
        orchestratorButton.setAccessibilityLabel(orchestratorButton.toolTip ?? "Orchestrator")
        setWindowTitle(missingCLI: didReportMissingProviderCLI)
        if enabled, sendBriefing { sendOrchestratorBriefingIfNeeded() }
    }

    @objc private func toggleOrchestrator() {
        onToggleOrchestrator?(self)
    }

    /// Sends the contract exactly once per election. Called eagerly on
    /// election, and once more by the WindowManager after a layout restore
    /// so the team list in the briefing is complete.
    func sendOrchestratorBriefingIfNeeded() {
        guard isOrchestrator, !didSendOrchestratorBriefing, !didReportMissingProviderCLI else { return }
        didSendOrchestratorBriefing = true
        let prompt = orchestratorBriefingProvider?()
            ?? OrchestratorBriefing.prompt(agents: [], orchestratorName: name)
        sendInput(TerminalInput.submitting(prompt))
    }

    private func flushPendingInputs() {
        let queued = pendingInputs
        pendingInputs = []
        var deliveredTaskIDs: [String] = []
        for pending in queued {
            terminal.process.send(data: ArraySlice(Array(pending.text.utf8)))
            if let taskID = pending.taskID { deliveredTaskIDs.append(taskID) }
        }
        if !deliveredTaskIDs.isEmpty { onTaskInputDelivered?(self, deliveredTaskIDs) }
    }

    private func failStalledPendingInputs() {
        guard !isClosed, !isReadyForInput, !didReportMissingProviderCLI else { return }
        let taskIDs = pendingInputs.compactMap(\.taskID)
        guard !taskIDs.isEmpty else { return }
        pendingInputs.removeAll()
        onPendingInputTimedOut?(self, taskIDs)
    }

    private func setWindowTitle(missingCLI: Bool = false) {
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: max(9, 11 * displayedCanvasScale), weight: .medium),
            .foregroundColor: Theme.text.withAlphaComponent(0.84),
        ]
        let separatorAttributes: [NSAttributedString.Key: Any] = [
            .font: Theme.mono(max(8, 10 * displayedCanvasScale)),
            .foregroundColor: Theme.textDim.withAlphaComponent(0.45),
        ]
        let providerAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: max(8, 10 * displayedCanvasScale), weight: .medium),
            .foregroundColor: provider.accent.color.withAlphaComponent(missingCLI ? 0.52 : 0.60),
        ]
        let result = NSMutableAttributedString(string: name, attributes: baseAttributes)
        result.append(NSAttributedString(string: "  ·  ", attributes: separatorAttributes))
        result.append(NSAttributedString(string: provider.label.lowercased(), attributes: providerAttributes))
        if let badge = launchConfiguration.badge {
            let badgeColor: NSColor = badge.contains("UNSANDBOXED")
                ? NSColor.systemRed.withAlphaComponent(0.90)
                : provider.accent.color.withAlphaComponent(0.68)
            result.append(NSAttributedString(string: "  ·  \(badge)", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: max(7, 9 * displayedCanvasScale), weight: .bold),
                .foregroundColor: badgeColor,
            ]))
        }
        if isOrchestrator {
            result.append(NSAttributedString(string: "  ·  ORCHESTRATOR", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: max(8, 10 * displayedCanvasScale), weight: .semibold),
                .foregroundColor: provider.accent.color.withAlphaComponent(0.70),
            ]))
        }
        if let runBadge {
            result.append(NSAttributedString(string: "  ·  \(runBadge)", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: max(8, 10 * displayedCanvasScale), weight: .semibold),
                .foregroundColor: Accent.cyan.color.withAlphaComponent(0.85),
            ]))
        }
        titleLabel.attributedStringValue = result
    }

    private func inspectProviderLaunchOutput(_ slice: ArraySlice<UInt8>) {
        guard expectsProviderLaunch,
              !didReportMissingProviderCLI,
              let command = provider.command?.lowercased() else { return }
        let chunk = String(decoding: slice, as: UTF8.self).lowercased()
        recentLaunchOutput = String((recentLaunchOutput + chunk).suffix(600))
        guard recentLaunchOutput.contains(command),
              recentLaunchOutput.contains("command not found") else { return }
        didReportMissingProviderCLI = true
        expectsProviderLaunch = false
        // Never let a queued task / orchestration prompt fall through to the
        // raw shell after a missing provider command.
        pendingInputs.removeAll()
        setWindowTitle(missingCLI: true)
        onLaunchStateChanged?(.failed)
        onProviderUnavailable?(self)
    }

    // MARK: NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        onFrameChanged?(self)
    }

    func windowDidResize(_ notification: Notification) {
        onFrameChanged?(self)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        onDidBecomeKey?(self)
    }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        guard !didReportMissingProviderCLI else { return }
        // Provider metadata is more useful and consistent than the arbitrary
        // terminal escape-sequence title (often only the current directory).
        _ = title
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        close()
    }
}
