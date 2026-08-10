import Foundation
import Darwin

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
    /// File framing limits apply before JSON parsing. This keeps an
    /// unauthenticated same-user process from making the bridge read arbitrary
    /// amounts of data. Response payloads are encoded with a bounded writer
    /// before they are wrapped in the final response envelope.
    static let maximumRequestBytes = 128 * 1024
    static let maximumResponseBytes = 512 * 1024
    /// Leave headroom for the response envelope, request id, status and
    /// message. The final encoder still applies the complete wire limit.
    static let maximumResponsePayloadBytes = 480 * 1024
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
        case agents
        case preview, browser, focus
        /// Lightweight board compatibility surface. It has no claim protocol
        /// and remains separate from role-neutral peer messaging.
        case spawn, assign, result, collect, board
        /// Role-neutral peer collaboration — the current MCP product surface.
        case peerSpawn = "peer_spawn"
        case peerSend = "peer_send"
        case peerInbox = "peer_inbox"
        case peerGet = "peer_get"
        case peerComplete = "peer_complete"
        case memoryWrite = "memory_write"
        case memoryRead = "memory_read"
        case memorySearch = "memory_search"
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
        /// Human-readable English message — the thin CLI prints this.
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
              let token = json["token"] as? String, token.count <= 128,
              let cmd = json["cmd"] as? String, !cmd.isEmpty, cmd.count <= 80 else { return nil }
        // The request id becomes a RESPONSE FILENAME — a strict charset (no
        // separators, no dots) makes path traversal via crafted ids
        // impossible before any filesystem access happens.
        let allowedIDCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard id.rangeOfCharacter(from: allowedIDCharacters.inverted) == nil else { return nil }
        var args: [String: String] = [:]
        if let rawArgs = json["args"] as? [String: Any] {
            // Hard wire caps: an over-long value is malformed, never a
            // silent drop — and bounds what any caller (even an
            // UNAUTHENTICATED one via onRejected) can push toward audit/
            // rendering paths.
            guard rawArgs.count <= 32 else { return nil }
            for (key, value) in rawArgs {
                guard !key.isEmpty, key.count <= 80 else { return nil }
                let stringValue: String?
                if let string = value as? String { stringValue = string }
                else if let number = value as? NSNumber { stringValue = number.stringValue }
                else { return nil }
                guard let stringValue, stringValue.count <= 12_000 else { return nil }
                args[key] = stringValue
            }
        }
        let agentID = (json["agentID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard agentID.map({ $0.count <= 160 }) ?? true else { return nil }
        return Request(
            id: id,
            token: token,
            // Empty strings count as absent — shells export empty env vars
            // readily, and attribution must be exact or nil, never "".
            agentID: agentID,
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
        let payloadData: Data?
        if let dataJSON = response.dataJSON {
            guard dataJSON.utf8.count <= maximumResponsePayloadBytes,
                  let candidate = dataJSON.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: candidate, options: [.fragmentsAllowed])) != nil else {
                return encodeResponseBody(
                    Response(
                        requestID: response.requestID,
                        ok: false,
                        errorCode: .unavailable,
                        message: "The response payload was invalid or exceeded the bridge size limit.",
                        dataJSON: nil
                    ),
                    payloadData: nil
                )
            }
            payloadData = candidate
        } else {
            payloadData = nil
        }

        let encoded = encodeResponseBody(response, payloadData: payloadData)
        guard encoded.count <= maximumResponseBytes else {
            return encodeResponseBody(
                Response(
                    requestID: response.requestID,
                    ok: false,
                    errorCode: .unavailable,
                    message: "The response exceeded the bridge size limit.",
                    dataJSON: nil
                ),
                payloadData: nil
            )
        }
        return encoded
    }

    /// Converts an app-owned Foundation value to JSON without first asking
    /// JSONSerialization to materialize the entire object graph. Once the
    /// byte budget is exhausted the conversion stops and returns nil.
    static func boundedJSONData(_ value: Any, maximumBytes: Int = maximumResponsePayloadBytes) -> Data? {
        guard maximumBytes > 0 else { return nil }
        var writer = BoundedJSONWriter(maximumBytes: maximumBytes)
        guard writer.append(value), !writer.data.isEmpty else { return nil }
        return writer.data
    }

    private static func encodeResponseBody(_ response: Response, payloadData: Data?) -> Data {
        var json: [String: Any] = [
            "v": version,
            "id": response.requestID,
            "ok": response.ok,
        ]
        if let errorCode = response.errorCode { json["error"] = errorCode.rawValue }
        if let message = response.message { json["message"] = message }
        guard var encoded = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) else {
            return Data()
        }
        guard let payloadData else { return encoded }
        guard encoded.last == UInt8(ascii: "}") else { return encoded }
        encoded.removeLast()
        encoded.append(contentsOf: Data(",\"data\":".utf8))
        encoded.append(payloadData)
        encoded.append(UInt8(ascii: "}"))
        return encoded
    }

    private struct BoundedJSONWriter {
        let maximumBytes: Int
        var data = Data()

        mutating func append(_ value: Any, depth: Int = 0) -> Bool {
            guard depth <= 32 else { return false }

            if let dictionary = value as? [String: Any] {
                guard appendASCII("{") else { return false }
                for (index, key) in dictionary.keys.sorted().enumerated() {
                    if index > 0, !appendASCII(",") { return false }
                    guard appendScalar(key), appendASCII(":"), let child = dictionary[key], append(child, depth: depth + 1) else {
                        return false
                    }
                }
                return appendASCII("}")
            }

            if let array = value as? [Any] {
                guard appendASCII("[") else { return false }
                for (index, child) in array.enumerated() {
                    if index > 0, !appendASCII(",") { return false }
                    guard append(child, depth: depth + 1) else { return false }
                }
                return appendASCII("]")
            }

            if value is NSNull {
                return appendASCII("null")
            }

            return appendScalar(value)
        }

        private mutating func appendScalar(_ value: Any) -> Bool {
            let scalar: Any
            switch value {
            case let value as String:
                scalar = value
            case let value as Bool:
                scalar = NSNumber(value: value)
            case let value as Int:
                scalar = NSNumber(value: value)
            case let value as Int64:
                scalar = NSNumber(value: value)
            case let value as UInt:
                scalar = NSNumber(value: value)
            case let value as Double:
                scalar = NSNumber(value: value)
            case let value as Float:
                scalar = NSNumber(value: value)
            case let value as NSNumber:
                scalar = value
            default:
                return false
            }
            guard let encoded = try? JSONSerialization.data(withJSONObject: scalar, options: [.fragmentsAllowed]) else {
                return false
            }
            guard data.count + encoded.count <= maximumBytes else { return false }
            data.append(contentsOf: encoded)
            return true
        }

        private mutating func appendASCII(_ value: String) -> Bool {
            let encoded = Data(value.utf8)
            guard data.count + encoded.count <= maximumBytes else { return false }
            data.append(contentsOf: encoded)
            return true
        }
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

    /// Shapes a request field for AUDIT use: ≤80 chars, control characters
    /// stripped, trimmed. The audit trail must stay content-free and bounded
    /// no matter what a caller puts into id-shaped fields.
    static func auditShape(_ raw: String?) -> String {
        guard let raw else { return "" }
        let stripped = String(raw.unicodeScalars.filter {
            !CharacterSet.newlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        })
        return String(stripped.trimmingCharacters(in: .whitespaces).prefix(80))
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

    /// Non-secret process identity handed only to provider PTYs alongside
    /// their scoped agent token. It lets the bundled MCP facade reject an
    /// orphaned provider after PaintADE has exited without reading the user
    /// capability from session.json. `lstart` changes when a PID is reused,
    /// which makes this stricter than a bare `kill(pid, 0)` probe.
    static let processLiveness: (pid: Int32, start: String)? = {
        let pid = ProcessInfo.processInfo.processIdentifier
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-p", "\(pid)", "-o", "lstart="]
        // The CLI verifier uses the same fixed POSIX locale. `lstart` is
        // otherwise localized, which would make a healthy agent appear stale
        // when its provider child has a different locale from the app.
        process.environment = ["LC_ALL": "C"]
        let output = Pipe()
        process.standardOutput = output
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let start = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        return start.isEmpty ? nil : (pid, start)
    }()

    static var directory: URL {
        PaintADEPaths.bridgeDirectory
    }
}

/// Owner-only filesystem posture for the bridge and config. Security claims
/// are made only when the modes actually took effect: every failure is
/// logged with a SECURITY prefix, and a session file that could not be
/// restricted is NOT published (external callers then fail closed instead
/// of trusting an over-readable token).
///
/// umask accounting (pinned by tests):
/// - open(2) creation mode = requested & ~umask, applied ONLY at creation —
///   0600 from creation can only come out stricter, never looser; the danger
///   case is pre-existing files, which is why fchmod exists.
/// - fchmod/chmod never consult umask — they ARE the enforcement point;
///   fchmod is fd-based (immune to rename/symlink swaps after open).
/// - createDirectory attributes pass through mkdir(2) → umask-masked, hence
///   the explicit chmod.
/// - Data.write(.atomic)/FileHandle(forWritingTo:) offer NO mode control —
///   never for anything sensitive; atomicWriteRestricted is the one path.
enum BridgeFilePermissions {
    static let directoryMode: Int = 0o700
    static let fileMode: Int = 0o600

    /// The effective posix mode of a path, or nil when it cannot be read.
    /// (Extended ACLs are not reflected — documented accepted residual.)
    static func mode(of url: URL) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.posixPermissions] as? Int
    }

    /// Creates the directory (with parents, 0700 attributes so even
    /// intermediates start restricted) and forces 0700 on the leaf. The
    /// explicit chmod neutralizes any umask; failures are reported, never
    /// swallowed.
    @discardableResult
    static func ensureRestrictedDirectory(_ url: URL) -> Bool {
        guard !isSymbolicLink(url) else {
            PaintADELog.event("Bridge", "security rejection", fields: ["reason": "symbolic-link-directory"])
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: directoryMode)]
            )
        } catch {
            PaintADELog.failure("Bridge", "directory creation failed", error: error)
            return false
        }
        guard isNonSymlinkDirectory(url) else {
            PaintADELog.event("Bridge", "security rejection", fields: ["reason": "not-directory"])
            return false
        }
        guard chmod(url.path, mode_t(directoryMode)) == 0 else {
            PaintADELog.event("Bridge", "security rejection", fields: ["reason": "directory-mode"])
            return false
        }
        return true
    }

    static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    static func isNonSymlinkDirectory(_ url: URL) -> Bool {
        guard !isSymbolicLink(url),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeDirectory
    }

    /// Read through an already-open, no-follow descriptor. The size is
    /// checked again while reading so a growing regular file cannot bypass
    /// the initial stat check. A request consumer can unlink the pathname
    /// immediately after the safe open, preserving exactly-once file framing
    /// without reopening the symlink/race window.
    static func readRestricted(_ url: URL, maximumBytes: Int, unlinkAfterOpen: Bool = false) -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        if unlinkAfterOpen, unlink(url.path) != 0 {
            PaintADELog.event("Bridge", "request consume rejected", fields: ["reason": "unlink-failed", "errno": String(errno)])
            close(descriptor)
            return nil
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= off_t(maximumBytes) else {
            close(descriptor)
            return nil
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
            try handle.close()
            return data.count <= maximumBytes ? data : nil
        } catch {
            try? handle.close()
            return nil
        }
    }

    /// Writes data to a file that is 0600 from the moment it exists and is
    /// VERIFIED 0600 before any content lands:
    /// - O_NOFOLLOW refuses symlinked final components — predictable temp
    ///   names inside a same-user-writable directory must not become a
    ///   truncate/fchmod/overwrite vector for a planted symlink (ELOOP →
    ///   fail closed). Legitimate pre-existing REGULAR files still work.
    /// - fchmod covers pre-existing files (open's mode applies only at
    ///   creation); fstat then asserts the mode actually took.
    /// - write(contentsOf:) is catchable — an I/O error removes the staged
    ///   file and returns false instead of raising an uncatchable
    ///   NSException on the main queue.
    @discardableResult
    static func writeRestricted(_ data: Data, to url: URL) -> Bool {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(fileMode))
        guard descriptor >= 0 else {
            PaintADELog.event("Bridge", "restricted write rejected", fields: ["reason": "open-failed", "errno": String(errno)])
            return false
        }
        guard fchmod(descriptor, mode_t(fileMode)) == 0 else {
            PaintADELog.event("Bridge", "restricted write rejected", fields: ["reason": "file-mode"])
            close(descriptor)
            try? FileManager.default.removeItem(at: url)
            return false
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, Int(info.st_mode & 0o7777) == fileMode else {
            PaintADELog.event("Bridge", "restricted write rejected", fields: ["reason": "mode-verification"])
            close(descriptor)
            try? FileManager.default.removeItem(at: url)
            return false
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            return true
        } catch {
            PaintADELog.failure("Bridge", "restricted write failed", error: error)
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            return false
        }
    }

    /// The ONE audited atomic publish path: tmp file (0600 from creation) +
    /// rename(2) — a poller never sees a partial write, and no loose-mode
    /// artifact ever exists, even transiently.
    @discardableResult
    static func atomicWriteRestricted(_ data: Data, to destination: URL) -> Bool {
        let temporary = destination.appendingPathExtension(
            "tmp-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
        )
        guard writeRestricted(data, to: temporary) else {
            PaintADELog.event("Bridge", "atomic stage failed")
            return false
        }
        let renamed: Bool = temporary.withUnsafeFileSystemRepresentation { (source: UnsafePointer<CChar>?) -> Bool in
            guard let source else { return false }
            return destination.withUnsafeFileSystemRepresentation { (target: UnsafePointer<CChar>?) -> Bool in
                guard let target else { return false }
                return rename(source, target) == 0
            }
        }
        guard renamed else {
            try? FileManager.default.removeItem(at: temporary)
            PaintADELog.event("Bridge", "atomic publish failed")
            return false
        }
        return true
    }
}

