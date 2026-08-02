import Foundation

/// Local stdio MCP facade.  It intentionally delegates every action to the
/// capability-protected `paintade` client, so it cannot become a second
/// authority or bypass the app's ACL / safety gate.
///
/// Product default is **role-neutral peer collaboration**. The MCP surface
/// exposes direct messages and pull-based shared memory; it does not elect a
/// lead and does not ship a board manual into any agent context. Legacy board
/// CLI commands remain available for the current UI while this contract is
/// migrated.
enum PaintADEMCP {
    static func run() {
        while let line = readLine() {
            guard let data = line.data(using: .utf8),
                  let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                respond(id: nil, error: ["code": -32700, "message": "Parse error"])
                continue
            }
            handle(request)
        }
    }

    private static func handle(_ request: [String: Any]) {
        let id = request["id"]
        guard let method = request["method"] as? String else {
            respond(id: id, error: ["code": -32600, "message": "Invalid request"]); return
        }
        let params = request["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            respond(id: id, result: [
                "protocolVersion": "2025-06-18",
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "paintade", "version": "1.0.0"],
                "instructions": """
                PaintADE peer workspace. Agents are equal peers: use paintade_send for direct messages, paintade_inbox to read incoming messages, and paintade_memory_read/search for shared context. Reply with paintade_send using reply_to when useful. No lead or orchestrator role is required.
                """,
            ])
        case "notifications/initialized", "notifications/cancelled": break
        case "ping": respond(id: id, result: [:])
        case "tools/list": respond(id: id, result: ["tools": tools])
        case "tools/call":
            guard let name = params["name"] as? String else { toolResult(id, "Tool name missing", true); return }
            call(name, params["arguments"] as? [String: Any] ?? [:], id)
        default: respond(id: id, error: ["code": -32601, "message": "Method not found"])
        }
    }

    private static func call(_ name: String, _ input: [String: Any], _ id: Any?) {
        let command: String
        var arguments: [String] = []
        switch name {
        case "paintade_list_agents":
            command = "agents"
        case "paintade_spawn":
            guard let provider = string(input, "provider"), let worker = string(input, "name") else {
                toolResult(id, "provider and name are required", true); return
            }
            command = "peer_spawn"
            arguments = [provider, worker]
            if let task = string(input, "task") {
                arguments += ["--task", task]
            }
        case "paintade_send":
            guard let target = string(input, "to") ?? string(input, "target"),
                  let text = string(input, "text") else {
                toolResult(id, "to and text are required", true); return
            }
            command = "peer_send"
            arguments = [target, text]
            if let conversationID = string(input, "conversation_id") { arguments += ["--thread", conversationID] }
            if let replyTo = string(input, "reply_to") { arguments += ["--reply-to", replyTo] }
        case "paintade_inbox":
            command = "peer_inbox"
            if let limit = integer(input, "limit", min: 1, max: 50) { arguments = ["--limit", String(limit)] }
        case "paintade_get_message":
            guard let messageID = string(input, "message_id") ?? string(input, "id") else {
                toolResult(id, "message_id is required", true); return
            }
            command = "peer_get"
            arguments = [messageID]
        case "paintade_complete_message":
            guard let messageID = string(input, "message_id") ?? string(input, "id"),
                  let status = string(input, "status"),
                  ["processing", "complete", "failed"].contains(status) else {
                toolResult(id, "message_id and status (processing|complete|failed) are required", true); return
            }
            command = "peer_complete"
            arguments = [messageID, status]
            if let error = string(input, "error") { arguments.append(error) }
        case "paintade_memory_write":
            guard let scope = string(input, "scope"),
                  let key = string(input, "key"),
                  let value = string(input, "value") else {
                toolResult(id, "scope, key and value are required", true); return
            }
            command = "memory_write"
            arguments = [scope, key, value]
            if let scopeID = string(input, "scope_id") ?? string(input, "conversation_id") { arguments += ["--scope-id", scopeID] }
        case "paintade_memory_read":
            command = "memory_read"
            if let scope = string(input, "scope") { arguments += ["--scope", scope] }
            if let scopeID = string(input, "scope_id") ?? string(input, "conversation_id") { arguments += ["--scope-id", scopeID] }
            if let key = string(input, "key") { arguments += ["--key", key] }
            if let limit = integer(input, "limit", min: 1, max: 200) { arguments += ["--limit", String(limit)] }
        case "paintade_memory_search":
            guard let query = string(input, "query") else {
                toolResult(id, "query is required", true); return
            }
            command = "memory_search"
            arguments = [query]
            if let scope = string(input, "scope") { arguments += ["--scope", scope] }
            if let limit = integer(input, "limit", min: 1, max: 200) { arguments += ["--limit", String(limit)] }
        default:
            toolResult(id, "Unknown PaintADE tool: \(name)", true); return
        }
        let response = invoke(command, arguments)
        toolResult(id, response.output, response.status != 0)
    }

    private static func string(_ input: [String: Any], _ key: String) -> String? {
        guard let raw = input[key] as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.count <= 12_000 ? value : nil
    }

    private static func integer(_ input: [String: Any], _ key: String, min: Int, max: Int) -> Int? {
        let value: Int?
        if let number = input[key] as? NSNumber {
            value = number.intValue
        } else if let text = input[key] as? String {
            value = Int(text)
        } else {
            value = nil
        }
        guard let value, (min...max).contains(value) else { return nil }
        return value
    }

    /// Hard cap so a stalled bridge / hung `paintade` cannot freeze the host
    /// CLI's MCP tool call forever (stdio server is single-threaded).
    private static let invokeTimeoutSeconds: TimeInterval = 30

    private static func invoke(_ command: String, _ arguments: [String]) -> (output: String, status: Int32) {
        guard !((ProcessInfo.processInfo.environment["PAINTADE_AGENT_TOKEN"] ?? "").isEmpty) else {
            return ("PaintADE MCP is only available inside a PaintADE agent card.", 77)
        }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("paintade")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return ("PaintADE client missing.", 1) }
        let process = Process(); let stdout = Pipe(); let stderr = Pipe()
        process.executableURL = executable; process.arguments = [command] + arguments + ["--json"]
        process.standardOutput = stdout; process.standardError = stderr
        let group = DispatchGroup()
        group.enter()
        process.terminationHandler = { _ in group.leave() }
        do {
            try process.run()
        } catch {
            return ("PaintADE client could not start: \(error.localizedDescription)", 1)
        }
        // Drain both pipes while the child runs. Waiting for termination
        // before reading can deadlock when an inbox/memory response fills the
        // OS pipe buffer.
        let outputGroup = DispatchGroup()
        var stdoutData = Data()
        var stderrData = Data()
        outputGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutData = stdout.fileHandleForReading.readDataToEndOfFile()
            outputGroup.leave()
        }
        outputGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrData = stderr.fileHandleForReading.readDataToEndOfFile()
            outputGroup.leave()
        }
        let waitResult = group.wait(timeout: .now() + invokeTimeoutSeconds)
        if waitResult == .timedOut {
            process.terminate()
            // Brief grace for terminate; then escalate so we never block the MCP loop.
            let killWait = group.wait(timeout: .now() + 2)
            if killWait == .timedOut {
                process.interrupt()
                _ = group.wait(timeout: .now() + 1)
            }
            _ = outputGroup.wait(timeout: .now() + 2)
            return (
                "PaintADE client timed out after \(Int(invokeTimeoutSeconds))s (\(command)). Bridge busy or app not responding.",
                124
            )
        }
        outputGroup.wait()
        let output = String(decoding: stdoutData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let error = String(decoding: stderrData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (output.isEmpty ? error : output, process.terminationStatus)
    }

    private static func toolResult(_ id: Any?, _ text: String, _ error: Bool) { respond(id: id, result: ["content": [["type": "text", "text": text]], "isError": error]) }
    private static func respond(id: Any?, result: [String: Any]? = nil, error: [String: Any]? = nil) {
        guard let id else { return }
        var value: [String: Any] = ["jsonrpc": "2.0", "id": id]
        if let result { value["result"] = result }; if let error { value["error"] = error }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return }
        FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data("\n".utf8))
    }

    private static let text: [String: Any] = ["type": "string", "minLength": 1, "maxLength": 12_000]
    private static let optionalText: [String: Any] = ["type": "string", "maxLength": 12_000]
    private static let messageID: [String: Any] = ["type": "string", "minLength": 1, "maxLength": 160]
    private static let peerProviders: [String: Any] = [
        "type": "string",
        "enum": ["claude", "codex", "gemini", "opencode", "qwen", "grok"],
    ]
    private static func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], _ required: [String] = []) -> [String: Any] {
        ["name": name, "description": description, "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false]]
    }

    /// Peer-first tool list. Every agent gets the same surface.
    private static let tools: [[String: Any]] = [
        tool("paintade_list_agents", "List live PaintADE agents and their IDs."),
        tool(
            "paintade_spawn",
            "Spawn another equal peer. No lead or orchestrator role is assigned.",
            ["provider": peerProviders, "name": text, "task": optionalText, "conversation_id": optionalText],
            ["provider", "name"]
        ),
        tool(
            "paintade_send",
            "Send a direct peer message. The receiver pulls it from its inbox and may reply with reply_to.",
            ["to": text, "text": text, "conversation_id": optionalText, "reply_to": optionalText],
            ["to", "text"]
        ),
        tool(
            "paintade_inbox",
            "Read new durable peer messages only. Reading marks them delivered; use paintade_get_message for history.",
            ["limit": ["type": "integer", "minimum": 1, "maximum": 50]],
            []
        ),
        tool(
            "paintade_get_message",
            "Read one message that you sent or received.",
            ["message_id": messageID],
            ["message_id"]
        ),
        tool(
            "paintade_complete_message",
            "Mark a received message processing, complete, or failed.",
            ["message_id": messageID, "status": ["type": "string", "enum": ["processing", "complete", "failed"]], "error": optionalText],
            ["message_id", "status"]
        ),
        tool(
            "paintade_memory_write",
            "Write one durable shared, thread, or private-agent memory entry.",
            ["scope": ["type": "string", "enum": ["shared", "thread", "agent"]], "scope_id": optionalText, "conversation_id": optionalText, "key": text, "value": ["type": "string", "minLength": 1, "maxLength": 20_000]],
            ["scope", "key", "value"]
        ),
        tool(
            "paintade_memory_read",
            "Read durable memory without injecting it into every prompt.",
            ["scope": ["type": "string", "enum": ["shared", "thread", "agent"]], "scope_id": optionalText, "conversation_id": optionalText, "key": optionalText, "limit": ["type": "integer", "minimum": 1, "maximum": 200]],
            []
        ),
        tool(
            "paintade_memory_search",
            "Search visible durable memory by key or value.",
            ["query": text, "scope": ["type": "string", "enum": ["shared", "thread", "agent"]], "limit": ["type": "integer", "minimum": 1, "maximum": 200]],
            ["query"]
        ),
    ]

    /// Pins the peer MCP contract so a future tools-list edit cannot silently
    /// reintroduce the role-bound board protocol.
    static func runSelfTest() -> Bool {
        var ok = true
        if invokeTimeoutSeconds < 5 || invokeTimeoutSeconds > 120 {
            print("FAIL  MCP invoke timeout out of sane range (\(invokeTimeoutSeconds)s)")
            ok = false
        } else {
            print("PASS  MCP invoke timeout (\(Int(invokeTimeoutSeconds))s)")
        }
        let names = Set(tools.compactMap { $0["name"] as? String })
        let requiredPeer = [
            "paintade_list_agents", "paintade_spawn", "paintade_send",
            "paintade_inbox", "paintade_get_message", "paintade_complete_message",
            "paintade_memory_write", "paintade_memory_read", "paintade_memory_search",
        ]
        for name in requiredPeer where !names.contains(name) {
            print("FAIL  MCP missing peer tool \(name)")
            ok = false
        }
        let roleBound = [
            "paintade_assign", "paintade_result", "paintade_collect", "paintade_board",
            "paintade_next_task", "paintade_spawn_worker", "paintade_assign_task",
            "paintade_report_task", "paintade_get_run", "paintade_ack_task",
        ]
        for name in roleBound where names.contains(name) {
            print("FAIL  MCP still advertises role-bound tool \(name)")
            ok = false
        }

        guard let spawn = tools.first(where: { ($0["name"] as? String) == "paintade_spawn" }),
              let spawnSchema = spawn["inputSchema"] as? [String: Any],
              let spawnProps = spawnSchema["properties"] as? [String: Any],
              let provider = spawnProps["provider"] as? [String: Any],
              let enumValues = provider["enum"] as? [String] else {
            print("FAIL  MCP paintade_spawn provider enum missing")
            return false
        }
        let allowed = Set(["claude", "codex", "gemini", "opencode", "qwen", "grok"])
        if Set(enumValues) != allowed {
            print("FAIL  MCP paintade_spawn provider enum != peer provider set")
            ok = false
        } else {
            print("PASS  MCP paintade_spawn provider enum (includes qwen/grok)")
        }

        guard let send = tools.first(where: { ($0["name"] as? String) == "paintade_send" }),
              let sendSchema = send["inputSchema"] as? [String: Any],
              let required = sendSchema["required"] as? [String],
              Set(required) == Set(["to", "text"]) else {
            print("FAIL  MCP paintade_send required fields")
            ok = false
            return ok
        }
        print("PASS  MCP paintade_send peer contract")
        if integer(["limit": 1], "limit", min: 1, max: 50) != 1 ||
           integer(["limit": "20"], "limit", min: 1, max: 50) != 20 {
            print("FAIL  MCP numeric limit normalization")
            ok = false
        } else {
            print("PASS  MCP numeric limit normalization")
        }
        if let inbox = tools.first(where: { ($0["name"] as? String) == "paintade_inbox" }),
           let schema = inbox["inputSchema"] as? [String: Any],
           let props = schema["properties"] as? [String: Any],
           let limit = props["limit"] as? [String: Any],
           (limit["maximum"] as? NSNumber)?.intValue == 50 {
            print("PASS  MCP inbox limit contract (max 50)")
        } else {
            print("FAIL  MCP inbox limit contract")
            ok = false
        }
        if ok { print("PASS  MCP peer tool contract") }
        return ok
    }
}

if CommandLine.arguments.contains("--selftest") {
    exit(PaintADEMCP.runSelfTest() ? 0 : 1)
} else {
    PaintADEMCP.run()
}
