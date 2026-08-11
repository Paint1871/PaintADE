import Foundation
import Darwin

/// Provider CLIs remain their own processes, but supported clients can start
/// this bundled stdio server as a child.  The child inherits the card-scoped
/// capability token; no user token is ever written into a provider config.
enum PaintADEMCPSession {
    static func helperURL() -> URL? {
        let url = Bundle.main.resourceURL?.appendingPathComponent("paintade-mcp")
        guard let url, FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    static func command(base: String?, providerID: String) -> String? {
        guard let base, let helper = helperURL() else { return base }
        switch providerID {
        // Both flags are session-local: opening a card never changes the
        // user's global Claude/Codex configuration.
        case "claude":
            guard let config = configurationFile(for: helper) else { return base }
            return "\(base) --mcp-config \(shellQuote(config.path))"
        case "codex":
            let serverCommand = "mcp_servers.paintade.command = \"\(helper.path)\""
            let serverArgs = "mcp_servers.paintade.args = []"
            // An update notice is useful in a standalone Codex shell, but its
            // interactive selector blocks a restored PaintADE card before it
            // can receive peer wake-ups. Keep this session-local; users can
            // still update Codex explicitly outside PaintADE.
            let noStartupUpdatePrompt = "check_for_update_on_startup = false"
            return "\(base) -c \(shellQuote(serverCommand)) -c \(shellQuote(serverArgs)) -c \(shellQuote(noStartupUpdatePrompt))"
        default:
            // Other installed CLIs do not expose a verified per-session MCP
            // switch.  They keep the explicit bridge fallback until their
            // native, session-local configuration is implemented.
            return base
        }
    }

    private static func configurationFile(for helper: URL) -> URL? {
        let directory = PaintADEPaths.mcpDirectory
        let file = directory.appendingPathComponent("claude-session.json")
        let root: [String: Any] = [
            "mcpServers": ["paintade": ["command": helper.path, "args": []]],
        ]
        guard JSONSerialization.isValidJSONObject(root),
              let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            guard chmod(file.path, 0o600) == 0,
                  BridgeFilePermissions.mode(of: file) == 0o600 else {
                try? FileManager.default.removeItem(at: file)
                return nil
            }
            return file
        } catch {
            return nil
        }
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

/// OpenCode loads its local MCP declarations from the user's config. PaintADE
/// never edits that file during card launch; this small read-only check merely
/// prevents us from reporting MCP peer availability when the configured helper
/// is absent or points at a different bundle.
enum OpenCodeMCPConfiguration {
    static func hasCompatiblePaintADEServer(helper: URL?) -> Bool {
        guard let helper else { return false }
        let environment = ProcessInfo.processInfo.environment
        let configRoot = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config", isDirectory: true)
        let candidates = [
            configRoot.appendingPathComponent("opencode/opencode.jsonc"),
            configRoot.appendingPathComponent("opencode/opencode.json"),
        ]
        for candidate in candidates {
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)) == nil,
                  isRegularFile(candidate),
                  let data = try? Data(contentsOf: candidate),
                  hasCompatiblePaintADEServer(data: data, helper: helper) else { continue }
            return true
        }
        return false
    }

    static func hasCompatiblePaintADEServer(data: Data, helper: URL) -> Bool {
        guard let root = parseJSONC(data) else { return false }
        return containsPaintADEServer(in: root, helper: helper)
    }

    private static func parseJSONC(_ data: Data) -> Any? {
        guard let source = String(data: data, encoding: .utf8) else { return nil }
        let withoutComments = removeComments(from: Array(source.utf8))
        let withoutTrailingCommas = removeTrailingCommas(from: withoutComments)
        return try? JSONSerialization.jsonObject(with: Data(withoutTrailingCommas))
    }

