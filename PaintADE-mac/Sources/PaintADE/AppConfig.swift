import Foundation

/// User configuration, read from ~/Library/Application Support/PaintADE/config.json.
///
/// Example:
/// {
///   "groqApiKey": "gsk_...",
///   "ttsEngine": "piper",
///   "piperBinary": "/opt/homebrew/bin/piper",
///   "piperModel": "/Users/you/piper/de_DE-thorsten-medium.onnx",
///   "confirmMode": "dangerous"
/// }
struct AppConfig {
    var groqApiKey: String?
    var ttsEngine: String // "piper" or "system"
    var piperBinary: String?
    var piperModel: String?
    /// "dangerous" (ask before dangerous tasks / closing agents — the spec's
    /// Sicherheitsmodell), "always" (ask before every task), "never"
    /// (legacy power-user valve), or "yolo" (explicitly labelled full
    /// automatic confirmation mode).
    var confirmMode: String
    /// Route parser misses through a Groq-hosted LLM (conversation layer).
    var llmRouting: Bool
    /// Groq chat model for the intent router. NOTE: llama-3.3-70b-versatile and
    /// llama-3.1-8b-instant are sunset by Groq on 2026-08-16 — hence the
    /// fallback model and why both live in config.
    var intentModel: String
    var intentModelFallback: String
    /// Send short terminal output excerpts to the router so it can phrase
    /// status answers naturally. Off by default (terminal content is private).
    var awarenessRouting: Bool
    /// Volunteer ONE spoken line when an agent finishes its voice-given task
    /// ("Chase ist fertig"). Off by default; never repeats.
    var proactiveNotify: Bool
    /// Reformulate task fragments into clean imperative sentences before they
    /// are typed into the agent's terminal ("über Italien recherchieren" →
    /// "Recherchiere über Italien."). On any failure the original text is sent.
    var taskRewrite: Bool
    /// Small/fast model for the task rewrite (preview-tier Qwen as requested
    /// by the owner), with a production-tier fallback on 404/429.
    var rewriteModel: String
    var rewriteModelFallback: String
    /// Wallpaper: filename inside ~/Library/Application Support/PaintADE/backgrounds/
    /// (never an absolute path — panel entitlements don't survive relaunch).
    /// nil/absent (or file missing at launch) = the gradient fallback.
    var backgroundImage: String?
    /// Flat black scrim alpha baked under the wallpaper. It stays restrained:
    /// contrast comes from glass cards, not a blanket over the user's photo.
    var backgroundScrim: Double
    /// Persisted navigation state for the shared agent canvas.
    var canvasOffsetX: Double
    var canvasOffsetY: Double
    var canvasZoom: Double
    /// Exactly one card can own the coordinator briefing at a time.
    var orchestratorName: String?
    /// Placement policy for agent cards; browser cards retain their own
    /// research position and are never reflowed implicitly.
    var autoArrangeMode: AutoArrangeMode
    /// Applied only to newly launched CLI processes; never written into a
    /// provider's own configuration file.
    var agentPermissionMode: AgentPermissionMode
    /// Run limits — hand-editable, clamped DOWN to RunLimits.hardMax at
    /// load (config lowers limits, never raises them). No bridge verb
    /// writes AppConfig. A running run snapshots its limits at start.
    var runLimits: RunLimits
    /// Feature flag for the shared canvas navigation (pan/pinch zoom).
    /// Default `false` = FROZEN: the desktop behaves as a plain arrangement
    /// surface — the camera stays at identity (offset zero, zoom 1×), world
    /// frames project 1:1 to screen space, and pan/pinch gestures are no-ops.
    /// The full CanvasViewport/CanvasTransform/overview machinery is kept in
    /// the codebase so the flag can be flipped back on later without rebuild-
    /// ing any of it. Set to `true` in config.json to re-enable navigation.
    var canvasNavigationEnabled: Bool = false
    /// Visual appearance: "dark" or "light".
    var appearance: String

    var usesGroq: Bool {
        !(groqApiKey ?? "").isEmpty
    }

    var usesPiper: Bool {
        ttsEngine == "piper" && !(piperBinary ?? "").isEmpty && !(piperModel ?? "").isEmpty
    }

    static let confirmationModes: Set<String> = ["dangerous", "always", "never", "yolo"]

    /// Both names bypass today's confirmation gates. "yolo" is the visible,
    /// opt-in UI mode; "never" remains compatible with existing config files.
    var bypassesConfirmations: Bool {
        confirmMode == "never" || confirmMode == "yolo"
    }

