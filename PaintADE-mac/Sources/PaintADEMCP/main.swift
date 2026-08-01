import Foundation

/// Local stdio MCP facade.  It intentionally delegates every action to the
/// capability-protected `paintade` client, so it cannot become a second
/// authority or bypass the app's ACL / safety gate.
///
/// Product default is **board orchestration** (heavy runs parked). Tools listed
/// here match `paintade spawn/assign/result/collect/board`. Heavy claim/report
/// tools are omitted so leads do not invent next_task loops against a parked
/// stack. Flip `heavyRunsEnabled` in config and rebuild the heavy tool list
/// when that path is re-enabled.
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
                PaintADE board loop. Lead: paintade_spawn → paintade_assign → paintade_collect (before re-assign). \
                Worker: after assignment envelope, paintade_result with the exact assignment_id. \
                Never invent collect results. Providers include qwen and grok.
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
        case "paintade_board":
            command = "board"
        case "paintade_spawn":
            guard let provider = string(input, "provider"), let worker = string(input, "name") else {
                toolResult(id, "provider and name are required", true); return
            }
            command = "spawn"
            arguments = [provider, worker]
            if let task = string(input, "task") {
                arguments += ["--task", task]
            }
        case "paintade_assign":
            guard let target = string(input, "target"), let task = string(input, "task") else {
                toolResult(id, "target and task are required", true); return
            }
            command = "assign"
            arguments = [target, task]
        case "paintade_cancel_assignment":
            guard let target = string(input, "target") else {
                toolResult(id, "target is required", true); return
            }
            command = "assign"
            arguments = [target, "--cancel"]
        case "paintade_result":
            guard let status = string(input, "status"),
                  ["done", "blocked", "failed"].contains(status),
                  let assignmentID = string(input, "assignment_id"),
                  let text = string(input, "text") else {
                toolResult(id, "status (done|blocked|failed), assignment_id and text are required", true); return
            }
            command = "result"
            arguments = [status, assignmentID, text]
        case "paintade_collect":
            guard let target = string(input, "target") else {
                toolResult(id, "target is required", true); return
            }
            command = "collect"
            arguments = [target]
        // Heavy tools: explicit redirect so old prompts fail loudly.
        case "paintade_next_task", "paintade_ack_task", "paintade_report_task",
             "paintade_block_task", "paintade_spawn_worker", "paintade_assign_task",
             "paintade_get_run", "paintade_run_events", "paintade_list_tasks":
            toolResult(
                id,
                "Heavy run tools are parked. Use board tools: paintade_spawn, paintade_assign, paintade_result, paintade_collect, paintade_board.",
                true
            )
            return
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
        let waitResult = group.wait(timeout: .now() + invokeTimeoutSeconds)
        if waitResult == .timedOut {
            process.terminate()
            // Brief grace for terminate; then escalate so we never block the MCP loop.
            let killWait = group.wait(timeout: .now() + 2)
            if killWait == .timedOut {
                process.interrupt()
                _ = group.wait(timeout: .now() + 1)
            }
            return (
                "PaintADE client timed out after \(Int(invokeTimeoutSeconds))s (\(command)). Bridge busy or app not responding.",
                124
            )
        }
        let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let error = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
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
    private static let assignmentID: [String: Any] = ["type": "string", "minLength": 1, "maxLength": 80]
    private static let boardProviders: [String: Any] = [
        "type": "string",
        "enum": ["claude", "codex", "gemini", "opencode", "qwen", "grok"],
    ]
    private static func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], _ required: [String] = []) -> [String: Any] {
        ["name": name, "description": description, "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false]]
    }

    /// Board-first tool list (heavy stack parked by product default).
    private static let tools: [[String: Any]] = [
        tool("paintade_list_agents", "List live PaintADE agents and their IDs."),
        tool(
            "paintade_spawn",
            "Spawn a board worker (no MCP preflight). Providers include qwen and grok.",
            ["provider": boardProviders, "name": text, "task": optionalText],
            ["provider", "name"]
        ),
        tool(
            "paintade_assign",
            "Assign a task to an open worker via board PTY envelope. Returns assignment_id in data.",
            ["target": text, "task": text],
            ["target", "task"]
        ),
        tool(
            "paintade_cancel_assignment",
            "Cancel a stuck working assignment (lead/user).",
            ["target": text],
            ["target"]
        ),
        tool(
            "paintade_result",
            "Report a genuine board result for your open assignment. CAS on assignment_id.",
            [
                "status": ["type": "string", "enum": ["done", "blocked", "failed"]],
                "assignment_id": assignmentID,
                "text": text,
            ],
            ["status", "assignment_id", "text"]
        ),
        tool(
            "paintade_collect",
            "Lead: read a worker's lastResult only — never invents content.",
            ["target": text],
            ["target"]
        ),
        tool("paintade_board", "Board snapshot / markdown overview (lead: all; worker: own row)."),
    ]

    /// Pins the board MCP contract so a future tools-list edit cannot silently
    /// reintroduce heavy-only spawn enums or drop result CAS fields.
    static func runSelfTest() -> Bool {
        var ok = true
        if invokeTimeoutSeconds < 5 || invokeTimeoutSeconds > 120 {
            print("FAIL  MCP invoke timeout out of sane range (\(invokeTimeoutSeconds)s)")
            ok = false
        } else {
            print("PASS  MCP invoke timeout (\(Int(invokeTimeoutSeconds))s)")
        }
        let names = Set(tools.compactMap { $0["name"] as? String })
        let requiredBoard = [
            "paintade_spawn", "paintade_assign", "paintade_result",
            "paintade_collect", "paintade_board",
        ]
        for name in requiredBoard where !names.contains(name) {
            print("FAIL  MCP missing board tool \(name)")
            ok = false
        }
        // Heavy tools must not appear in the dormant product tool list.
        let heavy = [
            "paintade_next_task", "paintade_spawn_worker", "paintade_assign_task",
            "paintade_report_task", "paintade_get_run", "paintade_ack_task",
        ]
        for name in heavy where names.contains(name) {
            print("FAIL  MCP still advertises heavy tool \(name)")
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
            print("FAIL  MCP paintade_spawn provider enum != boardSpawnProviderIDs")
            ok = false
        } else {
            print("PASS  MCP paintade_spawn provider enum (includes qwen/grok)")
        }

        guard let result = tools.first(where: { ($0["name"] as? String) == "paintade_result" }),
              let resultSchema = result["inputSchema"] as? [String: Any],
              let required = resultSchema["required"] as? [String],
              Set(required) == Set(["status", "assignment_id", "text"]) else {
            print("FAIL  MCP paintade_result required fields")
            ok = false
            return ok
        }
        print("PASS  MCP paintade_result assignment_id contract")
        if ok { print("PASS  MCP board tool contract") }
        return ok
    }
}

if CommandLine.arguments.contains("--selftest") {
    exit(PaintADEMCP.runSelfTest() ? 0 : 1)
} else {
    PaintADEMCP.run()
}
