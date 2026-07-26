import AppKit

/// The navigation state of PaintADE's shared workspace. Agent windows remain
/// native NSWindows in this first migration step, but they move together as
/// canvas objects and the background grid follows the same world transform.
struct CanvasViewport: Equatable {
    static let defaultZoom: CGFloat = 1
    /// A real overview needs cards to become genuinely small; 0.28 still
    /// left a full terminal visually dominant on a large display.
    static let minimumZoom: CGFloat = 0.16
    static let maximumZoom: CGFloat = 2.00

    var offset: NSPoint = .zero
    var zoom: CGFloat = defaultZoom

    mutating func pan(by delta: NSPoint) {
        offset.x += delta.x
        offset.y += delta.y
    }

    /// Returns the actual scale factor after clamping, so callers can apply
    /// the identical transform to native windows.
    mutating func magnify(by magnification: CGFloat) -> CGFloat {
        let oldZoom = zoom
        zoom = min(Self.maximumZoom, max(Self.minimumZoom, zoom * (1 + magnification)))
        return zoom / oldZoom
    }

    mutating func reset() {
        offset = .zero
        zoom = Self.defaultZoom
    }
}

/// Reversible mapping between canonical Canvas coordinates and the native
/// window frames AppKit presents on a particular display. Keeping this pure
/// lets `WindowManager` persist card positions independently of whatever
/// screen, pan or zoom is active at the time of a relaunch.
struct CanvasTransform: Equatable {
    let viewport: CanvasViewport
    let center: NSPoint

    func project(_ worldFrame: NSRect) -> NSRect {
        let zoom = viewport.zoom
        return NSRect(
            x: center.x + (worldFrame.minX - center.x) * zoom + viewport.offset.x,
            y: center.y + (worldFrame.minY - center.y) * zoom + viewport.offset.y,
            width: worldFrame.width * zoom,
            height: worldFrame.height * zoom
        )
    }

    func unproject(_ screenFrame: NSRect) -> NSRect {
        let zoom = viewport.zoom
        return NSRect(
            x: center.x + (screenFrame.minX - center.x - viewport.offset.x) / zoom,
            y: center.y + (screenFrame.minY - center.y - viewport.offset.y) / zoom,
            width: screenFrame.width / zoom,
            height: screenFrame.height / zoom
        )
    }
}