    private static func removeComments(from bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var inString = false
        var escaped = false
        var inLineComment = false
        var inBlockComment = false
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            let next = index + 1 < bytes.count ? bytes[index + 1] : 0
            if inLineComment {
                if byte == 10 || byte == 13 {
                    inLineComment = false
                    result.append(byte)
                }
                index += 1
                continue
            }
            if inBlockComment {
                if byte == 42 && next == 47 {
                    inBlockComment = false
                    index += 2
                } else {
                    if byte == 10 || byte == 13 { result.append(byte) }
                    index += 1
                }
                continue
            }
            if inString {
                result.append(byte)
                if escaped {
                    escaped = false
                } else if byte == 92 {
                    escaped = true
                } else if byte == 34 {
                    inString = false
                }
                index += 1
                continue
            }
            if byte == 34 {
                inString = true
                result.append(byte)
                index += 1
            } else if byte == 47 && next == 47 {
                inLineComment = true
                index += 2
            } else if byte == 47 && next == 42 {
                inBlockComment = true
                index += 2
            } else {
                result.append(byte)
                index += 1
            }
        }
        return result
    }

    private static func removeTrailingCommas(from bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var inString = false
        var escaped = false
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                result.append(byte)
                if escaped {
                    escaped = false
                } else if byte == 92 {
                    escaped = true
                } else if byte == 34 {
                    inString = false
                }
                index += 1
                continue
            }
            if byte == 34 {
                inString = true
                result.append(byte)
                index += 1
                continue
            }
            if byte == 44 {
                var lookahead = index + 1
                while lookahead < bytes.count, bytes[lookahead] == 9 || bytes[lookahead] == 10 || bytes[lookahead] == 13 || bytes[lookahead] == 32 {
                    lookahead += 1
                }
                if lookahead < bytes.count, bytes[lookahead] == 125 || bytes[lookahead] == 93 {
                    index += 1
                    continue
                }
            }
            result.append(byte)
            index += 1
        }
        return result
    }

    private static func containsPaintADEServer(in value: Any, helper: URL) -> Bool {
        if let dictionary = value as? [String: Any] {
            if let server = dictionary["paintade"] as? [String: Any],
               let command = commandPath(in: server["command"]),
               URL(fileURLWithPath: command).standardizedFileURL == helper.standardizedFileURL {
                return true
            }
            return dictionary.values.contains { containsPaintADEServer(in: $0, helper: helper) }
        }
        if let array = value as? [Any] {
            return array.contains { containsPaintADEServer(in: $0, helper: helper) }
        }
        return false
    }

    /// OpenCode's current local-server schema stores the executable as an
    /// argv array (`command: ["/path/to/helper"]`). Older configs and the
    /// compatibility probe use a scalar string, so accept both without
    /// treating an arbitrary command list as PaintADE's helper.
    private static func commandPath(in value: Any?) -> String? {
        if let command = value as? String, !command.isEmpty {
            return command
        }
        if let command = value as? [Any],
           let executable = command.first as? String,
           !executable.isEmpty {
            return executable
        }
        return nil
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeRegular
    }
}

/// Antigravity discovers `.agents/mcp_config.json` in its workspace. PaintADE
/// leases a minimal entry only while a Gemini card is alive: it never mutates
/// `~/.gemini`, never replaces an existing PaintADE entry, and restores the
/// exact previous file after the last lease. A concurrent user edit wins.
enum WorkspaceMCPConfiguration {
    struct Lease: Equatable { fileprivate let key: String }

    private struct Session {
        var count: Int
        let configurationURL: URL
        let originalData: Data?
        let originalMode: Int?
        let managedData: Data
        let createdAgentsDirectory: Bool
        let recoveryURL: URL
    }

    private struct RecoveryRecord: Codable {
        let pid: Int32
        let processStart: String?
        let configurationPath: String
        let managedDataBase64: String
        let originalDataBase64: String?
        let originalMode: Int?
        let createdAgentsDirectory: Bool
    }

    private static let lock = NSLock()
    private static var sessions: [String: Session] = [:]

