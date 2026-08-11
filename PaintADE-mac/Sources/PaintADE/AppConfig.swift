import Foundation

enum SpeechInputEngine: String, CaseIterable {
    case automatic = "auto"
    case grok = "grok"
    case groq = "groq"
    case onDevice = "local"

    var title: String {
        switch self {
        case .automatic: return "Auto"
        case .grok: return "Grok STT"
        case .groq: return "Groq Whisper"
        case .onDevice: return "On-device"
        }
    }

    var detail: String {
        switch self {
        case .automatic:
            return "Groq Whisper when configured; otherwise macOS speech recognition"
        case .grok:
            return "Grok OAuth · xAI Speech-to-Text; falls back if unavailable"
        case .groq:
            return "Groq API key · Whisper transcription; falls back if unavailable"
        case .onDevice:
            return "macOS SFSpeechRecognizer · no cloud transcription"
        }
    }
}

/// User configuration, read from ~/Library/Application Support/PaintADE/config.json.
///
/// Example:
/// {
///   "groqApiKey": "gsk_...",
///   "dashscopeApiKey": "sk-...",
///   "ttsEngine": "off",
///   "voiceInterfaceEnabled": false,
///   "qwenTtsVoice": "Cherry",
///   "confirmMode": "dangerous"
/// }
struct AppConfig {
    var groqApiKey: String?
    /// Speech-to-text input path: `auto`, `grok`, `groq`, or `local`.
    /// Auto preserves the historical behavior: Groq when configured, then
    /// the on-device macOS recognizer.
    var sttEngine: String
    /// Alibaba DashScope / Model Studio key — used for Qwen TTS (and later
    /// optional Omni Realtime on the converse lane only).
    var dashscopeApiKey: String?
    /// "off" (visual feedback only), "grok" (xAI OAuth TTS, same voice id
    /// as Realtime), "qwen" (DashScope Qwen3-TTS), "piper" (local), or
    /// "system" (AVSpeech). Fallback chain on failure always ends in an
    /// available local voice unless speech output is explicitly off.
    var ttsEngine: String
    var piperBinary: String?
    var piperModel: String?
    /// Qwen TTS model id (default `qwen3-tts-flash`).
    var qwenTtsModel: String
    /// Built-in voice name (e.g. Cherry, Ethan, Serena). See Qwen TTS docs.
    var qwenTtsVoice: String
    /// `intl` (Singapore) or `cn` (Beijing). Keys are region-specific.
    var qwenTtsRegion: String
    /// Language hint for synthesis quality. The current product surface is English-only.
    var qwenTtsLanguage: String
    /// Optional Instruct text for clearer speech (Token Plan). Empty string
    /// disables instruction; omit/null uses the provider default.
    var qwenTtsInstruction: String?
    /// "dangerous" (ask before dangerous tasks / closing agents — the safety
    /// model), "always" (ask before every task), "never"
    /// (legacy power-user valve), or "yolo" (explicitly labelled full
    /// automatic confirmation mode).
    var confirmMode: String
    /// Route parser misses through a Groq-hosted LLM (conversation layer).
    var llmRouting: Bool
    /// Groq chat model for the intent router. Default is a production model
    /// that survives the 2026-08-16 llama sunset (`llama-3.3-70b-versatile` /
    /// `llama-3.1-8b-instant`). Override via config if desired; fallback runs
    /// once on HTTP 404/429.
    var intentModel: String
    var intentModelFallback: String
    /// Send short terminal output excerpts to the router so it can phrase
    /// status answers naturally. Off by default (terminal content is private).
    var awarenessRouting: Bool
    /// Volunteer ONE spoken line when an agent finishes its voice-given task.
    /// Off by default; never repeats.
    var proactiveNotify: Bool
    /// Reformulate task fragments into clean imperative sentences before they
    /// are typed into the agent's terminal (for example, a research request).
    /// On any failure the original text is sent.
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
    /// Exactly one card can be the explicit Board lead at a time.
    var orchestratorName: String?
    /// Placement policy for agent cards; browser cards retain their own
    /// research position and are never reflowed implicitly.
    var autoArrangeMode: AutoArrangeMode
    /// Applied only to newly launched CLI processes; never written into a
    /// provider's own configuration file.
    var agentPermissionMode: AgentPermissionMode
    /// Feature flag for the shared canvas navigation (pan/pinch zoom).
    /// Default `false` = FROZEN: the desktop behaves as a plain arrangement
    /// surface — the camera stays at identity (offset zero, zoom 1×), world
    /// frames project 1:1 to screen space, and pan/pinch gestures are no-ops.
    /// The full CanvasViewport/CanvasTransform/overview machinery is kept in
    /// the codebase so the flag can be flipped back on later without rebuild-
    /// ing any of it. Set to `true` in config.json to re-enable navigation.
    var canvasNavigationEnabled: Bool = false
    /// Seconds before a board assignment is marked stale (F12). Clamped 60…86400.
    var boardStaleAfterSec: TimeInterval = BoardCenter.defaultStaleAfter
    /// Visual appearance: "dark" or "light".
    var appearance: String
    /// xAI Realtime model alias. The alias keeps the app on the provider's
    /// current voice model without hard-coding a dated snapshot.
    var grokRealtimeModel: String = "grok-voice-latest"
    /// xAI Realtime voice (`eve`, `ara`, `leo`, `rex`, or `sal`).
    var grokRealtimeVoice: String = "eve"
    /// Seconds without detected speech before native Realtime Voice stops.
    /// Zero disables the automatic idle guard; Voice can be started again from
    /// the Voice menu or Settings.
    var grokRealtimeIdleTimeoutSec: TimeInterval = 120
    /// Keeps the Buddy visible on the PaintADE workspace when enabled. A
    /// manual Voice start can still reveal it on demand.
    var grokRealtimeBuddyEnabled: Bool = false
    /// Shows Fusion microphone controls and the Grok Realtime affordances.
    /// Text-only is the default so Voice remains an opt-in capability.
    var voiceInterfaceEnabled: Bool = false

