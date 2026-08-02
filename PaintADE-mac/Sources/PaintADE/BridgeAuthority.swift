import Foundation
import CryptoKit

/// The identity the server derives from a presented capability token.
/// Identity is LOOKED UP, never claimed: no request field can alter it.
struct AgentIdentity: Equatable {
    let agentID: String
    var name: String
    var isOrchestrator: Bool
}

/// Who is making a bridge request — decided exclusively by which secret the
/// request presents. `.none` is the default for anything unproven and grants
/// NOTHING: omitting an identity costs rights, it never confers user rights.
enum CallerAuthority: Equatable {
    /// A real user terminal (outside PaintADE or a plain terminal card):
    /// presented the per-launch user capability from session.json.
    case user
    /// An app-spawned provider card: presented its per-card agent token.
    /// Role (worker vs orchestrator) comes from the registry entry minted at
    /// spawn and toggled only through the app's UI/voice paths.
    case agent(AgentIdentity)
    /// No valid secret — refused everywhere.
    case none
}

/// In-memory, per-launch registry mapping capability tokens to agent
/// identities. Tokens are stored SHA256-keyed: the raw token is injected
/// into exactly one PTY and is NOT recoverable from server state. Revoked
/// on card close; rotated on every app launch by construction.
final class BridgeAgentRegistry {
    private var identityByHash: [String: AgentIdentity] = [:]
    private var hashByAgentID: [String: String] = [:]

    /// Mints a fresh token bound to this agent and returns it for PTY
    /// injection. Re-registering an agentID replaces its old token.
    @discardableResult
    func register(agentID: String, name: String, isOrchestrator: Bool) -> String {
        let token = BridgeProtocol.makeToken()
        let hash = Self.sha256Hex(token)
        identityByHash[hash] = AgentIdentity(agentID: agentID, name: name, isOrchestrator: isOrchestrator)
        hashByAgentID[agentID] = hash
        return token
    }

    func resolve(token: String) -> AgentIdentity? {
        guard !token.isEmpty else { return nil }
        return identityByHash[Self.sha256Hex(token)]
    }

    func revoke(agentID: String) {
        guard let hash = hashByAgentID.removeValue(forKey: agentID) else { return }
        identityByHash.removeValue(forKey: hash)
    }

    /// Mirrors the user-driven orchestrator toggle into the registry — the
    /// role an agent token confers is never wire-controlled.
    func setOrchestrator(agentID: String, _ isOrchestrator: Bool) {
        guard let hash = hashByAgentID[agentID], var identity = identityByHash[hash] else { return }
        identity.isOrchestrator = isOrchestrator
        identityByHash[hash] = identity
    }

    /// True when no entry stored in the registry equals the raw token —
    /// pinned by the self-test so a future "optimization" cannot start
    /// persisting recoverable secrets.
    func storedValuesExcludeRawToken(_ token: String) -> Bool {
        let hash = Self.sha256Hex(token)
        return identityByHash[hash] != nil && !identityByHash.keys.contains(token)
    }

