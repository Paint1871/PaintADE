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
            return "\(base) -c \(shellQuote(serverCommand)) -c \(shellQuote(serverArgs))"
        default:
            // Other installed CLIs do not expose a verified per-session MCP
            // switch.  They keep the explicit bridge fallback until their
            // native, session-local configuration is implemented.
            return base
        }
    }

    private static func configurationFile(for helper: URL) -> URL? {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/PaintADE/mcp", isDirectory: true)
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
        let managedData: Data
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
            guard let object = try? JSONSerialization.jsonObject(with: originalData),
                  let dictionary = object as? [String: Any] else { return nil }
            root = dictionary
        }
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        // An existing entry is explicitly user-managed and must not be
        // overwritten or claimed by this session.
        guard servers["paintade"] == nil else { return nil }
        servers["paintade"] = [
            "command": helper.path,
            "args": [],
            "env": ["PAINTADE_MCP_REQUIRE_AGENT_TOKEN": "1"],
        ]
        root["mcpServers"] = servers
        guard JSONSerialization.isValidJSONObject(root),
              let managedData = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted]) else {
            return nil
        }

        let createdAgentsDirectory = !files.fileExists(atPath: agentsDirectory.path)
        do {
            try files.createDirectory(at: agentsDirectory, withIntermediateDirectories: true)
            try managedData.write(to: configurationURL, options: .atomic)
        } catch {
            NSLog("[MCP] could not create workspace-local Gemini configuration: \(error.localizedDescription)")
            return nil
        }
        sessions[key] = Session(
            count: 1,
            configurationURL: configurationURL,
            originalData: originalData,
            managedData: managedData,
            createdAgentsDirectory: createdAgentsDirectory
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
        guard (try? Data(contentsOf: session.configurationURL)) == session.managedData else { return }
        do {
            if let originalData = session.originalData {
                try originalData.write(to: session.configurationURL, options: .atomic)
            } else {
                try files.removeItem(at: session.configurationURL)
                let directory = session.configurationURL.deletingLastPathComponent()
                if session.createdAgentsDirectory,
                   (try? files.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
                    try? files.removeItem(at: directory)
                }
            }
        } catch {
            NSLog("[MCP] could not restore workspace configuration: \(error.localizedDescription)")
        }
    }
}
