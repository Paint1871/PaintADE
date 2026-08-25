import Foundation
import Darwin

/// Local stdio MCP facade.  It intentionally delegates every action to the
/// capability-protected `paintade` client, so it cannot become a second
/// authority or bypass the app's ACL / safety gate.
///
/// Product default is **role-neutral peer collaboration**. The MCP surface
/// exposes direct messages and pull-based shared memory; it does not elect a
/// lead and does not ship a board manual into any agent context. Explicit
/// Board compatibility remains outside this MCP tool list.
enum PaintADEMCP {
    /// The facade implements the current handshake-based MCP revision and
    /// keeps older clients interoperable. It deliberately exposes no Claim,
    /// Heavy-Run, or role-bound task capability; calls are delegated
    /// synchronously to the local bridge and use the durable peer lifecycle.
    static let preferredProtocolVersion = "2026-07-28"
    static let supportedProtocolVersions = ["2026-07-28", "2025-11-25", "2025-06-18"]
    static let peerProviderIDs: Set<String> = ["claude", "codex", "gemini", "opencode", "qwen", "grok"]
    /// Capability text only. Providers treat initialize.instructions as a
    /// first turn, so this must not tell the agent to call tools at startup.
    /// After a user/Voice task arrives, spawn is allowed for parts — not as a
    /// way to dump the whole job and go idle.
    static let initializeInstructions = "PaintADE peer tools are available on demand. Opening this card is not a task. Stay idle until a user task appears in this terminal or a PaintADE inbox wake-up arrives. A user or Voice task in this terminal is already your responsibility: keep owning the result. Do the work yourself when you can. If the task needs other providers, parallel peers, or the user asked for more agents, call paintade_spawn and send those peers only their part. Do not dump the whole task and go idle, never send a message to yourself, and do not call paintade_inbox, memory, list_agents, spawn, send, or preview at startup or in a polling loop. When an inbox wake-up arrives from another agent, pull paintade_inbox once, do that work, then wait again. Use paintade_send only to a different open peer. For paintade_preview provide exactly one of url or a relative .html/.htm path."
    private static let maximumRequestLineBytes = 128 * 1024

    static func negotiatedProtocolVersion(for clientVersion: String?) -> String {
        guard let clientVersion,
              supportedProtocolVersions.contains(clientVersion) else {
            return preferredProtocolVersion
        }
        return clientVersion
    }

