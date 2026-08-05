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
        font = Theme.mono(12)
        textColor = Theme.text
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
    private let titleLabel = NSTextField(labelWithString: "browser  /  RESEARCH")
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
        let shadow = Theme.makeCardShadow(cornerRadius: 18)
        shadow.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(shadow)
        let card = Theme.makeGlass(cornerRadius: 18, tintAlpha: Theme.glassAlphaCard)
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

        titleLabel.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = Theme.text.withAlphaComponent(0.92)
        titleLabel.stringValue = titleText()
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(titleLabel)

        let close = WindowCloseButton()
        close.onClose = { [weak self] in self?.close() }
        close.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(close)

        let toolbar = NSView()
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = Theme.well.withAlphaComponent(0.22).cgColor
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(toolbar)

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
        addressWell.layer?.cornerRadius = 7
        addressWell.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.20).cgColor
        addressWell.layer?.borderWidth = 1
        addressWell.layer?.borderColor = NSColor.white.withAlphaComponent(0.06).cgColor
        addressWell.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(addressWell)

        addressField.onCommit = { [weak self] text in self?.navigate(text: text) }
        addressField.translatesAutoresizingMaskIntoConstraints = false
        addressWell.addSubview(addressField)

        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(webView)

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
            titleBar.heightAnchor.constraint(equalToConstant: 30),

            dot.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 14),
            dot.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 5),
            dot.heightAnchor.constraint(equalToConstant: 5),
            titleLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 7),
            titleLabel.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -8),
            close.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -7),
            close.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 20),
            close.heightAnchor.constraint(equalToConstant: 20),

            toolbar.topAnchor.constraint(equalTo: titleBar.bottomAnchor),
            toolbar.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 38),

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
            addressWell.heightAnchor.constraint(equalToConstant: 27),
            addressField.leadingAnchor.constraint(equalTo: addressWell.leadingAnchor, constant: 9),
            addressField.trailingAnchor.constraint(equalTo: addressWell.trailingAnchor, constant: -9),
            addressField.centerYAnchor.constraint(equalTo: addressWell.centerYAnchor),

            webView.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            resizeHandle.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            resizeHandle.widthAnchor.constraint(equalToConstant: 18),
            resizeHandle.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    func show(frame: NSRect, activate: Bool = true) {
        window.setFrame(frame, display: true)
        if activate {
            window.makeKeyAndOrderFront(nil)
            activateApp()
        } else {
            // Browser cards opened by a worker are artifacts in PaintADE's
            // canvas, not a reason to interrupt the user in another app.
            window.orderFront(nil)
        }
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
        window.close()
        onClose?(self)
    }

    private func navigate(text: String) {
        guard let url = BrowserNavigation.resolve(text) else {
            titleLabel.stringValue = "browser  /  UNGÜLTIGE ADRESSE"
            return
        }
        navigate(to: url)
    }

    private func navigate(to url: URL) {
        if url.isFileURL {
            guard let root = localReadAccessURL,
                  BrowserNavigation.isAllowedLocalPreviewURL(url, within: root) else { return }
            currentURL = url
            addressField.stringValue = url.path
            webView.loadFileURL(url, allowingReadAccessTo: root)
            onNavigationChanged?(self)
            return
        }
        guard BrowserNavigation.isWebURL(url) else { return }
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
        titleLabel.stringValue = titleText()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let url = webView.url,
           BrowserNavigation.isWebURL(url) || (localReadAccessURL.map { BrowserNavigation.isAllowedLocalPreviewURL(url, within: $0) } ?? false) {
            currentURL = url
            addressField.stringValue = url.isFileURL ? url.path : url.absoluteString
        }
        let loadedTitle = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        pageTitle = loadedTitle.isEmpty ? (isLocalPreview ? "Preview" : "Research") : loadedTitle
        titleLabel.stringValue = titleText()
        onNavigationChanged?(self)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        titleLabel.stringValue = "browser  /  LADEN FEHLGESCHLAGEN"
        onNavigationChanged?(self)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        titleLabel.stringValue = "browser  /  LADEN FEHLGESCHLAGEN"
        onNavigationChanged?(self)
    }

    func windowDidMove(_ notification: Notification) { onFrameChanged?(self) }
    func windowDidResize(_ notification: Notification) { onFrameChanged?(self) }
    func windowDidBecomeKey(_ notification: Notification) { onDidBecomeKey?(self) }

    /// Run label when this card has a release in a run (derived from
    /// research_releases — no browser_cards column, no content stored).
    private var runAffinity: String?

    func setRunAffinity(_ label: String?) {
        guard label != runAffinity else { return }
        runAffinity = label
        titleLabel.stringValue = titleText()
    }

    private func titleText() -> String {
        let source = sourceName.map { "  ·  \($0.uppercased())" } ?? ""
        let released = releasedCount > 0 ? "  ·  FREIGEGEBEN" : ""
        let run = runAffinity.map { "  ·  \($0)" } ?? ""
        let task = taskID.map { "  ·  TASK \($0.prefix(8))" } ?? ""
        return "browser  /  \(pageTitle.uppercased())\(source)\(task)\(released)\(run)"
    }
}
