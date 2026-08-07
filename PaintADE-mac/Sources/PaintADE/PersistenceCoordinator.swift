import Foundation

/// Owns the timing boundary around persistence without knowing anything about
/// windows, SQLite rows, or AppKit. The caller remains responsible for taking a
/// consistent snapshot and reporting a save failure; this seam only guarantees
/// that a burst of geometry changes runs the latest save once.
final class PersistenceCoordinator {
    private let delay: TimeInterval
    private let queue: DispatchQueue
    private var pendingSave: DispatchWorkItem?

    init(delay: TimeInterval = 0.4, queue: DispatchQueue = .main) {
        self.delay = max(0, delay)
        self.queue = queue
    }

    func schedule(_ save: @escaping () -> Void) {
        pendingSave?.cancel()
        let item = DispatchWorkItem(block: save)
        pendingSave = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancel() {
        pendingSave?.cancel()
        pendingSave = nil
    }

    deinit {
        pendingSave?.cancel()
    }
}
