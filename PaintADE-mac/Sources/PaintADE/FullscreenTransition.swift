import AppKit

/// The two user-visible modes of the PaintADE background window.
enum WorkspaceFullscreenMode: Equatable {
    case windowed
    case fullscreen

    var toggled: Self {
        switch self {
        case .windowed: return .fullscreen
        case .fullscreen: return .windowed
        }
    }

    init(fullscreen: Bool) {
        self = fullscreen ? .fullscreen : .windowed
    }
}

/// AppKit's fullscreen transition is asynchronous and can overlap with a
/// second user toggle. This small state gate keeps one physical transition in
/// flight while preserving the user's final desired mode.
struct FullscreenTransitionGate {
    private(set) var mode: WorkspaceFullscreenMode
    private(set) var requestedMode: WorkspaceFullscreenMode?
    private(set) var inFlightTarget: WorkspaceFullscreenMode?
    private(set) var generation: UInt64 = 0

    init(initialMode: WorkspaceFullscreenMode = .windowed) {
        mode = initialMode
    }

    var isTransitioning: Bool { inFlightTarget != nil }

    /// Queue the opposite of the last requested/effective mode. Repeated
    /// toggles therefore coalesce deterministically instead of issuing a
    /// second `toggleFullScreen` call into AppKit mid-Space transition.
    mutating func requestToggle() -> WorkspaceFullscreenMode {
        let base = requestedMode ?? inFlightTarget ?? mode
        let next = base.toggled
        requestedMode = next
        return next
    }

    /// Register a physical AppKit transition. A duplicate will-enter callback
    /// for the same target reuses its generation and cannot invalidate the
    /// completion watchdog. A genuinely new AppKit target also becomes the
    /// queued target, covering native shortcut toggles that bypass our menu
    /// action.
    mutating func begin(target: WorkspaceFullscreenMode) -> UInt64 {
        if inFlightTarget == target, generation > 0 {
            return generation
        }
        requestedMode = target
        inFlightTarget = target
        generation &+= 1
        return generation
    }

    /// Record the mode AppKit actually reached. A non-nil return value means a
    /// queued user request still needs one subsequent physical transition.
    mutating func complete(actual: WorkspaceFullscreenMode) -> WorkspaceFullscreenMode? {
        mode = actual
        inFlightTarget = nil
        let followUp = requestedMode == actual ? nil : requestedMode
        requestedMode = nil
        return followUp
    }

    /// Recover after a bounded AppKit transition timeout. The observed window
    /// style is authoritative; a failed request must not leave the app stuck
    /// in a permanently "transitioning" state.
    mutating func recover(actual: WorkspaceFullscreenMode) -> WorkspaceFullscreenMode? {
        mode = actual
        inFlightTarget = nil
        let followUp = requestedMode == actual ? nil : requestedMode
        requestedMode = nil
        generation &+= 1
        return followUp
    }
}

/// Keep the normal/windowed background frame usable after a display move or a
/// change in menu-bar/dock geometry. The user's size and center are preserved
/// when possible; only invalid/out-of-bounds portions are clamped.
enum WorkspaceWindowGeometry {
    static func clampedWindowedFrame(
        _ candidate: NSRect,
        within visibleFrame: NSRect,
        minimumSize: NSSize = NSSize(width: 480, height: 320)
    ) -> NSRect {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return candidate }

        let minimumWidth = min(minimumSize.width, visibleFrame.width)
        let minimumHeight = min(minimumSize.height, visibleFrame.height)
        let width = min(visibleFrame.width, max(minimumWidth, candidate.width))
        let height = min(visibleFrame.height, max(minimumHeight, candidate.height))

        let originX = min(
            max(candidate.midX - width / 2, visibleFrame.minX),
            visibleFrame.maxX - width
        )
        let originY = min(
            max(candidate.midY - height / 2, visibleFrame.minY),
            visibleFrame.maxY - height
        )
        return NSRect(x: originX, y: originY, width: width, height: height).integral
    }
}
