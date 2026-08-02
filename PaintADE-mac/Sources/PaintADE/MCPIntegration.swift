import Foundation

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

    /// Back-compat entry for call sites and tests. Prefer `ProviderDelivery`
    /// for new code — this only answers "channel configured without a card".
    /// Gemini needs a workspace lease and is therefore false here; card-level
    /// `canReceiveMCPTaskDelivery` remains the hard gate for Gemini.
    static func supportsTaskDelivery(providerID: String) -> Bool {
        ProviderDelivery.canCreateTaskPreflight(providerID: providerID)
            && providerID != "gemini"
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
            chmod(file.path, 0o600)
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
/// prevents us from claiming MCP worker delivery when the configured helper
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
                  let data = try? Data(contentsOf: candidate),
                  let text = String(data: data, encoding: .utf8) else { continue }
            // JSONC comments make a strict JSON decode inappropriate here;
            // require both the server key and the exact current helper path.
            if text.contains("\"paintade\"") && text.contains(helper.path) { return true }
        }
        return false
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
        // overwritten or claimed by this session.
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
            guard writeAtomically(managedData, to: configurationURL, mode: 0o600) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let recovery = RecoveryRecord(
                pid: getpid(),
                configurationPath: configurationURL.standardizedFileURL.path,
                managedDataBase64: managedData.base64EncodedString(),
                originalDataBase64: originalData?.base64EncodedString(),
                originalMode: originalMode,
                createdAgentsDirectory: createdAgentsDirectory
            )
            guard let recoveryData = try? JSONEncoder().encode(recovery),
                  writeAtomically(recoveryData, to: recoveryURL, mode: 0o600) else {
                // Publishing a managed config without a recovery record would
                // make a crash leave it behind. Best-effort rollback now.
                _ = restore(originalData: originalData, originalMode: originalMode,
                            configurationURL: configurationURL, createdAgentsDirectory: createdAgentsDirectory,
                            recoveryURL: recoveryURL)
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            NSLog("[MCP] could not create workspace-local Gemini configuration: \(error.localizedDescription)")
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
            NSLog("[MCP] could not restore workspace configuration")
            return
        }
    }

    /// A user may deliberately retain a PaintADE entry after a prior setup.
    /// It is task-capable only when it invokes this exact bundled helper. A
    /// random command string is not evidence of a receipt channel, so it may
    /// never unlock an automatic worker briefing.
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

    /// Reclaims only a record written by an earlier PaintADE process whose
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
        guard !processIsAlive(record.pid) else { return false }
        let originalData = record.originalDataBase64.flatMap { Data(base64Encoded: $0) }
        guard (try? Data(contentsOf: configurationURL)) == managedData else {
            try? files.removeItem(at: recoveryURL)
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

    private static func processIsAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}

// MARK: - Qwen Code project MCP (`.qwen/settings.json`)

/// Qwen Code loads MCP from project-scope `.qwen/settings.json` (`mcpServers`).
/// Without this entry, Rocky has **zero** `paintade_*` tools — board result
/// and collect cannot work through MCP. PaintADE leases a `paintade` server
/// for the card workspace (same spirit as Gemini's `.agents` lease): never
/// clobber a user-managed paintade entry; restore on last card close.
enum QwenProjectMCPConfiguration {
    struct Lease: Equatable { fileprivate let key: String }

    private struct Session {
        var count: Int
        let configurationURL: URL
        let originalData: Data?
        let managedData: Data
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

        lock.lock()
        defer { lock.unlock() }
        if var session = sessions[key] {
            session.count += 1
            sessions[key] = session
            return Lease(key: key)
        }

        let files = FileManager.default
        let originalData: Data?
        if files.fileExists(atPath: configurationURL.path) {
            guard let data = try? Data(contentsOf: configurationURL) else { return nil }
            originalData = data
        } else {
            originalData = nil
        }

        var root: [String: Any] = [:]
        if let originalData {
            guard let object = try? JSONSerialization.jsonObject(with: originalData) as? [String: Any] else {
                return nil
            }
            root = object
        }
        var servers = (root["mcpServers"] as? [String: Any]) ?? [:]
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
                    managedData: originalData ?? Data(),
                    createdQwenDirectory: false
                )
                return Lease(key: key)
            }
            // Foreign paintade entry — do not overwrite.
            return nil
        }

        servers["paintade"] = [
            "command": helper.path,
            "args": [] as [String],
            // Skip interactive approval for card-spawned workers.
            "trust": true,
            "description": "PaintADE board tools (spawn/assign/result/collect)",
        ]
        root["mcpServers"] = servers
        if root["$version"] == nil { root["$version"] = 4 }

        guard JSONSerialization.isValidJSONObject(root),
              let managedData = try? JSONSerialization.data(
                withJSONObject: root, options: [.sortedKeys, .prettyPrinted]
              ) else {
            return nil
        }

        let createdQwenDirectory = !files.fileExists(atPath: qwenDirectory.path)
        do {
            try files.createDirectory(at: qwenDirectory, withIntermediateDirectories: true)
            try managedData.write(to: configurationURL, options: .atomic)
            chmod(configurationURL.path, 0o600)
        } catch {
            NSLog("[MCP] could not write Qwen project MCP settings: \(error.localizedDescription)")
            return nil
        }

        sessions[key] = Session(
            count: 1,
            configurationURL: configurationURL,
            originalData: originalData,
            managedData: managedData,
            createdQwenDirectory: createdQwenDirectory
        )
        NSLog("[MCP] Qwen project paintade MCP leased at \(configurationURL.path)")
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
        // If the user edited settings after us, leave their file alone.
        guard (try? Data(contentsOf: session.configurationURL)) == session.managedData else {
            return
        }
        if let original = session.originalData {
            try? original.write(to: session.configurationURL, options: .atomic)
            chmod(session.configurationURL.path, 0o600)
        } else {
            try? files.removeItem(at: session.configurationURL)
            let dir = session.configurationURL.deletingLastPathComponent()
            if session.createdQwenDirectory,
               (try? files.contentsOfDirectory(atPath: dir.path).isEmpty) == true {
                try? files.removeItem(at: dir)
            }
        }
    }

    static func hasCompatiblePaintADEServer(helper: URL?, workspace: String?) -> Bool {
        guard let helper, let workspace, !workspace.isEmpty else { return false }
        let config = URL(fileURLWithPath: workspace, isDirectory: true)
            .appendingPathComponent(".qwen/settings.json")
        guard let data = try? Data(contentsOf: config),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any],
              let server = servers["paintade"] as? [String: Any],
              let command = server["command"] as? String else { return false }
        return URL(fileURLWithPath: command).standardizedFileURL == helper.standardizedFileURL
    }
}
