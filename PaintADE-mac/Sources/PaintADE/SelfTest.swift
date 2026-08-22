import AppKit
import Foundation
import Darwin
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
            body: "Please check the sources",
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
            "an agent cannot send a peer message to itself",
            PeerMessaging.isSelfSend(senderAgentID: "worker-id", senderName: "Worker", targetID: "worker-id", targetName: "Worker")
                && PeerMessaging.isSelfSend(senderAgentID: "worker-id", senderName: "Nemi", targetID: "other-id", targetName: "nemi")
                && !PeerMessaging.isSelfSend(senderAgentID: nil, senderName: "user", targetID: "worker-id", targetName: "Nemi")
        )
        check(
            "user and voice type the real task into the terminal",
            PeerMessaging.terminalDelivery(userOriginated: true) == .directBody
                && PeerMessaging.terminalText(for: message, delivery: .directBody) == message.body
                && PeerMessaging.terminalText(for: message, delivery: .inboxWake) == PeerMessaging.inboxWakeup
        )
        let userMessage = PeerMessage(
            id: "msg-user-selftest",
            senderAgentID: nil,
            senderName: "user",
            targetAgentID: "worker-id",
            targetName: "Worker",
            body: message.body,
            conversationID: nil,
            replyToID: nil,
            status: .queued,
            createdAt: created,
            deliveredAt: nil,
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )
        check(
            "user direct PTY write is delivery and consumes the inbox row",
            PeerMessageStatusMachine.afterUserDirectDelivery(userMessage, at: created)?.status == .delivered
                && PeerMessageStatusMachine.afterUserDirectDelivery(userMessage, at: created)?.inboxReadAt != nil
                && PeerMessageStatusMachine.afterUserDirectDelivery(message, at: created) == nil
        )
        var alreadyRead = message
        alreadyRead.status = .delivered
        alreadyRead.inboxReadAt = created.addingTimeInterval(1)
        check("late wake failure cannot regress a read peer", !PeerMessageStatusMachine.canApplyWakeFailure(to: alreadyRead) && PeerMessageStatusMachine.afterInboxPull(alreadyRead, at: created.addingTimeInterval(2)) == nil)
        check(
            "voice inbox is limited to active, unread, non-terminal peers",
            PeerMessaging.currentVoiceInbox(from: [message], activeAgentIDs: ["worker-id"]).map(\.id) == ["msg-selftest"]
        )
        check("peer data omits no addressing identity", PeerMessaging.messageData(message)["targetAgentID"] as? String == "worker-id")
        check(
            "voice metadata omits the durable peer body",
            PeerMessaging.voiceMessageMetadata(message)["body"] == nil
                && PeerMessaging.messageData(message)["body"] as? String == message.body
        )
        check(
            "confirmation phrases stay whole-utterance",
            SafetyGate.classifyConfirmation("I will do it tomorrow") == .unclear
                && SafetyGate.classifyConfirmation("yes, do it") == .yes
        )
        check(
            "Grok confirm tools cannot self-approve",
            GrokConfirmationGate.decisionFromTool(approved: true) == .ignore
                && GrokConfirmationGate.decisionFromSpokenUtterance("yes") == .approve
        )
        check(
            "Voice open stays idle unless the user assigned work",
            GrokRealtimeVoiceController.sessionInstructions.contains("idle card")
                && GrokRealtimeVoiceController.sessionInstructions.contains("Omit task")
                && !GrokRealtimeVoiceController.sessionInstructions.contains("start it with a peer message")
                && GrokRealtimeVoiceController.spawnAgentToolDescription.contains("Omit task")
        )
        check(
            "invented PaintADE bootstrap text is not a first task",
            PeerMessaging.shouldDropInventedStartupTask(PeerMessaging.inboxWakeup)
                && PeerMessaging.shouldDropInventedStartupTask("PaintADE peer workspace. Use paintade_inbox or paintade peer_inbox.")
                && !PeerMessaging.shouldDropInventedStartupTask("Review the README and summarize the setup steps.")
        )
        check(
            "local HTML previews cannot trampoline to the public web",
            BrowserNavigation.isLocalWebURL(URL(string: "http://127.0.0.1:4173/")!)
                && !BrowserNavigation.isLocalWebURL(URL(string: "https://example.com/")!)
        )

        print("\nSafety and privacy:")
        check(
            "post-rewrite dangerous text still requires confirmation",
            SafetyGate.requiresConfirmation(
                originalText: "Check the files",
                finalText: "rm -rf build",
                confirmationMode: "dangerous",
                bypassesConfirmations: false
            )
        )
        check(
            "normal diagnostic redaction hides content",
            !PaintADELog.redacted("synthetic-secret", diagnosticsEnabled: false).contains("synthetic-secret")
        )
        check(
            "Realtime same-text mutations use the rewrite-aware SafetyGate",
            SafetyGate.requiresConfirmationForUserMutation(
                text: "rm -rf build",
                confirmationMode: "dangerous",
                bypassesConfirmations: false
            ) == SafetyGate.requiresConfirmation(
                originalText: "rm -rf build",
                finalText: "rm -rf build",
                confirmationMode: "dangerous",
                bypassesConfirmations: false
            )
        )
        let confirmationCoordinator = ConfirmationCoordinator(ttl: 20)
        let confirmationNow = Date(timeIntervalSince1970: 1_700_000_000)
        let fusionHandle = confirmationCoordinator.arm(owner: .fusion, now: confirmationNow)
        check(
            "confirmation slot is shared across Fusion and Grok",
            fusionHandle != nil && confirmationCoordinator.arm(owner: .grok, now: confirmationNow) == nil
        )
        check(
            "confirmation clear releases the shared slot",
            confirmationCoordinator.clear(fusionHandle) && !confirmationCoordinator.hasPending
        )
        var confirmationExpired = false
        _ = confirmationCoordinator.arm(owner: .grok, now: confirmationNow, onExpired: { confirmationExpired = true })
        check(
            "confirmation expiry releases the shared slot",
            confirmationCoordinator.expire(at: confirmationNow.addingTimeInterval(20))
                && confirmationExpired
                && !confirmationCoordinator.hasPending
        )
        check(
            "voice close falls back to the focused or sole open agent",
            GrokVoiceCloseTarget.resolve(
                requestedName: "it",
                focusedName: "Rumi",
                openNames: ["Rumi", "Keno"]
            ) == "Rumi"
                && GrokVoiceCloseTarget.resolve(
                    requestedName: nil,
                    focusedName: nil,
                    openNames: ["Solo"]
                ) == "Solo"
                && GrokVoiceCloseTarget.resolve(
                    requestedName: "it",
                    focusedName: nil,
                    openNames: ["Rumi", "Keno"]
                ) == nil
        )
        let browserCandidates = [
            GrokVoiceBrowserCloseTarget.Candidate(id: "b1", title: "Docs"),
            GrokVoiceBrowserCloseTarget.Candidate(id: "b2", title: "API"),
        ]
        check(
            "voice browser close prefers stable id and sole open card",
            GrokVoiceBrowserCloseTarget.resolve(
                requestedReference: "b2",
                focusedID: "b1",
                open: browserCandidates
            ) == "b2"
                && GrokVoiceBrowserCloseTarget.resolve(
                    requestedReference: nil,
                    focusedID: nil,
                    open: [GrokVoiceBrowserCloseTarget.Candidate(id: "only", title: "Only")]
                ) == "only"
        )

        print("\nWorkspace persistence:")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-" + UUID().uuidString, isDirectory: true)
        let dbURL = root.appendingPathComponent("sessions.db")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let projectBase = root.appendingPathComponent("PaintADE-Projekte", isDirectory: true)
            try FileManager.default.createDirectory(at: projectBase, withIntermediateDirectories: true)
            let rejectedProjectNames = [".", "..", "/tmp/x", "..\\escape", "bad\u{0001}name"]
            check("project path rejects traversal and control names", rejectedProjectNames.allSatisfy {
                (try? ProjectPathPolicy.normalizedFolderName($0)) == nil
            })
            let safeNames = ["PaintADE Demo", "Outer Ideas", "release-candidate"]
            check("project path keeps normal names", safeNames.allSatisfy {
                (try? ProjectPathPolicy.normalizedFolderName($0)) != nil
            })
            let safeProjectURL = try ProjectPathPolicy.candidateURL(forFolderName: "PaintADE Demo", in: projectBase)
            try FileManager.default.createDirectory(at: safeProjectURL, withIntermediateDirectories: false)
            let resolvedSafeProjectURL = safeProjectURL.resolvingSymlinksInPath().standardizedFileURL
            let resolvedProjectBase = projectBase.resolvingSymlinksInPath().standardizedFileURL
            check("project path stays below its base", ProjectPathPolicy.isStrictDescendant(resolvedSafeProjectURL, of: resolvedProjectBase))
            check("project path rejects an outside candidate", (try? ProjectPathPolicy.candidateURL(forFolderName: "..", in: projectBase)) == nil)

            let store = SessionStore(databaseURL: dbURL)
            check("session store initializes transactionally", store.isOperational && store.initializationError == nil)
            check("peer message saves", store.savePeerMessage(message))
            check("peer message round-trips", store.loadPeerMessage(id: message.id) == message)
            check("peer message inbox pull precedes completion", (try? store.pullPeerInbox(targetAgentID: "worker-id", limit: 20).count) == 1)
            check("peer message status updates", store.updatePeerMessage(id: message.id, status: .complete, completedAt: created.addingTimeInterval(2), expectedStatus: .delivered))
            check("updated peer message is terminal", store.loadPeerMessage(id: message.id)?.status == .complete)
            check("status CAS refuses terminal regression", !store.updatePeerMessage(id: message.id, status: .queued, expectedStatus: .complete))
            let wakeMessage = PeerMessage(
                id: "msg-wake-selftest",
                senderAgentID: "sender-id",
                senderName: "Lead",
                targetAgentID: "worker-id",
                targetName: "Worker",
                body: "Wake test",
                conversationID: nil,
                replyToID: nil,
                status: .queued,
                createdAt: created.addingTimeInterval(3),
                deliveredAt: nil,
                inboxReadAt: nil,
                completedAt: nil,
                error: nil
            )
            check("peer inbox pull marks a complete batch atomically", store.savePeerMessage(wakeMessage) && (try? store.pullPeerInbox(targetAgentID: "worker-id", limit: 20).count) == 1)
            let lateWakeUpdate = store.updatePeerMessage(
                id: wakeMessage.id,
                status: .queued,
                error: PeerMessageStatusMachine.wakeFailureMessage,
                expectedStatus: .queued,
                requireUnread: true
            )
            check("late wake CAS leaves delivered state intact", !lateWakeUpdate && store.loadPeerMessage(id: wakeMessage.id)?.status == .delivered && store.loadPeerMessage(id: wakeMessage.id)?.inboxReadAt != nil)
            var conflictingRetry = wakeMessage
            conflictingRetry.status = .failed
            check("peer message retry cannot replace durable history", !store.savePeerMessage(conflictingRetry) && store.loadPeerMessage(id: wakeMessage.id)?.status == .delivered)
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
            var progress = WorkspaceProgressDocument.decode(#"{"open":["Inspect README"],"done":["Start"]}"#)
            var progressList = progress.list(for: WorkspaceDesk.defaultPageID)
            check("progress accepts the agent open/done memory shape", progressList.openCount == 1 && progressList.doneCount == 1)
            check("progress toggle stays on the same reserved memory key", progressList.toggle(progressList.items[0].id) && WorkspaceDesk.isReservedKey(WorkspaceDesk.progressKey))
            progress.setList(progressList, for: "proj-1")
            check("progress pages stay isolated per project", progress.list(for: "proj-1").items.count == 2 && progress.list(for: "other").items.isEmpty)
            check("sticky note raw text lives in reserved shared memory", WorkspaceStickyDocument.decode("Remember the preview").text(for: WorkspaceDesk.defaultPageID) == "Remember the preview")
            check("memory delete is a store operation, not an MCP change", store.deletePeerMemory(id: memory.id) && store.loadPeerMemory(id: memory.id) == nil)
            check("user and voice still type the real task into the terminal", PeerMessaging.terminalDelivery(userOriginated: true) == .directBody)
            let window = StoredWindow(providerID: "claude", name: "Worker", x: 1, y: 2, width: 640, height: 400, workspace: root.path, id: "worker-id")
            let otherProjectWindow = StoredWindow(providerID: "codex", name: "Other", x: 5, y: 6, width: 640, height: 400, workspace: root.appendingPathComponent("other-project").path, id: "other-id")
            check("window layout save returns success", store.saveWindows([window, otherProjectWindow]))
            let storedWindows = store.loadWindows()
            check("agent window layout round-trips", storedWindows.count == 2 && storedWindows.first?.id == "worker-id")
            check("project workspaces remain separate in persistence", storedWindows.last?.workspace?.hasSuffix("other-project") == true)
            let browser = StoredBrowser(id: "browser-selftest", url: "https://example.com", title: "Example", sourceName: "Worker", x: 3, y: 4, width: 700, height: 500)
            check("browser layout save returns success", store.saveBrowsers([browser]))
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
            let blockedDatabaseURL = root.appendingPathComponent("blocked-database", isDirectory: true)
            try FileManager.default.createDirectory(at: blockedDatabaseURL, withIntermediateDirectories: false)
            let blockedStore = SessionStore(databaseURL: blockedDatabaseURL)
            check("invalid database path fails closed", !blockedStore.isOperational && blockedStore.initializationError == .unavailable && !blockedStore.saveWindows([]) && !blockedStore.saveBrowsers([]))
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

        print("\nExternal runtime boundaries:")
        let runtimeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-runtime-selftest-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)
            let firstLock = BridgeInstanceLock(url: runtimeRoot.appendingPathComponent("instance.lock"))
            let secondLock = BridgeInstanceLock(url: runtimeRoot.appendingPathComponent("instance.lock"))
            check("bridge lock admits one live owner", firstLock.acquire() && !secondLock.acquire())
            firstLock.release()
            check("bridge lock is reusable after release", secondLock.acquire())
            secondLock.release()
            check("bridge artifacts have bounded retention", BridgeServer.artifactRetention >= 60 && BridgeServer.artifactRetention <= 300)
            check(
                "provider capability matrix includes native Qwen and fallback",
                ProviderDelivery.capability(providerID: "qwen", workspace: runtimeRoot.path, helperAvailable: true, cliFallbackAvailable: true, nativeConfigured: true) == .nativeMCP
                    && ProviderDelivery.capability(providerID: "qwen", workspace: nil, helperAvailable: true, cliFallbackAvailable: true) == .cliFallback
                    && ProviderDelivery.capability(providerID: "grok", workspace: nil, helperAvailable: false, cliFallbackAvailable: false) == .unavailable
            )
            var audioBuffer = GrokAudioSendBuffer(capacity: 1)
            _ = audioBuffer.enqueue("first")
            let dropped = audioBuffer.enqueue("latest")
            check("Grok audio backpressure keeps one latest frame", dropped && audioBuffer.frames == ["latest"] && audioBuffer.droppedFrames == 1)
            var outputGate = GrokVoiceOutputGate()
            outputGate.assistantOutputStarted()
            let blocksAssistantEcho = outputGate.isInputBlocked
            outputGate.assistantOutputFinished()
            check("Grok output gate blocks assistant echo", blocksAssistantEcho && !outputGate.isInputBlocked)
            var toolBatch = GrokToolBatchTracker()
            toolBatch.registerCall("call-a")
            toolBatch.registerCall("call-b")
            let waitsForAllToolOutputs = !toolBatch.markResponseFinished()
                && (toolBatch.finishCall("call-a") == false)
                && (toolBatch.finishCall("call-b") == true)
                && toolBatch.finishCall("call-b") == nil
            check("Grok tool outputs share one continuation", waitsForAllToolOutputs)
            do {
                let controller = GrokRealtimeVoiceController(
                    model: "grok-voice-latest",
                    voice: "eve",
                    toolHandler: { _, _, completion in completion(["ok": true]) }
                )
                controller.stop()
                controller.stop()
                check("Grok Voice stop is idempotent", !controller.isActive)
            }
            let currentPID = Int32(ProcessInfo.processInfo.processIdentifier)
            if let start = ProcessTreeTermination.startTime(for: currentPID) {
                check("PTY process identity matches the live root", ProcessTreeTermination.isCurrent(pid: currentPID, expectedStart: start))
                check("PTY process identity rejects a reused PID", !ProcessTreeTermination.isCurrent(pid: currentPID, expectedStart: "not-current"))
            } else {
                check("PTY process identity is available", false)
            }
            check("provider launch timeout is bounded", AgentTerminalView.providerLaunchTimeout >= 10 && AgentTerminalView.providerLaunchTimeout <= 60)
        } catch {
            check("runtime boundary fixtures can be created", false)
        }
        try? FileManager.default.removeItem(at: runtimeRoot)

        print("\nBoard compatibility:")
        check("Board stays explicit and independent from peer delivery", BoardProviders.isBoardCapable("qwen") && ProviderDelivery.supportsPeerMCP("qwen"))
        check("MCP provider matrix contains the supported peer clients", ProviderDelivery.mcpProviderIDs.contains("claude") && ProviderDelivery.mcpProviderIDs.contains("codex"))
        let assignment = BoardFormatting.assignmentEnvelope(assignmentId: "t_abc123", taskText: "Check the sources")
        check("Board assignment keeps its explicit result command", assignment.contains("paintade result done t_abc123") && !assignment.contains("\n"))
        check("Board status labels are English", BoardFormatting.statusLabel(.done) == "complete" && BoardFormatting.statusLabel(.failed) == "failed")

        print("\nInput and layout:")
        check("terminal input submits with carriage return", TerminalInput.submitting("fertig") == "fertig\r" && TerminalInput.submitting("fertig\r") == "fertig\r")
        let feedbackCenter = CommandFeedbackCenter()
        let feedbackChannel = feedbackCenter.begin(input: "Send to Worker", source: .typed)
        feedbackChannel.commandComplete("Peer message to Worker queued")
        feedbackChannel.respond("Peer message to Worker queued")
        check("command feedback completes ordinary typed replies", feedbackCenter.entries.first?.state == .completed)
        let confirmationChannel = feedbackCenter.begin(input: "Send to Worker", source: .voice, displaySource: "FUSION VOICE")
        confirmationChannel.commandAwaitingConfirmation("Should I send it?", targetName: "Worker")
        confirmationChannel.respond("Should I send it?")
        check("command feedback keeps confirmation visible", feedbackCenter.entries.first?.state == .awaitingConfirmation && feedbackCenter.entries.first?.targetName == "Worker")
        confirmationChannel.commandState(.expired, detail: "Confirmation expired", targetName: nil)
        check("command feedback exposes expired confirmations", feedbackCenter.entries.first?.state == .expired)
        let feedbackPeerChannel = feedbackCenter.begin(input: "Please check", source: .typed)
        let feedbackPeer = PeerMessage(
            id: "feedback-peer",
            senderAgentID: nil,
            senderName: "User",
            targetAgentID: "worker-id",
            targetName: "Worker",
            body: "Please check",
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
        check("command feedback keeps command text session-only", feedbackCenter.entries.first?.input == "Please check")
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
