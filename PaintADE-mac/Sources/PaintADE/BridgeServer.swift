import Foundation

/// The wire protocol between the `paintade` CLI and the desktop app.
///
/// Transport: atomic files under `~/Library/Application Support/PaintADE/bridge/`
/// (requests in `inbox/`, responses in `outbox/`). Chosen over XPC (needs a
/// separate bundle) and a unix socket (peer-credential plumbing) because a
/// temp-file + rename is race-free, trivially observable, and the app stays
/// the authority: every request carries the per-launch capability token that
/// only processes spawned by THIS app session (env-injected) can present.
///
/// Trust boundary, stated plainly: the user login session. A 0600 session
/// file keeps other users and stale previous launches out; a malicious
/// process running as the same user with file access is outside what any
/// local file token can prevent. Attribution (agentID) is verified against
/// the live registry, so a stale agent id from an earlier launch is rejected.
enum BridgeProtocol {
    static let version = 1
    /// Requests are one-shot: if the app crashes mid-handling the request is
    /// gone (already unlinked) and the CLI times out with a clear error.
    static let requestSuffix = ".req.json"
    static let responseSuffix = ".res.json"

    struct Request: Equatable {
        let id: String
        let token: String
        /// The calling agent's stable id (env-injected), if any. Verified
        /// against the registry; nil = a plain user terminal.
        let agentID: String?
        let cmd: String
        let args: [String: String]
        let wantsJSON: Bool
    }

    enum Command: String, CaseIterable {
        case agent, task, agents, tasks, status
        case report, block, ack, retry, cancel
        case browser, focus
    }

    enum ErrorCode: String, Equatable {
        case malformed        // unreadable / wrong-shape JSON
        case unauthorized     // missing or wrong capability token
        case unknownCommand
        case invalidArgs      // missing/over-long/invalid values
        case notFound         // agent/task/id unknown
        case conflict         // illegal state transition
        case unavailable      // app starting up, provider missing, …
    }

    struct Response: Equatable {
        let requestID: String
        let ok: Bool
        let errorCode: ErrorCode?
        /// Human-readable German message — the thin CLI prints this.
        let message: String?
        /// Machine-readable payload, already serialized JSON text
        /// (object or array). Printed verbatim with --json.
        let dataJSON: String?
    }

    // MARK: Codec

