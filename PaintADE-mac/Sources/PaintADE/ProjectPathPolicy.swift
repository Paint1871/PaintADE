import Foundation

/// Errors exposed by the project-folder boundary. The messages are deliberately
/// content-free: a rejected name is reported to the user, but is never copied
/// into logs or audit records.
enum ProjectPathError: Error, Equatable {
    case emptyName
    case invalidName
    case baseUnavailable
    case outsideBase
    case tooManyConflicts
    case createFailed

    var feedbackMessage: String {
        switch self {
        case .emptyName:
            return "Bitte gib einen Projektnamen ein."
        case .invalidName:
            return "Der Projektname enthält ungültige Zeichen oder Pfadsegmente."
        case .baseUnavailable, .outsideBase:
            return "Der Projektordner liegt nicht sicher im PaintADE-Projektverzeichnis."
        case .tooManyConflicts:
            return "Für diesen Projektnamen konnten keine freien Ordner gefunden werden."
        case .createFailed:
            return "Der Projektordner konnte nicht angelegt werden."
        }
    }

    var auditDetail: String {
        switch self {
        case .emptyName: return "empty-name"
        case .invalidName: return "invalid-name"
        case .baseUnavailable: return "base-unavailable"
        case .outsideBase: return "outside-base"
        case .tooManyConflicts: return "conflict-limit"
        case .createFailed: return "create-failed"
        }
    }
}

/// Pure, testable boundary for user-created project folders.
///
/// A project name is a single directory component. The caller still performs
/// the final post-create resolution check, because an existing symlink or a
/// concurrent filesystem change must never turn a project into an outside path.
enum ProjectPathPolicy {
    static let maxFolderNameLength = 120
    static let maxConflictAttempts = 10_000

    static func normalizedFolderName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
        guard !trimmed.isEmpty else { throw ProjectPathError.emptyName }
        guard trimmed.count <= maxFolderNameLength else { throw ProjectPathError.invalidName }

        // ':' was already normalized by the original UI and is not a useful
        // directory-name character on macOS. Keep that compatibility while
        // rejecting actual path separators instead of silently rewriting them.
        let normalized = trimmed.replacingOccurrences(of: ":", with: "-")
        guard !normalized.isEmpty else { throw ProjectPathError.emptyName }
        guard normalized != ".",
              normalized != "..",
              !normalized.allSatisfy({ $0 == "." }),
              !normalized.contains("/"),
              !normalized.contains("\\"),
              !normalized.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ProjectPathError.invalidName
        }
        return normalized
    }

    static func resolvedDirectoryURL(_ url: URL, fileManager: FileManager = .default) -> URL? {
        let standardized = url.standardizedFileURL
        // The configured project root is a trust boundary. Do not follow a
        // symlink at its final component and then silently write into the
        // symlink target.
        guard !isSymbolicLink(standardized, fileManager: fileManager) else {
            return nil
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: standardized.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return nil
        }
        return standardized.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Returns a candidate URL only when both its lexical and real paths are
    /// strict descendants of the resolved base directory.
    static func candidateURL(
        forFolderName rawName: String,
        in baseURL: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        let name = try normalizedFolderName(rawName)
        guard let resolvedBase = resolvedDirectoryURL(baseURL, fileManager: fileManager) else {
            throw ProjectPathError.baseUnavailable
        }

        let lexicalCandidate = resolvedBase
            .appendingPathComponent(name, isDirectory: true)
            .standardizedFileURL
        guard isStrictDescendant(lexicalCandidate, of: resolvedBase) else {
            throw ProjectPathError.outsideBase
        }
        guard !isSymbolicLink(lexicalCandidate, fileManager: fileManager) else {
            throw ProjectPathError.outsideBase
        }

        // For an existing path this resolves symlinks all the way through the
        // candidate. For a new path Foundation still resolves the existing
        // parent components, which is enough to reject a symlinked child.
        let resolvedCandidate = lexicalCandidate
            .resolvingSymlinksInPath()
            .standardizedFileURL
        guard isStrictDescendant(resolvedCandidate, of: resolvedBase) else {
            throw ProjectPathError.outsideBase
        }
        return lexicalCandidate
    }

    static func isSymbolicLink(_ url: URL, fileManager: FileManager = .default) -> Bool {
        (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    static func isStrictDescendant(_ candidate: URL, of base: URL) -> Bool {
        let baseComponents = base.standardizedFileURL.pathComponents
        let candidateComponents = candidate.standardizedFileURL.pathComponents
        guard candidateComponents.count > baseComponents.count else { return false }
        return Array(candidateComponents.prefix(baseComponents.count)) == baseComponents
    }
}
