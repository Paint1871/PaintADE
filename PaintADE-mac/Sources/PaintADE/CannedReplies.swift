import Foundation

/// Short, warm, butler-toned English replies for social speech and incomplete
/// utterances. Rotates through variants so the app does not repeat itself.
/// Persona: polite and functional, at most two sentences — the butler, not
/// the cook (the real thinking happens in the agents' CLIs).
enum CannedReplies {
    private static var counter = 0

    static func reply(for kind: SmallTalkKind) -> String {
        switch kind {
        case .greeting:
            // Greetings teach the command shape — turns "Hallo!" from a dead
            // end into onboarding.
            return pick([
                "Hello! I’m listening. Try: Tell Marshall to say hello.",
                "Hi! What can I do for you? Try: Focus Chase.",
                "Hello. The agents are ready — what would you like to do?",
            ])
        case .thanks(let name):
            if let name {
                return pick(["You’re welcome — \(name) has it.", "Gladly. \(name) will take care of it."])
            }
            return pick(["You’re welcome!", "Gladly. Anything else?"])
        case .praise:
            return pick(["Thanks! Glad to help.", "You’re welcome — that’s what I’m here for."])
        case .farewell:
            return pick(["See you — I’ll stay on standby.", "See you later. The agents will keep running."])
        case .identity:
            return "I’m PaintADE — your voice control for the agents. Chase and the others do the thinking."
        case .help:
            return "Try: Open a Codex agent named Chase. Or: Tell Marshall to plan the architecture. Or just say Chase to focus him."
        }
    }

    static var incompleteReply: String {
        pick([
            "That sentence was cut off — please say it again.",
            "That ended too soon — please say the whole sentence.",
        ])
    }

    private static func pick(_ options: [String]) -> String {
        defer { counter += 1 }
        return options[counter % options.count]
    }
}
