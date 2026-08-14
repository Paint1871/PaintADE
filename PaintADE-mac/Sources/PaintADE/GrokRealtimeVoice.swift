import AppKit
import AVFoundation
import Foundation
import QuartzCore

/// Resolves the target of a Grok close request when the user refers to the
/// currently selected card instead of saying its name ("close it").
/// Explicit names always win, including custom names that happen to look like
/// pronouns. The fallback is deliberately conservative: focused card first,
/// sole open card second, otherwise no target.
enum GrokVoiceCloseTarget {
    private static let contextualReferences: Set<String> = [
        "den", "den agent", "den agenten", "den hier", "den da",
        "diesen", "diesen agent", "diesen agenten", "diesen hier", "diesen da",
        "ihn", "sie", "die", "agent", "agenten",
        "the one", "that one", "this one", "it",
    ]

    static func resolve(
        requestedName: String?,
        focusedName: String?,
        openNames: [String]
    ) -> String? {
        let requested = normalized(requestedName)
        if let requested {
            if let exact = openNames.first(where: { $0.lowercased() == requested }) {
                return exact
            }
            if !contextualReferences.contains(requested) {
                return IntentParser.fuzzyMatch(requested, in: openNames)
            }
        }

        if let focusedName,
           let focused = openNames.first(where: { $0.caseInsensitiveCompare(focusedName) == .orderedSame }) {
            return focused
        }
        return openNames.count == 1 ? openNames[0] : nil
    }

    static func isContextualReference(_ value: String?) -> Bool {
        guard let normalized = normalized(value) else { return true }
        return contextualReferences.contains(normalized)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let words = value
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        guard !words.isEmpty else { return nil }
        return words.joined(separator: " ")
    }
}

/// Resolves a browser-card reference for the Realtime Voice tools. Browser
/// cards have stable ids, but speech is more likely to provide the visible
/// page title (or a contextual phrase such as “den Browser”).
enum GrokVoiceBrowserCloseTarget {
    struct Candidate: Equatable {
        let id: String
        let title: String
    }

    private static let contextualReferences: Set<String> = [
        "den", "den browser", "den browser hier", "den browser da",
        "den browserkarte", "den browserkarten", "die browserkarte",
        "diesen browser", "diesen browser hier", "diesen browser da",
        "diese browserkarte", "die karte", "diese karte", "browser",
        "browserkarte", "browserkarten", "the one", "that one", "this one", "it",
    ]

    static func resolve(
        requestedReference: String?,
        focusedID: String?,
        open: [Candidate]
    ) -> String? {
        let rawReference = requestedReference?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawReference,
           !rawReference.isEmpty,
           let exactID = open.first(where: { $0.id.caseInsensitiveCompare(rawReference) == .orderedSame }) {
            return exactID.id
        }
        let requested = normalized(requestedReference)
        if let requested {
            if let exactTitle = open.first(where: { $0.title.caseInsensitiveCompare(requested) == .orderedSame }) {
                return exactTitle.id
            }
            if !contextualReferences.contains(requested),
               let fuzzyTitle = IntentParser.fuzzyMatch(requested, in: open.map(\.title)),
               let match = open.first(where: { $0.title == fuzzyTitle }) {
                return match.id
            }
            if !contextualReferences.contains(requested) {
                return nil
            }
        }

        if let focusedID,
           let focused = open.first(where: { $0.id.caseInsensitiveCompare(focusedID) == .orderedSame }) {
            return focused.id
        }
        return open.count == 1 ? open[0].id : nil
    }

    static func isContextualReference(_ value: String?) -> Bool {
        guard let normalized = normalized(value) else { return true }
        return contextualReferences.contains(normalized)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let words = value
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        guard !words.isEmpty else { return nil }
        return words.joined(separator: " ")
    }
}

/// Native macOS xAI Realtime Voice client.
///
/// The browser prototype used the same ephemeral-client-secret flow as
/// pi-spacexai, but the product path is now entirely native: AVAudioEngine
/// captures and plays PCM audio, URLSessionWebSocketTask carries Realtime
/// events, and PaintADE's existing tool bridge handles agent actions.
struct GrokAudioSendBuffer: Equatable {
    let capacity: Int
    private(set) var frames: [String] = []
    private(set) var droppedFrames = 0

    init(capacity: Int = 1) {
        self.capacity = max(1, capacity)
    }

    @discardableResult
    mutating func enqueue(_ frame: String) -> Bool {
        guard !frame.isEmpty else { return false }
        var dropped = false
        if frames.count >= capacity {
            frames.removeFirst()
            droppedFrames += 1
            dropped = true
        }
        frames.append(frame)
        return dropped
    }

    mutating func dequeue() -> String? {
        guard !frames.isEmpty else { return nil }
        return frames.removeFirst()
    }

    mutating func removeAll() {
        frames.removeAll(keepingCapacity: true)
    }
}

/// Keeps function-call outputs together until the provider has finished the
/// response that produced them. Realtime may emit more than one tool call for
/// a response; only one response.create belongs after all outputs are sent.
struct GrokToolBatchTracker {
    private var pendingCallIDs = Set<String>()
    private var responseFinished = false
    private var responseRequested = false
    private(set) var hasCalls = false

    mutating func reset() {
        pendingCallIDs.removeAll(keepingCapacity: true)
        responseFinished = false
        responseRequested = false
        hasCalls = false
    }

    mutating func registerCall(_ callID: String) {
        guard pendingCallIDs.insert(callID).inserted else { return }
        hasCalls = true
    }

    /// Returns true when the caller should send the single continuation.
    mutating func markResponseFinished() -> Bool {
        responseFinished = true
        return takeResponseRequest()
    }

    /// Returns nil for a duplicate/unknown completion, otherwise whether the
    /// final response.create is now ready.
    mutating func finishCall(_ callID: String) -> Bool? {
        guard pendingCallIDs.remove(callID) != nil else { return nil }
        return takeResponseRequest()
    }

    private mutating func takeResponseRequest() -> Bool {
        guard hasCalls, responseFinished, pendingCallIDs.isEmpty, !responseRequested else {
            return false
        }
        responseRequested = true
        return true
    }
}

/// Local safety gate for speaker playback. Voice processing is the primary
/// echo cancellation path, but the gate makes a failed/weak AEC configuration
/// harmless: PaintADE never uploads its own answer as a new user turn.
struct GrokVoiceOutputGate {
    private(set) var isInputBlocked = false

    mutating func assistantOutputStarted() {
        isInputBlocked = true
    }

    mutating func assistantOutputFinished() {
        isInputBlocked = false
    }

    mutating func reset() {
        isInputBlocked = false
    }
}

final class GrokRealtimeVoiceController: NSObject, URLSessionWebSocketDelegate {
    typealias ToolHandler = (
        _ name: String,
        _ arguments: [String: Any],
        _ completion: @escaping ([String: Any]) -> Void
    ) -> Void

    enum VoiceError: LocalizedError {
        case microphoneDenied
        case noInputDevice
        case audioStartFailed(stage: String, code: Int?)
        case invalidClientSecret
        case invalidServerResponse
        case connectionFailed
        case handshakeTimedOut
        case server(String)

        var errorDescription: String? {
            switch self {
            case .microphoneDenied:
                return "Microphone access was not granted."
            case .noInputDevice:
                return "No microphone input is available."
            case .audioStartFailed(let stage, let code):
                let codeDetail = code.map { ", OSStatus \($0)" } ?? ""
                return "The native audio engine could not be started (\(stage)\(codeDetail))."
            case .invalidClientSecret:
                return "xAI did not provide a valid Realtime client secret."
            case .invalidServerResponse:
                return "xAI returned an invalid Realtime response."
            case .connectionFailed:
                return "Grok Realtime could not connect."
            case .handshakeTimedOut:
                return "Grok Realtime did not confirm the session handshake in time."
            case .server(let message):
                let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty
                    ? "Grok Realtime reported a session error."
                    : "Grok Realtime: \(String(clean.prefix(400)))"
            }
        }
    }

    private let oauth: GrokOAuthStore
    private let model: String
    private let voice: String
    private let idleTimeout: TimeInterval
    private let toolHandler: ToolHandler
    private let audioQueue = DispatchQueue(label: "com.paintade.grok-native-audio", qos: .userInitiated)
    private let audioQueueKey = DispatchSpecificKey<Void>()
    private let controlQueue = DispatchQueue(label: "com.paintade.grok-native-control", qos: .userInitiated)
    private let toolQueue = DispatchQueue(label: "com.paintade.grok-native-tools", qos: .userInitiated)
    private let toolStateQueue = DispatchQueue(label: "com.paintade.grok-native-tool-state", qos: .userInitiated)
    /// At most two capture callbacks may be waiting for the serial audio
    /// worker. A stalled socket therefore drops frames at the edge instead
    /// of growing a GCD block queue.
    private let audioWorkGate = DispatchSemaphore(value: 2)
    private let stateLock = NSLock()
    private var runtimeGeneration: UInt64 = 0
    static let requestTimeout: TimeInterval = 15
    static let handshakeTimeout: TimeInterval = 15

    private var urlSession: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var inputConverter: AVAudioConverter?
    private var inputTargetFormat: AVAudioFormat?
    private var pendingAudio = GrokAudioSendBuffer(capacity: 1)
    private var audioSendInFlight = false
    private var isStarting = false
    private var shouldRun = false
    private var didInstallInputTap = false
    private var transcriptBuffer = ""
    private var idleTimer: DispatchSourceTimer?
    private var handshakeTimeoutWork: DispatchWorkItem?
    private var lastSpeechAt = Date()
    /// Accessed only on audioQueue. This is the local end time of the buffers
    /// already handed to AVAudioPlayerNode, in mach-absolute nanoseconds.
    private var scheduledAudioEndNanos: UInt64 = 0
    /// Protected by stateLock. This blocks microphone uploads while the
    /// assistant is speaking, in addition to AVAudio voice processing/AEC.
    private var outputGate = GrokVoiceOutputGate()
    private var toolBatch = GrokToolBatchTracker()
    private var toolBatchGeneration: UInt64?

