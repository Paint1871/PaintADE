import AppKit

private final class OnboardingTextureView: NSImageView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

private final class OnboardingWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// A compact first-run surface. It remains a non-blocking panel for AppKit,
/// but is always the top PaintADE surface while active and follows the same
/// full-screen Space as the canvas.
final class OnboardingPanelController: NSObject, NSWindowDelegate {
    private static let idealWidth: CGFloat = 760
    private static let idealHeight: CGFloat = 560
    private static let minimumWidth: CGFloat = 600
    private static let minimumHeight: CGFloat = 430
    private static let screenInset: CGFloat = 28
    private static let padding: CGFloat = 24

    private let panel: NSPanel
    private let glass: GlassSurface
    private var attachedParent: NSWindow?
    private var workspaceFrameResolver = WorkspaceFrameResolver()
    private var wantsPresentation = false
    private var model: OnboardingPanelModel?
    private var deferredPresentation: DispatchWorkItem?
    private var lastCalculatedFrame: NSRect?

    var screenProvider: (() -> NSScreen?)?
    var workspaceWindowProvider: (() -> NSWindow?)?
    var onPrimary: (() -> Void)?
    var onBack: (() -> Void)?
    var onSkip: (() -> Void)?
    var onProviderSelected: ((String) -> Void)?
    var onRefreshProviders: (() -> Void)?
    var onPermissionSelected: ((AgentPermissionMode) -> Void)?
    var onVoiceSelected: ((OnboardingVoiceChoice) -> Void)?
    var onConnectVoice: (() -> Void)?
    var onNewProject: (() -> Void)?
    var onOpenProject: (() -> Void)?

