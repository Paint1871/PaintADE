import Foundation

/// Who is allowed to settle a Grok Realtime confirmation.
/// The model may cancel (fail-closed). It may never approve. Approval is only
/// a classified user utterance or a typed dock Yes.
enum GrokConfirmationDecision: Equatable {
    case approve
    case decline
    case ignore
}

enum GrokConfirmationGate {
    /// Model-supplied `approved: true` is prompt policy, not user consent.
    static func decisionFromTool(approved: Bool) -> GrokConfirmationDecision {
        approved ? .ignore : .decline
    }

    /// A completed Realtime user turn. Unclear stays ignored so ordinary
    /// conversation does not cancel the 20-second slot.
    static func decisionFromSpokenUtterance(_ text: String) -> GrokConfirmationDecision {
        switch SafetyGate.classifyConfirmation(text) {
        case .yes: return .approve
        case .no: return .decline
        case .unclear: return .ignore
        }
    }

    /// Typed dock answers share Fusion's fail-closed unclear rule: anything
    /// that is not a clear yes or no declines the pending Grok action.
    static func decisionFromTypedUtterance(_ text: String) -> GrokConfirmationDecision {
        switch SafetyGate.classifyConfirmation(text) {
        case .yes: return .approve
        case .no, .unclear: return .decline
        }
    }
}