    @discardableResult
    static func acquire(helper: URL, workspace: String?) -> Lease? {
        guard let workspace, !workspace.isEmpty else { return nil }
        let workspaceURL = URL(fileURLWithPath: workspace, isDirectory: true)
        let agentsDirectory = workspaceURL.appendingPathComponent(".agents", isDirectory: true)
        let configurationURL = agentsDirectory.appendingPathComponent("mcp_config.json")
        let recoveryURL = agentsDirectory.appendingPathComponent(".paintade-mcp-lease.json")
        let key = configurationURL.standardizedFileURL.path

        lock.lock()
        defer { lock.unlock() }
        if var session = sessions[key] {
            session.count += 1
            sessions[key] = session
            return Lease(key: key)
        }

        let files = FileManager.default
        guard !isSymbolicLink(agentsDirectory) else { return nil }
        guard recoverStaleLease(configurationURL: configurationURL, recoveryURL: recoveryURL) else { return nil }
        let originalData: Data?
        let originalMode: Int?
        if files.fileExists(atPath: configurationURL.path) {
            guard !isSymbolicLink(configurationURL),
                  let mode = BridgeFilePermissions.mode(of: configurationURL) else { return nil }
            guard let data = try? Data(contentsOf: configurationURL) else { return nil }
            originalData = data
            originalMode = mode
        } else {
            originalData = nil
            originalMode = nil
        }
        var root: [String: Any] = [:]
        if let originalData {
            guard let object = try? JSONSerialization.jsonObject(with: originalData),
                  let dictionary = object as? [String: Any] else { return nil }
            root = dictionary
        }
        let servers: [String: Any]
        if let storedServers = root["mcpServers"] {
            // A malformed user configuration is not ours to repair.  A
            // silent replacement here would be data loss, so refuse the
            // workspace-local setup and leave the file exactly as found.
            guard let dictionary = storedServers as? [String: Any] else { return nil }
            servers = dictionary
        } else {
            servers = [:]
        }
        // An existing entry is explicitly user-managed and must not be
        // overwritten or owned by this session.
        guard servers["paintade"] == nil else { return nil }
        var updatedServers = servers
        updatedServers["paintade"] = [
            "command": helper.path,
            "args": [],
            "env": [
                "PAINTADE_MCP_REQUIRE_AGENT_TOKEN": "1",
                // The marker is not a credential. It lets a later PaintADE
                // process identify only its own orphaned lease after a
                // crash, never a user-managed `paintade` entry.
                "PAINTADE_MCP_LEASE_ID": UUID().uuidString,
            ],
        ]
        root["mcpServers"] = updatedServers
        guard JSONSerialization.isValidJSONObject(root),
              let managedData = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted]) else {
            return nil
        }

        let createdAgentsDirectory = !files.fileExists(atPath: agentsDirectory.path)
        do {
            try files.createDirectory(at: agentsDirectory, withIntermediateDirectories: true)
            let recovery = RecoveryRecord(
                pid: getpid(),
                processStart: BridgeSession.processLiveness?.start,
                configurationPath: configurationURL.standardizedFileURL.path,
                managedDataBase64: managedData.base64EncodedString(),
                originalDataBase64: originalData?.base64EncodedString(),
                originalMode: originalMode,
                createdAgentsDirectory: createdAgentsDirectory
            )
            guard let recoveryData = try? JSONEncoder().encode(recovery),
                  writeAtomically(recoveryData, to: recoveryURL, mode: 0o600) else {
                throw CocoaError(.fileWriteUnknown)
            }
            // Publish the managed config only after the recovery record is
            // durable. A crash between these writes is then recoverable: the
            // next process sees the record and removes it when the config is
            // not yet equal to the managed bytes.
            guard writeAtomically(managedData, to: configurationURL, mode: 0o600) else {
                _ = restore(originalData: originalData, originalMode: originalMode,
                            configurationURL: configurationURL, createdAgentsDirectory: createdAgentsDirectory,
                            recoveryURL: recoveryURL)
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            PaintADELog.failure("MCP", "workspace configuration create failed", error: error)
            return nil
        }
        sessions[key] = Session(
            count: 1,
            configurationURL: configurationURL,
            originalData: originalData,
            originalMode: originalMode,
            managedData: managedData,
            createdAgentsDirectory: createdAgentsDirectory,
            recoveryURL: recoveryURL
        )
        return Lease(key: key)
    }

    static func release(_ lease: Lease?) {
        guard let lease else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var session = sessions[lease.key] else { return }
        session.count -= 1
        guard session.count <= 0 else {
            sessions[lease.key] = session
            return
        }
        sessions.removeValue(forKey: lease.key)
        let files = FileManager.default
        // Never overwrite a configuration changed outside this lease.
        guard (try? Data(contentsOf: session.configurationURL)) == session.managedData else {
            try? files.removeItem(at: session.recoveryURL)
            return
        }
        guard restore(originalData: session.originalData, originalMode: session.originalMode,
                      configurationURL: session.configurationURL,
                      createdAgentsDirectory: session.createdAgentsDirectory,
                      recoveryURL: session.recoveryURL) else {
            PaintADELog.event("MCP", "workspace configuration restore failed")
            return
        }
    }

    /// A user may deliberately retain a PaintADE entry after a prior setup.
    /// It is peer-MCP-capable only when it invokes this exact bundled helper.
    /// A random command string is not evidence of a peer channel, so it may
    /// never unlock an automatic peer wake-up.
    static func hasCompatiblePaintADEServer(helper: URL?, workspace: String?) -> Bool {
        guard let helper, let workspace, !workspace.isEmpty else { return false }
        let agentsDirectory = URL(fileURLWithPath: workspace, isDirectory: true)
            .appendingPathComponent(".agents", isDirectory: true)
        let config = agentsDirectory.appendingPathComponent("mcp_config.json")
        guard !isSymbolicLink(agentsDirectory),
              !isSymbolicLink(config),
              let data = try? Data(contentsOf: config),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any],
              let server = servers["paintade"] as? [String: Any],
              let command = server["command"] as? String else { return false }
        return URL(fileURLWithPath: command).standardizedFileURL == helper.standardizedFileURL
    }

    /// `Data.write(.atomic)` chooses the replacement file's mode. Explicitly
    /// restoring/verifying it prevents an existing 0600 configuration (which
    /// may contain provider environment secrets) from being widened by a
    /// short-lived PaintADE lease.
    private static func writeAtomically(_ data: Data, to url: URL, mode: Int) -> Bool {
        guard !isSymbolicLink(url) else { return false }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return false
        }
        guard chmod(url.path, mode_t(mode)) == 0,
              BridgeFilePermissions.mode(of: url) == mode else {
            return false
        }
        return true
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    /// Recovers only a record written by an earlier PaintADE process whose
    /// PID is no longer alive and whose config still equals its recorded
    /// managed bytes. Any user edit, foreign record or living process wins.
    static func recoverStaleLease(configurationURL: URL, recoveryURL: URL) -> Bool {
        let files = FileManager.default
        guard files.fileExists(atPath: recoveryURL.path) else { return true }
        guard !isSymbolicLink(recoveryURL),
              let data = try? Data(contentsOf: recoveryURL),
              let record = try? JSONDecoder().decode(RecoveryRecord.self, from: data),
              record.configurationPath == configurationURL.standardizedFileURL.path,
              let managedData = Data(base64Encoded: record.managedDataBase64) else {
            return false
        }
        guard !isSymbolicLink(configurationURL) else { return false }
        guard !processIsAlive(record.pid, expectedStart: record.processStart) else { return false }
        let originalData = record.originalDataBase64.flatMap { Data(base64Encoded: $0) }
        guard (try? Data(contentsOf: configurationURL)) == managedData else {
            try? files.removeItem(at: recoveryURL)
            let directory = configurationURL.deletingLastPathComponent()
            if record.createdAgentsDirectory,
               (try? files.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
                try? files.removeItem(at: directory)
            }
            return true
        }
        return restore(originalData: originalData, originalMode: record.originalMode,
                       configurationURL: configurationURL,
                       createdAgentsDirectory: record.createdAgentsDirectory,
                       recoveryURL: recoveryURL)
    }

    private static func restore(
        originalData: Data?, originalMode: Int?, configurationURL: URL,
        createdAgentsDirectory: Bool, recoveryURL: URL
    ) -> Bool {
        let files = FileManager.default
        if let originalData {
            guard let originalMode,
                  writeAtomically(originalData, to: configurationURL, mode: originalMode) else { return false }
            try? files.removeItem(at: recoveryURL)
            return true
        }
        if !files.fileExists(atPath: configurationURL.path) {
            try? files.removeItem(at: recoveryURL)
            let directory = configurationURL.deletingLastPathComponent()
            if createdAgentsDirectory,
               (try? files.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
                try? files.removeItem(at: directory)
            }
            return true
        }
        do {
            try files.removeItem(at: configurationURL)
            try? files.removeItem(at: recoveryURL)
            let directory = configurationURL.deletingLastPathComponent()
            if createdAgentsDirectory,
               (try? files.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
                try? files.removeItem(at: directory)
            }
            return true
        } catch {
            return false
        }
    }

    private static func processIsAlive(_ pid: Int32, expectedStart: String?) -> Bool {
        guard pid > 0 else { return false }
        if let expectedStart, !expectedStart.isEmpty {
            guard let actualStart = ProcessTreeTermination.startTime(for: pid) else {
                // Recovery must fail closed when process identity cannot be
                // proved. A missing ps result is not proof that the old owner
                // is gone.
                return true
            }
            return actualStart == expectedStart
        }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}

