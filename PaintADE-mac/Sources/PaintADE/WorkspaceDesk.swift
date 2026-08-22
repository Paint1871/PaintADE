import Foundation

/// First-class human surfaces over existing shared memory.
///
/// Progress, the sticky note and pin marks live in reserved `peer_memory`
/// keys. Agents can already read or write those keys through the current
/// memory tools. This file does not add MCP verbs, inbox delivery or a
/// second collaboration contract.
enum WorkspaceDesk {
    static let progressKey = "paintade.progress"
    static let stickyKey = "paintade.sticky"
    static let pinsKey = "paintade.pins"
    static let sharedScopeID = "workspace"
    static let defaultPageID = "default"
    static let maxProgressItems = 40
    static let maxProgressTextLength = 200
    static let maxStickyLength = 8_000

    static func isReservedKey(_ key: String) -> Bool {
        key == progressKey || key == stickyKey || key == pinsKey
    }

    static func pageID(projectID: String?) -> String {
        guard let projectID else { return defaultPageID }
        let trimmed = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultPageID : trimmed
    }
}

enum WorkspaceDeskPage: String, CaseIterable, Equatable {
    case team
    case memory
    case progress
    case note

    var title: String {
        switch self {
        case .team: return "Team"
        case .memory: return "Memory"
        case .progress: return "Progress"
        case .note: return "Note"
        }
    }

    var symbol: String {
        switch self {
        case .team: return "person.2"
        case .memory: return "brain"
        case .progress: return "checklist"
        case .note: return "note.text"
        }
    }
}

enum WorkspaceDeskAction: Equatable {
    case toggleProgress(String)
    case addProgress(String)
    case removeProgress(String)
    case pinMemory(String, Bool)
    case deleteMemory(String)
    case openSticky
    case sendSticky
}

struct ProgressItem: Equatable {
    var id: String
    var text: String
    var done: Bool
}

struct ProgressList: Equatable {
    var items: [ProgressItem]

    static let empty = ProgressList(items: [])

    var openItems: [ProgressItem] { items.filter { !$0.done } }
    var doneItems: [ProgressItem] { items.filter { $0.done } }
    var openCount: Int { openItems.count }
    var doneCount: Int { doneItems.count }

    @discardableResult
    mutating func add(_ rawText: String) -> ProgressItem? {
        guard items.count < WorkspaceDesk.maxProgressItems else { return nil }
        let text = ProgressList.cleanText(rawText)
        guard !text.isEmpty else { return nil }
        let item = ProgressItem(id: "prg_\(UUID().uuidString)", text: text, done: false)
        items.insert(item, at: 0)
        return item
    }

    @discardableResult
    mutating func toggle(_ id: String) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        items[index].done.toggle()
        return true
    }

    @discardableResult
    mutating func remove(_ id: String) -> Bool {
        let before = items.count
        items.removeAll { $0.id == id }
        return items.count != before
    }

    static func cleanText(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= WorkspaceDesk.maxProgressTextLength { return collapsed }
        return String(collapsed.prefix(WorkspaceDesk.maxProgressTextLength))
    }

    static func parse(_ raw: Any) -> ProgressList {
        if let dict = raw as? [String: Any] {
            if let items = dict["items"] as? [[String: Any]] {
                return ProgressList(items: items.compactMap(parseItem(_:)))
            }
            let open = stringList(dict["open"]).map {
                let text = cleanText($0)
                return ProgressItem(id: stableID("open", text), text: text, done: false)
            }.filter { !$0.text.isEmpty }
            let done = stringList(dict["done"]).map {
                let text = cleanText($0)
                return ProgressItem(id: stableID("done", text), text: text, done: true)
            }.filter { !$0.text.isEmpty }
            if !open.isEmpty || !done.isEmpty {
                return ProgressList(items: Array((open + done).prefix(WorkspaceDesk.maxProgressItems)))
            }
        }
        if let strings = raw as? [String] {
            let items = strings.compactMap { text -> ProgressItem? in
                let cleaned = cleanText(text)
                guard !cleaned.isEmpty else { return nil }
                return ProgressItem(id: stableID("open", cleaned), text: cleaned, done: false)
            }
            return ProgressList(items: Array(items.prefix(WorkspaceDesk.maxProgressItems)))
        }
        return .empty
    }

    func jsonObject() -> [String: Any] {
        [
            "items": items.map { item in
                [
                    "id": item.id,
                    "text": item.text,
                    "done": item.done,
                ] as [String: Any]
            }
        ]
    }

    private static func parseItem(_ raw: [String: Any]) -> ProgressItem? {
        let text = cleanText((raw["text"] as? String) ?? "")
        guard !text.isEmpty else { return nil }
        let id = ((raw["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ProgressItem(
            id: id.isEmpty ? stableID("item", text) : id,
            text: text,
            done: boolValue(raw["done"])
        )
    }

    private static func stringList(_ raw: Any?) -> [String] {
        if let values = raw as? [String] { return values }
        if let values = raw as? [Any] {
            return values.compactMap { $0 as? String }
        }
        return []
    }

    private static func stableID(_ prefix: String, _ text: String) -> String {
        var hash: UInt32 = 2_166_136_261
        for byte in text.utf8 {
            hash = hash &* 16_777_619
            hash ^= UInt32(byte)
        }
        return String(format: "prg_%@_%08x", prefix, hash)
    }

    private static func boolValue(_ raw: Any?) -> Bool {
        if let value = raw as? Bool { return value }
        if let value = raw as? NSNumber { return value.boolValue }
        if let value = raw as? String {
            return ["1", "true", "yes", "done"].contains(value.lowercased())
        }
        return false
    }
}

struct WorkspaceProgressDocument: Equatable {
    var pages: [String: ProgressList]

    static let empty = WorkspaceProgressDocument(pages: [:])

    func list(for pageID: String) -> ProgressList {
        pages[pageID] ?? .empty
    }

    mutating func setList(_ list: ProgressList, for pageID: String) {
        if list.items.isEmpty {
            pages.removeValue(forKey: pageID)
        } else {
            pages[pageID] = list
        }
    }

    static func decode(_ raw: String) -> WorkspaceProgressDocument {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return .empty
        }
        guard let dict = object as? [String: Any] else { return .empty }
        if let pages = dict["pages"] as? [String: Any] {
            var decoded: [String: ProgressList] = [:]
            for (key, value) in pages {
                let list = ProgressList.parse(value)
                if !list.items.isEmpty { decoded[key] = list }
            }
            return WorkspaceProgressDocument(pages: decoded)
        }
        let list = ProgressList.parse(dict)
        guard !list.items.isEmpty else { return .empty }
        return WorkspaceProgressDocument(pages: [WorkspaceDesk.defaultPageID: list])
    }

    func encode() -> String {
        let payload: [String: Any] = [
            "pages": pages.mapValues { $0.jsonObject() }
        ]
        return WorkspaceDeskJSON.encode(payload)
    }
}

