import Foundation

/// Provider-specific setup shared by the native cards and the peer bridge.
/// The provider matrix only answers how PaintADE MCP is made available; it
/// does not create claims, runs, assignments, or orchestration state.
enum ProviderDelivery {
    static let mcpProviderIDs = ["claude", "codex", "gemini", "opencode"]

    static func supportsPeerMCP(_ providerID: String) -> Bool {
        mcpProviderIDs.contains(providerID)
    }

    /// Checks whether a card can prepare its session-local MCP connection.
    /// Gemini may still acquire a workspace lease when a workspace exists.
    static func isMCPConfigured(providerID: String, workspace: String? = nil) -> Bool {
        guard let helper = PaintADEMCPSession.helperURL() else { return false }
        switch providerID {
        case "claude", "codex":
            return true
        case "opencode":
            return OpenCodeMCPConfiguration.hasCompatiblePaintADEServer(helper: helper)
        case "gemini":
            return WorkspaceMCPConfiguration.hasCompatiblePaintADEServer(helper: helper, workspace: workspace)
                || workspace != nil
        default:
            return false
        }
    }

    /// Build the provider's session-local launch command. No peer message
    /// body or role prompt is embedded in the provider command.
    static func launchCommand(base: String?, providerID: String) -> String? {
        PaintADEMCPSession.command(base: base, providerID: providerID)
    }
}
