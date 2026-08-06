import AppKit
import Foundation
import SQLite3

/// Small, current-contract regression suite. The test intentionally exercises
/// Peer/MCP, Board compatibility, bridge authority, and workspace persistence;
/// the removed Claim/Heavy-Run model has no test surface to keep alive.
enum SelfTest {
    static func run() -> Int32 {
        var passed = 0
        var failed = 0

        func check(_ name: String, _ condition: @autoclosure () -> Bool) {
            if condition() {
                passed += 1
                print("  PASS  " + name)
            } else {
                failed += 1
                print("  FAIL  " + name)
            }
        }

        print("Storage and navigation:")
        check(
            "explicit app-support root stays isolated",
            PaintADEPaths.resolvedRoot(environment: ["PAINTADE_APP_SUPPORT_DIR": "/tmp/paintade-selftest-root"]).path == "/tmp/paintade-selftest-root"
        )
        check("browser keeps explicit HTTPS URLs", BrowserNavigation.resolve("https://example.com/research") == URL(string: "https://example.com/research"))
        check("browser rejects local-file URLs", BrowserNavigation.resolve("file:///etc/passwd") == nil)
        check("plain browser text becomes a search", BrowserNavigation.resolve("swift appkit canvas")?.host == "www.google.com")

        print("\nPeer protocol:")
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let message = PeerMessage(
            id: "msg-selftest",
            senderAgentID: "sender-id",
            senderName: "Lead",
            targetAgentID: "worker-id",
            targetName: "Worker",
            body: "Bitte die Quellen prüfen",
            conversationID: "conversation-1",
            replyToID: nil,
            status: .queued,
            createdAt: created,
            deliveredAt: nil,
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )
        check("peer lifecycle permits delivery and completion", PeerMessageStatus.allowsTransition(from: .delivered, to: .processing) && PeerMessageStatus.allowsTransition(from: .processing, to: .complete))
        check("peer lifecycle keeps terminal messages closed", !PeerMessageStatus.allowsTransition(from: .complete, to: .processing))
        check("peer inbox wakeup contains only the inbox pointer", PeerMessaging.inboxWakeup.contains("paintade_inbox") && !PeerMessaging.inboxWakeup.contains(message.body))
        check(
            "voice inbox is limited to active, unread, non-terminal peers",
            PeerMessaging.currentVoiceInbox(from: [message], activeAgentIDs: ["worker-id"]).map(\.id) == ["msg-selftest"]
        )
        check("peer data omits no addressing identity", PeerMessaging.messageData(message)["targetAgentID"] as? String == "worker-id")

        print("\nWorkspace persistence:")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-" + UUID().uuidString, isDirectory: true)
        let dbURL = root.appendingPathComponent("sessions.db")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let store = SessionStore(databaseURL: dbURL)
            check("peer message saves", store.savePeerMessage(message))
            check("peer message round-trips", store.loadPeerMessage(id: message.id) == message)
            check("peer message status updates", store.updatePeerMessage(id: message.id, status: .complete, completedAt: created.addingTimeInterval(2)))
            check("updated peer message is terminal", store.loadPeerMessage(id: message.id)?.status == .complete)
            let memory = PeerMemoryEntry(
                id: "memory-selftest",
                scope: .shared,
                scopeID: "workspace",
                key: "build-note",
                value: "Peer-first",
                authorAgentID: "sender-id",
                authorName: "Lead",
                createdAt: created,
                updatedAt: created
            )
            check("peer memory saves and searches", store.savePeerMemory(memory) && store.loadPeerMemory(query: "Peer-first").first?.key == "build-note")
            let window = StoredWindow(providerID: "claude", name: "Worker", x: 1, y: 2, width: 640, height: 400, workspace: root.path, id: "worker-id")
            let otherProjectWindow = StoredWindow(providerID: "codex", name: "Other", x: 5, y: 6, width: 640, height: 400, workspace: root.appendingPathComponent("other-project").path, id: "other-id")
            store.saveWindows([window, otherProjectWindow])
            let storedWindows = store.loadWindows()
            check("agent window layout round-trips", storedWindows.count == 2 && storedWindows.first?.id == "worker-id")
            check("project workspaces remain separate in persistence", storedWindows.last?.workspace?.hasSuffix("other-project") == true)
            let browser = StoredBrowser(id: "browser-selftest", url: "https://example.com", title: "Example", sourceName: "Worker", x: 3, y: 4, width: 700, height: 500)
            store.saveBrowsers([browser])
            check("browser metadata round-trips without task/run affinity", store.loadBrowsers().first?.sourceName == "Worker")
            let retiredTables = Set(["task_activity", "runs", "run_events", "run_decisions", "research_releases"])
            var schemaDatabase: OpaquePointer?
            var presentRetiredTables = Set<String>()
            if sqlite3_open_v2(dbURL.path, &schemaDatabase, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
               let schemaDatabase {
                var statement: OpaquePointer?
                if sqlite3_prepare_v2(schemaDatabase, "SELECT name FROM sqlite_master WHERE type = 'table';", -1, &statement, nil) == SQLITE_OK {
                    while sqlite3_step(statement) == SQLITE_ROW {
                        if let rawName = sqlite3_column_text(statement, 0) {
                            let name = String(cString: rawName)
                            if retiredTables.contains(name) { presentRetiredTables.insert(name) }
                        }
                    }
                }
                sqlite3_finalize(statement)
                sqlite3_close(schemaDatabase)
            }
            check("fresh schema omits retired Claim/Run tables", presentRetiredTables.isEmpty)
        } catch {
            check("temporary workspace database can be created", false)
        }
        try? FileManager.default.removeItem(at: root)

        print("\nBridge authority and protocol:")
        let userToken = String(repeating: "a", count: 64)
        let request = BridgeProtocol.Request(id: "req-1", token: userToken, agentID: nil, cmd: "peer_inbox", args: ["limit": "5"], wantsJSON: true)
        let decoded = BridgeProtocol.decodeRequest(BridgeProtocol.encodeRequest(request))
        check("current peer bridge request round-trips", decoded == request)
        check("peer command is accepted", BridgeProtocol.validate(request, expectedToken: userToken) == nil)
        check("old claim/run commands are not accepted", ["task", "tasks", "next_task", "report_task", "get_run", "claim"].allSatisfy { BridgeProtocol.Command(rawValue: $0) == nil })
        check("request ids reject path separators", BridgeProtocol.decodeRequest(Data(#"{"v":1,"id":"../x","token":"t","cmd":"agents"}"#.utf8)) == nil)
        let registry = BridgeAgentRegistry()
        let agentToken = registry.register(agentID: "agent-1", name: "Worker", isOrchestrator: false)
        check("agent identity is registry-derived", registry.resolve(token: agentToken)?.agentID == "agent-1")
        check("raw agent token is not stored as a registry key", registry.storedValuesExcludeRawToken(agentToken))
        check("invalid authority is refused", BridgeAuthorityResolver.resolve(token: "bad", userToken: userToken, registry: registry) == .none)
        check("user authority resolves by capability", BridgeAuthorityResolver.resolve(token: userToken, userToken: userToken, registry: registry) == .user)

        print("\nBoard compatibility:")
        check("Board stays explicit and independent from peer delivery", BoardProviders.isBoardCapable("qwen") && !ProviderDelivery.supportsPeerMCP("qwen"))
        check("MCP provider matrix contains the supported peer clients", ProviderDelivery.mcpProviderIDs.contains("claude") && ProviderDelivery.mcpProviderIDs.contains("codex"))
        let assignment = BoardFormatting.assignmentEnvelope(assignmentId: "t_abc123", taskText: "Quellen prüfen")
        check("Board assignment keeps its explicit result command", assignment.contains("paintade result done t_abc123") && !assignment.contains("\n"))
        check("Board status labels remain German", BoardFormatting.statusGerman(.done) == "erledigt" && BoardFormatting.statusGerman(.failed) == "fehlgeschlagen")

        print("\nInput and layout:")
        check("terminal input submits with carriage return", TerminalInput.submitting("fertig") == "fertig\r" && TerminalInput.submitting("fertig\r") == "fertig\r")
        let feedbackCenter = CommandFeedbackCenter()
        let feedbackChannel = feedbackCenter.begin(input: "Sende an Worker", source: .typed)
        feedbackChannel.respond("Peer-Nachricht an Worker eingereiht")
        check("command feedback completes ordinary typed replies", feedbackCenter.entries.first?.state == .completed)
        let feedbackPeerChannel = feedbackCenter.begin(input: "Bitte prüfen", source: .typed)
        let feedbackPeer = PeerMessage(
            id: "feedback-peer",
            senderAgentID: nil,
            senderName: "Du",
            targetAgentID: "worker-id",
            targetName: "Worker",
            body: "Bitte prüfen",
            conversationID: nil,
            replyToID: nil,
            status: .queued,
            createdAt: created,
            deliveredAt: nil,
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )
        feedbackPeerChannel.peerMessageCreated(feedbackPeer)
        check("command feedback tracks peer queue state", feedbackCenter.entries.first?.state == .queued && feedbackCenter.entries.first?.peerMessageID == "feedback-peer")
        check("command feedback keeps command text session-only", feedbackCenter.entries.first?.input == "Bitte prüfen")
        check("process-tree traversal is child-first data independent", ProcessTreeTermination.descendantPIDs(of: 1, processes: [(pid: 2, parentPID: 1), (pid: 3, parentPID: 2), (pid: 4, parentPID: 9)]) == [2, 3])
        let canvas = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let frames = WindowLayout.frames(agentCount: 2, browserCount: 1, canvas: canvas)
        check("mixed canvas layout allocates all card slots", frames.count == 3 && frames.allSatisfy(canvas.contains))
        check("focus layout keeps the primary card dominant", FocusLayout.frames(count: 3, canvas: canvas).first?.width ?? 0 > FocusLayout.frames(count: 3, canvas: canvas)[1].width)
        check("project scope keeps matching cards visible", ProjectWindowScope.isVisible(workspace: "/tmp/project-a", currentProjectPath: "/tmp/project-a"))
        check("project scope hides cards from another project", !ProjectWindowScope.isVisible(workspace: "/tmp/project-a", currentProjectPath: "/tmp/project-b"))
        check("project scope hides cards without a project workspace", !ProjectWindowScope.isVisible(workspace: nil, currentProjectPath: "/tmp/project-b"))

        print("\nSelftest: " + String(passed) + " passed, " + String(failed) + " failed")
        return failed == 0 ? 0 : 1
    }
}