    /// UI-facing state. All callbacks are delivered on the main queue.
    private var runningState = false
    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return runningState
    }
    var isActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isStarting || runningState
    }
    var onStateChanged: ((String) -> Void)?
    var onTranscript: ((String) -> Void)?
    /// Completed user input transcription only. Incremental updates stay on
    /// `onTranscript` so a partial "yes" cannot settle a confirmation.
    var onUserTranscriptCompleted: ((String) -> Void)?
    var onSpeakingChanged: ((Bool) -> Void)?
    var onError: ((String) -> Void)?
    var onStopped: (() -> Void)?
    var onIdleTimeout: (() -> Void)?

    init(
        oauth: GrokOAuthStore = .shared,
        model: String,
        voice: String,
        idleTimeout: TimeInterval = 120,
        toolHandler: @escaping ToolHandler
    ) {
        self.oauth = oauth
        self.model = model
        self.voice = voice
        self.idleTimeout = max(0, idleTimeout)
        self.toolHandler = toolHandler
        super.init()
        audioQueue.setSpecific(key: audioQueueKey, value: ())
    }

    // AppDelegate is the lifecycle owner and calls stop() before releasing
    // this controller. Do not call stop() from deinit: stop() intentionally
    // schedules queue work and UI callbacks, and weak captures created while
    // NSObject deallocation is already in progress can crash in objc_initWeak.

    private func isCurrent(_ generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return shouldRun && runtimeGeneration == generation
    }

    private func currentSocketGeneration(
        session: URLSession,
        task: URLSessionWebSocketTask
    ) -> UInt64? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard shouldRun, urlSession === session, socket === task else { return nil }
        return runtimeGeneration
    }

    func start() {
        stateLock.lock()
        guard !isStarting, !runningState else {
            stateLock.unlock()
            return
        }
        runtimeGeneration &+= 1
        let generation = runtimeGeneration
        isStarting = true
        shouldRun = true
        stateLock.unlock()
        NSLog("[GrokNative] start requested model=\(model) voice=\(voice)")
        publishState("Preparing microphone …")
        requestMicrophoneAccess { [weak self] granted in
            guard let self else { return }
            guard self.isCurrent(generation) else { return }
            guard granted else {
                self.finishStart(with: VoiceError.microphoneDenied, generation: generation)
                return
            }
            Task { [weak self] in
                await self?.connect(generation: generation)
            }
        }
    }

    func stop() {
        let wasActive = cleanupRuntime()
        NSLog("[GrokNative] stop requested active=\(wasActive)")
        if wasActive {
            publishState("Ready")
            DispatchQueue.main.async { [weak self] in self?.onStopped?() }
        }
    }

    @discardableResult
    private func cleanupRuntime() -> Bool {
        stateLock.lock()
        let wasActive = runningState || isStarting || shouldRun
        runtimeGeneration &+= 1
        shouldRun = false
        isStarting = false
        runningState = false
        outputGate.reset()
        let timeout = handshakeTimeoutWork
        handshakeTimeoutWork = nil
        let activeSocket = socket
        socket = nil
        let activeSession = urlSession
        urlSession = nil
        stateLock.unlock()
        timeout?.cancel()
        activeSocket?.cancel(with: .goingAway, reason: nil)
        activeSession?.invalidateAndCancel()
        toolStateQueue.sync {
            toolBatch.reset()
            toolBatchGeneration = nil
        }
        stopAudio()
        return wasActive
    }

    private func connect(generation: UInt64) async {
        do {
            let bearer = try await oauth.bearerToken()
            guard isCurrent(generation) else { return }
            let clientSecret = try await requestClientSecret(bearer: bearer)
            guard isCurrent(generation) else { return }
            try openSocket(clientSecret: clientSecret, generation: generation)
        } catch {
            finishStart(with: error, generation: generation)
        }
    }

    private func requestClientSecret(bearer: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.x.ai/v1/realtime/client_secrets")!)
        request.timeoutInterval = Self.requestTimeout
        request.httpMethod = "POST"
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"expires_after":{"seconds":300}}"#.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw VoiceError.invalidServerResponse
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VoiceError.invalidClientSecret
        }
        // xAI currently returns { value, expires_at }. Accept the nested
        // client_secret shape as a compatibility fallback for older proxies.
        let value = (root["value"] as? String)
            ?? ((root["client_secret"] as? [String: Any])?["value"] as? String)
        guard let value, !value.isEmpty else { throw VoiceError.invalidClientSecret }
        return value
    }

    private func openSocket(clientSecret: String, generation: UInt64) throws {
        guard let url = URL(string: "wss://api.x.ai/v1/realtime?model=\(model.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? model)") else {
            throw VoiceError.connectionFailed
        }
        var request = URLRequest(url: url)
        // Native URLSession can attach the ephemeral token directly. The
        // xai-client-secret.<token> subprotocol is reserved for browsers,
        // which cannot set Authorization during a WebSocket handshake.
        request.setValue("Bearer \(clientSecret)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = Self.requestTimeout
        NSLog("[GrokNative] opening websocket model=\(model)")
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = Self.requestTimeout
        configuration.timeoutIntervalForResource = Self.requestTimeout
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.webSocketTask(with: request)
        stateLock.lock()
        guard shouldRun, runtimeGeneration == generation else {
            stateLock.unlock()
            session.invalidateAndCancel()
            return
        }
        urlSession = session
        socket = task
        stateLock.unlock()
        task.resume()
        receiveNext(generation: generation)
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            self.stateLock.lock()
            let stillStarting = self.isStarting && !self.runningState
            self.stateLock.unlock()
            guard stillStarting else { return }
            self.finishStart(with: VoiceError.handshakeTimedOut, generation: generation)
        }
        stateLock.lock()
        handshakeTimeoutWork?.cancel()
        handshakeTimeoutWork = timeout
        stateLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.handshakeTimeout, execute: timeout)
        publishState("Connecting to Grok Realtime …")
    }

    private func receiveNext(generation: UInt64) {
        stateLock.lock()
        guard shouldRun, runtimeGeneration == generation, let socket else {
            stateLock.unlock()
            return
        }
        stateLock.unlock()
        socket.receive { [weak self] result in
            guard let self else { return }
            guard self.isCurrent(generation) else { return }
            switch result {
            case .success(let message):
                self.handle(message, generation: generation)
                self.receiveNext(generation: generation)
            case .failure(let error):
                self.finishStart(with: error, generation: generation)
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message, generation: UInt64) {
        guard isCurrent(generation) else { return }
        let data: Data?
        switch message {
        case .string(let text): data = text.data(using: .utf8)
        case .data(let value): data = value
        @unknown default: data = nil
        }
        guard let data,
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = event["type"] as? String else { return }

        if type != "response.output_audio.delta" && type != "response.audio.delta" {
            NSLog("[GrokNative] event=\(type)")
        }

        switch type {
        case "response.output_audio.delta":
            if let delta = event["delta"] as? String {
                markAssistantOutputStarted()
                publishSpeaking(true)
                playAudio(delta, generation: generation)
            }
        case "response.audio.delta":
            if let delta = event["delta"] as? String {
                markAssistantOutputStarted()
                publishSpeaking(true)
                playAudio(delta, generation: generation)
            }
        case "conversation.item.input_audio_transcription.updated":
            if let transcript = event["transcript"] as? String { publishTranscript(transcript) }
        case "conversation.item.input_audio_transcription.completed":
            if let transcript = event["transcript"] as? String {
                publishTranscript(transcript)
                publishCompletedUserTranscript(transcript)
            }
        case "response.output_audio_transcript.delta", "response.audio_transcript.delta":
            if let delta = event["delta"] as? String { appendTranscript(delta) }
        case "response.created":
            resetToolBatch(generation: generation)
            transcriptBuffer = ""
            publishTranscript("")
        case "response.done":
            publishSpeaking(false)
            releaseAssistantOutputAfterPlayback(generation: generation)
            if markToolBatchFinished(generation: generation) {
                sendResponseCreateAfterPlayback(generation: generation)
            }
        case "response.function_call_arguments.done":
            handleToolCall(event, generation: generation)
        case "input_audio_buffer.speech_started":
            // Server VAD can report a barge-in while the previous answer is
            // still queued locally. Drop that answer before accepting new
            // output so Voice does not sound delayed or talk over the user.
            publishSpeaking(false)
            interruptPlayback(generation: generation)
        case "response.cancelled", "response.canceled":
            publishSpeaking(false)
            interruptPlayback(generation: generation)
        case "error":
            let errorObject = event["error"] as? [String: Any]
            let message = errorObject?["message"] as? String ?? "Unknown Realtime error"
            // A server error terminates this Realtime session. Keeping the
            // socket alive here would leave Voice active while the app-side
            // confirmation and TTS state still belong to a failed session.
            finishStart(with: VoiceError.server(message), generation: generation)
        case "session.created", "session.updated":
            stateLock.lock()
            let needsAudio = shouldRun && runtimeGeneration == generation && !runningState
            stateLock.unlock()
            if needsAudio {
                do {
                    try startAudio()
                    guard isCurrent(generation) else {
                        stopAudio()
                        return
                    }
                    stateLock.lock()
                    let timeout = handshakeTimeoutWork
                    handshakeTimeoutWork = nil
                    isStarting = false
                    runningState = true
                    stateLock.unlock()
                    timeout?.cancel()
                    publishState("Connected · speak now")
                } catch {
                    finishStart(with: error, generation: generation)
                }
            }
        default:
            break
        }
    }

    private func sendSessionUpdate(generation: UInt64) {
        let session: [String: Any] = [
            "voice": voice,
            "instructions": Self.sessionInstructions,
            "reasoning": ["effort": "none"],
            "audio": [
                "input": [
                    "format": ["type": "audio/pcm", "rate": 24_000],
                    "transcription": [
                        // Keep the user's visible Realtime transcript on the
                        // native xAI STT path. Keyterms are intentionally
                        // omitted: they are optional, and the current
                        // OAuth-backed service rejects the larger glossary.
                        "model": "grok-transcribe",
                        "language_hint": AppLanguage.speechLanguageCode,
                    ],
                ],
                "output": [
                    "format": ["type": "audio/pcm", "rate": 24_000],
                ],
            ],
            "turn_detection": [
                "type": "server_vad",
                "threshold": 0.5,
                "prefix_padding_ms": 300,
                "silence_duration_ms": 600,
            ],
            "tools": Self.tools,
        ]
        send(["type": "session.update", "session": session], generation: generation)
    }

    private func handleToolCall(_ event: [String: Any], generation: UInt64) {
        guard let name = event["name"] as? String,
              let callID = event["call_id"] as? String else { return }
        guard registerToolCall(callID, generation: generation) else { return }
        let rawArguments = event["arguments"] as? String ?? "{}"
        let arguments = (try? JSONSerialization.jsonObject(with: Data(rawArguments.utf8))) as? [String: Any] ?? [:]
        toolQueue.async { [weak self] in
            guard let self else { return }
            self.toolHandler(name, arguments) { [weak self] result in
                guard let self else { return }
                guard let shouldRequestResponse = self.finishToolCall(callID, generation: generation) else { return }
                self.send([
                    "type": "conversation.item.create",
                    "item": [
                        "type": "function_call_output",
                        "call_id": callID,
                        "output": Self.jsonString(result),
                ],
                ], generation: generation)
                if shouldRequestResponse {
                    self.sendResponseCreateAfterPlayback(generation: generation)
                }
                self.publishState(result["confirmationRequired"] as? Bool == true ? "Waiting for your confirmation …" : "PaintADE is processing …")
            }
        }
    }

    private func resetToolBatch(generation: UInt64) {
        toolStateQueue.sync {
            guard isCurrent(generation) else { return }
            toolBatch.reset()
            toolBatchGeneration = generation
        }
    }

    private func registerToolCall(_ callID: String, generation: UInt64) -> Bool {
        var accepted = false
        toolStateQueue.sync {
            guard isCurrent(generation) else { return }
            if toolBatchGeneration != generation {
                toolBatch.reset()
                toolBatchGeneration = generation
            }
            toolBatch.registerCall(callID)
            accepted = true
        }
        return accepted
    }

    private func markToolBatchFinished(generation: UInt64) -> Bool {
        var shouldRequestResponse = false
        toolStateQueue.sync {
            guard toolBatchGeneration == generation, isCurrent(generation) else { return }
            shouldRequestResponse = toolBatch.markResponseFinished()
        }
        return shouldRequestResponse
    }

    private func markAssistantOutputStarted() {
        stateLock.lock()
        outputGate.assistantOutputStarted()
        stateLock.unlock()
    }

    private func releaseAssistantOutputAfterPlayback(generation: UInt64) {
        audioQueue.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            guard self.scheduledAudioEndNanos > now else {
                self.stateLock.lock()
                self.outputGate.assistantOutputFinished()
                self.stateLock.unlock()
                return
            }
            let remaining = min(self.scheduledAudioEndNanos - now, UInt64(Int.max))
            let deadline = DispatchTime.now() + .nanoseconds(Int(remaining))
            self.audioQueue.asyncAfter(deadline: deadline) { [weak self] in
                self?.releaseAssistantOutputAfterPlayback(generation: generation)
            }
        }
    }

    private func finishToolCall(_ callID: String, generation: UInt64) -> Bool? {
        var shouldRequestResponse: Bool?
        toolStateQueue.sync {
            guard toolBatchGeneration == generation, isCurrent(generation) else { return }
            shouldRequestResponse = toolBatch.finishCall(callID)
        }
        return shouldRequestResponse
    }

    private func send(_ object: [String: Any], generation: UInt64? = nil) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let text = String(data: data, encoding: .utf8) else { return }
        // Control messages have their own queue. They never wait behind the
        // audio producer when the network is slow.
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let valid = self.shouldRun
                && (generation == nil || self.runtimeGeneration == generation)
            let socket = self.socket
            self.stateLock.unlock()
            guard valid, let socket else { return }
            socket.send(.string(text)) { [weak self] error in
                guard let error else { return }
                guard let self else { return }
                if let generation, self.isCurrent(generation) {
                    self.finishStart(with: error, generation: generation)
                } else if generation == nil {
                    self.finishStart(with: error)
                }
            }
        }
    }

    private func flushAudioIfPossible() {
        stateLock.lock()
        let active = shouldRun
        let generation = runtimeGeneration
        let socket = self.socket
        stateLock.unlock()
        guard !audioSendInFlight, active, let socket else {
            if socket == nil { pendingAudio.removeAll() }
            return
        }
        guard let payload = pendingAudio.dequeue() else { return }
        let object: [String: Any] = [
            "type": "input_audio_buffer.append",
            "audio": payload,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let text = String(data: data, encoding: .utf8) else { return }
        audioSendInFlight = true
        socket.send(.string(text)) { [weak self] error in
            guard let self else { return }
            self.audioQueue.async {
                self.audioSendInFlight = false
                if let error {
                    self.pendingAudio.removeAll()
                    if self.isCurrent(generation) {
                        self.finishStart(with: error, generation: generation)
                    }
                } else {
                    self.flushAudioIfPossible()
                }
            }
        }
    }

    private func startAudio() throws {
        if DispatchQueue.getSpecific(key: audioQueueKey) != nil {
            try startAudioOnAudioQueue()
            return
        }
        var capturedError: Error?
        audioQueue.sync {
            do {
                try startAudioOnAudioQueue()
            } catch {
                capturedError = error
            }
        }
        if let capturedError { throw capturedError }
    }

    private func startAudioOnAudioQueue() throws {
        do {
            try startAudioOnAudioQueue(enableVoiceProcessing: true)
        } catch {
            let code = (error as NSError).code
            NSLog("[GrokNative] voice-processing audio start failed; retrying without AEC code=\(code)")
            try startAudioOnAudioQueue(enableVoiceProcessing: false)
        }
    }

    private func startAudioOnAudioQueue(enableVoiceProcessing: Bool) throws {
        guard audioEngine == nil else { return }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
        let input = engine.inputNode
        if enableVoiceProcessing {
            // macOS voice processing removes audio rendered by the output
            // device from the input signal. The local output gate below is a
            // second line of defense for devices where AEC is unavailable.
            do {
                try input.setVoiceProcessingEnabled(true)
                NSLog("[GrokNative] voice processing enabled")
            } catch {
                let code = (error as NSError).code
                NSLog("[GrokNative] voice processing unavailable; retrying with local output gate code=\(code)")
                throw VoiceError.audioStartFailed(stage: "voice-processing setup", code: code)
            }
        }
        guard input.inputFormat(forBus: 0).channelCount > 0 else { throw VoiceError.noInputDevice }
        let inputFormat = input.inputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw VoiceError.audioStartFailed(
                stage: enableVoiceProcessing ? "voice-processing input conversion" : "input conversion",
                code: nil
            )
        }
        engine.attach(player)
        // Keep the player input deterministic. The mixer converts this mono
        // 24 kHz stream to the active hardware output format; using nil here
        // lets AppKit pick a stereo hardware format and can make scheduling a
        // mono Realtime buffer terminate the process with an AVFAudio
        // channel-count exception.
        engine.connect(player, to: engine.mainMixerNode, format: target)
        stateLock.lock()
        inputConverter = converter
        inputTargetFormat = target
        lastSpeechAt = Date()
        stateLock.unlock()
        input.installTap(onBus: 0, bufferSize: 1_024, format: inputFormat) { [weak self] buffer, _ in
            self?.capture(buffer)
        }
        didInstallInputTap = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            didInstallInputTap = false
            stateLock.lock()
            inputConverter = nil
            inputTargetFormat = nil
            stateLock.unlock()
            player.stop()
            player.reset()
            engine.stop()
            engine.detach(player)
            let code = (error as NSError).code
            throw VoiceError.audioStartFailed(
                stage: enableVoiceProcessing ? "voice-processing audio route" : "audio route",
                code: code
            )
        }
        player.play()
        audioEngine = engine
        playerNode = player
        startIdleMonitor()
    }

    private func capture(_ buffer: AVAudioPCMBuffer) {
        stateLock.lock()
        let active = shouldRun
        let inputBlocked = outputGate.isInputBlocked
        let converter = inputConverter
        let target = inputTargetFormat
        stateLock.unlock()
        guard active, !inputBlocked, let converter, let target else { return }
        let ratio = target.sampleRate / max(1, buffer.format.sampleRate)
        let capacity = AVAudioFrameCount(max(1, Int(ceil(Double(buffer.frameLength) * ratio)) + 1))
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var conversionError: NSError?
        converter.convert(to: converted, error: &conversionError) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard conversionError == nil, converted.frameLength > 0,
              let floats = converted.floatChannelData?[0] else { return }
        var pcm = [Int16](repeating: 0, count: Int(converted.frameLength))
        var energy: Double = 0
        for index in pcm.indices {
            let value = max(-1, min(1, floats[index]))
            energy += Double(value * value)
            pcm[index] = value < 0 ? Int16(value * 32_768) : Int16(value * 32_767)
        }
        let rms = sqrt(energy / Double(max(1, pcm.count)))
        let data = Data(bytes: pcm, count: pcm.count * MemoryLayout<Int16>.size)
        let payload = data.base64EncodedString()
        guard audioWorkGate.wait(timeout: .now()) == .success else { return }
        audioQueue.async { [weak self] in
            defer { self?.audioWorkGate.signal() }
            guard let self else { return }
            self.stateLock.lock()
            let inputBlocked = self.outputGate.isInputBlocked
            self.stateLock.unlock()
            guard !inputBlocked else { return }
            // The audio still reaches xAI for server-side VAD, but only real
            // speech resets the local idle guard. A silent microphone must not
            // keep a paid Realtime session alive forever.
            if rms >= 0.012 {
                self.stateLock.lock()
                self.lastSpeechAt = Date()
                self.stateLock.unlock()
            }
            _ = self.pendingAudio.enqueue(payload)
            self.flushAudioIfPossible()
        }
    }

    private func startIdleMonitor() {
        guard idleTimeout > 0 else { return }
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let active = self.shouldRun && self.runningState
            let lastSpeechAt = self.lastSpeechAt
            self.stateLock.unlock()
            guard active else { return }
            guard Date().timeIntervalSince(lastSpeechAt) >= self.idleTimeout else { return }
            self.idleTimer?.cancel()
            self.idleTimer = nil
            self.publishState("Voice ended · inactivity")
            DispatchQueue.main.async { [weak self] in
                self?.onIdleTimeout?()
            }
        }
        idleTimer = timer
        timer.resume()
    }

    private func stopIdleMonitor() {
        idleTimer?.cancel()
        idleTimer = nil
    }

    private func playAudio(_ base64: String, generation: UInt64) {
        guard let data = Data(base64Encoded: base64), data.count >= 2,
              data.count.isMultiple(of: MemoryLayout<Int16>.size) else { return }
        audioQueue.async { [weak self] in
            guard let self,
                  self.isCurrent(generation),
                  let engine = self.audioEngine,
                  engine.isRunning,
                  let player = self.playerNode,
                  player.isPlaying else { return }
            let samples = data.count / MemoryLayout<Int16>.size
            guard let sourceFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 24_000,
                channels: 1,
                interleaved: false
            ) else { return }
            guard let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(samples)),
                  let floats = source.floatChannelData?[0] else { return }
            source.frameLength = AVAudioFrameCount(samples)
            data.withUnsafeBytes { raw in
                let ints = raw.bindMemory(to: Int16.self)
                for index in 0..<samples { floats[index] = Float(ints[index]) / 32_768.0 }
            }

            let playerFormat = player.outputFormat(forBus: 0)
            guard playerFormat.sampleRate.isFinite,
                  playerFormat.sampleRate > 0,
                  playerFormat.channelCount > 0 else { return }
            if abs(playerFormat.sampleRate - sourceFormat.sampleRate) < 0.5,
               playerFormat.channelCount == sourceFormat.channelCount {
                schedulePlayback(source, on: player)
                return
            }

            // Hardware devices may still negotiate a different format. Do
            // the conversion explicitly before scheduling so AVAudioPlayerNode
            // never receives a buffer with the wrong channel count.
            guard let converter = AVAudioConverter(from: sourceFormat, to: playerFormat) else { return }
            let ratio = playerFormat.sampleRate / sourceFormat.sampleRate
            let capacity = AVAudioFrameCount(max(1, Int(ceil(Double(samples) * ratio)) + 1))
            guard let converted = AVAudioPCMBuffer(pcmFormat: playerFormat, frameCapacity: capacity) else { return }
            var supplied = false
            var conversionError: NSError?
            converter.convert(to: converted, error: &conversionError) { _, status in
                if supplied {
                    status.pointee = .noDataNow
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return source
            }
            guard conversionError == nil, converted.frameLength > 0 else { return }
            schedulePlayback(converted, on: player)
        }
    }

    private func schedulePlayback(_ buffer: AVAudioPCMBuffer, on player: AVAudioPlayerNode) {
        let sampleRate = buffer.format.sampleRate
        guard sampleRate.isFinite, sampleRate > 0 else { return }
        player.scheduleBuffer(buffer)
        let now = DispatchTime.now().uptimeNanoseconds
        let start = max(now, scheduledAudioEndNanos)
        let duration = max(
            1,
            UInt64((Double(buffer.frameLength) / sampleRate) * 1_000_000_000)
        )
        scheduledAudioEndNanos = start &+ duration
    }

    private func sendResponseCreateAfterPlayback(generation: UInt64) {
        audioQueue.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            guard self.scheduledAudioEndNanos > now else {
                self.send(["type": "response.create"], generation: generation)
                return
            }
            let remaining = min(self.scheduledAudioEndNanos - now, UInt64(Int.max))
            let deadline = DispatchTime.now() + .nanoseconds(Int(remaining))
            self.audioQueue.asyncAfter(deadline: deadline) { [weak self] in
                self?.sendResponseCreateAfterPlayback(generation: generation)
            }
        }
    }

    private func interruptPlayback(generation: UInt64) {
        audioQueue.async { [weak self] in
            guard let self,
                  self.isCurrent(generation) else { return }
            if let engine = self.audioEngine,
               engine.isRunning,
               let player = self.playerNode {
                player.stop()
                player.reset()
            }
            self.scheduledAudioEndNanos = 0
            if let player = self.playerNode, self.audioEngine?.isRunning == true {
                player.play()
            }
            self.stateLock.lock()
            self.outputGate.assistantOutputFinished()
            self.stateLock.unlock()
        }
    }

    private func stopAudio() {
        if DispatchQueue.getSpecific(key: audioQueueKey) != nil {
            stopAudioOnAudioQueue()
        } else {
            audioQueue.sync { stopAudioOnAudioQueue() }
        }
    }

    private func stopAudioOnAudioQueue() {
        stopIdleMonitor()
        pendingAudio.removeAll()
        audioSendInFlight = false
        if let engine = audioEngine, didInstallInputTap {
            engine.inputNode.removeTap(onBus: 0)
            didInstallInputTap = false
        }
        playerNode?.stop()
        playerNode?.reset()
        scheduledAudioEndNanos = 0
        audioEngine?.stop()
        if let playerNode { audioEngine?.detach(playerNode) }
        playerNode = nil
        audioEngine = nil
        stateLock.lock()
        inputConverter = nil
        inputTargetFormat = nil
        stateLock.unlock()
    }

    private func finishStart(with error: Error, generation: UInt64? = nil) {
        if let generation, !isCurrent(generation) { return }
        let wasActive = cleanupRuntime()
        guard wasActive else { return }
        publishError(error.localizedDescription)
        publishState("Error · Voice not connected")
        DispatchQueue.main.async { [weak self] in self?.onStopped?() }
    }

    private func requestMicrophoneAccess(completion: @escaping (Bool) -> Void) {
        if #available(macOS 14.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: completion)
        } else {
            AVCaptureDevice.requestAccess(for: .audio, completionHandler: completion)
        }
    }

    private func publishState(_ state: String) {
        DispatchQueue.main.async { [weak self] in self?.onStateChanged?(state) }
    }

    private func publishTranscript(_ transcript: String) {
        transcriptBuffer = transcript
        DispatchQueue.main.async { [weak self] in self?.onTranscript?(transcript) }
    }

    private func publishCompletedUserTranscript(_ transcript: String) {
        DispatchQueue.main.async { [weak self] in self?.onUserTranscriptCompleted?(transcript) }
    }

    private func appendTranscript(_ delta: String) {
        transcriptBuffer += delta
        let transcript = transcriptBuffer
        DispatchQueue.main.async { [weak self] in self?.onTranscript?(transcript) }
    }

    private func publishError(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.onError?(message) }
    }

    private func publishSpeaking(_ speaking: Bool) {
        DispatchQueue.main.async { [weak self] in self?.onSpeakingChanged?(speaking) }
    }

    private static func jsonString(_ value: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: []),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    /// Opening a card is idle. A first peer message exists only when the user
    /// assigned work in the same request. Session start is not a reason to
    /// poll inbox, memory, or agent lists.
    static let sessionInstructions = "You are the PaintADE Voice Concierge: the natural voice interface between the user and their PaintADE agent fleet. You are not an orchestrator and not a worker. Opening an agent only starts an idle card. Omit task on paintade_spawn_agent and do not call paintade_send unless the user explicitly assigned work in this same request. Never invent a welcome, inbox-check, initialize, or PaintADE-peer briefing. Do not call tools at session start, and do not poll list_agents, inbox, or memory to warm up. Call those tools only when the user asked. The current inbox is peer-first metadata only (sender, target, id, status) and never includes bodies. Board compatibility data is not a current peer task. If the user wants a result preview, use paintade_preview with exactly one http/https URL or a relative .html/.htm path in the current PaintADE project. If the user asks about open browser cards or research previews, call paintade_list_browsers; it returns title, URL, source, and local-preview/focus status, but never page content. If the user wants to focus a browser card, use paintade_focus_browser. If the user wants to see all cards again, use paintade_exit_focus. To close a browser card, use paintade_close_browser; reference is optional, and omit it for a contextual request such as \"close the browser\". If confirmationRequired is true, ask the user to say yes or no and wait; PaintADE listens for that answer and will not accept your own approved=true. If multiple browser cards are open without a unique focus, ask for the title or ID. If the user wants to focus an agent, use paintade_focus_agent. To close an agent, use paintade_close_agent. The name field is optional: for a contextual request such as \"close it\" or \"close this agent\", omit name; PaintADE then uses the most recently focused agent or the only open agent. If confirmationRequired is true, ask the user to say yes or no and wait; do not call confirm tools with approved true. If multiple agents are open without a unique focus, ask for the name. If the user wants to use a saved image as a reference for a voice task, call paintade_list_images first. For one matching image or an explicitly named image ID, call paintade_send with image_id; this explicitly copies the image into the target workspace and references it in the peer task. A manual image drop is not a task and must not be reported as sent by Voice. If multiple images match, ask for the display name or stable ID. Report peer messages as saved or delivered only when the tool confirms that status. Respond in English, briefly, warmly, and concretely. Never invent agents, browser cards, messages, results, or memory entries."

    static let spawnAgentToolDescription = "Open a new idle PaintADE peer. No orchestrator is required. provider must be codex, claude, gemini, grok, qwen, or opencode; name is optional. Omit task unless the user explicitly assigned work in this same request. Never invent a startup, welcome, inbox-check, or initialize task. If confirmationRequired is true, ask the user to say yes or no. PaintADE listens for that answer itself. Do not set approved true."

    private static let tools: [[String: Any]] = [
        ["type": "function", "name": "paintade_list_agents", "description": "List open PaintADE agents and their state. Call only when the user asks who is open. Do not poll at session start.", "parameters": ["type": "object", "properties": [:], "additionalProperties": false]],
        ["type": "function", "name": "paintade_preview", "description": "Open a result as a preview in the PaintADE workspace. Provide exactly one: url for http/https (including a local dev server) or path for a relative .html/.htm file in the current PaintADE project.", "parameters": ["type": "object", "properties": ["url": ["type": "string", "maxLength": 12_000], "path": ["type": "string", "minLength": 1, "maxLength": 1_000], "title": ["type": "string", "maxLength": 160]], "additionalProperties": false]],
        ["type": "function", "name": "paintade_list_browsers", "description": "List open PaintADE browser cards with stable ID, title, URL, source, and local-preview/focus status. Never returns page content.", "parameters": ["type": "object", "properties": [:], "additionalProperties": false]],
        ["type": "function", "name": "paintade_focus_browser", "description": "Focus an open PaintADE browser card. reference can be its stable ID or visible page title; without reference, use the most recently focused or only browser. No confirmation is needed.", "parameters": ["type": "object", "properties": ["reference": ["type": "string", "description": "Stable browser ID or visible page title; omit for a contextual reference."]], "additionalProperties": false]],
        ["type": "function", "name": "paintade_close_browser", "description": "Close an open PaintADE browser card. reference can be its stable ID or visible page title; without reference, use the most recently focused or only browser. If confirmationRequired is true, ask the user to say yes or no. PaintADE listens for that answer itself. Do not set approved true.", "parameters": ["type": "object", "properties": ["reference": ["type": "string", "description": "Stable browser ID or visible page title; omit for a contextual request such as the browser."]], "additionalProperties": false]],
        ["type": "function", "name": "paintade_confirm_close_browser", "description": "May cancel a pending browser-close confirmation with approved false. Never approve. The user must say yes or no.", "parameters": ["type": "object", "properties": ["approved": ["type": "boolean"]], "required": ["approved"], "additionalProperties": false]],
        ["type": "function", "name": "paintade_spawn_agent", "description": spawnAgentToolDescription, "parameters": ["type": "object", "properties": ["provider": ["type": "string", "enum": ["codex", "claude", "gemini", "grok", "qwen", "opencode"]], "name": ["type": "string"], "task": ["type": "string"], "conversation_id": ["type": "string", "maxLength": 160]], "required": ["provider"], "additionalProperties": false]],
        ["type": "function", "name": "paintade_confirm_spawn", "description": "May cancel a pending spawn confirmation with approved false. Never approve. The user must say yes or no.", "parameters": ["type": "object", "properties": ["approved": ["type": "boolean"]], "required": ["approved"], "additionalProperties": false]],
        ["type": "function", "name": "paintade_focus_agent", "description": "Focus an open PaintADE agent. The target appears as a large interactive terminal on the left; other agents appear as labeled rows on the right, with browser cards below in the same focus mode. Click any row to change the large primary card. No confirmation is needed.", "parameters": ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"], "additionalProperties": false]],
        ["type": "function", "name": "paintade_exit_focus", "description": "Exit the temporary PaintADE focus mode and restore the normal agent layout.", "parameters": ["type": "object", "properties": [:], "additionalProperties": false]],
        ["type": "function", "name": "paintade_close_agent", "description": "Close an open PaintADE agent. name is optional: without name or for a contextual request such as close it, PaintADE uses the most recently focused or only open agent. If PaintADE returns confirmationRequired, ask the user to say yes or no. PaintADE listens for that answer itself. Do not set approved true.", "parameters": ["type": "object", "properties": ["name": ["type": "string", "description": "Specific agent name; omit for a pronoun or the current focus."]], "additionalProperties": false]],
        ["type": "function", "name": "paintade_confirm_close", "description": "May cancel a pending agent-close confirmation with approved false. Never approve. The user must say yes or no.", "parameters": ["type": "object", "properties": ["approved": ["type": "boolean"]], "required": ["approved"], "additionalProperties": false]],
        ["type": "function", "name": "paintade_inbox", "description": "Read new, unread peer-message metadata for currently open agents: sender, target, id, and status only. Never expect a body. Call only when the user asks about new agent messages. Do not poll at session start. This tool shows no Board compatibility data and no messages for closed or replaced agents.", "parameters": ["type": "object", "properties": ["limit": ["type": "integer", "minimum": 1, "maximum": 50]], "additionalProperties": false]],
        ["type": "function", "name": "paintade_list_images", "description": "List image artifacts saved in the PaintADE Buddy as metadata with stable ID and display name. Never returns image content or previews.", "parameters": ["type": "object", "properties": [:], "additionalProperties": false]],
        ["type": "function", "name": "paintade_memory_read", "description": "Read Shared Memory from PaintADE. Use query for a topical search.", "parameters": ["type": "object", "properties": ["query": ["type": "string"], "limit": ["type": "integer", "minimum": 1, "maximum": 20]], "additionalProperties": false]],
        ["type": "function", "name": "paintade_memory_write", "description": "Save an explicit user decision or fact in shared PaintADE Memory.", "parameters": ["type": "object", "properties": ["key": ["type": "string"], "value": ["type": "string"]], "required": ["key", "value"], "additionalProperties": false]],
        ["type": "function", "name": "paintade_send", "description": "Send a direct peer message to an open PaintADE agent only when the user assigned work. Opening an agent is not a reason to send. The recipient reads it through its current paintade_inbox; the message is durably stored with queued/delivered/processing/complete/failed status. For a saved image, call paintade_list_images first and explicitly provide the stable image_id; only this voice task copies the image as a reference into the target workspace. When confirmationRequired is true, ask the user to say yes or no. PaintADE listens for that answer itself. Do not set approved true.", "parameters": ["type": "object", "properties": ["to": ["type": "string"], "text": ["type": "string"], "image_id": ["type": "string", "maxLength": 160, "description": "Optional stable ID of a saved Buddy image; never set for a manual drop alone."], "conversation_id": ["type": "string", "maxLength": 160], "reply_to": ["type": "string", "maxLength": 160]], "required": ["to", "text"], "additionalProperties": false]],
        ["type": "function", "name": "paintade_confirm_send", "description": "May cancel a pending peer-send confirmation with approved false. Never approve. The user must say yes or no.", "parameters": ["type": "object", "properties": ["approved": ["type": "boolean"]], "required": ["approved"], "additionalProperties": false]],
    ]

    // MARK: URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol webSocketProtocol: String?) {
        guard let generation = currentSocketGeneration(session: session, task: webSocketTask) else { return }
        NSLog("[GrokNative] websocket opened protocol=\(webSocketProtocol ?? "none")")
        publishState("Realtime connected · starting audio …")
        sendSessionUpdate(generation: generation)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard let generation = currentSocketGeneration(session: session, task: webSocketTask) else { return }
        NSLog("[GrokNative] websocket closed code=\(closeCode.rawValue)")
        finishStart(with: VoiceError.connectionFailed, generation: generation)
    }
}

