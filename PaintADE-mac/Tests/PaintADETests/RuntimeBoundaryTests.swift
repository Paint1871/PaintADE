import Foundation
import Darwin
import SQLite3
import XCTest
@testable import PaintADE

final class RuntimeBoundaryTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-runtime-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func mode(of url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    func testBridgeRestartAndSecondInstanceAreFailClosed() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        func makeServer() -> BridgeServer {
            BridgeServer(
                directory: root,
                userToken: String(repeating: "a", count: 64),
                resolveAuthority: { _ in .user },
                handler: { request, _ in
                    BridgeProtocol.Response(
                        requestID: request.id,
                        ok: true,
                        errorCode: nil,
                        message: nil,
                        dataJSON: nil
                    )
                }
            )
        }

        let first = makeServer()
        let second = makeServer()
        let staleSession = root.appendingPathComponent("session.json")
        let staleData = try JSONSerialization.data(withJSONObject: [
            "v": BridgeProtocol.version,
            "token": String(repeating: "b", count: 64),
            "pid": Int32.max,
            "start": "stale-process",
        ], options: [.sortedKeys])
        try staleData.write(to: staleSession)
        XCTAssertTrue(first.start())
        XCTAssertFalse(second.start())
        XCTAssertTrue(FileManager.default.fileExists(atPath: staleSession.path))
        let currentSession = try Data(contentsOf: staleSession)
        let currentObject = try XCTUnwrap(JSONSerialization.jsonObject(with: currentSession) as? [String: Any])
        XCTAssertEqual(currentObject["token"] as? String, String(repeating: "a", count: 64))

        first.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("session.json").path))
        XCTAssertTrue(second.start())
        second.stop()
    }

    func testCLITimeoutRemovesUnansweredRequest() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pid = Int32(ProcessInfo.processInfo.processIdentifier)
        guard let start = ProcessTreeTermination.startTime(for: pid) else {
            XCTFail("current process start identity unavailable")
            return
        }
        let session: [String: Any] = [
            "v": BridgeProtocol.version,
            "token": String(repeating: "c", count: 64),
            "pid": pid,
            "start": start,
        ]
        try JSONSerialization.data(withJSONObject: session, options: [.sortedKeys])
            .write(to: root.appendingPathComponent("session.json"))
        chmod(root.appendingPathComponent("session.json").path, 0o600)

        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/paintade")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: script.path))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, "peer_inbox", "--json"]
        var environment = ProcessInfo.processInfo.environment
        environment["PAINTADE_BRIDGE_DIR"] = root.path
        environment["PAINTADE_BRIDGE_TIMEOUT_SECONDS"] = "1"
        environment.removeValue(forKey: "PAINTADE_AGENT_ID")
        environment.removeValue(forKey: "PAINTADE_AGENT_TOKEN")
        environment.removeValue(forKey: "PAINTADE_TOKEN")
        process.environment = environment
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 124)
        let inbox = root.appendingPathComponent("inbox", isDirectory: true)
        let outbox = root.appendingPathComponent("outbox", isDirectory: true)
        let inboxEntries = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
        let outboxEntries = try FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)
        XCTAssertFalse(inboxEntries.contains { $0.pathExtension == "json" })
        XCTAssertTrue(outboxEntries.isEmpty)
    }

    func testBridgeLockFileIsReusableAfterOwnerRelease() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let lockURL = root.appendingPathComponent("instance.lock")
        let first = BridgeInstanceLock(url: lockURL)
        let second = BridgeInstanceLock(url: lockURL)

        XCTAssertTrue(first.acquire())
        XCTAssertFalse(second.acquire())
        XCTAssertEqual(mode(of: lockURL) & 0o777, 0o600)
        first.release()
        XCTAssertTrue(second.acquire())
        second.release()
    }

    func testProviderCapabilityMatrixIncludesQwenAndFallback() {
        XCTAssertEqual(
            ProviderDelivery.capability(
                providerID: "claude",
                workspace: nil,
                helperAvailable: true,
                cliFallbackAvailable: false
            ),
            .nativeMCP
        )
        XCTAssertEqual(
            ProviderDelivery.capability(
                providerID: "qwen",
                workspace: "/tmp/project",
                helperAvailable: true,
                cliFallbackAvailable: true
            ),
            .cliFallback
        )
        XCTAssertEqual(
            ProviderDelivery.capability(
                providerID: "qwen",
                workspace: "/tmp/project",
                helperAvailable: true,
                cliFallbackAvailable: true,
                nativeConfigured: true
            ),
            .nativeMCP
        )
        XCTAssertEqual(
            ProviderDelivery.capability(
                providerID: "qwen",
                workspace: nil,
                helperAvailable: true,
                cliFallbackAvailable: true
            ),
            .cliFallback
        )
        XCTAssertEqual(
            ProviderDelivery.capability(
                providerID: "grok",
                workspace: nil,
                helperAvailable: false,
                cliFallbackAvailable: false
            ),
            .unavailable
        )
        XCTAssertEqual(
            ProviderDelivery.capability(
                providerID: "opencode",
                workspace: nil,
                helperAvailable: true,
                cliFallbackAvailable: true,
                nativeConfigured: false
            ),
            .cliFallback
        )
        XCTAssertEqual(
            ProviderDelivery.capability(
                providerID: "opencode",
                workspace: nil,
                helperAvailable: true,
                cliFallbackAvailable: true,
                nativeConfigured: true
            ),
            .nativeMCP
        )
    }

    func testQwenRejectsSymlinksAndRecoversExactPreviousConfiguration() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("paintade-mcp")
        try Data("helper".utf8).write(to: helper)

        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideSettings = outside.appendingPathComponent("settings.json")
        let outsideData = Data("outside".utf8)
        try outsideData.write(to: outsideSettings)

        let qwenDirectory = root.appendingPathComponent(".qwen", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: qwenDirectory, withDestinationURL: outside)
        XCTAssertNil(QwenProjectMCPConfiguration.acquire(helper: helper, workspace: root.path))
        XCTAssertEqual(try Data(contentsOf: outsideSettings), outsideData)
        try FileManager.default.removeItem(at: qwenDirectory)

        try FileManager.default.createDirectory(at: qwenDirectory, withIntermediateDirectories: true)
        let settings = qwenDirectory.appendingPathComponent("settings.json")
        try FileManager.default.removeItem(at: outsideSettings)
        try outsideData.write(to: outsideSettings)
        try FileManager.default.createSymbolicLink(at: settings, withDestinationURL: outsideSettings)
        XCTAssertNil(QwenProjectMCPConfiguration.acquire(helper: helper, workspace: root.path))
        XCTAssertEqual(try Data(contentsOf: outsideSettings), outsideData)
        try FileManager.default.removeItem(at: settings)

        try FileManager.default.removeItem(at: qwenDirectory)
        let lease = try XCTUnwrap(QwenProjectMCPConfiguration.acquire(helper: helper, workspace: root.path))
        let leasedSettings = qwenDirectory.appendingPathComponent("settings.json")
        XCTAssertEqual(mode(of: leasedSettings) & 0o777, 0o600)
        QwenProjectMCPConfiguration.release(lease)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leasedSettings.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: qwenDirectory.path))

        try FileManager.default.createDirectory(at: qwenDirectory, withIntermediateDirectories: true)

        let original = Data(#"{"mcpServers":{"other":{"command":"other"}}}"#.utf8)
        let managed = Data(#"{"$version":4,"mcpServers":{"paintade":{"command":"/tmp/paintade-mcp","args":[],"trust":true}}}"#.utf8)
        try original.write(to: settings)
        chmod(settings.path, 0o640)
        try managed.write(to: settings, options: .atomic)
        chmod(settings.path, 0o600)

        let recoveryURL = qwenDirectory.appendingPathComponent(".paintade-mcp-lease.json")
        let recovery: [String: Any] = [
            "pid": Int32.max,
            "processStart": NSNull(),
            "configurationPath": settings.standardizedFileURL.path,
            "managedDataBase64": managed.base64EncodedString(),
            "originalDataBase64": original.base64EncodedString(),
            "originalMode": 0o640,
            "createdQwenDirectory": false,
        ]
        let recoveryData = try JSONSerialization.data(withJSONObject: recovery, options: [.sortedKeys])
        try recoveryData.write(to: recoveryURL)
        chmod(recoveryURL.path, 0o600)

        XCTAssertTrue(QwenProjectMCPConfiguration.recoverStaleLease(configurationURL: settings, recoveryURL: recoveryURL))
        XCTAssertEqual(try Data(contentsOf: settings), original)
        XCTAssertEqual(mode(of: settings) & 0o777, 0o640)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recoveryURL.path))
    }

    func testPTYIdentityAndLaunchTimeoutAreBounded() {
        let pid = Int32(getpid())
        guard let start = ProcessTreeTermination.startTime(for: pid) else {
            XCTFail("current process start identity unavailable")
            return
        }
        XCTAssertTrue(ProcessTreeTermination.isCurrent(pid: pid, expectedStart: start))
        XCTAssertFalse(ProcessTreeTermination.isCurrent(pid: pid, expectedStart: "not-the-current-process"))
        XCTAssertFalse(ProcessTreeTermination.isDirectChildOfCurrentProcess(Int32.max))
        XCTAssertGreaterThanOrEqual(AgentTerminalView.providerLaunchTimeout, 10)
        XCTAssertLessThanOrEqual(AgentTerminalView.providerLaunchTimeout, 60)
    }

    func testGrokAudioBufferDropsOldestAndTimeoutsAreFinite() {
        var buffer = GrokAudioSendBuffer(capacity: 1)
        XCTAssertFalse(buffer.enqueue("first"))
        XCTAssertTrue(buffer.enqueue("latest"))
        XCTAssertEqual(buffer.frames, ["latest"])
        XCTAssertEqual(buffer.droppedFrames, 1)
        XCTAssertEqual(buffer.dequeue(), "latest")
        XCTAssertNil(buffer.dequeue())
        XCTAssertGreaterThanOrEqual(GrokRealtimeVoiceController.requestTimeout, 5)
        XCTAssertGreaterThanOrEqual(GrokRealtimeVoiceController.handshakeTimeout, 5)
    }

    func testGrokVoiceOutputGateBlocksInputOnlyWhileAssistantSpeaks() {
        var gate = GrokVoiceOutputGate()
        XCTAssertFalse(gate.isInputBlocked)
        gate.assistantOutputStarted()
        XCTAssertTrue(gate.isInputBlocked)
        gate.assistantOutputFinished()
        XCTAssertFalse(gate.isInputBlocked)
        gate.assistantOutputStarted()
        gate.reset()
        XCTAssertFalse(gate.isInputBlocked)
    }

    func testGrokToolBatchWaitsForAllOutputsBeforeOneContinuation() {
        var tracker = GrokToolBatchTracker()
        tracker.registerCall("call-a")
        tracker.registerCall("call-b")

        XCTAssertFalse(tracker.markResponseFinished())
        XCTAssertFalse(tracker.finishCall("call-a") ?? true)
        XCTAssertTrue(tracker.finishCall("call-b") == true)
        XCTAssertNil(tracker.finishCall("call-b"))

        tracker.reset()
        tracker.registerCall("call-single")
        XCTAssertTrue(tracker.finishCall("call-single") == false)
        XCTAssertTrue(tracker.markResponseFinished())
        XCTAssertFalse(tracker.markResponseFinished())
    }

    func testGrokVoiceStopIsIdempotentBeforeControllerRelease() {
        do {
            let controller = GrokRealtimeVoiceController(
                model: "grok-voice-latest",
                voice: "eve",
                toolHandler: { _, _, completion in completion(["ok": true]) }
            )
            controller.stop()
            controller.stop()
            XCTAssertFalse(controller.isActive)
        }
    }

    func testSessionStoreRejectsUnsupportedSchemaAndQueryFailure() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let unsupportedURL = root.appendingPathComponent("unsupported.db")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(unsupportedURL.path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, "PRAGMA user_version = 999;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        let unsupportedBytesBefore = try Data(contentsOf: unsupportedURL)
        let unsupported = SessionStore(databaseURL: unsupportedURL)
        XCTAssertFalse(unsupported.isOperational)
        XCTAssertEqual(unsupported.initializationError, .migration)
        XCTAssertEqual(try Data(contentsOf: unsupportedURL), unsupportedBytesBefore)

        let damagedURL = root.appendingPathComponent("damaged.db")
        let damaged = SessionStore(databaseURL: damagedURL)
        XCTAssertTrue(damaged.isOperational)
        var damagedDatabase: OpaquePointer?
        XCTAssertEqual(sqlite3_open(damagedURL.path, &damagedDatabase), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(damagedDatabase, "DROP TABLE windows;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(damagedDatabase)

        XCTAssertTrue(damaged.loadWindows().isEmpty)
        XCTAssertFalse(damaged.isOperational)
        XCTAssertFalse(damaged.saveLayout(windows: [], browsers: []))
    }

    func testCurrentSchemaMissingActiveTablesOrColumnsFailsClosed() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let activeTables = ["windows", "projects", "meta", "browser_cards", "peer_messages", "peer_memory"]
        for (index, table) in activeTables.enumerated() {
            let databaseURL = root.appendingPathComponent("missing-\(index).db")
            do {
                let store = SessionStore(databaseURL: databaseURL)
                XCTAssertTrue(store.isOperational)
            }

            var database: OpaquePointer?
            XCTAssertEqual(sqlite3_open(databaseURL.path, &database), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(database, "DROP TABLE \(table); PRAGMA user_version = 12;", nil, nil, nil), SQLITE_OK)
            sqlite3_close(database)
            let malformedBytes = try Data(contentsOf: databaseURL)

            let rejected = SessionStore(databaseURL: databaseURL)
            XCTAssertFalse(rejected.isOperational, table)
            XCTAssertEqual(rejected.initializationError, .migration, table)
            XCTAssertEqual(try Data(contentsOf: databaseURL), malformedBytes, table)
        }

        let missingColumnURL = root.appendingPathComponent("missing-column.db")
        do {
            let store = SessionStore(databaseURL: missingColumnURL)
            XCTAssertTrue(store.isOperational)
        }
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(missingColumnURL.path, &database), SQLITE_OK)
        let replacementWindows = """
            ALTER TABLE windows RENAME TO windows_backup;
            CREATE TABLE windows (
                sort_order INTEGER PRIMARY KEY,
                provider TEXT NOT NULL,
                name TEXT NOT NULL,
                x REAL NOT NULL,
                y REAL NOT NULL,
                width REAL NOT NULL,
                height REAL NOT NULL,
                workspace TEXT,
                world_x REAL,
                world_y REAL,
                world_width REAL,
                id TEXT
            );
            DROP TABLE windows_backup;
            PRAGMA user_version = 12;
            """
        XCTAssertEqual(sqlite3_exec(database, replacementWindows, nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        let malformedColumnBytes = try Data(contentsOf: missingColumnURL)

        let rejectedColumn = SessionStore(databaseURL: missingColumnURL)
        XCTAssertFalse(rejectedColumn.isOperational)
        XCTAssertEqual(rejectedColumn.initializationError, .migration)
        XCTAssertEqual(try Data(contentsOf: missingColumnURL), malformedColumnBytes)
    }

    func testBridgeRequestReaderRejectsSymlinksAndOversizedFiles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let regular = root.appendingPathComponent("request.req.json")
        let payload = Data("{\"ok\":true}".utf8)
        try payload.write(to: regular)
        XCTAssertEqual(
            BridgeFilePermissions.readRestricted(
                regular,
                maximumBytes: BridgeProtocol.maximumRequestBytes
            ),
            payload
        )

        let consumed = root.appendingPathComponent("consumed.req.json")
        try payload.write(to: consumed)
        XCTAssertEqual(
            BridgeFilePermissions.readRestricted(
                consumed,
                maximumBytes: BridgeProtocol.maximumRequestBytes,
                unlinkAfterOpen: true
            ),
            payload
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: consumed.path))

        let oversized = root.appendingPathComponent("oversized.req.json")
        try Data(repeating: 0x41, count: 128).write(to: oversized)
        XCTAssertNil(BridgeFilePermissions.readRestricted(oversized, maximumBytes: 64))

        let outside = root.appendingPathComponent("outside.json")
        try Data("secret".utf8).write(to: outside)
        let link = root.appendingPathComponent("linked.req.json")
        XCTAssertEqual(symlink(outside.path, link.path), 0)
        XCTAssertNil(
            BridgeFilePermissions.readRestricted(
                link,
                maximumBytes: BridgeProtocol.maximumRequestBytes
            )
        )
    }

    func testBridgeRequestConsumeFailsClosedWhenUnlinkCannotComplete() throws {
        guard geteuid() != 0 else {
            throw XCTSkip("A root test process can unlink through a read-only directory.")
        }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let protectedDirectory = root.appendingPathComponent("protected", isDirectory: true)
        try FileManager.default.createDirectory(at: protectedDirectory, withIntermediateDirectories: true)
        let request = protectedDirectory.appendingPathComponent("request.req.json")
        try Data("{}".utf8).write(to: request)

        XCTAssertEqual(chmod(protectedDirectory.path, 0o500), 0)
        defer { _ = chmod(protectedDirectory.path, 0o700) }
        XCTAssertNil(
            BridgeFilePermissions.readRestricted(
                request,
                maximumBytes: BridgeProtocol.maximumRequestBytes,
                unlinkAfterOpen: true
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: request.path))
    }

    func testBridgeResponseEncoderBoundsPayloadBeforePublication() throws {
        let largeEntries: [[String: Any]] = Array(repeating: [
            "value": String(repeating: "x", count: 20_000)
        ], count: 64)
        XCTAssertNil(
            BridgeProtocol.boundedJSONData(
                largeEntries,
                maximumBytes: BridgeProtocol.maximumResponsePayloadBytes
            )
        )
        XCTAssertNotNil(
            BridgeProtocol.boundedJSONData(
                ["ok": true, "count": 2],
                maximumBytes: BridgeProtocol.maximumResponsePayloadBytes
            )
        )

        let oversizedJSON = "{\"value\":\"" +
            String(repeating: "x", count: BridgeProtocol.maximumResponsePayloadBytes) +
            "\"}"
        let response = BridgeProtocol.Response(
            requestID: "oversized",
            ok: true,
            errorCode: nil,
            message: nil,
            dataJSON: oversizedJSON
        )
        let encoded = BridgeProtocol.encodeResponse(response)
        XCTAssertLessThanOrEqual(encoded.count, BridgeProtocol.maximumResponseBytes)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["ok"] as? Bool, false)
        XCTAssertEqual(object["error"] as? String, BridgeProtocol.ErrorCode.unavailable.rawValue)
    }

    func testLegacyRetiredTablesRemainUntouchedDuringUpgrade() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("legacy.db")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &database), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(
                database,
                "CREATE TABLE runs (id TEXT PRIMARY KEY, payload TEXT); INSERT INTO runs VALUES ('legacy-1', 'historical');",
                nil,
                nil,
                nil
            ),
            SQLITE_OK
        )
        sqlite3_close(database)

        let store = SessionStore(databaseURL: databaseURL)
        XCTAssertTrue(store.isOperational)
        XCTAssertTrue(store.loadWindows().isEmpty)
        XCTAssertTrue(store.saveLayout(windows: [], browsers: []))

        var verify: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(databaseURL.path, &verify, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(verify) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(verify, "SELECT COUNT(*) FROM runs;", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 1)
    }

    func testCombinedLayoutRoundTripsAsOneSnapshot() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("layout.db")
        let store = SessionStore(databaseURL: databaseURL)
        let window = StoredWindow(
            providerID: "codex",
            name: "Chase",
            x: 10,
            y: 20,
            width: 600,
            height: 400,
            workspace: root.path,
            id: "agent-1"
        )
        let browser = StoredBrowser(
            id: "browser-1",
            url: "https://example.com",
            title: "Example",
            sourceName: "Chase",
            x: 30,
            y: 40,
            width: 700,
            height: 500
        )

        XCTAssertTrue(store.saveLayout(windows: [window], browsers: [browser]))
        let reopened = SessionStore(databaseURL: databaseURL)
        XCTAssertEqual(reopened.loadWindows().first?.id, "agent-1")
        XCTAssertEqual(reopened.loadBrowsers().first?.id, "browser-1")
    }

    func testWorkspaceLeaseRecoveryRemovesPrePublishRecordWithoutConfig() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = root.appendingPathComponent(".agents", isDirectory: true)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let configuration = agents.appendingPathComponent("mcp_config.json")
        let recovery = agents.appendingPathComponent(".paintade-mcp-lease.json")
        let managedData = Data(#"{"mcpServers":{"paintade":{"command":"/tmp/paintade-mcp"}}}"#.utf8)
        let record: [String: Any] = [
            "pid": Int32.max,
            "processStart": NSNull(),
            "configurationPath": configuration.standardizedFileURL.path,
            "managedDataBase64": managedData.base64EncodedString(),
            "originalDataBase64": NSNull(),
            "originalMode": NSNull(),
            "createdAgentsDirectory": false,
        ]
        try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]).write(to: recovery)
        chmod(recovery.path, 0o600)

        XCTAssertTrue(WorkspaceMCPConfiguration.recoverStaleLease(configurationURL: configuration, recoveryURL: recovery))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recovery.path))
    }

    func testBridgeRejectsSymlinkedArtifactDirectory() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let inbox = root.appendingPathComponent("inbox", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: inbox, withDestinationURL: outside)

        XCTAssertFalse(BridgeFilePermissions.ensureRestrictedDirectory(inbox))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    func testBridgeDoesNotStartWithSymlinkedInboxOrOutbox() throws {
        for child in ["inbox", "outbox"] {
            let root = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let outside = root.appendingPathComponent("outside-\(child)", isDirectory: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let sentinel = outside.appendingPathComponent("sentinel.txt")
            try Data("keep".utf8).write(to: sentinel)
            let linked = root.appendingPathComponent(child, isDirectory: true)
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)

            let server = BridgeServer(
                directory: root,
                userToken: String(repeating: "d", count: 64),
                resolveAuthority: { _ in .user },
                handler: { request, _ in
                    BridgeProtocol.Response(
                        requestID: request.id,
                        ok: true,
                        errorCode: nil,
                        message: nil,
                        dataJSON: nil
                    )
                }
            )
            XCTAssertFalse(server.start(), "symlinked \(child) must abort bridge startup")
            XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))
            server.stop()
        }
    }

    func testProjectPathRejectsSymlinkBoundariesAndUnsafeNames() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("projects", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        XCTAssertNotNil(try ProjectPathPolicy.candidateURL(forFolderName: "PaintADE Demo", in: base))
        for name in [".", "..", "", "/tmp/x", "folder/name", "folder\\name", "bad\u{0}"].map({ String($0) }) {
            XCTAssertThrowsError(try ProjectPathPolicy.candidateURL(forFolderName: name, in: base), "unsafe name: \(name)")
        }

        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let linkedCandidate = base.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedCandidate, withDestinationURL: outside)
        XCTAssertThrowsError(try ProjectPathPolicy.candidateURL(forFolderName: "linked", in: base))

        let linkedBase = root.appendingPathComponent("linked-base", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedBase, withDestinationURL: base)
        XCTAssertThrowsError(try ProjectPathPolicy.candidateURL(forFolderName: "safe", in: linkedBase))
    }

    func testImageArtifactManifestRejectsTraversalAndSymlinkFiles() throws {
        struct Record: Codable {
            let id: String
            let displayName: String
            let storedFilename: String
            let createdAt: Date
        }

        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let artifactDirectory = root.appendingPathComponent("image-artifacts", isDirectory: true)
        try FileManager.default.createDirectory(at: artifactDirectory, withIntermediateDirectories: true)
        let good = artifactDirectory.appendingPathComponent("good.png")
        try Data([0, 1, 2]).write(to: good)
        let outside = root.appendingPathComponent("outside.png")
        try Data([3, 4, 5]).write(to: outside)
        let linked = artifactDirectory.appendingPathComponent("linked.png")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)
        let oversized = artifactDirectory.appendingPathComponent("oversized.png")
        XCTAssertTrue(FileManager.default.createFile(atPath: oversized.path, contents: nil))
        let oversizedHandle = try FileHandle(forWritingTo: oversized)
        try oversizedHandle.truncate(atOffset: 26 * 1024 * 1024)
        try oversizedHandle.close()

        let records = [
            Record(id: "good", displayName: "../../escape.png", storedFilename: "good.png", createdAt: Date()),
            Record(id: "traversal", displayName: "traversal.png", storedFilename: "../outside.png", createdAt: Date()),
            Record(id: "symlink", displayName: "linked.png", storedFilename: "linked.png", createdAt: Date()),
            Record(id: "oversized", displayName: "oversized.png", storedFilename: "oversized.png", createdAt: Date()),
        ]
        try JSONEncoder().encode(records)
            .write(to: artifactDirectory.appendingPathComponent("manifest.json"))

        let store = PaintADEImageArtifactStore(directory: artifactDirectory)
        let artifact = try XCTUnwrap(store.artifacts.first)
        XCTAssertEqual(store.artifacts.count, 1)
        XCTAssertEqual(artifact.id, "good")
        XCTAssertFalse(artifact.displayName.contains(".."))
        XCTAssertEqual(store.artifact(id: "good"), artifact)
        XCTAssertNil(store.artifact(id: "missing"))

        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let workspaceLink = root.appendingPathComponent("workspace-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: workspaceLink, withDestinationURL: workspace)
        XCTAssertThrowsError(try store.materializedURL(for: artifact, workspace: workspaceLink.path))
        let materialized = try store.materializedURL(for: artifact, workspace: workspace.path)
        XCTAssertTrue(materialized.path.hasPrefix(workspace.path + "/assets/paintade-images/"))
        XCTAssertFalse(materialized.lastPathComponent.contains(".."))
        // Workspace materialization is a reference operation. The stored
        // Buddy artifact remains available for a later explicit Voice send;
        // manual terminal drops must not consume it.
        XCTAssertEqual(store.artifacts.count, 1)
        XCTAssertEqual(store.artifact(id: "good")?.storedURL, artifact.storedURL)
    }

    func testLocalPreviewNavigationStaysInsideWorkspaceAndKeepsMainDocumentHTMLOnly() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = root.appendingPathComponent("index.html")
        let asset = root.appendingPathComponent("image.png")
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).html")
        try Data("<html></html>".utf8).write(to: entry)
        try Data([0, 1, 2]).write(to: asset)
        try Data("<html>outside</html>".utf8).write(to: outside)
        let linked = root.appendingPathComponent("linked.html")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)
        defer { try? FileManager.default.removeItem(at: outside) }

        XCTAssertTrue(BrowserNavigation.isAllowedLocalPreviewDocumentURL(entry, within: root))
        XCTAssertTrue(BrowserNavigation.isAllowedLocalPreviewURL(asset, within: root))
        XCTAssertFalse(BrowserNavigation.isAllowedLocalPreviewDocumentURL(asset, within: root))
        XCTAssertFalse(BrowserNavigation.isAllowedLocalPreviewDocumentURL(outside, within: root))
        XCTAssertFalse(BrowserNavigation.isAllowedLocalPreviewDocumentURL(linked, within: root))
        XCTAssertTrue(BrowserNavigation.isLocalWebURL(URL(string: "http://127.0.0.1:5173/")!))
        XCTAssertTrue(BrowserNavigation.isLocalWebURL(URL(string: "http://localhost:3000/")!))
        XCTAssertFalse(BrowserNavigation.isLocalWebURL(URL(string: "https://example.com/")!))
    }

    func testGrokServerErrorIncludesProviderMessage() {
        let error = GrokRealtimeVoiceController.VoiceError.server("provider rejected request")
        XCTAssertTrue(error.localizedDescription.contains("provider rejected request"))
    }

    func testImageStageReportsManualInsertionFailure() {
        XCTAssertTrue(AppDelegate.imageStageSucceeded(afterManualInsertion: true))
        XCTAssertFalse(AppDelegate.imageStageSucceeded(afterManualInsertion: false))
    }

    func testOpenCodeCapabilityAcceptsStructuredStringOrArgvServerEntry() {
        let helper = URL(fileURLWithPath: "/tmp/paintade-mcp")
        let valid = Data(#"{"mcp":{"paintade":{"command":"/tmp/paintade-mcp",},},/* helper */}"#.utf8)
        let currentOpenCodeShape = Data(#"{"mcp":{"paintade":{"type":"local","command":["/tmp/paintade-mcp"],"enabled":true}}}"#.utf8)
        let commentOnly = Data(#"{"mcp":{}/* "paintade" { "command": "/tmp/paintade-mcp" } */}"#.utf8)
        XCTAssertTrue(OpenCodeMCPConfiguration.hasCompatiblePaintADEServer(data: valid, helper: helper))
        XCTAssertTrue(OpenCodeMCPConfiguration.hasCompatiblePaintADEServer(data: currentOpenCodeShape, helper: helper))
        XCTAssertFalse(OpenCodeMCPConfiguration.hasCompatiblePaintADEServer(data: commentOnly, helper: helper))
    }
}