/// Owns the bridge directory for exactly one live PaintADE process.
///
/// The descriptor stays open for the lifetime of the server.  `flock` is
/// released by the kernel when the app crashes, so a stale lock file does not
/// block the next launch and a second instance can never clear the first
/// instance's inbox/outbox before it has acquired ownership.
final class BridgeInstanceLock {
    private let url: URL
    private var descriptor: Int32 = -1

    init(url: URL) {
        self.url = url
    }

    var isHeld: Bool { descriptor >= 0 }

    func acquire() -> Bool {
        if descriptor >= 0 { return true }
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW, mode_t(BridgeFilePermissions.fileMode))
        guard fd >= 0 else { return false }
        guard fchmod(fd, mode_t(BridgeFilePermissions.fileMode)) == 0 else {
            close(fd)
            return false
        }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              Int(info.st_mode & 0o7777) == BridgeFilePermissions.fileMode else {
            close(fd)
            return false
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        descriptor = fd
        return true
    }

    func release() {
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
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
    private let instanceLock: BridgeInstanceLock
    private var directoryFD: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var sweepTimer: Timer?
    private var isSweeping = false
    private var didStart = false

    /// A response left behind by a timed-out CLI is useful only briefly.  The
    /// CLI removes responses it receives; this TTL covers the race where the
    /// app finishes after the caller has already timed out.
    static let artifactRetention: TimeInterval = 120

    /// Injected for tests / non-default layouts.
    init(
        directory: URL? = nil,
        userToken: String = BridgeSession.userToken,
        resolveAuthority: @escaping AuthorityResolver,
        handler: @escaping Handler
    ) {
        let bridgeDirectory = directory ?? BridgeSession.directory
        self.directory = bridgeDirectory
        self.userToken = userToken
        self.resolveAuthority = resolveAuthority
        self.handler = handler
        self.instanceLock = BridgeInstanceLock(
            url: bridgeDirectory.appendingPathComponent("instance.lock")
        )
    }

    var sessionToken: String { userToken }

    /// Security-relevant filesystem failures, surfaced to the audit trail —
    /// "logged loudly" means visible in the activity overview, not only NSLog.
    var onPermissionsFailure: ((String) -> Void)?
    /// Called when the server cannot safely own the bridge directory.  The
    /// app treats this as a startup failure instead of silently sharing files.
    var onStartFailure: ((String) -> Void)?

    @discardableResult
    func start() -> Bool {
        guard !didStart else { return true }
        let inbox = directory.appendingPathComponent("inbox", isDirectory: true)
        let outbox = directory.appendingPathComponent("outbox", isDirectory: true)
        guard BridgeFilePermissions.ensureRestrictedDirectory(directory) else {
            onStartFailure?("The bridge directory could not be created with owner-only permissions.")
            return false
        }
        guard instanceLock.acquire() else {
            onStartFailure?("PaintADE is already running; the second bridge instance was stopped safely.")
            return false
        }
        // Owner-only directories: the token and request traffic are nobody
        // else's business. A regular directory with a mode-enforcement
        // failure keeps the agent-only fallback alive, but a symlink or other
        // path-type mismatch aborts startup before any watcher or cleanup can
        // follow it.
        let directoryRestricted = BridgeFilePermissions.ensureRestrictedDirectory(directory)
        let inboxRestricted = BridgeFilePermissions.ensureRestrictedDirectory(inbox)
        let outboxRestricted = BridgeFilePermissions.ensureRestrictedDirectory(outbox)
        guard BridgeFilePermissions.isNonSymlinkDirectory(inbox),
              BridgeFilePermissions.isNonSymlinkDirectory(outbox) else {
            onStartFailure?("The bridge inbox and outbox must be regular directories, not symlinks or files.")
            stop()
            return false
        }
        let directoriesRestricted = directoryRestricted && inboxRestricted && outboxRestricted

        // Leftovers belong to earlier sessions whose token no longer exists.
        clearDirectory(inbox)
        clearDirectory(outbox)
        if directoriesRestricted {
            _ = writeSessionFile()
        } else {
            removeSessionFile()
            onPermissionsFailure?("Bridge directories are not owner-only — session.json was not published")
        }

        // Vnode events for promptness + a slow timer as a belt-and-braces
        // sweep (directory event sources can coalesce or miss edge cases).
        directoryFD = open(inbox.path, O_EVTONLY)
        guard directoryFD >= 0 else {
            onStartFailure?("The bridge inbox could not be monitored.")
            stop()
            return false
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: directoryFD, eventMask: [.write, .rename, .delete], queue: ioQueue)
        source.setEventHandler { [weak self] in self?.scheduleSweep() }
        source.setCancelHandler { [fd = directoryFD] in close(fd) }
        source.resume()
        self.source = source
        sweepTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.scheduleSweep()
        }
        didStart = true
        scheduleSweep()
        return true
    }

