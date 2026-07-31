import Foundation

/// Local stdio MCP facade.  It intentionally delegates every action to the
/// capability-protected `paintade` client, so it cannot become a second
/// authority or bypass the app's ACL / safety gate.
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
                "instructions": "PaintADE worker loop: paintade_next_task → work → paintade_report_task (or block). Lead: spawn/assign, then wait for real reports. Never invent results.",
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
        case "paintade_list_agents": command = "agents"
        case "paintade_list_tasks":
            command = "tasks"
            if let agent = string(input, "agent") { arguments += ["agent", agent] }
            if let state = string(input, "state") { arguments += ["state", state] }
        case "paintade_next_task": command = "next-task"
        case "paintade_get_status": guard let value = string(input, "id") else { toolResult(id, "id is required", true); return }; command = "status"; arguments = [value]
        case "paintade_spawn_worker":
            guard let provider = string(input, "provider"), let worker = string(input, "name"), let task = string(input, "task"), let expected = string(input, "expected_output") else { toolResult(id, "provider, name, task and expected_output are required", true); return }
            command = "agent"; arguments = [provider, worker, task, "--expect", expected]
        case "paintade_assign_task":
            guard let target = string(input, "target"), let task = string(input, "task"), let expected = string(input, "expected_output") else { toolResult(id, "target, task and expected_output are required", true); return }
            command = "task"; arguments = [target, task, "--expect", expected]
        case "paintade_ack_task":
            guard let taskID = string(input, "task_id") else { toolResult(id, "task_id is required", true); return }
            // This deliberately reaches the same capability-gated bridge
            // command as `paintade ack`; the MCP facade never grants a
            // worker authority it could not exercise from its own card.
            command = "ack"; arguments = [taskID]
        case "paintade_report_task":
            guard let taskID = string(input, "task_id"), let status = string(input, "status"), ["done", "failed"].contains(status), let result = string(input, "result") else { toolResult(id, "task_id, status (done|failed), result are required", true); return }
            command = "report"; arguments = [taskID, status, result]
            if let next = string(input, "next_step") { arguments += ["--next", next] }
        case "paintade_block_task": guard let taskID = string(input, "task_id"), let reason = string(input, "reason") else { toolResult(id, "task_id and reason are required", true); return }; command = "block"; arguments = [taskID, reason]
        case "paintade_get_run": command = "run"; arguments = ["status"]
        case "paintade_run_events": command = "run"; arguments = ["events", "--new"]
        case "paintade_open_browser":
            guard let taskID = string(input, "task_id") else { toolResult(id, "task_id is required so the browser artifact stays bound to work", true); return }
            command = "browser"
            if let url = string(input, "url") { arguments = [url] }
            arguments += ["--task", taskID]
        default: toolResult(id, "Unknown PaintADE tool: \(name)", true); return
        }
        let response = invoke(command, arguments)
        toolResult(id, response.output, response.status != 0)
    }

    private static func string(_ input: [String: Any], _ key: String) -> String? {
        guard let raw = input[key] as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.count <= 12_000 ? value : nil
    }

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
        do {
            try process.run(); process.waitUntilExit()
            let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let error = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (output.isEmpty ? error : output, process.terminationStatus)
        } catch { return ("PaintADE client could not start: \(error.localizedDescription)", 1) }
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
    private static func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], _ required: [String] = []) -> [String: Any] { ["name": name, "description": description, "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false]] }
    private static let tools: [[String: Any]] = [
        tool("paintade_list_agents", "List live PaintADE agents and their IDs."),
        tool("paintade_list_tasks", "List reliable task states.", ["agent": optionalText, "state": optionalText]),
        tool("paintade_get_status", "Get a task or agent by ID.", ["id": text], ["id"]),
        // Only providers with a verified PaintADE MCP loading path. Grok and
        // Qwen are deliberately omitted: the bridge refuses structured
        // delivery for them, so advertising them here would only produce
        // false-positive tool calls from the lead model.
        tool("paintade_spawn_worker", "Create a worker and put its first task in the MCP inbox. Spawning is not delivery — the worker must paintade_next_task. Providers: codex, claude, gemini, opencode only.", ["provider": ["type": "string", "enum": ["codex", "claude", "gemini", "opencode"]], "name": text, "task": text, "expected_output": text], ["provider", "name", "task", "expected_output"]),
        tool("paintade_assign_task", "Put a task in an existing worker's MCP inbox. Delivery happens when that worker calls paintade_next_task.", ["target": text, "task": text, "expected_output": text], ["target", "task", "expected_output"]),
        tool("paintade_next_task", "Pull your own task from the PaintADE inbox. This is the receipt: the task is claimed and ready to work. Then do the work and call paintade_report_task or paintade_block_task. No separate ack is required."),
        tool("paintade_ack_task", "Optional. next_task already confirms receipt. Kept for compatibility; safe to call again on an already-pulled task.", ["task_id": text], ["task_id"]),
        tool("paintade_report_task", "Report a genuine worker result after paintade_next_task.", ["task_id": text, "status": ["type": "string", "enum": ["done", "failed"]], "result": text, "next_step": optionalText], ["task_id", "status", "result"]),
        tool("paintade_block_task", "Report a concrete blocker after paintade_next_task.", ["task_id": text, "reason": text], ["task_id", "reason"]),
        tool("paintade_get_run", "Lead only: read the live mission (goal, team, limits, status). Use after a run wake-up instead of terminal text."),
        tool("paintade_run_events", "Lead: read new orchestration events."),
        tool("paintade_open_browser", "Open a PaintADE browser card bound to the calling task.", ["url": optionalText, "task_id": text], ["task_id"]),
    ]

    /// Small helper-level regression check. The app's selftests cover the
    /// bridge transition and ACL; this pins the separate MCP executable's
    /// advertised contract so a future tools-list edit cannot silently remove
    /// the receipt route again.
    static func runSelfTest() -> Bool {
        guard let inbox = tools.first(where: { ($0["name"] as? String) == "paintade_next_task" }),
              let ack = tools.first(where: { ($0["name"] as? String) == "paintade_ack_task" }),
              let spawn = tools.first(where: { ($0["name"] as? String) == "paintade_spawn_worker" }),
              tools.contains(where: { ($0["name"] as? String) == "paintade_get_run" }),
              let schema = ack["inputSchema"] as? [String: Any],
              let required = schema["required"] as? [String],
              required == ["task_id"],
              (inbox["inputSchema"] as? [String: Any])?["required"] as? [String] == [] else {
            print("FAIL  MCP receipt tool contract")
            return false
        }
        // Spawn must only advertise providers that can actually receive a
        // structured MCP task. Listing grok/qwen taught leads to invent
        // workers the bridge then refuses.
        let spawnSchema = spawn["inputSchema"] as? [String: Any]
        let properties = spawnSchema?["properties"] as? [String: Any]
        let provider = properties?["provider"] as? [String: Any]
        let enumValues = provider?["enum"] as? [String] ?? []
        let allowed = Set(["codex", "claude", "gemini", "opencode"])
        guard Set(enumValues) == allowed,
              !enumValues.contains("grok"),
              !enumValues.contains("qwen") else {
            print("FAIL  MCP spawn_worker provider enum")
            return false
        }
        print("PASS  MCP receipt tool contract")
        print("PASS  MCP spawn_worker provider enum")
        return true
    }
}

if CommandLine.arguments.contains("--selftest") {
    exit(PaintADEMCP.runSelfTest() ? 0 : 1)
} else {
    PaintADEMCP.run()
}