    static func load() -> AppConfig {
        var config = AppConfig(
            groqApiKey: nil,
            ttsEngine: "system",
            piperBinary: nil,
            piperModel: nil,
            confirmMode: "dangerous",
            llmRouting: true,
            intentModel: "llama-3.3-70b-versatile",
            intentModelFallback: "openai/gpt-oss-120b",
            awarenessRouting: false,
            proactiveNotify: false,
            taskRewrite: true,
            rewriteModel: "qwen/qwen3.6-27b",
            rewriteModelFallback: "openai/gpt-oss-20b",
            backgroundImage: nil,
            backgroundScrim: 0.14,
            canvasOffsetX: 0,
            canvasOffsetY: 0,
            canvasZoom: Double(CanvasViewport.defaultZoom),
            orchestratorName: nil,
            autoArrangeMode: .defaultMode,
            agentPermissionMode: .defaultMode,
            runLimits: .defaults,
            canvasNavigationEnabled: false,
            appearance: "dark"
        )

        if let data = try? Data(contentsOf: configURL()),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            config.groqApiKey = json["groqApiKey"] as? String
            config.ttsEngine = (json["ttsEngine"] as? String) ?? "system"
            config.piperBinary = json["piperBinary"] as? String
            config.piperModel = json["piperModel"] as? String
            if let mode = json["confirmMode"] as? String,
               confirmationModes.contains(mode) {
                // Surface the older "never" spelling as the explicit UI
                // choice so a silent no-confirmation state is never hidden.
                config.confirmMode = mode == "never" ? "yolo" : mode
            }
            config.llmRouting = (json["llmRouting"] as? Bool) ?? true
            if let model = json["intentModel"] as? String, !model.isEmpty {
                config.intentModel = model
            }
            if let fallback = json["intentModelFallback"] as? String, !fallback.isEmpty {
                config.intentModelFallback = fallback
            }
            config.awarenessRouting = (json["awarenessRouting"] as? Bool) ?? false
            config.proactiveNotify = (json["proactiveNotify"] as? Bool) ?? false
            config.taskRewrite = (json["taskRewrite"] as? Bool) ?? true
            if let model = json["rewriteModel"] as? String, !model.isEmpty {
                config.rewriteModel = model
            }
            if let fallback = json["rewriteModelFallback"] as? String, !fallback.isEmpty {
                config.rewriteModelFallback = fallback
            }
            config.backgroundImage = json["backgroundImage"] as? String
            if let scrim = json["backgroundScrim"] as? Double {
                // 0.42 was the former implicit default, before this became a
                // user-facing choice. Migrate it to the lighter default.
                // Legacy "heavy" default → current light fleet default.
                let migrated = abs(scrim - 0.42) < 0.001 ? 0.14
                    : (abs(scrim - 0.18) < 0.001 ? 0.14 : scrim)
                config.backgroundScrim = min(max(migrated, 0.08), 0.38)
            }
            config.canvasOffsetX = (json["canvasOffsetX"] as? Double) ?? 0
            config.canvasOffsetY = (json["canvasOffsetY"] as? Double) ?? 0
            if let zoom = json["canvasZoom"] as? Double {
                config.canvasZoom = min(
                    Double(CanvasViewport.maximumZoom),
                    max(Double(CanvasViewport.minimumZoom), zoom)
                )
            }
            config.orchestratorName = json["orchestratorName"] as? String
            config.autoArrangeMode = AutoArrangeMode.resolve(json["autoArrangeMode"] as? String)
            config.agentPermissionMode = AgentPermissionMode.resolve(json["agentPermissionMode"] as? String)
            var limits = RunLimits.defaults
            if let v = json["runMaxWorkers"] as? Int { limits.maxWorkers = v }
            if let v = json["runMaxParallel"] as? Int { limits.maxParallel = v }
            if let v = json["runMaxTasks"] as? Int { limits.maxTasks = v }
            if let v = json["runMaxRetriesPerTask"] as? Int { limits.maxRetriesPerTask = v }
            if let v = json["runMaxTotalRetries"] as? Int { limits.maxTotalRetries = v }
            if let v = json["runMaxRuntimeMinutes"] as? Int { limits.maxRuntimeMinutes = v }
            if let v = json["runMaxDepth"] as? Int { limits.maxDepth = v }
            if let v = json["runStallMinutes"] as? Int { limits.stallMinutes = v }
            config.runLimits = RunLimits.clamped(limits)
            config.canvasNavigationEnabled = (json["canvasNavigationEnabled"] as? Bool) ?? false
            if let a = json["appearance"] as? String, a == "dark" || a == "light" {
                config.appearance = a
            }
        }

        // Environment fallback (useful when running the bundle binary from a terminal).
        if config.groqApiKey == nil || config.groqApiKey?.isEmpty == true {
            config.groqApiKey = ProcessInfo.processInfo.environment["GROQ_API_KEY"]
        }
        return config
    }

    static func configURL() -> URL {
        let dir = PaintADEPaths.root
        // Owner-only: config.json holds the Groq API key. Runs before the
        // SessionStore/BridgeServer chmods, so the invariant does not depend
        // on initialization order.
        BridgeFilePermissions.ensureRestrictedDirectory(dir)
        let url = dir.appendingPathComponent("config.json")
        // Pre-hardening installs left config.json 0644; writes publish 0600,
        // and this tightens the file even for installs that never write.
        if FileManager.default.fileExists(atPath: url.path) {
            chmod(url.path, 0o600)
        }
        return url
    }

    /// Read-modify-write on the RAW JSON dictionary — unknown keys survive,
    /// the file stays human-editable ([.prettyPrinted, .sortedKeys], atomic
    /// within this process). Edit config.json by hand while the app is quit;
    /// concurrent writers (a second app instance) can lose updates.
    static func write(_ mutate: (inout [String: Any]) -> Void) {
        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: configURL()),
           let existing = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            json = existing
        }
        mutate(&json)
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
            // config.json holds the Groq API key — publish 0600 via the one
            // audited atomic path (Foundation's .atomic gives no mode control).
            // Read-modify-write semantics (unknown keys survive) unchanged.
            _ = BridgeFilePermissions.atomicWriteRestricted(data, to: configURL())
        }
    }
}