    static func decodeRequest(_ data: Data) -> Request? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        guard (json["v"] as? Int) == version,
              let id = json["id"] as? String, !id.isEmpty, id.count <= 64,
              let token = json["token"] as? String,
              let cmd = json["cmd"] as? String else { return nil }
        // The request id becomes a RESPONSE FILENAME — a strict charset (no
        // separators, no dots) makes path traversal via crafted ids
        // impossible before any filesystem access happens.
        let allowedIDCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard id.rangeOfCharacter(from: allowedIDCharacters.inverted) == nil else { return nil }
        var args: [String: String] = [:]
        if let rawArgs = json["args"] as? [String: Any] {
            for (key, value) in rawArgs {
                if let string = value as? String { args[key] = string }
                else if let number = value as? NSNumber { args[key] = number.stringValue }
            }
        }
        return Request(
            id: id,
            token: token,
            // Empty strings count as absent — shells export empty env vars
            // readily, and attribution must be exact or nil, never "".
            agentID: (json["agentID"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            cmd: cmd,
            args: args,
            wantsJSON: (json["json"] as? Bool) ?? false
        )
    }

    static func encodeRequest(_ request: Request) -> Data {
        var json: [String: Any] = [
            "v": version,
            "id": request.id,
            "token": request.token,
            "cmd": request.cmd,
            "json": request.wantsJSON,
        ]
        if let agentID = request.agentID { json["agentID"] = agentID }
        json["args"] = request.args
        return (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data()
    }

    static func encodeResponse(_ response: Response) -> Data {
        var json: [String: Any] = [
            "v": version,
            "id": response.requestID,
            "ok": response.ok,
        ]
        if let errorCode = response.errorCode { json["error"] = errorCode.rawValue }
        if let message = response.message { json["message"] = message }
        if let dataJSON = response.dataJSON,
           let payload = try? JSONSerialization.jsonObject(with: Data(dataJSON.utf8)) {
            json["data"] = payload
        }
        return (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data()
    }

    // MARK: Validation

    /// Token check first, shape second — a wrong token gets `unauthorized`
    /// regardless of what else is wrong with the request.
    static func validate(_ request: Request, expectedToken: String) -> ErrorCode? {
        guard tokenMatches(request.token, expectedToken) else { return .unauthorized }
        guard Command(rawValue: request.cmd) != nil else { return .unknownCommand }
        return nil
    }

    // MARK: Token

    /// 32 cryptographically random bytes, hex-encoded. Generated once per app
    /// launch; injected into every PTY the app spawns.
    static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            // SecRandomCopyBytes only fails for invalid inputs (not the case
            // here); UUID concatenation is the paranoid fallback.
            return (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Constant-time comparison so the token cannot be brute-forced one byte
    /// at a time via timing. Equal non-empty length, then XOR-accumulate.
    static func tokenMatches(_ presented: String, _ expected: String) -> Bool {
        let presentedBytes = Array(presented.utf8)
        let expectedBytes = Array(expected.utf8)
        guard !expectedBytes.isEmpty, presentedBytes.count == expectedBytes.count else { return false }
        var difference: UInt8 = 0
        for index in 0..<expectedBytes.count {
            difference |= presentedBytes[index] ^ expectedBytes[index]
        }
        return difference == 0
    }
}

/// Per-launch session facts. The USER capability token is created lazily on
/// first access and lives ONLY in session.json (0600) — it is never injected
/// into any PTY environment. App-spawned provider cards authenticate with
/// their own per-card agent tokens instead (see BridgeAgentRegistry); plain
/// terminal cards and external user terminals take the session.json path.
enum BridgeSession {
    static let userToken = BridgeProtocol.makeToken()

    static var directory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("PaintADE", isDirectory: true)
            .appendingPathComponent("bridge", isDirectory: true)
    }
}

/// Owner-only filesystem posture for the bridge. Security claims are made
/// only when the modes actually took effect: every failure is logged, and a
/// session file that could not be restricted is NOT published (external
/// callers then fail closed instead of trusting an over-readable token).
enum BridgeFilePermissions {
    static let directoryMode: Int = 0o700
    static let fileMode: Int = 0o600

    /// The effective posix mode of a path, or nil when it cannot be read.
    static func mode(of url: URL) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.posixPermissions] as? Int
    }

    /// Creates the directory (with parents) and forces 0700. The explicit
    /// chmod neutralizes any umask the process launched under; failures are
    /// reported, never swallowed.
    @discardableResult
    static func ensureRestrictedDirectory(_ url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            NSLog("[Bridge] could not create directory \(url.path): \(error)")
            return false
        }
        guard chmod(url.path, mode_t(directoryMode)) == 0 else {
            NSLog("[Bridge] SECURITY: could not restrict \(url.path) to 0700 — bridge files may be readable by others")
            return false
        }
        return true
    }

    /// Writes data to a file that is 0600 from the moment it exists: open(2)
    /// with the mode creates it restricted, and fchmod also covers the case
    /// where the file already existed with looser modes (open's mode applies
    /// only at creation). No window of over-readability, no chmod-after-write
    /// race.
    @discardableResult
    static func writeRestricted(_ data: Data, to url: URL) -> Bool {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, mode_t(fileMode))
        guard descriptor >= 0 else {
            NSLog("[Bridge] SECURITY: could not open \(url.path) for restricted write")
            return false
        }
        guard fchmod(descriptor, mode_t(fileMode)) == 0 else {
            NSLog("[Bridge] SECURITY: could not force 0600 on \(url.path)")
            close(descriptor)
            try? FileManager.default.removeItem(at: url)
            return false
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        handle.write(data)
        // closeOnDealloc would close asynchronously; close deterministically.
        try? handle.close()
        return true
    }
}

