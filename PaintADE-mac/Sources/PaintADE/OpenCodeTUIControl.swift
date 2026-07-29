import Foundation

/// Thread-safe, content-free invalidation token for one owned OpenCode card.
/// It lets a user pause revoke an already-scheduled HTTP wake-up before it
/// reaches the TUI, while a later resume receives a fresh generation.
final class OpenCodeWakeupState {
    private let lock = NSLock()
    private var generation = 0

    func begin() -> Int {
        lock.lock()
        generation &+= 1
        let current = generation
        lock.unlock()
        return current
    }

    func invalidate() {
        lock.lock()
        generation &+= 1
        lock.unlock()
    }

    func isCurrent(_ candidate: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == candidate
    }
}

/// Provider-specific control channel for an OpenCode TUI. OpenCode exposes
/// this local API itself; PaintADE uses it only to deliver a user-started,
/// content-free run wake-up without emulating Return in a terminal emulator.
/// Every card gets a private loopback port and an in-memory password. Neither
/// is persisted, audited, or written into provider configuration.
final class OpenCodeTUIControl {
    private static let portRange = 38_000...58_000

    let port: Int
    private let password: String
    /// A pause/cancel can revoke a poll which is already waiting for OpenCode
    /// to load its MCP servers. The generation is deliberately local to this
    /// card; it is not persisted and never grants authority.
    private let wakeupState = OpenCodeWakeupState()

    init(port: Int = Int.random(in: portRange), password: String = UUID().uuidString + UUID().uuidString) {
        self.port = port
        self.password = password
    }

    var launchArguments: String { "--hostname 127.0.0.1 --port \(port)" }
    var environment: [String: String] { ["OPENCODE_SERVER_PASSWORD": password] }

    /// Wait briefly for the owned local server *and* for its PaintADE MCP
    /// connection, then append and submit exactly one prompt. A healthy HTTP
    /// server starts before OpenCode has finished loading MCP servers; sending
    /// the wake-up in that gap creates a session without the tools it needs.
    /// We never retry after an append attempt: an ambiguous transport failure
    /// must be visible rather than risk duplicate messages.
    func submitRunWakeup(_ prompt: String, completion: @escaping (Bool) -> Void) {
        let generation = beginWakeup()
        let deadline = Date().addingTimeInterval(25)
        waitUntilPaintADEReady(deadline: deadline, generation: generation) { [weak self] ready in
            guard let self, self.isCurrentWakeup(generation) else { return }
            guard ready else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            self.post(path: "/tui/append-prompt", body: ["text": prompt]) { appended in
                guard self.isCurrentWakeup(generation) else { return }
                guard appended else {
                    DispatchQueue.main.async { completion(false) }
                    return
                }
                self.post(path: "/tui/submit-prompt", body: [:]) { submitted in
                    guard self.isCurrentWakeup(generation) else { return }
                    DispatchQueue.main.async { completion(submitted) }
                }
            }
        }
    }

    /// Suppresses a pending request before it can append or submit. The
    /// completion is intentionally not called: its owner revoked the receipt
    /// already and must not turn a user pause into a failed run.
    func cancelPendingRunWakeup() {
        wakeupState.invalidate()
    }

    private func waitUntilPaintADEReady(deadline: Date, generation: Int, completion: @escaping (Bool) -> Void) {
        guard isCurrentWakeup(generation) else { return }
        get(path: "/global/health") { [weak self] healthy in
            guard let self, self.isCurrentWakeup(generation) else { return }
            guard healthy else {
                self.retryReadinessCheck(until: deadline, generation: generation, completion: completion)
                return
            }
            self.getData(path: "/mcp") { data in
                guard self.isCurrentWakeup(generation) else { return }
                if Self.isPaintADEMCPConnected(data) {
                    completion(true)
                } else {
                    self.retryReadinessCheck(until: deadline, generation: generation, completion: completion)
                }
            }
        }
    }

    private func retryReadinessCheck(until deadline: Date, generation: Int, completion: @escaping (Bool) -> Void) {
        guard isCurrentWakeup(generation) else { return }
        guard Date() < deadline else { completion(false); return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.waitUntilPaintADEReady(deadline: deadline, generation: generation, completion: completion)
        }
    }

    private func beginWakeup() -> Int {
        wakeupState.begin()
    }

    private func isCurrentWakeup(_ generation: Int) -> Bool {
        wakeupState.isCurrent(generation)
    }

    private func get(path: String, completion: @escaping (Bool) -> Void) {
        var request = URLRequest(url: url(path))
        request.timeoutInterval = 1
        request.setValue("Basic \(authorization)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: request) { _, response, error in
            completion(error == nil && (response as? HTTPURLResponse)?.statusCode == 200)
        }.resume()
    }

    private func getData(path: String, completion: @escaping (Data?) -> Void) {
        var request = URLRequest(url: url(path))
        request.timeoutInterval = 1
        request.setValue("Basic \(authorization)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: request) { data, response, error in
            guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200 else {
                completion(nil)
                return
            }
            completion(data)
        }.resume()
    }

    /// Kept pure so the readiness contract is pinned without needing a real
    /// OpenCode process in unit-style self tests.
    static func isPaintADEMCPConnected(_ data: Data?) -> Bool {
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let paintade = root["paintade"] as? [String: Any],
              let status = paintade["status"] as? String else {
            return false
        }
        return status.caseInsensitiveCompare("connected") == .orderedSame
    }

    private func post(path: String, body: [String: String], completion: @escaping (Bool) -> Void) {
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            completion(false)
            return
        }
        var request = URLRequest(url: url(path))
        request.httpMethod = "POST"
        request.httpBody = data
        request.timeoutInterval = 3
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Basic \(authorization)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: request) { _, response, error in
            completion(error == nil && (response as? HTTPURLResponse)?.statusCode == 200)
        }.resume()
    }

    private func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    private var authorization: String {
        Data("opencode:\(password)".utf8).base64EncodedString()
    }
}
