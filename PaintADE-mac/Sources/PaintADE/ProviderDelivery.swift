import Foundation

/// How a provider receives its *first* content-free inbox nudge.
enum ProviderInitialWakeup: Equatable {
    /// Static flag on the first CLI invocation (`--prompt`, `--prompt-interactive`).
    case launchFlag(String)
    /// Nudge via the shared PTY gate after an interactive prompt appears.
    case ptyAfterReady
    /// Not orchestrable — must never queue delivery.
    case unsupported
}

/// How a provider is nudged for *later* tasks (assign / retry) on a live card.
enum ProviderSubsequentWakeup: Equatable {
    /// OpenCode local TUI HTTP API (health + MCP connected + append/submit).
    case openCodeControl
    /// Shared automatic PTY path (one permit per observed prompt).
    case pty
    case unsupported
}

/// Product matrix entry. Core orchestration never branches on provider IDs
/// outside this type — adapters own the CLI-specific glue.
struct ProviderDeliveryProfile: Equatable {
    let providerID: String
    /// May appear in MCP `spawn_worker` and receive structured inbox tasks.
    let isOrchestrable: Bool
    let initialWakeup: ProviderInitialWakeup
    let subsequentWakeup: ProviderSubsequentWakeup
    /// Human-facing reason when `isReady` is false (German, short).
    let unavailableReason: String
}

/// Single façade for structured task delivery.
///
/// Core path (identical for every orchestrable provider):
///   assign → MCP inbox → `next_task` → work → `report`/`block`
///
/// Adapters only answer: can we attach MCP, how do we launch, how do we nudge.
/// Proving one provider never claims another — each adapter still needs its
/// own live E2E — but AppDelegate/WindowManager no longer grow per-CLI ifs.
enum ProviderDelivery {
    /// Exact set advertised by the MCP helper's `paintade_spawn_worker` enum.
    static let orchestrableProviderIDs: [String] = ["claude", "codex", "gemini", "opencode"]

    static func profile(for providerID: String) -> ProviderDeliveryProfile {
        switch providerID {
        case "claude":
            return ProviderDeliveryProfile(
                providerID: "claude",
                isOrchestrable: true,
                initialWakeup: .ptyAfterReady,
                subsequentWakeup: .pty,
                unavailableReason: "Claude hat keinen verifizierten PaintADE-MCP-Kanal (Helper fehlt)."
            )
        case "codex":
            return ProviderDeliveryProfile(
                providerID: "codex",
                isOrchestrable: true,
                initialWakeup: .ptyAfterReady,
                subsequentWakeup: .pty,
                unavailableReason: "Codex hat keinen verifizierten PaintADE-MCP-Kanal (Helper fehlt)."
            )
        case "opencode":
            return ProviderDeliveryProfile(
                providerID: "opencode",
                isOrchestrable: true,
                initialWakeup: .launchFlag("--prompt"),
                subsequentWakeup: .openCodeControl,
                unavailableReason: "OpenCode listet den gebündelten paintade-mcp-Helper nicht in der User-Config."
            )
        case "gemini":
            return ProviderDeliveryProfile(
                providerID: "gemini",
                isOrchestrable: true,
                initialWakeup: .launchFlag("--prompt-interactive"),
                subsequentWakeup: .pty,
                unavailableReason: "Gemini braucht eine Workspace-MCP-Lease (oder kompatible User-Config) für PaintADE."
            )
        default:
            return ProviderDeliveryProfile(
                providerID: providerID,
                isOrchestrable: false,
                initialWakeup: .unsupported,
                subsequentWakeup: .unsupported,
                unavailableReason: "Dieser Provider ist nicht orchestrierbar (kein verifizierter PaintADE-MCP-Kanal)."
            )
        }
    }

    static func isOrchestrable(_ providerID: String) -> Bool {
        profile(for: providerID).isOrchestrable
    }

    /// Pre-card check used by the bridge before inventing a task id.
    /// Gemini's lease needs a workspace and is finished when the card
    /// prepares; here we only refuse providers that can never deliver.
    static func canCreateTaskPreflight(providerID: String) -> Bool {
        let p = profile(for: providerID)
        guard p.isOrchestrable else { return false }
        guard PaintADEMCPSession.helperURL() != nil else { return false }
        switch providerID {
        case "claude", "codex":
            return true
        case "opencode":
            return OpenCodeMCPConfiguration.hasCompatiblePaintADEServer(helper: PaintADEMCPSession.helperURL())
        case "gemini":
            // Workspace lease is acquired on the card. Preflight only checks
            // the helper exists; card prepare remains the hard gate.
            return true
        default:
            return false
        }
    }

    /// Live channel check for an open card (or a card about to show).
    /// Gemini may create/reuse a workspace lease as a side effect via the
    /// controller's prepare path — callers should use
    /// `AgentWindowController.canReceiveMCPTaskDelivery()`.
    static func isChannelConfigured(providerID: String, workspace: String?) -> Bool {
        guard isOrchestrable(providerID) else { return false }
        guard let helper = PaintADEMCPSession.helperURL() else { return false }
        switch providerID {
        case "claude", "codex":
            return true
        case "opencode":
            return OpenCodeMCPConfiguration.hasCompatiblePaintADEServer(helper: helper)
        case "gemini":
            return WorkspaceMCPConfiguration.hasCompatiblePaintADEServer(helper: helper, workspace: workspace)
                || workspace != nil // lease may still be acquirable
        default:
            return false
        }
    }

    /// Session-local MCP injection. Never writes user global configs except
    /// Gemini's scoped workspace lease (handled separately on the card).
    static func injectMCP(base: String?, providerID: String) -> String? {
        PaintADEMCPSession.command(base: base, providerID: providerID)
    }

    /// Build the full first CLI line: MCP inject + control endpoint + optional
    /// content-free launch wakeup. Task text never appears here.
    static func launchCommand(
        base: String?,
        providerID: String,
        initialMCPWakeup: Bool = false,
        openCodeControl: OpenCodeTUIControl? = nil
    ) -> String? {
        guard let base, !base.isEmpty else { return nil }
        let withMCP = injectMCP(base: base, providerID: providerID) ?? base
        var line = withMCP
        if providerID == "opencode", let openCodeControl {
            line = "\(line) \(openCodeControl.launchArguments)"
        }
        guard initialMCPWakeup else { return line }
        let profile = profile(for: providerID)
        guard case .launchFlag(let flag) = profile.initialWakeup else { return line }
        let prompt = PaintADEMCPSession.shellQuote(MCPTaskWakeup.prompt)
        return "\(line) \(flag) \(prompt)"
    }

    /// Whether the first task is carried only by the launch flag (no extra PTY
    /// nudge on queue). OpenCode and Gemini use this to avoid racing first paint.
    static func suppressesInitialPTYNudge(providerID: String) -> Bool {
        if case .launchFlag = profile(for: providerID).initialWakeup { return true }
        return false
    }

    static func usesOpenCodeControlWakeup(providerID: String) -> Bool {
        profile(for: providerID).subsequentWakeup == .openCodeControl
    }

    /// Shared unavailable copy for bridge/UI.
    static func unavailableMessage(providerID: String, label: String) -> String {
        let reason = profile(for: providerID).unavailableReason
        if reason.contains(label) { return reason }
        return "\(label): \(reason)"
    }
}