    var usesGroq: Bool {
        !(groqApiKey ?? "").isEmpty
    }

    var speechInputEngine: SpeechInputEngine {
        SpeechInputEngine(rawValue: sttEngine) ?? .automatic
    }

    var usesDashScope: Bool {
        !(dashscopeApiKey ?? "").isEmpty
    }

    var usesQwenTTS: Bool {
        ttsEngine == "qwen" && usesDashScope
    }

    var usesPiper: Bool {
        ttsEngine == "piper" && !(piperBinary ?? "").isEmpty && !(piperModel ?? "").isEmpty
    }

    /// Piper is available as a fallback even when the primary engine is Qwen.
    var piperConfigured: Bool {
        !(piperBinary ?? "").isEmpty && !(piperModel ?? "").isEmpty
    }

    static let confirmationModes: Set<String> = ["dangerous", "always", "never", "yolo"]
    static let sttEngines: Set<String> = Set(SpeechInputEngine.allCases.map(\.rawValue))
    static let ttsEngines: Set<String> = ["off", "grok", "qwen", "piper", "system"]
    static let grokRealtimeVoices: Set<String> = ["ara", "eve", "leo", "rex", "sal"]

    /// Both names bypass today's confirmation gates. "yolo" is the visible,
    /// opt-in UI mode; "never" remains compatible with existing config files.
    var bypassesConfirmations: Bool {
        confirmMode == "never" || confirmMode == "yolo"
    }