struct WorkspaceStickyDocument: Equatable {
    var pages: [String: String]

    static let empty = WorkspaceStickyDocument(pages: [:])

    func text(for pageID: String) -> String {
        pages[pageID] ?? ""
    }

    mutating func setText(_ text: String, for pageID: String) {
        let trimmed = String(text.prefix(WorkspaceDesk.maxStickyLength))
        if trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pages.removeValue(forKey: pageID)
        } else {
            pages[pageID] = trimmed
        }
    }

    static func decode(_ raw: String) -> WorkspaceStickyDocument {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        if let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) {
            if let dict = object as? [String: Any] {
                if let pages = dict["pages"] as? [String: Any] {
                    var decoded: [String: String] = [:]
                    for (key, value) in pages {
                        if let text = value as? String, !text.isEmpty {
                            decoded[key] = String(text.prefix(WorkspaceDesk.maxStickyLength))
                        }
                    }
                    return WorkspaceStickyDocument(pages: decoded)
                }
                if let text = dict["text"] as? String, !text.isEmpty {
                    return WorkspaceStickyDocument(pages: [
                        WorkspaceDesk.defaultPageID: String(text.prefix(WorkspaceDesk.maxStickyLength))
                    ])
                }
            }
            if let text = object as? String, !text.isEmpty {
                return WorkspaceStickyDocument(pages: [
                    WorkspaceDesk.defaultPageID: String(text.prefix(WorkspaceDesk.maxStickyLength))
                ])
            }
        }
        return WorkspaceStickyDocument(pages: [
            WorkspaceDesk.defaultPageID: String(trimmed.prefix(WorkspaceDesk.maxStickyLength))
        ])
    }

    func encode() -> String {
        WorkspaceDeskJSON.encode(["pages": pages])
    }
}

struct WorkspacePinDocument: Equatable {
    var ids: [String]

    static let empty = WorkspacePinDocument(ids: [])

    func contains(_ id: String) -> Bool { ids.contains(id) }

    mutating func setPinned(_ id: String, pinned: Bool) {
        if pinned {
            if !ids.contains(id) { ids.insert(id, at: 0) }
        } else {
            ids.removeAll { $0 == id }
        }
    }

    static func decode(_ raw: String) -> WorkspacePinDocument {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return .empty
        }
        if let ids = object as? [String] {
            return WorkspacePinDocument(ids: uniqueIDs(ids))
        }
        if let dict = object as? [String: Any] {
            if let ids = dict["ids"] as? [String] {
                return WorkspacePinDocument(ids: uniqueIDs(ids))
            }
        }
        return .empty
    }

    func encode() -> String {
        WorkspaceDeskJSON.encode(["ids": ids])
    }

    private static func uniqueIDs(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { id in
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return false }
            return true
        }
    }
}

struct WorkspaceDeskSnapshot: Equatable {
    var pageID: String
    var projectName: String
    var progress: ProgressList
    var memory: [PeerMemoryEntry]
    var memoryUnavailable: Bool
    var pinnedIDs: [String]
    var stickyPreview: String
    var focusedAgentName: String?

    static let empty = WorkspaceDeskSnapshot(
        pageID: WorkspaceDesk.defaultPageID,
        projectName: "Default page",
        progress: .empty,
        memory: [],
        memoryUnavailable: false,
        pinnedIDs: [],
        stickyPreview: "",
        focusedAgentName: nil
    )

    var visibleMemoryCount: Int { memory.count }
}

enum WorkspaceDeskJSON {
    static func encode(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}
