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

/// How far preflight may honestly claim a structured MCP path.
///
/// This is **not** worker readiness. Worker MCP is proven only by a verified
/// `next_task` claim on a live card (`AgentLaunchState.ready` after claim).
enum ProviderMCPChannelTier: String, Equatable {
    /// Not orchestrable, or no inject/config path is preparable.
    case unavailable
    /// Session inject / user config / workspace path is ready enough to
    /// **lay an inbox row**. Does not prove the provider's MCP tools work.
    case injectReady
}

/// Pure channel assessment — SelfTest injects filesystem facts so tiers stay
/// deterministic without AppKit or a real provider process.
///
/// **Not** a delivery state. `capabilityTag` describes inject readiness only;
/// `deliveryProof` for laid/claimed rows is set by bridge handlers after a
/// real task fact exists (`proofInboxPendingPull` / `proofWorkerClaimed`).
struct ProviderChannelAssessment: Equatable {
    let providerID: String
    let tier: ProviderMCPChannelTier
    /// May invent a task id / spawn with initial work.
    var mayCreateInboxTask: Bool { tier == .injectReady }
    /// Machine-stable capability tag (`inject_ready` | `unavailable`). Never
    /// `inbox_pending_pull` or `worker_claimed` — those require task facts.
    let capabilityTag: String
    /// Short German reason (no period; callers append context).
    let shortReason: String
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

    /// Capability tags (preflight only — no task row required).
    static let capabilityInjectReady = "inject_ready"
    static let capabilityUnavailable = "unavailable"
    /// Bridge `deliveryProof` after an inbox row exists but the worker has
    /// not pulled yet. Distinct from capability tags and from live MCP.
    static let proofInboxPendingPull = "inbox_pending_pull"
    /// Set only after a verified `next_task` claim (worker receipt).
    static let proofWorkerClaimed = "worker_claimed"

    static func profile(for providerID: String) -> ProviderDeliveryProfile {
        switch providerID {
        case "claude":
            return ProviderDeliveryProfile(
                providerID: "claude",
                isOrchestrable: true,
                initialWakeup: .ptyAfterReady,
                subsequentWakeup: .pty,
                unavailableReason: "Claude: PaintADE-Helper fehlt — Session-MCP kann nicht injiziert werden."
            )
        case "codex":
            return ProviderDeliveryProfile(
                providerID: "codex",
                isOrchestrable: true,
                initialWakeup: .ptyAfterReady,
                subsequentWakeup: .pty,
                unavailableReason: "Codex: PaintADE-Helper fehlt — Session-MCP kann nicht injiziert werden."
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
                unavailableReason: "Dieser Provider ist nicht orchestrierbar (kein PaintADE-MCP-Inject-Pfad)."
            )
        }
    }

    static func isOrchestrable(_ providerID: String) -> Bool {
        profile(for: providerID).isOrchestrable
    }

    /// Pure assessment from known facts. Production code gathers FS facts and
    /// calls this; SelfTest pins the matrix without a real helper binary.
    static func assess(
        providerID: String,
        helperPresent: Bool,
        openCodeConfigCompatible: Bool = false,
        geminiWorkspacePresent: Bool = false
    ) -> ProviderChannelAssessment {
        let p = profile(for: providerID)
        guard p.isOrchestrable else {
            return ProviderChannelAssessment(
                providerID: providerID,
                tier: .unavailable,
                capabilityTag: capabilityUnavailable,
                shortReason: p.unavailableReason
            )
        }
        guard helperPresent else {
            return ProviderChannelAssessment(
                providerID: providerID,
                tier: .unavailable,
                capabilityTag: capabilityUnavailable,
                shortReason: p.unavailableReason
            )
        }
        switch providerID {
        case "claude", "codex":
            // Helper present ⇒ session inject flags/config can be composed.
            // That is inject-ready only — not worker MCP proof.
            return ProviderChannelAssessment(
                providerID: providerID,
                tier: .injectReady,
                capabilityTag: capabilityInjectReady,
                shortReason: "Session-MCP injizierbar (Helper vorhanden); Worker-Pull unbewiesen"
            )
        case "opencode":
            if openCodeConfigCompatible {
                return ProviderChannelAssessment(
                    providerID: providerID,
                    tier: .injectReady,
                    capabilityTag: capabilityInjectReady,
                    shortReason: "OpenCode-User-Config listet PaintADE-Helper; Worker-Pull unbewiesen"
                )
            }
            return ProviderChannelAssessment(
                providerID: providerID,
                tier: .unavailable,
                capabilityTag: capabilityUnavailable,
                shortReason: p.unavailableReason
            )
        case "gemini":
            // Preflight allows spawn setup when a workspace path exists so the
            // card can take a lease; card prepare is still the hard gate.
            if geminiWorkspacePresent {
                return ProviderChannelAssessment(
                    providerID: providerID,
                    tier: .injectReady,
                    capabilityTag: capabilityInjectReady,
                    shortReason: "Gemini-Workspace kann MCP-Lease erhalten; Worker-Pull unbewiesen"
                )
            }
            // Helper alone: still allow preflight task creation (legacy spawn
            // path prepares lease on the card with current workspace).
            return ProviderChannelAssessment(
                providerID: providerID,
                tier: .injectReady,
                capabilityTag: capabilityInjectReady,
                shortReason: "Gemini: Helper vorhanden; Workspace-Lease und Worker-Pull unbewiesen"
            )
        default:
            return ProviderChannelAssessment(
                providerID: providerID,
                tier: .unavailable,
                capabilityTag: capabilityUnavailable,
                shortReason: p.unavailableReason
            )
        }
    }

