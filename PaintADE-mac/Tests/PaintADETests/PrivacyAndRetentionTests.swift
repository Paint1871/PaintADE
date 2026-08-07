import Foundation
import XCTest
@testable import PaintADE

final class PrivacyAndRetentionTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func mode(of url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    func testSensitiveValuesAreRedactedUnlessExplicitlyEnabled() {
        let secret = "do-not-print-this-secret"
        XCTAssertFalse(PaintADELog.redacted(secret, diagnosticsEnabled: false).contains(secret))
        XCTAssertEqual(PaintADELog.redacted(secret, diagnosticsEnabled: true), secret)
    }

    func testAuditRotatesBySizeAndKeepsOwnerOnlyFiles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let auditURL = root.appendingPathComponent("audit.jsonl")
        let policy = AuditRetentionPolicy(maxBytes: 1, maxAge: 86_400, maxArchives: 2)
        let recorder = AuditRecorder(fileURL: auditURL, policy: policy)
        recorder.record(AuditEvent(action: "test.one", source: "test", target: "", outcome: "ok"))
        recorder.record(AuditEvent(action: "test.two", source: "test", target: "", outcome: "ok"))
        recorder.record(AuditEvent(action: "test.three", source: "test", target: "", outcome: "ok"))

        XCTAssertTrue(FileManager.default.fileExists(atPath: auditURL.path))
        XCTAssertEqual(mode(of: root) & 0o777, 0o700)
        XCTAssertEqual(mode(of: auditURL) & 0o777, 0o600)
        let archives = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != auditURL.lastPathComponent && $0.lastPathComponent.hasPrefix("audit.") && $0.pathExtension == "jsonl" }
        XCTAssertEqual(archives.count, 1)
        XCTAssertEqual(mode(of: archives[0]) & 0o777, 0o600)
    }

    func testAuditRejectsSymlinkedLogFile() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside.log")
        try Data("untouched".utf8).write(to: outside)
        let auditURL = root.appendingPathComponent("audit.jsonl")
        try FileManager.default.createSymbolicLink(at: auditURL, withDestinationURL: outside)

        let recorder = AuditRecorder(fileURL: auditURL)
        recorder.record(AuditEvent(action: "test.symlink", source: "test", target: "", outcome: "ok"))

        XCTAssertEqual(try Data(contentsOf: outside), Data("untouched".utf8))
    }

    func testPeerAndMemoryRetentionDeletesOnlyEligibleOldRows() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(databaseURL: root.appendingPathComponent("sessions.db"))
        XCTAssertTrue(store.isOperational)

        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let old = now.addingTimeInterval(-PaintADEStorageRetention.terminalPeerMessageMaxAge - 1)
        let oldMessage = PeerMessage(
            id: "old-complete",
            senderAgentID: "sender",
            senderName: "Sender",
            targetAgentID: "target",
            targetName: "Target",
            body: "historical body",
            conversationID: nil,
            replyToID: nil,
            status: .complete,
            createdAt: old,
            deliveredAt: old,
            inboxReadAt: old,
            completedAt: old,
            error: nil
        )
        let oldQueued = PeerMessage(
            id: "old-queued",
            senderAgentID: "sender",
            senderName: "Sender",
            targetAgentID: "target",
            targetName: "Target",
            body: "keep active body",
            conversationID: nil,
            replyToID: nil,
            status: .queued,
            createdAt: old,
            deliveredAt: nil,
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )
        XCTAssertTrue(store.savePeerMessage(oldMessage))
        XCTAssertTrue(store.savePeerMessage(oldQueued))
        let oldMemoryDate = now.addingTimeInterval(-PaintADEStorageRetention.memoryMaxAge - 1)
        let oldMemory = PeerMemoryEntry(
            id: "old-memory",
            scope: .shared,
            scopeID: "workspace",
            key: "old",
            value: "historical value",
            authorAgentID: "sender",
            authorName: "Sender",
            createdAt: oldMemoryDate,
            updatedAt: oldMemoryDate
        )
        XCTAssertTrue(store.savePeerMemory(oldMemory))

        let report = store.pruneExpiredData(now: now)
        XCTAssertEqual(report.peerMessagesDeleted, 1)
        XCTAssertEqual(report.memoryEntriesDeleted, 1)
        XCTAssertNil(store.loadPeerMessage(id: oldMessage.id))
        XCTAssertNotNil(store.loadPeerMessage(id: oldQueued.id))
        XCTAssertTrue(store.loadPeerMemory(key: "old").isEmpty)
    }
}
