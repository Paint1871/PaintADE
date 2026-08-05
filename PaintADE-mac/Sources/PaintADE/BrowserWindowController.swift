import AppKit
import WebKit

private final class BrowserAddressField: NSTextField {
    var onCommit: ((String) -> Void)?

    init() {
        super.init(frame: .zero)
        isEditable = true
        isSelectable = true
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = Theme.mono(11)
        textColor = Theme.textDim
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingMiddle
        placeholderString = "Adresse oder Suche eingeben"
        target = self
        action = #selector(commit)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func commit() {
        onCommit?(stringValue)
    }
}

private final class BrowserToolbarButton: NSButton {
    init(symbol: String, label: String) {
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium))
        contentTintColor = Theme.textDim
        isBordered = false
        bezelStyle = .regularSquare
        toolTip = label
        setAccessibilityLabel(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

/// A first-class browser canvas card. It is intentionally a native window in
/// this migration phase so the existing desktop and terminal sessions retain
/// their stable behavior while CanvasViewport can move every card together.
final class BrowserWindowController: NSObject, WKNavigationDelegate, NSWindowDelegate {
    let id: String
    private(set) var window: FloatingWindow!
    private let webView: WKWebView
    private let pageViewport = NSView()
    private let titleLabel = NSTextField(labelWithString: "browser  ·  research")
    private let addressField = BrowserAddressField()
    private let localReadAccessURL: URL?
    let isLocalPreview: Bool
    private var isClosed = false
    private(set) var currentURL: URL
    private(set) var pageTitle: String
    /// Agent that opened this card through the local PaintADE bridge. This is
    /// visible context only; the browser never exposes page contents back to
    /// that agent automatically.
    let sourceName: String?
    /// Immutable task/run attribution selected by the app bridge. These are
    /// identifiers only; the card never exposes page content to the agent.
    let taskID: String?
    let runID: String?
    /// How often the user explicitly released a summary from this card, and
    /// when last. Releases are the only content path to agents.
    private(set) var releasedCount = 0
    private(set) var lastReleasedAt: Date?
    private var releaseButton: BrowserToolbarButton!
    private var pageZoomUpdateWorkItem: DispatchWorkItem?
    private var statusLabel: String?
    /// The full-screen PaintADE background is the physical Space anchor for
    /// every canvas card. Keeping the browser as a child window prevents a
    /// newly opened research card from landing on NSScreen.main when the
    /// workspace itself lives on another display or Space.
    private weak var workspaceAnchorWindow: NSWindow?

    /// Keep desktop pages legible while still showing a complete first screen
    /// when the browser card is used as a compact canvas card. WebKit's
    /// `pageZoom` scales the rendered page without turning the card into a
    /// screenshot, so links and forms remain interactive.
    private let referencePageWidth: CGFloat = 980
    private let minimumPageZoom: CGFloat = 0.56

    var onClose: ((BrowserWindowController) -> Void)?
    var onFrameChanged: ((BrowserWindowController) -> Void)?
    var onDidBecomeKey: ((BrowserWindowController) -> Void)?
    var onNavigationChanged: ((BrowserWindowController) -> Void)?
    /// User clicked the release control — the app shell presents the
    /// explicit release dialog.
    var onReleaseRequested: ((BrowserWindowController) -> Void)?

    init(id: String = UUID().uuidString, url: URL, title: String = "Research", sourceName: String? = nil, taskID: String? = nil, runID: String? = nil, localReadAccessURL: URL? = nil) {
        self.id = id
        self.currentURL = url
        self.pageTitle = title
        self.sourceName = sourceName
        self.taskID = taskID
        self.runID = runID
        self.localReadAccessURL = localReadAccessURL
        self.isLocalPreview = url.isFileURL && localReadAccessURL != nil
        let configuration = WKWebViewConfiguration()
        // Browser cards are presentation surfaces, not a shared login
        // profile. Keep cookies and web caches in memory for this session only.
        configuration.websiteDataStore = .nonPersistent()
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        build()
        navigate(to: url)
    }

    private func build() {
        window = FloatingWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 760, height: 520)),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        // Match agent cards: a rounded card shadow avoids the rectangular
        // system shadow from a borderless NSWindow.
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.delegate = self

        let contentView = window.contentView!
        let exteriorInset = Theme.cardExteriorInset
        let shadow = Theme.makeCardShadow(cornerRadius: 16)
        shadow.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(shadow)
        // Browser chrome must use the same light terminal material. The page
        // itself is allowed to be opaque when a site paints a white canvas,
        // but the card around it should still breathe with the wallpaper.
        let card = Theme.makeTerminalGlass(cornerRadius: 12, tintAlpha: 0.07)
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)

        let titleBar = TitleBar()
        titleBar.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(titleBar)

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 2.5
        dot.layer?.backgroundColor = Accent.cyan.color.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(dot)

        titleLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = Theme.text.withAlphaComponent(0.92)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.truncatesLastVisibleLine = true
        applyTitle()
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleLabel)

        let close = WindowCloseButton()
        close.alphaValue = 0.28
        close.onClose = { [weak self] in self?.close() }
        close.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(close)
        titleBar.onHoverChange = { [weak close] hovering in
            close?.animator().alphaValue = hovering ? 1 : 0.28
        }

        let titleDivider = NSView()
        titleDivider.wantsLayer = true
        titleDivider.layer?.backgroundColor = Theme.border.withAlphaComponent(0.55).cgColor
        titleDivider.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleDivider)

        let toolbar = NSView()
        toolbar.wantsLayer = true
        // The browser controls are part of the same glass surface as the
        // title bar. A dark opaque strip made the old browser card read like a
        // separate app window.
        toolbar.layer?.backgroundColor = Theme.card.withAlphaComponent(0.018).cgColor
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(toolbar)

        let toolbarDivider = NSView()
        toolbarDivider.wantsLayer = true
        toolbarDivider.layer?.backgroundColor = Theme.border.withAlphaComponent(0.55).cgColor
        toolbarDivider.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(toolbarDivider)

        let back = BrowserToolbarButton(symbol: "chevron.backward", label: "Zurück")
        back.target = self
        back.action = #selector(goBack)
        back.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(back)

        let forward = BrowserToolbarButton(symbol: "chevron.forward", label: "Vor")
        forward.target = self
        forward.action = #selector(goForward)
        forward.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(forward)

        let reload = BrowserToolbarButton(symbol: "arrow.clockwise", label: "Neu laden")
        reload.target = self
        reload.action = #selector(reloadPage)
        reload.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(reload)

        releaseButton = BrowserToolbarButton(symbol: "paperplane", label: "Zusammenfassung freigeben")
        releaseButton.target = self
        releaseButton.action = #selector(requestRelease)
        releaseButton.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(releaseButton)

        let addressWell = NSView()
        addressWell.wantsLayer = true
        addressWell.layer?.cornerRadius = 8
        addressWell.layer?.backgroundColor = Theme.terminalInk.withAlphaComponent(0.14).cgColor
        addressWell.layer?.borderWidth = 1
        addressWell.layer?.borderColor = Theme.border.withAlphaComponent(0.70).cgColor
        addressWell.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(addressWell)

        addressField.onCommit = { [weak self] text in self?.navigate(text: text) }
        addressField.translatesAutoresizingMaskIntoConstraints = false
        addressWell.addSubview(addressField)

        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.underPageBackgroundColor = .clear
        webView.wantsLayer = true
        webView.layer?.cornerRadius = 11
        webView.layer?.masksToBounds = true
        webView.translatesAutoresizingMaskIntoConstraints = false

        pageViewport.wantsLayer = true
        pageViewport.layer?.cornerRadius = 12
        pageViewport.layer?.masksToBounds = true
        pageViewport.layer?.backgroundColor = Theme.terminalInk.withAlphaComponent(0.035).cgColor
        pageViewport.layer?.borderWidth = 1
        pageViewport.layer?.borderColor = Theme.border.withAlphaComponent(0.72).cgColor
        pageViewport.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(pageViewport)
        pageViewport.addSubview(webView)

        let resizeHandle = ResizeHandle()
        resizeHandle.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(resizeHandle)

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
            titleBar.heightAnchor.constraint(equalToConstant: 26),

            dot.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 11),
            dot.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 5),
            dot.heightAnchor.constraint(equalToConstant: 5),
            titleLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 7),
            titleLabel.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -6),
            close.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -6),
            close.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 18),
            close.heightAnchor.constraint(equalToConstant: 18),
            titleDivider.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 8),
            titleDivider.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -8),
            titleDivider.bottomAnchor.constraint(equalTo: titleBar.bottomAnchor),
            titleDivider.heightAnchor.constraint(equalToConstant: 1),

            toolbar.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            toolbar.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 34),
            toolbarDivider.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 8),
            toolbarDivider.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -8),
            toolbarDivider.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor),
            toolbarDivider.heightAnchor.constraint(equalToConstant: 1),

            back.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 8),
            back.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            back.widthAnchor.constraint(equalToConstant: 28),
            back.heightAnchor.constraint(equalToConstant: 28),
            forward.leadingAnchor.constraint(equalTo: back.trailingAnchor),
            forward.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            forward.widthAnchor.constraint(equalToConstant: 28),
            forward.heightAnchor.constraint(equalToConstant: 28),
            reload.leadingAnchor.constraint(equalTo: forward.trailingAnchor),
            reload.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            reload.widthAnchor.constraint(equalToConstant: 28),
            reload.heightAnchor.constraint(equalToConstant: 28),
            releaseButton.leadingAnchor.constraint(equalTo: reload.trailingAnchor),
            releaseButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            releaseButton.widthAnchor.constraint(equalToConstant: 28),
            releaseButton.heightAnchor.constraint(equalToConstant: 28),

            addressWell.leadingAnchor.constraint(equalTo: releaseButton.trailingAnchor, constant: 7),
            addressWell.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -10),
            addressWell.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            addressWell.heightAnchor.constraint(equalToConstant: 25),
            addressField.leadingAnchor.constraint(equalTo: addressWell.leadingAnchor, constant: 9),
            addressField.trailingAnchor.constraint(equalTo: addressWell.trailingAnchor, constant: -9),
            addressField.centerYAnchor.constraint(equalTo: addressWell.centerYAnchor),

            pageViewport.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 12),
            pageViewport.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            pageViewport.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            pageViewport.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            webView.topAnchor.constraint(equalTo: pageViewport.topAnchor),
            webView.leadingAnchor.constraint(equalTo: pageViewport.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: pageViewport.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: pageViewport.bottomAnchor),
            resizeHandle.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            resizeHandle.widthAnchor.constraint(equalToConstant: 18),
            resizeHandle.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    func show(frame: NSRect, activate: Bool = true) {
        window.setFrame(frame, display: true)
        schedulePageZoomUpdate()
        if activate {
            window.makeKeyAndOrderFront(nil)
            activateApp()
        } else {
            // Browser cards opened by a worker are artifacts in PaintADE's
            // canvas, not a reason to interrupt the user in another app.
            window.orderFront(nil)
        }
    }

    /// Attach this card to PaintADE's background window. This mirrors the
    /// terminal-card ownership rule: moving a worker-created card to the
    /// active Space would be wrong when PaintADE is being used on another
    /// monitor.
    func attachToWorkspaceAnchor(_ anchor: NSWindow?) {
        guard let anchor, anchor !== window else { return }
        guard workspaceAnchorWindow !== anchor else { return }
        workspaceAnchorWindow?.removeChildWindow(window)
        workspaceAnchorWindow = anchor
        anchor.addChildWindow(window, ordered: .above)
    }

    /// Reattach a browser card to the active PaintADE Space after a native
    /// fullscreen transition without making worker-originated cards globally
    /// follow unrelated Spaces.
    func bringToCurrentWorkspace() {
        let originalBehavior = window.collectionBehavior
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.orderFrontRegardless()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window.collectionBehavior = originalBehavior
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        webView.stopLoading()
        workspaceAnchorWindow?.removeChildWindow(window)
        workspaceAnchorWindow = nil
        window.close()
        onClose?(self)
    }

    private func navigate(text: String) {
        guard let url = BrowserNavigation.resolve(text) else {
            statusLabel = "ungültige adresse"
            applyTitle()
            return
        }
        navigate(to: url)
    }

    private func navigate(to url: URL) {
        if url.isFileURL {
            guard let root = localReadAccessURL,
                  BrowserNavigation.isAllowedLocalPreviewURL(url, within: root) else { return }
            statusLabel = nil
            currentURL = url
            addressField.stringValue = url.path
            webView.loadFileURL(url, allowingReadAccessTo: root)
            onNavigationChanged?(self)
            return
        }
        guard BrowserNavigation.isWebURL(url) else { return }
        statusLabel = nil
        currentURL = url
        addressField.stringValue = url.absoluteString
        webView.load(URLRequest(url: url))
        onNavigationChanged?(self)
    }

    @objc private func goBack() { if webView.canGoBack { webView.goBack() } }
    @objc private func goForward() { if webView.canGoForward { webView.goForward() } }
    @objc private func reloadPage() { webView.reload() }
    @objc private func requestRelease() { onReleaseRequested?(self) }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if BrowserNavigation.isWebURL(url) {
            decisionHandler(.allow)
        } else if let root = localReadAccessURL,
                  BrowserNavigation.isAllowedLocalPreviewURL(url, within: root) {
            decisionHandler(.allow)
        } else {
            // Keep mailto:, custom schemes and file escapes out of the card.
            decisionHandler(.cancel)
        }
    }

    /// Called by the app shell after a successful explicit release.
    func markReleased() {
        releasedCount += 1
        lastReleasedAt = Date()
        releaseButton.contentTintColor = Accent.mint.color
        releaseButton.toolTip = "Zusammenfassung freigeben (\(releasedCount)× freigegeben)"
        applyTitle()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let url = webView.url,
           BrowserNavigation.isWebURL(url) || (localReadAccessURL.map { BrowserNavigation.isAllowedLocalPreviewURL(url, within: $0) } ?? false) {
            currentURL = url
            addressField.stringValue = url.isFileURL ? url.path : url.absoluteString
        }
        let loadedTitle = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        pageTitle = loadedTitle.isEmpty ? (isLocalPreview ? "Preview" : "Research") : loadedTitle
        statusLabel = nil
        applyTitle()
        schedulePageZoomUpdate()
        onNavigationChanged?(self)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        statusLabel = "laden fehlgeschlagen"
        applyTitle()
        onNavigationChanged?(self)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        statusLabel = "laden fehlgeschlagen"
        applyTitle()
        onNavigationChanged?(self)
    }

    func windowDidMove(_ notification: Notification) { onFrameChanged?(self) }
    func windowDidResize(_ notification: Notification) {
        schedulePageZoomUpdate()
        onFrameChanged?(self)
    }
    func windowDidBecomeKey(_ notification: Notification) { onDidBecomeKey?(self) }

    /// Run label when this card has a release in a run (derived from
    /// research_releases — no browser_cards column, no content stored).
    private var runAffinity: String?

    func setRunAffinity(_ label: String?) {
        guard label != runAffinity else { return }
        runAffinity = label
        applyTitle()
    }

    private func titleText() -> String {
        let source = sourceName.map { "  ·  \($0.uppercased())" } ?? ""
        let released = releasedCount > 0 ? "  ·  FREIGEGEBEN" : ""
        let run = runAffinity.map { "  ·  \($0)" } ?? ""
        let task = taskID.map { "  ·  TASK \($0.prefix(8))" } ?? ""
        return "browser  ·  \(siteLabel())\(source)\(task)\(released)\(run)"
    }

    private func siteLabel() -> String {
        if let host = currentURL.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            return host.replacingOccurrences(of: "www.", with: "")
        }
        let fallback = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? (isLocalPreview ? "preview" : "research") : fallback
    }

    private func applyTitle() {
        let primary = statusLabel ?? siteLabel()
        let attributed = NSMutableAttributedString(
            string: "browser",
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: Theme.text.withAlphaComponent(0.92),
            ]
        )
        attributed.append(NSAttributedString(
            string: "  ·  \(primary)",
            attributes: [
                .font: Theme.mono(11),
                .foregroundColor: Theme.textDim,
            ]
        ))
        if let sourceName, !sourceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            attributed.append(NSAttributedString(
                string: "  ·  \(sourceName)",
                attributes: [
                    .font: Theme.mono(11),
                    .foregroundColor: Accent.cyan.color,
                ]
            ))
        }
        if let taskID {
            attributed.append(NSAttributedString(
                string: "  ·  task \(taskID.prefix(8))",
                attributes: [
                    .font: Theme.mono(10),
                    .foregroundColor: Theme.textDim,
                ]
            ))
        }
        if releasedCount > 0 {
            attributed.append(NSAttributedString(
                string: "  ·  freigegeben",
                attributes: [
                    .font: Theme.mono(10),
                    .foregroundColor: Accent.mint.color,
                ]
            ))
        }
        if let runAffinity {
            attributed.append(NSAttributedString(
                string: "  ·  \(runAffinity)",
                attributes: [
                    .font: Theme.mono(10),
                    .foregroundColor: Theme.textDim,
                ]
            ))
        }
        titleLabel.attributedStringValue = attributed
        titleLabel.setAccessibilityLabel(titleText())
    }

    private func schedulePageZoomUpdate() {
        pageZoomUpdateWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.updatePageZoom()
        }
        pageZoomUpdateWorkItem = work
        DispatchQueue.main.async(execute: work)
    }

    private func updatePageZoom() {
        let availableWidth = webView.bounds.width
        guard availableWidth > 0 else { return }
        let target = min(1, max(minimumPageZoom, availableWidth / referencePageWidth))
        guard abs(webView.pageZoom - target) > 0.01 else { return }
        webView.pageZoom = target
    }
}
