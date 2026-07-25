import Foundation

/// Short, warm, butler-toned German replies for social speech and incomplete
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
                "Hallo! Ich höre. Sag zum Beispiel: Sag Marshall, er soll Hallo sagen.",
                "Hi! Was kann ich für dich tun? Probier mal: Fokussiere Chase.",
                "Guten Tag. Die Agenten stehen bereit — was darf es sein?",
            ])
        case .thanks(let name):
            if let name {
                return pick(["Gern — \(name) macht das schon.", "Sehr gerne. \(name) kümmert sich darum."])
            }
            return pick(["Gern geschehen!", "Sehr gerne. Noch etwas?"])
        case .praise:
            return pick(["Danke! Freut mich.", "Gern — dafür bin ich da."])
        case .farewell:
            return pick(["Bis gleich — ich bin auf Standby.", "Bis später. Die Agenten laufen weiter."])
        case .identity:
            return "Ich bin PaintADE — deine Sprachsteuerung für die Agenten. Die Denkarbeit machen Chase und Co."
        case .help:
            return "Du kannst zum Beispiel sagen: Öffne einen Codex-Agenten namens Chase. Oder: Sag Marshall, er soll die Architektur planen. Oder einfach nur: Chase — dann fokussiere ich ihn."
        }
    }

    static var incompleteReply: String {
        pick([
            "Der Satz ist abgerissen — sag ihn bitte nochmal komplett.",
            "Das war zu früh zu Ende — einmal bitte den ganzen Satz.",
        ])
    }

    private static func pick(_ options: [String]) -> String {
        defer { counter += 1 }
        return options[counter % options.count]
    }
}
