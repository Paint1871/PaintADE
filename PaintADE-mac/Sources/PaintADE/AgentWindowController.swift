import AppKit
import SwiftTerm

/// SwiftTerm's `terminate()` sends SIGTERM to its shell PID only. Provider
/// CLIs and their stdio MCP children commonly remain descendants of that
/// shell, so stopping the shell alone can leave a live CLI outside PaintADE.
/// Resolve the direct process tree immediately before the PTY is closed and
/// signal children first. The root shell is still terminated by SwiftTerm.
enum ProcessTreeTermination {
    private struct ProcessIdentity {
        let pid: Int32
        let parentPID: Int32
        let startedAt: String
    }

    static func descendantPIDs(of root: Int32, processes: [(pid: Int32, parentPID: Int32)]) -> [Int32] {
        guard root > 0 else { return [] }
        var children: [Int32: [Int32]] = [:]
        for process in processes where process.pid > 0 && process.pid != root {
            children[process.parentPID, default: []].append(process.pid)
        }
        var result: [Int32] = []
        var pending = [root]
        var seen = Set<Int32>([root])
        while let parent = pending.popLast() {
            for child in children[parent, default: []] where seen.insert(child).inserted {
                result.append(child)
                pending.append(child)
            }
        }
        return result
    }

    static func startTime(for pid: Int32) -> String? {
        guard pid > 0, let output = processTable(arguments: ["-p", "\(pid)", "-o", "lstart="]) else { return nil }
        let start = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return start.isEmpty ? nil : start
    }

    static func isCurrent(pid: Int32, expectedStart: String?) -> Bool {
        guard let expectedStart, !expectedStart.isEmpty else { return false }
        return startTime(for: pid) == expectedStart
    }

    static func terminateDescendants(of root: Int32, expectedRootStart: String? = nil) {
        guard root > 0, let output = processIdentityTable() else { return }
        let snapshot = parseProcessIdentities(output)
        if let expectedRootStart,
           snapshot.first(where: { $0.pid == root })?.startedAt != expectedRootStart {
            // The shell PID no longer identifies the process PaintADE
            // launched. Never traverse a recycled PID's descendants.
            return
        }
        let processByPID = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.pid, $0) })
        // Child-first lets an MCP helper finish/exit before its provider. A
        // PID alone is never trusted: verify the start timestamp captured in
        // the snapshot directly before every signal, so PID reuse cannot
        // target an unrelated process.
        let descendants = descendantPIDs(
            of: root,
            processes: snapshot.map { (pid: $0.pid, parentPID: $0.parentPID) }
        ).reversed().compactMap { processByPID[$0] }
        for identity in descendants where isCurrent(identity) {
            _ = kill(identity.pid, SIGTERM)
        }

        // Interactive CLIs occasionally ignore SIGTERM. Give cooperative
        // tools a short bounded window, then kill only still-identical
        // descendants. This runs before SwiftTerm tears down the PTY, so a
        // stuck worker cannot outlive its PaintADE card.
        let deadline = Date().addingTimeInterval(0.35)
        var survivors = descendants.filter(isCurrent)
        while !survivors.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
            survivors = survivors.filter(isCurrent)
        }
        for identity in survivors where isCurrent(identity) {
            _ = kill(identity.pid, SIGKILL)
        }
    }

    static func parseProcessTable(_ output: String) -> [(pid: Int32, parentPID: Int32)] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2,
                  let pid = Int32(fields[0]), let parent = Int32(fields[1]),
                  pid > 0, parent >= 0 else { return nil }
            return (pid, parent)
        }
    }

    static func processTable() -> String? {
        processTable(arguments: ["-axo", "pid=,ppid="])
    }

    private static func processIdentityTable() -> String? {
        processTable(arguments: ["-axo", "pid=,ppid=,lstart="])
    }

    private static func processTable(arguments: [String]) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = arguments
        process.environment = ["LC_ALL": "C"]
        process.standardOutput = output
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        } catch {
            return nil
        }
    }

    private static func parseProcessIdentities(_ output: String) -> [ProcessIdentity] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3,
                  let pid = Int32(fields[0]), let parent = Int32(fields[1]),
                  pid > 0, parent >= 0 else { return nil }
            let startedAt = String(fields[2]).trimmingCharacters(in: .whitespaces)
            guard !startedAt.isEmpty else { return nil }
            return ProcessIdentity(pid: pid, parentPID: parent, startedAt: startedAt)
        }
    }

    private static func isCurrent(_ identity: ProcessIdentity) -> Bool {
        isCurrent(pid: identity.pid, expectedStart: identity.startedAt)
    }
}

/// PTY-backed interactive CLIs treat carriage return as the physical Return
/// key. A line-feed can appear in the editor without committing its prompt.
enum TerminalInput {
    static func submitting(_ text: String) -> String {
        text.hasSuffix("\r") ? text : text + "\r"
    }
}

/// A wake-up is deliberately task-content-free. The worker retrieves its
/// structured assignment through its own authenticated MCP connection; this
/// terminal nudge only asks an already-ready provider to check that inbox.
enum MCPTaskWakeup {
    /// Content-free nudge only. Pull is the receipt; no separate ack step.
    static let prompt = "PaintADE: Arbeit in deiner MCP-Inbox. Rufe paintade_next_task auf, erledige die Aufgabe und melde das Ergebnis mit paintade_report_task (oder paintade_block_task)."
}

/// Run-start follows the same rule as worker delivery: terminal text is only
/// a small, content-free nudge.  The orchestrator reads the live goal, team,
/// limits and task truth through its authenticated MCP tool instead of
/// receiving a stale, multi-line contract pasted into its editor.
enum MCPRunWakeup {
    static let prompt = "PaintADE: Eine neue Mission ist bereit. Rufe jetzt das Tool paintade_get_run auf und koordiniere ausschließlich über die zurückgegebenen PaintADE-Tools."
}

/// Thin alias — launch command composition lives in `ProviderDelivery` so
/// AppDelegate, cards and tests share one matrix.
enum ProviderCommandBuilder {
    static func launchCommand(base: String?, providerID: String, initialMCPWakeup: Bool = false, openCodeControl: OpenCodeTUIControl? = nil) -> String? {
        ProviderDelivery.launchCommand(
            base: base,
            providerID: providerID,
            initialMCPWakeup: initialMCPWakeup,
            openCodeControl: openCodeControl
        )
    }
}

/// Small, deterministic receipt gate for a worker's first queued assignment.
/// The UI owns only scheduling; this type owns the state transition so a
/// stale timer or a late `ack` can never settle a different task.
struct InitialTaskReceipt: Equatable {
    private(set) var taskID: String?

