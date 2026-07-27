import Foundation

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
        self.action = action
        self.source = source
        self.target = target
        self.outcome = outcome
        self.detail = detail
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

/// Append-only file log (line-delimited JSON) plus a bounded in-memory ring
/// the activity overview renders. The file survives relaunches; the ring
/// does not (the file is the durable record).
final class AuditRecorder {
    static let ringCapacity = 120

    private let fileURL: URL
    private(set) var recent: [AuditEvent] = []

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("PaintADE", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("audit.jsonl")
        }()
    }

    func record(_ event: AuditEvent) {
        recent.insert(event, at: 0)
        if recent.count > Self.ringCapacity {
            recent = Array(recent.prefix(Self.ringCapacity))
        }
        var line = AuditLog.line(for: event)
        line += "\n"
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                if let handle = try? FileHandle(forWritingTo: fileURL) {
                    handle.seekToEndOfFile()
                    handle.write(data)
                    try? handle.close()
                    return
                }
            }
            try? data.write(to: fileURL)
        }
    }
}
