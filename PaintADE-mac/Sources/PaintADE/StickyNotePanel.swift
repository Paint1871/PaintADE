import AppKit

private final class StickyNoteWindow: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// One project-scoped scratch note. Sending uses the same user/voice
/// terminal path as the command dock — never an inbox wake-up.
final class StickyNotePanel: NSObject, NSTextViewDelegate, NSWindowDelegate {
    private let panel: NSPanel
    private let glass: GlassSurface
    private let titleLabel = NSTextField(labelWithString: "Sticky note")
    private let projectLabel = NSTextField(labelWithString: "Default page")
    private let statusLabel = NSTextField(labelWithString: "")
    private let sendButton = NSButton(title: "Send to focused agent", target: nil, action: nil)
    private let closeButton = NSButton(title: "×", target: nil, action: nil)
    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private var isPresented = false
    private var wantsPresentation = false
    private var saveWork: DispatchWorkItem?
    private var isApplyingText = false
    private var keyDownMonitor: Any?
    private var workspaceFrameResolver = WorkspaceFrameResolver()
    private weak var attachedParent: NSWindow?

    var textProvider: (() -> String)?
    var projectNameProvider: (() -> String)?
    var pageIDProvider: (() -> String)?
    var focusedAgentProvider: (() -> String?)?
    var onSave: ((String, String) -> Bool)?
    var onSend: (() -> (ok: Bool, name: String?, message: String))?
    var screenProvider: (() -> NSScreen?)?
    private var loadedPageID = WorkspaceDesk.defaultPageID
    private var hasCustomPosition = false
    private var applyingAnchor = false

    private static let width: CGFloat = 320
    private static let height: CGFloat = 280

    override init() {
        panel = StickyNoteWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        glass = Theme.makeGlass(cornerRadius: 12, tintAlpha: Theme.glassAlphaPopup)
        super.init()

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.delegate = self
        panel.becomesKeyOnlyIfNeeded = false
        panel.setAccessibilityElement(true)
        panel.setAccessibilityLabel("PaintADE sticky note")
        panel.contentView = glass

        titleLabel.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = Theme.text
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(titleLabel)

        projectLabel.font = Theme.mono(10)
        projectLabel.textColor = Theme.textDim
        projectLabel.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(projectLabel)

        closeButton.isBordered = false
        closeButton.font = NSFont.monospacedSystemFont(ofSize: 14, weight: .medium)
        closeButton.contentTintColor = Theme.textDim
        closeButton.setAccessibilityLabel("Close sticky note")
        closeButton.target = self
        closeButton.action = #selector(hideClicked)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(closeButton)

        textView.delegate = self
        textView.isRichText = false
        textView.font = Theme.mono(12)
        textView.textColor = Theme.text
        textView.insertionPointColor = Theme.cursor
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: Self.width - 28, height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: 0, height: 96)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityLabel("Sticky note text")

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.wantsLayer = true
        scrollView.layer?.cornerRadius = 8
        scrollView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
        glass.addSubview(scrollView)

        sendButton.isBordered = false
        sendButton.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        sendButton.contentTintColor = Theme.cursor
        sendButton.setAccessibilityLabel("Send sticky note to the focused agent")
        sendButton.setAccessibilityHelp("Types the note into the focused agent terminal. It does not use the peer inbox.")
        sendButton.target = self
        sendButton.action = #selector(sendClicked)
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(sendButton)

