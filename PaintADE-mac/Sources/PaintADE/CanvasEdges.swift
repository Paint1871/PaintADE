import AppKit

/// Subtle relation lines between run cards — drawn on the background layer
/// UNDER the floating windows (no extra NSWindow, no hit-test/Spaces risk).
enum CanvasEdgeStyle: Equatable, CaseIterable, Hashable {
    case active    // assigned/acknowledged
    case blocked   // blocked/failed
    case done
    case research  // released research → target

    var color: NSColor {
        switch self {
        case .active: return NSColor.white.withAlphaComponent(0.14)
        case .blocked: return Accent.amber.color.withAlphaComponent(0.20)
        case .done: return Accent.mint.color.withAlphaComponent(0.12)
        case .research: return Accent.cyan.color.withAlphaComponent(0.16)
        }
    }

    var dashed: Bool { self == .research }
}

/// Screen-space edge (WindowManager projects the real window frames).
struct CanvasEdge: Equatable {
    let from: NSRect
    let to: NSRect
    let style: CanvasEdgeStyle
}

/// Pure geometry: center-to-center line clipped to the card frame
/// boundaries; nil when the frames overlap or degenerate.
enum CanvasEdgeGeometry {
    static func segment(from source: NSRect, to target: NSRect) -> (CGPoint, CGPoint)? {
        guard source.width > 0, source.height > 0, target.width > 0, target.height > 0 else { return nil }
        guard !source.intersects(target) else { return nil }
        let a = CGPoint(x: source.midX, y: source.midY)
        let b = CGPoint(x: target.midX, y: target.midY)
        guard let start = boundaryPoint(of: source, toward: b),
              let end = boundaryPoint(of: target, toward: a) else { return nil }
        return (start, end)
    }

    /// Intersection of the center→point ray with the rectangle boundary.
    static func boundaryPoint(of rect: NSRect, toward point: CGPoint) -> CGPoint? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let dx = point.x - center.x
        let dy = point.y - center.y
        guard dx != 0 || dy != 0 else { return nil }
        let scaleX = dx == 0 ? CGFloat.infinity : (dx > 0 ? rect.maxX - center.x : rect.minX - center.x) / dx
        let scaleY = dy == 0 ? CGFloat.infinity : (dy > 0 ? rect.maxY - center.y : rect.minY - center.y) / dy
        let scale = min(scaleX, scaleY)
        guard scale.isFinite, scale > 0 else { return nil }
        return CGPoint(x: center.x + dx * scale, y: center.y + dy * scale)
    }
}

/// Pure cluster layout for "Run gruppieren": orchestrator tall on the left,
/// workers in two columns on the right, research row beneath. Deterministic,
/// pairwise non-overlapping (pinned by self-test).
enum RunClusterLayout {
    static let gap: CGFloat = 24

    struct Frames: Equatable {
        var orchestrator: NSRect
        var workers: [NSRect]
        var research: [NSRect]
    }

    static func frames(
        origin: NSPoint,
        area: NSSize,
        orchestratorSize: NSSize,
        workerCount: Int,
        researchCount: Int
    ) -> Frames {
        // Zones, non-overlapping by construction: research occupies the
        // bottom-left strip (under the orchestrator), the orchestrator sits
        // above it on the left, workers fill two columns on the right over
        // the full height (their left edge is always right of the left zone).
        let researchHeight: CGFloat = researchCount > 0 ? 200 : 0
        let researchBlock: CGFloat = researchCount > 0 ? researchHeight + gap : 0
        let orchWidth = min(orchestratorSize.width, area.width * 0.42)
        let orchHeight = min(orchestratorSize.height, max(160, area.height - researchBlock))
        let orch = NSRect(x: origin.x, y: origin.y + researchBlock, width: orchWidth, height: orchHeight)

        let rightX = origin.x + orchWidth + gap
        let rightWidth = max(200, area.width - orchWidth - gap)
        let colWidth = (rightWidth - gap) / 2
        // Row height is COUNT-AWARE: any row count within the hard worker
        // ceiling fits the area height (clamped to a readable band).
        let workerRows = max(1, Int(ceil(Double(max(workerCount, 1)) / 2)))
        let rowHeight = min(300, max(140, (area.height - gap * CGFloat(max(0, workerRows - 1))) / CGFloat(workerRows)))
        var workers: [NSRect] = []
        for index in 0..<workerCount {
            let col = index % 2
            let row = index / 2
            workers.append(NSRect(
                x: rightX + CGFloat(col) * (colWidth + gap),
                y: origin.y + area.height - CGFloat(row + 1) * rowHeight - CGFloat(row) * gap,
                width: colWidth,
                height: rowHeight
            ))
        }

        var research: [NSRect] = []
        if researchCount > 0 {
            let researchWidth = (orchWidth - gap * CGFloat(max(0, researchCount - 1))) / CGFloat(researchCount)
            for index in 0..<researchCount {
                research.append(NSRect(
                    x: origin.x + CGFloat(index) * (researchWidth + gap),
                    y: origin.y,
                    width: max(120, researchWidth),
                    height: researchHeight
                ))
            }
        }
        return Frames(orchestrator: orch, workers: workers, research: research)
    }
}
