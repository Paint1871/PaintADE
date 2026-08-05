import Foundation

/// All persistent PaintADE-owned data lives below this root.  The normal
/// application path remains `~/Library/Application Support/PaintADE`.
///
/// `PAINTADE_APP_SUPPORT_DIR` is an explicit opt-in for isolated integration
/// runs.  It deliberately changes *only* PaintADE-owned storage; it never
/// redirects provider credentials or edits a provider configuration.  This
/// lets a second bundle prove a real MCP run without touching the user's
/// layout, bridge session, audit log, or config.
enum PaintADEPaths {
    private static let environmentKey = "PAINTADE_APP_SUPPORT_DIR"

    static var root: URL {
        resolvedRoot(environment: ProcessInfo.processInfo.environment)
    }

    static func resolvedRoot(environment: [String: String]) -> URL {
        if let raw = environment[environmentKey],
           !raw.isEmpty,
           raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("PaintADE", isDirectory: true)
    }

    static var bridgeDirectory: URL {
        root.appendingPathComponent("bridge", isDirectory: true)
    }

    static var backgroundsDirectory: URL {
        root.appendingPathComponent("backgrounds", isDirectory: true)
    }

    static var mcpDirectory: URL {
        root.appendingPathComponent("mcp", isDirectory: true)
    }

    /// Lightweight board orchestration sessions (`boards/<session-id>/`).
    static var boardsDirectory: URL {
        root.appendingPathComponent("boards", isDirectory: true)
    }

    static var imageArtifactsDirectory: URL {
        root.appendingPathComponent("image-artifacts", isDirectory: true)
    }
}