        statusLabel.font = Theme.mono(9)
        statusLabel.textColor = Theme.textDim
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 15),
            titleLabel.topAnchor.constraint(equalTo: glass.topAnchor, constant: 13),
            projectLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            projectLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
            closeButton.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -10),
            closeButton.topAnchor.constraint(equalTo: glass.topAnchor, constant: 8),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),
            scrollView.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 14),
            scrollView.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -14),
            scrollView.topAnchor.constraint(equalTo: projectLabel.bottomAnchor, constant: 10),
            scrollView.bottomAnchor.constraint(equalTo: sendButton.topAnchor, constant: -8),
            sendButton.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            sendButton.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -12),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: sendButton.trailingAnchor, constant: 8),
            statusLabel.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: sendButton.centerYAnchor),
        ])
    }

    deinit {
        saveWork?.cancel()
        if let keyDownMonitor { NSEvent.removeMonitor(keyDownMonitor) }
    }

    var isVisible: Bool { isPresented }

    func attach(to parent: NSWindow?) {
        if let parent,
           attachedParent === parent,
           parent.childWindows?.contains(where: { $0 === panel }) == true {
            return
        }
        if attachedParent !== parent {
            hasCustomPosition = false
        }
        if parent == nil, attachedParent == nil { return }
        let wasVisible = panel.isVisible
        attachedParent?.removeChildWindow(panel)
        attachedParent = parent
        parent?.addChildWindow(panel, ordered: .above)
        guard isPresented && wasVisible else {
            panel.orderOut(nil)
            return
        }
        panel.orderFront(nil)
    }

    func toggle() {
        if isPresented || wantsPresentation { hide() } else { show() }
    }

    func show() {
        wantsPresentation = true
        reloadFromStore()
        if isPresented {
            refreshSendTitle()
            bringToFront()
            return
        }
        guard placeOnWorkspace() else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wantsPresentation, !self.isPresented else { return }
                self.reloadFromStore()
                guard self.placeOnWorkspace() else {
                    self.wantsPresentation = false
                    return
                }
                self.presentAnchored()
            }
            return
        }
        presentAnchored()
    }

    func hide() {
        flushSave()
        wantsPresentation = false
        guard isPresented else { return }
        isPresented = false
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
            self.keyDownMonitor = nil
        }
        panel.orderOut(nil)
        panel.alphaValue = 0
    }

    func reloadIfVisible(force: Bool = false) {
        guard isPresented else { return }
        if force {
            flushSave()
            reloadFromStore()
            refreshSendTitle()
            return
        }
        if saveWork != nil || panel.firstResponder is NSTextView {
            refreshSendTitle()
            return
        }
        reloadFromStore()
        refreshSendTitle()
    }

    func reanchorWorkspace() {
        guard wantsPresentation else { return }
        if !hasCustomPosition, !placeOnWorkspace() { return }
        if !isPresented { presentAnchored() }
        else { bringToFront(makeKey: false) }
    }

    func bringToFront(makeKey: Bool = true) {
        guard isPresented, panel.isVisible else { return }
        let frame = panel.frame
        if let parent = attachedParent {
            parent.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        if makeKey { panel.makeKey() }
    }

    func textDidChange(_ notification: Notification) {
        guard !isApplyingText else { return }
        scheduleSave()
        statusLabel.stringValue = "Saving…"
        statusLabel.textColor = Theme.textDim
    }

    private func presentAnchored() {
        isPresented = true
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        bringToFront(makeKey: true)
        panel.makeFirstResponder(textView)
        layoutTextView()
        Theme.animate(duration: 0.12, timingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in
            self?.panel.animator().alphaValue = 1
        }
        if keyDownMonitor == nil {
            keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isPresented, event.keyCode == 53 else { return event }
                guard event.window === self.panel else { return event }
                self.hide()
                return nil
            }
        }
    }

    private func reloadFromStore() {
        loadedPageID = pageIDProvider?() ?? WorkspaceDesk.defaultPageID
        projectLabel.stringValue = projectNameProvider?() ?? "Default page"
        let text = textProvider?() ?? ""
        if textView.string != text {
            isApplyingText = true
            textView.string = text
            isApplyingText = false
        }
        refreshSendTitle()
        statusLabel.stringValue = "Saved on this project page"
        statusLabel.textColor = Theme.textDim
    }

    private func refreshSendTitle() {
        if let name = focusedAgentProvider?() {
            sendButton.title = "Send to \(name)"
            sendButton.isEnabled = true
        } else {
            sendButton.title = "Send to focused agent"
            sendButton.isEnabled = true
        }
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.flushSave()
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func flushSave() {
        saveWork?.cancel()
        saveWork = nil
        let text = textView.string
        if onSave?(text, loadedPageID) == true {
            statusLabel.stringValue = "Saved on this project page"
            statusLabel.textColor = Theme.textDim
        } else {
            statusLabel.stringValue = "Note could not be saved"
            statusLabel.textColor = Accent.amber.color
        }
    }

    private func placeOnWorkspace() -> Bool {
        let candidateFrame = screenProvider?()?.visibleFrame
            ?? attachedParent?.screen?.visibleFrame
            ?? attachedParent?.frame
        guard let screen = workspaceFrameResolver.resolve(candidateFrame) else {
            return false
        }
        let x = screen.minX + 24
        let y = screen.minY + 92
        applyingAnchor = true
        panel.setFrame(NSRect(x: x, y: y, width: Self.width, height: Self.height), display: false)
        applyingAnchor = false
        layoutTextView()
        return true
    }

    private func layoutTextView() {
        let width = max(scrollView.contentView.bounds.width, 1)
        let height = max(scrollView.contentView.bounds.height, 96)
        textView.minSize = NSSize(width: width, height: height)
        if textView.frame.width != width || textView.frame.height < height {
            textView.frame = NSRect(x: 0, y: 0, width: width, height: max(textView.frame.height, height))
        }
        textView.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    }

    func windowDidMove(_ notification: Notification) {
        if !applyingAnchor {
            hasCustomPosition = true
        }
    }

    @objc private func hideClicked() {
        hide()
    }

    @objc private func sendClicked() {
        flushSave()
        guard let result = onSend?() else { return }
        statusLabel.stringValue = result.message
        statusLabel.textColor = result.ok ? Accent.mint.color : Accent.amber.color
    }
}