    mutating func arm(taskID: String) -> Bool {
        guard !taskID.isEmpty, self.taskID == nil else { return false }
        self.taskID = taskID
        return true
    }

    mutating func settle(taskID: String) -> Bool {
        guard self.taskID == taskID else { return false }
        self.taskID = nil
        return true
    }

    mutating func expire(taskID: String) -> Bool {
        settle(taskID: taskID)
    }

    mutating func cancel() {
        taskID = nil
    }
}

/// A run is not considered delivered when its terminal nudge was merely
/// written. The elected lead must authenticate and read its own run through
/// MCP; this tiny receipt gate records exactly that outstanding proof.
struct RunWakeupReceipt: Equatable {
    private(set) var runID: String?

    mutating func arm(runID: String) -> Bool {
        guard !runID.isEmpty, self.runID == nil else { return false }
        self.runID = runID
        return true
    }

    mutating func settle(runID: String) -> Bool {
        guard self.runID == runID else { return false }
        self.runID = nil
        return true
    }

    mutating func expire(runID: String) -> Bool { settle(runID: runID) }

    mutating func cancel() { runID = nil }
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
    /// OpenCode's documented local TUI API replaces PTY key emulation for
    /// run wake-ups. Other providers retain their existing receipt-gated
    /// terminal route until they expose an equivalently verified control API.
    private let openCodeControl: OpenCodeTUIControl?
    private var initialTaskReceipt = InitialTaskReceipt()
    private var initialTaskReceiptTimeout: DispatchWorkItem?
    private var runWakeupReceipt = RunWakeupReceipt()
    private var runWakeupReceiptTimeout: DispatchWorkItem?
    private var workspaceMCPLease: WorkspaceMCPConfiguration.Lease?
    private var didPrepareWorkspaceMCP = false
    private var workspaceMCPAvailable = true
    private var didReportMissingWorkspaceMCP = false
    private(set) var window: FloatingWindow!
    private var terminal: AgentTerminalView!
    private var titleLabel: NSTextField!
    private var titleBarHeightConstraint: NSLayoutConstraint!
    private var closeButton: WindowCloseButton!
    private var orchestratorButton: NSButton!
    private var boardStrip: NSView!
    private var boardStripHeight: NSLayoutConstraint!
    private var boardDoneButton: NSButton!
    private var boardBlockedButton: NSButton!
    private var boardFailedButton: NSButton!
    private var boardStripLabel: NSTextField!
    private var boardAssignmentId: String?
    private var scrimView: NSView!
    private var titleDividerView: NSView!
    private var isClosed = false
    private var expectsProviderLaunch = false
    private var didReportMissingProviderCLI = false
    private var recentLaunchOutput = ""
    private var displayedCanvasScale: CGFloat = 1
    private(set) var isOrchestrator = false
    var onClose: ((AgentWindowController) -> Void)?
    /// User-initiated close requests can be confirmed by the app shell before
    /// they terminate the underlying CLI process. Process termination itself
    /// still calls `close()` directly.
    var onCloseRequest: ((AgentWindowController) -> Void)?
    var onFrameChanged: ((AgentWindowController) -> Void)?
    /// Terminal output changes the visual card. WindowManager uses this only
    /// to coalesce a current overview snapshot; it never changes task state.
    var onVisualContentChanged: ((AgentWindowController) -> Void)?
    var onDidBecomeKey: ((AgentWindowController) -> Void)?
    var onToggleOrchestrator: ((AgentWindowController) -> Void)?
    var onProviderUnavailable: ((AgentWindowController) -> Void)?
    /// A task that never reaches an interactive provider prompt must fail
    /// honestly; keeping it in an eternal queued state looks like delivery.
    var onPendingInputTimedOut: ((AgentWindowController, [String]) -> Void)?
    /// Board assignment ids that timed out while still queued (90s board receipt).
    var onBoardAssignmentTimedOut: ((AgentWindowController, [String]) -> Void)?
    /// Board lead-wake envelopes that never flushed.
    var onBoardLeadWakeTimedOut: ((AgentWindowController) -> Void)?
    /// Board-tagged pending line was typed successfully (flush path).
    var onBoardDeliveryFlushed: ((AgentWindowController, String?, Bool) -> Void)?
    /// User tapped Done/Blocked/Failed on the card board strip (user-origin result).
    var onBoardUserResultRequest: ((AgentWindowController, BoardResultStatus) -> Void)?
    var onRunWakeupTimedOut: ((AgentWindowController, String) -> Void)?
    var onRunWakeupControlFailed: ((AgentWindowController, String) -> Void)?
    /// Native launch prompts bypass the queued-input path. They still need a
    /// real bridge receipt before the app can claim delivery.
    var onInitialTaskReceiptTimedOut: ((AgentWindowController, String) -> Void)?
    /// Only a matching authenticated `paintade_get_run` may settle this.
    var onRunWakeupReceiptTimedOut: ((AgentWindowController, String) -> Void)?
    /// A native Gemini launch task needs MCP for its mandatory receipt. This
    /// reports a configuration failure immediately instead of waiting 90s.
    var onWorkspaceMCPUnavailable: ((AgentWindowController, String) -> Void)?
    /// Lifecycle observations for the session registry (created happens
    /// implicitly at init; ready/failed are terminal-observed best effort).
    var onLaunchStateChanged: ((AgentLaunchState) -> Void)?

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
        self.openCodeControl = provider.id == "opencode" ? OpenCodeTUIControl() : nil
        super.init()
        build()
    }

    private func build() {
        window = FloatingWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 560, height: 360)),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        // NSWindow's borderless shadow is rectangular. A rounded sibling
        // below the card supplies the elevation instead.
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.delegate = self

        let contentView = window.contentView!
        let exteriorInset = Theme.cardExteriorInset

        // Card (liquid glass floating over the desktop background)
        let shadow = Theme.makeCardShadow(cornerRadius: 16)
        shadow.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(shadow)
        let card = Theme.makeGlass(cornerRadius: 16, tintAlpha: Theme.glassAlphaCard)
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)

        // Title bar (drag handle). Controls stay quiet until hover.
        let titleBar = TitleBar()
        titleBar.translatesAutoresizingMaskIntoConstraints = false
        titleBar.onHoverChange = { [weak self] hovering in
            self?.setChromeHovering(hovering)
        }
        card.addSubview(titleBar)

        closeButton = WindowCloseButton()
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.alphaValue = 0.28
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
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .medium))!,
            target: self,
            action: #selector(toggleOrchestrator)
        )
        orchestratorButton.isBordered = false
        orchestratorButton.bezelStyle = .regularSquare
        orchestratorButton.contentTintColor = Theme.textDim.withAlphaComponent(0.55)
        orchestratorButton.alphaValue = 0.28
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
        titleLabel.font = Theme.mono(11)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleLabel)
        setWindowTitle(missingCLI: didReportMissingProviderCLI)

        let titleDivider = NSView()
        titleDivider.wantsLayer = true
        titleDivider.layer?.backgroundColor = Theme.border.withAlphaComponent(0.55).cgColor
        titleDivider.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleDivider)
        titleDividerView = titleDivider

        // Board result strip (user override for non-MCP workers) — hidden until assign.
        boardStrip = NSView()
        boardStrip.wantsLayer = true
        boardStrip.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.18).cgColor
        boardStrip.translatesAutoresizingMaskIntoConstraints = false
        boardStrip.isHidden = true
        card.addSubview(boardStrip)
        boardStripLabel = NSTextField(labelWithString: "Board")
        boardStripLabel.font = Theme.mono(9)
        boardStripLabel.textColor = Theme.textDim
        boardStripLabel.translatesAutoresizingMaskIntoConstraints = false
        boardStrip.addSubview(boardStripLabel)
        boardDoneButton = makeBoardStripButton(title: "Done", color: Accent.mint.color)
        boardDoneButton.toolTip = "Als erledigt markieren (User)"
        boardDoneButton.target = self
        boardDoneButton.action = #selector(boardStripDone)
        boardStrip.addSubview(boardDoneButton)
        boardBlockedButton = makeBoardStripButton(title: "Block", color: Accent.amber.color)
        boardBlockedButton.toolTip = "Als blockiert markieren (User)"
        boardBlockedButton.target = self
        boardBlockedButton.action = #selector(boardStripBlocked)
        boardStrip.addSubview(boardBlockedButton)
        boardFailedButton = makeBoardStripButton(title: "Fail", color: Accent.red.color)
        boardFailedButton.toolTip = "Als fehlgeschlagen markieren (User)"
        boardFailedButton.target = self
        boardFailedButton.action = #selector(boardStripFailed)
        boardStrip.addSubview(boardFailedButton)

        // Barely-there ink under the terminal — wallpaper should read through.
        let scrim = NSView()
        scrim.wantsLayer = true
        scrim.layer?.backgroundColor = Theme.terminalInk.withAlphaComponent(0.03).cgColor
        scrim.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(scrim)
        scrimView = scrim

        // Terminal (PTY-backed)
        terminal = AgentTerminalView(frame: .zero)
        terminal.font = Theme.mono(12)
        terminal.nativeForegroundColor = Theme.text
        terminal.caretColor = Theme.cursor
        // The background cells are translucent, but foreground glyphs remain
        // fully white. This gives us material depth without dimming code.
        terminal.applyTextPreservingGlass(
            background: Theme.terminalInk.withAlphaComponent(Theme.terminalTextPlaneAlpha)
        )
        NotificationCenter.default.addObserver(self, selector: #selector(handleAppearanceChange), name: Theme.Appearance.changed, object: nil)
        terminal.processDelegate = self
        terminal.onOutput = { [weak self] slice in
            guard let self else { return }
            self.recorder.append(slice)
            self.inspectProviderLaunchOutput(slice)
            self.onVisualContentChanged?(self)
        }
        terminal.onLaunchSent = { [weak self] in
            guard let self else { return }
            guard !self.didReportMissingProviderCLI else {
                self.abandonPendingInputs()
                return
            }
            self.isReadyForInput = true
            self.onLaunchStateChanged?(.ready)
            // Board first (force PTY) — don't leave assign stuck behind permit gates.
            self.forceFlushBoardPending()
            // Heavy/task path still uses the prompt permit.
            self.flushNextPendingInputIfSafe()
        }
        terminal.onInputReadinessChanged = { [weak self] isSafe in
            guard let self else { return }
            self.isProviderInputSafe = isSafe
            if isSafe { self.flushNextPendingInputIfSafe() }
        }
        terminal.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(terminal)

        // Resize handle (bottom-right corner)
        let resizeHandle = ResizeHandle()
        resizeHandle.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(resizeHandle)

        titleBarHeightConstraint = titleBar.heightAnchor.constraint(equalToConstant: 26)
        boardStripHeight = boardStrip.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            shadow.topAnchor.constraint(equalTo: contentView.topAnchor, constant: exteriorInset),
            shadow.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: exteriorInset),
            shadow.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -exteriorInset),
            shadow.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -exteriorInset),

            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: exteriorInset),
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: exteriorInset),
            card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -exteriorInset),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -exteriorInset),

            titleBar.topAnchor.constraint(equalTo: card.topAnchor),
            titleBar.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            titleBar.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            titleBarHeightConstraint,

            providerDot.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 11),
            providerDot.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            providerDot.widthAnchor.constraint(equalToConstant: 5),
            providerDot.heightAnchor.constraint(equalToConstant: 5),

            titleLabel.leadingAnchor.constraint(equalTo: providerDot.trailingAnchor, constant: 7),
            titleLabel.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: orchestratorButton.leadingAnchor, constant: -6),

            orchestratorButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),
            orchestratorButton.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            orchestratorButton.widthAnchor.constraint(equalToConstant: 18),
            orchestratorButton.heightAnchor.constraint(equalToConstant: 18),

            closeButton.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 18),
            closeButton.heightAnchor.constraint(equalToConstant: 18),

            titleDivider.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 8),
            titleDivider.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -8),
            titleDivider.bottomAnchor.constraint(equalTo: titleBar.bottomAnchor),
            titleDivider.heightAnchor.constraint(equalToConstant: 1),

            boardStrip.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            boardStrip.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            boardStrip.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            boardStripHeight,

            boardStripLabel.leadingAnchor.constraint(equalTo: boardStrip.leadingAnchor, constant: 10),
            boardStripLabel.centerYAnchor.constraint(equalTo: boardStrip.centerYAnchor),
            boardDoneButton.trailingAnchor.constraint(equalTo: boardBlockedButton.leadingAnchor, constant: -4),
            boardDoneButton.centerYAnchor.constraint(equalTo: boardStrip.centerYAnchor),
            boardBlockedButton.trailingAnchor.constraint(equalTo: boardFailedButton.leadingAnchor, constant: -4),
            boardBlockedButton.centerYAnchor.constraint(equalTo: boardStrip.centerYAnchor),
            boardFailedButton.trailingAnchor.constraint(equalTo: boardStrip.trailingAnchor, constant: -8),
            boardFailedButton.centerYAnchor.constraint(equalTo: boardStrip.centerYAnchor),

            scrim.topAnchor.constraint(equalTo: boardStrip.bottomAnchor),
            scrim.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scrim.bottomAnchor.constraint(equalTo: card.bottomAnchor),

            terminal.topAnchor.constraint(equalTo: boardStrip.bottomAnchor),
            terminal.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            terminal.bottomAnchor.constraint(equalTo: card.bottomAnchor),

            resizeHandle.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            resizeHandle.widthAnchor.constraint(equalToConstant: 18),
            resizeHandle.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    func show(at origin: NSPoint, activate: Bool = true) {
        window.setFrameOrigin(origin)
        launch(activate: activate)
    }

    func show(frame: NSRect, activate: Bool = true) {
        window.setFrame(frame, display: true)
        launch(activate: activate)
    }

    /// Canvas navigation deliberately does not scale terminal typography or
    /// chrome. A card is a stable detail surface; zoom changes its location
    /// in the team atlas, not the editor's cursor, line wrapping or text.
    func setCanvasZoom(_ zoom: CGFloat) {
        _ = zoom
        let scale: CGFloat = 1
        guard abs(scale - displayedCanvasScale) > 0.001 else { return }
        displayedCanvasScale = scale
        titleBarHeightConstraint.constant = max(18, 26 * scale)
        terminal.font = Theme.mono(max(8, 12 * scale))
        setWindowTitle(missingCLI: didReportMissingProviderCLI)
    }

    private func setChromeHovering(_ hovering: Bool) {
        // Board strip buttons stay fully visible while an assignment is open.
        let alpha: CGFloat = hovering ? 1.0 : 0.28
        closeButton?.animator().alphaValue = alpha
        // Keep orchestrator slightly more visible when it is active.
        let orchBase: CGFloat = isOrchestrator ? max(alpha, 0.7) : alpha
        orchestratorButton?.animator().alphaValue = provider.isPlainShell ? 0 : orchBase
    }

    private func launch(activate: Bool) {
        window.alphaValue = 0
        if activate {
            window.makeKeyAndOrderFront(nil)
            activateApp()
        } else {
            // A worker can be spawned while the user is in another app. It
            // belongs to the existing PaintADE workspace, but must never pull
            // that Space/app to the front merely because its parent delegated.
            window.orderFront(nil)
        }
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
        let hasWorkspaceMCP = prepareWorkspaceMCP()
        // MCP inject + control port + optional launch wakeup: one façade.
        let command = ProviderDelivery.launchCommand(
            base: launchConfiguration.command,
            providerID: provider.id,
            initialMCPWakeup: initialTaskReceipt.taskID != nil,
            openCodeControl: openCodeControl
        )
        expectsProviderLaunch = command?.isEmpty == false
        terminal.setLaunchCommand(command)
        terminal.startProcess(
            executable: shell,
            environment: PaintADETooling.terminalEnvironment(
                agentName: name,
                agentID: agentID,
                agentToken: provider.isPlainShell ? nil : agentToken,
                extra: openCodeControl?.environment ?? [:]
            ),
            currentDirectory: directory
        )
        terminal.captureRootProcessIdentity()
        scheduleInitialTaskReceiptTimeout()
        if initialTaskReceipt.taskID != nil, !hasWorkspaceMCP {
            didReportMissingWorkspaceMCP = true
            setWindowTitle(missingCLI: didReportMissingProviderCLI)
            DispatchQueue.main.async { [weak self] in
                guard let self, let taskID = self.initialTaskReceipt.taskID else { return }
                self.initialTaskReceipt.cancel()
                self.initialTaskReceiptTimeout?.cancel()
                self.initialTaskReceiptTimeout = nil
                self.onWorkspaceMCPUnavailable?(self, taskID)
            }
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
        Theme.animate(
            duration: 0.35,
            timingFunction: CAMediaTimingFunction(name: .easeOut),
            changes: { [weak self] in self?.window.animator().alphaValue = 1 }
        )
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        stopRuntimeResources()
        window.close()
        onClose?(self)
    }

    /// App termination is deliberately not a user closing a card.  The card
    /// still owns a live PTY and a workspace MCP lease, both of which must be
    /// torn down, but WindowManager must keep the persisted card/run identity
    /// so the next launch can offer an honest recovery flow.
    func terminateForAppShutdown() {
        guard !isClosed else { return }
        isClosed = true
        stopRuntimeResources()
        window.close()
    }

    private func stopRuntimeResources() {
        initialTaskReceiptTimeout?.cancel()
        initialTaskReceiptTimeout = nil
        initialTaskReceipt.cancel()
        runWakeupReceiptTimeout?.cancel()
        runWakeupReceiptTimeout = nil
        runWakeupReceipt.cancel()
        // F1: board/task pending must not silent-drop on close — fire callbacks
        // so board fail-to-idle / failQueuedTasks settle before the PTY dies.
        abandonPendingInputs()
        releaseWorkspaceMCPConfiguration()
        terminal.terminateProcessTree()
    }

    /// Must be set before `show`. Only a task-free MCP wake-up stays queued;
    /// the assignment itself is never pasted into the provider terminal.
    func queueInitialTaskWakeup(taskID: String) {
        guard initialTaskReceipt.arm(taskID: taskID) else { return }
        // Launch-flag providers already get the content-free nudge in argv;
        // a second PTY write races first paint. Matrix-driven, not provider ifs.
        if ProviderDelivery.suppressesInitialPTYNudge(providerID: provider.id) { return }
        wakeForMCPTask(taskID: taskID)
    }

    /// Notify an already-ready provider that it should pull its own work. The
    /// task payload remains server-side until `paintade_next_task` returns it
    /// to this card's capability-scoped MCP process. Wake strategy comes from
    /// `ProviderDelivery` (OpenCode control vs shared PTY).
    func wakeForMCPTask(taskID: String) {
        switch ProviderDelivery.profile(for: provider.id).subsequentWakeup {
        case .openCodeControl:
            guard let openCodeControl else {
                // Control missing: fail closed to PTY rather than drop the nudge.
                sendInput(TerminalInput.submitting(MCPTaskWakeup.prompt), taskID: taskID)
                return
            }
            openCodeControl.submitWakeup(MCPTaskWakeup.prompt) { [weak self] submitted in
                guard let self else { return }
                if !submitted {
                    NSLog("[Delivery] control wake-up failed for task \(taskID) on \(self.name) (\(self.provider.id))")
                }
            }
        case .pty:
            sendInput(TerminalInput.submitting(MCPTaskWakeup.prompt), taskID: taskID)
        case .unsupported:
            NSLog("[Delivery] wake refused for non-orchestrable provider \(provider.id)")
        }
    }

    /// Live delivery gate: matrix + provider-specific channel prepare
    /// (Gemini workspace lease, OpenCode config probe, Claude/Codex helper).
    func canReceiveMCPTaskDelivery() -> Bool { prepareWorkspaceMCP() }

    /// A failed delivery preflight happens before this controller owns a
    /// window or PTY. Release a temporary Gemini workspace lease so it cannot
    /// leave a configuration mutation behind.
    func discardBeforeShowing() {
        releaseWorkspaceMCPConfiguration()
    }

    /// `ack`, `done`, `failed`, `blocked` or cancellation is evidence that
    /// the worker actually saw the initial task.
    func settleInitialTaskReceipt(taskID: String) {
        guard initialTaskReceipt.settle(taskID: taskID) else { return }
        initialTaskReceiptTimeout?.cancel()
        initialTaskReceiptTimeout = nil
    }

    /// Called only after BridgeServer authenticated the matching lead and it
    /// read the run state via MCP. A terminal write alone never settles this.
    func settleRunWakeupReceipt(runID: String) {
        guard runWakeupReceipt.settle(runID: runID) else { return }
        runWakeupReceiptTimeout?.cancel()
        runWakeupReceiptTimeout = nil
    }

    /// A paused/cancelled run must not receive a delayed OpenCode prompt from
    /// a readiness poll that began before the user changed its state. This
    /// invalidates only the exact outstanding receipt; a later explicit
    /// resume can arm a fresh wake-up.
    func cancelRunWakeupReceipt(runID: String) {
        guard runWakeupReceipt.runID == runID else { return }
        runWakeupReceipt.cancel()
        runWakeupReceiptTimeout?.cancel()
        runWakeupReceiptTimeout = nil
        openCodeControl?.cancelPendingRunWakeup()
    }

    /// Write text into this agent's terminal exactly as given (no newline added).
    /// If the provider CLI has not been launched yet, the input is queued and
    /// flushed once the launch command has been sent — this keeps an early
    /// voice task from being interpreted by the raw login shell. Queued
    /// entries carry their task id so a cancel arriving during boot can
    /// withdraw the payload before it is ever typed.
    private struct PendingInput {
        let taskID: String?
        /// A run wake-up is not a task delivery.  It still needs a durable,
        /// visible outcome if no provider prompt ever accepts it.
        let runID: String?
        /// Board assignment receipt (design: fail-to-idle on timeout).
        let boardAssignmentId: String?
        let boardLeadWake: Bool
        let text: String
        /// When this entry was enqueued — board tags use a longer receipt window.
        let enqueuedAt: Date
    }
    private var isReadyForInput = false
    /// Board force-send may run once the provider CLI has launched.
    var isInputReadyForBoard: Bool { isReadyForInput && !isProviderMissing }
    /// Live shell under the card (even without interactive prompt evidence).
    var terminalPTYAlive: Bool { !isProviderMissing && terminal.isPTYAlive }
    /// A launch-ready CLI is not automatically safe to type into forever.
    /// This permit is consumed by each automatic nudge and re-opened only by
    /// a later, observed provider prompt.
    private var isProviderInputSafe = false
    private var pendingInputs: [PendingInput] = []
    private var pendingInputTimeout: DispatchWorkItem?
    private let pendingInputTimeoutInterval: TimeInterval = 30
    /// Board envelopes must not share the silent 30s drop — 90s then failDelivery.
    private let boardPendingTimeoutInterval: TimeInterval = 90
    private var boardPendingTimeout: DispatchWorkItem?

    @discardableResult
    func sendInput(_ text: String, taskID: String? = nil) -> Bool {
        enqueueOrSend(text: text, taskID: taskID, runID: nil, boardAssignmentId: nil, boardLeadWake: false)
    }

    /// Board assign / lead-wake: **always force into the PTY** if the shell is
    /// alive. No prompt-permit, no "ready" gate (that killed Qwen delivery).
    /// `chromeLabel` is the short task text for the Done/Block/Fail strip.
    @discardableResult
    func sendBoardInput(
        _ text: String,
        boardAssignmentId: String? = nil,
        boardLeadWake: Bool = false,
        chromeLabel: String? = nil
    ) -> Bool {
        if isProviderMissing { return false }
        let label = chromeLabel ?? text
        // Show chrome immediately so Done/Block/Fail is never "gone".
        if let boardAssignmentId {
            setBoardAssignmentChrome(assignmentId: boardAssignmentId, shortLabel: label, deliveryHint: "sendet…")
        }
        // Prefer live PTY write even if interactive-prompt evidence is missing.
        if terminal.isPTYAlive {
            isReadyForInput = true
            let ok = terminal.forceSendRaw(text)
            if ok {
                if boardAssignmentId != nil || boardLeadWake {
                    onBoardDeliveryFlushed?(self, boardAssignmentId, boardLeadWake)
                }
                if let boardAssignmentId {
                    setBoardAssignmentChrome(assignmentId: boardAssignmentId, shortLabel: label, deliveryHint: "im Terminal")
                }
                return true
            }
        }
        // Shell not up yet — queue + aggressive force-flush.
        let entry = PendingInput(
            taskID: nil,
            runID: nil,
            boardAssignmentId: boardAssignmentId,
            boardLeadWake: boardLeadWake,
            text: text,
            enqueuedAt: Date()
        )
        pendingInputs.append(entry)
        scheduleBoardPendingTimeout()
        scheduleBoardForceFlushAttempts()
        if let boardAssignmentId {
            setBoardAssignmentChrome(assignmentId: boardAssignmentId, shortLabel: label, deliveryHint: "wartet…")
        }
        return false
    }

    /// Drain board-tagged pending with forceSendRaw (not permit-gated).
    func forceFlushBoardPending() {
        guard isReadyForInput, !isProviderMissing else { return }
        var i = 0
        while i < pendingInputs.count {
            let entry = pendingInputs[i]
            guard entry.boardAssignmentId != nil || entry.boardLeadWake else {
                i += 1
                continue
            }
            pendingInputs.remove(at: i)
            if terminal.forceSendRaw(entry.text) {
                onBoardDeliveryFlushed?(self, entry.boardAssignmentId, entry.boardLeadWake)
                if let id = entry.boardAssignmentId {
                    setBoardAssignmentChrome(assignmentId: id, shortLabel: nil, deliveryHint: "im Terminal")
                }
            } else {
                // Put back if process not ready (should be rare after isReadyForInput).
                pendingInputs.insert(entry, at: i)
                i += 1
            }
        }
        if !pendingInputs.contains(where: { $0.boardAssignmentId != nil || $0.boardLeadWake }) {
            boardPendingTimeout?.cancel()
            boardPendingTimeout = nil
        }
    }

    /// Boot race: keep trying to force-flush board queue for a few seconds.
    private func scheduleBoardForceFlushAttempts() {
        for delay in [0.4, 1.0, 2.0, 4.0, 8.0] as [TimeInterval] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                let hasBoard = self.pendingInputs.contains {
                    $0.boardAssignmentId != nil || $0.boardLeadWake
                }
                guard hasBoard else { return }
                print("[Board] force-flush attempt after \(delay)s for \(self.name) ready=\(self.isReadyForInput)")
                self.forceFlushBoardPending()
            }
        }
    }

    func hasPendingBoardAssignment(_ assignmentId: String) -> Bool {
        pendingInputs.contains { $0.boardAssignmentId == assignmentId }
    }

    func dropPendingBoardAssignment(_ assignmentId: String) {
        pendingInputs.removeAll { $0.boardAssignmentId == assignmentId }
        if !pendingInputs.contains(where: { $0.boardAssignmentId != nil || $0.boardLeadWake }) {
            boardPendingTimeout?.cancel()
            boardPendingTimeout = nil
        }
        if pendingInputs.isEmpty {
            pendingInputTimeout?.cancel()
            pendingInputTimeout = nil
        }
    }

    private func enqueueOrSend(
        text: String,
        taskID: String?,
        runID: String?,
        boardAssignmentId: String?,
        boardLeadWake: Bool
    ) -> Bool {
        let entry = PendingInput(
            taskID: taskID,
            runID: runID,
            boardAssignmentId: boardAssignmentId,
            boardLeadWake: boardLeadWake,
            text: text,
            enqueuedAt: Date()
        )
        // FIFO: at most one automatic message per observed provider prompt.
        guard isReadyForInput, isProviderInputSafe, pendingInputs.isEmpty else {
            pendingInputs.append(entry)
            schedulePendingInputTimeout()
            if boardAssignmentId != nil || boardLeadWake {
                scheduleBoardPendingTimeout()
            }
            return false
        }
        isProviderInputSafe = false
        guard terminal.sendAutomaticInput(text) else {
            pendingInputs.append(entry)
            schedulePendingInputTimeout()
            if boardAssignmentId != nil || boardLeadWake {
                scheduleBoardPendingTimeout()
            }
            return false
        }
        return true
    }

    /// A run must never sit in "planning" merely because its compact MCP
    /// wake-up could not be typed into a provider TUI.  This tagged path lets
    /// WindowManager block precisely that run if the input permit never
    /// becomes available.
    func wakeForRun(_ runID: String, text: String = MCPRunWakeup.prompt) {
        guard !runID.isEmpty else { return }
        // A run may be paused and resumed while OpenCode is still waiting for
        // its MCP server. The outstanding receipt is the single-flight token:
        // never append/submit a second copy of the same mission merely
        // because the UI issued a second wake-up request. Once the original
        // receipt settles, a later deliberate resume can arm a new notice.
        guard runWakeupReceipt.runID == nil else { return }
        guard runWakeupReceipt.arm(runID: runID) else { return }
        scheduleRunWakeupReceiptTimeout()
        if let openCodeControl {
            openCodeControl.submitRunWakeup(text) { [weak self] submitted in
                guard let self, self.runWakeupReceipt.runID == runID else { return }
                guard submitted else {
                    self.runWakeupReceipt.cancel()
                    self.runWakeupReceiptTimeout?.cancel()
                    self.runWakeupReceiptTimeout = nil
                    self.openCodeControl?.cancelPendingRunWakeup()
                    self.onRunWakeupControlFailed?(self, runID)
                    return
                }
            }
            return
        }
        guard isReadyForInput, isProviderInputSafe, pendingInputs.isEmpty else {
            pendingInputs.append(PendingInput(
                taskID: nil, runID: runID, boardAssignmentId: nil, boardLeadWake: false,
                text: TerminalInput.submitting(text), enqueuedAt: Date()
            ))
            schedulePendingInputTimeout()
            return
        }
        isProviderInputSafe = false
        guard terminal.sendAutomaticInput(TerminalInput.submitting(text)) else {
            pendingInputs.append(PendingInput(
                taskID: nil, runID: runID, boardAssignmentId: nil, boardLeadWake: false,
                text: TerminalInput.submitting(text), enqueuedAt: Date()
            ))
            schedulePendingInputTimeout()
            return
        }
    }

    /// Withdraws a still-queued payload (task cancelled during provider boot).
    /// Already-flushed input cannot be untyped — the cancel record is the
    /// source of truth there.
    func dropPendingInput(taskID: String) {
        pendingInputs.removeAll { $0.taskID == taskID }
        if pendingInputs.isEmpty {
            pendingInputTimeout?.cancel()
            pendingInputTimeout = nil
        }
    }

    /// The orchestrator role is application state, not terminal input. The
    /// connected MCP tools expose that role to the provider when it needs it.
    func setOrchestrator(_ enabled: Bool) {
        guard !provider.isPlainShell else { return }
        isOrchestrator = enabled
        orchestratorButton.contentTintColor = enabled
            ? provider.accent.color.withAlphaComponent(0.90)
            : Theme.textDim.withAlphaComponent(0.55)
        orchestratorButton.toolTip = enabled ? "Orchestrator deaktivieren" : "Als Orchestrator festlegen"
        orchestratorButton.setAccessibilityLabel(orchestratorButton.toolTip ?? "Orchestrator")
        // Active orchestrator stays readable without title-bar hover.
        orchestratorButton.alphaValue = enabled ? 0.85 : 0.28
        setWindowTitle(missingCLI: didReportMissingProviderCLI)
    }

    private func makeBoardStripButton(title: String, color: NSColor) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.isBordered = false
        b.bezelStyle = .inline
        b.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
        b.contentTintColor = color
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 36).isActive = true
        b.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return b
    }

    /// Show/hide Done/Block/Fail strip for an open board assignment.
    /// Always high-contrast and not hover-gated — this is the escape hatch.
    func setBoardAssignmentChrome(assignmentId: String?, shortLabel: String?, deliveryHint: String? = nil) {
        boardAssignmentId = assignmentId
        let open = assignmentId != nil && !(assignmentId ?? "").isEmpty
        boardStrip.isHidden = !open
        boardStripHeight.constant = open ? 28 : 0
        boardStrip.alphaValue = 1
        boardDoneButton?.alphaValue = 1
        boardBlockedButton?.alphaValue = 1
        boardFailedButton?.alphaValue = 1
        boardStripLabel?.alphaValue = 1
        if open {
            boardStrip.layer?.backgroundColor = Accent.cyan.color.withAlphaComponent(0.22).cgColor
            let idShort = String((assignmentId ?? "").suffix(6))
            let task = shortLabel.map { String($0.prefix(36)) } ?? ""
            let hint = deliveryHint.map { " · \($0)" } ?? ""
            boardStripLabel.stringValue = task.isEmpty
                ? "BOARD \(idShort)\(hint)"
                : "\(task)\(hint) · \(idShort)"
            boardStripLabel.textColor = Theme.text
        } else {
            boardStrip.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.18).cgColor
        }
        window?.contentView?.needsLayout = true
        window?.contentView?.layoutSubtreeIfNeeded()
        print("[Board] chrome \(open ? "ON" : "OFF") id=\(assignmentId ?? "-") for \(name)")
    }

    @objc private func boardStripDone() {
        onBoardUserResultRequest?(self, .done)
    }
    @objc private func boardStripBlocked() {
        onBoardUserResultRequest?(self, .blocked)
    }
    @objc private func boardStripFailed() {
        onBoardUserResultRequest?(self, .failed)
    }

    @objc private func toggleOrchestrator() {
        onToggleOrchestrator?(self)
    }

    @objc private func handleAppearanceChange() { retheme() }

    private func retheme() {
        if let terminal {
            terminal.nativeForegroundColor = Theme.text
            terminal.caretColor = Theme.cursor
            terminal.applyTextPreservingGlass(
                background: Theme.terminalInk.withAlphaComponent(Theme.terminalTextPlaneAlpha)
            )
        }
        scrimView?.layer?.backgroundColor = Theme.terminalInk.withAlphaComponent(0.03).cgColor
        titleDividerView?.layer?.backgroundColor = Theme.border.withAlphaComponent(0.55).cgColor
        orchestratorButton?.contentTintColor = isOrchestrator
            ? provider.accent.color.withAlphaComponent(0.90)
            : Theme.textDim.withAlphaComponent(0.55)
        setWindowTitle(missingCLI: didReportMissingProviderCLI)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    private func flushNextPendingInputIfSafe() {
        guard isReadyForInput, isProviderInputSafe,
              !pendingInputs.isEmpty else { return }
        let pending = pendingInputs[0]
        isProviderInputSafe = false
        guard terminal.sendAutomaticInput(pending.text) else {
            // The queue head remains intact until a fresh, live input permit
            // exists. This is the final no-loss backstop for stale callbacks.
            schedulePendingInputTimeout()
            return
        }
        pendingInputs.removeFirst()
        // Board receipt: upgrade delivery / lead wake after a real write.
        if pending.boardAssignmentId != nil || pending.boardLeadWake {
            onBoardDeliveryFlushed?(self, pending.boardAssignmentId, pending.boardLeadWake)
        }
        // `sendAutomaticInput` synchronously consumes the terminal permit;
        // mirror it locally so another queued task cannot slip through until
        // the provider paints a fresh prompt.
        if pendingInputs.isEmpty {
            pendingInputTimeout?.cancel()
            pendingInputTimeout = nil
        }
        if !pendingInputs.contains(where: { $0.boardAssignmentId != nil || $0.boardLeadWake }) {
            boardPendingTimeout?.cancel()
            boardPendingTimeout = nil
        }
    }

    private func schedulePendingInputTimeout() {
        guard pendingInputTimeout == nil else { return }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingInputTimeout = nil
            // Only drop *untagged* / task / run entries on the 30s permit timer.
            // Board-tagged lines keep waiting for the 90s board receipt timer.
            let timedOutIDs = self.pendingInputs.compactMap(\.taskID)
            let timedOutRunIDs = Array(Set(self.pendingInputs.compactMap(\.runID)))
            self.pendingInputs.removeAll {
                $0.boardAssignmentId == nil && !$0.boardLeadWake
            }
            if !timedOutIDs.isEmpty {
                self.onPendingInputTimedOut?(self, timedOutIDs)
            }
            for runID in timedOutRunIDs {
                self.onRunWakeupTimedOut?(self, runID)
            }
            if self.pendingInputs.isEmpty {
                self.boardPendingTimeout?.cancel()
                self.boardPendingTimeout = nil
            }
        }
        pendingInputTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + pendingInputTimeoutInterval, execute: timeout)
    }

    /// F2: fire at earliest board entry's deadline (enqueuedAt + 90s), not +90s from now.
    private func scheduleBoardPendingTimeout() {
        guard boardPendingTimeout == nil else { return }
        let boardEntries = pendingInputs.filter { $0.boardAssignmentId != nil || $0.boardLeadWake }
        guard let earliest = boardEntries.map(\.enqueuedAt).min() else { return }
        let deadline = earliest.addingTimeInterval(boardPendingTimeoutInterval)
        let delay = max(0.05, deadline.timeIntervalSinceNow)
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.boardPendingTimeout = nil
            let now = Date()
            let expired = self.pendingInputs.filter {
                ($0.boardAssignmentId != nil || $0.boardLeadWake)
                    && now.timeIntervalSince($0.enqueuedAt) >= self.boardPendingTimeoutInterval
            }
            guard !expired.isEmpty else {
                if self.pendingInputs.contains(where: { $0.boardAssignmentId != nil || $0.boardLeadWake }) {
                    self.scheduleBoardPendingTimeout()
                }
                return
            }
            let assignmentIDs = expired.compactMap(\.boardAssignmentId)
            let hadLeadWake = expired.contains(where: \.boardLeadWake)
            let expiredKeys = Set(expired.map { "\($0.boardAssignmentId ?? "")|\($0.boardLeadWake)|\($0.enqueuedAt.timeIntervalSince1970)" })
            self.pendingInputs.removeAll { entry in
                expiredKeys.contains("\(entry.boardAssignmentId ?? "")|\(entry.boardLeadWake)|\(entry.enqueuedAt.timeIntervalSince1970)")
            }
            if !assignmentIDs.isEmpty {
                self.onBoardAssignmentTimedOut?(self, assignmentIDs)
            }
            if hadLeadWake {
                self.onBoardLeadWakeTimedOut?(self)
            }
            if self.pendingInputs.contains(where: { $0.boardAssignmentId != nil || $0.boardLeadWake }) {
                self.scheduleBoardPendingTimeout()
            }
        }
        boardPendingTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: timeout)
    }

    private func scheduleRunWakeupReceiptTimeout() {
        guard let runID = runWakeupReceipt.runID, runWakeupReceiptTimeout == nil else { return }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.runWakeupReceipt.expire(runID: runID) else { return }
            self.runWakeupReceiptTimeout = nil
            self.onRunWakeupReceiptTimedOut?(self, runID)
        }
        runWakeupReceiptTimeout = timeout
        // This is deliberately longer than the input-permit timeout: a lead
        // may need to finish model startup after accepting the compact nudge.
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: timeout)
    }

    /// A missing provider command must settle every typed delivery visibly.
    /// Do not clear a mixed task/run queue and leave a run in planning.
    private func abandonPendingInputs() {
        let taskIDs = pendingInputs.compactMap(\.taskID)
        let runIDs = Array(Set(pendingInputs.compactMap(\.runID)))
        let boardIDs = pendingInputs.compactMap(\.boardAssignmentId)
        let hadLeadWake = pendingInputs.contains(where: \.boardLeadWake)
        pendingInputs.removeAll()
        boardPendingTimeout?.cancel()
        boardPendingTimeout = nil
        pendingInputTimeout?.cancel()
        pendingInputTimeout = nil
        if !taskIDs.isEmpty {
            onPendingInputTimedOut?(self, taskIDs)
        }
        for runID in runIDs {
            onRunWakeupTimedOut?(self, runID)
        }
        if !boardIDs.isEmpty {
            onBoardAssignmentTimedOut?(self, boardIDs)
        }
        if hadLeadWake {
            onBoardLeadWakeTimedOut?(self)
        }
    }

    private func scheduleInitialTaskReceiptTimeout() {
        guard let taskID = initialTaskReceipt.taskID, initialTaskReceiptTimeout == nil else { return }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.initialTaskReceipt.expire(taskID: taskID) else { return }
            self.initialTaskReceiptTimeout = nil
            self.onInitialTaskReceiptTimedOut?(self, taskID)
        }
        initialTaskReceiptTimeout = timeout
        // Model boot and first tool call can take longer than a normal prompt
        // render. This is a receipt deadline, not a UI responsiveness timer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: timeout)
    }

    private func releaseWorkspaceMCPConfiguration() {
        WorkspaceMCPConfiguration.release(workspaceMCPLease)
        workspaceMCPLease = nil
    }

    private func prepareWorkspaceMCP() -> Bool {
        // Non-orchestrable providers fail closed immediately.
        guard ProviderDelivery.isOrchestrable(provider.id) else { return false }

        if provider.id != "gemini" {
            // OpenCode re-reads config each call; Claude/Codex need the helper.
            return ProviderDelivery.canCreateTaskPreflight(providerID: provider.id)
        }
        // Gemini adapter: workspace lease (or compatible user-managed entry).
        if workspaceMCPLease != nil { return true }
        let helper = PaintADEMCPSession.helperURL()
        if let helper,
           let lease = WorkspaceMCPConfiguration.acquire(helper: helper, workspace: workspace) {
            workspaceMCPLease = lease
            workspaceMCPAvailable = true
            didPrepareWorkspaceMCP = true
            if didReportMissingWorkspaceMCP {
                didReportMissingWorkspaceMCP = false
                setWindowTitle(missingCLI: didReportMissingProviderCLI)
            }
            return true
        }
        workspaceMCPAvailable = WorkspaceMCPConfiguration.hasCompatiblePaintADEServer(helper: helper, workspace: workspace)
        didPrepareWorkspaceMCP = true
        return workspaceMCPAvailable
    }

    private func setWindowTitle(missingCLI: Bool = false) {
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: max(9, 11 * displayedCanvasScale), weight: .medium),
            .foregroundColor: Theme.text.withAlphaComponent(0.82),
        ]
        let separatorAttributes: [NSAttributedString.Key: Any] = [
            .font: Theme.mono(max(8, 10 * displayedCanvasScale)),
            .foregroundColor: Theme.textDim.withAlphaComponent(0.38),
        ]
        let providerAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: max(8, 10 * displayedCanvasScale), weight: .regular),
            .foregroundColor: Theme.textDim.withAlphaComponent(missingCLI ? 0.50 : 0.62),
        ]
        let quietMeta: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: max(7, 9 * displayedCanvasScale), weight: .medium),
            .foregroundColor: Theme.textDim.withAlphaComponent(0.52),
        ]
        let result = NSMutableAttributedString(string: name, attributes: baseAttributes)
        result.append(NSAttributedString(string: "  ·  ", attributes: separatorAttributes))
        result.append(NSAttributedString(string: provider.label.lowercased(), attributes: providerAttributes))
        // Permission mode is a whisper, not a banner. Full risk text is on the tooltip.
        if let badge = launchConfiguration.badge {
            let badgeColor: NSColor = badge.hasPrefix("yolo")
                ? Accent.amber.color.withAlphaComponent(0.55)
                : Theme.textDim.withAlphaComponent(0.50)
            result.append(NSAttributedString(string: "  ·  \(badge)", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: max(7, 9 * displayedCanvasScale), weight: .medium),
                .foregroundColor: badgeColor,
            ]))
        }
        if isOrchestrator {
            result.append(NSAttributedString(string: "  ·  orch", attributes: quietMeta))
        }
        if let runBadge {
            result.append(NSAttributedString(string: "  ·  \(runBadge)", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: max(7, 9 * displayedCanvasScale), weight: .medium),
                .foregroundColor: Accent.cyan.color.withAlphaComponent(0.65),
            ]))
        }
        if missingCLI || didReportMissingWorkspaceMCP {
            result.append(NSAttributedString(string: didReportMissingWorkspaceMCP ? "  mcp?" : "  cli?", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: max(7, 9 * displayedCanvasScale), weight: .semibold),
                .foregroundColor: NSColor.systemRed.withAlphaComponent(0.72),
            ]))
        }
        titleLabel.attributedStringValue = result

        // Risk detail lives off-chrome so title bars stay fleet-quiet.
        if let badge = launchConfiguration.badge, badge.hasPrefix("yolo") {
            let unsandboxed = launchConfiguration.command?.contains("sandbox") == true
                || launchConfiguration.command?.contains("dangerously-bypass") == true
            titleLabel.toolTip = unsandboxed
                ? "CLI-YOLO · Sandbox umgangen (unsandboxed)"
                : "CLI-YOLO · Anbieter-Bestätigungen übersprungen"
        } else if let badge = launchConfiguration.badge {
            titleLabel.toolTip = "Agenten-Rechte: \(badge)"
        } else {
            titleLabel.toolTip = nil
        }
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
        pendingInputTimeout?.cancel()
        pendingInputTimeout = nil
        initialTaskReceiptTimeout?.cancel()
        initialTaskReceiptTimeout = nil
        initialTaskReceipt.cancel()
        releaseWorkspaceMCPConfiguration()
        abandonPendingInputs()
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
