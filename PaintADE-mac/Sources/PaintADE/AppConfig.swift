import Foundation

/// User configuration, read from ~/Library/Application Support/PaintADE/config.json.
///
/// Example:
/// {
///   "groqApiKey": "gsk_...",
///   "ttsEngine": "piper",
///   "piperBinary": "/opt/homebrew/bin/piper",
///   "piperModel": "/Users/you/piper/de_DE-thorsten-medium.onnx"
/// }
struct AppConfig {
    var groqApiKey: String?
    var ttsEngine: String // "piper" or "system"
    var piperBinary: String?
    var piperModel: String?

    var usesGroq: Bool {
        !(groqApiKey ?? "").isEmpty
    }

    var usesPiper: Bool {
        ttsEngine == "piper" && !(piperBinary ?? "").isEmpty && !(piperModel ?? "").isEmpty
    }

    static func load() -> AppConfig {
        var config = AppConfig(groqApiKey: nil, ttsEngine: "system", piperBinary: nil, piperModel: nil)

        if let data = try? Data(contentsOf: configURL()),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            config.groqApiKey = json["groqApiKey"] as? String
            config.ttsEngine = (json["ttsEngine"] as? String) ?? "system"
            config.piperBinary = json["piperBinary"] as? String
            config.piperModel = json["piperModel"] as? String
        }

        // Environment fallback (useful when running the bundle binary from a terminal).
        if config.groqApiKey == nil || config.groqApiKey?.isEmpty == true {
            config.groqApiKey = ProcessInfo.processInfo.environment["GROQ_API_KEY"]
        }
        return config
    }

    static func configURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("PaintADE", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }
}