// MARK: - Qwen Code project MCP (`.qwen/settings.json`)

/// Qwen Code loads MCP from project-scope `.qwen/settings.json` (`mcpServers`).
/// Without this entry, Qwen has **zero** `paintade_*` tools — peer messages
/// and memory cannot work through MCP. PaintADE leases a `paintade` server
/// for the card workspace (same spirit as Gemini's `.agents` lease): never
/// clobber a user-managed paintade entry; restore on last card close.
enum QwenProjectMCPConfiguration {
    struct Lease: Equatable { fileprivate let key: String }

    private struct Session {
        var count: Int
        let configurationURL: URL
        let originalData: Data?
        let originalMode: Int?
        let managedData: Data
        let createdQwenDirectory: Bool
        let recoveryURL: URL
        let ownsConfiguration: Bool
    }

    private struct RecoveryRecord: Codable {
        let pid: Int32
        let processStart: String?
        let configurationPath: String
        let managedDataBase64: String
        let originalDataBase64: String?
        let originalMode: Int?
        let createdQwenDirectory: Bool
    }

    private static let lock = NSLock()
    private static var sessions: [String: Session] = [:]

    @discardableResult
    static func acquire(helper: URL, workspace: String?) -> Lease? {
        guard let workspace, !workspace.isEmpty else { return nil }
        let workspaceURL = URL(fileURLWithPath: workspace, isDirectory: true)
        let qwenDirectory = workspaceURL.appendingPathComponent(".qwen", isDirectory: true)
        let configurationURL = qwenDirectory.appendingPathComponent("settings.json")
        let key = configurationURL.standardizedFileURL.path
        let recoveryURL = qwenDirectory.appendingPathComponent(".paintade-mcp-lease.json")

        lock.lock()
        defer { lock.unlock() }
        if var session = sessions[key] {
            session.count += 1
            sessions[key] = session
            return Lease(key: key)
        }

        let files = FileManager.default
        guard isDirectory(workspaceURL) else { return nil }
        guard !isSymbolicLink(qwenDirectory) else { return nil }
        if files.fileExists(atPath: qwenDirectory.path) {
            guard isDirectory(qwenDirectory) else { return nil }
        }
        guard recoverStaleLease(configurationURL: configurationURL, recoveryURL: recoveryURL) else { return nil }

        let originalData: Data?
        let originalMode: Int?
        if files.fileExists(atPath: configurationURL.path) {
            guard !isSymbolicLink(configurationURL), isRegularFile(configurationURL),
                  let data = try? Data(contentsOf: configurationURL),
                  let mode = BridgeFilePermissions.mode(of: configurationURL) else { return nil }
            originalData = data
            originalMode = mode
        } else {
            originalData = nil
            originalMode = nil
        }

        var root: [String: Any] = [:]
        if let originalData {
            guard let object = try? JSONSerialization.jsonObject(with: originalData) as? [String: Any] else {
                return nil
            }
            root = object
        }
        let servers: [String: Any]
        if let storedServers = root["mcpServers"] {
            guard let dictionary = storedServers as? [String: Any] else { return nil }
            servers = dictionary
        } else {
            servers = [:]
        }
        // Existing paintade entry: only accept if it already points at our helper.
        if let existing = servers["paintade"] as? [String: Any],
           let command = existing["command"] as? String {
            let ok = URL(fileURLWithPath: command).standardizedFileURL == helper.standardizedFileURL
            if ok {
                // Already configured — treat as active lease without rewriting.
                sessions[key] = Session(
                    count: 1,
                    configurationURL: configurationURL,
                    originalData: originalData,
                    originalMode: originalMode,
                    managedData: originalData ?? Data(),
                    createdQwenDirectory: false,
                    recoveryURL: recoveryURL,
                    ownsConfiguration: false
                )
                return Lease(key: key)
            }
            // Foreign paintade entry — do not overwrite.
            return nil
        }
        if servers["paintade"] != nil { return nil }

        var updatedServers = servers
        updatedServers["paintade"] = [
            "command": helper.path,
            "args": [] as [String],
            // Skip interactive approval for card-spawned workers.
            "trust": true,
            "description": "PaintADE peer tools (send/inbox/memory)",
        ]
        root["mcpServers"] = updatedServers
        if root["$version"] == nil { root["$version"] = 4 }

        guard JSONSerialization.isValidJSONObject(root),
              let managedData = try? JSONSerialization.data(
                withJSONObject: root, options: [.sortedKeys, .prettyPrinted]
              ) else {
            return nil
        }

        let createdQwenDirectory = !files.fileExists(atPath: qwenDirectory.path)
        let managedMode = BridgeFilePermissions.fileMode
        let recovery = RecoveryRecord(
            pid: getpid(),
            processStart: BridgeSession.processLiveness?.start,
            configurationPath: configurationURL.standardizedFileURL.path,
            managedDataBase64: managedData.base64EncodedString(),
            originalDataBase64: originalData?.base64EncodedString(),
            originalMode: originalMode,
            createdQwenDirectory: createdQwenDirectory
        )
        guard let recoveryData = try? JSONEncoder().encode(recovery) else { return nil }
        do {
            try files.createDirectory(
                at: qwenDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
            if createdQwenDirectory {
                guard chmod(qwenDirectory.path, mode_t(0o700)) == 0 else {
                    throw CocoaError(.fileWriteNoPermission)
                }
            }
            guard writeAtomically(recoveryData, to: recoveryURL, mode: managedMode) else {
                throw CocoaError(.fileWriteUnknown)
            }
            guard writeAtomically(managedData, to: configurationURL, mode: managedMode) else {
                try? files.removeItem(at: recoveryURL)
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            PaintADELog.failure("MCP", "Qwen configuration write failed", error: error)
            if createdQwenDirectory,
               (try? files.contentsOfDirectory(atPath: qwenDirectory.path).isEmpty) == true {
                try? files.removeItem(at: qwenDirectory)
            }
            return nil
        }

        sessions[key] = Session(
            count: 1,
            configurationURL: configurationURL,
            originalData: originalData,
            originalMode: originalMode,
            managedData: managedData,
            createdQwenDirectory: createdQwenDirectory,
            recoveryURL: recoveryURL,
            ownsConfiguration: true
        )
        PaintADELog.event("MCP", "Qwen project lease acquired")
        return Lease(key: key)
    }

    static func release(_ lease: Lease?) {
        guard let lease else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var session = sessions[lease.key] else { return }
        session.count -= 1
        guard session.count <= 0 else {
            sessions[lease.key] = session
            return
        }
        sessions.removeValue(forKey: lease.key)
        let files = FileManager.default
        guard session.ownsConfiguration else { return }
        // If the user edited settings after us, leave their file alone.
        guard (try? Data(contentsOf: session.configurationURL)) == session.managedData else {
            try? files.removeItem(at: session.recoveryURL)
            return
        }
        if let original = session.originalData {
            guard let originalMode = session.originalMode,
                  writeAtomically(original, to: session.configurationURL, mode: originalMode) else {
                NSLog("[MCP] could not restore Qwen project MCP settings")
                return
            }
            try? files.removeItem(at: session.recoveryURL)
        } else {
            guard !isSymbolicLink(session.configurationURL), isRegularFile(session.configurationURL) else {
                NSLog("[MCP] refusing to remove non-regular Qwen settings")
                return
            }
            do {
                try files.removeItem(at: session.configurationURL)
                try files.removeItem(at: session.recoveryURL)
            } catch {
                PaintADELog.failure("MCP", "Qwen configuration removal failed", error: error)
                return
            }
            let dir = session.configurationURL.deletingLastPathComponent()
            if session.createdQwenDirectory,
               (try? files.contentsOfDirectory(atPath: dir.path).isEmpty) == true {
                do { try files.removeItem(at: dir) }
                catch { PaintADELog.failure("MCP", "Qwen directory cleanup failed", error: error) }
            }
        }
    }

    static func hasCompatiblePaintADEServer(helper: URL?, workspace: String?) -> Bool {
        guard let helper, let workspace, !workspace.isEmpty else { return false }
        let workspaceURL = URL(fileURLWithPath: workspace, isDirectory: true)
        let qwenDirectory = workspaceURL.appendingPathComponent(".qwen", isDirectory: true)
        let config = qwenDirectory.appendingPathComponent("settings.json")
        guard isDirectory(workspaceURL),
              !isSymbolicLink(qwenDirectory),
              isDirectory(qwenDirectory),
              !isSymbolicLink(config),
              isRegularFile(config),
              let data = try? Data(contentsOf: config),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any],
              let server = servers["paintade"] as? [String: Any],
              let command = server["command"] as? String else { return false }
        return URL(fileURLWithPath: command).standardizedFileURL == helper.standardizedFileURL
    }

    /// Recovery is intentionally conservative: only the exact bytes written
    /// by PaintADE are restored, only after the recorded process is gone, and
    /// any user edit wins over the lease record.
    static func recoverStaleLease(configurationURL: URL, recoveryURL: URL) -> Bool {
        let files = FileManager.default
        guard files.fileExists(atPath: recoveryURL.path) else { return true }
        let qwenDirectory = configurationURL.deletingLastPathComponent()
        guard !isSymbolicLink(qwenDirectory), isDirectory(qwenDirectory),
              !isSymbolicLink(recoveryURL), isRegularFile(recoveryURL),
              let data = try? Data(contentsOf: recoveryURL),
              let record = try? JSONDecoder().decode(RecoveryRecord.self, from: data),
              record.configurationPath == configurationURL.standardizedFileURL.path,
              let managedData = Data(base64Encoded: record.managedDataBase64) else {
            return false
        }
        guard !isSymbolicLink(configurationURL) else { return false }
        guard !processIsAlive(record.pid, expectedStart: record.processStart) else { return false }
        let originalData = record.originalDataBase64.flatMap { Data(base64Encoded: $0) }
        guard (try? Data(contentsOf: configurationURL)) == managedData else {
            try? files.removeItem(at: recoveryURL)
            if record.createdQwenDirectory,
               (try? files.contentsOfDirectory(atPath: qwenDirectory.path).isEmpty) == true {
                try? files.removeItem(at: qwenDirectory)
            }
            return true
        }
        return restore(
            originalData: originalData,
            originalMode: record.originalMode,
            configurationURL: configurationURL,
            createdQwenDirectory: record.createdQwenDirectory,
            recoveryURL: recoveryURL
        )
    }

    private static func restore(
        originalData: Data?, originalMode: Int?, configurationURL: URL,
        createdQwenDirectory: Bool, recoveryURL: URL
    ) -> Bool {
        let files = FileManager.default
        if let originalData {
            guard let originalMode,
                  writeAtomically(originalData, to: configurationURL, mode: originalMode) else {
                return false
            }
            try? files.removeItem(at: recoveryURL)
            return true
        }
        if !files.fileExists(atPath: configurationURL.path) {
            try? files.removeItem(at: recoveryURL)
            let directory = configurationURL.deletingLastPathComponent()
            if createdQwenDirectory,
               (try? files.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
                try? files.removeItem(at: directory)
            }
            return true
        }
        guard !isSymbolicLink(configurationURL), isRegularFile(configurationURL) else { return false }
        do {
            try files.removeItem(at: configurationURL)
            try files.removeItem(at: recoveryURL)
            let directory = configurationURL.deletingLastPathComponent()
            if createdQwenDirectory,
               (try? files.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
                try? files.removeItem(at: directory)
            }
            return true
        } catch {
            return false
        }
    }

    private static func writeAtomically(_ data: Data, to url: URL, mode: Int) -> Bool {
        let directory = url.deletingLastPathComponent()
        guard !isSymbolicLink(directory), isDirectory(directory), !isSymbolicLink(url) else { return false }
        let temporary = url.appendingPathExtension("paintade-tmp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try data.write(to: temporary, options: .atomic)
        } catch {
            return false
        }
        guard chmod(temporary.path, mode_t(mode)) == 0,
              BridgeFilePermissions.mode(of: temporary) == mode,
              !isSymbolicLink(url) else { return false }
        let renamed = temporary.withUnsafeFileSystemRepresentation { source in
            guard let source else { return false }
            return url.withUnsafeFileSystemRepresentation { destination in
                guard let destination else { return false }
                return rename(source, destination) == 0
            }
        }
        return renamed
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeRegular
    }

    private static func isDirectory(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else { return false }
        return type == .typeDirectory
    }

    private static func processIsAlive(_ pid: Int32, expectedStart: String?) -> Bool {
        guard pid > 0 else { return false }
        if let expectedStart, !expectedStart.isEmpty {
            guard let actualStart = ProcessTreeTermination.startTime(for: pid) else {
                // Without a process-start identity, do not risk restoring a
                // live owner's configuration based on a missing ps result.
                return true
            }
            return actualStart == expectedStart
        }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}
