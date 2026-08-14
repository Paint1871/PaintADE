import AppKit
import SwiftTerm

/// Result of an automatic terminal input attempt. Board compatibility needs a
/// third state so a rejected line is not mistaken for a queued assignment.
enum AgentInputSendResult: Equatable {
    case written
    case queued
    case rejected
}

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

    /// A launch-time fallback is safe only while the shell is still a direct
    /// child of this PaintADE process. It covers the short race in which ps
    /// has not published the start timestamp yet without ever treating a
    /// recycled, unrelated PID as PaintADE-owned.
    static func isDirectChildOfCurrentProcess(_ pid: Int32) -> Bool {
        guard pid > 0,
              let output = processTable(arguments: ["-p", "\(pid)", "-o", "ppid="]),
              let parent = output.split(whereSeparator: \.isWhitespace).first,
              let parentPID = Int32(parent) else { return false }
        return parentPID == ProcessInfo.processInfo.processIdentifier
    }

    static func isCurrent(pid: Int32, expectedStart: String?) -> Bool {
        guard let expectedStart, !expectedStart.isEmpty else { return false }
        return startTime(for: pid) == expectedStart
    }

    static func terminateDescendants(
        of root: Int32,
        expectedRootStart: String? = nil,
        requireDirectChild: Bool = false
    ) {
        guard root > 0, let output = processIdentityTable() else { return }
        if requireDirectChild && !isDirectChildOfCurrentProcess(root) { return }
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
    private var workspaceMCPLease: WorkspaceMCPConfiguration.Lease?
    private var qwenMCPLease: QwenProjectMCPConfiguration.Lease?
    private var didPrepareWorkspaceMCP = false
    private var workspaceMCPAvailable = true
    private var didReportMissingWorkspaceMCP = false
    private var didReportLaunchFailure = false
    private(set) var window: FloatingWindow!
    private var terminal: AgentTerminalView!
    private var titleLabel: NSTextField!
    private var titleBarHeightConstraint: NSLayoutConstraint!
    private var closeButton: WindowCloseButton!
    private var lastCardStatus: AgentCardStatus?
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
    /// The full-screen PaintADE background is the physical Space anchor for
    /// every card. A child window follows that Space even when a worker is
    /// spawned while the user is looking at another monitor or desktop.
    private weak var workspaceAnchorWindow: NSWindow?
    var onClose: ((AgentWindowController) -> Void)?
    /// User-initiated close requests can be confirmed by the app shell before
    /// they terminate the underlying CLI process. Unexpected process exits
    /// stay visible as a failed card instead of calling `close()`.
    var onCloseRequest: ((AgentWindowController) -> Void)?
    var onFrameChanged: ((AgentWindowController) -> Void)?
    /// Terminal output changes the visual card. WindowManager uses this only
    /// to coalesce a current overview snapshot; it never changes task state.
    var onVisualContentChanged: ((AgentWindowController) -> Void)?
    var onDidBecomeKey: ((AgentWindowController) -> Void)?
    var onProviderUnavailable: ((AgentWindowController) -> Void)?
    var onLaunchFailure: ((AgentWindowController, String) -> Void)?
    /// Board assignment ids that timed out while still queued (90s board receipt).
    var onBoardAssignmentTimedOut: ((AgentWindowController, [String]) -> Void)?
    /// Board lead-wake envelopes that never flushed.
    var onBoardLeadWakeTimedOut: ((AgentWindowController) -> Void)?
    /// Board-tagged pending line was typed successfully (flush path).
    var onBoardDeliveryFlushed: ((AgentWindowController, String?, Bool) -> Void)?
    /// Peer wake-up delivery receipt. `true` means the compact inbox nudge
    /// reached the provider channel; `false` means it expired before a write.
    var onPeerDeliveryFlushed: ((AgentWindowController, String, Bool) -> Void)?
    /// A file dropped from the Buddy's image inventory into this terminal.
    /// The app stages a reference; it must not turn the drop into a peer task.
    var onImageDrop: ((AgentWindowController, URL) -> Bool)?
    /// User tapped Done/Blocked/Failed on the card board strip (user-origin result).
    var onBoardUserResultRequest: ((AgentWindowController, BoardResultStatus) -> Void)?
    /// Lifecycle observations for the session registry (created happens
    /// implicitly at init; ready/failed are terminal-observed best effort).
    var onLaunchStateChanged: ((AgentLaunchState) -> Void)?
    var onWorkspaceMCPUnavailable: ((AgentWindowController, String) -> Void)?
    var onCapabilityChanged: ((AgentWindowController, ProviderDelivery.Capability) -> Void)?

    /// Rolling tail of this agent's terminal output (status answers).
    let recorder = TerminalRecorder()
    /// The provider CLI reported missing — this card will never accept
    /// provider work in this session; new deliveries are refused.
    var isProviderMissing: Bool { didReportMissingProviderCLI }
    private(set) var deliveryCapability: ProviderDelivery.Capability
    var launchFailureReason: String?
    private(set) var launchFailureKind: AgentFailureKind?
    private(set) var capabilityFailureReason: String?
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
        self.deliveryCapability = ProviderDelivery.capability(providerID: provider.id, workspace: workspace)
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
        let card = Theme.makeTerminalGlass(cornerRadius: 12, tintAlpha: 0.07)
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
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleLabel)
        setWindowTitle(missingCLI: didReportMissingProviderCLI)

        let titleDivider = NSView()
        titleDivider.wantsLayer = true
        titleDivider.layer?.backgroundColor = Theme.border.withAlphaComponent(0.55).cgColor
        titleDivider.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleDivider)
        titleDividerView = titleDivider

        updateCardStatus(AgentCardStatus(
            launchState: .created,
            launchFailureKind: nil,
            launchFailureReason: nil,
            capability: deliveryCapability,
            capabilityFailureReason: nil,
            task: nil,
            queuedTaskCount: 0
        ))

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
        // English labels: Qwen/Grok users need an obvious
        // non-CLI report path on the card.
        boardDoneButton = makeBoardStripButton(title: "Done", color: Accent.mint.color, width: 38)
        boardDoneButton.toolTip = "Mark as complete (user override for collect)"
        boardDoneButton.setAccessibilityLabel("Board result complete")
        boardDoneButton.target = self
        boardDoneButton.action = #selector(boardStripDone)
        boardStrip.addSubview(boardDoneButton)
        boardBlockedButton = makeBoardStripButton(title: "Block", color: Accent.amber.color, width: 40)
        boardBlockedButton.toolTip = "Mark as blocked (user override)"
        boardBlockedButton.setAccessibilityLabel("Board result blocked")
        boardBlockedButton.target = self
        boardBlockedButton.action = #selector(boardStripBlocked)
        boardStrip.addSubview(boardBlockedButton)
        boardFailedButton = makeBoardStripButton(title: "Fail", color: Accent.red.color, width: 36)
        boardFailedButton.toolTip = "Mark as failed (user override)"
        boardFailedButton.setAccessibilityLabel("Board result failed")
        boardFailedButton.target = self
        boardFailedButton.action = #selector(boardStripFailed)
        boardStrip.addSubview(boardFailedButton)

        // Barely-there ink under the terminal — wallpaper should read through.
        let scrim = NSView()
        scrim.wantsLayer = true
        scrim.layer?.backgroundColor = Theme.terminalInk.withAlphaComponent(0.008).cgColor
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
            background: Theme.terminalTextPlaneColor
        )
        terminal.installImageDropSupport()
        terminal.onImageDrop = { [weak self] url in
            guard let self else { return false }
            return self.onImageDrop?(self, url) ?? false
        }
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
            self.expectsProviderLaunch = false
            self.isReadyForInput = true
            self.onLaunchStateChanged?(.ready)
            // The terminal owns the input permit.  `onInputReadinessChanged`
            // may already have queued a true value, or may run immediately
            // after this callback; never mint a second permit here.
            self.flushNextPendingInputIfSafe()
        }
        terminal.onProviderLaunchTimeout = { [weak self] in
            self?.providerLaunchTimedOut()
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
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -6),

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
            // Keep the pixel grip visually small, but give it a forgiving
            // hit target so resizing does not depend on catching one exact
            // corner pixel.
            resizeHandle.widthAnchor.constraint(equalToConstant: 30),
            resizeHandle.heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    @discardableResult
    func show(at origin: NSPoint, activate: Bool = true) -> Bool {
        window.setFrameOrigin(origin)
        return launch(activate: activate)
    }

    @discardableResult
    func show(frame: NSRect, activate: Bool = true) -> Bool {
        window.setFrame(frame, display: true)
        return launch(activate: activate)
    }

    /// Attach this card to PaintADE's background window. This is deliberately
    /// separate from `bringToCurrentWorkspace()`: moving a window to the
    /// *active* Space is wrong when an agent delegates in the background.
    func attachToWorkspaceAnchor(_ anchor: NSWindow?) {
        guard let anchor, anchor !== window else { return }
        if workspaceAnchorWindow === anchor,
           anchor.childWindows?.contains(where: { $0 === window }) == true {
            return
        }
        workspaceAnchorWindow?.removeChildWindow(window)
        workspaceAnchorWindow = anchor
        anchor.addChildWindow(window, ordered: .above)
    }

    /// Reassert child-window ownership after the background completes its
    /// native fullscreen transition. The parent, rather than
    /// `.moveToActiveSpace`, is the authority: a temporary active-Space move
    /// could strand a delegated worker on whichever Space happened to be
    /// frontmost during the callback.
    func bringToCurrentWorkspace() {
        if let anchor = workspaceAnchorWindow {
            anchor.removeChildWindow(window)
            anchor.addChildWindow(window, ordered: .above)
        }
        window.orderFront(nil)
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
        if let lastCardStatus { updateCardStatus(lastCardStatus) }
    }

    private func setChromeHovering(_ hovering: Bool) {
        let alpha: CGFloat = hovering ? 1.0 : 0.28
        closeButton?.animator().alphaValue = alpha
    }

    /// Apply the shared card projection. The lifecycle fact is rendered as a
    /// quiet text run in the same metadata line as provider and capability;
    /// the tooltip/accessibility detail carries the full explanation.
    func updateCardStatus(_ status: AgentCardStatus) {
        lastCardStatus = status
        setWindowTitle(missingCLI: didReportMissingProviderCLI)
    }

    private func compactStatusTitle(for status: AgentCardStatus) -> String {
        let line = status.primary
        let title: String
        switch line.title {
        case "AGENT · STARTING": title = "STARTING"
        case "AGENT · READY": title = "READY"
        case "AGENT · ERROR":
            switch status.launchFailureKind {
            case .cliMissing: title = "CLI MISSING"
            case .workspaceUnavailable: title = "WORKSPACE UNAVAILABLE"
            case .launchTimeout: title = "STARTUP ERROR"
            case .processExited: title = "PROVIDER EXITED"
            case .peerChannelUnavailable: title = "PEER ERROR"
            case .persistence: title = "PERSISTENCE ERROR"
            case .unknown, nil: title = "ERROR"
            }
        case "PEER CHANNEL · ERROR": title = "PEER ERROR"
        default: title = line.title
        }
        return title.lowercased()
    }

    private func statusColor(for tone: AgentCardStatusTone) -> NSColor {
        switch tone {
        case .starting: return Accent.amber.color
        case .ready: return Theme.textDim
        case .queued: return Accent.blue.color
        case .delivered: return Accent.cyan.color
        case .processing: return Accent.purple.color
        case .complete: return Accent.mint.color
        case .warning: return Accent.amber.color
        case .failed: return Accent.red.color
        }
    }

    /// Fail closed when a persisted workspace no longer exists. This helper
    /// is intentionally small so the launch guard cannot fall back to the
    /// user's home directory or start a provider in an unintended folder.
    private func failLaunch(reason: String, kind: AgentFailureKind, notify: Bool) {
        guard !didReportLaunchFailure else { return }
        didReportLaunchFailure = true
        launchFailureReason = reason
        launchFailureKind = kind
        // Startup failure and peer-channel availability are separate facts.
        // A provider can time out or exit after a valid native/fallback
        // channel was prepared; keep that capability visible instead of
        // reporting the unrelated MCP channel as unavailable. A workspace
        // refusal is different: no safe provider session exists for it.
        if kind == .workspaceUnavailable {
            updateDeliveryCapability(.unavailable)
        }
        onLaunchStateChanged?(.failed)
        if notify { onLaunchFailure?(self, reason) }
    }

    private func launch(activate: Bool) -> Bool {
        guard !isClosed else { return false }
        let directory: String
        if let workspace {
            let workspaceURL = URL(fileURLWithPath: workspace, isDirectory: true)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: workspace, isDirectory: &isDir),
                  isDir.boolValue,
                  !ProjectPathPolicy.isSymbolicLink(workspaceURL),
                  FileManager.default.isReadableFile(atPath: workspace),
                  FileManager.default.isWritableFile(atPath: workspace) else {
                failLaunch(
                    reason: "The workspace is unavailable or is not readable and writable.",
                    kind: .workspaceUnavailable,
                    notify: true
                )
                return false
            }
            directory = workspace
        } else {
            directory = NSHomeDirectory()
        }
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
        _ = prepareWorkspaceMCP()
        // MCP injection is session-scoped; peer work itself stays in the
        // durable inbox and is never pasted into the provider terminal.
        let command = ProviderDelivery.launchCommand(base: launchConfiguration.command, providerID: provider.id)
        expectsProviderLaunch = command?.isEmpty == false
        terminal.setLaunchCommand(command)
        terminal.startProcess(
            executable: shell,
            environment: PaintADETooling.terminalEnvironment(
                agentName: name,
                agentID: agentID,
                agentToken: provider.isPlainShell ? nil : agentToken,
                extra: [:]
            ),
            currentDirectory: directory
        )
        if expectsProviderLaunch {
            terminal.beginProviderLaunchTimeout()
        }
        terminal.captureRootProcessIdentity()
        if expectsProviderLaunch {
            // Keep the handshake window open until the provider is observed
            // or the terminal's bounded launch timeout settles it. A fixed
            // eight-second cutoff used to let a slow provider fall back to a
            // raw shell without a visible failure.
            recentLaunchOutput = ""
        }
        window.makeFirstResponder(terminal)
        // Gentle fade-in (Reduce Motion: appear instantly).
        Theme.animate(
            duration: 0.35,
            timingFunction: CAMediaTimingFunction(name: .easeOut),
            changes: { [weak self] in self?.window.animator().alphaValue = 1 }
        )
        return true
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        stopRuntimeResources()
        workspaceAnchorWindow?.removeChildWindow(window)
        workspaceAnchorWindow = nil
        window.close()
        onClose?(self)
        releaseCallbacks()
    }

    /// Drop AppKit-facing callbacks so a closed controller cannot keep
    /// WindowManager (or itself) alive through a strong capture.
    func releaseCallbacks() {
        onLaunchStateChanged = nil
        onFrameChanged = nil
        onVisualContentChanged = nil
        onDidBecomeKey = nil
        onProviderUnavailable = nil
        onLaunchFailure = nil
        onClose = nil
        onCloseRequest = nil
        onImageDrop = nil
        onPeerDeliveryFlushed = nil
        onBoardAssignmentTimedOut = nil
        onBoardLeadWakeTimedOut = nil
        onBoardDeliveryFlushed = nil
        onBoardUserResultRequest = nil
        onWorkspaceMCPUnavailable = nil
        onCapabilityChanged = nil
    }

    /// Tear down a controller that failed before it entered WindowManager's
    /// live-card collection. This deliberately does not fire `onClose`.
    func discardBeforeShowing() {
        guard !isClosed else { return }
        isClosed = true
        stopRuntimeResources()
        workspaceAnchorWindow?.removeChildWindow(window)
        workspaceAnchorWindow = nil
        window.close()
        releaseCallbacks()
    }

    /// App termination is deliberately not a user closing a card. The card
    /// still owns a live PTY and a workspace MCP lease, both of which must be
    /// torn down before the app exits.
    func terminateForAppShutdown() {
        guard !isClosed else { return }
        isClosed = true
        stopRuntimeResources()
        workspaceAnchorWindow?.removeChildWindow(window)
        workspaceAnchorWindow = nil
        window.close()
        releaseCallbacks()
    }

    private func stopRuntimeResources() {
        // Board pending input must not silently disappear on close; the
        // timeout callbacks settle the explicit compatibility state.
        abandonPendingInputs()
        releaseWorkspaceMCPConfiguration()
        terminal.terminateProcessTree()
    }

    /// Write a peer line into this terminal. User/Voice get the real task
    /// body. Agent-to-agent still gets only the inbox pointer.
    @discardableResult
    func deliverPeerToTerminal(text: String, messageID: String) -> Bool {
        guard !messageID.isEmpty else { return false }
        guard !provider.isPlainShell else {
            onPeerDeliveryFlushed?(self, messageID, false)
            return false
        }
        return enqueueOrSend(
            text: TerminalInput.submitting(text),
            boardAssignmentId: nil,
            boardLeadWake: false,
            peerMessageID: messageID
        ) == .written
    }

    /// Agent-to-agent inbox nudge. The body stays in MCP; this is not a task.
    @discardableResult
    func wakeForPeerMessage(messageID: String) -> Bool {
        deliverPeerToTerminal(text: PeerMessaging.inboxWakeup, messageID: messageID)
    }

    /// Write a compact control line into this agent's terminal. If the
    /// provider is not ready yet, the line waits behind the input permit.
    private struct PendingInput {
        let boardAssignmentId: String?
        let boardLeadWake: Bool
        let peerMessageID: String?
        let text: String
        /// When this entry was enqueued — board tags use a longer receipt window.
        let enqueuedAt: Date

        init(
            boardAssignmentId: String?,
            boardLeadWake: Bool,
            text: String,
            enqueuedAt: Date,
            peerMessageID: String? = nil
        ) {
            self.boardAssignmentId = boardAssignmentId
            self.boardLeadWake = boardLeadWake
            self.peerMessageID = peerMessageID
            self.text = text
            self.enqueuedAt = enqueuedAt
        }
    }
    private var isReadyForInput = false
    /// A launch-ready CLI is not automatically safe to type into forever.
    /// This permit is consumed by each automatic nudge and re-opened only by
    /// a later, observed provider prompt.
    private var isProviderInputSafe = false
    private var pendingInputs: [PendingInput] = []
    private var pendingInputTimeout: DispatchWorkItem?
    private var pendingInputRetry: DispatchWorkItem?
    private let pendingInputTimeoutInterval: TimeInterval = 30
    private let pendingInputRetryMinimum: TimeInterval = 0.4
    private let pendingInputRetryMaximum: TimeInterval = 4.0
    private var pendingInputRetryDelay: TimeInterval = 0.4
    private let maximumPendingInputs = 32
    private let maximumInputCharacters = 32_000
    /// Board envelopes must not share the silent 30s drop — 90s then failDelivery.
    private let boardPendingTimeoutInterval: TimeInterval = 90
    private var boardPendingTimeout: DispatchWorkItem?

    @discardableResult
    func sendInput(_ text: String) -> Bool {
        enqueueOrSend(text: text, boardAssignmentId: nil, boardLeadWake: false) == .written
    }

    /// Board assign / lead-wake path: tagged so timeouts call board fail paths.
    /// - Returns `.written` if written immediately (`pty`).
    /// - Returns `.queued` if queued (`pty-queued`) — still a live receipt.
    /// - Returns `.rejected` if validation or the bounded input queue refused
    ///   the line; callers must not persist a new Board assignment then.
    @discardableResult
    func sendBoardInput(_ text: String, boardAssignmentId: String? = nil, boardLeadWake: Bool = false) -> AgentInputSendResult {
        enqueueOrSend(
            text: text,
            boardAssignmentId: boardAssignmentId,
            boardLeadWake: boardLeadWake
        )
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
        boardAssignmentId: String?,
        boardLeadWake: Bool,
        peerMessageID: String? = nil
    ) -> AgentInputSendResult {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= maximumInputCharacters else {
            if let peerMessageID {
                onPeerDeliveryFlushed?(self, peerMessageID, false)
            }
            return .rejected
        }
        let entry = PendingInput(
            boardAssignmentId: boardAssignmentId,
            boardLeadWake: boardLeadWake,
            text: text,
            enqueuedAt: Date(),
            peerMessageID: peerMessageID
        )
        let isBoard = boardAssignmentId != nil || boardLeadWake
        let isPeer = peerMessageID != nil

        // Wake-ups are idempotent. Do not let repeated callbacks create a
        // second PTY line for the same durable message.
        if let peerMessageID,
           pendingInputs.contains(where: { $0.peerMessageID == peerMessageID }) {
            return .queued
        }

        // Prefer the strict one-permit path (safe for busy TUIs).
        if isReadyForInput, isProviderInputSafe, pendingInputs.isEmpty {
            isProviderInputSafe = false
            if terminal.sendAutomaticInput(text) {
                if isBoard {
                    onBoardDeliveryFlushed?(self, boardAssignmentId, boardLeadWake)
                }
                if let peerMessageID {
                    onPeerDeliveryFlushed?(self, peerMessageID, true)
                }
                return .written
            }
        }

        // Board/lead-wake: if the provider is up but the permit never re-arms
        // (Codex/Claude footer repaint), force the envelope into the PTY so the
        // strip and the terminal cannot diverge. Never force while the card is
        // actively emitting output.
        let activityNow = recorder.activity(now: Date())
        if isBoard,
           pendingInputs.isEmpty,
           PeerWakeForcePolicy.shouldForceBoard(
               hasProviderLaunched: terminal.hasProviderLaunched,
               isReadyForInput: isReadyForInput,
               activity: activityNow
           ) {
            isProviderInputSafe = false
            if terminal.forceSendInput(text) {
                if !isReadyForInput { isReadyForInput = true }
                onBoardDeliveryFlushed?(self, boardAssignmentId, boardLeadWake)
                if let peerMessageID {
                    onPeerDeliveryFlushed?(self, peerMessageID, true)
                }
                NSLog("[Delivery] board force-send to \(name) (\(provider.id))")
                return .written
            }
        }

        // Peer PTY writes are either the real user/voice task or an agent
        // inbox pointer. Force only when the provider looks ready or still
        // sits at a prompt; silent "thinking" gaps must queue + retry
        // instead of injecting into a mid-turn TUI.
        if isPeer,
           pendingInputs.isEmpty,
           PeerWakeForcePolicy.shouldForceWake(
               hasProviderLaunched: terminal.hasProviderLaunched,
               isReadyForInput: isReadyForInput,
               activity: activityNow
           ) {
            isProviderInputSafe = false
            if terminal.forceSendInput(text) {
                if !isReadyForInput { isReadyForInput = true }
                if let peerMessageID {
                    onPeerDeliveryFlushed?(self, peerMessageID, true)
                }
                NSLog("[Delivery] peer/direct force-wake to \(name) (\(provider.id))")
                return .written
            }
        }

        guard pendingInputs.count < maximumPendingInputs else {
            if let peerMessageID {
                onPeerDeliveryFlushed?(self, peerMessageID, false)
            }
            // A Board assignment is persisted only by BoardOrchestration after
            // this call. Do not fire its timeout callback synchronously here:
            // that callback would run before a provisional assignment exists.
            return .rejected
        }
        pendingInputs.append(entry)
        schedulePendingInputTimeout()
        if isPeer { schedulePendingInputRetry() }
        if isBoard {
            scheduleBoardPendingTimeout()
        }
        return .queued
    }

    /// Board compatibility keeps an explicit lead marker; peer messaging
    /// itself never consults this role.
    func setOrchestrator(_ enabled: Bool) {
        isOrchestrator = enabled
        setWindowTitle(missingCLI: didReportMissingProviderCLI)
        if let lastCardStatus { updateCardStatus(lastCardStatus) }
    }

    private func makeBoardStripButton(title: String, color: NSColor, width: CGFloat = 36) -> NSButton {
        let b = NSButton(title: title, target: nil, action: nil)
        b.isBordered = false
        b.bezelStyle = .inline
        b.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
        b.contentTintColor = color
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: width).isActive = true
        b.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return b
    }

    /// Show/hide the Done/Block/Fail strip for an open board assignment.
    func setBoardAssignmentChrome(assignmentId: String?, shortLabel: String?) {
        boardAssignmentId = assignmentId
        let open = assignmentId != nil
        boardStrip.isHidden = !open
        boardStripHeight.constant = open ? 22 : 0
        if open {
            let idShort = String((assignmentId ?? "").suffix(6))
            let task = shortLabel.map { String($0.prefix(22)) } ?? ""
            // Hint the report path in the strip label (Happy Path P0.1).
            boardStripLabel.stringValue = task.isEmpty
                ? "Board \(idShort) · Done?"
                : "\(task) · \(idShort)"
        }
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    /// Immediate PTY write only — never queues. Used for optional reminders so
    /// a busy TUI cannot leave untagged pending that the 30s timer silent-drops
    /// or a board-tagged timeout that would falsely failDelivery.
    @discardableResult
    func trySendImmediate(_ text: String) -> Bool {
        guard isReadyForInput, isProviderInputSafe, pendingInputs.isEmpty else { return false }
        isProviderInputSafe = false
        return terminal.sendAutomaticInput(text)
    }

    /// Add non-submitting text to the provider's current composer. This is
    /// intentionally separate from sendInput()/peer wake-ups: a manual image
    /// drop may provide a path, but the user still owns the prompt and Return.
    @discardableResult
    func insertManualText(_ text: String) -> Bool {
        terminal.insertUserText(text)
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

    @objc private func handleAppearanceChange() { retheme() }

    private func retheme() {
        if let terminal {
            terminal.nativeForegroundColor = Theme.text
            terminal.caretColor = Theme.cursor
            terminal.applyTextPreservingGlass(
                background: Theme.terminalTextPlaneColor
            )
        }
        scrimView?.layer?.backgroundColor = Theme.terminalInk.withAlphaComponent(0.008).cgColor
        titleDividerView?.layer?.backgroundColor = Theme.border.withAlphaComponent(0.55).cgColor
        setWindowTitle(missingCLI: didReportMissingProviderCLI)
        if let lastCardStatus { updateCardStatus(lastCardStatus) }
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    private func flushNextPendingInputIfSafe() {
        guard isReadyForInput, !pendingInputs.isEmpty else { return }
        let pending = pendingInputs[0]
        let isBoard = pending.boardAssignmentId != nil || pending.boardLeadWake

        var wrote = false
        if isProviderInputSafe {
            isProviderInputSafe = false
            wrote = terminal.sendAutomaticInput(pending.text)
        }
        // Re-arm path for board/peer lines stuck behind a dead permit.
        let activityNow = recorder.activity(now: Date())
        if !wrote,
           isBoard,
           PeerWakeForcePolicy.shouldForceBoard(
               hasProviderLaunched: terminal.hasProviderLaunched,
               isReadyForInput: isReadyForInput,
               activity: activityNow
           ) {
            isProviderInputSafe = false
            wrote = terminal.forceSendInput(pending.text)
            if wrote {
                NSLog("[Delivery] board force-flush to \(name) (\(provider.id))")
            }
        }
        if !wrote,
           pending.peerMessageID != nil,
           PeerWakeForcePolicy.shouldForceWake(
               hasProviderLaunched: terminal.hasProviderLaunched,
               isReadyForInput: isReadyForInput,
               activity: activityNow
           ) {
            isProviderInputSafe = false
            wrote = terminal.forceSendInput(pending.text)
            if wrote {
                NSLog("[Delivery] peer force-flush to \(name) (\(provider.id))")
            }
        }
        guard wrote else {
            // The queue head remains intact until a fresh, live input permit
            // exists. This is the final no-loss backstop for stale callbacks.
            schedulePendingInputTimeout()
            if pending.peerMessageID != nil {
                pendingInputRetryDelay = min(
                    pendingInputRetryDelay * 2,
                    pendingInputRetryMaximum
                )
                schedulePendingInputRetry()
            }
            return
        }
        pendingInputs.removeFirst()
        // Board receipt: upgrade delivery / lead wake after a real write.
        if isBoard {
            onBoardDeliveryFlushed?(self, pending.boardAssignmentId, pending.boardLeadWake)
        }
        if let peerMessageID = pending.peerMessageID {
            onPeerDeliveryFlushed?(self, peerMessageID, true)
        }
        // `sendAutomaticInput` synchronously consumes the terminal permit;
        // mirror it locally so another queued task cannot slip through until
        // the provider paints a fresh prompt.
        if pendingInputs.isEmpty {
            pendingInputTimeout?.cancel()
            pendingInputTimeout = nil
            pendingInputRetryDelay = pendingInputRetryMinimum
        }
        if pendingInputs.contains(where: { $0.peerMessageID != nil }) {
            pendingInputRetryDelay = pendingInputRetryMinimum
            schedulePendingInputRetry()
        } else {
            pendingInputRetry?.cancel()
            pendingInputRetry = nil
        }
        if !pendingInputs.contains(where: { $0.boardAssignmentId != nil || $0.boardLeadWake }) {
            boardPendingTimeout?.cancel()
            boardPendingTimeout = nil
        }
    }

    /// Peer wake-ups may arrive during the last few hundred milliseconds of a
    /// provider render. There is no guarantee that the provider emits a new
    /// prompt/readiness callback afterwards, so retry the compact nudge while
    /// its durable receipt remains queued.
    private func schedulePendingInputRetry() {
        guard pendingInputRetry == nil,
              pendingInputs.contains(where: { $0.peerMessageID != nil }) else { return }
        let delay = pendingInputRetryDelay
        let retry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingInputRetry = nil
            self.flushNextPendingInputIfSafe()
        }
        pendingInputRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
    }

    private func schedulePendingInputTimeout() {
        guard pendingInputTimeout == nil else { return }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingInputTimeout = nil
            // Board-tagged lines keep waiting for the 90s board receipt timer.
            let timedOutPeerIDs = self.pendingInputs
                .filter { $0.boardAssignmentId == nil && !$0.boardLeadWake }
                .compactMap(\.peerMessageID)
            self.pendingInputs.removeAll {
                $0.boardAssignmentId == nil && !$0.boardLeadWake
            }
            for messageID in timedOutPeerIDs {
                self.onPeerDeliveryFlushed?(self, messageID, false)
            }
            if self.pendingInputs.isEmpty {
                self.boardPendingTimeout?.cancel()
                self.boardPendingTimeout = nil
            }
            if !self.pendingInputs.contains(where: { $0.peerMessageID != nil }) {
                self.pendingInputRetry?.cancel()
                self.pendingInputRetry = nil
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

    /// A missing provider command must settle every queued delivery visibly.
    private func abandonPendingInputs() {
        let peerMessageIDs = pendingInputs.compactMap(\.peerMessageID)
        let boardIDs = pendingInputs.compactMap(\.boardAssignmentId)
        let hadLeadWake = pendingInputs.contains(where: \.boardLeadWake)
        pendingInputs.removeAll()
        boardPendingTimeout?.cancel()
        boardPendingTimeout = nil
        pendingInputTimeout?.cancel()
        pendingInputTimeout = nil
        pendingInputRetry?.cancel()
        pendingInputRetry = nil
        pendingInputRetryDelay = pendingInputRetryMinimum
        for messageID in peerMessageIDs {
            onPeerDeliveryFlushed?(self, messageID, false)
        }
        if !boardIDs.isEmpty {
            onBoardAssignmentTimedOut?(self, boardIDs)
        }
        if hadLeadWake {
            onBoardLeadWakeTimedOut?(self)
        }
    }

    private func releaseWorkspaceMCPConfiguration() {
        WorkspaceMCPConfiguration.release(workspaceMCPLease)
        workspaceMCPLease = nil
        QwenProjectMCPConfiguration.release(qwenMCPLease)
        qwenMCPLease = nil
    }

    private func updateDeliveryCapability(
        _ capability: ProviderDelivery.Capability,
        issue: String? = nil
    ) {
        workspaceMCPAvailable = capability == .nativeMCP
        let changed = deliveryCapability != capability
        deliveryCapability = capability
        if changed {
            onCapabilityChanged?(self, capability)
        }
        if let issue, !didReportMissingWorkspaceMCP {
            didReportMissingWorkspaceMCP = true
            capabilityFailureReason = issue
            onWorkspaceMCPUnavailable?(self, issue)
        }
        if capability != .unavailable, !didReportMissingWorkspaceMCP {
            capabilityFailureReason = nil
        }
        setWindowTitle(missingCLI: didReportMissingProviderCLI)
        if let lastCardStatus { updateCardStatus(lastCardStatus) }
    }

    private func prepareWorkspaceMCP() -> Bool {
        if didPrepareWorkspaceMCP { return workspaceMCPAvailable }
        didPrepareWorkspaceMCP = true
        let helper = PaintADEMCPSession.helperURL()
        let fallbackAvailable = PaintADETooling.helperDirectory != nil

        guard let helper else {
            updateDeliveryCapability(
                fallbackAvailable ? .cliFallback : .unavailable,
                issue: "PaintADE MCP is unavailable in the app bundle."
            )
            return false
        }

        if provider.id == "qwen" {
            if qwenMCPLease != nil {
                updateDeliveryCapability(.nativeMCP)
                return true
            }
            if let lease = QwenProjectMCPConfiguration.acquire(helper: helper, workspace: workspace) {
                qwenMCPLease = lease
                updateDeliveryCapability(.nativeMCP)
                return true
            }
            if QwenProjectMCPConfiguration.hasCompatiblePaintADEServer(helper: helper, workspace: workspace) {
                updateDeliveryCapability(.nativeMCP)
                return true
            }
            updateDeliveryCapability(
                fallbackAvailable ? .cliFallback : .unavailable,
                issue: "Qwen MCP could not be prepared safely for this workspace."
            )
            return false
        }

        guard ProviderDelivery.supportsPeerMCP(provider.id) else {
            updateDeliveryCapability(fallbackAvailable ? .cliFallback : .unavailable)
            return false
        }

        if provider.id == "claude" || provider.id == "codex" {
            let prepared = PaintADEMCPSession.command(
                base: launchConfiguration.command,
                providerID: provider.id
            )
            let native = provider.id == "claude"
                ? prepared?.contains("--mcp-config") == true
                : prepared?.contains("mcp_servers.paintade") == true
            updateDeliveryCapability(
                native ? .nativeMCP : (fallbackAvailable ? .cliFallback : .unavailable),
            issue: native ? nil : "The session-local MCP setup for \(provider.label) failed."
            )
            return native
        }

        if provider.id == "opencode" {
            let native = ProviderDelivery.isMCPConfigured(providerID: provider.id, workspace: workspace)
            updateDeliveryCapability(
                native ? .nativeMCP : (fallbackAvailable ? .cliFallback : .unavailable),
                issue: native ? nil : "OpenCode does not point to the current PaintADE MCP helper."
            )
            return native
        }

        if workspaceMCPLease != nil {
            updateDeliveryCapability(.nativeMCP)
            return true
        }
        if let lease = WorkspaceMCPConfiguration.acquire(helper: helper, workspace: workspace) {
            workspaceMCPLease = lease
            updateDeliveryCapability(.nativeMCP)
            return true
        }
        if WorkspaceMCPConfiguration.hasCompatiblePaintADEServer(helper: helper, workspace: workspace) {
            updateDeliveryCapability(.nativeMCP)
            return true
        }
        updateDeliveryCapability(
            fallbackAvailable ? .cliFallback : .unavailable,
            issue: "Gemini MCP could not be prepared safely for this workspace."
        )
        return false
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
        let result = NSMutableAttributedString(string: name, attributes: baseAttributes)
        result.append(NSAttributedString(string: "  ·  ", attributes: separatorAttributes))
        result.append(NSAttributedString(string: provider.label.lowercased(), attributes: providerAttributes))
        let capabilityColor: NSColor = switch deliveryCapability {
        case .nativeMCP: Accent.mint.color.withAlphaComponent(0.68)
        case .cliFallback: Accent.amber.color.withAlphaComponent(0.72)
        case .unavailable: NSColor.systemRed.withAlphaComponent(0.78)
        }
        result.append(NSAttributedString(string: "  ·  \(deliveryCapability.rawValue)", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: max(7, 8 * displayedCanvasScale), weight: .medium),
            .foregroundColor: capabilityColor,
        ]))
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
        if missingCLI || didReportMissingWorkspaceMCP {
            result.append(NSAttributedString(string: didReportMissingWorkspaceMCP ? "  mcp?" : "  cli?", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: max(7, 9 * displayedCanvasScale), weight: .semibold),
                .foregroundColor: NSColor.systemRed.withAlphaComponent(0.72),
            ]))
        }

        // The lifecycle fact is deliberately another attributed run in this
        // exact metadata string. Reusing the same middle-dot separator,
        // spacing, font and baseline makes it indistinguishable from yolo and
        // the MCP capability beside it; there is no second badge geometry.
        if let status = lastCardStatus {
            let line = status.primary
            let lifecycleColor = statusColor(for: line.tone)
            let lifecycleAlpha: CGFloat = line.tone == .failed ? 0.84 : 0.52
            result.append(NSAttributedString(string: "  ·  \(compactStatusTitle(for: status))", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: max(7, 9 * displayedCanvasScale), weight: .medium),
                .foregroundColor: lifecycleColor.withAlphaComponent(lifecycleAlpha),
            ]))
        }
        titleLabel.attributedStringValue = result

        // Risk detail lives off-chrome so title bars stay fleet-quiet.
        var tooltipLines: [String] = []
        if let badge = launchConfiguration.badge, badge.hasPrefix("yolo") {
            let unsandboxed = launchConfiguration.command?.contains("sandbox") == true
                || launchConfiguration.command?.contains("dangerously-bypass") == true
            tooltipLines.append(unsandboxed
                ? "CLI-YOLO · Sandbox bypassed (unsandboxed)"
                : "CLI-YOLO · provider confirmations skipped")
        } else if let badge = launchConfiguration.badge {
            tooltipLines.append("Agent permissions: \(badge)")
        }
        if let status = lastCardStatus {
            let line = status.primary
            tooltipLines.append("\(line.title) · \(line.detail)")
            titleLabel.setAccessibilityLabel("\(name), \(provider.label), \(line.title), \(line.detail)")
        } else {
            titleLabel.setAccessibilityLabel("\(name), \(provider.label)")
        }
        if let guidance = ProviderDelivery.capabilityGuidance(
            providerID: provider.id,
            capability: deliveryCapability
        ) {
            tooltipLines.append(guidance)
        }
        if let capabilityFailureReason,
           !capabilityFailureReason.isEmpty,
           !tooltipLines.contains(capabilityFailureReason) {
            tooltipLines.append(capabilityFailureReason)
        }
        titleLabel.toolTip = tooltipLines.isEmpty ? nil : tooltipLines.joined(separator: "\n")
    }

    private func providerLaunchTimedOut() {
        guard expectsProviderLaunch, !didReportMissingProviderCLI, !didReportLaunchFailure else { return }
        expectsProviderLaunch = false
        failLaunch(
            reason: "\(provider.label) did not provide an interactive prompt within \(Int(AgentTerminalView.providerLaunchTimeout))s.",
            kind: .launchTimeout,
            notify: true
        )
        terminal.terminateProcessTree()
    }

    private func inspectProviderLaunchOutput(_ slice: ArraySlice<UInt8>) {
        guard expectsProviderLaunch,
              !didReportMissingProviderCLI,
              let command = provider.command?.lowercased() else { return }
        let chunk = String(decoding: slice, as: UTF8.self).lowercased()
        recentLaunchOutput = String((recentLaunchOutput + chunk).suffix(600))
        guard ProviderLaunchReadiness.isMissingProviderCommandOutput(
            recentLaunchOutput,
            command: command
        ) else { return }
        didReportMissingProviderCLI = true
        deliveryCapability = .unavailable
        launchFailureKind = .cliMissing
        launchFailureReason = "\(provider.label) CLI is missing"
        onCapabilityChanged?(self, .unavailable)
        expectsProviderLaunch = false
        terminal.cancelProviderLaunchTimeout()
        // Never let a queued peer or board wake-up fall through to the raw
        // shell after a missing provider command.
        pendingInputTimeout?.cancel()
        pendingInputTimeout = nil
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
        guard !isClosed, !didReportLaunchFailure, !didReportMissingProviderCLI else { return }
        isReadyForInput = false
        isProviderInputSafe = false
        pendingInputTimeout?.cancel()
        pendingInputTimeout = nil
        pendingInputRetry?.cancel()
        pendingInputRetry = nil
        abandonPendingInputs()
        releaseWorkspaceMCPConfiguration()
        let reason: String
        if let exitCode {
            reason = exitCode == 0
                ? "The \(provider.label) provider exited before it could accept more work."
                : "The \(provider.label) provider exited unexpectedly (code \(exitCode))."
        } else {
            reason = "The \(provider.label) provider exited unexpectedly."
        }
        // Keep the card alive so the user can see and recover from a provider
        // crash. A process exit is not a user close and must not erase the
        // agent registry or durable peer context.
        failLaunch(reason: reason, kind: .processExited, notify: true)
    }
}
