import AppKit

/// The navigation state of PaintADE's shared workspace. Agent windows remain
/// native NSWindows in this first migration step, but they move together as
/// canvas objects and the background grid follows the same world transform.
struct CanvasViewport: Equatable {
    static let defaultZoom: CGFloat = 1
    /// Live NSWindows stay at their native terminal geometry. The overview
    /// proxy takes over just below 1×, so zooming back in changes smoothly
    /// from a 98.5%-sized snapshot to the 100% interactive card instead of
    /// jumping from a distant miniature at 92%.
    static let overviewTransitionZoom: CGFloat = 0.985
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

/// Reversible mapping between canonical Canvas coordinates and native detail
/// cards. The live detail projection keeps its physical dimensions stable;
/// a separate scaled projection is used only by the overview snapshot layer.
/// This keeps a terminal's live editor from rewrapping while still letting
/// cards recede proportionally in the infinite canvas.
struct CanvasTransform: Equatable {
    let viewport: CanvasViewport
    let center: NSPoint

    func project(_ worldFrame: NSRect) -> NSRect {
        let zoom = viewport.zoom
        let worldCenter = NSPoint(x: worldFrame.midX, y: worldFrame.midY)
        let displayCenter = NSPoint(
            x: center.x + (worldCenter.x - center.x) * zoom + viewport.offset.x,
            y: center.y + (worldCenter.y - center.y) * zoom + viewport.offset.y
        )
        return NSRect(
            x: displayCenter.x - worldFrame.width / 2,
            y: displayCenter.y - worldFrame.height / 2,
            width: worldFrame.width,
            height: worldFrame.height
        )
    }

    /// Canvas overview geometry. Never assign this to a live PTY window: a
    /// snapshot proxy renders it instead, preserving the captured terminal
    /// layout as one scaled image.
    func projectOverview(_ worldFrame: NSRect) -> NSRect {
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
        let displayCenter = NSPoint(x: screenFrame.midX, y: screenFrame.midY)
        let worldCenter = NSPoint(
            x: center.x + (displayCenter.x - center.x - viewport.offset.x) / zoom,
            y: center.y + (displayCenter.y - center.y - viewport.offset.y) / zoom
        )
        return NSRect(
            x: worldCenter.x - screenFrame.width / 2,
            y: worldCenter.y - screenFrame.height / 2,
            width: screenFrame.width,
            height: screenFrame.height
        )
    }
}