    /// Live preflight from real helper / OpenCode config facts.
    static func assessLive(providerID: String, workspace: String? = nil) -> ProviderChannelAssessment {
        let helper = PaintADEMCPSession.helperURL()
        let helperPresent = helper != nil
        let openCodeOK = OpenCodeMCPConfiguration.hasCompatiblePaintADEServer(helper: helper)
        let geminiWS = workspace.map { !$0.isEmpty } ?? true
        return assess(
            providerID: providerID,
            helperPresent: helperPresent,
            openCodeConfigCompatible: openCodeOK,
            geminiWorkspacePresent: geminiWS
        )
    }

    /// Pre-card check used by the bridge before inventing a task id.
    /// Gemini's lease needs a workspace and is finished when the card
    /// prepares; here we only refuse providers that can never receive an
    /// inbox row. **Success means inject-ready, not worker MCP proven.**
    static func canCreateTaskPreflight(providerID: String) -> Bool {
        assessLive(providerID: providerID).mayCreateInboxTask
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

    /// Spawn success when an initial task id was created. Never claims MCP live.
    static func spawnWithInboxMessage(agentName: String) -> String {
        "\(agentName) gestartet; Aufgabe in der MCP-Inbox (Worker-Pull steht aus — kein MCP-Live-Beweis)."
    }

    /// Assign / retry success when a row was laid. Never claims delivery done.
    static func assignInboxMessage(agentName: String) -> String {
        "Aufgabe an \(agentName) in die MCP-Inbox gelegt; Worker-Pull steht aus (kein MCP-Live-Beweis)."
    }

    /// Fail closed when **preflight** cannot prepare inject path.
    /// Uses live assessment only when tier is `.unavailable`. If preflight
    /// somehow still looks inject-ready, fall through to a card-failure
    /// polarity string so we never refuse with optimistic inject copy.
    static func refuseInboxMessage(providerLabel: String, providerID: String) -> String {
        let assessment = assessLive(providerID: providerID)
        if assessment.tier == .unavailable {
            return "\(providerLabel): \(assessment.shortReason). Es wurde kein Worker und keine Aufgabe angelegt."
        }
        // Defensive: preflight said inject-ready but spawn still failed.
        return "\(providerLabel): \(cardChannelFailureReason(providerID: providerID)). Es wurde kein Worker und keine Aufgabe angelegt."
    }

    /// Why an **open card** cannot receive MCP inbox work right now.
    /// Always failure polarity — never `inject_ready` shortReason (Gemini
    /// preflight is inject-ready with helper even when the lease failed).
    static func cardChannelFailureReason(providerID: String) -> String {
        switch providerID {
        case "gemini":
            return "Workspace-MCP-Kanal nicht vorbereitet (Lease fehlt oder inkompatibel)"
        case "opencode":
            return "OpenCode-MCP-Kanal der Karte nicht nutzbar (Helper/Config)"
        case "claude", "codex":
            return "Session-MCP-Kanal der Karte nicht vorbereitet (Helper fehlt oder Inject unmöglich)"
        default:
            return "PaintADE-MCP-Kanal der Karte nicht vorbereitet"
        }
    }

    /// Assign refused: card open but `canReceiveMCPTaskDelivery` failed.
    static func assignChannelRefuseMessage(agentName: String, providerID: String) -> String {
        "\(agentName): \(cardChannelFailureReason(providerID: providerID)); die Aufgabe wurde nicht angelegt."
    }

    /// Retry refused because the open card's channel prepare failed.
    static func retryChannelRefuseMessage(agentName: String, providerID: String) -> String {
        "Retry abgelehnt: \(agentName) — \(cardChannelFailureReason(providerID: providerID))."
    }

    /// Machine deliveryProof for a task snapshot (claim fact → proof ladder).
    static func deliveryProof(for task: TaskActivity) -> String {
        if let target = task.targetAgentID, task.isVerifiedInboxClaim(by: target) {
            return proofWorkerClaimed
        }
        switch task.state {
        case .assigned, .acknowledged:
            return proofInboxPendingPull
        case .done, .blocked, .failed, .cancelled, .interrupted:
            // Terminal rows keep claim proof if present, else pending was cleared.
            if let target = task.targetAgentID, task.claimedByAgentID == target, task.claimedAt != nil {
                return proofWorkerClaimed
            }
            return proofInboxPendingPull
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
