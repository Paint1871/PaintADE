import Foundation
import Darwin

/// One compact audit entry. Deliberately coarse and content-free: who did
/// what to whom, when, with which outcome — never task text, page content
/// or results. External agent actions (bridge requests), lifecycle events,
/// research releases and YOLO changes pass through here.
struct AuditEvent: Equatable {
    let timestamp: Date
    /// Dotted verb, e.g. "bridge.task", "agent.spawned", "research.released",
    /// "yolo.provider", "task.done", "url.rejected", "security.permissions",
    /// "bridge.identity-mismatch".
    let action: String
    /// The RESOLVED principal's agent name, or "user" (proven user
    /// capability), "extern" (unauthenticated bridge caller), "url"
    /// (unauthenticated URL probe), "app" (system/security events).
    let source: String
    /// Target agent/task/research id or name; "" when none.
    let target: String
    /// "ok", "error:<code>", or the resulting state.
    let outcome: String
    /// Non-sensitive context only (provider id, command verb, retry count).
    let detail: String

    init(timestamp: Date = Date(), action: String, source: String, target: String, outcome: String, detail: String = "") {
        self.timestamp = timestamp
        self.action = Self.bounded(action, max: 80)
        self.source = Self.bounded(source, max: 120)
        self.target = Self.bounded(target, max: 160)
        self.outcome = Self.bounded(outcome, max: 80)
        self.detail = Self.bounded(detail, max: 240)
    }

    private static func bounded(_ value: String, max: Int) -> String {
        let stripped = String(value.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        })
        return String(stripped.trimmingCharacters(in: .whitespacesAndNewlines).prefix(max))
    }
}

enum AuditLog {
    /// One line of compact JSON — grep-friendly, no newlines inside.
    static func line(for event: AuditEvent) -> String {
        var object: [String: Any] = [
            "t": Int(event.timestamp.timeIntervalSince1970),
            "action": event.action,
            "source": event.source,
            "outcome": event.outcome,
        ]
        if !event.target.isEmpty { object["target"] = event.target }
        if !event.detail.isEmpty { object["detail"] = event.detail }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

struct AuditRetentionPolicy: Equatable {
    let maxBytes: Int64
    let maxAge: TimeInterval
    let maxArchives: Int

    static let `default` = AuditRetentionPolicy(
        maxBytes: PaintADEStorageRetention.auditMaxBytes,
        maxAge: PaintADEStorageRetention.auditMaxAge,
        maxArchives: PaintADEStorageRetention.auditMaxArchives
    )
}

/// Append-only file log (line-delimited JSON) plus a bounded in-memory ring
/// the activity overview renders. The durable file rotates by size or age and
/// keeps only a small number of owner-only archives.
final class AuditRecorder {
    static let ringCapacity = 120

    private let fileURL: URL
    private let policy: AuditRetentionPolicy
    private let now: () -> Date
    private(set) var recent: [AuditEvent] = []

    init(
        fileURL: URL? = nil,
        policy: AuditRetentionPolicy = .default,
        now: @escaping () -> Date = { Date() }
    ) {
        self.fileURL = fileURL ?? {
            let dir = PaintADEPaths.root
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("audit.jsonl")
        }()
        self.policy = policy
        self.now = now
        ensureStoragePermissions()
    }

    func record(_ event: AuditEvent) {
        recent.insert(event, at: 0)
        if recent.count > Self.ringCapacity {
            recent = Array(recent.prefix(Self.ringCapacity))
        }
        rotateIfNeeded(now: now())
        var line = AuditLog.line(for: event)
        line += "\n"
        if let data = line.data(using: .utf8) {
            guard appendRestricted(data) else {
                PaintADELog.event("Audit", "write failed", fields: ["reason": "restricted-file-write"])
                return
            }
        }
    }

    private func ensureStoragePermissions() {
        let directory = fileURL.deletingLastPathComponent()
        guard !isSymbolicLink(directory) else {
            PaintADELog.event("Audit", "storage directory rejected", fields: ["reason": "symlink"])
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            PaintADELog.failure("Audit", "storage directory unavailable", error: error)
        }
        if FileManager.default.fileExists(atPath: fileURL.path),
           !isSymbolicLink(fileURL),
           isRegularFile(fileURL) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    private func rotateIfNeeded(now: Date) {
        guard !isSymbolicLink(fileURL),
              isRegularFile(fileURL),
              let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else { return }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = attributes[.modificationDate] as? Date
        let expired = modified.map { now.timeIntervalSince($0) >= policy.maxAge } ?? false
        guard size >= policy.maxBytes || expired else { return }

        let stem = fileURL.deletingPathExtension().lastPathComponent
        let archive = fileURL.deletingLastPathComponent()
            // A busy app can cross the size threshold more than once in the
            // same second. The UUID keeps those rotations distinct instead
            // of making the second move fail because its archive exists.
            .appendingPathComponent("\(stem).\(Int(now.timeIntervalSince1970)).\(UUID().uuidString.lowercased()).jsonl")
        do {
            try FileManager.default.moveItem(at: fileURL, to: archive)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        } catch {
            PaintADELog.failure("Audit", "rotation failed", error: error)
            return
        }
        pruneArchives(excluding: archive)
    }

    /// Appends with O_NOFOLLOW so a same-user filesystem race cannot redirect
    /// audit bytes through a planted symlink. The descriptor is also chmodbed
    /// and verified before any content is written.
    private func appendRestricted(_ data: Data) -> Bool {
        let descriptor = open(fileURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { return false }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            close(descriptor)
            return false
        }
        var verified = stat()
        guard fstat(descriptor, &verified) == 0,
              (verified.st_mode & 0o7777) == 0o600 else {
            close(descriptor)
            return false
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            return true
        } catch {
            try? handle.close()
            return false
        }
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private func isRegularFile(_ url: URL) -> Bool {
        guard !isSymbolicLink(url),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeRegular
    }

    private func pruneArchives(excluding currentArchive: URL) {
        let directory = fileURL.deletingLastPathComponent()
        let stem = fileURL.deletingPathExtension().lastPathComponent + "."
        let archives = ((try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? [])
        .filter {
            $0 != fileURL && $0 != currentArchive
                && $0.pathExtension == "jsonl"
                && $0.deletingPathExtension().lastPathComponent.hasPrefix(stem)
        }
        .sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lhs > rhs
        }
        for archive in archives.dropFirst(max(0, policy.maxArchives - 1)) {
            try? FileManager.default.removeItem(at: archive)
        }
    }
}
