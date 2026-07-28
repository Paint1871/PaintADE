import Foundation

/// PaintADE's local stdio MCP façade.
///
/// The server exposes structured orchestration tools to a provider CLI but
/// does not own agents, tokens, state or safety policy. Every invocation is
/// forwarded to the existing capability-protected `paintade` client, which
/// talks to the desktop app's BridgeServer. Thus an MCP subprocess inherits
/// only its card's scoped token and cannot turn itself into a user terminal.
enum PaintADEMCP {
    static let protocolVersion = "2025-06-18"

    static func run() {
        while let line = readLine() {
            guard let data = line.data(using: .utf8),
                  let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                writeError(id: nil, code: -32700, message: "Parse error")
                continue
            }
            handle(request)
        }
    }

    private static func handle(_ request: [String: Any]) {
        let id = request["id"]
        guard let method = request["method"] as? String else {
            if id != nil { writeError(id: id, code: -32600, message: "Invalid Request") }
            return
        }
        let params = request["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            respond(id: id, result: [
                "protocolVersion": protocolVersion,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "paintade", "version": "0.2.0"],
                "instructions": "Nutze PaintADE-Tools für Worker, Aufgaben, Status, Reports und Browser. Behaupte niemals eine Delegation ohne erfolgreichen Tool-Call.",
            ])
        case "notifications/initialized", "notifications/cancelled":
            return
        case "ping":
            respond(id: id, result: [:])
        case "tools/list":
            respond(id: id, result: ["tools": tools])
        case "tools/call":
            guard let name = params["name"] as? String else {
                writeError(id: id, code: -32602, message: "Tool name missing")
                return
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            callTool(name: name, arguments: arguments, id: id)
        case "resources/list":
            respond(id: id, result: ["resources": []])
        case "prompts/list":
            respond(id: id, result: ["prompts": []])
        default:
            if id != nil { writeError(id: id, code: -32601, message: "Method not found: \(method)") }
        }
    }

    private static func callTool(name: String, arguments: [String: Any], id: Any?) {
        let command: String
        var args: [String]
        switch name {
        case "paintade_list_agents":
            command = "agents"; args = []
        case "paintade_list_tasks":
            command = "tasks"; args = []
            if let agent = string(arguments, "agent") { args += ["agent", agent] }
            if let state = string(arguments, "state") { args += ["state", state] }
        case "paintade_get_status":
            guard let ref = string(arguments, "id") else { return invalidArguments(id, "id fehlt") }
            command = "status"; args = [ref]
        case "paintade_get_run_status":
            command = "run"; args = ["status"]
            if let runID = string(arguments, "run_id") { args.append(runID) }
        case "paintade_set_run_plan":
            guard let runID = string(arguments, "run_id"),
                  let entries = arguments["entries"] as? [[String: Any]],
                  let data = try? JSONSerialization.data(withJSONObject: entries, options: [.sortedKeys]),
                  let plan = String(data: data, encoding: .utf8), plan.count <= 20_000 else {
                return invalidArguments(id, "run_id und gültige entries sind erforderlich")
            }
            command = "run"; args = ["plan", runID, plan]
        case "paintade_spawn_worker":
            guard let provider = string(arguments, "provider"), let worker = string(arguments, "name"), let task = string(arguments, "task"), let expected = string(arguments, "expected_output") else {
                return invalidArguments(id, "provider, name, task und expected_output sind erforderlich")
            }
            command = "agent"; args = [provider, worker, task, "--expect", expected]
        case "paintade_assign_task":
            guard let target = string(arguments, "target"), let task = string(arguments, "task"), let expected = string(arguments, "expected_output") else {
                return invalidArguments(id, "target, task und expected_output sind erforderlich")
            }
            command = "task"; args = [target, task, "--expect", expected]
        case "paintade_acknowledge_task":
            guard let taskID = string(arguments, "task_id") else { return invalidArguments(id, "task_id fehlt") }
            command = "ack"; args = [taskID]
        case "paintade_report_task":
            guard let taskID = string(arguments, "task_id"), let status = string(arguments, "status"), let result = string(arguments, "result"), ["done", "failed"].contains(status) else {
                return invalidArguments(id, "task_id, status (done|failed) und result sind erforderlich")
            }
            command = "report"; args = [taskID, status, result]
            if let next = string(arguments, "next_step") { args += ["--next", next] }
        case "paintade_block_task":
            guard let taskID = string(arguments, "task_id"), let reason = string(arguments, "reason") else { return invalidArguments(id, "task_id und reason sind erforderlich") }
            command = "block"; args = [taskID, reason]
        case "paintade_retry_task":
            guard let taskID = string(arguments, "task_id") else { return invalidArguments(id, "task_id fehlt") }
            command = "retry"; args = [taskID]
        case "paintade_ask_decision":
            guard let runID = string(arguments, "run_id"), let question = string(arguments, "question") else {
                return invalidArguments(id, "run_id und question sind erforderlich")
            }
            command = "run"; args = ["ask", question]
            if let options = string(arguments, "options") { args += ["--options", options] }
            args.append(runID)
        case "paintade_open_browser":
            command = "browser"; args = string(arguments, "url").map { [$0] } ?? []
        case "paintade_focus_agent":
            guard let target = string(arguments, "target") else { return invalidArguments(id, "target fehlt") }
            command = "focus"; args = [target]
        case "paintade_run_events":
            command = "run"; args = ["events"]
            if let runID = string(arguments, "run_id") { args.append(runID) }
            args.append("--new")
        case "paintade_complete_run":
            guard let runID = string(arguments, "run_id"),
                  let facts = string(arguments, "facts"),
                  let assumptions = string(arguments, "assumptions"),
                  let openPoints = string(arguments, "open_points"),
                  let sourceIDs = stringArray(arguments, "source_ids") else {
                return invalidArguments(id, "run_id, facts, assumptions, open_points und source_ids sind erforderlich")
            }
            command = "run"
            args = ["complete", runID, "--facts", facts, "--assumptions", assumptions, "--open", openPoints, "--sources", sourceIDs.joined(separator: ",")]
        default:
            return toolResult(id: id, text: "Unbekanntes PaintADE-Tool: \(name)", isError: true)
        }

        let response = invokePaintADE(command: command, arguments: args)
        toolResult(id: id, text: response.output, isError: response.exitCode != 0)
    }

    private static func string(_ arguments: [String: Any], _ key: String) -> String? {
        guard let value = arguments[key] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 12_000 else { return nil }
        return trimmed
    }

    private static func stringArray(_ arguments: [String: Any], _ key: String) -> [String]? {
        guard let values = arguments[key] as? [String], !values.isEmpty, values.count <= 100 else { return nil }
        let clean = values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard clean.allSatisfy({ !$0.isEmpty && $0.count <= 80 }) else { return nil }
        return clean
    }

    private static func invokePaintADE(command: String, arguments: [String]) -> (output: String, exitCode: Int32) {
        // The server is registered in Gemini's normal MCP configuration so
        // it may also be launched outside an app-owned provider card. Never
        // let that turn session.json (the user capability) into a globally
        // available MCP privilege. PaintADE cards receive this scoped token
        // automatically; standalone Gemini sessions fail closed.
        if ProcessInfo.processInfo.environment["PAINTADE_MCP_REQUIRE_AGENT_TOKEN"] == "1",
           (ProcessInfo.processInfo.environment["PAINTADE_AGENT_TOKEN"] ?? "").isEmpty {
            return ("PaintADE MCP ist nur in einer von PaintADE gestarteten Agentenkarte verfügbar.", 77)
        }
        let process = Process()
        process.executableURL = clientURL()
        process.arguments = [command] + arguments + ["--json"]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
            process.waitUntilExit()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let errorData = errors.fileHandleForReading.readDataToEndOfFile()
            let stdout = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let stderr = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (stdout.isEmpty ? stderr : stdout, process.terminationStatus)
        } catch {
            return ("PaintADE MCP konnte den Bridge-Client nicht starten: \(error.localizedDescription)", 1)
        }
    }

    private static func clientURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["PAINTADE_CLIENT"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let sibling = executable.deletingLastPathComponent().appendingPathComponent("paintade")
        if FileManager.default.isExecutableFile(atPath: sibling.path) { return sibling }
        // Development fallback: `.build/{debug,release}/PaintADEMCP`.
        return executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tools/paintade")
    }

    private static func invalidArguments(_ id: Any?, _ message: String) {
        toolResult(id: id, text: message, isError: true)
    }

    private static func toolResult(id: Any?, text: String, isError: Bool) {
        respond(id: id, result: [
            "content": [["type": "text", "text": text]],
            "isError": isError,
        ])
    }

    private static func respond(id: Any?, result: [String: Any]) {
        guard let id else { return }
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func writeError(id: Any?, code: Int, message: String) {
        guard let id else { return }
        write(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private static func write(_ value: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    private static let tools: [[String: Any]] = [
        tool("paintade_list_agents", "Liefert alle offenen PaintADE-Agenten samt stabilen IDs und Bereitschaft."),
        tool("paintade_list_tasks", "Liefert Aufgaben und ihren belastbaren Zustand.", properties: ["agent": stringSchema, "state": stringSchema]),
        tool("paintade_get_status", "Liefert Details zu einer Agent- oder Task-ID.", properties: ["id": requiredStringSchema], required: ["id"]),
        tool("paintade_get_run_status", "Liefert den belastbaren Zustand eines Runs.", properties: ["run_id": stringSchema]),
        tool("paintade_set_run_plan", "Speichert den strukturierten Ablaufplan eines Runs.", properties: ["run_id": requiredStringSchema, "entries": planEntriesSchema], required: ["run_id", "entries"]),
        tool("paintade_spawn_worker", "Erstellt einen Worker und übergibt Aufgabe sowie erwartetes Ergebnis atomar.", properties: ["provider": providerSchema, "name": requiredStringSchema, "task": requiredStringSchema, "expected_output": requiredStringSchema], required: ["provider", "name", "task", "expected_output"]),
        tool("paintade_assign_task", "Delegiert eine Aufgabe an einen bereits offenen Worker.", properties: ["target": requiredStringSchema, "task": requiredStringSchema, "expected_output": requiredStringSchema], required: ["target", "task", "expected_output"]),
        tool("paintade_acknowledge_task", "Bestätigt den Empfang einer eigenen Aufgabe.", properties: ["task_id": requiredStringSchema], required: ["task_id"]),
        tool("paintade_report_task", "Meldet ein echtes Worker-Ergebnis an PaintADE.", properties: ["task_id": requiredStringSchema, "status": ["type": "string", "enum": ["done", "failed"]], "result": requiredStringSchema, "next_step": stringSchema], required: ["task_id", "status", "result"]),
        tool("paintade_block_task", "Meldet eine Blockade mit konkretem Grund.", properties: ["task_id": requiredStringSchema, "reason": requiredStringSchema], required: ["task_id", "reason"]),
        tool("paintade_retry_task", "Sendet eine blockierte, fehlgeschlagene oder unterbrochene Aufgabe erneut.", properties: ["task_id": requiredStringSchema], required: ["task_id"]),
        tool("paintade_ask_decision", "Fordert bei einer nicht autonom lösbaren Blockade eine Nutzerentscheidung an.", properties: ["run_id": requiredStringSchema, "question": requiredStringSchema, "options": stringSchema], required: ["run_id", "question"]),
        tool("paintade_open_browser", "Öffnet eine Browserkarte; Seiteninhalt bleibt bis zur Nutzerfreigabe privat.", properties: ["url": stringSchema]),
        tool("paintade_focus_agent", "Fokussiert eine Agentenkarte.", properties: ["target": requiredStringSchema], required: ["target"]),
        tool("paintade_run_events", "Liest neue Orchestrierungsereignisse; nach Delegation und Reports verwenden.", properties: ["run_id": stringSchema]),
        tool("paintade_complete_run", "Schließt einen Run nur mit belegten Fakten, Annahmen, offenen Punkten und Quellen-IDs.", properties: ["run_id": requiredStringSchema, "facts": requiredStringSchema, "assumptions": requiredStringSchema, "open_points": requiredStringSchema, "source_ids": sourceIDsSchema], required: ["run_id", "facts", "assumptions", "open_points", "source_ids"]),
    ]

    private static let stringSchema: [String: Any] = ["type": "string", "maxLength": 12_000]
    private static let requiredStringSchema: [String: Any] = ["type": "string", "minLength": 1, "maxLength": 12_000]
    private static let sourceIDsSchema: [String: Any] = ["type": "array", "items": ["type": "string", "minLength": 1, "maxLength": 80], "minItems": 1, "maxItems": 100]
    private static let planEntriesSchema: [String: Any] = ["type": "array", "items": ["type": "object"], "maxItems": 100]
    private static let providerSchema: [String: Any] = ["type": "string", "enum": ["codex", "claude", "gemini", "grok", "qwen", "opencode", "terminal"]]

    private static func tool(_ name: String, _ description: String, properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false],
        ]
    }
}

PaintADEMCP.run()
