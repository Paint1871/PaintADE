import AppKit

/// The navigation state of PaintADE's shared workspace. Agent windows remain
/// native NSWindows in this first migration step, but they move together as
/// canvas objects and the background grid follows the same world transform.
struct CanvasViewport: Equatable {
    static let defaultZoom: CGFloat = 1
    static let minimumZoom: CGFloat = 0.28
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
