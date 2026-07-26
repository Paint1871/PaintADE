import Foundation

/// Deterministic address handling for the in-app research card. Only web URLs
/// are allowed; plain language becomes a normal Google query rather than an
/// invalid `https://some words` URL.
enum BrowserNavigation {
    static func resolve(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if let explicit = URL(string: text), explicit.scheme != nil {
            return isWebURL(explicit) ? explicit : nil
        }

        if text.contains(where: { $0.isWhitespace }) {
            var components = URLComponents(string: "https://www.google.com/search")!
            components.queryItems = [URLQueryItem(name: "q", value: text)]
            return components.url
        }

        return URL(string: "https://\(text)").flatMap { isWebURL($0) ? $0 : nil }
    }

    static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host?.isEmpty == false else { return false }
        return true
    }
}
