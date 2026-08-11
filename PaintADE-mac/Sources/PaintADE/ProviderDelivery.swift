import Foundation

/// Provider-specific setup shared by the native cards and the peer bridge.
/// The provider matrix only answers how PaintADE MCP is made available; it
/// does not create claims, runs, assignments, or orchestration state.
enum ProviderDelivery {
    /// `native-mcp` means the provider's own MCP discovery path points at the
    /// bundled helper for this card.  Every provider still has the explicit
    /// `paintade` CLI bridge as a fallback when that native path is absent.
    enum Capability: String, CaseIterable, Equatable {
        case nativeMCP = "native-mcp"
        case cliFallback = "cli-fallback"
        case unavailable
    }

    /// Providers with a verified, session-local MCP setup. Qwen owns a
    /// workspace lease just like Gemini; it is not a Board-only exception.
    static let mcpProviderIDs = ["claude", "codex", "gemini", "opencode", "qwen"]

    static func supportsPeerMCP(_ providerID: String) -> Bool {
        mcpProviderIDs.contains(providerID)
    }

    /// Resolve the capability visible to bridge, spawn and UI consumers. The
    /// pure arguments make the matrix testable without a bundled app or a
    /// provider login.
    static func capability(
        providerID: String,
        workspace: String?,
        helperAvailable: Bool,
        cliFallbackAvailable: Bool,
        nativeConfigured: Bool? = nil
    ) -> Capability {
        guard helperAvailable || cliFallbackAvailable else { return .unavailable }
        guard helperAvailable else { return .cliFallback }

        switch providerID {
        case "claude", "codex":
            return .nativeMCP
        case "gemini", "qwen":
            // A workspace path alone is not evidence that the provider will
            // discover PaintADE. Gemini/Qwen become native only after a
            // compatible project config is observed (or a lease has just
            // published one); otherwise the explicit CLI bridge remains the
            // honest capability.
            guard workspace?.isEmpty == false, nativeConfigured == true else {
                return cliFallbackAvailable ? .cliFallback : .unavailable
            }
            return .nativeMCP
        case "opencode":
            // OpenCode is user-configured and PaintADE never writes that
            // global file. An omitted probe must therefore be treated as
            // unverified, not as proof of native MCP availability.
            guard nativeConfigured == true else {
                return cliFallbackAvailable ? .cliFallback : .unavailable
            }
            return .nativeMCP
        default:
            return cliFallbackAvailable ? .cliFallback : .unavailable
        }
    }

    static func capability(providerID: String, workspace: String? = nil) -> Capability {
        let nativeConfigured: Bool? = ["gemini", "qwen", "opencode"].contains(providerID)
            ? isMCPConfigured(providerID: providerID, workspace: workspace)
            : nil
        return capability(
            providerID: providerID,
            workspace: workspace,
            helperAvailable: PaintADEMCPSession.helperURL() != nil,
            cliFallbackAvailable: PaintADETooling.helperDirectory != nil,
            nativeConfigured: nativeConfigured
        )
    }

    /// Short, user-facing guidance for the capability shown on a provider
    /// card. Native MCP needs no warning; fallback/unavailable states need a
    /// concrete next step, especially for OpenCode's structured-server check.
    static func capabilityGuidance(providerID: String, capability: Capability) -> String? {
        switch capability {
        case .nativeMCP:
            return nil
        case .cliFallback:
            if providerID == "opencode" {
                return "CLI fallback is active. OpenCode needs a structured PaintADE MCP server for native-mcp."
            }
            return "CLI fallback is active. Native MCP is not configured for this card."
        case .unavailable:
            if providerID == "opencode" {
                return "Peer channel unavailable. OpenCode needs a structured PaintADE MCP server and a working CLI fallback."
            }
            return "Peer channel unavailable. Configure the provider CLI or PaintADE MCP helper."
        }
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
        case "qwen":
            return QwenProjectMCPConfiguration.hasCompatiblePaintADEServer(helper: helper, workspace: workspace)
        default:
            return false
        }
    }

    /// Build the provider's session-local launch command. No peer message
    /// body or role prompt is embedded in the provider command.
    static func launchCommand(base: String?, providerID: String) -> String? {
        PaintADEMCPSession.command(base: base, providerID: providerID)
    }

    /// Replace the bootstrap shell with the provider once the shell has
    /// handed off the PTY. Keeping the provider as the PTY root means an
    /// unexpected provider exit reaches LocalProcessTerminalView's
    /// termination delegate instead of leaving a live shell behind that can
    /// look like a healthy agent card.
    static func commandForPTY(_ command: String?) -> String? {
        guard let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return command
        }
        return "exec \(command)"
    }
}
