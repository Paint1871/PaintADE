import Foundation

/// Reads the OAuth session created by the installed Grok CLI.
///
/// PaintADE deliberately does not copy the refresh token into its own
/// config.json.  The CLI remains the credential owner; this adapter only
/// refreshes the same owner-only auth.json when xAI asks for a fresh bearer.
/// This is the small, native equivalent of the credential lookup used by the
/// open-source pi-spacexai integration.
final class GrokOAuthStore {
    static let shared = GrokOAuthStore()

    enum StoreError: LocalizedError {
        case authFileMissing
        case invalidAuthFile
        case tokenMissing
        case refreshUnavailable
        case refreshFailed(String)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .authFileMissing:
                return "Keine Grok-OAuth-Sitzung gefunden."
            case .invalidAuthFile:
                return "Die lokale Grok-OAuth-Datei konnte nicht gelesen werden."
            case .tokenMissing:
                return "Die Grok-OAuth-Sitzung enthält keinen nutzbaren Token."
            case .refreshUnavailable:
                return "Die Grok-OAuth-Sitzung kann nicht automatisch erneuert werden."
            case .refreshFailed(let reason):
                return "Grok-OAuth konnte nicht erneuert werden: \(reason)"
            case .invalidResponse:
                return "xAI hat eine ungültige OAuth-Antwort geliefert."
            }
        }
    }

    enum ConnectionState: Equatable {
        case connected(expiresAt: Date?)
        case missing
        case expired
        case invalid

        var label: String {
            switch self {
            case .connected(let expiresAt):
                if let expiresAt {
                    return "Verbunden · Token bis \(GrokOAuthStore.shortDate.string(from: expiresAt))"
                }
                return "Verbunden"
            case .missing:
                return "Nicht verbunden · Grok-OAuth fehlt"
            case .expired:
                return "Erneuerung nötig · Grok-OAuth abgelaufen"
            case .invalid:
                return "Grok-OAuth-Datei nicht lesbar"
            }
        }
    }

    private struct Session {
        let fileURL: URL
        let rootKey: String
        let accessToken: String?
        let refreshToken: String?
        let issuer: String?
        let clientID: String?
        let expiresAt: Date?
        let json: [String: Any]
    }

    private struct Discovery: Decodable {
        let tokenEndpoint: String?

        enum CodingKeys: String, CodingKey {
            case tokenEndpoint = "token_endpoint"
        }
    }

    private struct TokenResponse: Decodable {
        let accessToken: String?
        let refreshToken: String?
        let expiresIn: Int?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
        }
    }

    private static let shortDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "de_DE")
        formatter.dateFormat = "dd.MM. HH:mm"
        return formatter
    }()

    private let lock = NSLock()
    private let fileManager = FileManager.default

    private init() {}

    var authFileURL: URL {
        let home = fileManager.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".grok/auth.json")
    }

    func state(now: Date = Date()) -> ConnectionState {
        guard let session = loadSession() else {
            return fileManager.fileExists(atPath: authFileURL.path) ? .invalid : .missing
        }
        guard let accessToken = session.accessToken, !accessToken.isEmpty else { return .missing }
        if let expiresAt = session.expiresAt, expiresAt <= now { return .expired }
        return .connected(expiresAt: session.expiresAt)
    }

    func statusLabel() -> String {
        state().label
    }

    /// Returns a fresh xAI bearer token without exposing it to the UI or logs.
    func bearerToken() async throws -> String {
        guard let session = loadSession() else {
            throw fileManager.fileExists(atPath: authFileURL.path) ? StoreError.invalidAuthFile : .authFileMissing
        }
        guard let token = session.accessToken, !token.isEmpty else {
            throw StoreError.tokenMissing
        }

        // Keep a short safety margin: an ephemeral client secret request must
        // not be started with a bearer that expires during the handshake.
        if let expiresAt = session.expiresAt, expiresAt > Date().addingTimeInterval(60) {
            return token
        }
        return try await refresh(session)
    }

    private func loadSession() -> Session? {
        lock.lock()
        defer { lock.unlock() }

        let url = authFileURL
        guard let data = try? Data(contentsOf: url),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let root = json.first(where: { key, value in
                  key.localizedCaseInsensitiveContains("auth.x.ai") && value is [String: Any]
              }),
              let entry = root.value as? [String: Any] else {
            return nil
        }

        return Session(
            fileURL: url,
            rootKey: root.key,
            accessToken: entry["key"] as? String,
            refreshToken: entry["refresh_token"] as? String,
            issuer: entry["oidc_issuer"] as? String,
            clientID: entry["oidc_client_id"] as? String,
            expiresAt: Self.parseDate(entry["expires_at"] as? String),
            json: json
        )
    }

    private func refresh(_ session: Session) async throws -> String {
        guard let refreshToken = session.refreshToken, !refreshToken.isEmpty,
              let issuer = session.issuer, !issuer.isEmpty,
              let clientID = session.clientID, !clientID.isEmpty else {
            // Some CLI auth files do not expose refresh metadata. A still
            // usable token is preferable to a needless failure, but an
            // expired one must be reported honestly.
            if let token = session.accessToken,
               let expiresAt = session.expiresAt,
               expiresAt > Date() {
                return token
            }
            throw StoreError.refreshUnavailable
        }

        let issuerURL = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
        guard let discoveryURL = URL(string: issuerURL + "/.well-known/openid-configuration") else {
            throw StoreError.refreshUnavailable
        }
        var discoveryRequest = URLRequest(url: discoveryURL)
        discoveryRequest.httpMethod = "GET"
        let discoveryData: Data
        let discoveryResponse: URLResponse
        do {
            (discoveryData, discoveryResponse) = try await URLSession.shared.data(for: discoveryRequest)
        } catch {
            throw StoreError.refreshFailed("Discovery-Netzwerkfehler")
        }
        guard (discoveryResponse as? HTTPURLResponse)?.statusCode == 200,
              let discovery = try? JSONDecoder().decode(Discovery.self, from: discoveryData),
              let tokenEndpoint = discovery.tokenEndpoint,
              let tokenURL = URL(string: tokenEndpoint) else {
            throw StoreError.refreshFailed("OIDC-Discovery nicht verfügbar")
        }

        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = [
            "grant_type=refresh_token",
            "refresh_token=\(Self.formEncode(refreshToken))",
            "client_id=\(Self.formEncode(clientID))",
        ].joined(separator: "&")
        request.httpBody = body.data(using: .utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw StoreError.refreshFailed("Token-Endpoint nicht erreichbar")
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let tokenResponse = try? JSONDecoder().decode(TokenResponse.self, from: data),
              let accessToken = tokenResponse.accessToken,
              !accessToken.isEmpty else {
            throw StoreError.refreshFailed("Refresh wurde abgelehnt")
        }

        var updated = session.json
        guard var entry = updated[session.rootKey] as? [String: Any] else {
            throw StoreError.invalidAuthFile
        }
        entry["key"] = accessToken
        if let refreshToken = tokenResponse.refreshToken, !refreshToken.isEmpty {
            entry["refresh_token"] = refreshToken
        }
        let expiry = Date().addingTimeInterval(TimeInterval(tokenResponse.expiresIn ?? 604_800))
        entry["expires_at"] = Self.isoFormatter.string(from: expiry)
        updated[session.rootKey] = entry

        guard let encoded = try? JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys]),
              BridgeFilePermissions.atomicWriteRestricted(encoded, to: session.fileURL) else {
            throw StoreError.refreshFailed("Auth-Datei konnte nicht sicher aktualisiert werden")
        }
        return accessToken
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func parseDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        if let date = isoFormatter.date(from: raw) { return date }
        let fallback = ISO8601DateFormatter()
        return fallback.date(from: raw)
    }

    private static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