    static func load() -> AppConfig {
        var config = AppConfig(
            groqApiKey: nil,
            sttEngine: SpeechInputEngine.automatic.rawValue,
            dashscopeApiKey: nil,
            ttsEngine: "off",
            piperBinary: nil,
            piperModel: nil,
            // Token Plan (sk-sp-…) defaults — payg uses qwen3-tts-flash / Cherry.
            qwenTtsModel: "qwen-audio-3.0-tts-plus",
            qwenTtsVoice: "longanlingxin",
            qwenTtsRegion: "token-plan",
            qwenTtsLanguage: AppLanguage.ttsLanguage,
            qwenTtsInstruction: nil, // → QwenTTS.defaultInstruction
            confirmMode: "dangerous",
            llmRouting: true,
            intentModel: "openai/gpt-oss-120b",
            intentModelFallback: "openai/gpt-oss-20b",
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
            canvasNavigationEnabled: false,
            boardStaleAfterSec: BoardCenter.defaultStaleAfter,
            appearance: "dark",
            grokRealtimeModel: "grok-voice-latest",
            grokRealtimeVoice: "eve",
            grokRealtimeIdleTimeoutSec: 120,
            grokRealtimeBuddyEnabled: false,
            voiceInterfaceEnabled: false
        )

        if let data = try? Data(contentsOf: configURL()),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            config.groqApiKey = json["groqApiKey"] as? String
            if let engine = json["sttEngine"] as? String,
               sttEngines.contains(engine) {
                config.sttEngine = engine
            }
            config.dashscopeApiKey = json["dashscopeApiKey"] as? String
            let explicitEngine = json["ttsEngine"] as? String
            if let engine = explicitEngine, ttsEngines.contains(engine) {
                config.ttsEngine = engine
            } else if explicitEngine == nil {
                // Existing config files predate the explicit silent default.
                // Preserve their historical audible system feedback unless
                // the user has selected an engine explicitly.
                config.ttsEngine = "system"
            } else {
                config.ttsEngine = "off"
            }
            config.piperBinary = json["piperBinary"] as? String
            config.piperModel = json["piperModel"] as? String
            if let model = json["qwenTtsModel"] as? String, !model.isEmpty {
                config.qwenTtsModel = model
            }
            if let voice = json["qwenTtsVoice"] as? String, !voice.isEmpty {
                config.qwenTtsVoice = voice
            }
            if let region = json["qwenTtsRegion"] as? String {
                let r = region.lowercased()
                if r == "cn" || r == "beijing" {
                    config.qwenTtsRegion = "cn"
                } else if r == "intl" || r == "singapore" {
                    config.qwenTtsRegion = "intl"
                } else if r == "token-plan" || r == "token" || r == "tokenplan" {
                    config.qwenTtsRegion = "token-plan"
                } else {
                    config.qwenTtsRegion = r
                }
            }
            if let lang = json["qwenTtsLanguage"] as? String, !lang.isEmpty {
                // Older builds used German as their implicit voice language.
                // Keep the config key compatible, but migrate the product
                // default to the current English-only surface.
                config.qwenTtsLanguage = AppLanguage.ttsLanguage
            }
            // Present key (even empty) is intentional: "" disables instruction.
            if json.keys.contains("qwenTtsInstruction") {
                config.qwenTtsInstruction = json["qwenTtsInstruction"] as? String
            }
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
            config.canvasNavigationEnabled = (json["canvasNavigationEnabled"] as? Bool) ?? false
            if let stale = json["boardStaleAfterSec"] as? Double {
                config.boardStaleAfterSec = min(86_400, max(60, stale))
            } else if let staleInt = json["boardStaleAfterSec"] as? Int {
                config.boardStaleAfterSec = min(86_400, max(60, TimeInterval(staleInt)))
            }
            if let a = json["appearance"] as? String, a == "dark" || a == "light" {
                config.appearance = a
            }
            if let model = json["grokRealtimeModel"] as? String,
               !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               model.count <= 100 {
                config.grokRealtimeModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let voice = json["grokRealtimeVoice"] as? String {
                let normalized = voice.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if grokRealtimeVoices.contains(normalized) {
                    config.grokRealtimeVoice = normalized
                }
            }
            if let timeout = json["grokRealtimeIdleTimeoutSec"] as? Double {
                config.grokRealtimeIdleTimeoutSec = min(3600, max(0, timeout))
            } else if let timeout = json["grokRealtimeIdleTimeoutSec"] as? Int {
                config.grokRealtimeIdleTimeoutSec = min(3600, max(0, TimeInterval(timeout)))
            }
            if let buddyEnabled = json["grokRealtimeBuddyEnabled"] as? Bool {
                config.grokRealtimeBuddyEnabled = buddyEnabled
            }
            if let voiceEnabled = json["voiceInterfaceEnabled"] as? Bool {
                config.voiceInterfaceEnabled = voiceEnabled
            } else if json.keys.contains("grokRealtimeBuddyEnabled") {
                // Older builds used the Buddy preference as the only visible
                // Voice opt-in. Preserve that explicit choice on migration;
                // installs without the key remain text-only.
                config.voiceInterfaceEnabled = config.grokRealtimeBuddyEnabled
            }
        }

        // Environment fallback (useful when running the bundle binary from a terminal).
        if config.groqApiKey == nil || config.groqApiKey?.isEmpty == true {
            config.groqApiKey = ProcessInfo.processInfo.environment["GROQ_API_KEY"]
        }
        if config.dashscopeApiKey == nil || config.dashscopeApiKey?.isEmpty == true {
            config.dashscopeApiKey =
                ProcessInfo.processInfo.environment["DASHSCOPE_API_KEY"]
                ?? ProcessInfo.processInfo.environment["QWEN_API_KEY"]
        }
        // A provider key must never silently change the selected speech
        // engine. Cloud speech is an explicit user choice, which keeps cost
        // and privacy expectations stable after a key is added.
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