private final class GrokVoicePanelWindow: NSPanel {
    // Buddy is a workspace affordance, not an input window. Keeping it out of
    // the key/main-window chain means a restored Voice surface cannot steal
    // the terminal's keyboard focus or swallow global app shortcuts.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class VoiceSpeechBubbleView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let bubble = NSRect(x: 0, y: 13, width: bounds.width - 8, height: bounds.height - 13)
        let path = NSBezierPath(roundedRect: bubble, xRadius: 16, yRadius: 16)
        path.append(NSBezierPath())
        path.move(to: NSPoint(x: bubble.maxX - 30, y: bubble.minY))
        path.line(to: NSPoint(x: bubble.maxX - 8, y: bubble.minY))
        path.line(to: NSPoint(x: bubble.maxX - 20, y: 0))
        path.close()
        // Keep the info bubble in the same visual language as the terminal
        // cards: a light pixel-glass tint that lets the wallpaper and grid
        // breathe through instead of creating a dark, opaque slab.
        let fillAlpha: CGFloat = Theme.appearance == .dark ? 0.28 : 0.52
        Theme.card.withAlphaComponent(fillAlpha).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(Theme.appearance == .dark ? 0.18 : 0.26).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// Four-frame pixel-art voice sprite. The PNG is a 2×2 sheet:
/// neutral, blink, speaking, speaking+bob.
private final class VoiceAgentSpriteView: NSImageView, NSDraggingSource {
    private var frames: [NSImage] = []
    private var holdingFrames: [NSImage] = []
    private var speaking = false
    private var frameIndex = 0
    private var timer: Timer?
    private var heldImage: NSImage?
    private var heldImageURL: URL?
    private var heldImageCount = 0
    private var heldHandsOverlay: NSImage?
    private var heldMouseDownPoint: NSPoint?
    var onActivate: (() -> Void)?
    var onHeldImageActivate: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        imageScaling = .scaleProportionallyUpOrDown
        imageAlignment = .alignCenter
        wantsLayer = true
        layer?.magnificationFilter = .nearest
        layer?.minificationFilter = .nearest
        loadFrames()
        loadHoldingFrames()
        loadHeldHandsOverlay()
        timer = Timer.scheduledTimer(withTimeInterval: 0.72, repeats: true) { [weak self] _ in
            self?.advanceFrame()
        }
        updateImage()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if heldImage != nil, heldImageRect.contains(point) {
            heldMouseDownPoint = point
        } else {
            onActivate?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let heldMouseDownPoint, let heldImageURL else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - heldMouseDownPoint.x, point.y - heldMouseDownPoint.y) > 4 else { return }
        self.heldMouseDownPoint = nil