    static func sha256Hex(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// The single authority decision for a presented token: exact constant-time
/// match against the per-launch USER capability, else a live registry entry,
/// else nothing. Order matters: a token equal to the user token is user even
/// if (impossibly) also registered as an agent.
enum BridgeAuthorityResolver {
    static func resolve(token: String, userToken: String, registry: BridgeAgentRegistry) -> CallerAuthority {
        // 64 hex is the only shape this app ever mints; rejecting anything
        // else keeps the registry lookup cheap and the surface tiny. The
        // lowercased form is canonical (makeToken emits lowercase).
        guard token.count == 64, token.allSatisfy({ $0.isHexDigit }) else { return .none }
        let normalized = token.lowercased()
        if BridgeProtocol.tokenMatches(normalized, userToken) { return .user }
        if let identity = registry.resolve(token: normalized) { return .agent(identity) }
        return .none
    }
}

extension CallerAuthority {
    /// Role-neutral peer helpers. The peer protocol never exposes or checks
    /// `isOrchestrator`; identity is only used for attribution and scoping.
    var agentID: String? {
        if case .agent(let identity) = self { return identity.agentID }
        return nil
    }

    func agentDepth(windowManager: WindowManager) -> Int {
        guard let agentID else { return 0 }
        return windowManager.agentRecord(idOrName: agentID)?.depth ?? 0
    }

    /// Audit attribution: the resolved agent's exact registry name, or
    /// "user" for the proven user capability. ".none" never reaches audit
    /// paths (it is refused first), but maps to "extern" defensively.
    var auditName: String {
        switch self {
        case .agent(let identity): return identity.name
        case .user: return "user"
        case .none: return "extern"
        }
    }

    /// The 3-value run-event actor code.
    var runActor: RunActor {
        switch self {
        case .user: return .user
        case .agent: return .agent
        case .none: return .app
        }
    }
}

/// Task ACL built on resolved authority. THE INVERSION that closes the
/// escalation: `.none` (missing/unknown/stripped identity) denies all task
/// operations — omitting an identity costs rights, it never confers user
/// rights. `.user` is a positively proven role (per-launch user capability
/// from session.json), not the fallback for absence. `.agent` reaches only
/// its own target tasks unless the registry entry says orchestrator — the
/// role is minted/toggled by the app, never by request fields.
enum BridgeACL {
    static func mayReport(on task: TaskActivity, as authority: CallerAuthority) -> Bool {
        switch authority {
        case .user:
            return true
        case .agent(let identity):
            return task.targetAgentID == identity.agentID || identity.isOrchestrator
        case .none:
            return false
        }
    }

    /// Reads mirror the write ACL: a worker card can only see its OWN tasks
    /// (ids, state, text, results — a user may put secrets into one worker's
    /// briefing that another worker should not read); the orchestrator keeps
    /// its documented team-wide view; users see everything.
    static func mayRead(_ task: TaskActivity, as authority: CallerAuthority) -> Bool {
        mayReport(on: task, as: authority)
    }
}

/// Second gate after `BridgeACL.mayReport` for ack / report / block.
///
/// Pull (`next_task`) is the worker receipt. That must not lock out the
/// documented user/orchestrator intervention paths:
/// - **user** — always may advance report/block (manual recovery; no MCP pull)
/// - **orchestrator** (registry role) — always may advance report/block
/// - **target worker** — only with a verified inbox claim for this row
/// - **`.none` / non-claiming sibling** — never (sibling already fails mayReport)
///
/// Optional `ack` is narrower: it is only a compatibility alias **after** a
/// real pull. Allowing user/orch to `ack` an unclaimed row would create
/// `acknowledged` without claim fields — the worker can neither re-pull nor
/// report that zombie. Prefer report/block/cancel for intervention.
///
/// Pure and free of AppKit so SelfTest can pin the full matrix.
enum TaskClaimPolicy {
    static func mayAdvance(_ task: TaskActivity, as authority: CallerAuthority) -> Bool {
        switch authority {
        case .user:
            return true
        case .agent(let identity):
            if identity.isOrchestrator { return true }
            return task.isVerifiedInboxClaim(by: identity.agentID)
        case .none:
            return false
        }
    }

    /// Optional `ack` only when the target worker already holds a verified
    /// claim (pull = receipt). Never invents claim fields.
    static func mayOptionalAck(_ task: TaskActivity, as authority: CallerAuthority) -> Bool {
        guard let targetID = task.targetAgentID,
              task.isVerifiedInboxClaim(by: targetID) else { return false }
        return mayAdvance(task, as: authority)
    }

    /// German conflict copy when `mayReport` passed but `mayAdvance` failed.
    /// That case is almost always a worker who has not pulled yet — never
    /// tell the user they must call `next_task`.
    static func advanceConflictMessage(as authority: CallerAuthority) -> String {
        switch authority {
        case .agent(let identity) where !identity.isOrchestrator:
            return "Zuerst paintade_next_task — erst der Pull übernimmt die Aufgabe (ack ist optional)."
        case .agent:
            // Orchestrator should not hit this path after mayAdvance; defensive.
            return "Diese Aufgabe kann im aktuellen Claim-Zustand nicht fortgeschrieben werden."
        case .user:
            return "Diese Aufgabe kann im aktuellen Claim-Zustand nicht fortgeschrieben werden."
        case .none:
            return "Keine Berechtigung für diese Aufgabe."
        }
    }

    /// Conflict when optional ack is refused (no verified pull yet).
    static func optionalAckConflictMessage(as authority: CallerAuthority) -> String {
        switch authority {
        case .agent(let identity) where !identity.isOrchestrator:
            return "Zuerst paintade_next_task — erst der Pull übernimmt die Aufgabe (ack ist optional)."
        case .user, .agent:
            return "Ack ist nur nach Worker-Pull sinnvoll — melde mit report/block oder storniere mit cancel."
        case .none:
            return "Keine Berechtigung für diese Aufgabe."
        }
    }

    /// Idempotent-ack success copy: worker-facing vs intervention.
    static func optionalAckAlreadyMessage(as authority: CallerAuthority) -> String {
        switch authority {
        case .agent(let identity) where !identity.isOrchestrator:
            return "Aufgabe war bereits übernommen (next_task genügt; ack ist optional)."
        case .user, .agent:
            return "Aufgabe war bereits vom Worker übernommen."
        case .none:
            return "Aufgabe war bereits übernommen."
        }
    }
}

/// Run-level authority, pinned per verb. `.none` denies everything (same
/// inversion as BridgeACL). Decisions can NEVER be answered by an agent —
/// a worker (or compromised orchestrator PTY) must not approve its own
/// escalation; only the user answers.
enum RunACL {
    /// start/pause/resume: user only (an LLM never starts a run and never
    /// stalls its own runtime budget).
    static func mayStartPauseResume(_ authority: CallerAuthority) -> Bool {
        if case .user = authority { return true }
        return false
    }

    /// Decisions: user answers, orchestrator asks. Answering is USER ONLY.
    static func mayAnswerDecision(_ authority: CallerAuthority) -> Bool {
        if case .user = authority { return true }
        return false
    }

    static func mayAskDecision(_ authority: CallerAuthority, run: Run) -> Bool {
        switch authority {
        case .user: return true
        case .agent(let identity): return identity.agentID == run.orchestratorAgentID
        case .none: return false
        }
    }

    /// plan/complete/failed/blocked/cancel: user or THAT run's orchestrator
    /// identity (registry-minted, never wire-claimed).
    static func mayControlRun(_ authority: CallerAuthority, run: Run) -> Bool {
        switch authority {
        case .user: return true
        case .agent(let identity): return identity.agentID == run.orchestratorAgentID
        case .none: return false
        }
    }

    /// Event/read access to a run: user all, orchestrator own run whole,
    /// worker only if it holds a task in the run (event rows are filtered
    /// to its tasks on top).
    static func mayReadRun(_ authority: CallerAuthority, run: Run, workerTaskAgentIDs: Set<String>) -> Bool {
        switch authority {
        case .user: return true
        case .agent(let identity):
            return identity.agentID == run.orchestratorAgentID || workerTaskAgentIDs.contains(identity.agentID)
        case .none: return false
        }
    }
}