/// Watches `bridge/inbox/`, validates + executes requests on the main queue,
/// and writes atomic responses to `bridge/outbox/`. The CLI polls for its
/// response file. One request file = exactly one execution (unlink before
/// handling), so a double event can never double-spawn an agent.
final class BridgeServer {
    /// Handlers receive the RESOLVED authority — identity decided server-side
    /// from the presented secret, never from request fields.
    typealias Handler = (BridgeProtocol.Request, CallerAuthority) -> BridgeProtocol.Response
    typealias AuthorityResolver = (String) -> CallerAuthority

    private let directory: URL
    private let userToken: String
    private let resolveAuthority: AuthorityResolver
    private let handler: Handler
    private let ioQueue = DispatchQueue(label: "PaintADE.bridge.io")
    private var directoryFD: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var sweepTimer: Timer?
    private var isSweeping = false

    /// Injected for tests / non-default layouts.
    init(
        directory: URL? = nil,
        userToken: String = BridgeSession.userToken,
        resolveAuthority: @escaping AuthorityResolver,
        handler: @escaping Handler
    ) {
        self.directory = directory ?? BridgeSession.directory
        self.userToken = userToken
        self.resolveAuthority = resolveAuthority
        self.handler = handler
    }

    var sessionToken: String { userToken }