        let item = NSPasteboardItem()
        item.setString(heldImageURL.absoluteString, forType: .fileURL)
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        draggingItem.setDraggingFrame(heldImageRect, contents: heldImage ?? NSImage())
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        guard heldMouseDownPoint != nil else { return }
        heldMouseDownPoint = nil
        onHeldImageActivate?()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // The holding sprite's opening is intentionally transparent. Draw
        // the thumbnail into that opening after the sprite so it cannot be
        // cleared by NSImageView's own image pass and remains visibly held.
        if let heldImage {
            drawHeldImage(heldImage, in: heldImageRect)
        }

        // Fallback for an older app bundle that has the original overlay but
        // not the integrated holding spritesheet yet.
        if heldImage != nil, holdingFrames.isEmpty {
            drawLegacyHandsFallback(in: heldImageRect)
        }

        guard heldImage != nil, heldImageCount > 1 else { return }
        let imageRect = heldImageRect
        let badge = NSRect(x: imageRect.maxX - 13, y: imageRect.maxY - 11, width: 12, height: 10)
        NSColor(calibratedWhite: 0.02, alpha: 0.92).setFill()
        NSBezierPath(rect: badge).fill()
        ("\(min(heldImageCount, 99))" as NSString).draw(
            in: badge.offsetBy(dx: 2, dy: -1),
            withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 7, weight: .bold),
                .foregroundColor: Accent.cyan.color,
            ]
        )
    }

    func setSpeaking(_ speaking: Bool) {
        guard self.speaking != speaking else { return }
        self.speaking = speaking
        frameIndex = speaking ? 2 : 0
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: speaking ? 0.16 : 0.72, repeats: true) { [weak self] _ in
            self?.advanceFrame()
        }
        updateImage()
    }

    func setHeldImage(_ image: NSImage?, url: URL?, count: Int) {
        heldImage = image
        heldImageURL = url
        heldImageCount = count
        updateImage()
        needsDisplay = true
    }

    private var heldImageRect: NSRect {
        // The integrated arms sit in the lower third of the 142pt Buddy
        // frame. Keeping the thumbnail inside this opening makes it read as
        // an object held between both hands instead of a floating overlay.
        NSRect(x: bounds.midX - 25, y: 12, width: 50, height: 34)
    }

    private func drawHeldImage(_ heldImage: NSImage, in imageRect: NSRect) {
        let shadowColor = NSColor(calibratedWhite: 0.03, alpha: 0.92)
        shadowColor.setFill()
        NSBezierPath(rect: imageRect.offsetBy(dx: 2, dy: -2)).fill()
        NSColor(calibratedWhite: 0.02, alpha: 0.94).setFill()
        NSBezierPath(rect: imageRect).fill()
        let size = heldImage.size
        let scale = min((imageRect.width - 4) / max(size.width, 1), (imageRect.height - 4) / max(size.height, 1))
        let drawSize = NSSize(width: size.width * scale, height: size.height * scale)
        let drawRect = NSRect(
            x: imageRect.midX - drawSize.width / 2,
            y: imageRect.midY - drawSize.height / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        heldImage.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
    }

    private func drawLegacyHandsFallback(in imageRect: NSRect) {
        let shadowColor = NSColor(calibratedWhite: 0.03, alpha: 0.92)
        if let heldHandsOverlay {
            let overlayRect = NSRect(x: 0, y: 18, width: bounds.width, height: 116)
            heldHandsOverlay.draw(in: overlayRect, from: .zero, operation: .sourceOver, fraction: 1)
            return
        }
        let handColor = Accent.mint.color.withAlphaComponent(0.96)
        shadowColor.setFill()
        NSBezierPath(rect: NSRect(x: imageRect.minX - 6, y: imageRect.minY + 7, width: 7, height: 13)).fill()
        NSBezierPath(rect: NSRect(x: imageRect.maxX - 1, y: imageRect.minY + 7, width: 7, height: 13)).fill()
        handColor.setFill()
        NSBezierPath(rect: NSRect(x: imageRect.minX - 4, y: imageRect.minY + 9, width: 6, height: 11)).fill()
        NSBezierPath(rect: NSRect(x: imageRect.maxX - 2, y: imageRect.minY + 9, width: 6, height: 11)).fill()
        NSBezierPath(rect: NSRect(x: imageRect.minX - 1, y: imageRect.minY + 4, width: 5, height: 7)).fill()
        NSBezierPath(rect: NSRect(x: imageRect.maxX - 4, y: imageRect.minY + 4, width: 5, height: 7)).fill()
    }

    private func loadFrames() {
        guard let url = Bundle.main.url(forResource: "voice-agent-spritesheet", withExtension: "png"),
              let sheet = NSImage(contentsOf: url),
              var proposed = Optional(NSRect(origin: .zero, size: sheet.size)),
              let cgImage = sheet.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
            frames = [NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: nil) ?? NSImage()]
            return
        }
        let halfWidth = cgImage.width / 2
        let halfHeight = cgImage.height / 2
        let crops = [
            CGRect(x: 0, y: halfHeight, width: halfWidth, height: halfHeight),
            CGRect(x: halfWidth, y: halfHeight, width: halfWidth, height: halfHeight),
            CGRect(x: 0, y: 0, width: halfWidth, height: halfHeight),
            CGRect(x: halfWidth, y: 0, width: halfWidth, height: halfHeight),
        ]
        frames = crops.compactMap { rect in
            guard let crop = cgImage.cropping(to: rect) else { return nil }
            return NSImage(cgImage: crop, size: NSSize(width: halfWidth, height: halfHeight))
        }
        if frames.isEmpty {
            frames = [NSImage(cgImage: cgImage, size: sheet.size)]
        }
    }

    private func loadHoldingFrames() {
        guard let url = Bundle.main.url(forResource: "voice-agent-holding-spritesheet", withExtension: "png"),
              let sheet = NSImage(contentsOf: url),
              var proposed = Optional(NSRect(origin: .zero, size: sheet.size)),
              let cgImage = sheet.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
            return
        }
        let halfWidth = cgImage.width / 2
        let halfHeight = cgImage.height / 2
        let crops = [
            CGRect(x: 0, y: halfHeight, width: halfWidth, height: halfHeight),
            CGRect(x: halfWidth, y: halfHeight, width: halfWidth, height: halfHeight),
            CGRect(x: 0, y: 0, width: halfWidth, height: halfHeight),
            CGRect(x: halfWidth, y: 0, width: halfWidth, height: halfHeight),
        ]
        holdingFrames = crops.compactMap { rect in
            guard let crop = cgImage.cropping(to: rect) else { return nil }
            return NSImage(cgImage: crop, size: NSSize(width: halfWidth, height: halfHeight))
        }
    }

    private func loadHeldHandsOverlay() {
        guard let url = Bundle.main.url(forResource: "voice-agent-holding-hands", withExtension: "png") else {
            return
        }
        heldHandsOverlay = NSImage(contentsOf: url)
    }

    private func advanceFrame() {
        if speaking {
            frameIndex = frameIndex == 2 ? 3 : 2
        } else {
            frameIndex = frameIndex == 0 ? 1 : 0
        }
        updateImage()
        needsDisplay = true
    }

    private func updateImage() {
        let activeFrames = heldImage == nil || holdingFrames.isEmpty ? frames : holdingFrames
        image = activeFrames[min(frameIndex, max(0, activeFrames.count - 1))]
    }
}

