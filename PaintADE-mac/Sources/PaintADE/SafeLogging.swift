import Foundation

/// Small, content-aware logging facade for the native app.
///
/// Normal diagnostics deliberately contain event names, lengths, status codes
/// and error types only. Raw transcript/task/model diagnostics are available
/// solely through the explicit local `PAINTADE_DEBUG_DIAGNOSTICS=1` switch (or
/// the matching local UserDefaults flag) and must never be enabled in shared
/// or production logs.
enum PaintADELog {
    private static let debugEnvironmentKey = "PAINTADE_DEBUG_DIAGNOSTICS"
    private static let debugDefaultsKey = "PaintADE.DebugDiagnostics"

    static var rawDiagnosticsEnabled: Bool {
        let value = ProcessInfo.processInfo.environment[debugEnvironmentKey]?.lowercased()
        if ["1", "true", "yes", "on"].contains(value) { return true }
        return UserDefaults.standard.bool(forKey: debugDefaultsKey)
    }

    static func event(_ subsystem: String, _ name: String, fields: [String: String] = [:]) {
        let suffix = fields
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        let line = suffix.isEmpty ? name : "\(name) \(suffix)"
        print("[\(subsystem)] \(line)")
    }

    /// Log a potentially sensitive value as a length-only event by default.
    /// Raw output is intentionally opt-in and local-only.
    static func sensitive(
        _ subsystem: String,
        _ name: String,
        value: String,
        fields: [String: String] = [:]
    ) {
        var safeFields = fields
        safeFields["length"] = String(value.count)
        safeFields["value"] = redacted(value, diagnosticsEnabled: rawDiagnosticsEnabled)
        event(subsystem, name, fields: safeFields)
    }

    /// Keep the default error surface content-free. Cloud client error text can
    /// contain a response body, request payload fragments, or local paths.
    static func failure(
        _ subsystem: String,
        _ name: String,
        error: Error?,
        fields: [String: String] = [:]
    ) {
        var safeFields = fields
        if let error {
            safeFields["errorType"] = String(reflecting: type(of: error))
            if rawDiagnosticsEnabled {
                safeFields["debugError"] = String(describing: error)
            }
        } else {
            safeFields["errorType"] = "unknown"
        }
        event(subsystem, name, fields: safeFields)
    }

    static func redacted(_ value: String, diagnosticsEnabled: Bool) -> String {
        diagnosticsEnabled ? value : "<redacted:\(value.count)>"
    }
}
