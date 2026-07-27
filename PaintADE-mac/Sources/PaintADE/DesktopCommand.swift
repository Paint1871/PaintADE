import Foundation

/// Small, deliberately narrow RECOGNITION layer for the legacy `paintade://`
/// URL scheme. The scheme stays registered for compatibility (old bookmarks,
/// scripts, muscle memory), but nothing parsed here is executed anymore:
/// `URLBridgePolicy` refuses every stateful command. All control traffic
/// goes through the token-protected bridge (see BridgeServer) — a URL is
/// local but unauthenticated input that any process can send with `open`.
///
/// Examples (query values must be URL encoded):
/// - `paintade://agent?provider=claude&name=Researcher&task=...&source=Lead`
/// - `paintade://task?to=Researcher&text=...&source=Lead`
/// - `paintade://browser?url=https%3A%2F%2Fexample.com&source=Lead`
enum DesktopCommand: Equatable {
    case openAgent(providerID: String, name: String?, task: String?, sourceName: String?)
    case sendTask(name: String, text: String, sourceName: String?)
    case openBrowser(url: URL?, sourceName: String?)
    case focus(name: String)

    /// Non-sensitive label for the audit trail (which command was refused).
    var auditLabel: String {
        switch self {
        case .openAgent: return "agent"
        case .sendTask: return "task"
        case .openBrowser: return "browser"
        case .focus: return "focus"
        }
    }

    private static let maximumNameLength = 80
    private static let maximumTaskLength = 12_000

    static func parse(_ url: URL) -> DesktopCommand? {
        guard url.scheme?.lowercased() == "paintade",
              let action = url.host?.lowercased() else {
            return nil
        }
        let values = queryValues(url)

        switch action {
        case "agent":
            guard let providerID = clean(values["provider"]),
                  Provider.resolve(id: providerID) != nil else {
                return nil
            }
            let name = clean(values["name"], maximumLength: maximumNameLength)
            let task = clean(values["task"], maximumLength: maximumTaskLength)
            let sourceName = clean(values["source"], maximumLength: maximumNameLength)
            return .openAgent(providerID: providerID.lowercased(), name: name, task: task, sourceName: sourceName)

        case "task":
            guard let name = clean(values["to"], maximumLength: maximumNameLength),
                  let text = clean(values["text"], maximumLength: maximumTaskLength) else {
                return nil
            }
            return .sendTask(name: name, text: text, sourceName: clean(values["source"], maximumLength: maximumNameLength))

        case "browser":
            guard let rawURL = clean(values["url"], maximumLength: maximumTaskLength) else {
                return .openBrowser(url: nil, sourceName: clean(values["source"], maximumLength: maximumNameLength))
            }
            guard let target = URL(string: rawURL),
                  let scheme = target.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else {
                return nil
            }
            return .openBrowser(url: target, sourceName: clean(values["source"], maximumLength: maximumNameLength))

        case "focus":
            guard let name = clean(values["name"], maximumLength: maximumNameLength) else {
                return nil
            }
            return .focus(name: name)

        default:
            return nil
        }
    }

    private static func queryValues(_ url: URL) -> [String: String] {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return [:]
        }
        return components.queryItems?.reduce(into: [:]) { values, item in
            // First value wins. It prevents an appended duplicate parameter
            // from changing the operation a caller thought it had issued.
            if values[item.name] == nil, let value = item.value {
                values[item.name.lowercased()] = value
            }
        } ?? [:]
    }

    private static func clean(_ value: String?, maximumLength: Int = maximumTaskLength) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumLength else { return nil }
        return trimmed
    }
}

/// The security seam between URL recognition and execution: EVERY stateful
/// command arriving through the unauthenticated URL scheme is refused.
/// There is no allowlist and no exception path — that is the point, and the
/// self-test pins it for all command variants. Mutating actions (spawning
/// agents, delivering tasks, opening research cards, shifting focus) exist
/// exclusively behind the capability bridge.
enum URLBridgePolicy {
    enum Disposition: Equatable {
        case rejected
    }

    /// Exhaustive over all command cases BY CONSTRUCTION: adding a new
    /// executable URL command fails to compile here until its author
    /// confronts "URLs never mutate anything."
    static func disposition(for command: DesktopCommand) -> Disposition {
        switch command {
        case .openAgent, .sendTask, .openBrowser, .focus:
            return .rejected
        }
    }

    /// Pure refusal audit event for a RECOGNIZED command — the label is the
    /// command verb only (never task text, never the raw URL). Source "url"
    /// separates URL probes from bridge probes ("extern") in analysis.
    static func refusalEvent(for command: DesktopCommand) -> AuditEvent {
        AuditEvent(
            action: "url.rejected",
            source: "url",
            target: command.auditLabel,
            outcome: "refused",
            detail: "unauthenticated url scheme"
        )
    }

    /// Refusal event for URLs too garbled to parse — the host is all we
    /// record (never the query string), so "old bookmark typo" stays
    /// separable from "retired command."
    static func garbageRefusalEvent(url: URL) -> AuditEvent {
        AuditEvent(
            action: "url.rejected",
            source: "url",
            target: url.host ?? "",
            outcome: "refused",
            detail: "unparseable"
        )
    }

    /// Audio-DoS protection: any local process (or web page) can fire URLs
    /// at the app, so the SPOKEN refusal is coalesced — while every attempt
    /// is still audited. Pure boundary function, pinned by the self-test.
    static let speechCooldown: TimeInterval = 10

    static func shouldSpeak(now: Date, lastSpoken: Date?) -> Bool {
        guard let lastSpoken else { return true }
        return now.timeIntervalSince(lastSpoken) >= speechCooldown
    }
}