private final class VoiceDispatchTrailWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// User/Voice dispatch always gets a trail. The Buddy is only the start
/// point when it is actually on the workspace; otherwise the command dock is.
enum UserDispatchPresentation {
    static func revealBuddy(voiceEnabled: Bool, buddyEnabled: Bool) -> Bool {
        voiceEnabled && buddyEnabled
    }
}

/// A small, non-interactive shooting-star overlay for user-to-agent dispatch.
/// The actual task remains readable in the target terminal and Activity view;
/// this layer only communicates the hand-off spatially.
private final class VoiceDispatchTrailView: NSView {
    private let trailGlow = CAShapeLayer()
    private let trailCore = CAShapeLayer()
    private let dotGlow = CAShapeLayer()
    private let dotCore = CAShapeLayer()
    private let arrivalRing = CAShapeLayer()
    private var animationID = 0

    private let neonBlue = Accent.cyan.color
    private let neonLilac = Accent.purple.color

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        trailGlow.fillColor = nil
        trailGlow.strokeColor = neonBlue.withAlphaComponent(0.34).cgColor
        trailGlow.lineWidth = 9
        trailGlow.lineCap = .round
        trailGlow.shadowColor = neonBlue.cgColor
        trailGlow.shadowOpacity = 0.58
        trailGlow.shadowRadius = 12
        trailGlow.shadowOffset = .zero

