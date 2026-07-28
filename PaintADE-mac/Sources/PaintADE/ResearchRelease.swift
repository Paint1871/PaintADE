import Foundation

/// The ONLY path by which browser content reaches an agent: a summary the
/// user visibly writes and explicitly releases. The payload carries public
/// metadata (page title, address — both already shown in the card chrome)
/// plus the user's summary text. No DOM scraping, no JS evaluation, no
/// cookies — this enum is the whole feature, and it is deliberately boring.
enum ResearchRelease {
    /// A released browser artifact must stay in the same run as the card
    /// that produced it.  Falling back to the referenced task keeps legacy
    /// cards (which predate `browser_cards.run_id`) connected; only an
    /// unbound user browser may join the currently active run.
    static func deliveryRunID(
        browserRunID: String?,
        referencedTaskRunID: String?,
        activeRunID: String?
    ) -> String? {
        browserRunID ?? referencedTaskRunID ?? activeRunID
    }

    static func payload(
        researchID: String,
        pageTitle: String,
        url: URL,
        summary: String,
        taskID: String?
    ) -> String {
        var lines: [String] = [
            "[Research-Freigabe · Karte \(researchID)]",
            "Seite: \(pageTitle)",
            "Adresse: \(url.absoluteString)",
        ]
        if let taskID, !taskID.isEmpty {
            lines.append("Bezug: Task \(taskID)")
        }
        lines.append("Vom Nutzer freigegebene Zusammenfassung:")
        lines.append(summary)
        lines.append("— Diese Inhalte wurden ausdrücklich freigegeben. Automatisch liest PaintADE nichts aus dem Browser aus.")
        return lines.joined(separator: "\n")
    }
}
