import AppKit

final class WindowManager {
    private var windows: [AgentWindowController] = []
    private var nameIndex = 0
    private var cascadeIndex = 0

    /// Called with the set of provider ids that currently have open windows.
    var onWindowsChanged: ((Set<String>) -> Void)?

    func openWindow(for provider: Provider) {
        let name = namePool[nameIndex % namePool.count]
        nameIndex += 1

        let controller = AgentWindowController(provider: provider, name: name)
        controller.onClose = { [weak self] c in self?.remove(c) }
        windows.append(controller)

        let size = controller.window.frame.size
        controller.show(at: nextCascadeOrigin(windowSize: size))
        cascadeIndex += 1

        notifyChanged()
    }

    private func remove(_ controller: AgentWindowController) {
        windows.removeAll { $0 === controller }
        notifyChanged()
    }

    func bringAllToFront() {
        for controller in windows {
            controller.window.orderFront(nil)
        }
    }

    private func notifyChanged() {
        let openIDs = Set(windows.map { $0.provider.id })
        onWindowsChanged?(openIDs)
    }

    /// Cascade new windows down-right within the visible screen, wrapping around,
    /// and reserve space at the bottom for the dock.
    private func nextCascadeOrigin(windowSize: NSSize) -> NSPoint {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let step: CGFloat = 34
        let leftMargin: CGFloat = 32
        let topMargin: CGFloat = 24
        let dockReserve: CGFloat = 104

        let rangeX = max(1, screen.width - windowSize.width - leftMargin * 2)
        let rangeY = max(1, screen.height - windowSize.height - topMargin - dockReserve)
        let offset = CGFloat(cascadeIndex) * step

        let x = screen.minX + leftMargin + offset.truncatingRemainder(dividingBy: rangeX)
        let topLeftY = screen.maxY - topMargin - offset.truncatingRemainder(dividingBy: rangeY)
        // Convert a top-left position to the bottom-left origin NSWindow expects.
        return NSPoint(x: x, y: topLeftY - windowSize.height)
    }
}