        trailCore.fillColor = nil
        trailCore.strokeColor = neonLilac.withAlphaComponent(0.78).cgColor
        trailCore.lineWidth = 2.4
        trailCore.lineCap = .round

        dotGlow.fillColor = neonBlue.withAlphaComponent(0.42).cgColor
        dotGlow.shadowColor = neonBlue.cgColor
        dotGlow.shadowOpacity = 0.95
        dotGlow.shadowRadius = 14
        dotGlow.shadowOffset = .zero

        dotCore.fillColor = NSColor.white.withAlphaComponent(0.96).cgColor
        dotCore.shadowColor = neonLilac.cgColor
        dotCore.shadowOpacity = 0.95
        dotCore.shadowRadius = 7
        dotCore.shadowOffset = .zero

        arrivalRing.fillColor = nil
        arrivalRing.strokeColor = neonLilac.withAlphaComponent(0.9).cgColor
        arrivalRing.lineWidth = 1.8
        arrivalRing.shadowColor = neonBlue.cgColor
        arrivalRing.shadowOpacity = 0.82
        arrivalRing.shadowRadius = 9
        arrivalRing.shadowOffset = .zero

        [trailGlow, trailCore, arrivalRing, dotGlow, dotCore].forEach { layer?.addSublayer($0) }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func play(
        path: CGPath,
        start: NSPoint,
        end: NSPoint,
        duration: TimeInterval,
        reduceMotion: Bool,
        completion: @escaping () -> Void
    ) {
        animationID += 1
        let animationID = self.animationID
        wantsLayer = true
        if layer == nil { layer = CALayer() }
        [trailGlow, trailCore, arrivalRing, dotGlow, dotCore].forEach { sublayer in
            sublayer.removeAllAnimations()
            sublayer.opacity = 0
            if sublayer.superlayer == nil {
                layer?.addSublayer(sublayer)
            }
        }

        trailGlow.path = path
        trailCore.path = path
        trailGlow.strokeStart = 0
        trailGlow.strokeEnd = 1
        trailCore.strokeStart = 0
        trailCore.strokeEnd = 1

        dotGlow.path = CGPath(ellipseIn: CGRect(x: -11, y: -11, width: 22, height: 22), transform: nil)
        dotCore.path = CGPath(ellipseIn: CGRect(x: -4.5, y: -4.5, width: 9, height: 9), transform: nil)
        arrivalRing.path = CGPath(ellipseIn: CGRect(x: -10, y: -10, width: 20, height: 20), transform: nil)
        dotGlow.position = start
        dotCore.position = start
        arrivalRing.position = end
        arrivalRing.transform = CATransform3DIdentity

        if reduceMotion {
            dotGlow.position = end
            dotCore.position = end
            dotGlow.opacity = 0.95
            dotCore.opacity = 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                guard let self, self.animationID == animationID else { return }
                self.resetLayers()
                completion()
            }
            return
        }

        trailGlow.opacity = 1
        trailCore.opacity = 1
        dotGlow.opacity = 1
        dotCore.opacity = 1

        let timing = CAMediaTimingFunction(name: .easeInEaseOut)
        [trailGlow, trailCore].forEach { layer in
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0
            draw.toValue = 1
            draw.duration = duration * 0.88
            draw.timingFunction = timing
            layer.add(draw, forKey: "dispatch-trail")
        }

        [dotGlow, dotCore].forEach { layer in
            let move = CAKeyframeAnimation(keyPath: "position")
            move.path = path
            move.calculationMode = .paced
            move.duration = duration
            move.timingFunction = timing
            layer.add(move, forKey: "dispatch-flight")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.animationID == animationID else { return }
            self.dotGlow.position = end
            self.dotCore.position = end
            self.dotGlow.removeAnimation(forKey: "dispatch-flight")
            self.dotCore.removeAnimation(forKey: "dispatch-flight")

            self.arrivalRing.opacity = 0
            let arrival = CAAnimationGroup()
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.2
            scale.toValue = 1.7
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.95
            fade.toValue = 0
            arrival.animations = [scale, fade]
            arrival.duration = 0.3
            arrival.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.arrivalRing.add(arrival, forKey: "dispatch-arrival")

            self.fade(self.dotGlow, from: 1, to: 0, duration: 0.16)
            self.fade(self.dotCore, from: 1, to: 0, duration: 0.12)
            self.fade(self.trailGlow, from: 1, to: 0, duration: 0.24)
            self.fade(self.trailCore, from: 1, to: 0, duration: 0.2)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
                guard let self, self.animationID == animationID else { return }
                self.resetLayers()
                completion()
            }
        }
    }

    private func fade(_ layer: CALayer, from: Float, to: Float, duration: TimeInterval) {
        layer.opacity = to
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "dispatch-fade")
    }

    private func resetLayers() {
        [trailGlow, trailCore, arrivalRing, dotGlow, dotCore].forEach {
            $0.removeAllAnimations()
            $0.opacity = 0
        }
    }
}