    override init() {
        panel = OnboardingWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.idealWidth, height: Self.idealHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        // This is a modal setup card, not another terminal plane. A liquid
        // surface keeps the wallpaper present while giving the form enough
        // contrast to remain readable.
        glass = Theme.makeGlass(cornerRadius: 22, tintAlpha: 0.26)
        super.init()

        panel.contentView = glass
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .modalPanel
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .fullScreenAllowsTiling, .ignoresCycle]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let minimumSize = NSSize(width: Self.minimumWidth, height: Self.minimumHeight)
        let maximumSize = NSSize(width: Self.idealWidth, height: Self.idealHeight)
        panel.minSize = minimumSize
        panel.maxSize = maximumSize
        panel.contentMinSize = minimumSize
        panel.contentMaxSize = maximumSize
        panel.setContentSize(maximumSize)
    }

    var isVisible: Bool { wantsPresentation && panel.isVisible }

    func attach(to parent: NSWindow?) {
        guard attachedParent !== parent else { return }
        let wasVisible = panel.isVisible
        attachedParent?.removeChildWindow(panel)
        attachedParent = parent
        parent?.addChildWindow(panel, ordered: .above)
        // Adding a child window can order it even when the onboarding has not
        // been presented yet. Keep the initial, content-free frame hidden;
        // `show()`/`reanchorWorkspace()` will order it only after a valid
        // model and workspace frame have been built.
        guard wantsPresentation && wasVisible else {
            panel.orderOut(nil)
            return
        }
    }

    func update(_ model: OnboardingPanelModel) {
        self.model = model
        guard wantsPresentation else { return }
        guard rebuild() else {
            scheduleDeferredPresentation()
            return
        }
        deferredPresentation?.cancel()
        deferredPresentation = nil
        if panel.isVisible {
            bringToFront()
        } else {
            presentPanel(animated: false)
        }
    }

    func show() {
        wantsPresentation = true
        guard rebuild() else {
            panel.orderOut(nil)
            scheduleDeferredPresentation()
            return
        }
        deferredPresentation?.cancel()
        deferredPresentation = nil
        presentPanel(animated: true)
    }

    func hide() {
        wantsPresentation = false
        deferredPresentation?.cancel()
        deferredPresentation = nil
        panel.orderOut(nil)
        panel.alphaValue = 1
    }

    func reanchorWorkspace() {
        guard wantsPresentation else { return }
        guard rebuild() else {
            // Never order the initial, content-free panel frame into the
            // workspace. That was the source of the large gray ghost card
            // during the fullscreen Space transition.
            panel.orderOut(nil)
            scheduleDeferredPresentation()
            return
        }
        deferredPresentation?.cancel()
        deferredPresentation = nil
        if panel.isVisible {
            bringToFront()
        } else {
            presentPanel(animated: false)
        }
    }

    /// Agent cards can become key while a provider boots. Reassert the panel
    /// after every lifecycle refresh so the guided flow remains in front.
    func bringToFront() {
        guard wantsPresentation, panel.isVisible else { return }
        let frame = lastCalculatedFrame ?? panel.frame
        // All canvas cards are children of the same background window. A
        // later `orderFront` on a terminal can otherwise move that sibling
        // above the onboarding, regardless of the panel's window level.
        if let parent = attachedParent {
            parent.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        // Re-adding a borderless child can make AppKit fit it to the current
        // content intrinsic size. Restore the calculated canvas frame before
        // making the panel key so step changes cannot collapse its width.
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        panel.makeKey()
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.wantsPresentation,
                  self.panel.isVisible,
                  self.lastCalculatedFrame == frame else { return }
            self.panel.setFrame(frame, display: true)
        }
    }

    @discardableResult
    private func rebuild() -> Bool {
        guard let model else { return false }
        guard let screenFrame = workspaceFrameResolver.resolve(workspaceFrame()) else {
            return false
        }

        // Keep every step on the same canvas while fitting inside the actual
        // fullscreen display. The old fixed 820×640 surface was taller than
        // common MacBook Spaces and could leave a clipped, empty glass slab.
        let targetWidth = min(Self.idealWidth, max(Self.minimumWidth, screenFrame.width - Self.screenInset * 2))
        let targetHeight = min(Self.idealHeight, max(Self.minimumHeight, screenFrame.height - Self.screenInset * 2))
        let frame = NSRect(
            x: screenFrame.midX - targetWidth / 2,
            y: screenFrame.midY - targetHeight / 2,
            width: targetWidth,
            height: targetHeight
        ).integral
        lastCalculatedFrame = frame

        glass.clearContent()

        let texture = OnboardingTextureView()
        if let textureURL = Bundle.main.url(forResource: "paintade-settings-texture", withExtension: "png") {
            texture.image = NSImage(contentsOf: textureURL)
        }
        texture.imageScaling = .scaleAxesIndependently
        texture.alphaValue = 0.035
        texture.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(texture)

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(root)

        let header = makeHeader()
        let progress = makeProgress(model: model)
        let divider = makeDivider()
        let body = makeBody(model: model)
        let footer = makeFooter(model: model)
        [header, progress, divider, body, footer].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }

        NSLayoutConstraint.activate([
            texture.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            texture.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            texture.topAnchor.constraint(equalTo: glass.topAnchor),
            texture.bottomAnchor.constraint(equalTo: glass.bottomAnchor),

            root.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: Self.padding),
            root.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -Self.padding),
            root.topAnchor.constraint(equalTo: glass.topAnchor, constant: Self.padding),
            root.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -Self.padding),
            // Keep AppKit's fitting size from collapsing the borderless panel
            // to the intrinsic width of a provider row or button.
            root.widthAnchor.constraint(equalToConstant: max(0, frame.width - Self.padding * 2)),

            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 30),

            progress.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            progress.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            progress.heightAnchor.constraint(equalToConstant: 18),

            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            divider.topAnchor.constraint(equalTo: progress.bottomAnchor, constant: 14),
            divider.heightAnchor.constraint(equalToConstant: 1),

            body.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            body.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 18),
            body.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -16),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 36),
        ])

        // Auto Layout may otherwise fit the borderless panel to the current
        // intrinsic width of the first stack and collapse it to a narrow
        // column. Set the complete window frame after the subtree is built so
        // every onboarding step keeps the same readable width.
        glass.layoutSubtreeIfNeeded()
        panel.setFrame(frame, display: true)
        return true
    }

    func windowDidResize(_ notification: Notification) {
        // The panel is not user-resizable, but re-adding a borderless child or
        // rebuilding a scroll view can still make AppKit fit it to its
        // intrinsic content width. Reassert the current canvas frame once the
        // resize notification has settled.
        guard wantsPresentation,
              let frame = lastCalculatedFrame,
              panel.frame != frame else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.wantsPresentation,
                  self.lastCalculatedFrame == frame,
                  self.panel.frame != frame else { return }
            self.panel.setFrame(frame, display: true)
        }
    }

    private func scheduleDeferredPresentation() {
        guard wantsPresentation, deferredPresentation == nil else { return }
        let retry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.deferredPresentation = nil
            self.reanchorWorkspace()
        }
        deferredPresentation = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: retry)
    }

    private func presentPanel(animated: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        panel.alphaValue = animated ? 0 : 1
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        if animated {
            Theme.animate(duration: 0.18, timingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in
                self?.panel.animator().alphaValue = 1
            }
        }
    }

    private func workspaceFrame() -> NSRect? {
        // The attached PaintADE background is the authoritative coordinate
        // space. Using it also avoids centering on a different display when
        // the app is in a fullscreen Space or has multiple monitors.
        if let frame = workspaceWindowProvider?()?.frame,
           frame.width > 0,
           frame.height > 0 {
            return frame
        }

        // During a fullscreen Space transition AppKit can leave the window
        // frame briefly unavailable as well. The display is only a fallback.
        if let visibleFrame = screenProvider?()?.visibleFrame,
           visibleFrame.width > 0,
           visibleFrame.height > 0 {
            return visibleFrame
        }
        return nil
    }

    private func makeHeader() -> NSView {
        let box = NSView()
        let title = label("PAINTADE  //  ERSTER START", size: 12, weight: .bold, color: Theme.cursor)
        title.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
        let subtitle = label("Gemeinsame Arbeitsfläche für deine Agenten", size: 11, weight: .regular, color: Theme.textDim)
        let textStack = NSStackView(views: [title, subtitle])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(textStack)

        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Später") ?? NSImage(), target: self, action: #selector(skipPressed(_:)))
        close.isBordered = false
        close.bezelStyle = .regularSquare
        close.contentTintColor = Theme.textDim
        close.toolTip = "Onboarding später fortsetzen"
        close.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(close)

        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -12),
            textStack.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            close.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 28),
            close.heightAnchor.constraint(equalToConstant: 28),
        ])
        return box
    }

    private func makeProgress(model: OnboardingPanelModel) -> NSView {
        let box = NSView()
        let left = label("SCHRITT \(model.step.number) / \(OnboardingStep.totalSteps)", size: 10, weight: .semibold, color: Theme.textDim)
        left.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        let right = label(model.step.title.uppercased(), size: 10, weight: .semibold, color: Theme.text)
        right.alignment = .right
        [left, right].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview($0)
        }
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            left.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            right.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            right.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        return box
    }

    private func makeDivider() -> NSView {
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        return divider
    }

    private func makeBody(model: OnboardingPanelModel) -> NSView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true

        let document = NSView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor),
        ])

        switch model.step {
        case .welcome:
            add(label("Willkommen in PaintADE", size: 27, weight: .bold, color: Theme.text), to: stack)
            add(paragraph("PaintADE verbindet deine lokalen Agenten auf einer gemeinsamen Arbeitsfläche. Wir richten in wenigen Schritten einen ersten Agenten ein und schicken eine harmlose Beispiel-Nachricht durch den normalen Peer-Kanal."), to: stack)
            add(infoCard(
                title: "Was dich erwartet",
                detail: "Provider prüfen  ·  Workspace auswählen  ·  Agent starten  ·  erste Peer-Nachricht nachverfolgen"
            ), to: stack)
            add(paragraph("Mikrofon und Grok Voice bleiben optional und werden hier nicht automatisch angefragt."), to: stack)
            if !model.persistenceAvailable {
                add(warningCard("Die lokale Persistenz ist aktuell nicht verfügbar. Bitte behebe das zuerst in den Logs bzw. Einstellungen."), to: stack)
            }

        case .provider:
            add(label("Welcher Agent soll starten?", size: 27, weight: .bold, color: Theme.text), to: stack)
            add(paragraph("PaintADE prüft nur, ob die lokale Provider-CLI im aktuellen PATH liegt. Es werden dabei keine Provider-Konfigurationen verändert."), to: stack)
            for (index, option) in model.providers.enumerated() {
                add(providerRow(option, index: index, selected: option.provider.id == model.selectedProviderID), to: stack)
            }
            let refresh = makeButton("Provider erneut prüfen", action: #selector(refreshProvidersPressed(_:)), primary: false, small: true)
            add(refresh, to: stack)
            if !model.providers.contains(where: \.isInstalled) {
                add(warningCard("Keine Provider-CLI gefunden. Du kannst trotzdem weitergehen und später ein Terminal öffnen."), to: stack)
            }

        case .workspace:
            add(label("Dein Workspace", size: 27, weight: .bold, color: Theme.text), to: stack)
            add(paragraph("Neue Agenten starten im aktiven Projektordner. Für den ersten Test reicht die Standardseite; Projekte kannst du jederzeit danach anlegen oder öffnen."), to: stack)
            let projectPath = model.projectPath.map { URL(fileURLWithPath: $0).lastPathComponent }
                ?? "Kein Projektordner ausgewählt"
            add(infoCard(title: "Aktiv", detail: "\(model.projectName)  ·  \(projectPath)"), to: stack)
            let actions = NSStackView(views: [
                makeButton("Neues Projekt…", action: #selector(newProjectPressed(_:)), primary: false),
                makeButton("Projekt öffnen…", action: #selector(openProjectPressed(_:)), primary: false),
            ])
            actions.orientation = .horizontal
            actions.spacing = 8
            actions.alignment = .centerY
            add(actions, to: stack)
            add(paragraph("Der gewählte Ordner ist nur der Arbeitskontext. Zugangsdaten bleiben in der lokalen Konfiguration bzw. im vorgesehenen OAuth-Store."), to: stack)

        case .permissions:
            add(label("Wie viel darf der Agent selbst entscheiden?", size: 27, weight: .bold, color: Theme.text), to: stack)
            add(paragraph("Diese Einstellung gilt nur für neu gestartete Agenten. PaintADE verändert keine Provider-Konfiguration; die Auswahl wird als Startargument an die jeweilige CLI übergeben."), to: stack)
            let modes = NSStackView()
            modes.orientation = .horizontal
            modes.spacing = 8
            modes.alignment = .centerY
            for (index, mode) in AgentPermissionMode.allCases.enumerated() {
                let title: String
                switch mode {
                case .normal: title = "✓ Normal"
                case .automatic: title = "Auto"
                case .yolo: title = "YOLO"
                }
                let button = makeButton(
                    mode == model.permissionMode ? title : title.replacingOccurrences(of: "✓ ", with: ""),
                    action: #selector(permissionPressed(_:)),
                    primary: mode == model.permissionMode
                )
                button.tag = index
                button.toolTip = mode.menuTitle
                modes.addArrangedSubview(button)
            }
            add(modes, to: stack)
            let permissionDetail: String
            switch model.permissionMode {
            case .normal: permissionDetail = "Normal: Die Provider fragen bei eigenen Aktionen selbst nach."
            case .automatic: permissionDetail = "Auto: PaintADE nutzt den dokumentierten Auto-Modus, soweit der Provider ihn unterstützt."
            case .yolo: permissionDetail = "YOLO: Anbieter-Bestätigungen werden übersprungen. Das ist bewusst riskanter und lässt sich später jederzeit ändern."
            }
            add(infoCard(title: "Aktuell: \(model.permissionMode.menuTitle)", detail: permissionDetail), to: stack)
            add(paragraph("Für den ersten Start empfehlen wir Normal."), to: stack)

        case .voice:
            add(label("Möchtest du den Voice-Agent verbinden?", size: 27, weight: .bold, color: Theme.text), to: stack)
            add(paragraph("Grok Realtime Voice ist optional. PaintADE übernimmt nur die bestehende Grok-/SuperGrok-OAuth-Sitzung und speichert keinen xAI-Token in der PaintADE-Konfiguration. Die Mikrofonberechtigung wird in diesem Schritt noch nicht angefragt."), to: stack)
            let oauthTone: CardTone = model.voice.isConnected ? .normal : .warning
            add(statusCard(title: "GROK OAUTH", detail: model.voice.connectionLabel, tone: oauthTone), to: stack)
            let choices = NSStackView()
            choices.orientation = .horizontal
            choices.spacing = 8
            choices.alignment = .centerY
            let connect = makeButton("Ja, Voice verbinden", action: #selector(connectVoicePressed(_:)), primary: model.voice.choice == .connect)
            connect.tag = 1
            let later = makeButton("Später", action: #selector(laterVoicePressed(_:)), primary: model.voice.choice == .later)
            later.tag = 0
            choices.addArrangedSubview(connect)
            choices.addArrangedSubview(later)
            add(choices, to: stack)
            if model.voice.choice == .connect {
                if model.voice.isConnected {
                    add(infoCard(title: "Voice vorbereitet", detail: "Der Buddy bleibt im Workspace verfügbar. Die Realtime-Session startest du später per ⌥⌘V oder über das Voice-Dock."), to: stack)
                } else {
                    add(makeButton("Grok-OAuth verbinden…", action: #selector(connectOAuthPressed(_:)), primary: false), to: stack)
                    add(paragraph("Nach der Anmeldung hierher zurückkehren und mit Weiter fortfahren. Wenn du Voice später einrichten möchtest, wähle einfach Später."), to: stack)
                }
            } else if model.voice.choice == .later {
                add(paragraph("Voice bleibt ausgeschaltet. Du kannst die Verbindung später unter Einstellungen → Verbindungen nachholen."), to: stack)
            }

        case .firstTask:
            add(label("Die erste Peer-Aufgabe", size: 27, weight: .bold, color: Theme.text), to: stack)
            if let agent = model.agent {
                add(paragraph("Dein Agent \(agent.name) ist jetzt als echte PaintADE-Karte geöffnet. Der Status unten trennt Startbereitschaft und Zustellung der Nachricht."), to: stack)
                let detail = agent.failureReason ?? "Provider: \(agent.readiness)"
                add(statusCard(title: agent.state == .ready ? "Agent bereit" : agent.state.title, detail: detail, tone: agent.state == .failed ? .warning : .normal), to: stack)
                if let sample = model.sampleMessage {
                    add(statusCard(title: sampleStatusTitle(sample.status), detail: sampleStatusDetail(sample), tone: sample.status == .failed ? .warning : .normal), to: stack)
                    add(paragraph("Die Nachricht bleibt eine normale, adressierbare PeerMessage. Der Verlauf im Command-Dock bleibt dagegen session-only."), to: stack)
                } else {
                    add(paragraph("Sende eine kleine Beispielaufgabe. PaintADE zeigt danach separat, ob sie eingereiht, zugestellt, bearbeitet oder abgeschlossen wurde."), to: stack)
                }
            } else {
                add(warningCard("Der Agent ist nicht mehr geöffnet. Gehe einen Schritt zurück und starte ihn erneut."), to: stack)
            }
            if let error = model.transientError {
                add(warningCard(error), to: stack)
            }

        case .finish:
            add(label("Deine Arbeitsfläche ist bereit", size: 27, weight: .bold, color: Theme.text), to: stack)
            add(paragraph("Du kannst jetzt weitere Agenten und Browserkarten öffnen, Projekte wechseln oder die erste Peer-Kommunikation im Command-Dock verfolgen."), to: stack)
            add(infoCard(title: "Tipp", detail: "⌥Space öffnet die Suche · unten im Dock kannst du direkt an einen Agenten schreiben"), to: stack)
        }

        if let error = model.transientError, model.step != .firstTask {
            add(warningCard(error), to: stack)
        }
        return scroll
    }

    private func makeFooter(model: OnboardingPanelModel) -> NSView {
        let footer = NSView()
        let later = makeButton("Später", action: #selector(skipPressed(_:)), primary: false)
        let back = makeButton("Zurück", action: #selector(backPressed(_:)), primary: false)
        back.isHidden = model.step == .welcome
        let primaryTitle: String
        switch model.step {
        case .welcome: primaryTitle = "Los geht’s"
        case .provider: primaryTitle = "Weiter"
        case .workspace: primaryTitle = "Weiter"
        case .permissions: primaryTitle = "Weiter"
        case .voice: primaryTitle = "Agent starten"
        case .firstTask:
            if model.sampleMessage != nil { primaryTitle = "Zur Arbeitsfläche" }
            else if model.agent?.state == .failed { primaryTitle = "Agent erneut starten" }
            else { primaryTitle = "Beispielaufgabe senden" }
        case .finish: primaryTitle = "PaintADE öffnen"
        }
        let primary = makeButton(primaryTitle, action: #selector(primaryPressed(_:)), primary: true)
        switch model.step {
        case .provider:
            primary.isEnabled = model.selectedProviderIsAvailable
        case .workspace:
            primary.isEnabled = model.selectedProviderIsAvailable
        case .voice:
            primary.isEnabled = model.voice.choice != .undecided
        case .firstTask:
            primary.isEnabled = model.sampleMessage != nil || model.agent?.state == .ready || model.agent?.state == .failed
        default:
            break
        }

        let buttons = NSStackView(views: [later, back, NSView(), primary])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.arrangedSubviews[2].setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttons.arrangedSubviews[2].setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footer.addSubview(buttons)
        NSLayoutConstraint.activate([
            buttons.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            buttons.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            buttons.topAnchor.constraint(equalTo: footer.topAnchor),
            buttons.bottomAnchor.constraint(equalTo: footer.bottomAnchor),
        ])
        return footer
    }

    private func providerRow(_ option: OnboardingProviderOption, index: Int, selected: Bool) -> NSView {
        let row = NSView()
        row.wantsLayer = true
        row.layer?.cornerRadius = 9
        row.layer?.backgroundColor = selected
            ? Theme.cursor.withAlphaComponent(0.15).cgColor
            : NSColor.white.withAlphaComponent(0.045).cgColor
        row.layer?.borderWidth = 0

        let button = NSButton(title: option.provider.label, target: self, action: #selector(providerPressed(_:)))
        button.tag = index
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.alignment = .left
        button.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        button.contentTintColor = selected ? Theme.text : Theme.text.withAlphaComponent(0.86)
        button.image = NSImage(systemSymbolName: option.provider.symbol, accessibilityDescription: option.provider.label)
        button.imagePosition = .imageLeading
        button.imageScaling = .scaleProportionallyDown
        button.toolTip = "\(option.provider.label) auswählen"
        button.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(button)

        let detail = label(
            "\(option.availability.label)  ·  \(option.capabilityLabel)",
            size: 11,
            weight: .regular,
            color: option.isInstalled ? Theme.textDim : Theme.textDim.withAlphaComponent(0.72)
        )
        detail.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(detail)

        if selected {
            let check = label("✓", size: 15, weight: .bold, color: Theme.cursor)
            check.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(check)
            NSLayoutConstraint.activate([
                check.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
                check.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
        }

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 43),
            button.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
            button.topAnchor.constraint(equalTo: row.topAnchor, constant: 5),
            button.widthAnchor.constraint(equalToConstant: 155),
            button.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -5),
            detail.leadingAnchor.constraint(equalTo: button.trailingAnchor, constant: 12),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -38),
            detail.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    private func permissionMode(for index: Int) -> AgentPermissionMode? {
        guard index >= 0, index < AgentPermissionMode.allCases.count else { return nil }
        return AgentPermissionMode.allCases[index]
    }

    private func infoCard(title: String, detail: String) -> NSView {
        statusCard(title: title, detail: detail, tone: .normal)
    }

    private func warningCard(_ detail: String) -> NSView {
        statusCard(title: "Hinweis", detail: detail, tone: .warning)
    }

    private enum CardTone { case normal, warning }

    private func statusCard(title: String, detail: String, tone: CardTone) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = (tone == .warning ? NSColor.systemOrange : Theme.cursor).withAlphaComponent(0.10).cgColor
        box.layer?.borderWidth = 1
        box.layer?.borderColor = (tone == .warning ? NSColor.systemOrange : Theme.cursor).withAlphaComponent(0.24).cgColor

        let titleField = label(title.uppercased(), size: 10, weight: .bold, color: tone == .warning ? NSColor.systemOrange : Theme.cursor)
        titleField.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(titleField)
        let detailField = paragraph(detail)
        detailField.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(detailField)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
            titleField.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 13),
            titleField.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -13),
            titleField.topAnchor.constraint(equalTo: box.topAnchor, constant: 9),
            detailField.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 13),
            detailField.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -13),
            detailField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 4),
            detailField.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -9),
        ])
        return box
    }

    private func add(_ view: NSView, to stack: NSStackView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 0
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }

    private func paragraph(_ text: String) -> NSTextField {
        let field = label(text, size: 13, weight: .regular, color: Theme.text.withAlphaComponent(0.76))
        field.preferredMaxLayoutWidth = 720
        return field
    }

    private func makeButton(_ title: String, action: Selector, primary: Bool, small: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .regularSquare
        button.controlSize = small ? .small : .regular
        button.font = NSFont.systemFont(ofSize: small ? 11 : 12, weight: primary ? .semibold : .medium)
        button.contentTintColor = primary ? Theme.text : Theme.text.withAlphaComponent(0.78)
        button.isBordered = false
        button.setButtonType(.momentaryPushIn)
        button.focusRingType = .none
        button.wantsLayer = true
        button.layer?.cornerRadius = 8
        button.layer?.backgroundColor = primary
            ? Theme.cursor.withAlphaComponent(0.78).cgColor
            : NSColor.white.withAlphaComponent(0.075).cgColor
        button.layer?.borderWidth = 0
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(equalToConstant: small ? 28 : 34).isActive = true
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    private func sampleStatusTitle(_ status: PeerMessageStatus) -> String {
        switch status {
        case .queued: return "Nachricht eingereiht"
        case .delivered: return "Nachricht zugestellt"
        case .processing: return "Agent arbeitet"
        case .complete: return "Beispielaufgabe abgeschlossen"
        case .failed: return "Zustellung fehlgeschlagen"
        }
    }

    private func sampleStatusDetail(_ message: PeerMessage) -> String {
        switch message.status {
        case .queued: return "Die PeerMessage wartet auf den Posteingang von \(message.targetName)."
        case .delivered: return "\(message.targetName) hat die Nachricht abgeholt."
        case .processing: return "\(message.targetName) verarbeitet die Beispielaufgabe."
        case .complete: return "Der Agent meldet einen abgeschlossenen ersten Durchlauf."
        case .failed: return message.error ?? "Die Nachricht konnte nicht abgeschlossen werden."
        }
    }

    @objc private func primaryPressed(_ sender: Any?) { onPrimary?() }
    @objc private func backPressed(_ sender: Any?) { onBack?() }
    @objc private func skipPressed(_ sender: Any?) { onSkip?() }
    @objc private func refreshProvidersPressed(_ sender: Any?) { onRefreshProviders?() }
    @objc private func permissionPressed(_ sender: NSButton) {
        guard let mode = permissionMode(for: sender.tag) else { return }
        onPermissionSelected?(mode)
    }
    @objc private func connectVoicePressed(_ sender: Any?) { onVoiceSelected?(.connect) }
    @objc private func laterVoicePressed(_ sender: Any?) { onVoiceSelected?(.later) }
    @objc private func connectOAuthPressed(_ sender: Any?) { onConnectVoice?() }
    @objc private func newProjectPressed(_ sender: Any?) { onNewProject?() }
    @objc private func openProjectPressed(_ sender: Any?) { onOpenProject?() }

    @objc private func providerPressed(_ sender: NSButton) {
        guard let model, sender.tag >= 0, sender.tag < model.providers.count else { return }
        onProviderSelected?(model.providers[sender.tag].provider.id)
    }
}
