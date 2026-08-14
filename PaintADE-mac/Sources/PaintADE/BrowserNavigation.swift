import Foundation

/// Deterministic address handling for the in-app research card. Only web URLs
/// are allowed; plain language becomes a normal Google query rather than an
/// invalid `https://some words` URL.
enum BrowserNavigation {
    struct LocalPreview {
        let fileURL: URL
        let readAccessURL: URL
    }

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

    /// Local HTML previews may talk to a loopback dev server. They must not
    /// become a WKWebView trampoline to the public internet.
    static func isLocalWebURL(_ url: URL) -> Bool {
        guard isWebURL(url), let host = url.host?.lowercased() else { return false }
        return host == "localhost"
            || host == "127.0.0.1"
            || host == "::1"
            || host == "0.0.0.0"
    }

    /// Resolve an agent-provided HTML entry point only inside the agent's
    /// workspace. The path is deliberately relative so a peer cannot turn the
    /// preview verb into an arbitrary local-file reader.
    static func resolveLocalPreview(relativePath: String, workspace: String) -> LocalPreview? {
        let rawPath = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPath.isEmpty,
              !rawPath.hasPrefix("/"),
              !rawPath.hasPrefix("~"),
              !rawPath.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == ".." }) else {
            return nil
        }

        let fileManager = FileManager.default
        let root = URL(fileURLWithPath: workspace, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let fileURL = URL(fileURLWithPath: rawPath, relativeTo: root)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        var isDirectory = ObjCBool(false)
        guard isWithin(fileURL, root: root),
              fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              ["html", "htm"].contains(fileURL.pathExtension.lowercased()) else {
            return nil
        }
        return LocalPreview(fileURL: fileURL, readAccessURL: root)
    }

    static func isAllowedLocalPreviewURL(_ url: URL, within root: URL) -> Bool {
        guard url.isFileURL else { return false }
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        return isWithin(resolvedURL, root: resolvedRoot)
    }

    static func isAllowedLocalPreviewDocumentURL(_ url: URL, within root: URL) -> Bool {
        guard isAllowedLocalPreviewURL(url, within: root),
              ["html", "htm"].contains(url.pathExtension.lowercased()) else {
            return false
        }
        return true
    }

    private static func isWithin(_ url: URL, root: URL) -> Bool {
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path == root.path || url.path.hasPrefix(rootPath)
    }
}