/// Bottom-right Voice Agent overlay: original pixel creature plus a live
/// speech bubble. It never activates PaintADE or steals the focused terminal.
final class GrokRealtimeVoicePanel: NSObject, NSWindowDelegate {
    // Keep the speech-bubble implementation available for a future compact
    // mode, but keep the current production surface Buddy-only.
    private let speechBubbleEnabled = false
    private let panel: GrokVoicePanelWindow
    private let screenProvider: (() -> NSScreen?)?
    private weak var attachedParent: NSWindow?
    private let bubble = VoiceSpeechBubbleView()
    private let stateLabel = NSTextField(labelWithString: "Ready")
    private let transcriptLabel = NSTextField(wrappingLabelWithString: "Listening …")
    private let spriteView = VoiceAgentSpriteView(frame: .zero)
    private let artifactTray = PaintADEImageArtifactTrayView(frame: .zero)
    private let imagePreview = PaintADEImagePreviewPanel()
    private var artifactTrayHeightConstraint: NSLayoutConstraint!
    private var imageArtifacts: [PaintADEImageArtifact] = []
    private var selectedArtifactID: String?
    private var artifactTrayExpanded = false
    private var dispatchTrailWindow: VoiceDispatchTrailWindow?
    private var dispatchTrailView: VoiceDispatchTrailView?
    private var dispatchGeneration = 0
    private var dispatchStatusGeneration = 0
    private var currentStateText = "Ready"
    private var closeButton: NSButton!
    private var hideButton: NSButton!
    var onToggle: (() -> Void)?
    var onHide: (() -> Void)?
    var onDeleteImageArtifact: ((PaintADEImageArtifact) -> Void)?

    init(model: String, voice: String, screenProvider: (() -> NSScreen?)? = nil) {
        self.screenProvider = screenProvider
        panel = GrokVoicePanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: 390, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.title = "Grok Voice"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        // This panel belongs to PaintADE's full-screen workspace. It must not
        // join every macOS Space: that would make the Buddy appear over other
        // apps after a three-finger desktop swipe.
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        panel.delegate = self
        build(model: model, voice: voice)
    }

    var isSpeechBubbleVisible: Bool { speechBubbleEnabled && !bubble.isHidden }

    func showSpeechBubble() {
        guard speechBubbleEnabled else {
            bubble.isHidden = true
            return
        }
        bubble.isHidden = false
    }

    func hideSpeechBubble() {
        bubble.isHidden = true
    }

    func attach(to parent: NSWindow?) {
        if attachedParent === parent { return }
        if let attachedParent {
            attachedParent.removeChildWindow(panel)
            attachedParent.removeChildWindow(imagePreview)
            if let dispatchTrailWindow {
                attachedParent.removeChildWindow(dispatchTrailWindow)
            }
        }
        attachedParent = parent
        parent?.addChildWindow(panel, ordered: .above)
        imagePreview.attach(to: parent)
        if let dispatchTrailWindow {
            parent?.addChildWindow(dispatchTrailWindow, ordered: .above)
        }
        reanchorWorkspace()
    }

    func show() {
        reanchorWorkspace()
        // Do not activate PaintADE or make this child key. The Buddy may be
        // shown while restoring an existing workspace, but the user's last
        // terminal/browser remains the active input surface.
        panel.orderFront(nil)
    }

    func reanchorWorkspace() {
        if let parentFrame = attachedParent?.frame, parentFrame.width > 0, parentFrame.height > 0 {
            panel.setFrameOrigin(NSPoint(
                x: parentFrame.maxX - panel.frame.width - 18,
                y: parentFrame.minY + 18
            ))
            imagePreview.reanchor(near: panel.frame)
            return
        }
        if let visible = screenProvider?()?.visibleFrame {
            panel.setFrameOrigin(NSPoint(
                x: visible.maxX - panel.frame.width - 18,
                y: visible.minY + 18
            ))
        } else {
            panel.setFrameOrigin(NSPoint(x: 18, y: 18))
        }
    }

    func hide() {
        dispatchTrailWindow?.orderOut(nil)
        imagePreview.hide()
        panel.orderOut(nil)
    }

