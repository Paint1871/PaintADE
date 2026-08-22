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
    /// True when the peer-message slice could not be loaded. Callers must not
    /// treat an empty `messages` array as "no activity" in that case.
    let messagesUnavailable: Bool
    let memoryCount: Int
    let memoryUnavailable: Bool
    let progressOpenCount: Int
    let progressDoneCount: Int

    init(
        agents: [Agent],
        messages: [PeerMessage],
        browsers: [Browser],
        messagesUnavailable: Bool = false,
        memoryCount: Int = 0,
        memoryUnavailable: Bool = false,
        progressOpenCount: Int = 0,
        progressDoneCount: Int = 0
    ) {
        self.agents = agents
        self.messages = messages
        self.browsers = browsers
        self.messagesUnavailable = messagesUnavailable
        self.memoryCount = memoryCount
        self.memoryUnavailable = memoryUnavailable
        self.progressOpenCount = progressOpenCount
        self.progressDoneCount = progressDoneCount
    }
}
