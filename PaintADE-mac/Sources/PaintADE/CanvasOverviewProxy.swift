import AppKit

/// A scaled, non-live canvas representation of a native card.  AppKit cannot
/// scale a PTY-backed NSWindow without changing its terminal geometry; this
/// proxy instead displays one captured frame of the card while the real
/// window stays alive, hidden and entirely untouched behind it.
final class CanvasOverviewProxy {
    private final class ClickableImageView: NSImageView {
        var onActivate: (() -> Void)?
        override func mouseDown(with event: NSEvent) { onActivate?() }
        override func accessibilityPerformPress() -> Bool {
            onActivate?()
            return true
        }
    }

    private final class ClickableOverlayView: NSView {
        var onActivate: (() -> Void)?
        override func mouseDown(with event: NSEvent) { onActivate?() }
        override func accessibilityPerformPress() -> Bool {
            onActivate?()
            return true
        }
    }

    private let window: FloatingWindow
    private weak var attachedParent: NSWindow?
    private let imageView = ClickableImageView()
    private let titleOverlay = ClickableOverlayView()
    private let titleLabel = NSTextField(labelWithString: "")
    var isVisible: Bool { window.isVisible }

    init(onActivate: @escaping () -> Void) {
        window = FloatingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 82),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .floating
        window.collectionBehavior = [.fullScreenAuxiliary]
        // A live GlassCard intentionally has translucent pixels. Keep the
        // same glass hierarchy behind its snapshot; a nearly opaque ink slab
        // looked like a different application as soon as zoom crossed the
        // live/overview boundary.
        let root = NSView()
        window.contentView = root
        let shadow = Theme.makeCardShadow(cornerRadius: 18)
        shadow.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(shadow)
        let glass = Theme.makeGlass(cornerRadius: 18, tintAlpha: Theme.glassAlphaCard)
        glass.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(glass)
        // `cacheDisplay` preserves the terminal glyphs but not the live
        // window's backdrop compositing.  Without a local ink plane, a
        // miniature therefore becomes noticeably more transparent than its
        // detail card over a bright wallpaper.  Keep the terminal's dark
        // text plane separate from its fully-opaque glyphs: the snapshot can
        // recede with the canvas while code remains just as legible.
        let inkPlane = NSView()
        inkPlane.wantsLayer = true
        inkPlane.layer?.backgroundColor = Theme.terminalInk
            .withAlphaComponent(Theme.terminalTextPlaneAlpha + 0.06)
            .cgColor
        inkPlane.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(inkPlane)
        imageView.imageScaling = .scaleAxesIndependently
        imageView.imageAlignment = .alignCenter
        imageView.setAccessibilityRole(.button)
        imageView.setAccessibilityLabel("Agent card overview — click to focus")
        imageView.onActivate = onActivate
        imageView.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(imageView)

        titleOverlay.wantsLayer = true
        titleOverlay.layer?.cornerRadius = 7
        titleOverlay.layer?.masksToBounds = true
        titleOverlay.layer?.backgroundColor = Theme.card.withAlphaComponent(0.78).cgColor
        titleOverlay.setAccessibilityRole(.button)
        titleOverlay.setAccessibilityLabel("Agent card overview — click to focus")
        titleOverlay.onActivate = onActivate
        titleOverlay.isHidden = true
        titleOverlay.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = Theme.mono(10)
        titleLabel.textColor = Theme.text
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleOverlay.addSubview(titleLabel)
        window.contentView?.addSubview(titleOverlay)
        if let content = window.contentView {
            NSLayoutConstraint.activate([
                shadow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Theme.cardExteriorInset),
                shadow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Theme.cardExteriorInset),
                shadow.topAnchor.constraint(equalTo: content.topAnchor, constant: Theme.cardExteriorInset),
                shadow.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Theme.cardExteriorInset),
                glass.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Theme.cardExteriorInset),
                glass.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Theme.cardExteriorInset),
                glass.topAnchor.constraint(equalTo: content.topAnchor, constant: Theme.cardExteriorInset),
                glass.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Theme.cardExteriorInset),
                inkPlane.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
                inkPlane.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
                inkPlane.topAnchor.constraint(equalTo: glass.topAnchor),
                inkPlane.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
                imageView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                imageView.topAnchor.constraint(equalTo: content.topAnchor),
                imageView.bottomAnchor.constraint(equalTo: content.bottomAnchor),

                titleOverlay.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 17),
                titleOverlay.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -17),
                titleOverlay.topAnchor.constraint(equalTo: content.topAnchor, constant: 17),
                titleOverlay.heightAnchor.constraint(equalToConstant: 21),
                titleLabel.leadingAnchor.constraint(equalTo: titleOverlay.leadingAnchor, constant: 7),
                titleLabel.trailingAnchor.constraint(equalTo: titleOverlay.trailingAnchor, constant: -7),
                titleLabel.centerYAnchor.constraint(equalTo: titleOverlay.centerYAnchor),
            ])
        }
    }

    /// Overview cards are still PaintADE workspace cards. Keep them as child
    /// windows of the physical background anchor instead of letting
    /// `.moveToActiveSpace` place a miniature on an unrelated Space.
    func attach(to parent: NSWindow?) {
        if attachedParent === parent,
           parent?.childWindows?.contains(where: { $0 === window }) == true {
            return
        }
        attachedParent?.removeChildWindow(window)
        attachedParent = parent
        parent?.addChildWindow(window, ordered: .above)
    }

    /// Adds the compact name chip used by the temporary focus rail. Normal
    /// canvas overviews leave it empty so the snapshot stays unobstructed.
    func setTitle(_ title: String?) {
        let value = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        titleLabel.stringValue = value
        titleOverlay.isHidden = value.isEmpty
        let accessibility = value.isEmpty
            ? "Agent card overview — click to focus"
            : "\(value) — agent card overview — click to focus"
        imageView.setAccessibilityLabel(accessibility)
        titleOverlay.setAccessibilityLabel(accessibility)
    }

    /// Returns false when AppKit cannot make a snapshot.  Callers must leave
    /// the live card visible in that case; hiding it would make the card
    /// disappear merely because overview rendering failed.
    @discardableResult
    func show(snapshotFrom source: NSWindow, frame: NSRect) -> Bool {
        guard refresh(snapshotFrom: source) else { return false }
        window.setFrame(frame, display: true)
        window.orderFront(nil)
        return true
    }

    /// A proxy is a visual projection, never stale status truth. Refresh it
    /// from coalesced terminal/WebView changes while the real card remains
    /// alive behind the overview layer.
    @discardableResult
    func refresh(snapshotFrom source: NSWindow) -> Bool {
        guard let content = source.contentView,
              let representation = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return false }
        content.cacheDisplay(in: content.bounds, to: representation)
        let image = NSImage(size: content.bounds.size)
        image.addRepresentation(representation)
        imageView.image = image
        return true
    }

    func update(frame: NSRect) {
        guard window.isVisible else { return }
        window.setFrame(frame, display: true)
    }

    func hide() {
        window.orderOut(nil)
        imageView.image = nil
        setTitle(nil)
    }

    func orderFront() {
        guard window.isVisible else { return }
        window.orderFront(nil)
    }
}
