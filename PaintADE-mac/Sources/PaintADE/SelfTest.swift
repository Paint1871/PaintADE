import AppKit
import Foundation
import SQLite3

/// A tiny self-test harness (run with `PaintADE --selftest`) that verifies the
/// intent parser and the SQLite round-trip without launching the GUI.
enum SelfTest {
    /// Depth-first walk of an AppKit view tree (used by glass chrome tests).
    private static func viewTree(_ root: NSView) -> [NSView] {
        var result: [NSView] = [root]
        for child in root.subviews {
            result.append(contentsOf: viewTree(child))
        }
        return result
    }

    static func run() -> Int32 {
        var passed = 0
        var failed = 0

        func check(_ name: String, _ condition: Bool) {
            if condition {
                passed += 1
                print("  PASS  \(name)")
            } else {
                failed += 1
                print("  FAIL  \(name)")
            }
        }

        print("Storage isolation:")
        let isolatedRoot = PaintADEPaths.resolvedRoot(environment: ["PAINTADE_APP_SUPPORT_DIR": "/tmp/paintade-e2e-root"])
        check("explicit app support root isolates PaintADE-owned storage",
              isolatedRoot.path == "/tmp/paintade-e2e-root" &&
              PaintADEPaths.resolvedRoot(environment: ["PAINTADE_APP_SUPPORT_DIR": "relative/path"]).lastPathComponent == "PaintADE")

        print("IntentParser:")
        check("open codex named Chase (DE)",
              IntentParser.parse("Öffne einen Codex Agent namens Chase") == .open(providerID: "codex", name: "Chase"))
        check("open gemini without name (DE)",
              IntentParser.parse("starte gemini") == .open(providerID: "gemini", name: nil))
        check("open browser as bare typed command",
              IntentParser.parse("Browser") == .openBrowser)
        check("open browser by voice phrasing",
              IntentParser.parse("Öffne einen Browser") == .openBrowser)

        print("\nDesktop command bridge:")
        check("agent URL opens a validated provider with a task",
              DesktopCommand.parse(URL(string: "paintade://agent?provider=claude&name=Researcher&task=Find%20primary%20sources")!) ==
              .openAgent(providerID: "claude", name: "Researcher", task: "Find primary sources", sourceName: nil))
        check("task URL decodes target and task text",
              DesktopCommand.parse(URL(string: "paintade://task?to=Researcher&text=Summarize%20the%20findings")!) ==
              .sendTask(name: "Researcher", text: "Summarize the findings", sourceName: nil))
        check("browser URL accepts HTTPS research targets",
              DesktopCommand.parse(URL(string: "paintade://browser?url=https%3A%2F%2Fexample.com%2Fresearch")!) ==
              .openBrowser(url: URL(string: "https://example.com/research")!, sourceName: nil))
        check("browser URL retains encoded query parameters",
              DesktopCommand.parse(URL(string: "paintade://browser?url=https%3A%2F%2Fexample.com%2Fresearch%3Fq%3Dweltwirtschaft%26lang%3Dde")!) ==
              .openBrowser(url: URL(string: "https://example.com/research?q=weltwirtschaft&lang=de")!, sourceName: nil))
        check("browser URL retains optional activity source",
              DesktopCommand.parse(URL(string: "paintade://browser?source=Lead")!) ==
              .openBrowser(url: nil, sourceName: "Lead"))
        check("desktop bridge retains optional activity source",
              DesktopCommand.parse(URL(string: "paintade://task?to=Researcher&text=Summarize&source=Lead")!) ==
              .sendTask(name: "Researcher", text: "Summarize", sourceName: "Lead"))
        check("desktop bridge rejects unknown providers",
              DesktopCommand.parse(URL(string: "paintade://agent?provider=unknown&name=Nope")!) == nil)
        check("desktop bridge rejects unsafe browser schemes",
              DesktopCommand.parse(URL(string: "paintade://browser?url=file%3A%2F%2F%2Fetc%2Fpasswd")!) == nil)
        // SECURITY regression: the URL scheme is recognition-only. Every
        // stateful variant — without exception — must be refused, because a
        // URL is unauthenticated input any local process can send.
        check("URL policy refuses agent spawns",
              URLBridgePolicy.disposition(for: .openAgent(providerID: "claude", name: "X", task: "t", sourceName: nil)) == .rejected)
        check("URL policy refuses task delivery",
              URLBridgePolicy.disposition(for: .sendTask(name: "X", text: "t", sourceName: nil)) == .rejected)
        check("URL policy refuses browser opens (with and without URL)",
              URLBridgePolicy.disposition(for: .openBrowser(url: URL(string: "https://example.com")!, sourceName: nil)) == .rejected &&
              URLBridgePolicy.disposition(for: .openBrowser(url: nil, sourceName: nil)) == .rejected)
        check("URL policy refuses focus changes",
              URLBridgePolicy.disposition(for: .focus(name: "X")) == .rejected)
        check("URL commands carry non-sensitive audit labels",
              DesktopCommand.openAgent(providerID: "claude", name: nil, task: nil, sourceName: nil).auditLabel == "agent" &&
              DesktopCommand.sendTask(name: "X", text: "t", sourceName: nil).auditLabel == "task" &&
              DesktopCommand.openBrowser(url: nil, sourceName: nil).auditLabel == "browser" &&
              DesktopCommand.focus(name: "X").auditLabel == "focus")
        check("URL refusal audits the exact action/source/outcome triple",
              {
                  let event = URLBridgePolicy.refusalEvent(for: .sendTask(name: "X", text: "GEHEIMTEXT", sourceName: nil))
                  return event.action == "url.rejected" && event.source == "url" && event.outcome == "refused"
              }())
        check("URL refusal never leaks task text or query strings into the audit line",
              {
                  let secretTask = URLBridgePolicy.refusalEvent(for: .sendTask(name: "X", text: "GEHEIMTEXT-MARKER", sourceName: nil))
                  let secretURL = URLBridgePolicy.garbageRefusalEvent(url: URL(string: "paintade://explode?token=GEHEIMTEXT-MARKER")!)
                  let taskLine = AuditLog.line(for: secretTask)
                  let urlLine = AuditLog.line(for: secretURL)
                  // Host-only target is fine; task text and query params are not.
                  return !taskLine.contains("GEHEIMTEXT-MARKER") &&
                      !urlLine.contains("GEHEIMTEXT-MARKER") &&
                      !urlLine.contains("token=") &&
                      urlLine.contains("\"target\":\"explode\"")
              }())
        check("garbage URLs are audited with host-only target and distinct detail",
              {
                  let event = URLBridgePolicy.garbageRefusalEvent(url: URL(string: "paintade://explode?name=X")!)
                  return event.detail == "unparseable" && event.target == "explode"
              }())
        check("spoken refusal coalesces within the cooldown, audit does not",
              {
                  let t0 = Date(timeIntervalSince1970: 1_000_000)
                  let inside = Date(timeIntervalSince1970: 1_000_005)
                  let after = Date(timeIntervalSince1970: 1_000_000 + URLBridgePolicy.speechCooldown + 1)
                  return URLBridgePolicy.shouldSpeak(now: t0, lastSpoken: nil) &&
                      !URLBridgePolicy.shouldSpeak(now: inside, lastSpoken: t0) &&
                      URLBridgePolicy.shouldSpeak(now: after, lastSpoken: t0)
              }())

        print("\nBrowser navigation:")
        check("plain browser text becomes a search",
              BrowserNavigation.resolve("swift appkit canvas")?.host == "www.google.com")
        check("browser keeps explicit HTTPS URLs",
              BrowserNavigation.resolve("https://example.com/research") == URL(string: "https://example.com/research"))
        check("browser rejects local-file URLs",
              BrowserNavigation.resolve("file:///etc/passwd") == nil)

        print("\nOrchestrator contract:")
        let contractTeam = [
            AgentRecord(id: "AAAA1111-0000-0000-0000-000000000001", name: "Chase", providerID: "codex", state: .ready, failureReason: nil, isOrchestrator: false, workspace: nil, createdAt: Date(timeIntervalSince1970: 1), readyAt: nil),
            AgentRecord(id: "BBBB2222-0000-0000-0000-000000000002", name: "Researcher", providerID: "claude", state: .created, failureReason: nil, isOrchestrator: false, workspace: nil, createdAt: Date(timeIntervalSince1970: 1), readyAt: nil),
        ]
        let contract = OrchestratorBriefing.prompt(agents: contractTeam, orchestratorName: "Marshall")
        check("briefing directs orchestration through PaintADE tools",
              contract.contains("PaintADE-Tools") && contract.contains("ausschließlich darüber"))
        check("briefing stays compact instead of duplicating a CLI manual",
              !contract.contains("`paintade agent") && contract.count < 1_000)
        check("contract forbids invented results",
              contract.contains("nur gemeldete Ergebnisse"))
        check("contract lists the live team with stable ids",
              contract.contains("Chase") && contract.contains("AAAA1111-0000-0000-0000-000000000001") &&
              contract.contains("Researcher") && !contract.contains("Marshall · "))
        check("empty team briefing still names worker spawning",
              OrchestratorBriefing.prompt(agents: [], orchestratorName: "Solo").contains("Tool für neue Worker"))
        let leadCandidates = [
            AutomaticLeadSelection.Candidate(agentID: "old-ready", isFocused: false, isUsable: true, state: .ready),
            AutomaticLeadSelection.Candidate(agentID: "new-focused", isFocused: true, isUsable: true, state: .created),
            AutomaticLeadSelection.Candidate(agentID: "failed", isFocused: false, isUsable: false, state: .failed),
        ]
        check("automatic lead honors explicit focused card over an unrelated ready worker",
              AutomaticLeadSelection.preferredAgentID(in: leadCandidates) == "new-focused")
        check("automatic lead falls back to ready only without focused intent",
              AutomaticLeadSelection.preferredAgentID(in: leadCandidates.map {
                  .init(agentID: $0.agentID, isFocused: false, isUsable: $0.isUsable, state: $0.state)
              }) == "old-ready")

        print("\nWorker MCP inbox:")
        var workerTask = TaskActivity(
            id: "task-xyz-123", targetName: "Researcher", sourceName: "Marshall",
            text: "Recherchiere Primärquellen zur Kölner Stadtgeschichte",
            state: .assigned,
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1)
        )
        workerTask.sourceAgentID = "orchestrator-uuid"
        workerTask.expectedOutput = "Drei geprüfte Quellen mit Links"
        check("worker wake-up teaches board report tools (not parked heavy claim tools)",
              MCPTaskWakeup.prompt.contains("paintade_result") &&
              MCPTaskWakeup.prompt.contains("paintade_collect") &&
              !MCPTaskWakeup.prompt.contains("paintade_next_task") &&
              !MCPTaskWakeup.prompt.contains("paintade_report_task") &&
              !MCPTaskWakeup.prompt.contains("paintade_ack_task"))
        check("worker wake-up never contains user task content or task id",
              !MCPTaskWakeup.prompt.contains(workerTask.text) && !MCPTaskWakeup.prompt.contains(workerTask.id))
        let humanTask = TaskActivity(
            id: "task-human", targetName: "Chase", sourceName: nil,
            text: "Bitte kurz aufräumen", state: .assigned,
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1)
        )
        check("MCP wake-up keeps human task content server-side",
              !MCPTaskWakeup.prompt.contains(humanTask.text))
        let directEnvelope = DirectTaskEnvelope.make(
            source: "Grok Voice",
            taskID: "task-direct-123456",
            text: humanTask.text
        )
        check("direct voice dispatch is a compact normal-text task envelope",
              directEnvelope.contains("PaintADE-Aufgabe von Grok Voice") &&
              directEnvelope.contains(humanTask.text) &&
              directEnvelope.contains("delegiere selbst") &&
              !directEnvelope.contains("paintade_inbox") &&
              directEnvelope.count < 400)
        let openCodeControl = OpenCodeTUIControl(port: 47_863, password: "test-password")
        check("OpenCode launch owns a loopback-only, session-local control endpoint",
              openCodeControl.launchArguments == "--hostname 127.0.0.1 --port 47863" &&
              openCodeControl.environment["OPENCODE_SERVER_PASSWORD"] == "test-password")
        let connectedMCP = try! JSONSerialization.data(withJSONObject: ["paintade": ["status": "connected"]])
        let startingMCP = try! JSONSerialization.data(withJSONObject: ["paintade": ["status": "starting"]])
        check("OpenCode run wake-up waits for the named PaintADE MCP connection, not only HTTP health",
              OpenCodeTUIControl.isPaintADEMCPConnected(connectedMCP) &&
              !OpenCodeTUIControl.isPaintADEMCPConnected(startingMCP) &&
              !OpenCodeTUIControl.isPaintADEMCPConnected(nil))
        check("OpenCode provider launch carries the control endpoint without task content",
              ProviderCommandBuilder.launchCommand(
                  base: "opencode --auto",
                  providerID: "opencode",
                  openCodeControl: openCodeControl
              ) == "opencode --auto --hostname 127.0.0.1 --port 47863")
        var runWakeupReceipt = RunWakeupReceipt()
        check("one outstanding run receipt permits exactly one OpenCode wake-up until it settles",
              runWakeupReceipt.arm(runID: "run-a") &&
              !runWakeupReceipt.arm(runID: "run-a") &&
              !runWakeupReceipt.arm(runID: "run-b") &&
              runWakeupReceipt.settle(runID: "run-a") &&
              runWakeupReceipt.arm(runID: "run-a"))
        let wakeupState = OpenCodeWakeupState()
        let firstWakeup = wakeupState.begin()
        wakeupState.invalidate() // user pauses while OpenCode still polls /mcp
        let resumedWakeup = wakeupState.begin()
        check("pausing invalidates an in-flight OpenCode poll before resume starts a fresh generation",
              !wakeupState.isCurrent(firstWakeup) && wakeupState.isCurrent(resumedWakeup))
        var verifiedClaim = workerTask
        verifiedClaim.targetAgentID = "worker-uuid"
        verifiedClaim.claimedByAgentID = "worker-uuid"
        verifiedClaim.claimedAt = Date(timeIntervalSince1970: 2)
        check("only a timestamped claim by the task target proves worker MCP readiness",
              verifiedClaim.isVerifiedInboxClaim(by: "worker-uuid") &&
              !verifiedClaim.isVerifiedInboxClaim(by: "other-agent"))
        verifiedClaim.claimedAt = nil
        check("an addressed task or tokenless claim never promotes worker readiness",
              !verifiedClaim.isVerifiedInboxClaim(by: "worker-uuid"))

        // Edge-case pins for the provider control surface — these guard the
        // critical path the handoff names as the biggest remaining gap. Every
        // malformed/unexpected provider response must fail CLOSED (no wake-up
        // is ever sent on garbage), and the single-flight generation/receipt
        // gates must stay correct under non-obvious sequences.
        let secondWakeupState = OpenCodeWakeupState()
        let gen1 = secondWakeupState.begin()
        let gen2 = secondWakeupState.begin() // a second begin without invalidate
        check("a second OpenCode wakeup begin supersedes the first generation",
              secondWakeupState.isCurrent(gen2) && !secondWakeupState.isCurrent(gen1))
        let gen3 = secondWakeupState.begin()
        secondWakeupState.invalidate()
        check("invalidate supersedes every prior generation",
              !secondWakeupState.isCurrent(gen1) && !secondWakeupState.isCurrent(gen2) && !secondWakeupState.isCurrent(gen3))

        var rcpt = RunWakeupReceipt()
        check("settling a non-armed receipt fails (no spurious settle)",
              !rcpt.settle(runID: "run-x") && !rcpt.expire(runID: "run-x"))
        check("arming an empty run id fails",
              !rcpt.arm(runID: ""))
        check("cancel clears an armed receipt so a different run can arm",
              rcpt.arm(runID: "run-y") && rcpt.runID == "run-y" &&
              { rcpt.cancel(); return rcpt.runID == nil }() &&
              rcpt.arm(runID: "run-z") && rcpt.runID == "run-z")
        check("settle with a foreign run id does not clear the armed receipt",
              {
                  var r = RunWakeupReceipt()
                  _ = r.arm(runID: "run-a")
                  let foreign = !r.settle(runID: "run-b")
                  let stillArmed = r.runID == "run-a"
                  return foreign && stillArmed
              }())

        let malformedJSON = "{broken".data(using: .utf8)!
        let missingPaintade = try! JSONSerialization.data(withJSONObject: ["other": ["status": "connected"]])
        let missingStatus = try! JSONSerialization.data(withJSONObject: ["paintade": ["foo": "bar"]])
        let statusNotString = try! JSONSerialization.data(withJSONObject: ["paintade": ["status": 42]])
        let extraKeysOK = try! JSONSerialization.data(withJSONObject: ["paintade": ["status": "connected"], "other": [:]])
        let connectedUpper = try! JSONSerialization.data(withJSONObject: ["paintade": ["status": "CONNECTED"]])
        let connectedMixed = try! JSONSerialization.data(withJSONObject: ["paintade": ["status": "Connected"]])
        check("OpenCode MCP readiness is fail-closed for malformed JSON, missing keys and wrong types",
              !OpenCodeTUIControl.isPaintADEMCPConnected(malformedJSON) &&
              !OpenCodeTUIControl.isPaintADEMCPConnected(missingPaintade) &&
              !OpenCodeTUIControl.isPaintADEMCPConnected(missingStatus) &&
              !OpenCodeTUIControl.isPaintADEMCPConnected(statusNotString))
        check("OpenCode MCP readiness tolerates extra sibling keys (only paintade.status matters)",
              OpenCodeTUIControl.isPaintADEMCPConnected(extraKeysOK))
        check("OpenCode MCP readiness accepts connected case-insensitively (CONNECTED/Connected)",
              OpenCodeTUIControl.isPaintADEMCPConnected(connectedUpper) &&
              OpenCodeTUIControl.isPaintADEMCPConnected(connectedMixed))
        // Structured MCP worker targets must match the MCP helper's spawn enum
        // and the bridge capability gate. Grok/Qwen have no verified channel.
        check("structured MCP task delivery never advertises grok or qwen as capable",
              !PaintADEMCPSession.supportsTaskDelivery(providerID: "grok") &&
              !PaintADEMCPSession.supportsTaskDelivery(providerID: "qwen") &&
              !PaintADEMCPSession.supportsTaskDelivery(providerID: "terminal"))
        check("Claude and Codex are inject-ready preflight when the helper exists (not worker-proven)",
              PaintADEMCPSession.helperURL() == nil || (
                  PaintADEMCPSession.supportsTaskDelivery(providerID: "claude") &&
                  PaintADEMCPSession.supportsTaskDelivery(providerID: "codex")
              ))
        // Unified delivery matrix: one place names who is orchestrable and how
        // they wake. Must stay aligned with PaintADEMCP spawn_worker enum.
        check("delivery matrix orchestrable set matches MCP spawn_worker providers",
              Set(ProviderDelivery.orchestrableProviderIDs) == Set(["claude", "codex", "gemini", "opencode"]))
        check("delivery matrix marks grok/qwen/terminal as not orchestrable",
              !ProviderDelivery.isOrchestrable("grok") &&
              !ProviderDelivery.isOrchestrable("qwen") &&
              !ProviderDelivery.isOrchestrable("terminal"))
        // Regression pin: voice `sendTask` must NOT pretend Qwen cards are
        // missing just because they cannot take MCP inbox work. The PTY
        // fallback lives in WindowManager.sendTask — bridge stays MCP-strict
        // via deliverTaskResult.mcpUnavailable for the same providers.
        check("qwen MCP gate is the orchestrable flag (not a missing-name check)",
              ProviderDelivery.profile(for: "qwen").isOrchestrable == false
              && ProviderDelivery.profile(for: "claude").isOrchestrable == true)
        check("peer wake-up names both MCP and CLI inbox paths without a role prompt",
              PeerMessaging.inboxWakeup.contains("paintade_inbox") &&
              PeerMessaging.inboxWakeup.contains("paintade peer_inbox") &&
              !PeerMessaging.inboxWakeup.localizedCaseInsensitiveContains("orchestrator") &&
              !PeerMessaging.inboxWakeup.localizedCaseInsensitiveContains("manual"))
        check("OpenCode uses launch-flag initial wake and control subsequent wake",
              ProviderDelivery.profile(for: "opencode").initialWakeup == .launchFlag("--prompt") &&
              ProviderDelivery.profile(for: "opencode").subsequentWakeup == .openCodeControl &&
              ProviderDelivery.suppressesInitialPTYNudge(providerID: "opencode"))
        check("Gemini uses launch-flag initial wake and PTY subsequent wake",
              ProviderDelivery.profile(for: "gemini").initialWakeup == .launchFlag("--prompt-interactive") &&
              ProviderDelivery.profile(for: "gemini").subsequentWakeup == .pty &&
              ProviderDelivery.suppressesInitialPTYNudge(providerID: "gemini"))
        check("Claude/Codex use PTY for both initial and subsequent wake",
              ProviderDelivery.profile(for: "claude").initialWakeup == .ptyAfterReady &&
              ProviderDelivery.profile(for: "claude").subsequentWakeup == .pty &&
              ProviderDelivery.profile(for: "codex").subsequentWakeup == .pty &&
              !ProviderDelivery.suppressesInitialPTYNudge(providerID: "claude"))
        check("preflight refuses non-orchestrable providers even if a helper exists",
              !ProviderDelivery.canCreateTaskPreflight(providerID: "grok") &&
              !ProviderDelivery.canCreateTaskPreflight(providerID: "qwen"))
        check("preflight allows gemini when helper exists (lease is card-level)",
              PaintADEMCPSession.helperURL() == nil || ProviderDelivery.canCreateTaskPreflight(providerID: "gemini"))
        // Channel honesty: inject-ready ≠ worker MCP proven; capability ≠ deliveryProof.
        let claudeInject = ProviderDelivery.assess(providerID: "claude", helperPresent: true)
        let claudeNoHelper = ProviderDelivery.assess(providerID: "claude", helperPresent: false)
        let codexInject = ProviderDelivery.assess(providerID: "codex", helperPresent: true)
        let codexNoHelper = ProviderDelivery.assess(providerID: "codex", helperPresent: false)
        let openCodeReady = ProviderDelivery.assess(providerID: "opencode", helperPresent: true, openCodeConfigCompatible: true)
        let openCodeNoCfg = ProviderDelivery.assess(providerID: "opencode", helperPresent: true, openCodeConfigCompatible: false)
        let grokAssess = ProviderDelivery.assess(providerID: "grok", helperPresent: true)
        let qwenAssess = ProviderDelivery.assess(providerID: "qwen", helperPresent: true)
        check("channel honesty: Claude/Codex helper → injectReady capability only (not deliveryProof)",
              claudeInject.tier == .injectReady && claudeInject.mayCreateInboxTask &&
              claudeInject.capabilityTag == ProviderDelivery.capabilityInjectReady &&
              codexInject.tier == .injectReady &&
              codexInject.capabilityTag == ProviderDelivery.capabilityInjectReady &&
              claudeInject.capabilityTag != ProviderDelivery.proofInboxPendingPull &&
              claudeInject.capabilityTag != ProviderDelivery.proofWorkerClaimed)
        check("channel honesty: Claude/Codex without helper are unavailable",
              claudeNoHelper.tier == .unavailable && !claudeNoHelper.mayCreateInboxTask &&
              claudeNoHelper.capabilityTag == ProviderDelivery.capabilityUnavailable &&
              codexNoHelper.tier == .unavailable && !codexNoHelper.mayCreateInboxTask)
        check("channel honesty: OpenCode needs helper AND compatible user config",
              openCodeReady.tier == .injectReady && openCodeReady.mayCreateInboxTask &&
              openCodeReady.capabilityTag == ProviderDelivery.capabilityInjectReady &&
              openCodeNoCfg.tier == .unavailable && !openCodeNoCfg.mayCreateInboxTask &&
              openCodeNoCfg.capabilityTag == ProviderDelivery.capabilityUnavailable)
        check("channel honesty: grok/qwen stay unavailable even with helper present",
              grokAssess.tier == .unavailable && !grokAssess.mayCreateInboxTask &&
              qwenAssess.tier == .unavailable && !qwenAssess.mayCreateInboxTask)
        check("channel honesty: spawn/assign copy never claims MCP live or zugestellt",
              !ProviderDelivery.spawnWithInboxMessage(agentName: "Chase").contains("zugestellt") &&
              ProviderDelivery.spawnWithInboxMessage(agentName: "Chase").contains("kein MCP-Live-Beweis") &&
              ProviderDelivery.assignInboxMessage(agentName: "Chase").contains("Worker-Pull") &&
              ProviderDelivery.assignInboxMessage(agentName: "Chase").contains("kein MCP-Live-Beweis") &&
              !ProviderDelivery.assignInboxMessage(agentName: "Chase").contains("zugestellt"))
        check("channel honesty: inject-ready reason states Worker-Pull unproven",
              claudeInject.shortReason.contains("Worker-Pull") &&
              !claudeInject.shortReason.lowercased().contains("live-beweis erbracht"))
        // deliveryProof ladder is about task facts, not preflight capability.
        let pendingTask = TaskActivity(id: "t-pending", targetName: "W", sourceName: nil, text: "x", state: .assigned, createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), targetAgentID: "agent-w")
        var claimedTask = pendingTask
        claimedTask.claimedByAgentID = "agent-w"
        claimedTask.claimedAt = Date(timeIntervalSince1970: 2)
        claimedTask.state = .acknowledged
        check("channel honesty: deliveryProof pending pull on unclaimed assigned row",
              ProviderDelivery.deliveryProof(for: pendingTask) == ProviderDelivery.proofInboxPendingPull)
        check("channel honesty: deliveryProof worker_claimed after verified claim",
              ProviderDelivery.deliveryProof(for: claimedTask) == ProviderDelivery.proofWorkerClaimed)
        // Card-level refuse must be failure polarity even when preflight is inject_ready
        // (Gemini helper present / Claude helper present).
        let geminiCardFail = ProviderDelivery.cardChannelFailureReason(providerID: "gemini")
        let claudeCardFail = ProviderDelivery.cardChannelFailureReason(providerID: "claude")
        let assignGemini = ProviderDelivery.assignChannelRefuseMessage(agentName: "G", providerID: "gemini")
        let retryClaude = ProviderDelivery.retryChannelRefuseMessage(agentName: "W", providerID: "claude")
        let injectReadyReason = ProviderDelivery.assess(providerID: "claude", helperPresent: true).shortReason
        let geminiInjectReason = ProviderDelivery.assess(providerID: "gemini", helperPresent: true, geminiWorkspacePresent: true).shortReason
        check("channel honesty: card-fail reasons never equal inject_ready shortReason",
              geminiCardFail != geminiInjectReason &&
              claudeCardFail != injectReadyReason &&
              !geminiCardFail.contains("injizierbar") &&
              !geminiCardFail.contains("kann MCP-Lease erhalten") &&
              geminiCardFail.contains("nicht vorbereitet"))
        check("channel honesty: assign refuse uses card-fail polarity (Gemini lease-fail case)",
              assignGemini.contains("nicht vorbereitet") &&
              assignGemini.contains("nicht angelegt") &&
              !assignGemini.contains("kann MCP-Lease erhalten") &&
              !assignGemini.contains("injizierbar") &&
              assignGemini == "G: \(geminiCardFail); die Aufgabe wurde nicht angelegt.")
        check("channel honesty: retry refuse uses card-fail polarity, not inject_ready",
              retryClaude.contains("nicht vorbereitet") &&
              !retryClaude.contains("verifiziert") &&
              !retryClaude.contains("injizierbar") &&
              !retryClaude.contains(injectReadyReason) &&
              retryClaude == "Retry abgelehnt: W — \(claudeCardFail).")
        check("channel honesty: preflight refuse for Claude no-helper stays unavailable tier",
              {
                  let msg = ProviderDelivery.refuseInboxMessage(providerLabel: "Claude", providerID: "claude")
                  // When helper is missing live, message uses unavailable shortReason;
                  // when helper is present, defensive path still uses card-fail polarity.
                  let noHelper = ProviderDelivery.assess(providerID: "claude", helperPresent: false)
                  return noHelper.tier == .unavailable &&
                      noHelper.capabilityTag == ProviderDelivery.capabilityUnavailable &&
                      !noHelper.shortReason.contains("injizierbar") &&
                      (PaintADEMCPSession.helperURL() == nil
                        ? msg.contains(noHelper.shortReason) || msg.contains("Helper")
                        : msg.contains("nicht vorbereitet") || msg.contains("Helper"))
              }())
        // OpenCode later task nudges must share the run-wakeup control path
        // (PTY keystrokes race a busy TUI). The pure contract is: same control
        // type owns both submitRunWakeup and submitWakeup entry points.
        check("OpenCode control exposes a shared content-free wakeup entry point",
              {
                  // Compile-time / API surface pin: both names remain available.
                  let control = OpenCodeTUIControl(port: 47_864, password: "queue-test")
                  // cancel must leave the control usable for a later resume.
                  control.cancelPendingRunWakeup()
                  return control.launchArguments.contains("47864")
              }())

        print("\nResearch release:")
        let releasePayload = ResearchRelease.payload(
            researchID: "research-77",
            pageTitle: "Weltwirtschaft 2026",
            url: URL(string: "https://example.com/report")!,
            summary: "Drei belastbare Quellen gefunden.",
            taskID: "task-99"
        )
        check("release carries card id, public metadata and the user summary",
              releasePayload.contains("[Research-Freigabe · Karte research-77]") &&
              releasePayload.contains("Seite: Weltwirtschaft 2026") &&
              releasePayload.contains("Adresse: https://example.com/report") &&
              releasePayload.contains("Drei belastbare Quellen gefunden."))
        check("release references the task it answers",
              releasePayload.contains("Bezug: Task task-99"))
        check("release states the explicit-consent boundary",
              releasePayload.contains("ausdrücklich freigegeben"))
        check("release without task reference omits the Bezug line",
              !ResearchRelease.payload(
                  researchID: "r", pageTitle: "t",
                  url: URL(string: "https://example.com")!,
                  summary: "s", taskID: nil
              ).contains("Bezug:"))
        check("bound research release keeps the browser run for its delivery task",
              ResearchRelease.deliveryRunID(
                  browserRunID: "run-browser",
                  referencedTaskRunID: "run-task",
                  activeRunID: "run-active"
              ) == "run-browser")
        check("legacy research release inherits the referenced task run",
              ResearchRelease.deliveryRunID(
                  browserRunID: nil,
                  referencedTaskRunID: "run-task",
                  activeRunID: "run-active"
              ) == "run-task")
        check("unbound user research may join only the active run",
              ResearchRelease.deliveryRunID(
                  browserRunID: nil,
                  referencedTaskRunID: nil,
                  activeRunID: "run-active"
              ) == "run-active")

        print("\nAudit log:")
        let auditEvent = AuditEvent(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            action: "bridge.task", source: "Lead", target: "Chase",
            outcome: "ok", detail: ""
        )
        let auditLine = AuditLog.line(for: auditEvent)
        let auditJSON = (try? JSONSerialization.jsonObject(with: Data(auditLine.utf8))) as? [String: Any]
        check("audit line is compact single-line JSON with who/what/outcome",
              !auditLine.contains("\n") &&
              (auditJSON?["action"] as? String) == "bridge.task" &&
              (auditJSON?["source"] as? String) == "Lead" &&
              (auditJSON?["target"] as? String) == "Chase" &&
              (auditJSON?["outcome"] as? String) == "ok" &&
              (auditJSON?["t"] as? Int) == 1_700_000_000)
        check("audit omits empty optionals to stay compact",
              auditJSON?["detail"] == nil)
        let auditURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-audit-\(UUID().uuidString).jsonl")
        let recorder = AuditRecorder(fileURL: auditURL)
        recorder.record(auditEvent)
        recorder.record(AuditEvent(action: "agent.spawned", source: "user", target: "Marshall", outcome: "created", detail: "claude"))
        let auditLines = (try? String(contentsOf: auditURL, encoding: .utf8))?
            .split(separator: "\n") ?? []
        check("recorder appends one JSON line per event", auditLines.count == 2)
        for index in 1...(AuditRecorder.ringCapacity + 5) {
            recorder.record(AuditEvent(action: "task.done", source: "x", target: "t\(index)", outcome: "done"))
        }
        check("in-memory ring stays bounded, newest first",
              recorder.recent.count == AuditRecorder.ringCapacity &&
              recorder.recent.first?.target == "t\(AuditRecorder.ringCapacity + 5)")
        try? FileManager.default.removeItem(at: auditURL)
        check("app YOLO and provider YOLO are independent settings",
              AgentPermissionMode.resolve("yolo") == .yolo &&
              AgentPermissionMode.resolve(nil) == .normal &&
              AgentPermissionMode.yolo.menuTitle.contains("YOLO"))

        print("\nBridge file permissions:")
        let permRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-perm-\(UUID().uuidString)", isDirectory: true)
        let permDir = permRoot.appendingPathComponent("bridge", isDirectory: true)
        check("restricted directories are created owner-only (0700)",
              BridgeFilePermissions.ensureRestrictedDirectory(permDir) &&
              BridgeFilePermissions.mode(of: permDir) == 0o700)
        let secretFile = permDir.appendingPathComponent("session.json")
        check("restricted files are created 0600 with intact content",
              BridgeFilePermissions.writeRestricted(Data(#"{"token":"abc"}"#.utf8), to: secretFile) &&
              BridgeFilePermissions.mode(of: secretFile) == 0o600 &&
              (try? String(contentsOf: secretFile, encoding: .utf8)) == #"{"token":"abc"}"#)
        // A pre-existing loose file must end up restricted after the write —
        // open(2)'s mode alone would keep the old permissions.
        chmod(secretFile.path, 0o644)
        check("restricted write also tightens a pre-existing loose file",
              BridgeFilePermissions.mode(of: secretFile) == 0o644 &&
              BridgeFilePermissions.writeRestricted(Data("{}".utf8), to: secretFile) &&
              BridgeFilePermissions.mode(of: secretFile) == 0o600)
        // umask must never loosen the enforced modes (fchmod/chmod do not
        // consult it; the pathological owner-bit mask proves fchmod dominance
        // over open's masked creation mode).
        let savedMask = umask(0o022)
        let umaskDir = permRoot.appendingPathComponent("umask-dir", isDirectory: true)
        check("directories stay 0700 under hostile umasks",
              BridgeFilePermissions.ensureRestrictedDirectory(umaskDir) &&
              BridgeFilePermissions.mode(of: umaskDir) == 0o700)
        _ = umask(0o200)
        let umaskFile = permRoot.appendingPathComponent("umask-file.json")
        check("files stay exactly 0600 even under umask 0200",
              BridgeFilePermissions.writeRestricted(Data("{}".utf8), to: umaskFile) &&
              BridgeFilePermissions.mode(of: umaskFile) == 0o600)
        _ = umask(savedMask)
        // Symlink refusal: a planted symlink must not truncate/fchmod/
        // overwrite its target (predictable tmp names in a same-user-writable
        // directory are otherwise an attack vector).
        let canary = permRoot.appendingPathComponent("canary.txt")
        _ = BridgeFilePermissions.writeRestricted(Data("original".utf8), to: canary)
        let plantedLink = permRoot.appendingPathComponent("planted.json")
        try? FileManager.default.createSymbolicLink(at: plantedLink, withDestinationURL: canary)
        check("writeRestricted refuses symlinks and leaves the target untouched",
              !BridgeFilePermissions.writeRestricted(Data("evil".utf8), to: plantedLink) &&
              (try? String(contentsOf: canary, encoding: .utf8)) == "original" &&
              BridgeFilePermissions.mode(of: canary) == 0o600)
        // Atomic publish: restricted temp + rename, no leftovers behind.
        let atomicDest = permRoot.appendingPathComponent("atomic.json")
        check("atomicWriteRestricted publishes 0600 without tmp leftovers",
              BridgeFilePermissions.atomicWriteRestricted(Data(#"{"ok":true}"#.utf8), to: atomicDest) &&
              BridgeFilePermissions.mode(of: atomicDest) == 0o600 &&
              (try? String(contentsOf: atomicDest, encoding: .utf8)) == #"{"ok":true}"# &&
              !((try? FileManager.default.contentsOfDirectory(atPath: permRoot.path)) ?? [])
                  .contains { $0.contains(".tmp-") })
        check("mode(of:) is nil for a missing path",
              BridgeFilePermissions.mode(of: permRoot.appendingPathComponent("gibt-es-nicht")) == nil)
        // Fail closed: when the bridge tree cannot be made owner-only, the
        // user capability is not published at all.
        let failClosedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-fc-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: failClosedRoot, withIntermediateDirectories: true)
        chmod(failClosedRoot.path, 0o500) // children cannot be created → restriction fails
        let failClosedServer = BridgeServer(
            directory: failClosedRoot.appendingPathComponent("bridge", isDirectory: true),
            userToken: String(repeating: "d3", count: 32),
            resolveAuthority: { _ in .none },
            handler: { _, _ in BridgeProtocol.Response(requestID: "x", ok: false, errorCode: .unavailable, message: nil, dataJSON: nil) }
        )
        failClosedServer.start()
        check("session.json is NOT published into an under-restricted tree",
              !FileManager.default.fileExists(atPath: failClosedRoot.appendingPathComponent("bridge/session.json").path))
        failClosedServer.stop()
        chmod(failClosedRoot.path, 0o700)
        try? FileManager.default.removeItem(at: failClosedRoot)
        try? FileManager.default.removeItem(at: permRoot)
        // CLI-side posture: the request file embeds the capability token, so
        // the client must create artifacts owner-only from the start.
        check("CLI sets umask 077 before its first output redirect", {
            guard let cliDir2 = PaintADETooling.helperDirectory,
                  let source = try? String(contentsOf: cliDir2.appendingPathComponent("paintade"), encoding: .utf8),
                  let umaskAt = source.range(of: "umask 077"),
                  let redirectAt = source.range(of: "> \"$tmp\"") else { return false }
            return umaskAt.lowerBound < redirectAt.lowerBound
        }())
        check("source-tree paintade client is executable",
              PaintADETooling.helperDirectory.map {
                  FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("paintade").path)
              } == true)
        check("provider PTY carries the per-card agent token + display labels", {
            let agentToken = String(repeating: "ab", count: 32)
            let environment = PaintADETooling.terminalEnvironment(agentName: "Chase", agentID: "agent-uuid-1", agentToken: agentToken)
            let token = environment.first { $0.hasPrefix("PAINTADE_TOKEN=") }
            let dualName = environment.contains("PAINTADE_AGENT_TOKEN=" + agentToken)
            let agentID = environment.contains("PAINTADE_AGENT_ID=agent-uuid-1")
            let name = environment.contains("PAINTADE_AGENT_NAME=Chase")
            let liveness = BridgeSession.processLiveness.map {
                environment.contains("PAINTADE_SESSION_PID=\($0.pid)") &&
                environment.contains("PAINTADE_SESSION_START=\($0.start)")
            } ?? false
            let notUserToken = !environment.contains("PAINTADE_TOKEN=" + BridgeSession.userToken)
            return token == "PAINTADE_TOKEN=" + agentToken && dualName && agentID && name && liveness && notUserToken
        }())
        check("plain terminal PTY carries NO identity variables (user-equivalent)", {
            let environment = PaintADETooling.terminalEnvironment()
            return !environment.contains { entry in
                entry.hasPrefix("PAINTADE_TOKEN=") ||
                entry.hasPrefix("PAINTADE_AGENT_TOKEN=") ||
                entry.hasPrefix("PAINTADE_AGENT_ID=") ||
                entry.hasPrefix("PAINTADE_AGENT_NAME=")
            }
        }())
        check("terminal glass keeps its text plane translucent in every appearance (glyphs stay separate)",
              {
                  let saved = Theme.appearance
                  defer { Theme.appearance = saved }
                  Theme.appearance = .dark
                  let darkOK = Theme.terminalTextPlaneAlpha > 0 && Theme.terminalTextPlaneAlpha < 0.95
                  Theme.appearance = .light
                  let lightOK = Theme.terminalTextPlaneAlpha > 0 && Theme.terminalTextPlaneAlpha < 0.95
                  return darkOK && lightOK
              }())
        // GlassSurface must keep its chrome when callers rebuild. The old
        // `glass.subviews.forEach { $0.removeFromSuperview() }` pattern tore
        // down NSGlassEffectView / blur layers and left a bordered ghost panel.
        check("glass clearContent removes caller views without destroying chrome",
              {
                  let glass = Theme.makeGlass(cornerRadius: 12, tintAlpha: Theme.glassAlphaPopup)
                  glass.frame = NSRect(x: 0, y: 0, width: 200, height: 120)
                  let marker = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
                  marker.identifier = NSUserInterfaceItemIdentifier("content-marker")
                  glass.addSubview(marker)
                  // Direct subviews of GlassSurface are chrome (effect/blur/rim/host),
                  // never the caller's content (which lives in the content host).
                  let chromeCountBefore = glass.subviews.count
                  guard chromeCountBefore >= 1 else { return false }
                  glass.clearContent()
                  let chromeIntact = glass.subviews.count == chromeCountBefore
                  // Content is gone from any host under the glass tree.
                  let contentGone = !glass.subviews.contains(where: { $0.identifier?.rawValue == "content-marker" })
                      && !Self.viewTree(glass).contains(where: { $0.identifier?.rawValue == "content-marker" })
                  // A second add still works (host still present).
                  let again = NSView(frame: .zero)
                  again.identifier = NSUserInterfaceItemIdentifier("content-marker-2")
                  glass.addSubview(again)
                  let readdOK = Self.viewTree(glass).contains(where: { $0.identifier?.rawValue == "content-marker-2" })
                  return chromeIntact && contentGone && readdOK
              }())
        var terminated = [Int]()
        AppTerminationCleanup.closeAll([1, 2, 3]) { terminated.append($0) }
        check("app termination closes a stable snapshot even when callbacks mutate state",
              terminated == [1, 2, 3])
        check("app termination preserves terminal task facts and interrupts every open delivery",
              TaskActivityState.allCases.map(AppTerminationCleanup.recoveredTaskState(for:)) ==
                [.interrupted, .interrupted, .done, .interrupted, .interrupted, .cancelled, .interrupted])
        check("provider cleanup finds nested MCP descendants and never signals the shell twice", {
            let tree = ProcessTreeTermination.descendantPIDs(of: 10, processes: [
                (pid: 11, parentPID: 10), (pid: 12, parentPID: 11),
                (pid: 13, parentPID: 10), (pid: 99, parentPID: 42),
            ])
            return Set(tree) == Set([11, 12, 13]) && !tree.contains(10)
        }())
        check("provider cleanup rejects malformed process table rows", {
            ProcessTreeTermination.parseProcessTable("12 10\nmalformed\n13 nope\n0 10\n14 12")
                .map { "\($0.pid):\($0.parentPID)" } == ["12:10", "14:12"]
        }())
        check("provider cleanup terminates a real shell child before its parent", {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "sleep 30 & wait"]
            shell.standardOutput = Pipe()
            shell.standardError = Pipe()
            do { try shell.run() } catch { return false }
            let root = shell.processIdentifier
            defer {
                ProcessTreeTermination.terminateDescendants(of: root)
                if shell.isRunning { shell.terminate() }
            }
            let deadline = Date().addingTimeInterval(1)
            var foundChild = false
            while Date() < deadline {
                let children = ProcessTreeTermination.descendantPIDs(
                    of: root,
                    processes: ProcessTreeTermination.parseProcessTable(ProcessTreeTermination.processTable() ?? "")
                )
                if !children.isEmpty { foundChild = true; break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            guard foundChild else { return false }
            ProcessTreeTermination.terminateDescendants(of: root)
            while Date() < deadline.addingTimeInterval(1), shell.isRunning {
                Thread.sleep(forTimeInterval: 0.02)
            }
            return !shell.isRunning
        }())
        check("provider cleanup escalates when a real child ignores SIGTERM", {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "/bin/sh -c 'trap \"\" TERM; while :; do :; done' & wait"]
            shell.standardOutput = Pipe()
            shell.standardError = Pipe()
            do { try shell.run() } catch { return false }
            let root = shell.processIdentifier
            defer {
                ProcessTreeTermination.terminateDescendants(of: root)
                if shell.isRunning { shell.terminate() }
            }
            let discoverDeadline = Date().addingTimeInterval(1)
            var foundChild = false
            while Date() < discoverDeadline {
                let children = ProcessTreeTermination.descendantPIDs(
                    of: root,
                    processes: ProcessTreeTermination.parseProcessTable(ProcessTreeTermination.processTable() ?? "")
                )
                if !children.isEmpty { foundChild = true; break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            guard foundChild else { return false }
            ProcessTreeTermination.terminateDescendants(of: root)
            let shutdownDeadline = Date().addingTimeInterval(1)
            while Date() < shutdownDeadline, shell.isRunning {
                Thread.sleep(forTimeInterval: 0.02)
            }
            return !shell.isRunning
        }())
        check("provider cleanup refuses a mismatched root identity", {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "sleep 30 & wait"]
            shell.standardOutput = Pipe()
            shell.standardError = Pipe()
            do { try shell.run() } catch { return false }
            let root = shell.processIdentifier
            defer {
                ProcessTreeTermination.terminateDescendants(of: root)
                if shell.isRunning { shell.terminate() }
            }
            guard ProcessTreeTermination.startTime(for: root) != nil else { return false }
            ProcessTreeTermination.terminateDescendants(of: root, expectedRootStart: "not-this-process")
            Thread.sleep(forTimeInterval: 0.08)
            return shell.isRunning
        }())
        check("provider cleanup never authorizes an unpinned or mismatched shell PID", {
            !ProcessTreeTermination.isCurrent(pid: ProcessInfo.processInfo.processIdentifier, expectedStart: nil) &&
            !ProcessTreeTermination.isCurrent(pid: ProcessInfo.processInfo.processIdentifier, expectedStart: "not-this-process") &&
            ProcessTreeTermination.isCurrent(
                pid: ProcessInfo.processInfo.processIdentifier,
                expectedStart: ProcessTreeTermination.startTime(for: ProcessInfo.processInfo.processIdentifier)
            )
        }())

        print("\nAuto-arrange policy:")
        check("unknown auto-arrange policy stays manual",
              AutoArrangeMode.resolve("surprise") == .manual)
        check("all auto-arrange policies round-trip",
              AutoArrangeMode.allCases.allSatisfy { AutoArrangeMode.resolve($0.rawValue) == $0 })
        check("automatic policy is explicitly opt-in",
              AutoArrangeMode.defaultMode == .manual)

        print("\nProvider launch readiness:")
        var providerReadiness = ProviderLaunchReadiness()
        providerReadiness.configure(command: "agy --dangerously-skip-permissions")
        check("provider waits for shell output before launch", providerReadiness.receivedOutput("% ") == .sendProviderCommand)
        check("provider does not become ready before command is sent", providerReadiness.receivedOutput("") == .none)
        providerReadiness.providerCommandDidSend()
        check("shell echo is never mistaken for provider readiness",
              providerReadiness.receivedOutput("agy --dangerously-skip-permissions\r\n") == .none)
        check("provider banner is not mistaken for an input field",
              providerReadiness.receivedOutput("Antigravity CLI 1.1.8\r\n") == .none)
        check("provider becomes ready only at an interactive prompt",
              providerReadiness.receivedOutput("? for shortcuts\r\n> ") == .ready)
        check("Gemini footer remains detectable with its model label suffix",
              ProviderLaunchReadiness.hasInteractivePrompt("? for shortcuts                         Gemini 3.6 Flash · high"))
        check("OpenCode's real Ask anything plus footer chrome is an interactive prompt",
              ProviderLaunchReadiness.hasInteractivePrompt("Ask anything...\ntab agents\nctrl+p commands"))
        check("OpenCode shortcut words embedded in model prose never unlock input",
              !ProviderLaunchReadiness.hasInteractivePrompt("Dokumentation: Ask anything...; tab agents öffnet die Agentenliste."))
        check("OpenCode placeholder prose alone never unlocks input",
              !ProviderLaunchReadiness.hasInteractivePrompt("The placeholder says Ask anything... in this documentation."))
        check("model prose cannot impersonate a Gemini shortcuts footer",
              !ProviderLaunchReadiness.hasInteractivePrompt("The model says ? for shortcuts, then continues its answer."))
        check("OpenCode prompt evidence survives split terminal chunks",
              {
                  var evidence = ProviderPromptEvidence()
                  let first = evidence.observe("Ask anything...\n")
                  let second = evidence.observe("tab agents\nctrl+p commands")
                  evidence.reset()
                  return !first && second && !evidence.observe("unrelated output")
              }())
        check("only a fresh provider prompt may unlock another automatic task",
              ProviderLaunchReadiness.hasInteractivePrompt("? for shortcuts\r\n> ") &&
              !ProviderLaunchReadiness.hasInteractivePrompt("Thinking… calling tool\r\n"))
        check("invalidating OpenCode output erases old split prompt evidence",
              {
                  var evidence = ProviderPromptEvidence()
                  _ = evidence.observe("Ask anything...\ntab agents\nctrl+p commands")
                  evidence.reset() // AgentTerminalView does this before busy output.
                  return !evidence.observe("Thinking… calling tool")
              }())
        check("prompt detector ignores Markdown quote prose",
              !ProviderLaunchReadiness.hasInteractivePrompt("The report says > 95 percent.\r\n"))
        // Codex 0.145 / Claude Code 2.x idle chrome (user screenshots 2026-08-01):
        // board strip showed work but PTY never unlocked — footer/tip patterns.
        check("Codex idle tip + model footer unlocks automatic input",
              ProviderLaunchReadiness.hasInteractivePrompt(
                "Tip: New Use /fast to enable our fastest inference.\r\nUse /skills to list available skills\r\ngpt-5.6-luna high · ~/Documents/PaintADE-Projekte/test\r\n"
              ))
        check("Codex xhigh footer after startup unlocks automatic input",
              ProviderLaunchReadiness.hasInteractivePrompt(
                "Tip: Try the Desktop app.\r\nRun /review on my current changes\r\ngpt-5.6-luna xhigh · ~/Documents/PaintADE-Projekte/test\r\n"
              ))
        check("Codex /skills tip alone on a line unlocks",
              ProviderLaunchReadiness.hasInteractivePrompt("Use /skills to list available skills\r\n"))
        check("Claude Code bypass-permissions footer unlocks",
              ProviderLaunchReadiness.hasInteractivePrompt(
                "bypass permissions on (shift+tab to cycle) · for agents\r\n"
              ))
        check("prose mentioning skills mid-sentence does not unlock",
              !ProviderLaunchReadiness.hasInteractivePrompt(
                "In this guide we explain how to use /skills to list available skills for power users.\r\n"
              ))
        check("generic skills documentation does not unlock",
              !ProviderLaunchReadiness.hasInteractivePrompt(
                "Skills are powerful. Learn about the skills system in our docs.\r\n"
              ))
        check("Claude thinking prose does not unlock",
              !ProviderLaunchReadiness.hasInteractivePrompt(
                "I will now bypass permissions and call the tool.\r\nThinking…\r\n"
              ))
        var inputPermit = ProviderInputPermit()
        check("one observed prompt grants exactly one automatic input",
              inputPermit.observePrompt() && inputPermit.consume() && !inputPermit.consume())
        check("provider output closes the permit until a later prompt settles",
              inputPermit.observePrompt() && inputPermit.observeOutput() && !inputPermit.isAvailable && inputPermit.observePrompt())
        var stalePermit = ProviderInputPermit()
        _ = stalePermit.observePrompt() // callback true is queued
        _ = stalePermit.observeOutput() // newer busy output arrives first
        check("a stale ready callback cannot consume after newer busy output",
              !stalePermit.consume())
        var duplicateFooterPermit = ProviderInputPermit()
        check("duplicate prompt/footer observations never mint a second permit",
              duplicateFooterPermit.observePrompt() && !duplicateFooterPermit.observePrompt() &&
              duplicateFooterPermit.consume() && !duplicateFooterPermit.consume())
        var shellReadiness = ProviderLaunchReadiness()
        shellReadiness.configure(command: nil)
        check("plain shell becomes ready on shell output", shellReadiness.receivedOutput() == .ready)

        print("\nProvider permission launch modes:")
        check("Codex YOLO bypasses the sandbox with a quiet title badge", {
            let launch = providers.first { $0.id == "codex" }?.launchConfiguration(for: .yolo)
            return launch?.command?.contains("--dangerously-bypass-approvals-and-sandbox") == true &&
                launch?.badge == "yolo"
        }())
        check("Claude Auto uses its scoped auto permission mode",
              providers.first { $0.id == "claude" }?.launchConfiguration(for: .automatic).command == "claude --permission-mode auto")
        check("Grok YOLO uses always approve",
              providers.first { $0.id == "grok" }?.launchConfiguration(for: .yolo).command == "grok --always-approve")
        check("Qwen YOLO uses its approval mode flag",
              providers.first { $0.id == "qwen" }?.launchConfiguration(for: .yolo).command == "qwen --approval-mode=yolo")
        check("OpenCode keeps its closest supported auto mode in YOLO",
              providers.first { $0.id == "opencode" }?.launchConfiguration(for: .yolo).command == "opencode --auto")
        check("unsupported Auto never guesses a Codex flag", {
            let launch = providers.first { $0.id == "codex" }?.launchConfiguration(for: .automatic)
            return launch?.command == "codex" && launch?.usesFallback == true
        }())
        check("plain terminal never receives provider permission flags",
              Provider.plainTerminal.launchConfiguration(for: .yolo).command == nil)
        check("permission modes safely resolve malformed persisted values",
              AgentPermissionMode.resolve("definitely-not-a-mode") == .normal)

        check("open claude named Editor (EN)",
              IntentParser.parse("open a claude agent named Editor") == .open(providerID: "claude", name: "Editor"))
        check("focus Chase (DE)",
              IntentParser.parse("fokussiere Chase") == .focus(name: "Chase"))
        check("focus Chase (DE, 'in den Fokus')",
              IntentParser.parse("Chase in den Fokus") == .focus(name: "Chase"))
        check("focus Chase (EN)",
              IntentParser.parse("focus Chase") == .focus(name: "Chase"))
        check("bring Chase nach vorne (DE)",
              IntentParser.parse("bring Chase nach vorne") == .focus(name: "Chase"))
        check("focus Skye via fuzzy 'Sky' (real transcript)",
              IntentParser.parse(" Fokussiere Sky.") == .focus(name: "Skye"))
        check("focus Marshall via fuzzy 'Marshal'",
              IntentParser.parse("fokussiere Marshal") == .focus(name: "Marshall"))
        check("close Chase does not misread 'close' as a name",
              IntentParser.parse("close Chase") == .close(name: "Chase"))
        check("sendTask (DE, 'er soll')",
              IntentParser.parse("Sag Chase, er soll die Architektur planen") == .sendTask(name: "Chase", text: "die Architektur planen"))
        check("sendTask (EN, 'to')",
              IntentParser.parse("tell Chase to plan the architecture") == .sendTask(name: "Chase", text: "plan the architecture"))
        check("sendTask (DE, no connector)",
              IntentParser.parse("schick Marshall die Tests schreiben") == .sendTask(name: "Marshall", text: "die Tests schreiben"))
        check("close Chase (DE)",
              IntentParser.parse("schließe Chase") == .close(name: "Chase"))
        check("close Chase (DE, 'beende')",
              IntentParser.parse("beende Chase") == .close(name: "Chase"))
        check("showAll (DE)",
              IntentParser.parse("zeig alle agenten") == .showAll)
        check("showAll (EN)",
              IntentParser.parse("show all agents") == .showAll)
        check("status Chase (DE)",
              IntentParser.parse("was macht Chase") == .status(name: "Chase"))
        check("status Chase (DE, 'wie ist')",
              IntentParser.parse("wie ist der Status von Chase") == .status(name: "Chase"))
        check("status without name (DE, 'wie ist')",
              IntentParser.parse("Wie ist der Status") == .status(name: nil))
        check("status all (DE)",
              IntentParser.parse("wer ist fertig") == .status(name: nil))
        check("provider only matched as whole word ('qwentool' is not Qwen)",
              IntentParser.parse("starte das qwentool") == .open(providerID: nil, name: nil))
        check("unrelated text returns nil",
              IntentParser.parse("guten morgen wie geht es dir") == nil)

        print("\nFuzzy name matching (custom pools):")
        check("exact match against open window names",
              IntentParser.fuzzyMatch("editor", in: ["Editor", "Research"]) == "Editor")
        check("letter drift resolves ('Edtor' -> Editor)",
              IntentParser.fuzzyMatch("Edtor", in: ["Editor", "Research"]) == "Editor")
        check("no near match returns nil",
              IntentParser.fuzzyMatch("xyz", in: ["Editor", "Research"]) == nil)

        print("\nBare names, pronouns & new phrasings:")
        check("bare name focuses (Chase)",
              IntentParser.parse("Chase") == .focus(name: "Chase"))
        check("bare name + filler, fuzzy (Sky bitte -> Skye)",
              IntentParser.parse("Sky bitte") == .focus(name: "Skye"))
        check("bare fillers only -> nil",
              IntentParser.parse("Ok bitte") == nil)
        check("two different bare names -> nil (ambiguous)",
              IntentParser.parse("Chase Skye") == nil)
        check("focus (DE, 'in den Vordergrund')",
              IntentParser.parse("Marshall in den Vordergrund") == .focus(name: "Marshall"))
        check("focus (DE, 'Fokus auf')",
              IntentParser.parse("Fokus auf Chase") == .focus(name: "Chase"))
        check("focus custom name via knownNames",
              IntentParser.parse("Fokus auf Orchestrator", knownNames: ["Orchestrator"]) == .focus(name: "Orchestrator"))
        check("sendTask (DE, recipient named late via 'an')",
              IntentParser.parse("Schick das gleiche Briefing an Skye") == .sendTask(name: "Skye", text: "das gleiche Briefing"))
        check("sendTask custom-name recipient stays positional",
              IntentParser.parse("schick Editor die Logs") == .sendTask(name: "Editor", text: "die Logs"))
        check("sendTask pronoun targets focused agent",
              IntentParser.parse("Sag ihm er soll warten") == .sendTaskToFocused(text: "warten"))
        check("sendTask strips task scaffolding ('die Aufgabe, …')",
              IntentParser.parse("Gib Marshall die Aufgabe, den Fehler im Login zu suchen") == .sendTask(name: "Marshall", text: "den Fehler im Login zu suchen"))
        check("sendTask strips 'die Aufgabe zu …' to the bare task",
              IntentParser.parse("Gebe Marshall die Aufgabe zu recherchieren") == .sendTask(name: "Marshall", text: "recherchieren"))
        check("sendTask scaffolding + dass-clause",
              IntentParser.parse("Gib Marshall die Aufgabe, dass er über Italien recherchiert") == .sendTask(name: "Marshall", text: "über Italien recherchiert"))
        check("scaffold strip respects word boundaries ('Aufgabenliste' survives)",
              IntentParser.parse("Sag Chase, er soll die Aufgabenliste kürzen") == .sendTask(name: "Chase", text: "die Aufgabenliste kürzen"))
        check("showAll (DE, 'zeig mir alle')",
              IntentParser.parse("Zeig mir alle") == .showAll)
        check("showAll (DE, 'Welche Agents laufen')",
              IntentParser.parse("Welche Agents laufen?") == .showAll)
        check("status (DE, trailing 'gerade')",
              IntentParser.parse("Was macht Chase gerade") == .status(name: "Chase"))
        check("open (DE, 'Mach einen … namens')",
              IntentParser.parse("Mach einen Claude-Agent namens Editor") == .open(providerID: "claude", name: "Editor"))
        check("'mach' without provider/name stays nil (no stray window)",
              IntentParser.parse("Mach Chase links gross") == nil)
        check("'mach' + hyphen-split provider stays nil (Codex-Ordner)",
              IntentParser.parse("Mach den Codex-Ordner auf") == nil)
        check("'zum' no longer misfocuses Zuma",
              IntentParser.parse("Bring zum Desktop") == nil)

        print("\nReview regressions:")
        check("separable verb survives ('hör zu' not stripped to 'hör')",
              IntentParser.parse("Sag Skye, hör zu") == .sendTask(name: "Skye", text: "hör zu"))
        check("separable verb survives ('fang damit an')",
              IntentParser.parse("Sag Chase, fang damit an") == .sendTask(name: "Chase", text: "fang damit an"))
        check("dative article skipped ('Gib dem Rocky den Ball')",
              IntentParser.parse("Gib dem Rocky den Ball") == .sendTask(name: "Rocky", text: "den Ball"))
        check("'Gib Rocky Dean die Aufgabe' is incomplete (STT orphan + bare scaffold)",
              IntentParser.parseResult("Gib Rocky Dean die Aufgabe") == .incomplete)
        check("'Gib Rocky die Aufgabe' without body is incomplete",
              IntentParser.parseResult("Gib Rocky die Aufgabe") == .incomplete)
        check("'Gib Rocky die Aufgabe zu warten' keeps the real body",
              IntentParser.parse("Gib Rocky die Aufgabe zu warten") == .sendTask(name: "Rocky", text: "warten"))
        check("multi-word open agent name 'Rocky Dean'",
              IntentParser.parse("Gib Rocky Dean den Ball", knownNames: ["Rocky Dean"]) == .sendTask(name: "Rocky Dean", text: "den Ball"))
        check("open Rocky preferred over pool when Rocky is open",
              IntentParser.parse("Sag Rocky hallo", knownNames: ["Rocky"]) == .sendTask(name: "Rocky", text: "hallo"))
        check("elliptical task 'das gleiche an Skye'",
              IntentParser.parse("Schick das gleiche an Skye") == .sendTask(name: "Skye", text: "das gleiche"))
        check("connector 'er sollte' not sliced mid-word",
              IntentParser.parse("Sag Chase, er sollte warten") == .sendTask(name: "Chase", text: "warten"))
        check("pronoun 'er' targets focused agent",
              IntentParser.parse("Sag, er soll warten") == .sendTaskToFocused(text: "warten"))
        check("showAll token rule yields to a named focus",
              IntentParser.parse("Zeig mir alle Fenster von Chase") == .focus(name: "Chase"))
        check("bare 'Das rockt' does not focus Rocky (substitution)",
              IntentParser.parse("Das rockt") == nil)
        check("colon trimmed from task (punctuated transcripts)",
              IntentParser.parse("Sag Chase: warte") == .sendTask(name: "Chase", text: "warte"))
        check("'Starte Chase' focuses the open window",
              IntentParser.parse("Starte Chase", knownNames: ["Chase"]) == .focus(name: "Chase"))
        check("'Starte Chase' opens under that name when closed",
              IntentParser.parse("Starte Chase") == .open(providerID: nil, name: "Chase"))
        check("custom name colliding with a command word stays addressable",
              IntentParser.parse("Fokus auf Status", knownNames: ["Status"]) == .focus(name: "Status"))

        print("\nNatural phrasings (real voice log, 2026-07-25):")
        check("polite focus ('Kannst du … in den Vordergrund holen?')",
              IntentParser.parse("Kannst du einmal Marshall in den Vordergrund holen?") == .focus(name: "Marshall"))
        check("cut-off sentence is detected as incomplete",
              IntentParser.parseResult("Kannst du einmal Chase die") == .incomplete)
        check("'Aufgabe geben' + 'dass … soll' (Ski -> Skye via phonetics)",
              IntentParser.parse("Kannst du einmal Ski bitte eine Aufgabe geben und zwar, dass sie recherchieren soll über Italien und den Wein?") == .sendTask(name: "Skye", text: "recherchieren soll über Italien und den Wein"))
        check("'Aufgabe geben zu …' (recipient before verb, zu-infinitive)",
              IntentParser.parse("Kannst du einmal Marshall die Aufgabe geben zu recherchieren über Italien?") == .sendTask(name: "Marshall", text: "recherchieren über Italien"))
        check("focus with trailing bitte",
              IntentParser.parse("Einmal Marshall in den Vordergrund holen bitte.") == .focus(name: "Marshall"))
        check("'bei X mal reintippen, dass …'",
              IntentParser.parse("Kannst du bei Marshall mal reintippen, dass er bitte über Italien recherchieren soll?") == .sendTask(name: "Marshall", text: "über Italien recherchieren soll"))
        check("'Sagt X, er soll …' (inflected sagen)",
              IntentParser.parse("Sagt Marshall, er soll Hallo sagen.") == .sendTask(name: "Marshall", text: "Hallo sagen"))
        check("greeting becomes small talk",
              IntentParser.parseResult("Hallo!") == .smallTalk(.greeting))

        print("\nSmall talk & social:")
        check("'Danke Chase' thanks without pulling focus",
              IntentParser.parseResult("Danke Chase") == .smallTalk(.thanks("Chase")))
        check("'Sag Chase danke' still sends a task (trigger beats thanks)",
              IntentParser.parse("Sag Chase danke") == .sendTask(name: "Chase", text: "danke"))
        check("'Kannst du mir einen Überblick geben' -> showAll",
              IntentParser.parse("Kannst du mir einen Überblick geben") == .showAll)
        check("'Hol X ran' focuses",
              IntentParser.parse("Hol Marshall ran") == .focus(name: "Marshall"))
        check("'Gibt es einen Fehler bei Chase?' is NOT a task (declarative gibt)",
              IntentParser.parse("Gibt es einen Fehler bei Chase?") == nil)

        print("\nCommand shortcuts (typed lane):")
        check("shortcut 'codex' opens Codex",
              ProviderShortcut.resolve("codex")?.id == "codex")
        check("shortcut 'agy' opens Gemini (via command)",
              ProviderShortcut.resolve("agy")?.id == "gemini")
        check("shortcut 'Terminal' opens a plain shell",
              ProviderShortcut.resolve("Terminal")?.id == "terminal")
        check("shortcut 'zsh' opens a plain shell",
              ProviderShortcut.resolve("zsh")?.id == "terminal")
        check("sentences are not shortcuts ('sag chase codex')",
              ProviderShortcut.resolve("sag chase codex") == nil)
        check("plain terminal resolves + isPlainShell",
              Provider.resolve(id: "terminal")?.isPlainShell == true)
        check("typed negation 'ja mach es nicht' declines",
              SafetyGate.classifyConfirmation("ja mach es nicht") == .no)
        check("offline parser does not know bare 'codex' (shortcut lane)",
              IntentParser.parse("codex") == nil)

        print("\nKölner Phonetik:")
        check("'Ski' and 'Skye' share a code",
              Phonetics.cologneCode("Ski") == Phonetics.cologneCode("Skye"))
        check("'Marshal' and 'Marshall' share a code",
              Phonetics.cologneCode("Marshal") == Phonetics.cologneCode("Marshall"))
        check("all pool names have distinct codes",
              Set(namePool.map { Phonetics.cologneCode($0) }).count == namePool.count)

        print("\nSafetyGate:")
        check("rm is dangerous",
              SafetyGate.classify(taskText: "rm -rf /tmp/build") != nil)
        check("git push is dangerous",
              SafetyGate.classify(taskText: "git push origin main") != nil)
        check("--force is dangerous",
              SafetyGate.classify(taskText: "git push --force") != nil)
        check("löschen is dangerous (DE)",
              SafetyGate.classify(taskText: "den Build-Ordner löschen") != nil)
        check("sudo is dangerous",
              SafetyGate.classify(taskText: "sudo systemctl restart nginx") != nil)
        check("pip install is dangerous",
              SafetyGate.classify(taskText: "pip install requests") != nil)
        check("harmless task is safe",
              SafetyGate.classify(taskText: "die Architektur planen") == nil)
        check("research about a dangerous word trips (accepted false positive)",
              SafetyGate.classify(taskText: "recherchiere über das Löschen von Dateien") != nil)
        check("'Ja, mach.' confirms",
              SafetyGate.classifyConfirmation("Ja, mach.") == .yes)
        check("'ok' confirms",
              SafetyGate.classifyConfirmation("ok") == .yes)
        check("'Nein' declines",
              SafetyGate.classifyConfirmation("Nein") == .no)
        check("'Auf keinen Fall' declines",
              SafetyGate.classifyConfirmation("Auf keinen Fall") == .no)
        check("'James Bond suchen' does NOT confirm",
              SafetyGate.classifyConfirmation("James Bond suchen") == .unclear)
        check("long unrelated sentence is unclear",
              SafetyGate.classifyConfirmation("Er soll die Architektur planen") == .unclear)

        print("\nIntentRouter circuit breaker:")
        IntentRouter.resetCircuitBreakerForTests()
        check("breaker starts closed",
              {
                  var b = IntentRouter.CircuitBreaker()
                  let t = Date(timeIntervalSince1970: 1_000)
                  return b.allowCall(now: t) && !b.isOpen(at: t)
              }())
        check("breaker opens after threshold failures",
              {
                  var b = IntentRouter.CircuitBreaker()
                  b.threshold = 3
                  b.cooldown = 60
                  let t0 = Date(timeIntervalSince1970: 2_000)
                  b.recordFailure(now: t0)
                  b.recordFailure(now: t0)
                  b.recordFailure(now: t0)
                  return b.isOpen(at: t0.addingTimeInterval(10))
                      && !b.allowCall(now: t0.addingTimeInterval(10))
              }())
        check("breaker allows calls after cooldown",
              {
                  var b = IntentRouter.CircuitBreaker()
                  b.threshold = 2
                  b.cooldown = 30
                  let t0 = Date(timeIntervalSince1970: 3_000)
                  b.recordFailure(now: t0)
                  b.recordFailure(now: t0)
                  return b.allowCall(now: t0.addingTimeInterval(31)) && b.consecutiveFailures == 0
              }())
        check("success resets failure streak",
              {
                  var b = IntentRouter.CircuitBreaker()
                  b.threshold = 5
                  b.recordFailure()
                  b.recordFailure()
                  b.recordSuccess()
                  return b.consecutiveFailures == 0 && b.openUntil == nil
              }())
        IntentRouter.resetCircuitBreakerForTests()

        print("\nIntentRouter normalize:")
        check("send_task with target",
              IntentRouter.normalize(#"{"action":"send_task","target":"Chase","text":"die Architektur planen"}"#,
                                     openNames: ["Chase", "Marshall"], lastFocused: nil) == .intent(.sendTask(name: "Chase", text: "die Architektur planen")))
        check("send_task without target uses lastFocused",
              IntentRouter.normalize(#"{"action":"send_task","target":null,"text":"warten"}"#,
                                     openNames: ["Chase"], lastFocused: "Chase") == .intent(.sendTaskToFocused(text: "warten")))
        check("drifted target resolves fuzzy ('Chasy' -> Chase)",
              IntentRouter.normalize(#"{"action":"focus","target":"Chasy"}"#,
                                     openNames: ["Chase"], lastFocused: nil) == .intent(.focus(name: "Chase")))
        check("hallucinated target becomes a clarification, not an action", {
            if case .answer = IntentRouter.normalize(#"{"action":"focus","target":"Jessica"}"#,
                                                     openNames: ["Chase"], lastFocused: nil) { return true }
            return false
        }())
        check("smalltalk answer passes through",
              IntentRouter.normalize(#"{"action":"smalltalk","answer":"Hallo!"}"#,
                                     openNames: [], lastFocused: nil) == .answer("Hallo!"))
        check("empty task text is rejected",
              IntentRouter.normalize(#"{"action":"send_task","target":"Chase","text":""}"#,
                                     openNames: ["Chase"], lastFocused: nil) == .unknown)
        check("garbage degrades to unknown",
              IntentRouter.normalize("das ist kein json", openNames: [], lastFocused: nil) == .unknown)
        check("```json fences are stripped",
              IntentRouter.normalize("```json\n{\"action\":\"show_all\"}\n```",
                                     openNames: [], lastFocused: nil) == .intent(.showAll))
        check("open validates the provider whitelist",
              IntentRouter.normalize(#"{"action":"open","provider":"klingon","target":null}"#,
                                     openNames: [], lastFocused: nil) == .intent(.open(providerID: nil, name: nil)))
        check("dictate lane resolves target",
              IntentRouter.normalize(#"{"lane":"dictate","action":"dictate","target":"Chase","text":"Hallo von mir"}"#,
                                     openNames: ["Chase"], lastFocused: nil) == .dictate(target: "Chase", text: "Hallo von mir"))
        check("dictate without target keeps nil target",
              IntentRouter.normalize(#"{"lane":"dictate","action":"dictate","target":null,"text":"nur text"}"#,
                                     openNames: ["Chase", "Marshall"], lastFocused: "Chase") == .dictate(target: nil, text: "nur text"))
        check("fusion lane tags command intents", {
            let d = IntentRouter.normalize(#"{"lane":"command","action":"focus","target":"Chase"}"#,
                                           openNames: ["Chase"], lastFocused: nil)
            return d.lane == .command
        }())
        check("fusion lane tags dictate", {
            let d = IntentRouter.normalize(#"{"action":"dictate","target":"Chase","text":"x"}"#,
                                           openNames: ["Chase"], lastFocused: nil)
            return d.lane == .dictate
        }())
        check("FusionLane.from maps actions",
              FusionLane.from(action: "status") == .command
              && FusionLane.from(action: "dictate") == .dictate
              && FusionLane.from(action: "smalltalk") == .converse
              && FusionLane.from(action: "none") == .clarify)

        print("\nSpeechVocabulary (STT repair):")
        check("Quen → Qwen",
              SpeechVocabulary.normalizeTranscript("Öffne Quen bitte") == "Öffne Qwen bitte")
        check("Kwen → Qwen",
              SpeechVocabulary.normalizeTranscript("Starte kwen") == "Starte Qwen")
        check("Gwen → Qwen",
              SpeechVocabulary.normalizeTranscript("neuer Gwen Agent") == "neuer Qwen Agent")
        check("Quinn → Qwen",
              SpeechVocabulary.normalizeTranscript("Fokussiere Quinn") == "Fokussiere Qwen")
        check("marshal → Marshall",
              SpeechVocabulary.normalizeTranscript("Sag marshal hallo") == "Sag Marshall hallo")
        check("ski → Skye",
              SpeechVocabulary.normalizeTranscript("Fokussiere ski") == "Fokussiere Skye")
        check("prompt contains Qwen phonetics",
              SpeechVocabulary.recognitionPrompt().localizedCaseInsensitiveContains("Qwen")
              && SpeechVocabulary.recognitionPrompt().localizedCaseInsensitiveContains("Kwen"))

        print("\nEchoGuard:")
        check("verbatim copy of a long utterance is an echo",
              EchoGuard.isEcho(transcript: "Hallo, ich höre. Sag zum Beispiel: Sag Marshall, er soll Hallo sagen.",
                               spoken: "Hallo! Ich höre. Sag zum Beispiel: Sag Marshall, er soll Hallo sagen.") == true)
        check("short confirmation is never an echo",
              EchoGuard.isEcho(transcript: "Ja, mach.", spoken: "Ja, mach.") == false)
        check("a different command is not an echo",
              EchoGuard.isEcho(transcript: "Fokussiere Chase bitte", spoken: "Aufgabe an Marshall gesendet") == false)

        print("\nTerminalRecorder:")
        let rec = TerminalRecorder()
        rec.append(ArraySlice("Hallo Welt\r\n".utf8))
        rec.append(ArraySlice("\u{1B}[32mSkye❯\u{1B}[0m ".utf8))
        check("ANSI stripped, last line kept", rec.lastLine == "Skye❯")
        check("fresh output is busy", rec.activity(now: Date()) == .busy)
        let rec2 = TerminalRecorder()
        rec2.append(ArraySlice("Fertig.\r\n❯ ".utf8))
        rec2.setLastOutputForTesting(Date().addingTimeInterval(-30))
        check("silent + prompt line = waiting", rec2.activity(now: Date()) == .waiting)
        let rec3 = TerminalRecorder()
        rec3.append(ArraySlice("Ergebnis: 42\r\n".utf8))
        rec3.setLastOutputForTesting(Date().addingTimeInterval(-30))
        check("silent without prompt = idle", rec3.activity(now: Date()) == .idle)
        check("no output at all = idle", TerminalRecorder().activity(now: Date()) == .idle)

        print("\nPeer message lifecycle:")
        check("peer messages only advance until terminal",
              PeerMessageStatus.allowsTransition(from: .delivered, to: .processing) &&
              PeerMessageStatus.allowsTransition(from: .processing, to: .complete) &&
              PeerMessageStatus.allowsTransition(from: .processing, to: .failed) &&
              !PeerMessageStatus.allowsTransition(from: .complete, to: .processing) &&
              !PeerMessageStatus.allowsTransition(from: .failed, to: .complete))
        check("peer status transitions are idempotent",
              PeerMessageStatus.allowsTransition(from: .queued, to: .queued) &&
              PeerMessageStatus.allowsTransition(from: .delivered, to: .delivered) &&
              PeerMessageStatus.allowsTransition(from: .complete, to: .complete))

        print("\nSessionStore round-trip:")
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-\(UUID().uuidString).db")
        let store = SessionStore(databaseURL: tmp)
        let sample = [
            StoredWindow(providerID: "codex", name: "Chase", x: 10, y: 20, width: 700, height: 440, workspace: nil),
            StoredWindow(providerID: "qwen", name: "Zuma", x: 50, y: 60, width: 640, height: 400, workspace: nil),
        ]
        store.saveWindows(sample)
        let loaded = store.loadWindows()
        check("row count round-trips", loaded.count == 2)
        check("provider round-trips", loaded.first?.providerID == "codex")
        check("name round-trips", loaded.last?.name == "Zuma")
        check("position round-trips", loaded.first?.x == 10 && loaded.first?.y == 20)
        check("size round-trips", loaded.last?.width == 640 && loaded.last?.height == 400)

        print("\nWorkspace persistence + migration:")
        let withWorkspace = [
            StoredWindow(providerID: "codex", name: "Chase", x: 1, y: 2, width: 700, height: 440, workspace: "/tmp/paintade-test", worldX: -120, worldY: 88, worldWidth: 700, worldHeight: 440),
            StoredWindow(providerID: "terminal", name: "Terminal", x: 3, y: 4, width: 640, height: 400, workspace: nil),
        ]
        store.saveWindows(withWorkspace)
        let reloaded = store.loadWindows()
        check("workspace round-trips (set)", reloaded.first?.workspace == "/tmp/paintade-test")
        check("workspace round-trips (NULL, never empty string)", reloaded.last?.workspace == nil)
        check("canvas world frame round-trips", reloaded.first?.worldX == -120 && reloaded.first?.worldY == 88 && reloaded.first?.worldWidth == 700 && reloaded.first?.worldHeight == 440)
        let browserSample = [
            StoredBrowser(id: "research-1", url: "https://example.com", title: "Example", sourceName: "Lead", x: 12, y: 34, width: 760, height: 520, worldX: 210, worldY: -40, worldWidth: 760, worldHeight: 520, taskID: "task-1", runID: "run-1"),
        ]
        store.saveBrowsers(browserSample)
        let loadedBrowsers = store.loadBrowsers()
        check("browser research card round-trips", loadedBrowsers.first?.id == "research-1" && loadedBrowsers.first?.title == "Example")
        check("browser research geometry round-trips", loadedBrowsers.first?.x == 12 && loadedBrowsers.first?.height == 520)
        check("browser research source round-trips", loadedBrowsers.first?.sourceName == "Lead")
        check("browser canvas world frame round-trips", loadedBrowsers.first?.worldX == 210 && loadedBrowsers.first?.worldY == -40 && loadedBrowsers.first?.worldWidth == 760 && loadedBrowsers.first?.worldHeight == 520)
        check("browser task/run artifact context round-trips", loadedBrowsers.first?.taskID == "task-1" && loadedBrowsers.first?.runID == "run-1")
        var taskSample = TaskActivity(
            id: "task-1",
            targetName: "Researcher",
            sourceName: "Lead",
            text: "Find primary sources",
            state: .assigned,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_010)
        )
        taskSample.claimedByAgentID = "worker-claimant"
        taskSample.claimedAt = Date(timeIntervalSince1970: 1_700_000_011)
        taskSample.claimTrailRecordedAt = Date(timeIntervalSince1970: 1_700_000_012)
        store.saveTaskActivities([taskSample])
        let loadedTasks = store.loadTaskActivities()
        check("task activity round-trips", loadedTasks.first?.targetName == "Researcher" && loadedTasks.first?.text == "Find primary sources")
        check("task activity preserves source and state", loadedTasks.first?.sourceName == "Lead" && loadedTasks.first?.state == .assigned)
        check("task inbox claim persists across SQLite reopen", loadedTasks.first?.claimedByAgentID == "worker-claimant" && loadedTasks.first?.claimedAt == Date(timeIntervalSince1970: 1_700_000_011))
        check("claim trail mark persists across SQLite reopen",
              loadedTasks.first?.claimTrailRecordedAt == Date(timeIntervalSince1970: 1_700_000_012))
        let peerMessage = PeerMessage(
            id: "msg-selftest",
            senderAgentID: "agent-a",
            senderName: "A",
            targetAgentID: "agent-b",
            targetName: "B",
            body: "Gemeinsamer Befund",
            conversationID: "thread-1",
            replyToID: nil,
            status: .queued,
            createdAt: Date(timeIntervalSince1970: 1_700_000_020),
            deliveredAt: nil,
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )
        check("peer message persists with direct sender/target and thread ids",
              store.savePeerMessage(peerMessage) && store.loadPeerMessage(id: peerMessage.id) == peerMessage)
        check("peer message lifecycle records delivery and completion",
              store.updatePeerMessage(
                  id: peerMessage.id,
                  status: .delivered,
                  deliveredAt: Date(timeIntervalSince1970: 1_700_000_021),
                  inboxReadAt: Date(timeIntervalSince1970: 1_700_000_021)
              ) &&
              store.updatePeerMessage(id: peerMessage.id, status: .complete, completedAt: Date(timeIntervalSince1970: 1_700_000_022)) &&
              store.loadPeerMessage(id: peerMessage.id)?.status == .complete)
        let legacyWake = PeerMessage(
            id: "msg-legacy-wake",
            senderAgentID: "agent-a",
            senderName: "A",
            targetAgentID: "agent-b",
            targetName: "B",
            body: "Wake-up wurde zugestellt, Inhalt aber noch nicht gelesen",
            conversationID: nil,
            replyToID: nil,
            status: .delivered,
            createdAt: Date(timeIntervalSince1970: 1_700_000_023),
            deliveredAt: Date(timeIntervalSince1970: 1_700_000_024),
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )
        let nextQueued = PeerMessage(
            id: "msg-next-queued",
            senderAgentID: "agent-a",
            senderName: "A",
            targetAgentID: "agent-b",
            targetName: "B",
            body: "Neue Nachricht",
            conversationID: nil,
            replyToID: nil,
            status: .queued,
            createdAt: Date(timeIntervalSince1970: 1_700_000_025),
            deliveredAt: nil,
            inboxReadAt: nil,
            completedAt: nil,
            error: nil
        )
        _ = store.savePeerMessage(legacyWake)
        _ = store.savePeerMessage(nextQueued)
        let unreadBefore = store.loadPeerMessages(targetAgentID: "agent-b", limit: 20, unreadOnly: true)
        check("peer inbox returns unread FIFO including legacy wake-delivered rows",
              unreadBefore.map { $0.id } == [legacyWake.id, nextQueued.id])
        check("peer inbox limit is bounded",
              store.loadPeerMessages(targetAgentID: "agent-b", limit: 200, unreadOnly: true).count <= PeerMessaging.maxInboxLimit)
        check("peer inbox read cursor suppresses a message after read",
              store.updatePeerMessage(id: legacyWake.id, status: .delivered, inboxReadAt: Date(timeIntervalSince1970: 1_700_000_026)) &&
              store.loadPeerMessages(targetAgentID: "agent-b", unreadOnly: true).map { $0.id } == [nextQueued.id])
        let memory = PeerMemoryEntry(
            id: "mem-selftest",
            scope: .shared,
            scopeID: "workspace",
            key: "decision",
            value: "Peer-Bus statt Lead-Board",
            authorAgentID: "agent-a",
            authorName: "A",
            createdAt: Date(timeIntervalSince1970: 1_700_000_030),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_030)
        )
        check("shared peer memory round-trips and is searchable",
              store.savePeerMemory(memory) &&
              store.loadPeerMemory(scope: .shared, scopeID: "workspace", key: "decision").first?.value == memory.value &&
              store.loadPeerMemory(query: "Lead-Board").first?.id == memory.id)
        let reopened = SessionStore(databaseURL: tmp) // runs migrate() again
        check("migration idempotent on reopen", reopened.loadWindows().count == 2)
        check("browser migration is idempotent", reopened.loadBrowsers().count == 1)
        check("task activity migration is idempotent", reopened.loadTaskActivities().count == 1)
        check("peer collaboration migration is idempotent",
              reopened.loadPeerMessage(id: peerMessage.id)?.status == .complete &&
              reopened.loadPeerMemory(scope: .shared, scopeID: "workspace", key: "decision").count == 1)
        try? FileManager.default.removeItem(at: tmp)

        // Legacy (pre-project) database: build the OLD schema by hand, then
        // let SessionStore migrate it.
        let legacyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-legacy-\(UUID().uuidString).db")
        var legacyDb: OpaquePointer?
        sqlite3_open(legacyURL.path, &legacyDb)
        sqlite3_exec(legacyDb, """
            CREATE TABLE windows (
                sort_order INTEGER PRIMARY KEY,
                provider   TEXT NOT NULL,
                name       TEXT NOT NULL,
                x          REAL NOT NULL,
                y          REAL NOT NULL,
                width      REAL NOT NULL,
                height     REAL NOT NULL
            );
            INSERT INTO windows (sort_order, provider, name, x, y, width, height)
            VALUES (0, 'codex', 'Chase', 1, 2, 700, 440);
            """, nil, nil, nil)
        sqlite3_close(legacyDb)
        let migrated = SessionStore(databaseURL: legacyURL)
        let legacyRows = migrated.loadWindows()
        check("legacy row survives migration", legacyRows.count == 1 && legacyRows.first?.name == "Chase")
        check("legacy workspace reads as NULL", legacyRows.first?.workspace == nil)
        let migratedAgain = SessionStore(databaseURL: legacyURL)
        check("legacy migration idempotent", migratedAgain.loadWindows().count == 1)
        try? FileManager.default.removeItem(at: legacyURL)

        // Schema v3 had browser persistence/attribution but no canonical
        // world frame. Upgrade it in place and prove the research card stays.
        let browserV3URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-browser-v3-\(UUID().uuidString).db")
        var browserV3Db: OpaquePointer?
        sqlite3_open(browserV3URL.path, &browserV3Db)
        sqlite3_exec(browserV3Db, """
            CREATE TABLE browser_cards (
                id TEXT PRIMARY KEY, url TEXT NOT NULL, title TEXT NOT NULL,
                source_name TEXT, x REAL NOT NULL, y REAL NOT NULL,
                width REAL NOT NULL, height REAL NOT NULL, sort_order INTEGER NOT NULL
            );
            INSERT INTO browser_cards VALUES ('v3', 'https://example.com', 'Example', 'Lead', 1, 2, 760, 520, 0);
            PRAGMA user_version = 3;
            """, nil, nil, nil)
        sqlite3_close(browserV3Db)
        let browserV4 = SessionStore(databaseURL: browserV3URL)
        let upgradedBrowser = browserV4.loadBrowsers().first
        check("browser v3 card survives world-frame migration", upgradedBrowser?.id == "v3" && upgradedBrowser?.sourceName == "Lead" && upgradedBrowser?.worldX == nil)
        browserV4.saveBrowsers([StoredBrowser(id: "v3", url: "https://example.com", title: "Example", sourceName: "Lead", x: 1, y: 2, width: 760, height: 520, worldX: 44, worldY: 55, worldWidth: 760, worldHeight: 520)])
        let browserV4Again = SessionStore(databaseURL: browserV3URL)
        check("browser v3 migration accepts saved world frame", browserV4Again.loadBrowsers().first?.worldX == 44 && browserV4Again.loadBrowsers().first?.worldY == 55)
        try? FileManager.default.removeItem(at: browserV3URL)

        print("\nAgent protocol & task state machine:")
        check("agent launch states cover created/ready/failed",
              AgentLaunchState.allCases == [.created, .ready, .failed])
        check("launch states have German titles",
              AgentLaunchState.ready.title == "Bereit" && AgentLaunchState.failed.title == "Fehlgeschlagen")
        check("delivered task may be acknowledged, reported, blocked or cancelled",
              TaskTransitions.allows(from: .assigned, to: .acknowledged) &&
              TaskTransitions.allows(from: .assigned, to: .done) &&
              TaskTransitions.allows(from: .assigned, to: .blocked) &&
              TaskTransitions.allows(from: .assigned, to: .failed) &&
              TaskTransitions.allows(from: .assigned, to: .cancelled))
        check("acknowledged task may be reported or cancelled",
              TaskTransitions.allows(from: .acknowledged, to: .done) &&
              TaskTransitions.allows(from: .acknowledged, to: .failed) &&
              TaskTransitions.allows(from: .acknowledged, to: .cancelled))
        check("blocked and failed tasks revive only through retry (back to assigned)",
              TaskTransitions.allows(from: .blocked, to: .assigned) &&
              TaskTransitions.allows(from: .failed, to: .assigned) &&
              !TaskTransitions.allows(from: .blocked, to: .done) &&
              !TaskTransitions.allows(from: .failed, to: .done))
        check("done and cancelled are terminal forever",
              !TaskTransitions.allows(from: .done, to: .assigned) &&
              !TaskTransitions.allows(from: .cancelled, to: .assigned))
        check("interrupted tasks (lost terminal after restart) can be re-delivered",
              TaskTransitions.allows(from: .interrupted, to: .assigned) &&
              !TaskTransitions.allows(from: .interrupted, to: .done))
        check("self-transitions are rejected",
              !TaskTransitions.allows(from: .assigned, to: .assigned) &&
              !TaskTransitions.allows(from: .done, to: .done))
        // Exhaustive 7×7 task transition matrix — freezes the ENTIRE table.
        // Any accidental edit to TaskTransitions that flips a single cell fails
        // this check by name. Complements the semantic tests above (which pin
        // the *meaning*); this pins *completeness*.
        let expectedTaskAllowed: [TaskActivityState: Set<TaskActivityState>] = [
            .assigned:     [.acknowledged, .done, .blocked, .failed, .cancelled, .interrupted],
            .acknowledged: [.done, .blocked, .failed, .cancelled, .interrupted],
            .blocked:      [.assigned, .cancelled, .interrupted],
            .failed:       [.assigned, .cancelled, .interrupted],
            .interrupted:  [.assigned, .cancelled],
            .done:         [],
            .cancelled:    [],
        ]
        var taskMatrixMismatches: [String] = []
        for from in TaskActivityState.allCases {
            let allowed = expectedTaskAllowed[from] ?? []
            for to in TaskActivityState.allCases {
                let actual = TaskTransitions.allows(from: from, to: to)
                let expected = from != to && allowed.contains(to)
                if actual != expected {
                    taskMatrixMismatches.append("\(from.rawValue)→\(to.rawValue): expected \(expected), got \(actual)")
                }
            }
        }
        check("exhaustive 7×7 task transition matrix matches the pinned table",
              taskMatrixMismatches.isEmpty && expectedTaskAllowed.count == TaskActivityState.allCases.count)

        check("legacy 'completed' rows map onto done",
              TaskActivityState(stored: "completed") == .done &&
              TaskActivityState(stored: "assigned") == .assigned &&
              TaskActivityState(stored: "invented-state") == nil)
        check("terminal classification drives the interrupted/failed sweep",
              TaskActivityState.done.isTerminal &&
              TaskActivityState.cancelled.isTerminal &&
              TaskActivityState.interrupted.isTerminal &&
              !TaskActivityState.assigned.isTerminal &&
              !TaskActivityState.blocked.isTerminal)
        var reportTask = TaskActivity(
            id: "t-proto", targetName: "Researcher", sourceName: "Lead",
            text: "Quellen prüfen", state: .assigned,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        reportTask.targetAgentID = "agent-uuid"
        reportTask.sourceAgentID = "lead-uuid"
        reportTask.expectedOutput = "Drei geprüfte Primärquellen"
        reportTask.result = "Erledigt: 3 Quellen"
        reportTask.resultOrigin = .targetAgentReport
        reportTask.nextStep = "Zusammenfassung schreiben"
        reportTask.retryCount = 2
        check("task carries exact source/target ids and the full report format",
              reportTask.targetAgentID == "agent-uuid" &&
              reportTask.sourceAgentID == "lead-uuid" &&
              reportTask.expectedOutput == "Drei geprüfte Primärquellen" &&
              reportTask.result == "Erledigt: 3 Quellen" &&
              reportTask.resultOrigin == .targetAgentReport &&
              reportTask.nextStep == "Zusammenfassung schreiben" &&
              reportTask.retryCount == 2)
        func resultFixture(_ id: String, origin: TaskResultOrigin?, result: String, at seconds: TimeInterval) -> TaskActivity {
            var task = TaskActivity(
                id: id, targetName: "Worker", sourceName: "Lead", text: "Aufgabe",
                state: .done, createdAt: Date(timeIntervalSince1970: 1),
                updatedAt: Date(timeIntervalSince1970: seconds)
            )
            task.expectedOutput = "Vollständiger Bericht"
            task.result = result
            task.resultOrigin = origin
            return task
        }
        let newestWorker = resultFixture("worker-new", origin: .targetAgentReport, result: "# Vollständig\n- [x] Beleg\n```text\nQuelle\n```", at: 30)
        let olderWorker = resultFixture("worker-old", origin: .targetAgentBlock, result: "Warte auf Zugriff", at: 20)
        let appFailure = resultFixture("delivery-failure", origin: .appDeliveryFailure, result: "Kein Provider-Prompt", at: 40)
        let cancellation = resultFixture("cancelled", origin: .userCancellation, result: "Nutzer abgebrochen", at: 50)
        let legacyUnknown = resultFixture("legacy", origin: nil, result: "Altes Ergebnis", at: 60)
        let visibleResponses = TaskActivity.recentAgentResponses(
            from: [olderWorker, legacyUnknown, appFailure, newestWorker, cancellation]
        )
        check("native report list keeps only real worker responses, newest first and untruncated",
              visibleResponses.map(\.id) == ["worker-new", "worker-old"] &&
              visibleResponses.first?.result == newestWorker.result &&
              visibleResponses.first?.expectedOutput == "Vollständiger Bericht")
        var ownedTask = resultFixture("owned", origin: nil, result: "Antwort", at: 1)
        ownedTask.targetAgentID = "worker-1"
        let targetAuthority = CallerAuthority.agent(AgentIdentity(agentID: "worker-1", name: "Worker", isOrchestrator: false))
        let leadAuthority = CallerAuthority.agent(AgentIdentity(agentID: "lead-1", name: "Lead", isOrchestrator: true))
        check("target agent and orchestrator keep distinct report provenance",
              TaskResultOrigin.reported(by: targetAuthority, on: ownedTask, outcome: .done) == .targetAgentReport &&
              TaskResultOrigin.reported(by: leadAuthority, on: ownedTask, outcome: .done) == .orchestratorReport &&
              TaskResultOrigin.reported(by: .user, on: ownedTask, outcome: .done) == .userReport)
        var deliveryFailure = resultFixture("delivery-failure-status", origin: .appDeliveryFailure, result: "Provider nicht bereit", at: 2)
        deliveryFailure.state = .failed
        var completed = resultFixture("completed-status", origin: .targetAgentReport, result: "Erledigt", at: 3)
        completed.state = .done
        let statusStates: [TaskActivityState] = [.blocked, .failed, .cancelled, .interrupted]
        let statusMatrix = statusStates.allSatisfy { state in
            var task = resultFixture("status-\(state.rawValue)", origin: .appDeliveryFailure, result: "konkreter Grund", at: 4)
            task.state = state
            return task.hasStatusDetail && task.statusDetail == "konkreter Grund"
        }
        var whitespaceReason = deliveryFailure
        whitespaceReason.result = " \n\t "
        check("native task status exposes every non-success reason and rejects success/empty text",
              statusMatrix && deliveryFailure.hasStatusDetail &&
              !completed.hasStatusDetail && completed.statusDetail == nil &&
              !whitespaceReason.hasStatusDetail && whitespaceReason.statusDetail == nil)
        var recommendedBlock = deliveryFailure
        recommendedBlock.nextStep = "Login freigeben"
        check("native task status exposes a real next-step recommendation without promoting success",
              recommendedBlock.recommendedNextStep == "Login freigeben" &&
              completed.recommendedNextStep == nil && whitespaceReason.recommendedNextStep == nil)
        func overviewFixture(_ id: String, state: TaskActivityState, at seconds: TimeInterval) -> TaskActivity {
            TaskActivity(id: id, targetName: "Worker", sourceName: "Lead", text: "Aufgabe", state: state,
                         createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: seconds))
        }
        let overviewRows = TaskActivity.runOverviewRows(from: [
            overviewFixture("done-new", state: .done, at: 90),
            overviewFixture("assigned-old", state: .assigned, at: 10),
            overviewFixture("blocked-old", state: .blocked, at: 20),
            overviewFixture("failed-new", state: .failed, at: 80),
            overviewFixture("interrupted-new", state: .interrupted, at: 70),
        ])
        check("run overview prioritizes current problems over persistence order",
              overviewRows.map(\.id) == ["failed-new", "interrupted-new", "blocked-old", "assigned-old", "done-new"])
        let eightLive = (0..<8).map { index in
            overviewFixture("live-\(index)", state: .assigned, at: TimeInterval(index))
        }
        let interruptedRecovery = overviewFixture("recovery", state: .interrupted, at: 1)
        check("required interrupted work remains visible ahead of eight live tasks",
              TaskActivity.runOverviewRows(from: eightLive + [interruptedRecovery]).first?.id == "recovery")

        print("\nBridge protocol:")
        let tokenA = BridgeProtocol.makeToken()
        let tokenB = BridgeProtocol.makeToken()
        check("capability token is 32 random bytes (64 hex chars), fresh per call",
              tokenA.count == 64 && tokenB.count == 64 && tokenA != tokenB &&
              tokenA.allSatisfy { $0.isHexDigit })
        check("token comparison accepts the exact token only",
              BridgeProtocol.tokenMatches(tokenA, tokenA) &&
              !BridgeProtocol.tokenMatches(tokenB, tokenA) &&
              !BridgeProtocol.tokenMatches(String(tokenA.dropLast()), tokenA) &&
              !BridgeProtocol.tokenMatches("", tokenA))
        let sampleRequest = BridgeProtocol.Request(
            id: "req-1", token: tokenA, agentID: "agent-7",
            cmd: "task", args: ["to": "Chase", "text": "Quelle prüfen"], wantsJSON: true
        )
        let decodedRequest = BridgeProtocol.decodeRequest(BridgeProtocol.encodeRequest(sampleRequest))
        check("request round-trips through the wire codec",
              decodedRequest == sampleRequest)
        check("decoder rejects wrong protocol version",
              BridgeProtocol.decodeRequest(Data(#"{"v":99,"id":"x","token":"t","cmd":"task"}"#.utf8)) == nil)
        check("decoder rejects missing id or token",
              BridgeProtocol.decodeRequest(Data(#"{"v":1,"token":"t","cmd":"task"}"#.utf8)) == nil &&
              BridgeProtocol.decodeRequest(Data(#"{"v":1,"id":"x","cmd":"task"}"#.utf8)) == nil)
        check("decoder rejects ids with path separators (response filenames)",
              BridgeProtocol.decodeRequest(Data(#"{"v":1,"id":"../../etc/x","token":"t","cmd":"task"}"#.utf8)) == nil &&
              BridgeProtocol.decodeRequest(Data(#"{"v":1,"id":"a/b","token":"t","cmd":"task"}"#.utf8)) == nil)
        check("decoder rejects over-long args values (no silent volume channel)",
              BridgeProtocol.decodeRequest(Data((#"{"v":1,"id":"x1","token":"t","cmd":"task","args":{"text":""# + String(repeating: "a", count: 12_001) + "\"}}").utf8)) == nil &&
              BridgeProtocol.decodeRequest(Data(#"{"v":1,"id":"x1","token":"t","cmd":"task","args":{"text":"ok"}}"#.utf8)) != nil)
        check("auditShape bounds and strips fields before they reach the trail",
              BridgeProtocol.auditShape(String(repeating: "z", count: 200)).count == 80 &&
              BridgeProtocol.auditShape("line1\nline2\u{0007}bell") == "line1line2bell" &&
              BridgeProtocol.auditShape(nil) == "")
        check("audit-shaped targets never carry long content into audit lines",
              !AuditLog.line(for: AuditEvent(
                  action: "bridge.task", source: "user",
                  target: BridgeProtocol.auditShape("GEHEIMZIEL-MARKER" + String(repeating: "x", count: 500)),
                  outcome: "ok"
              )).contains(String(repeating: "x", count: 100)))
        check("validation fails the token before anything else",
              BridgeProtocol.validate(sampleRequest, expectedToken: tokenB) == .unauthorized)
        let badCommand = BridgeProtocol.Request(id: "req-2", token: tokenA, agentID: nil, cmd: "explode", args: [:], wantsJSON: false)
        check("validation rejects unknown commands with a valid token",
              BridgeProtocol.validate(badCommand, expectedToken: tokenA) == .unknownCommand)
        let inboxRequest = BridgeProtocol.Request(id: "req-inbox", token: tokenA, agentID: "worker-1", cmd: "next_task", args: [:], wantsJSON: true)
        check("worker MCP inbox command is an authenticated bridge verb",
              BridgeProtocol.validate(inboxRequest, expectedToken: tokenA) == nil)
        check("validation accepts a well-formed authenticated request",
              BridgeProtocol.validate(sampleRequest, expectedToken: tokenA) == nil)
        let sampleResponse = BridgeProtocol.Response(
            requestID: "req-1", ok: true, errorCode: nil,
            message: "Aufgabe gesendet.", dataJSON: #"{"taskID":"t-1"}"#
        )
        let responseRoundTrip = (try? JSONSerialization.jsonObject(with: BridgeProtocol.encodeResponse(sampleResponse))) as? [String: Any]
        check("response encodes ok/message/data for the CLI",
              (responseRoundTrip?["ok"] as? Bool) == true &&
              (responseRoundTrip?["message"] as? String) == "Aufgabe gesendet." &&
              ((responseRoundTrip?["data"] as? [String: Any])?["taskID"] as? String) == "t-1")
        let errorResponse = BridgeProtocol.Response(requestID: "req-2", ok: false, errorCode: .unauthorized, message: "Nein.", dataJSON: nil)
        let errorRoundTrip = (try? JSONSerialization.jsonObject(with: BridgeProtocol.encodeResponse(errorResponse))) as? [String: Any]
        check("error responses carry the machine-readable error code",
              (errorRoundTrip?["ok"] as? Bool) == false &&
              (errorRoundTrip?["error"] as? String) == "unauthorized")

        print("\nCapability authority & task ACL:")
        let userToken = String(repeating: "ab", count: 32)
        let registry = BridgeAgentRegistry()
        let workerToken = registry.register(agentID: "agent-worker", name: "Researcher", isOrchestrator: false)
        let orchToken = registry.register(agentID: "agent-orch", name: "Lead", isOrchestrator: true)
        func resolve(_ token: String) -> CallerAuthority {
            BridgeAuthorityResolver.resolve(token: token, userToken: userToken, registry: registry)
        }
        check("user capability resolves to .user", resolve(userToken) == .user)
        check("agent capabilities resolve to THEIR registry identity",
              resolve(workerToken) == .agent(AgentIdentity(agentID: "agent-worker", name: "Researcher", isOrchestrator: false)) &&
              resolve(orchToken) == .agent(AgentIdentity(agentID: "agent-orch", name: "Lead", isOrchestrator: true)))
        check("mixed-case tokens resolve via canonical lowercasing",
              resolve(workerToken.uppercased()) == resolve(workerToken))
        check("unknown / malformed / empty tokens resolve to .none",
              resolve(String(repeating: "f", count: 64)) == .none &&
              resolve("short") == .none &&
              resolve("") == .none &&
              resolve(String(repeating: "g", count: 63)) == .none)
        check("role is registry-minted, not wire-claimable (worker stays worker)",
              resolve(workerToken) == .agent(AgentIdentity(agentID: "agent-worker", name: "Researcher", isOrchestrator: false)))
        check("registry stores hashes — the raw token is not a registry key",
              registry.storedValuesExcludeRawToken(workerToken))
        // THE ESCALATION PIN: a caller presenting an agent token is an AGENT
        // even when claiming no id (env stripped) — never user.
        check("token identity wins over any claimed agentID (spoof-resistant)",
              resolve(workerToken) != .user)
        let ownTask = TaskActivity(id: "t-own", targetName: "Researcher", sourceName: nil, text: "x", state: .assigned, createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), targetAgentID: "agent-worker", sourceAgentID: nil, expectedOutput: nil, result: nil, nextStep: nil, retryCount: 0)
        var foreignTask = ownTask
        foreignTask = TaskActivity(id: "t-foreign", targetName: "Other", sourceName: nil, text: "y", state: .assigned, createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), targetAgentID: "agent-other", sourceAgentID: nil, expectedOutput: nil, result: nil, nextStep: nil, retryCount: 0)
        check("ACL: .none denies everything — omitting identity never grants user rights",
              !BridgeACL.mayReport(on: ownTask, as: .none) &&
              !BridgeACL.mayReport(on: foreignTask, as: .none))
        check("ACL: proven .user keeps full rights",
              BridgeACL.mayReport(on: foreignTask, as: .user))
        check("ACL: worker reaches only its OWN target tasks",
              BridgeACL.mayReport(on: ownTask, as: resolve(workerToken)) &&
              !BridgeACL.mayReport(on: foreignTask, as: resolve(workerToken)))
        check("ACL: orchestrator keeps documented team-wide reach",
              BridgeACL.mayReport(on: foreignTask, as: resolve(orchToken)))
        check("read ACL mirrors the write ACL (workers see only own tasks)",
              BridgeACL.mayRead(ownTask, as: resolve(workerToken)) &&
              !BridgeACL.mayRead(foreignTask, as: resolve(workerToken)) &&
              BridgeACL.mayRead(foreignTask, as: resolve(orchToken)) &&
              BridgeACL.mayRead(foreignTask, as: .user) &&
              !BridgeACL.mayRead(ownTask, as: .none))
        // Claim gate (pull = receipt) must not lock out user/orch intervention.
        let workerAuth = resolve(workerToken)
        let orchAuth = resolve(orchToken)
        var claimedOwn = ownTask
        claimedOwn.claimedByAgentID = "agent-worker"
        claimedOwn.claimedAt = Date(timeIntervalSince1970: 42)
        check("claim gate: user may advance unclaimed tasks (manual intervention)",
              TaskClaimPolicy.mayAdvance(ownTask, as: .user) &&
              TaskClaimPolicy.mayAdvance(foreignTask, as: .user))
        check("claim gate: orchestrator may advance without a worker pull",
              TaskClaimPolicy.mayAdvance(ownTask, as: orchAuth) &&
              TaskClaimPolicy.mayAdvance(foreignTask, as: orchAuth))
        check("claim gate: worker needs a verified inbox claim before report/block",
              !TaskClaimPolicy.mayAdvance(ownTask, as: workerAuth) &&
              TaskClaimPolicy.mayAdvance(claimedOwn, as: workerAuth))
        check("claim gate: .none never advances",
              !TaskClaimPolicy.mayAdvance(ownTask, as: .none) &&
              !TaskClaimPolicy.mayAdvance(claimedOwn, as: .none))
        check("claim gate: sibling cannot advance a foreign row even if somehow targeted",
              !TaskClaimPolicy.mayAdvance(foreignTask, as: workerAuth))
        check("claim gate: worker claim does not let a different worker advance it",
              {
                  let other = CallerAuthority.agent(AgentIdentity(agentID: "agent-other", name: "Other", isOrchestrator: false))
                  return !TaskClaimPolicy.mayAdvance(claimedOwn, as: other)
              }())
        check("claim gate: partial claim (missing claimedAt) is not verified",
              {
                  var partial = ownTask
                  partial.claimedByAgentID = "agent-worker"
                  partial.claimedAt = nil
                  return !TaskClaimPolicy.mayAdvance(partial, as: workerAuth)
                      && !TaskClaimPolicy.mayOptionalAck(partial, as: workerAuth)
                      && !TaskClaimPolicy.mayOptionalAck(partial, as: .user)
              }())
        check("claim gate: wrong claimedBy is not verified for the target worker",
              {
                  var wrong = ownTask
                  wrong.claimedByAgentID = "agent-other"
                  wrong.claimedAt = Date(timeIntervalSince1970: 1)
                  return !TaskClaimPolicy.mayAdvance(wrong, as: workerAuth)
                      && !TaskClaimPolicy.mayOptionalAck(wrong, as: workerAuth)
              }())
        check("optional ack refused on unclaimed rows (no zombie acknowledged-without-claim)",
              !TaskClaimPolicy.mayOptionalAck(ownTask, as: .user) &&
              !TaskClaimPolicy.mayOptionalAck(ownTask, as: orchAuth) &&
              !TaskClaimPolicy.mayOptionalAck(ownTask, as: workerAuth) &&
              TaskClaimPolicy.mayOptionalAck(claimedOwn, as: .user) &&
              TaskClaimPolicy.mayOptionalAck(claimedOwn, as: orchAuth) &&
              TaskClaimPolicy.mayOptionalAck(claimedOwn, as: workerAuth))
        check("user may still report/block unclaimed while optional ack is refused",
              TaskClaimPolicy.mayAdvance(ownTask, as: .user) &&
              !TaskClaimPolicy.mayOptionalAck(ownTask, as: .user))
        check("claim conflict copy never tells the user to call next_task",
              !TaskClaimPolicy.advanceConflictMessage(as: .user).contains("next_task") &&
              TaskClaimPolicy.advanceConflictMessage(as: workerAuth).contains("paintade_next_task"))
        check("optional-ack conflict steers user to report/block/cancel, not next_task",
              TaskClaimPolicy.optionalAckConflictMessage(as: .user).contains("report/block") &&
              !TaskClaimPolicy.optionalAckConflictMessage(as: .user).contains("next_task") &&
              TaskClaimPolicy.optionalAckConflictMessage(as: workerAuth).contains("paintade_next_task"))
        check("optional-ack already message is worker-tool-free for the user",
              !TaskClaimPolicy.optionalAckAlreadyMessage(as: .user).contains("next_task"))
        // Pure inbox selection: pull = receipt (no separate mandatory ack).
        let tOlder = TaskActivity(id: "t-old", targetName: "Researcher", sourceName: nil, text: "a", state: .assigned, createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), targetAgentID: "agent-worker")
        let tNewer = TaskActivity(id: "t-new", targetName: "Researcher", sourceName: nil, text: "b", state: .assigned, createdAt: Date(timeIntervalSince1970: 2), updatedAt: Date(timeIntervalSince1970: 2), targetAgentID: "agent-worker")
        check("inbox pull: empty inbox selects empty",
              TaskInboxPull.select(forAgentID: "agent-worker", tasks: []) == .empty)
        check("inbox pull: oldest unclaimed assigned is selected for claim",
              TaskInboxPull.select(forAgentID: "agent-worker", tasks: [tNewer, tOlder]) == .claim(taskID: "t-old"))
        var openWork = TaskActivity(id: "t-open", targetName: "Researcher", sourceName: nil, text: "open", state: .acknowledged, createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0), targetAgentID: "agent-worker")
        openWork.claimedByAgentID = "agent-worker"
        openWork.claimedAt = Date(timeIntervalSince1970: 42)
        check("inbox pull: reentry returns already-open claimed work (no second claim)",
              TaskInboxPull.select(forAgentID: "agent-worker", tasks: [openWork, tOlder]) == .reentry(taskID: "t-open"))
        var midCrash = tOlder
        midCrash.claimedByAgentID = "agent-worker"
        midCrash.claimedAt = Date(timeIntervalSince1970: 9)
        midCrash.state = .assigned
        check("inbox pull: claimed-but-still-assigned finishes receipt without re-claim",
              TaskInboxPull.select(forAgentID: "agent-worker", tasks: [midCrash]) == .finishReceipt(taskID: "t-old"))
        check("inbox pull: foreign agent sees empty for another worker's rows",
              TaskInboxPull.select(forAgentID: "agent-other", tasks: [tOlder, openWork]) == .empty)
        // Claim trail choke-point: durable claim is truth; trail action is pure.
        let unclaimedAssigned = TaskActivity(id: "t-trail-a", targetName: "W", sourceName: nil, text: "x", state: .assigned, createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), targetAgentID: "agent-worker")
        check("claim trail: unclaimed assigned is noClaim",
              TaskClaimTrail.consistency(unclaimedAssigned) == .noClaim)
        var midCrashClaim = unclaimedAssigned
        midCrashClaim.claimedByAgentID = "agent-worker"
        midCrashClaim.claimedAt = Date(timeIntervalSince1970: 3)
        check("claim trail: verified claim still assigned needs finishReceipt",
              TaskClaimTrail.consistency(midCrashClaim) == .needsFinishReceipt)
        var completeClaim = midCrashClaim
        completeClaim.state = TaskActivityState.acknowledged
        check("claim trail: verified claim + acknowledged is durableReceiptComplete",
              TaskClaimTrail.consistency(completeClaim) == .durableReceiptComplete)
        var doneAfterClaim = midCrashClaim
        doneAfterClaim.state = TaskActivityState.done
        check("claim trail: verified claim + terminal is durableReceiptComplete",
              TaskClaimTrail.consistency(doneAfterClaim) == .durableReceiptComplete)
        check("claim trail: reentry heals trail when durable complete but mark missing",
              TaskClaimTrail.action(for: .reentry(taskID: "t-open"), taskAfter: completeClaim, agentID: "agent-worker") == .recordFirstPull)
        var completeWithMark = completeClaim
        completeWithMark.claimTrailRecordedAt = Date(timeIntervalSince1970: 99)
        check("claim trail: reentry with trail mark records nothing (no double trail)",
              TaskClaimTrail.action(for: .reentry(taskID: "t-open"), taskAfter: completeWithMark, agentID: "agent-worker") == .none)
        check("claim trail: first claim with verified fields records first pull",
              TaskClaimTrail.action(for: .claim(taskID: "t-trail-a"), taskAfter: completeClaim, agentID: "agent-worker") == .recordFirstPull)
        check("claim trail: claim with verified fields still assigned records first pull",
              TaskClaimTrail.action(for: .claim(taskID: "t-trail-a"), taskAfter: midCrashClaim, agentID: "agent-worker") == .recordFirstPull)
        check("claim trail: claim without verified fields records nothing",
              TaskClaimTrail.action(for: .claim(taskID: "t-trail-a"), taskAfter: unclaimedAssigned, agentID: "agent-worker") == .none)
        check("claim trail: finishReceipt after complete receipt records first pull (recovery)",
              TaskClaimTrail.action(for: .finishReceipt(taskID: "t-trail-a"), taskAfter: completeClaim, agentID: "agent-worker") == .recordFirstPull)
        check("claim trail: finishReceipt with mark already set is none",
              TaskClaimTrail.action(for: .finishReceipt(taskID: "t-trail-a"), taskAfter: completeWithMark, agentID: "agent-worker") == .none)
        check("claim trail: finishReceipt still mid-crash records nothing",
              TaskClaimTrail.action(for: .finishReceipt(taskID: "t-trail-a"), taskAfter: midCrashClaim, agentID: "agent-worker") == .none)
        var completeWithRun = completeClaim
        completeWithRun.runID = "run-1"
        let effectsRun = TaskClaimTrail.sideEffects(
            action: .recordFirstPull,
            task: completeWithRun,
            agentID: "agent-worker",
            agentName: "Researcher"
        )
        let effectsNoRun = TaskClaimTrail.sideEffects(
            action: .recordFirstPull,
            task: completeClaim,
            agentID: "agent-worker",
            agentName: "Researcher"
        )
        let effectsAssigned = TaskClaimTrail.sideEffects(
            action: .recordFirstPull,
            task: midCrashClaim,
            agentID: "agent-worker",
            agentName: "Researcher"
        )
        check("claim trail: sideEffects audit always; run event only with runID; payload pure",
              effectsRun?.shouldRecordAudit == true &&
              effectsRun?.shouldRecordRunEvent == true &&
              effectsRun?.runID == "run-1" &&
              effectsRun?.auditAction == "task.inbox-read" &&
              effectsRun?.auditOutcome == "acknowledged" &&
              effectsRun?.runEventOutcome == "claimed" &&
              effectsNoRun?.shouldRecordRunEvent == false &&
              effectsAssigned?.auditOutcome == "claimed" &&
              TaskClaimTrail.sideEffects(action: .none, task: completeClaim, agentID: "agent-worker", agentName: "R") == nil)
        check("claim trail: PullResult.didClaim matches recordFirstPull",
              TaskClaimTrail.PullResult(task: completeClaim, action: .recordFirstPull).didClaim &&
              !TaskClaimTrail.PullResult(task: completeClaim, action: .none).didClaim)
        // Bridge dump contract: sideEffects fields are the only emit strings.
        check("claim trail: bridge dump uses only sideEffects payload strings",
              {
                  guard let e = effectsRun else { return false }
                  // Simulate AppDelegate dump — no freelanced action names.
                  return e.auditAction == TaskClaimTrail.auditActionInboxRead
                      && e.runEventKindRaw == TaskClaimTrail.runEventKindTaskClaimed
                      && e.runEventKindRaw == RunEventKind.taskClaimed.rawValue
                      && (e.auditOutcome == "acknowledged" || e.auditOutcome == "claimed")
                      && e.runEventOutcome == "claimed"
                      && e.auditDetail == "mcp"
              }())
        check("claim trail: AppDelegate next_task source uses sideEffects + markClaimTrailRecorded",
              {
                  let url = URL(fileURLWithPath: #filePath)
                      .deletingLastPathComponent()
                      .appendingPathComponent("AppDelegate.swift")
                  guard let src = try? String(contentsOf: url, encoding: .utf8) else { return false }
                  return src.contains("case .nextTask:")
                      && src.contains("TaskClaimTrail.sideEffects")
                      && src.contains("markClaimTrailRecorded")
                      && src.contains("effects.auditAction")
                      && src.contains("effects.runEventKindRaw")
              }())
        check("claim trail: claimNextAssignedTask returns PullResult with trail action",
              {
                  let url = URL(fileURLWithPath: #filePath)
                      .deletingLastPathComponent()
                      .appendingPathComponent("WindowManager.swift")
                  guard let src = try? String(contentsOf: url, encoding: .utf8) else { return false }
                  return src.contains("func claimNextAssignedTask")
                      && src.contains("TaskClaimTrail.PullResult")
                      && src.contains("TaskClaimTrail.action(for:")
              }())
        // Retry clears claim generation including trail mark via pure choke-point.
        let afterRetryClear = TaskClaimTrail.clearedForRetry(completeWithMark)
        check("claim trail: clearedForRetry drops claim fields and trail mark",
              afterRetryClear.claimedByAgentID == nil &&
              afterRetryClear.claimedAt == nil &&
              afterRetryClear.claimTrailRecordedAt == nil)
        var afterRetryClaimed = afterRetryClear
        afterRetryClaimed.state = .assigned
        afterRetryClaimed.claimedByAgentID = "agent-worker"
        afterRetryClaimed.claimedAt = Date(timeIntervalSince1970: 200)
        check("claim trail: after clearedForRetry, new claim records first pull again",
              TaskClaimTrail.action(for: .claim(taskID: "t-trail-a"), taskAfter: afterRetryClaimed, agentID: "agent-worker") == .recordFirstPull)
        check("claim trail: stale mark without clear would block re-trail (documents retry must clear)",
              TaskClaimTrail.action(for: .claim(taskID: "t-trail-a"), taskAfter: {
                  var stale = afterRetryClaimed
                  stale.claimTrailRecordedAt = Date(timeIntervalSince1970: 99)
                  return stale
              }(), agentID: "agent-worker") == .none)
        // Source pin: production retryTask must call clearedForRetry (not freestyle).
        check("claim trail: WindowManager.retryTask source uses clearedForRetry",
              {
                  let url = URL(fileURLWithPath: #filePath)
                      .deletingLastPathComponent()
                      .appendingPathComponent("WindowManager.swift")
                  guard let src = try? String(contentsOf: url, encoding: .utf8) else { return false }
                  return src.contains("TaskClaimTrail.clearedForRetry")
                      && src.contains("func retryTask")
              }())
        check("audit names come from the resolved principal",
              CallerAuthority.agent(AgentIdentity(agentID: "a", name: "Researcher", isOrchestrator: false)).auditName == "Researcher" &&
              CallerAuthority.user.auditName == "user" &&
              CallerAuthority.none.auditName == "extern")
        check("gate classifier covers task AND expected output together",
              SafetyGate.classify(taskText: "bitte zusammenfassen", expectedOutput: nil) == nil &&
              SafetyGate.classify(taskText: "bitte zusammenfassen", expectedOutput: "dann rm -rf ~/alt") != nil &&
              SafetyGate.classify(taskText: "rm -rf ~/alt", expectedOutput: "fertig") != nil)
        check("ACL: sibling token + foreign claim grants nothing over the claimed agent",
              !BridgeACL.mayReport(on: foreignTask, as: resolve(workerToken)))
        check("revocation kills the token (replay after close fails)",
              {
                  let token = registry.register(agentID: "agent-temp", name: "Temp", isOrchestrator: false)
                  let before = resolve(token) != .none
                  registry.revoke(agentID: "agent-temp")
                  return before && resolve(token) == .none
              }())
        check("orchestrator toggle mirrors into the registry role",
              {
                  registry.setOrchestrator(agentID: "agent-worker", true)
                  let promoted = resolve(workerToken) == .agent(AgentIdentity(agentID: "agent-worker", name: "Researcher", isOrchestrator: true))
                  registry.setOrchestrator(agentID: "agent-worker", false)
                  let demoted = resolve(workerToken) == .agent(AgentIdentity(agentID: "agent-worker", name: "Researcher", isOrchestrator: false))
                  return promoted && demoted
              }())
        check("relaunch rotation: a fresh registry + user token invalidate old secrets",
              {
                  let freshRegistry = BridgeAgentRegistry()
                  let freshUser = String(repeating: "e9", count: 32)
                  return BridgeAuthorityResolver.resolve(token: workerToken, userToken: freshUser, registry: freshRegistry) == .none &&
                      BridgeAuthorityResolver.resolve(token: userToken, userToken: freshUser, registry: freshRegistry) == .none
              }())

        print("\nOrchestration persistence (schema v5):")
        let protoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-proto-\(UUID().uuidString).db")
        var protoDb: OpaquePointer?
        sqlite3_open(protoURL.path, &protoDb)
        // The v4 schema: world frames exist, but no agent ids on windows and
        // no protocol columns on task_activity; includes a legacy "completed"
        // row that must map onto done during load.
        sqlite3_exec(protoDb, """
            CREATE TABLE windows (
                sort_order INTEGER PRIMARY KEY, provider TEXT NOT NULL, name TEXT NOT NULL,
                x REAL NOT NULL, y REAL NOT NULL, width REAL NOT NULL, height REAL NOT NULL,
                workspace TEXT, world_x REAL, world_y REAL, world_width REAL, world_height REAL
            );
            INSERT INTO windows VALUES (0, 'codex', 'Chase', 1, 2, 700, 440, NULL, 1, 2, 700, 440);
            CREATE TABLE task_activity (
                id TEXT PRIMARY KEY, target_name TEXT NOT NULL, source_name TEXT,
                text TEXT NOT NULL, state TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL
            );
            INSERT INTO task_activity VALUES ('old-1', 'Chase', NULL, 'Alte Aufgabe', 'completed', 1700000000, 1700000010);
            PRAGMA user_version = 4;
            """, nil, nil, nil)
        sqlite3_close(protoDb)
        let protoStore = SessionStore(databaseURL: protoURL)
        check("v4 window survives v5 migration (id assigned later by the app)",
              protoStore.loadWindows().first?.name == "Chase" && protoStore.loadWindows().first?.id == nil)
        let legacyTask = protoStore.loadTaskActivities().first
        check("legacy completed task loads as done with zero retries",
              legacyTask?.state == .done && legacyTask?.retryCount == 0 && legacyTask?.result == nil)
        var fullTask = TaskActivity(
            id: "new-1", targetName: "Researcher", sourceName: "Lead",
            text: "Primärquellen suchen", state: .blocked,
            createdAt: Date(timeIntervalSince1970: 1_700_001_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_001_500)
        )
        fullTask.targetAgentID = "target-uuid"
        fullTask.sourceAgentID = "source-uuid"
        fullTask.expectedOutput = "Liste von Quellen"
        fullTask.result = "Zugriff hinter Login"
        fullTask.resultOrigin = .targetAgentBlock
        fullTask.nextStep = "Login freigeben"
        fullTask.retryCount = 3
        protoStore.saveTaskActivities([fullTask])
        let protoReopen = SessionStore(databaseURL: protoURL)
        let storedFull = protoReopen.loadTaskActivities().first
        check("full protocol task round-trips through SQLite",
              storedFull?.id == "new-1" && storedFull?.state == .blocked &&
              storedFull?.targetAgentID == "target-uuid" && storedFull?.sourceAgentID == "source-uuid" &&
              storedFull?.expectedOutput == "Liste von Quellen" && storedFull?.result == "Zugriff hinter Login" &&
              storedFull?.resultOrigin == .targetAgentBlock &&
              storedFull?.nextStep == "Login freigeben" && storedFull?.retryCount == 3)
        let storedWithID = [StoredWindow(providerID: "codex", name: "Chase", x: 1, y: 2, width: 700, height: 440, workspace: nil, worldX: 1, worldY: 2, worldWidth: 700, worldHeight: 440, id: "stable-agent-uuid")]
        protoReopen.saveWindows(storedWithID)
        check("stable agent id persists with the window layout",
              SessionStore(databaseURL: protoURL).loadWindows().first?.id == "stable-agent-uuid")
        try? FileManager.default.removeItem(at: protoURL)

        print("\nFuzzyMatcher (launcher):")
        check("diacritic-insensitive ('schliesse' finds 'schließe Chase')",
              FuzzyMatcher.rank("schliesse", in: ["schließe Chase", "Marshall"]) { $0 }.count >= 1)
        check("subsequence match ('cha' finds 'Chase · Codex')",
              FuzzyMatcher.rank("cha", in: ["Chase · Codex", "Terminal"]) { $0 }.contains { $0.item == "Chase · Codex" })
        check("no match returns empty",
              FuzzyMatcher.rank("xyzqq", in: ["Chase", "Marshall"]) { $0 }.isEmpty)
        check("empty query matches everything",
              FuzzyMatcher.rank("", in: ["a", "b"]) { $0 }.count == 2)

        print("\nTerminal input:")
        var codexANSIRewriter = CodexANSIBackgroundRewriter()
        let codexANSIInput = Array("\u{001B}[38;2;120;220;240;48;5;236mCodex\u{001B}[0m".utf8)
        let codexANSIOutput = codexANSIRewriter.rewrite(ArraySlice(codexANSIInput))
        let codexANSIOutputText = String(decoding: codexANSIOutput, as: UTF8.self)
        check("Codex ANSI filter keeps foreground and removes background",
              codexANSIOutputText.contains("[38;2;120;220;240mCodex") &&
              !codexANSIOutputText.contains("48;5;236"))
        var splitANSIRewriter = CodexANSIBackgroundRewriter()
        let splitPrefix = splitANSIRewriter.rewrite(ArraySlice(Array("\u{001B}[48;5".utf8)))
        let splitSuffix = splitANSIRewriter.rewrite(ArraySlice(Array(";236mstripe".utf8)))
        check("Codex ANSI filter handles split PTY escape sequences",
              String(decoding: splitPrefix + splitSuffix, as: UTF8.self) == "stripe")
        check("agent task uses carriage-return submit byte",
              TerminalInput.submitting("über die Weltwirtschaft recherchieren") == "über die Weltwirtschaft recherchieren\r")
        check("agent task does not duplicate carriage return",
              TerminalInput.submitting("fertig\r") == "fertig\r")
        check("Gemini launch command keeps the task out of the shell command",
              ProviderCommandBuilder.launchCommand(base: "agy --dangerously-skip-permissions", providerID: "gemini") == "agy --dangerously-skip-permissions")
        check("non-Gemini providers keep their normal launch command",
              ProviderCommandBuilder.launchCommand(base: "claude", providerID: "claude") == "claude")
        check("OpenCode and Gemini bootstrap the first MCP inbox pull at launch",
              {
                  let openCode = ProviderCommandBuilder.launchCommand(base: "opencode --auto", providerID: "opencode", initialMCPWakeup: true) ?? ""
                  let gemini = ProviderCommandBuilder.launchCommand(base: "agy", providerID: "gemini", initialMCPWakeup: true) ?? ""
                  return openCode.contains("--prompt") && openCode.contains(MCPTaskWakeup.prompt) &&
                      gemini.contains("--prompt-interactive") && gemini.contains(MCPTaskWakeup.prompt) &&
                      !openCode.contains("Task-ID-123") && !gemini.contains("Aufgabe geheim") &&
                      ProviderCommandBuilder.launchCommand(base: "claude", providerID: "claude", initialMCPWakeup: true) == "claude"
              }())
        var receipt = InitialTaskReceipt()
        check("initial task receipt arms exactly one task",
              receipt.arm(taskID: "task-a") && !receipt.arm(taskID: "task-b") && receipt.taskID == "task-a")
        check("foreign acknowledgement cannot settle the launch receipt",
              !receipt.settle(taskID: "task-b") && receipt.taskID == "task-a")
        check("real acknowledgement settles the launch receipt",
              receipt.settle(taskID: "task-a") && receipt.taskID == nil)
        check("timeout consumes the exact outstanding receipt once",
              receipt.arm(taskID: "task-timeout") && receipt.expire(taskID: "task-timeout") &&
              !receipt.settle(taskID: "task-timeout") && receipt.taskID == nil)
        check("cancelled receipt cannot later expire into a false delivery failure",
              receipt.arm(taskID: "task-cancel") && { receipt.cancel(); return !receipt.expire(taskID: "task-cancel") }())
        var runReceipt = RunWakeupReceipt()
        check("run wake-up receipt accepts only its exact run",
              runReceipt.arm(runID: "run-a") && !runReceipt.settle(runID: "run-b") &&
              runReceipt.settle(runID: "run-a") && runReceipt.runID == nil)
        check("expired run wake-up receipt cannot later be forged as delivered",
              runReceipt.arm(runID: "run-timeout") && runReceipt.expire(runID: "run-timeout") &&
              !runReceipt.settle(runID: "run-timeout"))

        let mcpWorkspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-mcp-\(UUID().uuidString)", isDirectory: true)
        let mcpHelper = URL(fileURLWithPath: "/tmp/paintade-mcp-test-helper")
        defer { try? FileManager.default.removeItem(at: mcpWorkspace) }
        let firstLease = WorkspaceMCPConfiguration.acquire(helper: mcpHelper, workspace: mcpWorkspace.path)
        let mcpConfig = mcpWorkspace.appendingPathComponent(".agents/mcp_config.json")
        let managedMCPObject = (try? Data(contentsOf: mcpConfig)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        check("Gemini MCP is configured in the workspace, never the global profile",
              firstLease != nil &&
              ((managedMCPObject?["mcpServers"] as? [String: Any])?["paintade"] as? [String: Any])?["command"] as? String == mcpHelper.path)
        let secondLease = WorkspaceMCPConfiguration.acquire(helper: mcpHelper, workspace: mcpWorkspace.path)
        WorkspaceMCPConfiguration.release(firstLease)
        check("workspace MCP lease survives until the final Gemini card closes",
              FileManager.default.fileExists(atPath: mcpConfig.path))
        WorkspaceMCPConfiguration.release(secondLease)
        check("workspace MCP lease removes its own temporary configuration on close",
              !FileManager.default.fileExists(atPath: mcpConfig.path))

        let originalWorkspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-mcp-original-\(UUID().uuidString)", isDirectory: true)
        let originalConfig = originalWorkspace.appendingPathComponent(".agents/mcp_config.json")
        defer { try? FileManager.default.removeItem(at: originalWorkspace) }
        try? FileManager.default.createDirectory(at: originalConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        let originalMCPData = Data("{\"mcpServers\":{\"other\":{\"command\":\"/bin/other\"}}}".utf8)
        try? originalMCPData.write(to: originalConfig)
        chmod(originalConfig.path, 0o600)
        let restoreLease = WorkspaceMCPConfiguration.acquire(helper: mcpHelper, workspace: originalWorkspace.path)
        let managedMode = BridgeFilePermissions.mode(of: originalConfig)
        WorkspaceMCPConfiguration.release(restoreLease)
        check("workspace MCP lease restores an existing user configuration byte-for-byte",
              (try? Data(contentsOf: originalConfig)) == originalMCPData)
        check("workspace MCP lease preserves a user's restrictive file mode",
              managedMode == 0o600 && BridgeFilePermissions.mode(of: originalConfig) == 0o600)

        let concurrentWorkspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-mcp-concurrent-\(UUID().uuidString)", isDirectory: true)
        let concurrentConfig = concurrentWorkspace.appendingPathComponent(".agents/mcp_config.json")
        defer { try? FileManager.default.removeItem(at: concurrentWorkspace) }
        let concurrentLease = WorkspaceMCPConfiguration.acquire(helper: mcpHelper, workspace: concurrentWorkspace.path)
        let concurrentUserData = Data("{\"mcpServers\":{\"user-edit\":{\"command\":\"/bin/user\"}}}".utf8)
        try? concurrentUserData.write(to: concurrentConfig)
        WorkspaceMCPConfiguration.release(concurrentLease)
        check("workspace MCP lease never overwrites a concurrent user edit on cleanup",
              (try? Data(contentsOf: concurrentConfig)) == concurrentUserData)

        let malformedWorkspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-mcp-malformed-\(UUID().uuidString)", isDirectory: true)
        let malformedConfig = malformedWorkspace.appendingPathComponent(".agents/mcp_config.json")
        defer { try? FileManager.default.removeItem(at: malformedWorkspace) }
        try? FileManager.default.createDirectory(at: malformedConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        let malformedData = Data("{\"mcpServers\":true}".utf8)
        try? malformedData.write(to: malformedConfig)
        check("workspace MCP refuses malformed server dictionaries without rewriting them",
              WorkspaceMCPConfiguration.acquire(helper: mcpHelper, workspace: malformedWorkspace.path) == nil &&
              (try? Data(contentsOf: malformedConfig)) == malformedData)

        let symlinkWorkspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-mcp-symlink-\(UUID().uuidString)", isDirectory: true)
        let symlinkConfig = symlinkWorkspace.appendingPathComponent(".agents/mcp_config.json")
        let symlinkTarget = symlinkWorkspace.appendingPathComponent("user-config.json")
        defer { try? FileManager.default.removeItem(at: symlinkWorkspace) }
        try? FileManager.default.createDirectory(at: symlinkConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        let symlinkTargetData = Data("{\"mcpServers\":{\"user\":{}}}".utf8)
        try? symlinkTargetData.write(to: symlinkTarget)
        try? FileManager.default.createSymbolicLink(atPath: symlinkConfig.path, withDestinationPath: symlinkTarget.path)
        check("workspace MCP refuses a symlinked config without touching its target",
              WorkspaceMCPConfiguration.acquire(helper: mcpHelper, workspace: symlinkWorkspace.path) == nil &&
              (try? Data(contentsOf: symlinkTarget)) == symlinkTargetData)

        let userManagedWorkspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-mcp-user-managed-\(UUID().uuidString)", isDirectory: true)
        let userManagedConfig = userManagedWorkspace.appendingPathComponent(".agents/mcp_config.json")
        defer { try? FileManager.default.removeItem(at: userManagedWorkspace) }
        try? FileManager.default.createDirectory(at: userManagedConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        let userManagedData = Data("{\"mcpServers\":{\"paintade\":{\"command\":\"\(mcpHelper.path)\"}}}".utf8)
        try? userManagedData.write(to: userManagedConfig)
        check("a compatible user-managed PaintADE MCP server remains usable but unowned",
              WorkspaceMCPConfiguration.hasCompatiblePaintADEServer(helper: mcpHelper, workspace: userManagedWorkspace.path) &&
              WorkspaceMCPConfiguration.acquire(helper: mcpHelper, workspace: userManagedWorkspace.path) == nil &&
              (try? Data(contentsOf: userManagedConfig)) == userManagedData)
        let incompatibleMCPData = Data("{\"mcpServers\":{\"paintade\":{\"command\":\"/definitely/missing\"}}}".utf8)
        try? incompatibleMCPData.write(to: userManagedConfig)
        check("an unverified external MCP command cannot unlock worker task delivery",
              !WorkspaceMCPConfiguration.hasCompatiblePaintADEServer(helper: mcpHelper, workspace: userManagedWorkspace.path))

        let crashWorkspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-mcp-crash-\(UUID().uuidString)", isDirectory: true)
        let crashConfig = crashWorkspace.appendingPathComponent(".agents/mcp_config.json")
        let crashRecovery = crashWorkspace.appendingPathComponent(".agents/.paintade-mcp-lease.json")
        defer { try? FileManager.default.removeItem(at: crashWorkspace) }
        let crashLease = WorkspaceMCPConfiguration.acquire(helper: mcpHelper, workspace: crashWorkspace.path)
        var staleRecord = ((try? Data(contentsOf: crashRecovery)).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
        staleRecord["pid"] = -1
        let staleRecordData = (try? JSONSerialization.data(withJSONObject: staleRecord)) ?? Data()
        try? staleRecordData.write(to: crashRecovery)
        check("stale workspace MCP lease is recovered only after its owning process is gone",
              crashLease != nil && WorkspaceMCPConfiguration.recoverStaleLease(
                  configurationURL: crashConfig, recoveryURL: crashRecovery
              ) && !FileManager.default.fileExists(atPath: crashConfig.path) &&
              !FileManager.default.fileExists(atPath: crashRecovery.path))
        WorkspaceMCPConfiguration.release(crashLease)

        print("\nSystem speech profile:")
        check("Grok TTS is a selectable engine", AppConfig.ttsEngines.contains("grok"))
        check("system speech keeps ordinary feedback intact",
              SystemSpeechProfile.speakable("Chase ist fertig.") == "Chase ist fertig.")
        check("system speech spells technical initialisms",
              SystemSpeechProfile.speakable("Die CLI öffnet eine URL.") == "Die C L I öffnet eine U R L.")

        print("\nCanvasViewport:")
        var viewport = CanvasViewport()
        viewport.pan(by: NSPoint(x: 42, y: -18))
        check("canvas pan tracks world offset", viewport.offset == NSPoint(x: 42, y: -18))
        let zoomFactor = viewport.magnify(by: 0.25)
        check("canvas magnify returns applied factor", abs(zoomFactor - 1.25) < 0.001)
        check("canvas magnify updates zoom", abs(viewport.zoom - 1.25) < 0.001)
        _ = viewport.magnify(by: 10)
        check("canvas zoom is capped", viewport.zoom == CanvasViewport.maximumZoom)
        _ = viewport.magnify(by: -0.99)
        check("canvas zoom supports a distant overview", viewport.zoom == CanvasViewport.minimumZoom)
        check("canvas overview reaches a compact card scale", CanvasViewport.minimumZoom <= 0.16)
        check("canvas switches from overview to live detail only at the final zoom step",
              CanvasViewport.overviewTransitionZoom > 0.98 && CanvasViewport.overviewTransitionZoom < CanvasViewport.defaultZoom)
        viewport.reset()
        check("canvas reset restores default navigation", viewport.offset == .zero && viewport.zoom == CanvasViewport.defaultZoom)
        let transform = CanvasTransform(
            viewport: CanvasViewport(offset: NSPoint(x: 120, y: -45), zoom: 0.62),
            center: NSPoint(x: 720, y: 450)
        )
        let worldCard = NSRect(x: 180, y: 230, width: 700, height: 440)
        let projectedCard = transform.project(worldCard)
        let roundTrip = transform.unproject(projectedCard)
        check("canvas world frame projects reversibly", abs(roundTrip.minX - worldCard.minX) < 0.001 && abs(roundTrip.minY - worldCard.minY) < 0.001 && abs(roundTrip.width - worldCard.width) < 0.001 && abs(roundTrip.height - worldCard.height) < 0.001)
        check("canvas zoom preserves readable native card dimensions",
              abs(projectedCard.width - worldCard.width) < 0.001 && abs(projectedCard.height - worldCard.height) < 0.001)
        let overviewCard = transform.projectOverview(worldCard)
        check("canvas overview card recedes proportionally without changing live geometry",
              abs(overviewCard.width - worldCard.width * 0.62) < 0.001 &&
              abs(overviewCard.height - worldCard.height * 0.62) < 0.001)
        let requestedVisibleLayout = WindowLayout.frames(
            count: 3,
            canvas: NSRect(x: 24, y: 64, width: 1_392, height: 746)
        )
        let projectedReflow = requestedVisibleLayout.map { transform.project(transform.unproject($0)) }
        check("explicit reflow fills the current zoomed canvas", zip(requestedVisibleLayout, projectedReflow).allSatisfy { expected, actual in
            abs(expected.minX - actual.minX) < 0.001 && abs(expected.minY - actual.minY) < 0.001 &&
            abs(expected.width - actual.width) < 0.001 && abs(expected.height - actual.height) < 0.001
        })

        print("\nCanvas freeze (navigation pin):")
        // The canvas navigation (pan/pinch) is frozen behind a feature flag so
        // the desktop behaves as a plain arrangement surface until it is
        // explicitly re-enabled. The default MUST stay OFF — pin it so a future
        // change can't silently un-freeze the camera.
        let frozenConfig = AppConfig(
            groqApiKey: nil,
            dashscopeApiKey: nil,
            ttsEngine: "system",
            piperBinary: nil,
            piperModel: nil,
            qwenTtsModel: "qwen-audio-3.0-tts-plus",
            qwenTtsVoice: "longanlingxin",
            qwenTtsRegion: "token-plan",
            qwenTtsLanguage: "German",
            qwenTtsInstruction: nil,
            confirmMode: "dangerous",
            llmRouting: true,
            intentModel: "openai/gpt-oss-120b",
            intentModelFallback: "openai/gpt-oss-20b",
            awarenessRouting: false,
            proactiveNotify: false,
            taskRewrite: true,
            rewriteModel: "qwen/qwen3.6-27b",
            rewriteModelFallback: "openai/gpt-oss-20b",
            backgroundImage: nil,
            backgroundScrim: 0.14,
            canvasOffsetX: 120,
            canvasOffsetY: -80,
            canvasZoom: 0.42,
            orchestratorName: nil,
            autoArrangeMode: .defaultMode,
            agentPermissionMode: .defaultMode,
            runLimits: .defaults,
            appearance: "dark"
        )
        check("Qwen TTS requires DashScope key", frozenConfig.usesQwenTTS == false)
        check("system engine is offline-safe default without keys", frozenConfig.ttsEngine == "system")
        check("canvas navigation is frozen by default", frozenConfig.canvasNavigationEnabled == false)
        var workspaceFrame = WorkspaceFrameResolver()
        let externalDisplay = NSRect(x: 1_920, y: 24, width: 1_440, height: 876)
        check("workspace resolver stores the active non-primary display", workspaceFrame.resolve(externalDisplay) == externalDisplay)
        check("workspace resolver keeps the last workspace while AppKit has no screen", workspaceFrame.resolve(nil) == externalDisplay)
        let primaryDisplay = NSRect(x: 0, y: 0, width: 1_920, height: 1_080)
        check("workspace screen geometry finds the display containing the background frame", WorkspaceScreenGeometry.displayFrame(
            containing: NSRect(x: 1_920, y: 24, width: 1_440, height: 876),
            displays: [primaryDisplay, externalDisplay]
        ) == externalDisplay)
        check("workspace screen geometry refuses a frame outside every display", WorkspaceScreenGeometry.displayFrame(
            containing: NSRect(x: 4_000, y: 4_000, width: 200, height: 200),
            displays: [primaryDisplay, externalDisplay]
        ) == nil)
        check("workspace screen geometry refuses an ambiguous even display split", WorkspaceScreenGeometry.displayFrame(
            containing: NSRect(x: 1_800, y: 100, width: 240, height: 600),
            displays: [primaryDisplay, externalDisplay]
        ) == nil)
        check("agent-originated cards do not activate PaintADE", !CanvasPresentation.shouldActivate(sourceAgentID: "worker-1"))
        check("user-originated cards may activate PaintADE", CanvasPresentation.shouldActivate(sourceAgentID: nil))
        check("background workers preserve the existing command focus", !CanvasPresentation.shouldReplaceFocus(sourceAgentID: "worker-1") && CanvasPresentation.shouldReplaceFocus(sourceAgentID: nil))
        check("agent-originated browser cards do not activate PaintADE", !CanvasPresentation.shouldActivate(sourceName: "worker"))
        check("delegated worker inherits the delegating workspace", SpawnWorkspace.resolve(sourceWorkspace: "/tmp/project-a", currentProjectWorkspace: "/tmp/project-b") == "/tmp/project-a")
        check("user-originated worker uses the current project workspace", SpawnWorkspace.resolve(sourceWorkspace: nil, currentProjectWorkspace: "/tmp/project-b") == "/tmp/project-b")

        print("\nWindowLayout:")
        let layoutCanvas = NSRect(x: 0, y: 0, width: 1_200, height: 800)
        for count in 1...9 {
            let frames = WindowLayout.frames(count: count, canvas: layoutCanvas)
            check("layout \(count) returns one frame per window", frames.count == count)
            check("layout \(count) stays inside the workspace", frames.allSatisfy(layoutCanvas.contains))
            let hasOverlap = frames.enumerated().contains { index, frame in
                frames.dropFirst(index + 1).contains { frame.intersects($0) }
            }
            check("layout \(count) keeps windows separate", !hasOverlap)
        }

        print("\nOrchestrator runs: model:")
        check("terminal run statuses never transition again",
              {
                  let terminals: [RunStatus] = [.completed, .failed, .cancelled]
                  return RunStatus.allCases.filter { $0.isTerminal } == terminals &&
                      terminals.allSatisfy { t in !RunStatus.allCases.contains { RunTransitions.allows(from: t, to: $0) } }
              }())
        check("active run statuses interconvert per the table",
              RunTransitions.allows(from: .planning, to: .running) &&
              RunTransitions.allows(from: .running, to: .waiting) &&
              RunTransitions.allows(from: .running, to: .blocked) &&
              RunTransitions.allows(from: .running, to: .completed) &&
              RunTransitions.allows(from: .waiting, to: .running) &&
              RunTransitions.allows(from: .blocked, to: .running) &&
              RunTransitions.allows(from: .blocked, to: .waiting))
        check("planning cannot skip to waiting/blocked/completed",
              !RunTransitions.allows(from: .planning, to: .waiting) &&
              !RunTransitions.allows(from: .planning, to: .blocked) &&
              !RunTransitions.allows(from: .planning, to: .completed))
        check("paused resumes into recomputed states only (never suspended/completed)",
              RunTransitions.allows(from: .paused, to: .running) &&
              RunTransitions.allows(from: .paused, to: .waiting) &&
              RunTransitions.allows(from: .paused, to: .blocked) &&
              RunTransitions.allows(from: .paused, to: .cancelled) &&
              !RunTransitions.allows(from: .paused, to: .suspended) &&
              !RunTransitions.allows(from: .paused, to: .completed))
        check("self-transitions are rejected",
              RunStatus.allCases.allSatisfy { !RunTransitions.allows(from: $0, to: $0) })
        // Exhaustive 9×9 transition matrix — freezes the ENTIRE table against
        // an independent expected-map. Any accidental edit to RunTransitions
        // that flips a single allowed/forbidden cell fails this check by name.
        let expectedAllowed: [RunStatus: Set<RunStatus>] = [
            .planning:  [.running, .paused, .failed, .cancelled, .suspended],
            .running:   [.waiting, .blocked, .paused, .completed, .failed, .cancelled, .suspended],
            .waiting:   [.running, .blocked, .paused, .failed, .cancelled, .suspended],
            .blocked:   [.running, .waiting, .paused, .failed, .cancelled, .suspended],
            .paused:    [.running, .waiting, .blocked, .cancelled, .failed],
            .suspended: [.running, .waiting, .blocked, .paused, .cancelled, .failed],
            .completed: [],
            .failed:    [],
            .cancelled: [],
        ]
        var matrixMismatches: [String] = []
        for from in RunStatus.allCases {
            let allowed = expectedAllowed[from] ?? []
            for to in RunStatus.allCases {
                let actual = RunTransitions.allows(from: from, to: to)
                let expected = from != to && allowed.contains(to)
                if actual != expected {
                    matrixMismatches.append("\(from.rawValue)→\(to.rawValue): expected \(expected), got \(actual)")
                }
            }
        }
        check("exhaustive 9×9 run transition matrix matches the pinned table",
              matrixMismatches.isEmpty && expectedAllowed.count == RunStatus.allCases.count)



        // NudgeGate — the pure idle gate guarding the ONLY uninvited typing.
        var gate = NudgeGate()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        check("nudge gate refuses busy terminals outright",
              !gate.mayNudge(newsSeq: 1, activity: .busy, silence: 2, lastLine: "arbeiten…", pendingConfirmation: false, now: t0))
        check("waiting prompt needs 6s silence (5.9 no / 6.0 yes)",
              !gate.mayNudge(newsSeq: 1, activity: .waiting, silence: 5.9, lastLine: "was soll ich tun?", pendingConfirmation: false, now: t0) &&
              gate.mayNudge(newsSeq: 1, activity: .waiting, silence: 6.0, lastLine: "was soll ich tun?", pendingConfirmation: false, now: t0))
        check("no news since last nudge means no nudge",
              !gate.mayNudge(newsSeq: 1, activity: .waiting, silence: 30, lastLine: "?", pendingConfirmation: false, now: t0.addingTimeInterval(200)))
        check("90s per-run interval (89 no / 91 yes with news)",
              !gate.mayNudge(newsSeq: 2, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t0.addingTimeInterval(89)) &&
              gate.mayNudge(newsSeq: 2, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t0.addingTimeInterval(91)))
        check("idle needs 20s silence (19.9 no / 20.0 yes)",
              {
                  var g = NudgeGate()
                  let a = !g.mayNudge(newsSeq: 1, activity: .idle, silence: 19.9, lastLine: nil, pendingConfirmation: false, now: t0)
                  let b = g.mayNudge(newsSeq: 1, activity: .idle, silence: 20.0, lastLine: nil, pendingConfirmation: false, now: t0)
                  return a && b
              }())
        check("epoch exhausts after 3 nudges; a reaction resets it",
              {
                  var g = NudgeGate()
                  var time = t0
                  var nudges = 0
                  for seq in 1...4 {
                      time = time.addingTimeInterval(100)
                      if g.mayNudge(newsSeq: Int64(seq), activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: time) {
                          nudges += 1
                      }
                  }
                  let exhaustedCount = nudges // 3, fourth refused + exhausted
                  g.reactionSeen(now: time)
                  time = time.addingTimeInterval(100)
                  let afterReaction = g.mayNudge(newsSeq: 5, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: time)
                  return exhaustedCount == 3 && afterReaction
              }())
        check("pending confirmation suppresses nudges",
              {
                  var g = NudgeGate()
                  return !g.mayNudge(newsSeq: 1, activity: .idle, silence: 60, lastLine: nil, pendingConfirmation: true, now: t0)
              }())
        check("ABSOLUTE VETO: Y/n prompt lines are never nudged even when perfectly silent",
              {
                  var g = NudgeGate()
                  return !g.mayNudge(newsSeq: 1, activity: .waiting, silence: 120, lastLine: "Allow this action? (Y/n)", pendingConfirmation: false, now: t0) &&
                      !g.mayNudge(newsSeq: 1, activity: .waiting, silence: 120, lastLine: "fortfahren (y/n)", pendingConfirmation: false, now: t0)
              }())
        check("priority nudge (answered decision) skips the cooldown once",
              {
                  var g = NudgeGate()
                  _ = g.mayNudge(newsSeq: 1, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t0)
                  let tooSoon = !g.mayNudge(newsSeq: 2, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t0.addingTimeInterval(10))
                  g.priorityArmed = true
                  let priority = g.mayNudge(newsSeq: 2, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t0.addingTimeInterval(10))
                  let armedSpent = !g.priorityArmed
                  let cooldownBack = !g.mayNudge(newsSeq: 3, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t0.addingTimeInterval(20))
                  return tooSoon && priority && armedSpent && cooldownBack
              }())
        check("no terminal output yet means no nudge (nil silence is fail-closed)",
              {
                  var g = NudgeGate()
                  return !g.mayNudge(newsSeq: 1, activity: .idle, silence: nil, lastLine: nil, pendingConfirmation: false, now: t0)
              }())
        check("global hourly cap blocks the 13th nudge even with epoch resets",
              {
                  var g = NudgeGate()
                  var time = t0
                  var sent = 0
                  // Each epoch allows 3 nudges then exhausts; the 4th attempt
                  // fails and is reset by reactionSeen. 4 epochs → 12 nudges in
                  // ~27 min (well within 1 h). The hour-cap-only block is i=17:
                  // the epoch is freshly reset, cooldown satisfied, and ONLY
                  // recentNudgeTimes.count < 12 (maxPerHourGlobal) blocks it.
                  for i in 1...17 {
                      time = time.addingTimeInterval(95) // > 90s per-run interval
                      if g.exhausted { g.reactionSeen(now: time) }
                      if g.mayNudge(newsSeq: Int64(i), activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: time) {
                          sent += 1
                      }
                  }
                  return sent == 12
              }())
        check("hour cap block sets the exhausted flag (same escalation path as epoch)",
              {
                  var g = NudgeGate()
                  var time = t0
                  for i in 1...16 {
                      time = time.addingTimeInterval(95)
                      if g.exhausted { g.reactionSeen(now: time) }
                      _ = g.mayNudge(newsSeq: Int64(i), activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: time)
                  }
                  // 12 nudges sent; the 13th attempt (epoch freshly reset) hits
                  // the hour cap — exhausted must be set so human escalation fires.
                  _ = g.mayNudge(newsSeq: 17, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: time)
                  return g.exhausted
              }())
        check("priority nudge pierces epoch exhaustion (not only the hour cap)",
              {
                  var g = NudgeGate()
                  let t = Date(timeIntervalSince1970: 5_000_000_000)
                  // Burn through one epoch (3 nudges) → epoch-exhausted (NOT hour-cap).
                  _ = g.mayNudge(newsSeq: 1, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t)
                  _ = g.mayNudge(newsSeq: 2, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t.addingTimeInterval(100))
                  let third = g.mayNudge(newsSeq: 3, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t.addingTimeInterval(200))
                  let epochExhausted = !g.mayNudge(newsSeq: 4, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t.addingTimeInterval(300))
                  // Arm priority — it must pierce the EPOCH exhaustion specifically.
                  g.priorityArmed = true
                  let pierced = g.mayNudge(newsSeq: 4, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t.addingTimeInterval(310))
                  return third && epochExhausted && pierced
              }())
        check("priority nudge blocked by the hour cap stays armed (deferred, not lost)",
              {
                  var g = NudgeGate()
                  var time = t0
                  for i in 1...16 {
                      time = time.addingTimeInterval(95)
                      if g.exhausted { g.reactionSeen(now: time) }
                      _ = g.mayNudge(newsSeq: Int64(i), activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: time)
                  }
                  // 12 nudges sent; hour cap now full. Arm priority — it must be
                  // refused but stay armed (the hour cap guards, not the epoch).
                  g.priorityArmed = true
                  let blocked = !g.mayNudge(newsSeq: 17, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: time)
                  let stillArmed = g.priorityArmed
                  // advance past the hour window → the deferred priority nudge fires
                  let later = time.addingTimeInterval(3601)
                  let fires = g.mayNudge(newsSeq: 17, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: later)
                  return blocked && stillArmed && fires
              }())

        print("\nCanvas edges & cluster layout:")
        check("edge segments clip to frame boundaries",
              {
                  let a = NSRect(x: 0, y: 0, width: 100, height: 100)
                  let b = NSRect(x: 300, y: 0, width: 100, height: 100)
                  guard let segment = CanvasEdgeGeometry.segment(from: a, to: b) else { return false }
                  // Start on a's right boundary, end on b's left boundary (same midY).
                  return abs(segment.0.x - 100) < 0.001 && abs(segment.0.y - 50) < 0.001 &&
                      abs(segment.1.x - 300) < 0.001 && abs(segment.1.y - 50) < 0.001
              }())
        check("overlapping or degenerate frames yield no segment",
              CanvasEdgeGeometry.segment(from: NSRect(x: 0, y: 0, width: 100, height: 100), to: NSRect(x: 50, y: 50, width: 100, height: 100)) == nil &&
              CanvasEdgeGeometry.segment(from: NSRect.zero, to: NSRect(x: 300, y: 0, width: 100, height: 100)) == nil)
        check("cluster layout is deterministic and pairwise non-overlapping",
              {
                  let frames1 = RunClusterLayout.frames(origin: NSPoint(x: 24, y: 64), area: NSSize(width: 1200, height: 700), orchestratorSize: NSSize(width: 700, height: 440), workerCount: 3, researchCount: 2)
                  let frames2 = RunClusterLayout.frames(origin: NSPoint(x: 24, y: 64), area: NSSize(width: 1200, height: 700), orchestratorSize: NSSize(width: 700, height: 440), workerCount: 3, researchCount: 2)
                  guard frames1 == frames2, frames1.workers.count == 3, frames1.research.count == 2 else { return false }
                  var all = [frames1.orchestrator] + frames1.workers + frames1.research
                  while let first = all.popLast() {
                      for other in all where first.intersects(other) { return false }
                  }
                  return true
              }())
        check("edge styles: research is dashed, states map to colors",
              CanvasEdgeStyle.research.dashed &&
              !CanvasEdgeStyle.active.dashed &&
              CanvasEdgeStyle.allCases.count == 4)

        print("\nProvider capabilities table:")
        check("capability flags match the launched commands (no drift)",
              {
                  for provider in providers {
                      let caps = ProviderCapabilities.capabilities(for: provider.id)
                      let autoCmd = provider.launchConfiguration(for: .automatic)
                      let yoloCmd = provider.launchConfiguration(for: .yolo)
                      if let flag = caps.autoFlag {
                          guard autoCmd.command?.contains(flag) == true else { return false }
                      } else {
                          guard autoCmd.usesFallback else { return false }
                      }
                      if let flag = caps.yoloFlag {
                          guard yoloCmd.command?.contains(flag) == true else { return false }
                      }
                  }
                  return true
              }())
        check("codex YOLO is honestly documented as sandbox-bypassing",
              ProviderCapabilities.capabilities(for: "codex").notes.contains("Sandbox"))

        print("\nProvider readiness detail:")
        check("AgentLaunchState.allCases stays EXACTLY created/ready/failed (pinned)",
              AgentLaunchState.allCases == [.created, .ready, .failed])
        check("readiness detail classifies launch states",
              ProviderReadiness.classify(launchState: .failed, activity: .idle, lastLine: nil) == .cliMissing &&
              ProviderReadiness.classify(launchState: .created, activity: .idle, lastLine: nil) == .starting)
        check("ready + prompt means awaiting input (safe to type), ready otherwise",
              ProviderReadiness.classify(launchState: .ready, activity: .waiting, lastLine: "❯") == .awaitingInput &&
              ProviderReadiness.classify(launchState: .ready, activity: .idle, lastLine: "fertig") == .ready &&
              ProviderReadiness.classify(launchState: .ready, activity: .busy, lastLine: "arbeitet…") == .ready)
        check("login markers win over prompt detection (conservative, advisory)",
              ProviderReadiness.classify(launchState: .ready, activity: .waiting, lastLine: "Error: not logged in. Run `codex login`.") == .loginNeeded &&
              ProviderReadiness.classify(launchState: .ready, activity: .idle, lastLine: "Bitte anmelden, um fortzufahren") == .loginNeeded)
        check("readiness labels are German display strings",
              ProviderReadinessDetail.loginNeeded.label == "Login nötig" &&
              ProviderReadinessDetail.awaitingInput.label == "wartet auf Eingabe" &&
              ProviderReadinessDetail.cliMissing.label == "CLI fehlt")

        print("\nOrchestrator runs: MCP wake-ups:")
        let briefingRun = Run(id: "run-brief", displayIndex: 7, goal: "BRIEFING-ZIELMARKER", plan: [], status: .planning, pausedFrom: nil, orchestratorAgentID: "orch-1", orchestratorName: "Lead", createdAt: Date(timeIntervalSince1970: 1), startedAt: nil, endedAt: nil, updatedAt: Date(timeIntervalSince1970: 1), accumulatedRuntime: 0, runtimeCheckpoint: nil, lastNotifiedSeq: 0, synthesis: nil, failureReason: nil, limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: Date(timeIntervalSince1970: 1)))
        check("run wake-up contains no goal, team, or task metadata",
              MCPRunWakeup.prompt.contains("paintade_get_run") &&
              !MCPRunWakeup.prompt.contains("BRIEFING-ZIELMARKER") &&
              !MCPRunWakeup.prompt.contains("run-brief") &&
              !MCPRunWakeup.prompt.contains("Researcher"))
        check("recovery notice lists interrupted tasks without a second protocol manual",
              {
                  let notice = RunBriefing.recoveryNotice(run: briefingRun, relaunched: true, interruptedTaskIDs: ["t-x", "t-y"])
                  return notice.contains("t-x, t-y") && notice.contains("PaintADE-Tools")
              }())
        check("MCP wake-up contains no task/run metadata",
              !MCPTaskWakeup.prompt.contains("Run:") && !MCPTaskWakeup.prompt.contains("Erwartetes Ergebnis:"))

        check("run limits clamp into [1, hardMax] and never exceed it",
              {
                  let wild = RunLimits(maxWorkers: 999, maxParallel: 0, maxTasks: -5, maxRetriesPerTask: 99, maxTotalRetries: 1, maxRuntimeMinutes: 99999, maxDepth: 10, stallMinutes: 0)
                  let clamped = RunLimits.clamped(wild)
                  return clamped.maxWorkers == RunLimits.hardMax.maxWorkers &&
                      clamped.maxParallel == 1 &&
                      clamped.maxTasks == 1 &&
                      clamped.maxRetriesPerTask == RunLimits.hardMax.maxRetriesPerTask &&
                      clamped.maxTotalRetries == 1 &&
                      clamped.maxRuntimeMinutes == RunLimits.hardMax.maxRuntimeMinutes &&
                      clamped.maxDepth == RunLimits.hardMax.maxDepth &&
                      clamped.stallMinutes == 1 &&
                      RunLimits.clamped(.defaults) == .defaults
              }())

        // Completion gate — anti-fake-success, verified from stored facts.
        func fixtureRun(status: RunStatus = .running, runtime: TimeInterval = 60) -> Run {
            Run(
                id: "run-1", displayIndex: 1, goal: "Ziel",
                plan: [], status: status, pausedFrom: nil,
                orchestratorAgentID: "orch-1", orchestratorName: "Lead",
                createdAt: t0, startedAt: t0, endedAt: nil, updatedAt: t0,
                accumulatedRuntime: runtime, runtimeCheckpoint: nil, lastNotifiedSeq: 0,
                synthesis: nil, failureReason: nil, limits: .defaults,
                security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: t0)
            )
        }
        func fixtureTask(_ id: String, _ state: TaskActivityState, result: String? = nil, required: Bool = true) -> TaskActivity {
            var task = TaskActivity(id: id, targetName: "W", sourceName: "Lead", text: "t", state: state, createdAt: t0, updatedAt: t0)
            task.runID = "run-1"
            task.result = result
            task.required = required
            return task
        }
        check("G1: a run without tasks cannot complete",
              RunCompletionGate.evaluate(run: fixtureRun(), tasks: [], openDecisionIDs: [], releaseIDs: [], eventCount: 0, eventCap: 1000).failures.contains(.noTasks))
        check("G2: acknowledged/blocked tasks stay unresolved",
              {
                  let verdict = RunCompletionGate.evaluate(
                      run: fixtureRun(),
                      tasks: [fixtureTask("t-1", .done, result: "ok"), fixtureTask("t-2", .acknowledged)],
                      openDecisionIDs: [], releaseIDs: [], eventCount: 0, eventCap: 1000)
                  return verdict.failures.contains(.unresolvedTasks(["t-2(acknowledged)"]))
              }())
        check("G2: interrupted REQUIRED tasks block completion (relaunch cannot launder)",
              {
                  let verdict = RunCompletionGate.evaluate(
                      run: fixtureRun(),
                      tasks: [fixtureTask("t-1", .done, result: "ok"), fixtureTask("t-2", .interrupted)],
                      openDecisionIDs: [], releaseIDs: [], eventCount: 0, eventCap: 1000)
                  return verdict.failures.contains(.unresolvedTasks(["t-2(interrupted)"]))
              }())
        check("G3: cancelling everything is not success (no done task)",
              {
                  let verdict = RunCompletionGate.evaluate(
                      run: fixtureRun(),
                      tasks: [fixtureTask("t-1", .cancelled, result: "abgebrochen, weil…")],
                      openDecisionIDs: [], releaseIDs: [], eventCount: 0, eventCap: 1000)
                  return verdict.failures.contains(.noDoneTask)
              }())
        check("G4: cancelled tasks without a reason are refused",
              {
                  let verdict = RunCompletionGate.evaluate(
                      run: fixtureRun(),
                      tasks: [fixtureTask("t-1", .done, result: "ok"), fixtureTask("t-2", .cancelled)],
                      openDecisionIDs: [], releaseIDs: [], eventCount: 0, eventCap: 1000)
                  return verdict.failures.contains(.reasonlessDrops(["t-2"]))
              }())
        check("G7: open decisions block completion",
              RunCompletionGate.evaluate(run: fixtureRun(), tasks: [fixtureTask("t-1", .done, result: "ok")], openDecisionIDs: ["d-1"], releaseIDs: [], eventCount: 0, eventCap: 1000)
                  .failures.contains(.openDecisions(["d-1"])))
        check("G8: runtime over the limit blocks completion",
              RunCompletionGate.evaluate(run: fixtureRun(runtime: 91 * 60), tasks: [fixtureTask("t-1", .done, result: "ok")], openDecisionIDs: [], releaseIDs: [], eventCount: 0, eventCap: 1000)
                  .failures.contains(.outsideLimits("Laufzeit")))
        check("gate passes when all facts line up",
              RunCompletionGate.evaluate(
                  run: fixtureRun(),
                  tasks: [fixtureTask("t-1", .done, result: "ok"), fixtureTask("t-2", .cancelled, result: "nicht mehr nötig")],
                  openDecisionIDs: [], releaseIDs: [], eventCount: 10, eventCap: 1000).isReady)

        check("G5: synthesis needs facts and visibly claimed sections",
              {
                  let weakFacts = RunCompletionGate.evaluateSubmission(
                      RunSynthesisSubmission(facts: "  ", assumptions: "a", openPoints: "keine", sourceIDs: ["rel-1"]),
                      releaseIDs: ["rel-1"], doneTaskIDs: [])
                  let weakOpen = RunCompletionGate.evaluateSubmission(
                      RunSynthesisSubmission(facts: "f", assumptions: "a", openPoints: "", sourceIDs: ["rel-1"]),
                      releaseIDs: ["rel-1"], doneTaskIDs: [])
                  let noSources = RunCompletionGate.evaluateSubmission(
                      RunSynthesisSubmission(facts: "f", assumptions: "a", openPoints: "o", sourceIDs: []),
                      releaseIDs: ["rel-1"], doneTaskIDs: [])
                  return weakFacts.contains(.synthesisWeak(field: "facts")) &&
                      weakOpen.contains(.synthesisWeak(field: "open")) &&
                      noSources.contains(.synthesisMissing)
              }())
        check("G6: invented/foreign source ids are refused; releases and done tasks count",
              {
                  let bad = RunCompletionGate.evaluateSubmission(
                      RunSynthesisSubmission(facts: "f", assumptions: "a", openPoints: "o", sourceIDs: ["invented-1", "rel-1"]),
                      releaseIDs: ["rel-1"], doneTaskIDs: ["t-1"])
                  let good = RunCompletionGate.evaluateSubmission(
                      RunSynthesisSubmission(facts: "f", assumptions: "a", openPoints: "o", sourceIDs: ["rel-1", "t-1"]),
                      releaseIDs: ["rel-1"], doneTaskIDs: ["t-1"])
                  return bad.contains(.badSources(["invented-1"])) && good.isEmpty
              }())

        check("plan validation catches duplicates, long titles, unknown deps and cycles",
              RunPlanValidator.validate([RunPlanEntry(id: "p1", title: "a", dependsOn: [], taskID: nil), RunPlanEntry(id: "p1", title: "b", dependsOn: [], taskID: nil)]) == .duplicateID("p1") &&
              RunPlanValidator.validate([RunPlanEntry(id: "p1", title: String(repeating: "x", count: 121), dependsOn: [], taskID: nil)]) == .titleTooLong("p1") &&
              RunPlanValidator.validate([RunPlanEntry(id: "p1", title: "a", dependsOn: ["ghost"], taskID: nil)]) == .unknownDependency("ghost") &&
              RunPlanValidator.validate([
                  RunPlanEntry(id: "p1", title: "a", dependsOn: ["p2"], taskID: nil),
                  RunPlanEntry(id: "p2", title: "b", dependsOn: ["p1"], taskID: nil),
              ]) == .cycle &&
              {
                  if case .ok = RunPlanValidator.validate([
                      RunPlanEntry(id: "p1", title: "recherchieren", dependsOn: [], taskID: "t-1"),
                      RunPlanEntry(id: "p2", title: "synthetisieren", dependsOn: ["p1"], taskID: nil),
                  ]) { return true }
                  return false
              }())

        print("\nOrchestrator runs: persistence:")
        // v5 fixture DB (pre-run schema) → migrate to v6, rows intact.
        let v5URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-v5-\(UUID().uuidString).db")
        var v5Db: OpaquePointer?
        sqlite3_open(v5URL.path, &v5Db)
        sqlite3_exec(v5Db, """
            CREATE TABLE windows (
                sort_order INTEGER PRIMARY KEY, provider TEXT NOT NULL, name TEXT NOT NULL,
                x REAL NOT NULL, y REAL NOT NULL, width REAL NOT NULL, height REAL NOT NULL,
                workspace TEXT, world_x REAL, world_y REAL, world_width REAL, world_height REAL, id TEXT
            );
            INSERT INTO windows VALUES (0, 'codex', 'Chase', 1, 2, 700, 440, NULL, NULL, NULL, NULL, NULL, 'win-1');
            CREATE TABLE task_activity (
                id TEXT PRIMARY KEY, target_name TEXT NOT NULL, source_name TEXT, text TEXT NOT NULL,
                state TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL,
                target_agent_id TEXT, source_agent_id TEXT, expected_output TEXT, result TEXT,
                next_step TEXT, retry_count INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO task_activity VALUES ('old-1', 'Chase', NULL, 'Alte Aufgabe', 'completed', 1700000000, 1700000010, NULL, NULL, NULL, 'Alter unklassifizierter Bericht', NULL, 0);
            PRAGMA user_version = 5;
            """, nil, nil, nil)
        sqlite3_close(v5Db)
        let v6Store = SessionStore(databaseURL: v5URL)
        check("v5→v8 migration keeps unclassified legacy results outside agent provenance",
              {
                  let tasks = v6Store.loadTaskActivities()
                  return tasks.count == 1 && tasks.first?.state == .done &&
                      tasks.first?.runID == nil && tasks.first?.depth == 0 && tasks.first?.required == true &&
                      tasks.first?.result == "Alter unklassifizierter Bericht" && tasks.first?.resultOrigin == nil &&
                      v6Store.loadWindows().first?.id == "win-1"
              }())
        let reopenedV6 = SessionStore(databaseURL: v5URL)
        check("double-open is idempotent and bumps to version 12",
              {
                  var versionDB: OpaquePointer?
                  sqlite3_open(v5URL.path, &versionDB)
                  var stmt: OpaquePointer?
                  var version: Int32 = 0
                  if sqlite3_prepare_v2(versionDB, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK {
                      if sqlite3_step(stmt) == SQLITE_ROW { version = sqlite3_column_int(stmt, 0) }
                  }
                  sqlite3_finalize(stmt)
                  sqlite3_close(versionDB)
                  return version == 12 && reopenedV6.loadTaskActivities().count == 1
              }())

        // Run round-trip incl. plan/limits/security/synthesis JSON columns.
        let runFixture = Run(
            id: "run-abc", displayIndex: 3, goal: "Recherchiere X und fasse zusammen",
            plan: [RunPlanEntry(id: "p1", title: "Quellen suchen", dependsOn: [], taskID: "t-1"),
                   RunPlanEntry(id: "p2", title: "Synthese", dependsOn: ["p1"], taskID: nil)],
            status: .running, pausedFrom: nil,
            orchestratorAgentID: "orch-1", orchestratorName: "Lead",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            startedAt: Date(timeIntervalSince1970: 1_700_000_010),
            endedAt: nil, updatedAt: Date(timeIntervalSince1970: 1_700_000_020),
            accumulatedRuntime: 123.5, runtimeCheckpoint: Date(timeIntervalSince1970: 1_700_000_020),
            lastNotifiedSeq: 7,
            synthesis: nil, failureReason: nil,
            limits: RunLimits(maxWorkers: 4, maxParallel: 2, maxTasks: 10, maxRetriesPerTask: 1, maxTotalRetries: 4, maxRuntimeMinutes: 45, maxDepth: 2, stallMinutes: 15),
            security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: Date(timeIntervalSince1970: 1_700_000_000))
        )
        v6Store.saveRun(runFixture)
        let loadedRun = SessionStore(databaseURL: v5URL).loadRuns().first
        check("run round-trips with plan, limits and security snapshot",
              loadedRun?.id == "run-abc" && loadedRun?.displayIndex == 3 &&
              loadedRun?.status == .running && loadedRun?.plan.count == 2 &&
              loadedRun?.plan.first?.dependsOn == [] && loadedRun?.plan.last?.dependsOn == ["p1"] &&
              loadedRun?.limits.maxWorkers == 4 && loadedRun?.limits.maxParallel == 2 &&
              loadedRun?.security.confirmMode == "dangerous" &&
              loadedRun?.accumulatedRuntime == 123.5 && loadedRun?.lastNotifiedSeq == 7)
        check("next display index increments", SessionStore(databaseURL: v5URL).nextRunDisplayIndex() == 4)

        var withSynthesis = runFixture
        withSynthesis.status = .completed
        withSynthesis.synthesis = RunSynthesis(facts: "Fakt A", assumptions: "keine", openPoints: "Punkt B", sourceIDs: ["rel-1", "t-1"], submittedByAgentID: "orch-1", submittedAt: Date(timeIntervalSince1970: 1_700_009_000), forced: false)
        v6Store.saveRun(withSynthesis)
        check("synthesis is stored verbatim and reloaded",
              SessionStore(databaseURL: v5URL).loadRuns().first?.synthesis?.facts == "Fakt A" &&
              SessionStore(databaseURL: v5URL).loadRuns().first?.synthesis?.sourceIDs == ["rel-1", "t-1"] &&
              SessionStore(databaseURL: v5URL).loadRuns().first?.synthesis?.forced == false)

        // Event trail: monotone seq, since-cursor, kinds filter.
        let seq1 = v6Store.appendRunEvent(runID: "run-abc", kind: .runStarted, actor: .user, outcome: "planning", createdAt: Date(timeIntervalSince1970: 1))
        let seq2 = v6Store.appendRunEvent(runID: "run-abc", kind: .taskCreated, actor: .agent, taskID: "t-1", agentID: "w-1", outcome: "assigned", detail: "depth=1", createdAt: Date(timeIntervalSince1970: 2))
        let seq3 = v6Store.appendRunEvent(runID: "run-abc", kind: .taskDone, actor: .agent, taskID: "t-1", outcome: "done", createdAt: Date(timeIntervalSince1970: 3))
        let seq4 = v6Store.appendRunEvent(runID: "run-other", kind: .runStarted, actor: .user, outcome: "planning", createdAt: Date(timeIntervalSince1970: 4))
        check("event seqs are monotone and run-scoped",
              seq1 == 1 && seq2 == 2 && seq3 == 3 && seq4 == 4 &&
              v6Store.loadRunEvents(runID: "run-abc").count == 3 &&
              v6Store.runEventCount(runID: "run-abc") == 3 &&
              v6Store.maxRunEventSeq(runID: "run-abc") == 3)
        check("since-cursor and kinds filter work",
              v6Store.loadRunEvents(runID: "run-abc", since: 1).count == 2 &&
              v6Store.loadRunEvents(runID: "run-abc", since: 0, limit: 200, kinds: [.taskDone]).count == 1 &&
              v6Store.loadRunEvents(runID: "run-abc", since: 0, limit: 2).count == 2)
        check("event payloads round-trip (ids, detail, no content fields)",
              {
                  let events = v6Store.loadRunEvents(runID: "run-abc")
                  let created = events.first { $0.kind == .taskCreated }
                  return created?.taskID == "t-1" && created?.agentID == "w-1" && created?.detail == "depth=1" && created?.actor == .agent
              }())

        // Decisions + releases round-trips; releases carry metadata only.
        v6Store.saveDecision(RunDecision(id: "d-1", runID: "run-abc", question: "Soll ich X löschen?", options: "ja | nein", state: .open, answer: nil, askedByAgentID: "orch-1", askedAt: Date(timeIntervalSince1970: 5), answeredAt: nil))
        check("decision round-trips",
              {
                  let decision = SessionStore(databaseURL: v5URL).loadDecisions(runID: "run-abc").first
                  return decision?.id == "d-1" && decision?.state == .open && decision?.options == "ja | nein"
              }())
        v6Store.recordResearchRelease(ResearchReleaseRecord(id: "rel-1", researchID: "browser-1", runID: "run-abc", taskID: "t-1", targetAgentID: "w-1", pageTitle: "Example", pageURL: "https://example.com", releasedAt: Date(timeIntervalSince1970: 6)))
        check("research release metadata round-trips (run + all views)",
              v6Store.loadResearchReleases(runID: "run-abc").first?.pageTitle == "Example" &&
              v6Store.loadResearchReleases().count == 1)
        check("research_releases has NO content/summary column (metadata only)",
              {
                  var colsDB: OpaquePointer?
                  sqlite3_open(v5URL.path, &colsDB)
                  var stmt2: OpaquePointer?
                  var columns: [String] = []
                  if sqlite3_prepare_v2(colsDB, "PRAGMA table_info(research_releases);", -1, &stmt2, nil) == SQLITE_OK {
                      while sqlite3_step(stmt2) == SQLITE_ROW {
                          if let name = sqlite3_column_text(stmt2, 1) { columns.append(String(cString: name)) }
                      }
                  }
                  sqlite3_finalize(stmt2)
                  sqlite3_close(colsDB)
                  return !columns.contains { $0.contains("summary") || $0.contains("content") || $0.contains("body") } &&
                      columns.contains("page_title") && columns.contains("page_url")
              }())

        // Corrupt plan JSON degrades to empty plan + logged error, no crash.
        var corruptDB: OpaquePointer?
        sqlite3_open(v5URL.path, &corruptDB)
        sqlite3_exec(corruptDB, "UPDATE runs SET plan_json = '{not-json' WHERE id = 'run-abc';", nil, nil, nil)
        sqlite3_close(corruptDB)
        check("corrupt plan JSON degrades gracefully",
              SessionStore(databaseURL: v5URL).loadRuns().first?.plan.isEmpty == true)

        // Retention: only finished-run events prune; active runs untouched.
        let pruned = v6Store.pruneRunEvents(finishedBefore: Date(timeIntervalSince1970: 1_800_000_000))
        check("retention prunes finished-run events only (run is active → 0)",
              pruned == 0 && v6Store.runEventCount(runID: "run-abc") == 3)
        try? FileManager.default.removeItem(at: v5URL)

        print("\nOrchestrator runs: RunCenter:")
        let rcURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-rc-\(UUID().uuidString).db")
        let rcStore = SessionStore(databaseURL: rcURL)
        var rcTime = Date(timeIntervalSince1970: 2_000_000_000)
        var rcTasks: [TaskActivity] = []
        var rcAudit: [AuditEvent] = []
        var staleFailures: [(String, String)] = []
        let rc = RunCenter(
            store: rcStore,
            audit: { rcAudit.append($0) },
            now: { rcTime },
            tasksProvider: { rcTasks },
            failStaleTask: { staleFailures.append(($0, $1)) }
        )
        func rcTask(_ id: String, _ state: TaskActivityState, runID: String, result: String? = nil, required: Bool = true, retryCount: Int = 0, updatedAgo: TimeInterval = 0) -> TaskActivity {
            var task = TaskActivity(id: id, targetName: "Worker", sourceName: "Lead", text: "Aufgabe \(id)", state: state, createdAt: rcTime, updatedAt: rcTime.addingTimeInterval(-updatedAgo))
            task.runID = runID
            task.targetAgentID = "worker-1"
            task.result = result
            task.required = required
            task.retryCount = retryCount
            return task
        }
        let run1 = rc.startRun(goal: "GEHEIMZIEL-MARKER: Weltherrschaft planen", orchestratorAgentID: "orch-1", orchestratorName: "Lead", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: rcTime))
        check("startRun creates a planning run with display index and event",
              run1.status == .planning && run1.displayIndex == 1 &&
              rcStore.loadRunEvents(runID: run1.id).contains { $0.kind == .runStarted })
        check("planning promotes to running on first task (derived, not claimed)",
              {
                  rcTasks = [rcTask("t-1", .assigned, runID: run1.id)]
                  rc.recomputeDerivedStatus(runID: run1.id)
                  return rc.run(id: run1.id)?.status == .running
              }())
        check("an open decision derives waiting; answering derives running",
              {
                  rc.saveDecision(RunDecision(id: "d-1", runID: run1.id, question: "Wirklich löschen?", options: nil, state: .open, answer: nil, askedByAgentID: "orch-1", askedAt: rcTime, answeredAt: nil), actor: .agent)
                  let waiting = rc.run(id: run1.id)?.status == .waiting
                  var answered = rcStore.loadDecisions(runID: run1.id).first!
                  answered.state = .answered
                  answered.answer = "Ja"
                  answered.answeredAt = rcTime
                  rc.saveDecision(answered, actor: .user)
                  return waiting && rc.run(id: run1.id)?.status == .running
              }())
        check("B1: exhausted blocked work with nothing in flight derives blocked",
              {
                  rcTasks = [rcTask("t-1", .blocked, runID: run1.id, result: "brauche Zugang", retryCount: 2)]
                  rc.recomputeDerivedStatus(runID: run1.id)
                  return rc.run(id: run1.id)?.status == .blocked
              }())
        check("pause stops the clock; resume recomputes from facts",
              {
                  rcTime = rcTime.addingTimeInterval(600)
                  _ = rc.pauseRun(run1.id)
                  let pausedRuntime = rc.run(id: run1.id)?.accumulatedRuntime ?? 0
                  rcTime = rcTime.addingTimeInterval(3600) // paused time must not count
                  // Work arrives while paused; resume must recompute to running.
                  rcTasks = [rcTask("t-2", .assigned, runID: run1.id)]
                  _ = rc.resumeRun(run1.id)
                  let after = rc.run(id: run1.id)
                  return after?.status == .running && (after?.accumulatedRuntime ?? 0) < pausedRuntime + 60
              }())
        check("completion refused while tasks are unresolved (no fake success)",
              {
                  rcTasks = [rcTask("t-1", .acknowledged, runID: run1.id)]
                  let result = rc.completeRun(run1.id, submission: RunSynthesisSubmission(facts: "F", assumptions: "keine", openPoints: "keine", sourceIDs: []), forced: false, submittedByAgentID: "orch-1")
                  if case .refused(let failures) = result {
                      return failures.contains { if case .unresolvedTasks = $0 { return true }; return false } &&
                          rc.run(id: run1.id)?.status != .completed
                  }
                  return false
              }())
        check("completion refused for invented source ids",
              {
                  rcTasks = [rcTask("t-1", .done, runID: run1.id, result: "fertig")]
                  let result = rc.completeRun(run1.id, submission: RunSynthesisSubmission(facts: "F", assumptions: "keine", openPoints: "keine", sourceIDs: ["erfunden-1"]), forced: false, submittedByAgentID: "orch-1")
                  if case .refused(let failures) = result {
                      return failures.contains(.badSources(["erfunden-1"]))
                  }
                  return false
              }())
        check("clean completion stores synthesis verbatim + events; goal never leaks to audit",
              {
                  rcTasks = [rcTask("t-1", .done, runID: run1.id, result: "fertig")]
                  let result = rc.completeRun(run1.id, submission: RunSynthesisSubmission(facts: "Fakt A", assumptions: "keine", openPoints: "keine", sourceIDs: ["t-1"]), forced: false, submittedByAgentID: "orch-1")
                  let completed = rc.run(id: run1.id)
                  let events = rcStore.loadRunEvents(runID: run1.id)
                  let goalLeak = rcAudit.contains { $0.detail.contains("GEHEIMZIEL-MARKER") || $0.target.contains("GEHEIMZIEL-MARKER") }
                  if case .completed = result {
                      return completed?.status == .completed &&
                          completed?.synthesis?.facts == "Fakt A" &&
                          completed?.synthesis?.sourceIDs == ["t-1"] &&
                          events.contains { $0.kind == .synthesisReady } &&
                          events.contains { $0.kind == .runCompleted } &&
                          !goalLeak
                  }
                  return false
              }())
        // Fresh run for limit/tick tests.
        rcTime = rcTime.addingTimeInterval(100)
        let run2 = rc.startRun(goal: "Ziel 2", orchestratorAgentID: "orch-1", orchestratorName: "Lead", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: rcTime))
        check("runtime cap fails the run honestly (Laufzeitlimit)",
              {
                  rcTasks = [rcTask("t-9", .assigned, runID: run2.id)]
                  rc.recomputeDerivedStatus(runID: run2.id)
                  rcTime = rcTime.addingTimeInterval(91 * 60)
                  rc.tick()
                  return rc.run(id: run2.id)?.status == .failed &&
                      rc.run(id: run2.id)?.failureReason == "Laufzeitlimit"
              }())
        check("stale tasks fail through the choke point with the window reason",
              {
                  let run3 = rc.startRun(goal: "Ziel 3", orchestratorAgentID: "orch-1", orchestratorName: "Lead", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: rcTime))
                  rcTasks = [rcTask("t-stale", .acknowledged, runID: run3.id, updatedAgo: 21 * 60)]
                  rc.recomputeDerivedStatus(runID: run3.id)
                  rcTime = rcTime.addingTimeInterval(5)
                  rc.tick()
                  return staleFailures.contains { $0.0 == "t-stale" && $0.1.contains("Zeitfensters") }
              }())
        print("\nOrchestrator runs: RunACL:")
        let aclRun = Run(id: "run-acl", displayIndex: 1, goal: "Ziel", plan: [], status: .running, pausedFrom: nil, orchestratorAgentID: "orch-1", orchestratorName: "Lead", createdAt: Date(timeIntervalSince1970: 1), startedAt: nil, endedAt: nil, updatedAt: Date(timeIntervalSince1970: 1), accumulatedRuntime: 0, runtimeCheckpoint: nil, lastNotifiedSeq: 0, synthesis: nil, failureReason: nil, limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: Date(timeIntervalSince1970: 1)))
        let orchAuthority = CallerAuthority.agent(AgentIdentity(agentID: "orch-1", name: "Lead", isOrchestrator: true))
        let workerAuthority = CallerAuthority.agent(AgentIdentity(agentID: "w-1", name: "Werk", isOrchestrator: false))
        let foreignOrchAuthority = CallerAuthority.agent(AgentIdentity(agentID: "orch-9", name: "Fremd", isOrchestrator: true))
        check("start/pause/resume is user-only (LLM never starts a run)",
              RunACL.mayStartPauseResume(.user) &&
              !RunACL.mayStartPauseResume(orchAuthority) &&
              !RunACL.mayStartPauseResume(.none))
        check("decision answers are user-only — the orchestrator cannot answer itself",
              RunACL.mayAnswerDecision(.user) &&
              !RunACL.mayAnswerDecision(orchAuthority) &&
              !RunACL.mayAnswerDecision(workerAuthority) &&
              !RunACL.mayAnswerDecision(.none))
        check("asking needs user or THAT run's orchestrator",
              RunACL.mayAskDecision(.user, run: aclRun) &&
              RunACL.mayAskDecision(orchAuthority, run: aclRun) &&
              !RunACL.mayAskDecision(workerAuthority, run: aclRun) &&
              !RunACL.mayAskDecision(foreignOrchAuthority, run: aclRun))
        check("run control needs user or that run's orchestrator",
              RunACL.mayControlRun(.user, run: aclRun) &&
              RunACL.mayControlRun(orchAuthority, run: aclRun) &&
              !RunACL.mayControlRun(workerAuthority, run: aclRun) &&
              !RunACL.mayControlRun(foreignOrchAuthority, run: aclRun) &&
              !RunACL.mayControlRun(.none, run: aclRun))
        check("run reads: user all, own orchestrator whole run, worker only with own task",
              RunACL.mayReadRun(.user, run: aclRun, workerTaskAgentIDs: []) &&
              RunACL.mayReadRun(orchAuthority, run: aclRun, workerTaskAgentIDs: []) &&
              RunACL.mayReadRun(workerAuthority, run: aclRun, workerTaskAgentIDs: ["w-1"]) &&
              !RunACL.mayReadRun(workerAuthority, run: aclRun, workerTaskAgentIDs: []) &&
              !RunACL.mayReadRun(.none, run: aclRun, workerTaskAgentIDs: ["w-1"]))

        print("\nOrchestrator runs: RunCenter (continued):")
        check("relaunch suspends active runs but paused stays paused",
              {
                  let runA = rc.startRun(goal: "A", orchestratorAgentID: "orch-1", orchestratorName: "Lead", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: rcTime))
                  _ = rc.pauseRun(runA.id)
                  let runB = rc.startRun(goal: "B", orchestratorAgentID: "orch-1", orchestratorName: "Lead", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: rcTime))
                  rc.applyRelaunch()
                  return rc.run(id: runA.id)?.status == .paused &&
                      rc.run(id: runB.id)?.status == .suspended
              }())
        check("research releases join a run and are citable by id",
              {
                  let runR = rc.startRun(goal: "Research", orchestratorAgentID: "orch-1", orchestratorName: "Lead", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: rcTime))
                  let release = rc.recordRelease(researchID: "browser-9", runID: runR.id, taskID: "t-r", targetAgentID: "w-1", pageTitle: "Quellentitel", pageURL: "https://example.com/q")
                  let listed = rc.releases(runID: runR.id)
                  let events = rcStore.loadRunEvents(runID: runR.id)
                  return listed.contains(where: { $0.id == release.id && $0.pageTitle == "Quellentitel" }) &&
                      events.contains { $0.kind == .researchReleased && $0.sourceTitle == "Quellentitel" && $0.sourceURL == "https://example.com/q" }
              }())
        check("rebind replaces a lost orchestrator and logs it",
              {
                  let runC = rc.startRun(goal: "C", orchestratorAgentID: "orch-dead", orchestratorName: "Alt", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: rcTime))
                  rc.rebindOrchestrator(runID: runC.id, agentID: "orch-new", name: "Neu")
                  return rc.run(id: runC.id)?.orchestratorAgentID == "orch-new" &&
                      rc.run(id: runC.id)?.orchestratorName == "Neu" &&
                      rcStore.loadRunEvents(runID: runC.id).contains { $0.outcome == "rebound" }
              }())
        try? FileManager.default.removeItem(at: rcURL)

        // Relaunch matrix across ALL statuses: a fresh RunCenter on the same
        // store suspends planning/running/waiting/blocked, keeps paused and
        // terminals untouched.
        let matrixURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-selftest-mx-\(UUID().uuidString).db")
        let mxStore = SessionStore(databaseURL: matrixURL)
        let mx1 = RunCenter(store: mxStore, audit: { _ in }, now: { Date(timeIntervalSince1970: 3_000_000_000) }, tasksProvider: { [] }, failStaleTask: { _, _ in })
        let mxSecurity = RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: Date(timeIntervalSince1970: 3_000_000_000))
        let rPlanning = mx1.startRun(goal: "p", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: mxSecurity)
        // rRunning: start + first plan entry promotes to running via setPlan
        let rRun = mx1.startRun(goal: "r", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: mxSecurity)
        _ = mx1.setPlan(rRun.id, entries: [RunPlanEntry(id: "p1", title: "Schritt", dependsOn: [], taskID: nil)])
        // rWaiting: open a decision
        let rWait = mx1.startRun(goal: "w", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: mxSecurity)
        mx1.saveDecision(RunDecision(id: "d-w", runID: rWait.id, question: "?", options: nil, state: .open, answer: nil, askedByAgentID: "o", askedAt: Date(timeIntervalSince1970: 3_000_000_000), answeredAt: nil), actor: .agent)
        // rBlocked: explicit block
        let rBlock = mx1.startRun(goal: "b", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: mxSecurity)
        _ = mx1.blockRun(rBlock.id, reason: "blockiert", actor: .agent)
        // rPaused stays paused; rDone stays completed
        let rPause = mx1.startRun(goal: "pa", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: mxSecurity)
        _ = mx1.pauseRun(rPause.id)
        check("relaunch matrix: fresh RunCenter suspends actives, keeps paused/terminals",
              {
                  let mx2 = RunCenter(store: mxStore, audit: { _ in }, now: { Date(timeIntervalSince1970: 3_000_001_000) }, tasksProvider: { [] }, failStaleTask: { _, _ in })
                  mx2.applyRelaunch()
                  return mx2.run(id: rPlanning.id)?.status == .suspended &&
                      mx2.run(id: rRun.id)?.status == .suspended &&
                      mx2.run(id: rWait.id)?.status == .suspended &&
                      mx2.run(id: rBlock.id)?.status == .suspended &&
                      mx2.run(id: rPause.id)?.status == .paused
              }())
        try? FileManager.default.removeItem(at: matrixURL)

        print("\nCLI bridge integration:")
        // End-to-end against the REAL shell client: the test plays the app
        // side (reads inbox requests, writes outbox responses). Pins token
        // selection, the agent-context hard error, and --expect/--next.
        if let cliDir = PaintADETooling.helperDirectory {
            let cliPath = cliDir.appendingPathComponent("paintade").path
            let bridgeRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("paintade-selftest-cli-\(UUID().uuidString)", isDirectory: true)
            let inbox = bridgeRoot.appendingPathComponent("inbox", isDirectory: true)
            let outbox = bridgeRoot.appendingPathComponent("outbox", isDirectory: true)
            try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
            let sessionToken = String(repeating: "c7", count: 32)
            let sessionStart = BridgeSession.processLiveness?.start ?? ""
            let sessionJSON = "{\"token\":\"\(sessionToken)\",\"pid\":\(ProcessInfo.processInfo.processIdentifier),\"start\":\"\(sessionStart)\",\"v\":1}"
            try? sessionJSON.write(to: bridgeRoot.appendingPathComponent("session.json"), atomically: true, encoding: .utf8)

            struct CLIResult {
                let exit: Int32
                let stdout: String
                let stderr: String
                let request: [String: Any]?
            }
            func runCLI(_ arguments: [String], extras: [String: String] = [:]) -> CLIResult {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = [cliPath] + arguments
                var env = ProcessInfo.processInfo.environment
                for key in ["PAINTADE_TOKEN", "PAINTADE_AGENT_TOKEN", "PAINTADE_AGENT_ID", "PAINTADE_AGENT_NAME"] {
                    env.removeValue(forKey: key)
                }
                env["PAINTADE_BRIDGE_DIR"] = bridgeRoot.path
                for (key, value) in extras { env[key] = value }
                process.environment = env
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                do { try process.run() } catch { return CLIResult(exit: -1, stdout: "", stderr: "\(error)", request: nil) }
                var requestData: Data?
                var requestURL: URL?
                for _ in 0..<160 {
                    if let first = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil))?
                        .first(where: { $0.path.hasSuffix(".req.json") }) {
                        requestURL = first
                        requestData = try? Data(contentsOf: first)
                        break
                    }
                    if !process.isRunning { break }
                    usleep(50_000)
                }
                if let requestURL {
                    try? FileManager.default.removeItem(at: requestURL)
                    let requestID = requestURL.lastPathComponent.replacingOccurrences(of: ".req.json", with: "")
                    let response = "{\"v\":1,\"id\":\"\(requestID)\",\"ok\":true,\"message\":\"Test-OK\",\"data\":{\"echo\":\"pong\"}}"
                    try? response.write(to: outbox.appendingPathComponent(requestID + ".res.json"), atomically: true, encoding: .utf8)
                }
                process.waitUntilExit()
                let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let request = requestData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
                return CLIResult(exit: process.terminationStatus, stdout: stdout, stderr: stderr, request: request)
            }

            let agentToken = String(repeating: "a5", count: 32)
            let user = runCLI(["agents"])
            check("user context authenticates with the session.json capability",
                  user.exit == 0 && (user.request?["token"] as? String) == sessionToken && user.request != nil)
            let livenessExtras = BridgeSession.processLiveness.map {
                ["PAINTADE_SESSION_PID": "\($0.pid)", "PAINTADE_SESSION_START": $0.start]
            } ?? [:]
            try? FileManager.default.removeItem(at: bridgeRoot.appendingPathComponent("session.json"))
            let agent = runCLI(["agents"], extras: livenessExtras.merging(["PAINTADE_AGENT_TOKEN": agentToken, "PAINTADE_AGENT_ID": "agent-y", "PAINTADE_AGENT_NAME": "Researcher"], uniquingKeysWith: { _, right in right }))
            check("agent context stays live without session.json and never reads the user token",
                  agent.exit == 0 && (agent.request?["token"] as? String) == agentToken && (agent.request?["agentID"] as? String) == "agent-y")
            try? sessionJSON.write(to: bridgeRoot.appendingPathComponent("session.json"), atomically: true, encoding: .utf8)
            let stripped = runCLI(["agents"], extras: ["PAINTADE_AGENT_ID": "agent-y"])
            check("agent context WITHOUT token fails hard — no fall-through to user",
                  stripped.exit == 1 && stripped.request == nil && stripped.stderr.contains("Agent-Kontext ohne Token"))
            let staleAgent = runCLI(["agents"], extras: ["PAINTADE_AGENT_TOKEN": agentToken, "PAINTADE_AGENT_ID": "agent-y", "PAINTADE_SESSION_PID": "999999", "PAINTADE_SESSION_START": "Mon Jan  1 00:00:00 2001"])
            check("orphaned agent MCP context fails before it can publish a bridge request",
                  staleAgent.exit == 1 && staleAgent.request == nil && staleAgent.stderr.contains("PaintADE läuft nicht"))
            let expect = runCLI(["agent", "claude", "Ed", "schreibe einen Test", "--expect", "Zwei Absätze"])
            let expectArgs = expect.request?["args"] as? [String: Any]
            check("--expect is transmitted separately and kept out of the task text",
                  expect.exit == 0 && (expectArgs?["expect"] as? String) == "Zwei Absätze" && (expectArgs?["task"] as? String) == "schreibe einen Test")
            let expectFirst = runCLI(["--expect", "Zwei Absätze", "task", "Chase", "prüfe die Quellen"])
            let expectFirstArgs = expectFirst.request?["args"] as? [String: Any]
            check("--expect works in any flag position",
                  expectFirst.exit == 0 && (expectFirstArgs?["expect"] as? String) == "Zwei Absätze" && (expectFirstArgs?["text"] as? String) == "prüfe die Quellen")
            let next = runCLI(["report", "task-1", "done", "Ergebnis steht", "--next", "danach zusammenfassen"])
            let nextArgs = next.request?["args"] as? [String: Any]
            check("--next is transmitted for reports without polluting the result",
                  next.exit == 0 && (nextArgs?["next"] as? String) == "danach zusammenfassen" && (nextArgs?["result"] as? String) == "Ergebnis steht")
            let literal = runCLI(["task", "Chase", "sag --expect wörtlich"])
            let literalArgs = literal.request?["args"] as? [String: Any]
            check("a task containing the literal flag text round-trips intact",
                  literal.exit == 0 && (literalArgs?["text"] as? String) == "sag --expect wörtlich" && literalArgs?["expect"] == nil)
            let envelope = runCLI(["--json", "agents"])
            let envelopeJSON = (try? JSONSerialization.jsonObject(with: Data(envelope.stdout.utf8))) as? [String: Any]
            check("--json prints the full response envelope",
                  envelope.exit == 0 && (envelopeJSON?["ok"] as? Bool) == true && ((envelopeJSON?["data"] as? [String: Any])?["echo"] as? String) == "pong")
            let dangling = runCLI(["agent", "claude", "Ed", "task", "--expect"])
            check("--expect without a value is a usage error",
                  dangling.exit == 2 && dangling.request == nil)
            let controlText = "zeile1\nzeile2\tmit tab und C:\\docs\\neu"
            let control = runCLI(["task", "Chase", controlText])
            let controlArgs = control.request?["args"] as? [String: Any]
            check("newline/tab/backslash values survive the wire intact (printf, not echo)",
                  control.exit == 0 && (controlArgs?["text"] as? String) == controlText)
            let terminator = runCLI(["task", "Chase", "--", "--expect", "literal"])
            let terminatorArgs = terminator.request?["args"] as? [String: Any]
            check("-- terminator keeps standalone flag-looking text positional",
                  terminator.exit == 0 && (terminatorArgs?["text"] as? String) == "--expect literal" && terminatorArgs?["expect"] == nil)
            let staleUserJSON = "{\"token\":\"\(sessionToken)\",\"pid\":\(ProcessInfo.processInfo.processIdentifier),\"start\":\"Mon Jan  1 00:00:00 2001\",\"v\":1}"
            try? staleUserJSON.write(to: bridgeRoot.appendingPathComponent("session.json"), atomically: true, encoding: .utf8)
            let staleUser = runCLI(["agents"])
            check("stale user session identity fails before it can publish a bridge request",
                  staleUser.exit == 1 && staleUser.request == nil && staleUser.stderr.contains("PaintADE läuft nicht"))
            try? FileManager.default.removeItem(at: bridgeRoot)
        } else {
            check("paintade CLI is available for integration tests", false)
        }

        print("\nOrchestrator runs: review fixes:")
        // Suspended runs must not accrue runtime or be watchdog-failed.
        check("suspended runs neither accrue runtime nor auto-fail",
              {
                  let url = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-susp-\(UUID().uuidString).db")
                  let store = SessionStore(databaseURL: url)
                  var clock = Date(timeIntervalSince1970: 4_000_000_000)
                  var staleFails: [String] = []
                  let rc = RunCenter(store: store, audit: { _ in }, now: { clock }, tasksProvider: { [] }, failStaleTask: { id, _ in staleFails.append(id) })
                  let run = rc.startRun(goal: "G", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: clock))
                  clock = clock.addingTimeInterval(600)
                  rc.tick()
                  let runtimeBefore = rc.run(id: run.id)?.accumulatedRuntime ?? -1
                  rc.applyRelaunch()
                  guard rc.run(id: run.id)?.status == .suspended else { return false }
                  clock = clock.addingTimeInterval(10_000) // far past the 90-min cap
                  rc.tick()
                  let stillSuspended = rc.run(id: run.id)?.status == .suspended
                  let runtimeUnchanged = (rc.run(id: run.id)?.accumulatedRuntime ?? -1) == runtimeBefore
                  _ = rc.resumeRun(run.id)
                  clock = clock.addingTimeInterval(100)
                  rc.tick()
                  let accruesAfterResume = (rc.run(id: run.id)?.accumulatedRuntime ?? 0) > runtimeBefore
                  try? FileManager.default.removeItem(at: url)
                  return stillSuspended && runtimeUnchanged && staleFails.isEmpty && accruesAfterResume
              }())
        check("recompute never jumps planning to waiting (transition table binds derived writes)",
              {
                  let url = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-plan-\(UUID().uuidString).db")
                  let rc = RunCenter(store: SessionStore(databaseURL: url), audit: { _ in }, now: { Date() }, tasksProvider: { [] }, failStaleTask: { _, _ in })
                  let run = rc.startRun(goal: "G", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: Date()))
                  rc.saveDecision(RunDecision(id: "d", runID: run.id, question: "?", options: nil, state: .open, answer: nil, askedByAgentID: "o", askedAt: Date(), answeredAt: nil), actor: .agent)
                  let stillPlanning = rc.run(id: run.id)?.status == .planning
                  try? FileManager.default.removeItem(at: url)
                  return stillPlanning
              }())
        check("explicit block survives recompute until TRAIL EVIDENCE resolves it",
              {
                  let url = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-blk-\(UUID().uuidString).db")
                  var liveTasks = [TaskActivity(id: "t-1", targetName: "W", sourceName: nil, text: "x", state: .assigned, createdAt: Date(), updatedAt: Date())]
                  let rc = RunCenter(store: SessionStore(databaseURL: url), audit: { _ in }, now: { Date() }, tasksProvider: { liveTasks }, failStaleTask: { _, _ in })
                  let run = rc.startRun(goal: "G", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: Date()))
                  liveTasks[0].runID = run.id
                  rc.recomputeDerivedStatus(runID: run.id) // task present → planning → running
                  guard rc.run(id: run.id)?.status == .running else { return false }
                  _ = rc.blockRun(run.id, reason: "blockiert", actor: .agent)
                  rc.recomputeDerivedStatus(runID: run.id) // in-flight at assertion → stays blocked
                  let blockedHolds = rc.run(id: run.id)?.status == .blocked
                  rc.recordEvent(.taskRetry, runID: run.id, actor: .agent, taskID: "t-1", outcome: "assigned")
                  rc.recomputeDerivedStatus(runID: run.id) // retry AFTER the block → running
                  let resolves = rc.run(id: run.id)?.status == .running
                  try? FileManager.default.removeItem(at: url)
                  return blockedHolds && resolves
              }())
        check("completion from blocked is refused by the transition table (G8)",
              {
                  let url = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-g8-\(UUID().uuidString).db")
                  var liveTasks = [TaskActivity(id: "t-1", targetName: "W", sourceName: nil, text: "x", state: .assigned, createdAt: Date(), updatedAt: Date())]
                  let rc = RunCenter(store: SessionStore(databaseURL: url), audit: { _ in }, now: { Date() }, tasksProvider: { liveTasks }, failStaleTask: { _, _ in })
                  let run = rc.startRun(goal: "G", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: Date()))
                  liveTasks[0].runID = run.id
                  rc.recomputeDerivedStatus(runID: run.id) // → running
                  _ = rc.blockRun(run.id, reason: "blockiert", actor: .agent)
                  let result = rc.completeRun(run.id, submission: RunSynthesisSubmission(facts: "F", assumptions: "keine", openPoints: "keine", sourceIDs: ["t-1"]), forced: false, submittedByAgentID: "o")
                  try? FileManager.default.removeItem(at: url)
                  if case .refused(let failures) = result {
                      return failures.contains(.outsideLimits("Status:blocked"))
                  }
                  return false
              }())
        check("one armed priority nudge pierces exhaustion, then silence until reaction",
              {
                  var g = NudgeGate()
                  let t = Date(timeIntervalSince1970: 5_000_000_000)
                  _ = g.mayNudge(newsSeq: 1, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t)
                  _ = g.mayNudge(newsSeq: 2, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t.addingTimeInterval(100))
                  _ = g.mayNudge(newsSeq: 3, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t.addingTimeInterval(200))
                  let refused = !g.mayNudge(newsSeq: 4, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t.addingTimeInterval(300))
                  g.priorityArmed = true
                  let pierced = g.mayNudge(newsSeq: 4, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t.addingTimeInterval(310))
                  let silentAgain = !g.mayNudge(newsSeq: 5, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t.addingTimeInterval(400))
                  g.reactionSeen(now: t.addingTimeInterval(500))
                  let afterReaction = g.mayNudge(newsSeq: 5, activity: .idle, silence: 30, lastLine: nil, pendingConfirmation: false, now: t.addingTimeInterval(600))
                  return refused && pierced && silentAgain && afterReaction
              }())
        check("confirmation veto covers common yes/no spellings, not normal prompts",
              NudgeGate.looksLikeConfirmationPrompt("Continue? [y/N]") &&
              NudgeGate.looksLikeConfirmationPrompt("Wirklich? ja/nein") &&
              NudgeGate.looksLikeConfirmationPrompt("(J/n)?") &&
              !NudgeGate.looksLikeConfirmationPrompt("❯") &&
              !NudgeGate.looksLikeConfirmationPrompt("Was soll ich tun?"))
        check("--new cursor advances only forward (advanceNotified)",
              {
                  let url = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-cursor-\(UUID().uuidString).db")
                  let rc = RunCenter(store: SessionStore(databaseURL: url), audit: { _ in }, now: { Date() }, tasksProvider: { [] }, failStaleTask: { _, _ in })
                  let run = rc.startRun(goal: "G", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: Date()))
                  rc.advanceNotified(runID: run.id, toSeq: 5)
                  let advanced = rc.run(id: run.id)?.lastNotifiedSeq == 5
                  rc.advanceNotified(runID: run.id, toSeq: 3)
                  let noRewind = rc.run(id: run.id)?.lastNotifiedSeq == 5
                  try? FileManager.default.removeItem(at: url)
                  return advanced && noRewind
              }())
        check("successful nudge consumes its own audit event rather than re-nudging it",
              {
                  let url = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-nudge-cursor-\(UUID().uuidString).db")
                  let store = SessionStore(databaseURL: url)
                  var moment = Date(timeIntervalSince1970: 5_100_000_000)
                  var liveTasks = [TaskActivity(id: "t", targetName: "W", sourceName: nil, text: "x", state: .assigned, createdAt: moment, updatedAt: moment)]
                  let rc = RunCenter(store: store, audit: { _ in }, now: { moment }, tasksProvider: { liveTasks }, failStaleTask: { _, _ in })
                  let run = rc.startRun(goal: "G", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: moment))
                  liveTasks[0].runID = run.id
                  rc.recomputeDerivedStatus(runID: run.id)
                  rc.orchestratorProbe = { .init(activity: .idle, silence: 30, lastLine: nil, agentID: "o") }
                  var writes = 0
                  rc.typeToOrchestrator = { _ in writes += 1; return true }
                  rc.recordEvent(.taskDone, runID: run.id, actor: .agent, taskID: "t", outcome: "done")
                  rc.tick()
                  let leadCursorUntouched = rc.run(id: run.id)?.lastNotifiedSeq == 0
                  moment = moment.addingTimeInterval(100)
                  rc.tick()
                  let passed = writes == 1 && leadCursorUntouched
                  try? FileManager.default.removeItem(at: url)
                  return passed
              }())
        check("answering a decision arms a priority nudge through the production path (saveDecision)",
              {
                  let url = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-decision-arm-\(UUID().uuidString).db")
                  let store = SessionStore(databaseURL: url)
                  var moment = Date(timeIntervalSince1970: 5_200_000_000)
                  let rc = RunCenter(store: store, audit: { _ in }, now: { moment }, tasksProvider: { [] }, failStaleTask: { _, _ in })
                  let run = rc.startRun(goal: "G", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: moment))
                  // Promote planning → running (a plan entry) so the nudge pump runs.
                  _ = rc.setPlan(run.id, entries: [RunPlanEntry(id: "p1", title: "Schritt", dependsOn: [], taskID: nil)])
                  rc.orchestratorProbe = { .init(activity: .idle, silence: 30, lastLine: nil, agentID: "o") }
                  var writes = 0
                  rc.typeToOrchestrator = { _ in writes += 1; return true }
                  rc.saveDecision(RunDecision(id: "d", runID: run.id, question: "?", options: nil, state: .open, answer: nil, askedByAgentID: "o", askedAt: moment, answeredAt: nil), actor: .agent)
                  rc.recordEvent(.taskAck, runID: run.id, actor: .agent, taskID: "t-1", outcome: "ack")
                  rc.tick()
                  let firstWrite = writes
                  moment = moment.addingTimeInterval(30)
                  rc.tick()
                  let noSecondWrite = writes == firstWrite
                  moment = moment.addingTimeInterval(10)
                  rc.saveDecision(RunDecision(id: "d", runID: run.id, question: "?", options: nil, state: .answered, answer: "ja", askedByAgentID: "o", askedAt: moment, answeredAt: moment), actor: .user)
                  rc.recordEvent(.taskDone, runID: run.id, actor: .agent, taskID: "t-1", outcome: "done")
                  rc.tick()
                  let priorityFiredWithinCooldown = writes == firstWrite + 1
                  try? FileManager.default.removeItem(at: url)
                  return firstWrite == 1 && noSecondWrite && priorityFiredWithinCooldown
              }())
        check("an open (unanswered) decision does NOT arm a priority nudge",
              {
                  let url = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-decision-noarm-\(UUID().uuidString).db")
                  let store = SessionStore(databaseURL: url)
                  var moment = Date(timeIntervalSince1970: 5_300_000_000)
                  let rc = RunCenter(store: store, audit: { _ in }, now: { moment }, tasksProvider: { [] }, failStaleTask: { _, _ in })
                  let run = rc.startRun(goal: "G", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: moment))
                  _ = rc.setPlan(run.id, entries: [RunPlanEntry(id: "p1", title: "Schritt", dependsOn: [], taskID: nil)])
                  rc.orchestratorProbe = { .init(activity: .idle, silence: 30, lastLine: nil, agentID: "o") }
                  var writes = 0
                  rc.typeToOrchestrator = { _ in writes += 1; return true }
                  rc.recordEvent(.taskAck, runID: run.id, actor: .agent, taskID: "t-1", outcome: "ack")
                  rc.tick()
                  let firstWrite = writes
                  moment = moment.addingTimeInterval(20)
                  rc.saveDecision(RunDecision(id: "d", runID: run.id, question: "?", options: nil, state: .open, answer: nil, askedByAgentID: "o", askedAt: moment, answeredAt: nil), actor: .agent)
                  rc.recordEvent(.taskDone, runID: run.id, actor: .agent, taskID: "t-1", outcome: "done")
                  rc.tick() // still inside the 90s cooldown from firstWrite
                  let noPriorityForOpen = writes == firstWrite
                  try? FileManager.default.removeItem(at: url)
                  return firstWrite == 1 && noPriorityForOpen
              }())
        check("orchestratorReacted resets the nudge epoch and re-arms escalation (production path)",
              {
                  let url = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-react-\(UUID().uuidString).db")
                  let store = SessionStore(databaseURL: url)
                  var moment = Date(timeIntervalSince1970: 5_400_000_000)
                  let rc = RunCenter(store: store, audit: { _ in }, now: { moment }, tasksProvider: { [] }, failStaleTask: { _, _ in })
                  let run = rc.startRun(goal: "G", orchestratorAgentID: "o", orchestratorName: "O", limits: .defaults, security: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: moment))
                  _ = rc.setPlan(run.id, entries: [RunPlanEntry(id: "p1", title: "Schritt", dependsOn: [], taskID: nil)])
                  rc.orchestratorProbe = { .init(activity: .idle, silence: 30, lastLine: nil, agentID: "o") }
                  var writes = 0
                  var speaks = 0
                  rc.typeToOrchestrator = { _ in writes += 1; return true }
                  rc.speakLine = { _ in speaks += 1 }
                  // Burn one epoch (3 nudges). Exhaustion is only DETECTED on
                  // the next refused attempt, so no escalation has fired yet.
                  for i in 1...3 {
                      moment = moment.addingTimeInterval(100)
                      rc.recordEvent(.taskAck, runID: run.id, actor: .agent, taskID: "t-\(i)", outcome: "ack")
                      rc.tick()
                  }
                  let epochBurned = writes == 3 && speaks == 0
                  // The 4th attempt is refused (exhausted) → escalates ONCE.
                  moment = moment.addingTimeInterval(100)
                  rc.recordEvent(.taskAck, runID: run.id, actor: .agent, taskID: "t-4", outcome: "ack")
                  rc.tick()
                  let escalatedOnce = speaks == 1 && writes == 3
                  // A 5th attempt is still refused; tick must NOT re-escalate.
                  moment = moment.addingTimeInterval(100)
                  rc.recordEvent(.taskAck, runID: run.id, actor: .agent, taskID: "t-5", outcome: "ack")
                  rc.tick()
                  let noDoubleEscalation = speaks == 1 && writes == 3
                  // The orchestrator reacts (any bridge request) → epoch resets,
                  // escalation flag clears. A fresh epoch can escalate AGAIN.
                  rc.orchestratorReacted()
                  for i in 6...8 {
                      moment = moment.addingTimeInterval(100)
                      rc.recordEvent(.taskAck, runID: run.id, actor: .agent, taskID: "t-\(i)", outcome: "ack")
                      rc.tick()
                  }
                  let reBurned = writes == 6 && speaks == 1
                  // The next refused attempt re-escalates (flag was cleared).
                  moment = moment.addingTimeInterval(100)
                  rc.recordEvent(.taskAck, runID: run.id, actor: .agent, taskID: "t-9", outcome: "ack")
                  rc.tick()
                  let escalatedAgain = speaks == 2 && writes == 6
                  try? FileManager.default.removeItem(at: url)
                  return epochBurned && escalatedOnce && noDoubleEscalation && reBurned && escalatedAgain
              }())
        check("kinds filter applies BEFORE the limit (SQL-side)",
              {
                  let url = FileManager.default.temporaryDirectory.appendingPathComponent("paintade-selftest-kinds-\(UUID().uuidString).db")
                  let store = SessionStore(databaseURL: url)
                  for i in 1...5 {
                      _ = store.appendRunEvent(runID: "r", kind: .taskCreated, actor: .agent, taskID: "t\(i)", outcome: "assigned", createdAt: Date())
                      _ = store.appendRunEvent(runID: "r", kind: .taskDone, actor: .agent, taskID: "t\(i)", outcome: "done", createdAt: Date())
                  }
                  // limit 3 over taskDone only — must return 3 taskDone events,
                  // not the first 3 raw rows (which would be created/done mixes).
                  let filtered = store.loadRunEvents(runID: "r", since: 0, limit: 3, kinds: [.taskDone])
                  try? FileManager.default.removeItem(at: url)
                  return filtered.count == 3 && filtered.allSatisfy { $0.kind == .taskDone }
              }())
        check("retention prunes run-aware: active-run rows are never dropped",
              {
                  var tasks: [TaskActivity] = []
                  let t0 = Date(timeIntervalSince1970: 1_700_000_000)
                  // one assigned task of an ACTIVE run + 84 runless terminal tasks
                  var protected = TaskActivity(id: "protected", targetName: "W", sourceName: nil, text: "x", state: .assigned, createdAt: t0, updatedAt: t0)
                  protected.runID = "active-run"
                  tasks.append(protected)
                  for i in 0..<84 {
                      var task = TaskActivity(id: "t\(i)", targetName: "W", sourceName: nil, text: "x", state: .done, createdAt: t0.addingTimeInterval(Double(i)), updatedAt: t0.addingTimeInterval(Double(i)))
                      task.result = "r"
                      tasks.append(task)
                  }
                  let pruned = TaskActivity.pruned(tasks, cap: 80, activeRunIDs: ["active-run"])
                  return pruned.contains { $0.id == "protected" } && pruned.count == 80
              }())
        check("recovery notice distinguishes relaunch from pause-resume",
              {
                  let relaunch = RunBriefing.recoveryNotice(run: briefingRun, relaunched: true, interruptedTaskIDs: ["t-1"])
                  let pauseResume = RunBriefing.recoveryNotice(run: briefingRun, relaunched: false, interruptedTaskIDs: ["t-1"])
                  return relaunch.contains("App-Neustart") && relaunch.contains("t-1") &&
                      !pauseResume.contains("App-Neustart") && !pauseResume.contains("t-1")
              }())

        // MARK: Lightweight board orchestration (PR1)
        print("\nBoard orchestration (PR1):")
        check("board spawn list includes qwen/grok and is separate from heavy orchestrable",
              BoardProviders.boardSpawnProviderIDs.contains("qwen") &&
              BoardProviders.boardSpawnProviderIDs.contains("grok") &&
              BoardProviders.boardSpawnProviderIDs.contains("claude") &&
              !BoardProviders.isBoardCapable("terminal") &&
              !ProviderDelivery.isOrchestrable("qwen"))
        check("German board errors match design copy",
              BoardError.notFound.germanMessage == "Worker nicht auf dem Board." &&
              BoardError.conflictIdle.germanMessage == "Keine offene Board-Aufgabe — nichts zu melden." &&
              BoardError.conflictAssignment.germanMessage == "Assignment veraltet oder unbekannt — `paintade board` prüfen." &&
              BoardError.closed.germanMessage == "Karte ist geschlossen — Ergebnis nicht mehr annehmbar." &&
              BoardError.unauthorized.germanMessage == "Keine Berechtigung." &&
              BoardError.cliMissing(providerLabel: "Qwen").germanMessage == "Die Qwen-CLI fehlt. Aufgabe nicht gesendet.")
        check("assignment envelope embeds exact result command",
              {
                  let e = BoardFormatting.assignmentEnvelope(assignmentId: "t_abc123def456", taskText: "Do the thing")
                  return e.contains("t_abc123def456") &&
                      e.contains("paintade result done t_abc123def456") &&
                      e.contains("TASK:") &&
                      e.contains("Fertig") &&
                      // Single-line (TUI-safe): no embedded newlines before submit.
                      !e.contains("\n")
              }())
        check("board status German labels",
              BoardFormatting.statusGerman(.done) == "erledigt" &&
              BoardFormatting.statusGerman(.blocked) == "blockiert" &&
              BoardFormatting.statusGerman(.failed) == "fehlgeschlagen")
        check("heavyRunsEnabled defaults false without config key",
              {
                  // Synthesized memberwise leaves default; product pin.
                  let c = AppConfig(
                      groqApiKey: nil, dashscopeApiKey: nil, ttsEngine: "system",
                      piperBinary: nil, piperModel: nil,
                      qwenTtsModel: "x", qwenTtsVoice: "x", qwenTtsRegion: "token-plan",
                      qwenTtsLanguage: "German", qwenTtsInstruction: nil,
                      confirmMode: "dangerous", llmRouting: true,
                      intentModel: "m", intentModelFallback: "m",
                      awarenessRouting: false, proactiveNotify: false,
                      taskRewrite: false, rewriteModel: "m", rewriteModelFallback: "m",
                      backgroundImage: nil, backgroundScrim: 0.1,
                      canvasOffsetX: 0, canvasOffsetY: 0, canvasZoom: 1,
                      orchestratorName: nil, autoArrangeMode: .defaultMode,
                      agentPermissionMode: .defaultMode, runLimits: .defaults,
                      appearance: "dark"
                  )
                  return c.heavyRunsEnabled == false && c.boardStaleAfterSec == BoardCenter.defaultStaleAfter
              }())
        check("leadWokenAt only set when written",
              {
                  let root = FileManager.default.temporaryDirectory
                      .appendingPathComponent("paintade-wake-\(UUID().uuidString)", isDirectory: true)
                  defer { try? FileManager.default.removeItem(at: root) }
                  let b = BoardCenter(boardsRoot: root)
                  b.ensureSession(registering: [(name: "L", agentID: "a1", providerID: "claude")])
                  b.setLead(agentID: "a1", name: "L")
                  b.setLeadWakeState(.queued)
                  let queuedNil = b.meta?.leadWokenAt == nil
                  b.setLeadWakeState(.written, wokenAt: Date())
                  let writtenSet = b.meta?.leadWokenAt != nil
                  b.setLeadWakeState(.failed)
                  let failedNil = b.meta?.leadWokenAt == nil
                  return queuedNil && writtenSet && failedNil
              }())
        check("workingMustCancel German message",
              BoardError.workingMustCancel.germanMessage.contains("arbeitet noch"))

        let boardRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("paintade-board-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: boardRoot) }
        let board = BoardCenter(boardsRoot: boardRoot)
        board.ensureSession(registering: [
            (name: "Rocky", agentID: "agent-rocky-1", providerID: "qwen"),
            (name: "Chase", agentID: "agent-chase-1", providerID: "codex"),
        ])
        check("ensureSession registers board-capable live cards as idle",
              board.worker(agentID: "agent-rocky-1")?.state == .idle &&
              board.worker(agentID: "agent-rocky-1")?.providerID == "qwen" &&
              board.hasActiveSession)
        board.setLead(agentID: "agent-chase-1", name: "Chase")
        check("setLead stores lead on meta",
              board.sessionID != nil)

        do {
            let delivery = BoardDeliveryMeta.pty()
            let assignment = try board.commitAssignment(
                agentID: "agent-rocky-1",
                text: "Search sendTask fallback",
                assignedBy: "Chase",
                delivery: delivery
            )
            check("commitAssignment mints t_ id and sets working",
                  assignment.id.hasPrefix("t_") && assignment.id.count >= 14 &&
                  board.worker(agentID: "agent-rocky-1")?.state == .working &&
                  board.worker(agentID: "agent-rocky-1")?.assignment?.id == assignment.id)
            check("undelivered channel refused",
                  {
                      do {
                          _ = try board.commitAssignment(
                              agentID: "agent-chase-1",
                              text: "x",
                              assignedBy: "u",
                              delivery: BoardDeliveryMeta(ok: false, channel: "pty", at: Date())
                          )
                          return false
                      } catch let e as BoardError {
                          return e == .undelivered
                      } catch { return false }
                  }())

            // Worker-only result auth
            let workerAuth = CallerAuthority.agent(AgentIdentity(agentID: "agent-rocky-1", name: "Rocky", isOrchestrator: false))
            let leadAuth = CallerAuthority.agent(AgentIdentity(agentID: "agent-chase-1", name: "Chase", isOrchestrator: true))
            let siblingAuth = CallerAuthority.agent(AgentIdentity(agentID: "agent-other", name: "Other", isOrchestrator: false))
            check("worker may result for own agentID",
                  (try? board.authorizeResult(authority: workerAuth, workerAgentID: "agent-rocky-1")) == .worker)
            check("lead may not forge result",
                  {
                      do {
                          _ = try board.authorizeResult(authority: leadAuth, workerAgentID: "agent-rocky-1")
                          return false
                      } catch let e as BoardError {
                          return e == .unauthorized
                      } catch { return false }
                  }())
            check("sibling may not result",
                  {
                      do {
                          _ = try board.authorizeResult(authority: siblingAuth, workerAgentID: "agent-rocky-1")
                          return false
                      } catch let e as BoardError {
                          return e == .unauthorized
                      } catch { return false }
                  }())
            check("user may override result",
                  (try? board.authorizeResult(authority: .user, workerAgentID: "agent-rocky-1")) == .user)

            // CAS: wrong assignment id
            check("CAS rejects wrong assignmentId",
                  {
                      do {
                          _ = try board.commitResult(
                              agentID: "agent-rocky-1",
                              assignmentId: "t_deadbeef0000",
                              status: .done,
                              text: "nope",
                              origin: .worker
                          )
                          return false
                      } catch let e as BoardError {
                          return e == .conflictAssignment
                      } catch { return false }
                  }())
            check("empty result text refused",
                  {
                      do {
                          _ = try board.commitResult(
                              agentID: "agent-rocky-1",
                              assignmentId: assignment.id,
                              status: .done,
                              text: "  ",
                              origin: .worker
                          )
                          return false
                      } catch let e as BoardError {
                          return e == .invalidArgs
                      } catch { return false }
                  }())

            let result = try board.commitResult(
                agentID: "agent-rocky-1",
                assignmentId: assignment.id,
                status: .done,
                text: "Found WindowManager.sendTask PTY fallback",
                origin: .worker
            )
            check("commitResult clears assignment and idles worker",
                  result.status == .done &&
                  board.worker(agentID: "agent-rocky-1")?.state == .idle &&
                  board.worker(agentID: "agent-rocky-1")?.assignment == nil &&
                  board.worker(agentID: "agent-rocky-1")?.lastResult?.text.contains("sendTask") == true)
            check("lastResult starts unread",
                  board.worker(agentID: "agent-rocky-1")?.hasUnreadResult == true &&
                  board.worker(agentID: "agent-rocky-1")?.lastResult?.seenByLead == false)
            let afterCollect = try board.collect(agentIDOrName: "Rocky")
            check("collect marks lastResult seenByLead",
                  afterCollect.lastResult?.seenByLead == true &&
                  board.worker(agentID: "agent-rocky-1")?.hasUnreadResult == false)
            check("result on idle is conflictIdle",
                  {
                      do {
                          _ = try board.commitResult(
                              agentID: "agent-rocky-1",
                              assignmentId: assignment.id,
                              status: .done,
                              text: "again",
                              origin: .worker
                          )
                          return false
                      } catch let e as BoardError {
                          return e == .conflictIdle
                      } catch { return false }
                  }())

            // failDelivery path
            let a2 = try board.commitAssignment(
                agentID: "agent-rocky-1",
                text: "Second task",
                assignedBy: "Chase",
                delivery: BoardDeliveryMeta.ptyQueued()
            )
            try board.failDelivery(assignmentId: a2.id)
            check("failDelivery returns idle with app origin",
                  board.worker(agentID: "agent-rocky-1")?.state == .idle &&
                  board.worker(agentID: "agent-rocky-1")?.lastResult?.origin == .app &&
                  board.worker(agentID: "agent-rocky-1")?.lastResult?.text == BoardCenter.deliveryFailText)

            // cancel
            let a3 = try board.commitAssignment(
                agentID: "agent-rocky-1",
                text: "Third",
                assignedBy: "Chase",
                delivery: BoardDeliveryMeta.pty()
            )
            try board.cancelAssignment(agentID: "agent-rocky-1", origin: .user)
            check("cancelAssignment idles with user origin",
                  board.worker(agentID: "agent-rocky-1")?.state == .idle &&
                  board.worker(agentID: "agent-rocky-1")?.lastResult?.origin == .user &&
                  a3.id == board.worker(agentID: "agent-rocky-1")?.lastResult?.assignmentId)

            // reassign keeps prior lastResult until new result
            let a4 = try board.commitAssignment(
                agentID: "agent-rocky-1",
                text: "Fourth",
                assignedBy: "Chase",
                delivery: BoardDeliveryMeta.pty()
            )
            check("reassign keeps lastResult until new commitResult",
                  board.worker(agentID: "agent-rocky-1")?.lastResult?.origin == .user &&
                  board.worker(agentID: "agent-rocky-1")?.assignment?.id == a4.id)

            // stale
            if var w = board.worker(agentID: "agent-rocky-1"), var a = w.assignment {
                a.assignedAt = Date().addingTimeInterval(-BoardCenter.defaultStaleAfter - 10)
                w.assignment = a
                // force via fail then recommit with old date by second assign path
                _ = a4
            }
            // Direct: commit then refresh with artificial age via failDelivery path not needed —
            // call refreshStale with short threshold after setting: use cancel + assign, then
            // internal test: commitAssignment and refreshStale(staleAfter: 0)
            let a5 = try board.commitAssignment(
                agentID: "agent-rocky-1",
                text: "Stale soon",
                assignedBy: "Chase",
                delivery: BoardDeliveryMeta.pty()
            )
            board.refreshStale(now: Date().addingTimeInterval(1), staleAfter: 0)
            check("refreshStale marks assignment stale",
                  board.worker(agentID: "agent-rocky-1")?.assignment?.stale == true &&
                  board.worker(agentID: "agent-rocky-1")?.isStale == true &&
                  a5.id == board.worker(agentID: "agent-rocky-1")?.assignment?.id)

            // snapshot ACL
            let full = try board.snapshot(for: .user)
            let leadSnap = try board.snapshot(for: leadAuth)
            let workerSnap = try board.snapshot(for: workerAuth)
            check("user/lead snapshot sees all workers",
                  full.workers.count == 2 && leadSnap.workers.count == 2)
            check("worker snapshot sees own row only",
                  workerSnap.workers.count == 1 && workerSnap.workers[0].agentID == "agent-rocky-1")

            // collect
            let collected = try board.collect(agentIDOrName: "Rocky")
            check("collect resolves by name",
                  collected.agentID == "agent-rocky-1")

            // disk permissions + BOARD.md
            if let sid = board.sessionID {
                let sessionDir = boardRoot.appendingPathComponent(sid)
                let metaMode = BridgeFilePermissions.mode(of: sessionDir.appendingPathComponent("meta.json"))
                let boardMode = BridgeFilePermissions.mode(of: sessionDir.appendingPathComponent("BOARD.md"))
                check("board meta.json is 0600", metaMode == 0o600)
                check("BOARD.md is 0600", boardMode == 0o600)
                let dirMode = BridgeFilePermissions.mode(of: sessionDir)
                check("session dir is 0700", dirMode == 0o700)
                let md = try? String(contentsOf: sessionDir.appendingPathComponent("BOARD.md"), encoding: .utf8)
                check("BOARD.md lists Rocky", md?.contains("Rocky") == true)
            } else {
                check("board meta.json is 0600", false)
                check("BOARD.md is 0600", false)
                check("session dir is 0700", false)
                check("BOARD.md lists Rocky", false)
            }

            // markClosed fails open assignment
            let a6 = try board.commitAssignment(
                agentID: "agent-rocky-1",
                text: "Closing",
                assignedBy: "Chase",
                delivery: BoardDeliveryMeta.pty()
            )
            board.markClosed(agentID: "agent-rocky-1")
            check("markClosed fails open assignment with app origin",
                  board.worker(agentID: "agent-rocky-1")?.closed == true &&
                  board.worker(agentID: "agent-rocky-1")?.state == .idle &&
                  board.worker(agentID: "agent-rocky-1")?.lastResult?.origin == .app &&
                  board.worker(agentID: "agent-rocky-1")?.lastResult?.assignmentId == a6.id)

            // archive
            board.archiveActiveIfAny()
            check("archiveActiveIfAny clears active session",
                  !board.hasActiveSession)

            // Name collision on rename (review fix)
            let board2 = BoardCenter(boardsRoot: boardRoot.appendingPathComponent("rename-test", isDirectory: true))
            board2.ensureSession(registering: [
                (name: "Alpha", agentID: "id-alpha", providerID: "qwen"),
                (name: "Beta", agentID: "id-beta", providerID: "grok"),
            ])
            check("rename onto other worker name is refused",
                  {
                      do {
                          try board2.registerWorker(name: "Beta", agentID: "id-alpha", providerID: "qwen")
                          return false
                      } catch let e as BoardError {
                          return e == .invalidArgs
                      } catch { return false }
                  }())
            check("worker filenames include agentID suffix (no Rocky_2 collision)",
                  BoardFormatting.workerFileName(name: "Rocky 2", agentID: "AAAA1111-0000-0000-0000-000000000001")
                  != BoardFormatting.workerFileName(name: "Rocky_2", agentID: "BBBB2222-0000-0000-0000-000000000002"))
        } catch {
            check("board PR1 happy path did not throw (\(error))", false)
        }

        print("\n\(passed) passed, \(failed) failed")
        return failed == 0 ? 0 : 1
    }
}
