import Foundation

/// Small, deliberately narrow bridge from a local agent process back into the
/// PaintADE desktop. It uses a custom URL scheme because every macOS shell can
/// invoke it with `open`, without a long-running local server or a network
/// listener. The app remains the authority: it validates providers, resolves
/// agent names, and sends tasks through the existing safety gate.
///
/// Examples (query values must be URL encoded):
/// - `paintade://agent?provider=claude&name=Researcher&task=...`
/// - `paintade://task?to=Researcher&text=...`
/// - `paintade://browser?url=https%3A%2F%2Fexample.com`
enum DesktopCommand: Equatable {
    case openAgent(providerID: String, name: String?, task: String?)
    case sendTask(name: String, text: String)
    case openBrowser(url: URL?)
    case focus(name: String)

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
            return .openAgent(providerID: providerID.lowercased(), name: name, task: task)

        case "task":
            guard let name = clean(values["to"], maximumLength: maximumNameLength),
                  let text = clean(values["text"], maximumLength: maximumTaskLength) else {
                return nil
            }
            return .sendTask(name: name, text: text)

        case "browser":
            guard let rawURL = clean(values["url"], maximumLength: maximumTaskLength) else {
                return .openBrowser(url: nil)
            }
            guard let target = URL(string: rawURL),
                  let scheme = target.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else {
                return nil
            }
            return .openBrowser(url: target)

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