    func stop() {
        didStart = false
        sweepTimer?.invalidate()
        sweepTimer = nil
        source?.cancel()
        source = nil
        directoryFD = -1
        removeSessionFile()
        instanceLock.release()
    }

    deinit {
        stop()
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
        sweepExpiredArtifacts()
    }

    private func handleRequestFile(_ url: URL) {
        let requestID = url.lastPathComponent
            .replacingOccurrences(of: BridgeProtocol.requestSuffix, with: "")
        // Open through the no-follow descriptor and unlink the pathname before
        // reading. The descriptor-backed read closes the symlink/race window
        // while preserving exactly-once processing if the app crashes later.
        guard let data = BridgeFilePermissions.readRestricted(
            url,
            maximumBytes: BridgeProtocol.maximumRequestBytes,
            unlinkAfterOpen: true
        ) else {
            try? FileManager.default.removeItem(at: url)
            DispatchQueue.main.async { [weak self] in
                self?.writeResponse(BridgeProtocol.Response(
                    requestID: requestID,
                    ok: false,
                    errorCode: .malformed,
                    message: "The request could not be read safely or exceeded the size limit.",
                    dataJSON: nil
                ))
            }
            return
        }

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
                    message: "The request could not be read.",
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
                message: "Access denied: no valid token — without authorization there are no user rights.",
                dataJSON: nil
            )
        }
        guard BridgeProtocol.Command(rawValue: request.cmd) != nil else {
            onRejected?(request, .unknownCommand)
            return BridgeProtocol.Response(
                requestID: request.id, ok: false, errorCode: .unknownCommand,
                message: "Unknown command.", dataJSON: nil
            )
        }
        return handler(request, authority)
    }

    private func writeResponse(_ response: BridgeProtocol.Response) {
        let outbox = directory.appendingPathComponent("outbox", isDirectory: true)
        let destination = outbox.appendingPathComponent(response.requestID + BridgeProtocol.responseSuffix)
        let encoded = BridgeProtocol.encodeResponse(response)
        let data: Data
        if encoded.count > BridgeProtocol.maximumResponseBytes {
            data = BridgeProtocol.encodeResponse(BridgeProtocol.Response(
                requestID: response.requestID,
                ok: false,
                errorCode: .unavailable,
                message: "The response exceeded the bridge size limit.",
                dataJSON: nil
            ))
        } else {
            data = encoded
        }
        atomicWrite(data, to: destination)
    }

    private func writeSessionFile() -> Bool {
        guard let liveness = BridgeSession.processLiveness else {
            NSLog("[Bridge] SECURITY: session.json not published — process liveness unavailable")
            onPermissionsFailure?("session.json was not published — process identity cannot be verified")
            return false
        }
        let session: [String: Any] = [
            "v": BridgeProtocol.version,
            // Key stays "token": the session file publishes the USER
            // capability exclusively. Agent tokens never touch disk here.
            "token": userToken,
            "pid": Int(liveness.pid),
            // Non-secret process identity; the CLI checks it with the same
            // C locale before trusting either user or agent transport.
            "start": liveness.start,
        ]
        let url = directory.appendingPathComponent("session.json")
        guard let data = try? JSONSerialization.data(withJSONObject: session, options: [.sortedKeys]) else { return false }
        // One publish path for everything (tmp + rename): a CLI polling
        // during startup can never observe a truncated/half-written
        // session.json, and the file is 0600-verified before rename.
        // Fail closed: not guaranteed restricted ⇒ not published — external
        // CLI calls then fail cleanly instead of trusting a token other
        // local users could read.
        guard BridgeFilePermissions.atomicWriteRestricted(data, to: url) else {
            NSLog("[Bridge] SECURITY: session.json not published — capability token stays process-internal")
            try? FileManager.default.removeItem(at: url)
            onPermissionsFailure?("session.json was not verified as 0600 — not published")
            return false
        }
        return true
    }

    /// Responses publish through the one audited atomic path (restricted
    /// temp file + rename), so a poller never sees a partial write and no
    /// loose-mode artifact exists, even transiently.
    private func atomicWrite(_ data: Data, to destination: URL) {
        if !BridgeFilePermissions.atomicWriteRestricted(data, to: destination) {
            onPermissionsFailure?("The bridge response could not be written safely: \(destination.lastPathComponent)")
        }
    }

    private func clearDirectory(_ url: URL) {
        guard !BridgeFilePermissions.isSymbolicLink(url) else { return }
        let entries = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        for entry in entries { try? FileManager.default.removeItem(at: entry) }
    }

    private func removeSessionFile() {
        let url = directory.appendingPathComponent("session.json")
        try? FileManager.default.removeItem(at: url)
    }

    /// Deletes only PaintADE bridge artifacts that have exceeded the bounded
    /// retention window.  Unknown files are left untouched so a diagnostic
    /// artifact cannot be mistaken for a request or response.
    private func sweepExpiredArtifacts() {
        let now = Date()
        let directories = [
            directory.appendingPathComponent("inbox", isDirectory: true),
            directory.appendingPathComponent("outbox", isDirectory: true),
        ]
        for folder in directories {
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for entry in entries {
                let name = entry.lastPathComponent
                let isRequest = name.hasSuffix(BridgeProtocol.requestSuffix)
                let isResponse = name.hasSuffix(BridgeProtocol.responseSuffix)
                let isTemporary = name.contains(".tmp")
                guard isRequest || isResponse || isTemporary else { continue }
                let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? nil
                guard let modified, now.timeIntervalSince(modified) > Self.artifactRetention else { continue }
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }
}
