import Foundation

/// The app-wide confirmation slot.  Fusion Voice, Grok Realtime and the
/// user-facing bridge share this coordinator so a pending action can never be
/// silently replaced by another gated action.
///
/// Production callers use this from the main queue because the actions it
/// protects own AppKit/WindowManager state.  The state transition methods also
/// accept an injected clock value, which keeps slot isolation and expiry
/// tests deterministic without waiting for the real timer.
final class ConfirmationCoordinator {
    enum Owner: Equatable {
        case fusion
        case grok
        case bridge
    }

    struct Handle: Equatable {
        let id: UUID
        let owner: Owner
    }

    struct Pending: Equatable {
        let handle: Handle
        let armedAt: Date
        var expiresAt: Date
    }

    static let defaultTTL: TimeInterval = 20

    private let ttl: TimeInterval
    private(set) var pending: Pending?
    private var expiryWorkItem: DispatchWorkItem?
    private var onExpired: (() -> Void)?

    init(ttl: TimeInterval = ConfirmationCoordinator.defaultTTL) {
        self.ttl = max(0.1, ttl)
    }

    var hasPending: Bool { pending != nil }
    var hasPendingConfirmation: Bool { hasPending }

    func canArmConfirmation() -> Bool {
        pending == nil
    }

    /// Reserves the singular slot and starts its TTL immediately.  Callers
    /// doing asynchronous preparation may call `activate` once the question
    /// is ready to give the user a fresh 20-second answer window.
    @discardableResult
    func arm(
        owner: Owner,
        now: Date = Date(),
        onExpired: (() -> Void)? = nil
    ) -> Handle? {
        guard pending == nil else { return nil }
        let handle = Handle(id: UUID(), owner: owner)
        pending = Pending(
            handle: handle,
            armedAt: now,
            expiresAt: now.addingTimeInterval(ttl)
        )
        self.onExpired = onExpired
        scheduleExpiry(for: pending!.expiresAt)
        return handle
    }

    /// Restarts the answer window for a slot that was reserved while a voice
    /// rewrite or another short preparation was in flight.
    @discardableResult
    func activate(_ handle: Handle, now: Date = Date()) -> Bool {
        guard var current = pending, current.handle == handle else { return false }
        current.expiresAt = now.addingTimeInterval(ttl)
        pending = current
        scheduleExpiry(for: current.expiresAt)
        return true
    }

    /// Releases the slot.  The owner decides whether this is a normal clear,
    /// a cancellation, or a confirmed action and updates its original
    /// FeedbackChannel accordingly.
    @discardableResult
    func clear(_ handle: Handle? = nil) -> Bool {
        guard let current = pending else { return false }
        if let handle, current.handle != handle { return false }
        expiryWorkItem?.cancel()
        expiryWorkItem = nil
        pending = nil
        onExpired = nil
        return true
    }

    /// Expires the current slot when the supplied time reaches its deadline.
    /// This method is intentionally public for pure contract tests; production
    /// normally reaches it through the scheduled main-queue work item.
    @discardableResult
    func expire(at now: Date = Date()) -> Bool {
        guard let current = pending, current.expiresAt <= now else { return false }
        let callback = onExpired
        _ = clear(current.handle)
        callback?()
        return true
    }

    deinit {
        expiryWorkItem?.cancel()
    }

    private func scheduleExpiry(for date: Date) {
        expiryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.pending else { return }
            let now = Date()
            if pending.expiresAt <= now {
                _ = self.expire(at: now)
            } else {
                self.scheduleExpiry(for: pending.expiresAt)
            }
        }
        expiryWorkItem = work
        let delay = max(0, date.timeIntervalSinceNow)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