    func updateState(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            self?.currentStateText = text
            self?.stateLabel.stringValue = text
            self?.stateLabel.textColor = text.localizedCaseInsensitiveContains("error")
                ? Accent.red.color
                : Accent.mint.color
        }
    }

    func updateTranscript(_ text: String) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async { [weak self] in
            self?.transcriptLabel.stringValue = message.isEmpty ? "Listening …" : message
        }
    }

    func updateError(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            self?.stateLabel.stringValue = "Error"
            self?.stateLabel.textColor = Accent.red.color
            self?.transcriptLabel.stringValue = text
        }
    }

    func setSpeaking(_ speaking: Bool) {
        DispatchQueue.main.async { [weak self] in self?.spriteView.setSpeaking(speaking) }
    }

    func updateImageArtifacts(_ artifacts: [PaintADEImageArtifact]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.imageArtifacts = artifacts
            if let selectedArtifactID = self.selectedArtifactID,
               artifacts.contains(where: { $0.id == selectedArtifactID }) {
                // Keep the user's selected image while the inventory changes.
            } else {
                self.selectedArtifactID = artifacts.first?.id
            }
            self.artifactTray.update(artifacts: artifacts, selectedID: self.selectedArtifactID)
            self.refreshHeldThumbnail()
            if let previewArtifact = self.imagePreviewArtifact,
               !artifacts.contains(where: { $0.id == previewArtifact.id }) {
                self.imagePreview.hide()
                self.imagePreviewArtifact = nil
            }
            if artifacts.isEmpty {
                self.setArtifactTrayExpanded(false)
            }
        }
    }

    func showImageStaged(to targetName: String, name: String, path: String, inserted: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.showSpeechBubble()
            self.stateLabel.stringValue = "Image reference prepared"
            self.stateLabel.textColor = Accent.cyan.color
            self.transcriptLabel.stringValue = inserted
                ? "\(name) is in \(targetName)'s workspace. Add your prompt now; no task was sent."
                : "\(name) is stored at \(path) in \(targetName)'s workspace. No task was sent."
            let generation = self.dispatchGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self] in
                guard let self, generation == self.dispatchGeneration else { return }
                self.stateLabel.stringValue = self.currentStateText
                self.stateLabel.textColor = self.currentStateText.localizedCaseInsensitiveContains("error")
                    ? Accent.red.color
                    : Accent.mint.color
            }
        }
    }

    func showImageReferenced(to targetName: String, name: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.showSpeechBubble()
            self.stateLabel.stringValue = "Image reference sent to \(targetName)"
            self.stateLabel.textColor = Accent.cyan.color
            self.transcriptLabel.stringValue = "\(name) was copied to the agent workspace for the explicit voice task."
            let generation = self.dispatchGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                guard let self, generation == self.dispatchGeneration else { return }
                self.stateLabel.stringValue = self.currentStateText
                self.stateLabel.textColor = self.currentStateText.localizedCaseInsensitiveContains("error")
                    ? Accent.red.color
                    : Accent.mint.color
            }
        }
    }

    func showImageCaptured(name: String, count: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.showSpeechBubble()
            self.stateLabel.stringValue = count > 1 ? "Images held: \(count)" : "Image captured"
            self.stateLabel.textColor = Accent.cyan.color
            self.transcriptLabel.stringValue = count > 1
                ? "\(name) is with Buddy. Click the thumbnail to see all images."
                : "\(name) is with Buddy. Drag it into an agent terminal, then add the prompt yourself."
            let generation = self.dispatchGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self] in
                guard let self, generation == self.dispatchGeneration else { return }
                self.stateLabel.stringValue = self.currentStateText
                self.stateLabel.textColor = self.currentStateText.localizedCaseInsensitiveContains("error")
                    ? Accent.red.color
                    : Accent.mint.color
            }
        }
    }

    /// Show the user-facing dispatch moment without stealing focus from the
    /// agent terminal. The shooting star tracks the hand-off; the task body
    /// is typed into the target terminal. The Buddy is only revealed when it
    /// is already part of the surface; otherwise the trail starts at the dock.
    func showDispatch(
        to targetName: String,
        taskText: String,
        targetFrame: NSRect?,
        fallbackSource: NSPoint? = nil,
        revealBuddy: Bool = true
    ) {
        let summary = taskText.trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.showSpeechBubble()
            self.stateLabel.stringValue = "Delegated to \(targetName)"
            self.stateLabel.textColor = Accent.cyan.color
            self.transcriptLabel.stringValue = "→ \(targetName): \(String(summary.prefix(110)))"
            if revealBuddy {
                self.reanchorWorkspace()
                self.panel.orderFrontRegardless()
            }

            self.dispatchGeneration += 1
            self.dispatchStatusGeneration += 1
            let generation = self.dispatchGeneration
            let statusGeneration = self.dispatchStatusGeneration

            let source: NSPoint
            if revealBuddy || self.panel.isVisible {
                source = NSPoint(
                    x: self.panel.frame.maxX - 52,
                    y: self.panel.frame.minY + 72
                )
            } else if let fallbackSource {
                source = fallbackSource
            } else {
                let workspace = self.attachedParent?.frame ?? .zero
                source = NSPoint(x: workspace.midX, y: workspace.minY + 36)
            }
            let destination = targetFrame.map {
                NSPoint(x: $0.midX, y: $0.midY)
            } ?? NSPoint(x: source.x - 110, y: source.y + 90)

            let distance = hypot(destination.x - source.x, destination.y - source.y)
            let midpoint = NSPoint(
                x: (source.x + destination.x) / 2,
                y: (source.y + destination.y) / 2
            )
            let bend = min(max(distance * 0.08, 28), 110)
            let normal = distance > 0
                ? NSPoint(
                    x: -(destination.y - source.y) / distance,
                    y: (destination.x - source.x) / distance
                )
                : NSPoint(x: 0, y: 1)
            let control = NSPoint(
                x: midpoint.x + normal.x * bend,
                y: midpoint.y + normal.y * bend
            )
            let screenPath = CGMutablePath()
            screenPath.move(to: source)
            screenPath.addQuadCurve(to: destination, control: control)

            let padding: CGFloat = 26
            var overlayFrame = screenPath.boundingBoxOfPath.insetBy(dx: -padding, dy: -padding)
            overlayFrame.size.width = max(overlayFrame.width, 1)
            overlayFrame.size.height = max(overlayFrame.height, 1)
            var transform = CGAffineTransform(
                translationX: -overlayFrame.minX,
                y: -overlayFrame.minY
            )
            guard let localPath = screenPath.copy(using: &transform) else { return }

            let (trail, trailView) = self.makeDispatchTrail()
            trail.setFrame(overlayFrame, display: true)
            trail.alphaValue = 1
            trail.orderFrontRegardless()
            let localStart = NSPoint(
                x: source.x - overlayFrame.minX,
                y: source.y - overlayFrame.minY
            )
            let localEnd = NSPoint(
                x: destination.x - overlayFrame.minX,
                y: destination.y - overlayFrame.minY
            )
            let duration = min(max(0.48 + distance / 2_400, 0.48), 0.78)
            trailView.play(
                path: localPath,
                start: localStart,
                end: localEnd,
                duration: duration,
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ) { [weak self, weak trail] in
                guard let self, generation == self.dispatchGeneration else { return }
                trail?.orderOut(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self,
                          generation == self.dispatchGeneration,
                          statusGeneration == self.dispatchStatusGeneration else { return }
                    self.stateLabel.stringValue = self.currentStateText
                    self.stateLabel.textColor = self.currentStateText.localizedCaseInsensitiveContains("error")
                        ? Accent.red.color
                        : Accent.mint.color
                }
            }
        }
    }

    /// Called after the task body was written into the target terminal.
    func showDispatchDelivered(to targetName: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dispatchStatusGeneration += 1
            let statusGeneration = self.dispatchStatusGeneration
            self.showSpeechBubble()
            self.stateLabel.stringValue = "Delivery confirmed"
            self.stateLabel.textColor = Accent.mint.color
            self.transcriptLabel.stringValue = "The task is in \(targetName)'s terminal."
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                guard let self, statusGeneration == self.dispatchStatusGeneration else { return }
                self.stateLabel.stringValue = self.currentStateText
                self.stateLabel.textColor = self.currentStateText.localizedCaseInsensitiveContains("error")
                    ? Accent.red.color
                    : Accent.mint.color
            }
        }
    }

    func showDispatchFailed(to targetName: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dispatchStatusGeneration += 1
            let statusGeneration = self.dispatchStatusGeneration
            self.showSpeechBubble()
            self.stateLabel.stringValue = "Delivery failed"
            self.stateLabel.textColor = Accent.red.color
            self.transcriptLabel.stringValue = "The task could not be delivered to \(targetName)."
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
                guard let self, statusGeneration == self.dispatchStatusGeneration else { return }
                self.stateLabel.stringValue = self.currentStateText
                self.stateLabel.textColor = self.currentStateText.localizedCaseInsensitiveContains("error")
                    ? Accent.red.color
                    : Accent.mint.color
            }
        }
    }

    private func makeDispatchTrail() -> (VoiceDispatchTrailWindow, VoiceDispatchTrailView) {
        if let dispatchTrailWindow, let dispatchTrailView {
            return (dispatchTrailWindow, dispatchTrailView)
        }
        let trailView = VoiceDispatchTrailView(frame: .zero)
        let trail = VoiceDispatchTrailWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        trail.isOpaque = false
        trail.backgroundColor = .clear
        trail.hasShadow = false
        trail.isReleasedWhenClosed = false
        trail.isFloatingPanel = true
        trail.hidesOnDeactivate = false
        trail.level = .floating
        trail.ignoresMouseEvents = true
        trail.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        trail.contentView = trailView
        attachedParent?.addChildWindow(trail, ordered: .above)
        dispatchTrailWindow = trail
        dispatchTrailView = trailView
        return (trail, trailView)
    }

    private func build(model: String, voice: String) {
        panel.contentView = NSView()
        guard let root = panel.contentView else { return }
        root.wantsLayer = true
        root.addSubview(bubble)
        bubble.isHidden = true
        root.addSubview(spriteView)
        root.addSubview(artifactTray)

        hideButton = NSButton(title: "", target: self, action: #selector(hidePanelClicked))
        hideButton.isBordered = false
        hideButton.contentTintColor = Theme.text.withAlphaComponent(0.58)
        hideButton.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "Hide Voice Buddy")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
        hideButton.toolTip = "Hide Voice Buddy"
        hideButton.setAccessibilityLabel("Hide Voice Buddy")
        hideButton.setAccessibilityHelp("Hide the Buddy; Voice controls remain available in the Command Dock")
        hideButton.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(hideButton)

        let title = NSTextField(labelWithString: "GROK VOICE")
        title.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        title.textColor = Theme.cursor
        title.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(title)

        let subtitle = NSTextField(labelWithString: "PaintADE Voice Agent")
        subtitle.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        subtitle.textColor = Theme.text
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(subtitle)

        closeButton = NSButton(title: "", target: self, action: #selector(closeClicked))
        closeButton.isBordered = false
        closeButton.contentTintColor = Theme.text.withAlphaComponent(0.5)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close info bubble")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(closeButton)

        stateLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        stateLabel.textColor = Accent.mint.color
        stateLabel.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(stateLabel)

        transcriptLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        transcriptLabel.textColor = Theme.text.withAlphaComponent(0.88)
        transcriptLabel.maximumNumberOfLines = 3
        transcriptLabel.preferredMaxLayoutWidth = 220
        transcriptLabel.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(transcriptLabel)

        let footer = NSTextField(labelWithString: "\(voice.uppercased()) · \(model)")
        footer.font = NSFont.systemFont(ofSize: 9, weight: .regular)
        footer.textColor = Theme.text.withAlphaComponent(0.34)
        footer.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(footer)

        bubble.translatesAutoresizingMaskIntoConstraints = false
        spriteView.translatesAutoresizingMaskIntoConstraints = false
        artifactTray.translatesAutoresizingMaskIntoConstraints = false
        artifactTray.isHidden = true
        artifactTray.onSelect = { [weak self] artifact in
            self?.selectedArtifactID = artifact.id
            self?.artifactTray.update(artifacts: self?.imageArtifacts ?? [], selectedID: artifact.id)
            self?.refreshHeldThumbnail()
        }
        artifactTray.onPreview = { [weak self] artifact in
            self?.showImagePreview(artifact)
        }
        artifactTray.onDelete = { [weak self] artifact in
            self?.onDeleteImageArtifact?(artifact)
        }
        artifactTray.onClose = { [weak self] in
            self?.setArtifactTrayExpanded(false)
        }
        artifactTrayHeightConstraint = artifactTray.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            bubble.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            // Center the speech bubble over the Buddy rather than leaving it
            // at the far left of the 390pt voice panel.
            bubble.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 104),
            bubble.widthAnchor.constraint(equalToConstant: 270),
            bubble.heightAnchor.constraint(equalToConstant: 144),
            spriteView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -2),
            spriteView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -3),
            spriteView.widthAnchor.constraint(equalToConstant: 142),
            spriteView.heightAnchor.constraint(equalToConstant: 142),
            hideButton.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            hideButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            hideButton.widthAnchor.constraint(equalToConstant: 24),
            hideButton.heightAnchor.constraint(equalToConstant: 24),
            artifactTray.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            artifactTray.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            artifactTray.bottomAnchor.constraint(equalTo: spriteView.topAnchor, constant: 6),
            artifactTrayHeightConstraint,
            title.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 16),
            title.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 16),
            title.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -8),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            closeButton.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 12),
            closeButton.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -12),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),
            stateLabel.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 8),
            stateLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            stateLabel.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -16),
            transcriptLabel.topAnchor.constraint(equalTo: stateLabel.bottomAnchor, constant: 4),
            transcriptLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            transcriptLabel.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -16),
            footer.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            footer.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -17),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: bubble.trailingAnchor, constant: -16),
        ])
        spriteView.setAccessibilityElement(true)
        spriteView.setAccessibilityRole(.button)
        spriteView.setAccessibilityLabel("Grok Voice Agent")
        spriteView.setAccessibilityHelp("Start or stop Voice")
        spriteView.onActivate = { [weak self] in
            self?.onToggle?()
        }
        spriteView.onHeldImageActivate = { [weak self] in
            self?.setArtifactTrayExpanded(!(self?.artifactTrayExpanded ?? false))
        }
    }

    private func refreshHeldThumbnail() {
        guard let selectedArtifactID,
              let artifact = imageArtifacts.first(where: { $0.id == selectedArtifactID }),
              let image = artifact.previewImage else {
            spriteView.setHeldImage(nil, url: nil, count: 0)
            return
        }
        spriteView.setHeldImage(image, url: artifact.storedURL, count: imageArtifacts.count)
    }

    private var imagePreviewArtifact: PaintADEImageArtifact?

    private func showImagePreview(_ artifact: PaintADEImageArtifact) {
        imagePreviewArtifact = artifact
        imagePreview.show(artifact: artifact)
        imagePreview.reanchor(near: panel.frame)
    }

    private func setArtifactTrayExpanded(_ expanded: Bool) {
        // An empty inventory must still be allowed to collapse a tray that
        // was already visible when its last artifact was delivered/deleted.
        // Only block opening when there is nothing to show.
        if expanded && imageArtifacts.isEmpty { return }
        artifactTrayExpanded = expanded
        artifactTray.isHidden = false
        artifactTrayHeightConstraint.constant = expanded ? 70 : 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.24
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            artifactTray.animator().alphaValue = expanded ? 1 : 0
            panel.contentView?.superview?.layoutSubtreeIfNeeded()
        } completionHandler: { [weak self] in
            guard let self else { return }
            if !self.artifactTrayExpanded {
                self.artifactTray.isHidden = true
            }
        }
    }

    @objc private func closeClicked() {
        hideSpeechBubble()
    }

    @objc private func hidePanelClicked() {
        onHide?()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hideSpeechBubble()
        return false
    }
}
