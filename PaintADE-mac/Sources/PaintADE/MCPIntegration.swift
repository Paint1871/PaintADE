import Foundation

/// Installs PaintADE's *local* MCP helper into Gemini's existing MCP config.
/// The helper still requires a per-card agent token, so the registration is
/// discoverable to Gemini without granting a standalone Gemini process any
/// access to the user's PaintADE bridge capability.
enum GeminiMCPIntegration {
    private static let serverName = "paintade"

    enum Outcome: Equatable {
        case installed
        case alreadyInstalled
        case unavailable(String)
        case preservedConflict
    }

    static func installIfPossible() -> Outcome {
        guard let helper = bundledHelperURL() else {
            return .unavailable("helper-missing")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let directory = home.appendingPathComponent(".gemini", isDirectory: true)
        let configURL = directory.appendingPathComponent("config/mcp_config.json")

        do {
            try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return .unavailable("directory")
        }

        var root: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: configURL.path) {
            guard let data = try? Data(contentsOf: configURL),
                  let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                // Never replace a user-owned malformed configuration file.
                return .unavailable("invalid-config")
            }
            root = decoded
        }

        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        let desired: [String: Any] = [
            "command": helper.path,
            "args": [],
            "env": ["PAINTADE_MCP_REQUIRE_AGENT_TOKEN": "1"],
        ]
        if let existing = servers[serverName] as? [String: Any] {
            // A config created by this app is safe to update when the bundle
            // moves or is rebuilt. A manually assigned `paintade` server is
            // left untouched instead of silently hijacking user config.
            let existingEnv = existing["env"] as? [String: Any]
            guard existingEnv?["PAINTADE_MCP_REQUIRE_AGENT_TOKEN"] as? String == "1" else {
                return .preservedConflict
            }
            if (existing["command"] as? String) == helper.path {
                return .alreadyInstalled
            }
        }
        servers[serverName] = desired
        root["mcpServers"] = servers
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return .unavailable("encode")
        }
        guard writeAtomically(data, to: configURL) else { return .unavailable("write") }
        return .installed
    }

    private static func bundledHelperURL() -> URL? {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("paintade-mcp")
        if let bundled, FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        // Useful for `swift run` without making a persistent config entry
        // point at a source file that is not actually built.
        return nil
    }

    private static func writeAtomically(_ data: Data, to destination: URL) -> Bool {
        // A random sibling and withoutOverwriting avoid treating a planted
        // predictable temp file as valid configuration. `rename` atomically
        // replaces a final symlink rather than following it.
        let temporary = destination.appendingPathExtension("tmp-\(UUID().uuidString)")
        do {
            try data.write(to: temporary, options: .withoutOverwriting)
            chmod(temporary.path, 0o600)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
        let renamed = temporary.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in
                guard let source, let target else { return false }
                return rename(source, target) == 0
            }
        }
        if renamed {
            chmod(destination.path, 0o600)
            return true
        }
        try? FileManager.default.removeItem(at: temporary)
        return false
    }
}
