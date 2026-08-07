import Foundation

/// Compact cross-card representation for the read-only workspace overview.
/// Browser content stays outside this model; only public card metadata is
/// shown. Peer messages are the only hand-off rows in the overview.
struct WorkspaceActivityOverview {
    struct Agent {
        let name: String
        let provider: Provider
        let activity: AgentActivity
        let lastLine: String?
        let isOrchestrator: Bool
        let launchState: AgentLaunchState
        let capability: ProviderDelivery.Capability
        let cardStatus: AgentCardStatus
    }

    struct Browser {
        let id: String
        let title: String
        let url: URL
        let sourceName: String?
    }

    let agents: [Agent]
    let messages: [PeerMessage]
    let browsers: [Browser]
}