    static func run() {
        let reader = BoundedLineReader(handle: .standardInput, maximumBytes: maximumRequestLineBytes)
        while true {
            switch reader.next() {
            case .line(let line):
                guard let data = line.data(using: .utf8),
                      let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    respondInvalidRequest(error: ["code": -32700, "message": "Parse error"])
                    continue
                }
                handle(request)
            case .oversized:
                respondInvalidRequest(error: ["code": -32600, "message": "Request line is too large"])
            case .invalidEncoding:
                respondInvalidRequest(error: ["code": -32700, "message": "Parse error"])
            case .endOfFile:
                return
            }
        }
    }

    /// Reads newline-delimited MCP messages without ever accumulating an
    /// unbounded line. `readLine()` allocates the complete attacker-controlled
    /// line before the old length check could run, so a peer could exhaust the
    /// MCP host before the request was rejected. Oversized lines are drained
    /// through their newline so the next request remains usable.
    private final class BoundedLineReader {
        enum Result {
            case line(String)
            case oversized
            case invalidEncoding
            case endOfFile
        }

        private let maximumBytes: Int
        private let readChunk: () -> Data
        private var buffer = Data()
        private var discardingOversizedLine = false

        init(handle: FileHandle, maximumBytes: Int) {
            self.maximumBytes = maximumBytes
            let descriptor = handle.fileDescriptor
            self.readChunk = {
                var bytes = [UInt8](repeating: 0, count: 16 * 1024)
                while true {
                    let count = bytes.withUnsafeMutableBytes { buffer in
                        Darwin.read(descriptor, buffer.baseAddress, buffer.count)
                    }
                    if count > 0 { return Data(bytes.prefix(count)) }
                    if count == 0 { return Data() }
                    if errno != EINTR { return Data() }
                }
            }
        }

        init(maximumBytes: Int, readChunk: @escaping () -> Data) {
            self.maximumBytes = maximumBytes
            self.readChunk = readChunk
        }

        func next() -> Result {
            while true {
                if let newline = buffer.firstIndex(of: 0x0A) {
                    var lineData = Data(buffer[..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                    if discardingOversizedLine {
                        discardingOversizedLine = false
                        return .oversized
                    }
                    if lineData.last == 0x0D { lineData.removeLast() }
                    guard lineData.count <= maximumBytes else { return .oversized }
                    guard let line = String(data: lineData, encoding: .utf8) else {
                        return .invalidEncoding
                    }
                    return .line(line)
                }

                if discardingOversizedLine {
                    buffer.removeAll(keepingCapacity: true)
                } else if buffer.count > maximumBytes {
                    discardingOversizedLine = true
                    buffer.removeAll(keepingCapacity: true)
                }

                let chunk = readChunk()
                if chunk.isEmpty {
                    if discardingOversizedLine {
                        discardingOversizedLine = false
                        buffer.removeAll(keepingCapacity: true)
                        return .oversized
                    }
                    guard !buffer.isEmpty else { return .endOfFile }
                    var lineData = buffer
                    buffer.removeAll(keepingCapacity: true)
                    if lineData.last == 0x0D { lineData.removeLast() }
                    guard lineData.count <= maximumBytes else { return .oversized }
                    guard let line = String(data: lineData, encoding: .utf8) else {
                        return .invalidEncoding
                    }
                    return .line(line)
                }
                buffer.append(chunk)
            }
        }
    }

    private static func handle(_ request: [String: Any]) {
        let id = request["id"]
        guard let method = request["method"] as? String else {
            if id == nil {
                respondInvalidRequest(error: ["code": -32600, "message": "Invalid request"])
            } else {
                respond(id: id, error: ["code": -32600, "message": "Invalid request"])
            }
            return
        }
        let params = request["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let protocolVersion = negotiatedProtocolVersion(for: params["protocolVersion"] as? String)
            respond(id: id, result: [
                "protocolVersion": protocolVersion,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "paintade", "version": "1.1.0"],
                "instructions": initializeInstructions,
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
        case "paintade_preview":
            guard validOptionalString(input, "url"),
                  validOptionalString(input, "path", max: 1_000),
                  validOptionalString(input, "title", max: 160) else {
                toolResult(id, "Preview arguments must be non-empty strings within their limits", true); return
            }
            let rawURL = string(input, "url")
            let relativePath = string(input, "path", max: 1_000)
            guard (rawURL != nil) != (relativePath != nil) else {
                toolResult(id, "Exactly one of url or path is required", true); return
            }
            command = "preview"
            if let rawURL {
                arguments = [rawURL]
            } else if let relativePath {
                arguments = ["--path", relativePath]
            }
            if let title = string(input, "title", max: 160) {
                arguments += ["--title", title]
            }
        case "paintade_spawn":
            guard let provider = string(input, "provider", max: 40),
                  peerProviderIDs.contains(provider) else {
                toolResult(id, "provider is required and must be a supported peer provider", true); return
            }
            guard validOptionalString(input, "name", max: 80),
                  validOptionalString(input, "task", max: 12_000),
                  validOptionalString(input, "conversation_id", max: 160) else {
                toolResult(id, "Spawn arguments contain an invalid optional string", true); return
            }
            let conversationID = string(input, "conversation_id", max: 160)
            guard input["conversation_id"] == nil || conversationID != nil else {
                toolResult(id, "conversation_id is invalid", true); return
            }
            command = "peer_spawn"
            arguments = spawnCLIArguments(
                provider: provider,
                name: string(input, "name", max: 80),
                task: string(input, "task", max: 12_000),
                conversationID: conversationID
            )
        case "paintade_send":
            guard validOptionalString(input, "to", max: 80),
                  validOptionalString(input, "target", max: 80),
                  validOptionalString(input, "conversation_id", max: 160),
                  validOptionalString(input, "reply_to", max: 160) else {
                toolResult(id, "Send arguments contain an invalid optional string", true); return
            }
            let directTarget = string(input, "to", max: 80)
            let aliasTarget = string(input, "target", max: 80)
            guard directTarget == nil || aliasTarget == nil || directTarget == aliasTarget else {
                toolResult(id, "to and target cannot name different agents", true); return
            }
            guard let target = directTarget ?? aliasTarget,
                  let text = string(input, "text", max: 12_000) else {
                toolResult(id, "to and text are required", true); return
            }
            command = "peer_send"
            arguments = [target, text]
            if let conversationID = string(input, "conversation_id", max: 160) { arguments += ["--thread", conversationID] }
            if let replyTo = string(input, "reply_to", max: 160) { arguments += ["--reply-to", replyTo] }
        case "paintade_inbox":
            command = "peer_inbox"
            guard input["limit"] == nil || integer(input, "limit", min: 1, max: 50) != nil else {
                toolResult(id, "limit must be an integer from 1 to 50", true); return
            }
            if let limit = integer(input, "limit", min: 1, max: 50) { arguments = ["--limit", String(limit)] }
        case "paintade_get_message":
            guard validOptionalString(input, "message_id", max: 160),
                  validOptionalString(input, "id", max: 160) else {
                toolResult(id, "Message id aliases must be valid strings", true); return
            }
            let messageID = string(input, "message_id", max: 160)
            let aliasID = string(input, "id", max: 160)
            guard messageID == nil || aliasID == nil || messageID == aliasID else {
                toolResult(id, "message_id and id cannot differ", true); return
            }
            guard let messageID = messageID ?? aliasID else {
                toolResult(id, "message_id is required", true); return
            }
            command = "peer_get"
            arguments = [messageID]
        case "paintade_complete_message":
            guard validOptionalString(input, "message_id", max: 160),
                  validOptionalString(input, "id", max: 160),
                  validOptionalString(input, "status", max: 20),
                  validOptionalString(input, "error", max: 2_000) else {
                toolResult(id, "Completion arguments contain an invalid string", true); return
            }
            let messageID = string(input, "message_id", max: 160)
            let aliasID = string(input, "id", max: 160)
            guard messageID == nil || aliasID == nil || messageID == aliasID else {
                toolResult(id, "message_id and id cannot differ", true); return
            }
            guard let messageID = messageID ?? aliasID,
                  let status = string(input, "status", max: 20),
                  ["processing", "complete", "failed"].contains(status) else {
                toolResult(id, "message_id and status (processing|complete|failed) are required", true); return
            }
            command = "peer_complete"
            arguments = [messageID, status]
            if let error = string(input, "error", max: 2_000) { arguments.append(error) }
        case "paintade_memory_write":
            guard validOptionalString(input, "scope", max: 20),
                  validOptionalString(input, "scope_id", max: 160),
                  validOptionalString(input, "conversation_id", max: 160) else {
                toolResult(id, "Memory scope arguments must be valid strings", true); return
            }
            guard let scope = string(input, "scope", max: 20),
                  ["shared", "thread", "agent"].contains(scope),
                  let key = string(input, "key", max: 160),
                  let value = string(input, "value", max: 20_000) else {
                toolResult(id, "scope, key and value are required", true); return
            }
            command = "memory_write"
            arguments = [scope, key, value]
            let scopeID = string(input, "scope_id", max: 160)
            let conversationID = string(input, "conversation_id", max: 160)
            guard scopeID == nil || conversationID == nil || scopeID == conversationID else {
                toolResult(id, "scope_id and conversation_id cannot differ", true); return
            }
            if let scopeID = scopeID ?? conversationID { arguments += ["--scope-id", scopeID] }
        case "paintade_memory_read":
            command = "memory_read"
            guard validOptionalString(input, "scope", max: 20),
                  validOptionalString(input, "scope_id", max: 160),
                  validOptionalString(input, "conversation_id", max: 160),
                  validOptionalString(input, "key", max: 160) else {
                toolResult(id, "Memory scope ids must be valid strings", true); return
            }
            if input["scope"] != nil {
                guard let scope = string(input, "scope", max: 20), ["shared", "thread", "agent"].contains(scope) else {
                    toolResult(id, "scope must be shared, thread, or agent", true); return
                }
                arguments += ["--scope", scope]
            }
            let scopeID = string(input, "scope_id", max: 160)
            let conversationID = string(input, "conversation_id", max: 160)
            guard scopeID == nil || conversationID == nil || scopeID == conversationID else {
                toolResult(id, "scope_id and conversation_id cannot differ", true); return
            }
            if let scopeID = scopeID ?? conversationID { arguments += ["--scope-id", scopeID] }
            if let key = string(input, "key", max: 160) { arguments += ["--key", key] }
            guard input["limit"] == nil || integer(input, "limit", min: 1, max: 200) != nil else {
                toolResult(id, "limit must be an integer from 1 to 200", true); return
            }
            if let limit = integer(input, "limit", min: 1, max: 200) { arguments += ["--limit", String(limit)] }
        case "paintade_memory_search":
            guard validOptionalString(input, "scope", max: 20) else {
                toolResult(id, "scope must be a valid string", true); return
            }
            guard let query = string(input, "query", max: 2_000) else {
                toolResult(id, "query is required", true); return
            }
            command = "memory_search"
            arguments = [query]
            if input["scope"] != nil {
                guard let scope = string(input, "scope", max: 20), ["shared", "thread", "agent"].contains(scope) else {
                    toolResult(id, "scope must be shared, thread, or agent", true); return
                }
                arguments += ["--scope", scope]
            }
            guard input["limit"] == nil || integer(input, "limit", min: 1, max: 200) != nil else {
                toolResult(id, "limit must be an integer from 1 to 200", true); return
            }
            if let limit = integer(input, "limit", min: 1, max: 200) { arguments += ["--limit", String(limit)] }
        default:
            toolResult(id, "Unknown PaintADE tool: \(name)", true); return
        }
        let response = invoke(command, arguments)
        toolResult(id, response.output, response.status != 0)
    }

    private static func string(_ input: [String: Any], _ key: String, max: Int = 12_000) -> String? {
        guard let raw = input[key] as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.count <= max ? value : nil
    }

    private static func validOptionalString(_ input: [String: Any], _ key: String, max: Int = 12_000) -> Bool {
        input[key] == nil || string(input, key, max: max) != nil
    }

    static func spawnCLIArguments(
        provider: String,
        name: String?,
        task: String?,
        conversationID: String?
    ) -> [String] {
        var arguments = [provider]
        if let name { arguments.append(name) }
        if let task { arguments += ["--task", task] }
        if let conversationID { arguments += ["--thread", conversationID] }
        return arguments
    }

    private static func integer(_ input: [String: Any], _ key: String, min: Int, max: Int) -> Int? {
        let value: Int?
        if let number = input[key] as? NSNumber {
            let type = String(cString: number.objCType)
            let doubleValue = number.doubleValue
            guard type != "c", type != "B",
                  doubleValue.isFinite,
                  doubleValue.rounded() == doubleValue,
                  doubleValue >= Double(min), doubleValue <= Double(max) else {
                return nil
            }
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
    private static let maximumChildOutputBytes = 512 * 1024

    private static func readCapped(_ handle: FileHandle) -> Data {
        var result = Data()
        while true {
            let chunk = handle.readData(ofLength: 16 * 1024)
            guard !chunk.isEmpty else { break }
            if result.count < maximumChildOutputBytes {
                result.append(chunk.prefix(maximumChildOutputBytes - result.count))
            }
        }
        return result
    }

    /// The MCP facade drains stdout/stderr on two utility queues. Keep the
    /// compiler's Sendable model honest instead of mutating captured locals;
    /// the lock is the synchronization boundary for the small result box.
    private final class LockedData: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func store(_ value: Data) {
            lock.lock()
            data = value
            lock.unlock()
        }

        var value: Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    private static func invoke(_ command: String, _ arguments: [String]) -> (output: String, status: Int32) {
        let environment = ProcessInfo.processInfo.environment
        guard !((environment["PAINTADE_AGENT_TOKEN"] ?? environment["PAINTADE_TOKEN"] ?? "").isEmpty) else {
            return ("PaintADE MCP is only available inside a PaintADE agent card.", 77)
        }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("paintade")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return ("PaintADE client missing.", 1) }
        let process = Process(); let stdout = Pipe(); let stderr = Pipe()
        process.executableURL = executable; process.arguments = [command] + arguments + ["--json"]
        var childEnvironment = environment
        childEnvironment["PAINTADE_BRIDGE_TIMEOUT_SECONDS"] = String(Int(invokeTimeoutSeconds))
        process.environment = childEnvironment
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
        let stdoutData = LockedData()
        let stderrData = LockedData()
        outputGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = readCapped(stdout.fileHandleForReading)
            stdoutData.store(data)
            outputGroup.leave()
        }
        outputGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = readCapped(stderr.fileHandleForReading)
            stderrData.store(data)
            outputGroup.leave()
        }
        let waitResult = group.wait(timeout: .now() + invokeTimeoutSeconds)
        if waitResult == .timedOut {
            process.terminate()
            // Brief grace for terminate; then escalate so we never block the MCP loop.
            let killWait = group.wait(timeout: .now() + 2)
            if killWait == .timedOut {
                _ = kill(process.processIdentifier, SIGKILL)
                _ = group.wait(timeout: .now() + 1)
            }
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
            _ = outputGroup.wait(timeout: .now() + 2)
            return (
                "PaintADE client timed out after \(Int(invokeTimeoutSeconds))s (\(command)). Bridge busy or app not responding.",
                124
            )
        }
        outputGroup.wait()
        let capturedStdout = stdoutData.value
        let capturedStderr = stderrData.value
        let output = String(decoding: capturedStdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let error = String(decoding: capturedStderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (output.isEmpty ? error : output, process.terminationStatus)
    }

    private static func toolResult(_ id: Any?, _ text: String, _ error: Bool) {
        var result: [String: Any] = [
            "content": [["type": "text", "text": text]],
            "isError": error,
        ]
        // The CLI deliberately returns a stable bridge envelope. Preserve it
        // as structuredContent as well as text so MCP clients do not need to
        // ask the model to parse a JSON string before it can act on a result.
        if let data = text.data(using: .utf8),
           let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var structured: [String: Any] = [:]
            for key in ["ok", "error", "message", "data"] where envelope[key] != nil {
                structured[key] = envelope[key]
            }
            if !structured.isEmpty { result["structuredContent"] = structured }
        }
        respond(id: id, result: result)
    }

    /// JSON-RPC can only identify a malformed request with a null id. Keep
    /// this separate from `respond(id: nil, ...)`, which intentionally emits
    /// nothing for valid notifications and notification-like tool calls.
    private static func respondInvalidRequest(error: [String: Any]) {
        respond(id: NSNull(), error: error)
    }

    private static func respond(id: Any?, result: [String: Any]? = nil, error: [String: Any]? = nil) {
        guard let id else { return }
        var value: [String: Any] = ["jsonrpc": "2.0", "id": id]
        if let result { value["result"] = result }; if let error { value["error"] = error }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return }
        guard data.count <= maximumChildOutputBytes else {
            let fallback: [String: Any] = [
                "jsonrpc": "2.0",
                "id": id,
                "error": ["code": -32000, "message": "Response is too large"],
            ]
            guard let fallbackData = try? JSONSerialization.data(withJSONObject: fallback, options: [.sortedKeys]) else { return }
            FileHandle.standardOutput.write(fallbackData)
            FileHandle.standardOutput.write(Data("\n".utf8))
            return
        }
        FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data("\n".utf8))
    }

    private static var text: [String: Any] { ["type": "string", "minLength": 1, "maxLength": 12_000] }
    private static var optionalText: [String: Any] { ["type": "string", "maxLength": 12_000] }
    private static var messageID: [String: Any] { ["type": "string", "minLength": 1, "maxLength": 160] }
    private static var agentName: [String: Any] { ["type": "string", "minLength": 1, "maxLength": 80] }
    private static var conversationID: [String: Any] { ["type": "string", "minLength": 1, "maxLength": 160] }
    private static var memoryKey: [String: Any] { ["type": "string", "minLength": 1, "maxLength": 160] }
    private static var searchQuery: [String: Any] { ["type": "string", "minLength": 1, "maxLength": 2_000] }
    private static var errorText: [String: Any] { ["type": "string", "maxLength": 2_000] }
    private static var peerProviders: [String: Any] { [
        "type": "string",
        "enum": ["claude", "codex", "gemini", "opencode", "qwen", "grok"],
    ] }
    private static var previewPath: [String: Any] { ["type": "string", "minLength": 1, "maxLength": 1_000] }
    private static var previewTitle: [String: Any] { ["type": "string", "maxLength": 160] }
    private static func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], _ required: [String] = []) -> [String: Any] {
        ["name": name, "description": description, "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false]]
    }

    /// Peer-first tool list. Every agent gets the same surface.
    private static var tools: [[String: Any]] { [
        tool("paintade_list_agents", "List other live PaintADE agents when you need to address a different peer. Do not call this at startup."),
        tool(
            "paintade_preview",
            "Open a result preview in the PaintADE workspace. Provide exactly one of url (http/https, including a local dev server) or path (a relative .html/.htm file in the agent workspace).",
            ["url": optionalText, "path": previewPath, "title": previewTitle],
            []
        ),
        tool(
            "paintade_spawn",
            "Spawn an equal peer when this user task needs another provider, parallel help, or the user asked for more agents. No lead role is assigned; you still own the user result. Give task only the part that peer should do. Omit task to open an idle card.",
            ["provider": peerProviders, "name": agentName, "task": optionalText, "conversation_id": conversationID],
            ["provider"]
        ),
        tool(
            "paintade_send",
            "Send a message to a different open peer. Never send to yourself. Use this to give a spawned or open peer its part; do not forward the entire user task and stop. The other agent pulls agent-to-agent mail from its inbox.",
            ["to": agentName, "text": text, "conversation_id": conversationID, "reply_to": messageID],
            ["to", "text"]
        ),
        tool(
            "paintade_inbox",
            "Read new durable peer messages only after a PaintADE inbox wake-up or an explicit user request in this terminal. Reading marks them delivered. Do not poll at startup or after an empty inbox. Use paintade_get_message for history.",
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
            ["message_id": messageID, "status": ["type": "string", "enum": ["processing", "complete", "failed"]], "error": errorText],
            ["message_id", "status"]
        ),
        tool(
            "paintade_memory_write",
            "Save one durable workspace fact or decision. Use a short human key. Do not write at startup.",
            ["scope": ["type": "string", "enum": ["shared", "thread", "agent"]], "scope_id": conversationID, "conversation_id": conversationID, "key": memoryKey, "value": ["type": "string", "minLength": 1, "maxLength": 20_000]],
            ["scope", "key", "value"]
        ),
        tool(
            "paintade_memory_read",
            "Read durable workspace notes without injecting them into every prompt. Use a key when you already know it.",
            ["scope": ["type": "string", "enum": ["shared", "thread", "agent"]], "scope_id": conversationID, "conversation_id": conversationID, "key": memoryKey, "limit": ["type": "integer", "minimum": 1, "maximum": 200]],
            []
        ),
        tool(
            "paintade_memory_search",
            "Search workspace notes by topic when the current task continues earlier work. Do not search at startup or poll.",
            ["query": searchQuery, "scope": ["type": "string", "enum": ["shared", "thread", "agent"]], "limit": ["type": "integer", "minimum": 1, "maximum": 200]],
            ["query"]
        ),
    ] }

    /// Pins the peer MCP contract so a future tools-list edit cannot silently
    /// reintroduce the removed Claim/Heavy-Run protocol.
    static func runSelfTest() -> Bool {
        var ok = true
        var readerChunks = [
            Data(repeating: 0x61, count: maximumRequestLineBytes + 1) + Data([0x0A]),
            Data("ping\r\n".utf8),
        ]
        let reader = BoundedLineReader(maximumBytes: maximumRequestLineBytes) {
            guard !readerChunks.isEmpty else { return Data() }
            return readerChunks.removeFirst()
        }
        let readerFirst = reader.next()
        let readerSecond = reader.next()
        let readerThird = reader.next()
        if case .oversized = readerFirst,
           case .line("ping") = readerSecond,
           case .endOfFile = readerThird {
            print("PASS  MCP bounded request reader")
        } else {
            print("FAIL  MCP bounded request reader")
            ok = false
        }
        if negotiatedProtocolVersion(for: "2026-07-28") == "2026-07-28",
           negotiatedProtocolVersion(for: "2025-11-25") == "2025-11-25",
           negotiatedProtocolVersion(for: "2025-06-18") == "2025-06-18",
           negotiatedProtocolVersion(for: "future-unsupported") == preferredProtocolVersion,
           negotiatedProtocolVersion(for: nil) == preferredProtocolVersion {
            print("PASS  MCP protocol negotiation")
        } else {
            print("FAIL  MCP protocol negotiation")
            ok = false
        }
        let startupInstructions = initializeInstructions.lowercased()
        if startupInstructions.contains("opening this card is not a task"),
           startupInstructions.contains("stay idle"),
           startupInstructions.contains("never send a message to yourself"),
           startupInstructions.contains("already your responsibility"),
           startupInstructions.contains("keep owning the result"),
           startupInstructions.contains("call paintade_spawn"),
           startupInstructions.contains("do not dump the whole task"),
           !startupInstructions.contains("do not call paintade_list_agents, paintade_spawn"),
           !startupInstructions.contains("use paintade_inbox to read incoming") {
            print("PASS  MCP initialize stays idle at startup")
        } else {
            print("FAIL  MCP initialize stays idle at startup")
            ok = false
        }
        if let spawn = tools.first(where: { ($0["name"] as? String) == "paintade_spawn" }),
           let description = (spawn["description"] as? String)?.lowercased(),
           description.contains("you still own the user result"),
           description.contains("another provider") {
            print("PASS  MCP spawn description allows peer help")
        } else {
            print("FAIL  MCP spawn description allows peer help")
            ok = false
        }
        if let send = tools.first(where: { ($0["name"] as? String) == "paintade_send" }),
           let description = (send["description"] as? String)?.lowercased(),
           description.contains("never send to yourself"),
           description.contains("do not forward the entire user task") {
            print("PASS  MCP send description keeps ownership")
        } else {
            print("FAIL  MCP send description keeps ownership")
            ok = false
        }
        if let inbox = tools.first(where: { ($0["name"] as? String) == "paintade_inbox" }),
           let description = inbox["description"] as? String,
           description.lowercased().contains("do not poll") {
            print("PASS  MCP inbox description forbids startup polling")
        } else {
            print("FAIL  MCP inbox description forbids startup polling")
            ok = false
        }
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
        if names.contains("paintade_preview") {
            print("PASS  MCP preview tool")
        } else {
            print("FAIL  MCP missing preview tool")
            ok = false
        }
        if let preview = tools.first(where: { ($0["name"] as? String) == "paintade_preview" }),
           let schema = preview["inputSchema"] as? [String: Any],
           let properties = schema["properties"] as? [String: Any],
           properties["url"] is [String: Any],
           properties["path"] is [String: Any],
           properties["title"] is [String: Any],
           (schema["required"] as? [String])?.isEmpty == true {
            print("PASS  MCP preview schema (url/path/title)")
        } else {
            print("FAIL  MCP preview schema")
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
        if (spawnSchema["required"] as? [String]) == ["provider"],
           spawnProps["name"] is [String: Any],
           spawnProps["task"] is [String: Any],
           spawnProps["conversation_id"] is [String: Any],
           spawnCLIArguments(provider: "codex", name: "Worker", task: "Check files", conversationID: "thread-1") == ["codex", "Worker", "--task", "Check files", "--thread", "thread-1"] {
            print("PASS  MCP paintade_spawn optional name + conversation contract")
        } else {
            print("FAIL  MCP paintade_spawn optional name + conversation contract")
            ok = false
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
           integer(["limit": "20"], "limit", min: 1, max: 50) != 20 ||
           integer(["limit": true], "limit", min: 1, max: 50) != nil ||
           integer(["limit": 1.5], "limit", min: 1, max: 50) != nil {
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
