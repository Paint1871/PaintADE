import Foundation

/// Explicit local-data retention policy. These limits apply only to PaintADE's
/// own stores; provider configuration and user workspace contents are outside
/// this cleanup boundary.
enum PaintADEStorageRetention {
    static let auditMaxBytes: Int64 = 1_024 * 1_024
    static let auditMaxAge: TimeInterval = 30 * 24 * 60 * 60
    static let auditMaxArchives = 2

    /// Only terminal peer messages are eligible. Queued/delivered/processing
    /// messages are retained even when old so an in-flight delivery is never
    /// silently discarded.
    static let terminalPeerMessageMaxAge: TimeInterval = 90 * 24 * 60 * 60
    static let memoryMaxAge: TimeInterval = 180 * 24 * 60 * 60
    /// A quiet app-lifecycle tick supplements the launch migration cleanup.
    /// It is deliberately much slower than the Board housekeeping timer and
    /// emits no UI event unless a caller chooses to surface the report.
    static let periodicTickInterval: TimeInterval = 15 * 60
}

struct PaintADERetentionReport: Equatable {
    let peerMessagesDeleted: Int
    let memoryEntriesDeleted: Int
}
