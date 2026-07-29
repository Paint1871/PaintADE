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

    private let window: FloatingWindow
    private let imageView = ClickableImageView()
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
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.contentView = NSView()
        imageView.imageScaling = .scaleAxesIndependently
        imageView.imageAlignment = .alignCenter
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 10
        imageView.layer?.masksToBounds = true
        imageView.layer?.borderWidth = 1
        imageView.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        imageView.setAccessibilityRole(.button)
        imageView.setAccessibilityLabel("Agentenkarte im Überblick – zum Fokussieren klicken")
        imageView.onActivate = onActivate
        imageView.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(imageView)
        if let content = window.contentView {
            NSLayoutConstraint.activate([
                imageView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                imageView.topAnchor.constraint(equalTo: content.topAnchor),
                imageView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        }
    }

    /// Returns false when AppKit cannot make a snapshot.  Callers must leave
    /// the live card visible in that case; hiding it would make the card
    /// disappear merely because overview rendering failed.
    @discardableResult
    func show(snapshotFrom source: NSWindow, frame: NSRect) -> Bool {
        guard let content = source.contentView,
              let representation = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return false }
        content.cacheDisplay(in: content.bounds, to: representation)
        let image = NSImage(size: content.bounds.size)
        image.addRepresentation(representation)
        imageView.image = image
        window.setFrame(frame, display: true)
        window.orderFront(nil)
        return true
    }

    func update(frame: NSRect) {
        guard window.isVisible else { return }
        window.setFrame(frame, display: true)
    }

    func hide() {
        window.orderOut(nil)
        imageView.image = nil
    }

    func orderFront() {
        guard window.isVisible else { return }
        window.orderFront(nil)
    }
}