    func start() {
        let inbox = directory.appendingPathComponent("inbox", isDirectory: true)
        let outbox = directory.appendingPathComponent("outbox", isDirectory: true)
        // Owner-only directories: the token and request traffic are nobody
        // else's business. Failures are logged by the helper and the session
        // file policy below fails closed.
        BridgeFilePermissions.ensureRestrictedDirectory(directory)
        BridgeFilePermissions.ensureRestrictedDirectory(inbox)
        BridgeFilePermissions.ensureRestrictedDirectory(outbox)

        // Leftovers belong to earlier sessions whose token no longer exists.
        clearDirectory(inbox)
        clearDirectory(outbox)
        writeSessionFile()

        // Vnode events for promptness + a slow timer as a belt-and-braces
        // sweep (directory event sources can coalesce or miss edge cases).
        directoryFD = open(inbox.path, O_EVTONLY)
        if directoryFD >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: directoryFD, eventMask: [.write, .rename, .delete], queue: ioQueue)
            source.setEventHandler { [weak self] in self?.scheduleSweep() }
            source.setCancelHandler { [fd = directoryFD] in close(fd) }
            source.resume()
            self.source = source
        }
        sweepTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.scheduleSweep()
        }
        scheduleSweep()
    }

    func stop() {
        sweepTimer?.invalidate()
        sweepTimer = nil
        source?.cancel()
        source = nil
    }

    deinit {
        sweepTimer?.invalidate()
        source?.cancel()
    }

    /// Coalesces bursts of inode events into one sweep.
    private func scheduleSweep() {
        ioQueue.async { [weak self] in
            guard let self, !self.isSweeping else { return }
            self.isSweeping = true
            defer { self.isSweeping = false }
            self.sweepInbox()
        }
    }

    private func sweepInbox() {
        let inbox = directory.appendingPathComponent("inbox", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: inbox,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let requests = entries
            .filter { $0.path.hasSuffix(BridgeProtocol.requestSuffix) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for requestURL in requests {
            handleRequestFile(requestURL)
        }
    }

    private func handleRequestFile(_ url: URL) {
        let requestID = url.lastPathComponent
            .replacingOccurrences(of: BridgeProtocol.requestSuffix, with: "")
        // Unlink FIRST: exactly-once execution even under duplicate events.
        guard let data = try? Data(contentsOf: url) else {
            try? FileManager.default.removeItem(at: url)
            DispatchQueue.main.async { [weak self] in
                self?.writeResponse(BridgeProtocol.Response(
                    requestID: requestID,
                    ok: false,
                    errorCode: .malformed,
                    message: "Anfrage war nicht lesbar.",
                    dataJSON: nil
                ))
            }
            return
        }
        try? FileManager.default.removeItem(at: url)

        // App state mutations belong on the main queue; the CLI just polls.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let response: BridgeProtocol.Response
            if let request = BridgeProtocol.decodeRequest(data) {
                response = self.executeValidated(request)
            } else {
                response = BridgeProtocol.Response(
                    requestID: requestID,
                    ok: false,
                    errorCode: .malformed,
                    message: "Anfrage war nicht lesbar.",
                    dataJSON: nil
                )
            }
            self.writeResponse(response)
        }
    }

    /// Rejected requests are security-relevant — the app shell audits them
    /// even though no handler ever runs.
    var onRejected: ((BridgeProtocol.Request, BridgeProtocol.ErrorCode) -> Void)?

    private func executeValidated(_ request: BridgeProtocol.Request) -> BridgeProtocol.Response {
        // THE SECURITY CORE: authority comes from the presented secret,
        // resolved server-side. .none denies everything — an absent or
        // unknown identity never falls through to user rights.
        let authority = resolveAuthority(request.token)
        guard authority != .none else {
            onRejected?(request, .unauthorized)
            return BridgeProtocol.Response(
                requestID: request.id, ok: false, errorCode: .unauthorized,
                message: "Zugriff verweigert: kein gültiges Token — ohne Berechtigung keine Benutzerrechte.",
                dataJSON: nil
            )
        }
        guard BridgeProtocol.Command(rawValue: request.cmd) != nil else {
            onRejected?(request, .unknownCommand)
            return BridgeProtocol.Response(
                requestID: request.id, ok: false, errorCode: .unknownCommand,
                message: "Unbekannter Befehl.", dataJSON: nil
            )
        }
        return handler(request, authority)
    }

    private func writeResponse(_ response: BridgeProtocol.Response) {
        let outbox = directory.appendingPathComponent("outbox", isDirectory: true)
        let destination = outbox.appendingPathComponent(response.requestID + BridgeProtocol.responseSuffix)
        atomicWrite(BridgeProtocol.encodeResponse(response), to: destination)
    }

    private func writeSessionFile() {
        let session: [String: Any] = [
            "v": BridgeProtocol.version,
            // Key stays "token": the session file publishes the USER
            // capability exclusively. Agent tokens never touch disk here.
            "token": userToken,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
        ]
        let url = directory.appendingPathComponent("session.json")
        guard let data = try? JSONSerialization.data(withJSONObject: session, options: [.sortedKeys]) else { return }
        // Fail closed: a session file that is not guaranteed 0600 is not
        // published at all — external CLI calls then fail cleanly instead of
        // trusting a token other local users could read.
        guard BridgeFilePermissions.writeRestricted(data, to: url) else {
            NSLog("[Bridge] SECURITY: session.json not published — capability token stays process-internal")
            try? FileManager.default.removeItem(at: url)
            return
        }
    }

    /// tmp file in the same directory + POSIX rename(2) = the poller either
    /// sees the old state or the complete file, never a partial write. The
    /// temp file is 0600 from creation, so no loose-permission artifact ever
    /// exists, even transiently.
    private func atomicWrite(_ data: Data, to destination: URL) {
        let temporary = destination.appendingPathExtension("tmp-\(ProcessInfo.processInfo.processIdentifier)")
        guard BridgeFilePermissions.writeRestricted(data, to: temporary) else {
            NSLog("[Bridge] could not stage \(destination.lastPathComponent)")
            return
        }
        let renamed: Bool = temporary.withUnsafeFileSystemRepresentation { (source: UnsafePointer<CChar>?) -> Bool in
            guard let source else { return false }
            return destination.withUnsafeFileSystemRepresentation { (target: UnsafePointer<CChar>?) -> Bool in
                guard let target else { return false }
                return rename(source, target) == 0
            }
        }
        if !renamed {
            try? FileManager.default.removeItem(at: temporary)
            NSLog("[Bridge] could not publish \(destination.lastPathComponent)")
        }
    }

    private func clearDirectory(_ url: URL) {
        let entries = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        for entry in entries { try? FileManager.default.removeItem(at: entry) }
    }
}
