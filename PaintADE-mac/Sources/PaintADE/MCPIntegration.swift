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
