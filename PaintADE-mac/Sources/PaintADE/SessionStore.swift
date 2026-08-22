import Foundation
import SQLite3

/// A window's persisted state, decoupled from the UI controller.
struct StoredWindow {
    var providerID: String
    var name: String
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    /// The folder the window's shell runs in (nil = home). The restore source
    /// of truth — survives project switches mid-session.
    var workspace: String?
    /// Canonical Canvas frame. Nil denotes a legacy screen-space record that
    /// is converted exactly once by WindowManager on its first restore.
    var worldX: Double? = nil
    var worldY: Double? = nil
    var worldWidth: Double? = nil
    var worldHeight: Double? = nil
    /// Stable agent id (UUID). Nil only for legacy rows, which are assigned
    /// a fresh id on first restore and rewritten by the next save.
    var id: String? = nil
}

/// Persisted research card. Browser state intentionally stores only the page
/// URL/title and geometry — never cookies, form entries, or page contents.
struct StoredBrowser {
    var id: String
    var url: String
    var title: String
    /// The agent that explicitly opened this research card, if any. This is
    /// attribution only; no terminal output, cookies, or page contents are
    /// persisted.
    var sourceName: String?
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var worldX: Double? = nil
    var worldY: Double? = nil
    var worldWidth: Double? = nil
    var worldHeight: Double? = nil
}

/// A project: a real folder on disk + a name. User-opened windows carry this
/// folder as their page identity and are restored when the project is active.
struct Project {
    let id: String
    var name: String
    var path: String
}

enum SessionStoreError: Error, Equatable {
    case unavailable
    case migration
    case transaction
    case query
}

/// SQLite-backed persistence for the desktop layout (which agent windows are open
/// and where they are). Uses the system SQLite (no extra dependency).
final class SessionStore {
    private static let currentSchemaVersion: Int32 = 12
    private var db: OpaquePointer?
    private let databaseURL: URL
    private let busyTimeoutMilliseconds: Int32 = 2_000
    private(set) var initializationError: SessionStoreError?

    var isOperational: Bool { db != nil && initializationError == nil }

    // SQLite makes a copy of bound text with this destructor, so temporary
    // NSString buffers do not need to outlive the bind call.
    private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(databaseURL: URL? = nil) {
        self.databaseURL = databaseURL ?? SessionStore.defaultURL()
        openDatabase()
        if db != nil, !migrate() {
            if let db { sqlite3_close(db) }
            db = nil
        }
    }

    private static func defaultURL() -> URL {
        let dir = PaintADEPaths.root
        // Owner-only: layout, peer state and the bridge token live under here.
        BridgeFilePermissions.ensureRestrictedDirectory(dir)
        return dir.appendingPathComponent("sessions.db")
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    private func openDatabase() {
        let path = databaseURL.path
        // Refuse a symlinked database path and force the SQLite file itself to
        // owner-only permissions. The app-support directory is already 0700,
        // but the file must remain safe if a test/import path is elsewhere.
        var pathInfo = stat()
        if lstat(path, &pathInfo) == 0,
           (pathInfo.st_mode & S_IFMT) != S_IFREG {
            log("refusing non-regular database path")
            initializationError = .unavailable
            db = nil
            return
        }
        var opened: OpaquePointer?
        guard sqlite3_open(path, &opened) == SQLITE_OK, let opened else {
            log("could not open database at \(path)")
            if let opened { sqlite3_close(opened) }
            initializationError = .unavailable
            db = nil
            return
        }
        db = opened
        guard sqlite3_busy_timeout(opened, busyTimeoutMilliseconds) == SQLITE_OK else {
            log("could not configure database busy timeout")
            sqlite3_close(opened)
            db = nil
            initializationError = .unavailable
            return
        }
        guard chmod(path, mode_t(BridgeFilePermissions.fileMode)) == 0,
              BridgeFilePermissions.mode(of: databaseURL) == BridgeFilePermissions.fileMode else {
            log("could not restrict database file to 0600")
            sqlite3_close(opened)
            db = nil
            initializationError = .unavailable
            return
        }
    }

    /// Schema setup + non-destructive layout/peer migration. Existing files
    /// may still contain retired tables, but the active model never creates,
    /// reads, or writes the removed Claim/Heavy-Run stack.
    private func migrate() -> Bool {
        guard db != nil else {
            initializationError = .unavailable
            return false
        }
        // Read the version before touching the schema. An unsupported future
        // database must remain byte-for-byte untouched so a newer build can
        // still open it after this process exits.
        var version: Int32 = 0
        var versionStatement: OpaquePointer?
        guard let db,
              sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &versionStatement, nil) == SQLITE_OK,
              sqlite3_step(versionStatement) == SQLITE_ROW else {
            sqlite3_finalize(versionStatement)
            log("could not read database schema version")
            return failMigration()
        }
        version = sqlite3_column_int(versionStatement, 0)
        sqlite3_finalize(versionStatement)
        guard version <= Self.currentSchemaVersion else {
            log("unsupported database schema version \(version)")
            return failMigration()
        }
        // A database that already claims the current schema must never be
        // "repaired" by the CREATE TABLE IF NOT EXISTS statements below.
        // Recreating a missing active table would turn corruption into a
        // plausible empty workspace and silently discard the user's view.
        // Validate the complete active shape before opening a migration
        // transaction so a malformed current-version file remains untouched.
        if version == Self.currentSchemaVersion {
            guard validateCurrentSchema() else {
                log("current database schema is missing an active table or column")
                return failMigration()
            }
            _ = pruneExpiredData()
            return true
        }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin schema migration transaction")
            return failMigration()
        }
        var migrationCommitted = false
        defer {
            if !migrationCommitted {
                sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
            }
        }
        guard execute("""
            CREATE TABLE IF NOT EXISTS windows (
                sort_order INTEGER PRIMARY KEY,
                provider   TEXT NOT NULL,
                name       TEXT NOT NULL,
                x          REAL NOT NULL,
                y          REAL NOT NULL,
                width      REAL NOT NULL,
                height     REAL NOT NULL,
                workspace  TEXT,
                world_x    REAL,
                world_y    REAL,
                world_width REAL,
                world_height REAL,
                id         TEXT
            );
            """, operation: "create windows") else { return failMigration() }
        guard execute("""
            CREATE TABLE IF NOT EXISTS projects (
                id         TEXT PRIMARY KEY,
                name       TEXT NOT NULL,
                path       TEXT NOT NULL UNIQUE,
                sort_order INTEGER NOT NULL
            );
            """, operation: "create projects") else { return failMigration() }
        guard execute("""
            CREATE TABLE IF NOT EXISTS meta (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """, operation: "create metadata") else { return failMigration() }
        guard execute("""
            CREATE TABLE IF NOT EXISTS browser_cards (
                id         TEXT PRIMARY KEY,
                url        TEXT NOT NULL,
                title      TEXT NOT NULL,
                source_name TEXT,
                x          REAL NOT NULL,
                y          REAL NOT NULL,
                width      REAL NOT NULL,
                height     REAL NOT NULL,
                world_x    REAL,
                world_y    REAL,
                world_width REAL,
                world_height REAL,
                sort_order INTEGER NOT NULL
            );
            """, operation: "create browser cards") else { return failMigration() }

        if version == 0 {
            // Gate the version bump on ALTER success: a failed ALTER leaves
            // user_version at 0 so the next launch retries, instead of
            // permanently killing layout persistence.
            var ok = true
            if !columnExists("windows", "workspace") {
                if sqlite3_exec(db, "ALTER TABLE windows ADD COLUMN workspace TEXT;", nil, nil, nil) != SQLITE_OK {
                    ok = false
                    log("could not add workspace column — will retry on next launch")
                }
            }
            if ok {
                guard execute("PRAGMA user_version = 1;", operation: "set schema version 1") else { return failMigration() }
                version = 1
            }
            if !ok { return failMigration() }
        }
        // Browser cards are a fresh table, so this migration is naturally
        // idempotent and cannot alter or discard the agent-session rows.
        if version < 2 {
            guard execute("PRAGMA user_version = 2;", operation: "set schema version 2") else { return failMigration() }
            version = 2
        }
        // Attribution was added after the initial browser-card schema. It is
        // optional and migration-safe, so existing research cards remain
        // untouched on upgrade.
        if version < 3 {
            var ok = true
            if !columnExists("browser_cards", "source_name"),
               sqlite3_exec(db, "ALTER TABLE browser_cards ADD COLUMN source_name TEXT;", nil, nil, nil) != SQLITE_OK {
                ok = false
                log("could not add browser source column — will retry on next launch")
            }
            if ok {
                guard execute("PRAGMA user_version = 3;", operation: "set schema version 3") else { return failMigration() }
                version = 3
            } else {
                return failMigration()
            }
        }
        // Version 4 separates persistent Canvas world coordinates from the
        // native frame currently projected onto a particular display. Keeping
        // these nullable makes the migration lossless: legacy x/y records
        // are still restored, then WindowManager writes their world frame on
        // the next normal save.
        if version < 4 {
            var ok = true
            for (table, columns) in [
                ("windows", ["world_x", "world_y", "world_width", "world_height"]),
                ("browser_cards", ["world_x", "world_y", "world_width", "world_height"]),
            ] {
                for column in columns where !columnExists(table, column) {
                    if sqlite3_exec(db, "ALTER TABLE \(table) ADD COLUMN \(column) REAL;", nil, nil, nil) != SQLITE_OK {
                        ok = false
                        log("could not add \(table).\(column) — will retry on next launch")
                        break
                    }
                }
                if !ok { break }
            }
            if ok {
                guard execute("PRAGMA user_version = 4;", operation: "set schema version 4") else { return failMigration() }
                version = 4
            } else {
                return failMigration()
            }
        }

        if version < 5 {
            // Stable window ids are still part of the active layout model.
            // Keep this migration for older installs; retired task/run
            // columns are intentionally not recreated.
            let ok = columnExists("windows", "id") ||
                sqlite3_exec(db, "ALTER TABLE windows ADD COLUMN id TEXT;", nil, nil, nil) == SQLITE_OK
            if ok {
                guard execute("PRAGMA user_version = 5;", operation: "set schema version 5") else { return failMigration() }
                version = 5
            } else {
                log("could not add windows.id — will retry on next launch")
                return failMigration()
            }
        }


        if version < 11 {
            // Peer collaboration is separate from the legacy board. Messages
            // are durable, directly addressed, and have their own lifecycle;
            // no lead/collect relation is encoded here.
            var ok = execute("""
                CREATE TABLE IF NOT EXISTS peer_messages (
                    id TEXT PRIMARY KEY,
                    sender_agent_id TEXT,
                    sender_name TEXT NOT NULL,
                    target_agent_id TEXT NOT NULL,
                    target_name TEXT NOT NULL,
                    body TEXT NOT NULL,
                    conversation_id TEXT,
                    reply_to_id TEXT,
                    status TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    delivered_at REAL,
                    inbox_read_at REAL,
                    completed_at REAL,
                    error TEXT
                );
                """, operation: "create peer messages")
            ok = ok && execute("""
                CREATE INDEX IF NOT EXISTS idx_peer_messages_target_status_created
                ON peer_messages(target_agent_id, status, created_at);
                """, operation: "create peer message target index")
            ok = ok && execute("""
                CREATE INDEX IF NOT EXISTS idx_peer_messages_sender_created
                ON peer_messages(sender_agent_id, created_at);
                """, operation: "create peer message sender index")
            ok = ok && execute("""
                CREATE TABLE IF NOT EXISTS peer_memory (
                    id TEXT PRIMARY KEY,
                    scope TEXT NOT NULL,
                    scope_id TEXT NOT NULL,
                    memory_key TEXT NOT NULL,
                    value TEXT NOT NULL,
                    author_agent_id TEXT,
                    author_name TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    UNIQUE(scope, scope_id, memory_key)
                );
                """, operation: "create peer memory")
            ok = ok && execute("""
                CREATE INDEX IF NOT EXISTS idx_peer_memory_scope_updated
                ON peer_memory(scope, scope_id, updated_at);
                """, operation: "create peer memory index")
            if ok {
                guard execute("PRAGMA user_version = 11;", operation: "set schema version 11") else { return failMigration() }
                version = 11
            } else {
                log("could not create peer collaboration tables — will retry on next launch")
                return failMigration()
            }
        }

        if version < 12 {
            // A wake-up reaching the provider is not the same as the agent
            // reading its mailbox. Keep that distinction durable so messages
            // delivered by older builds remain recoverable after the inbox
            // switches to unread-only pulls.
            let ok = columnExists("peer_messages", "inbox_read_at") ||
                sqlite3_exec(db, "ALTER TABLE peer_messages ADD COLUMN inbox_read_at REAL;", nil, nil, nil) == SQLITE_OK
            if ok {
                guard execute("PRAGMA user_version = 12;", operation: "set schema version 12") else { return failMigration() }
                version = 12
            } else {
                log("could not add peer_messages.inbox_read_at — will retry on next launch")
                return failMigration()
            }
        }
        guard sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not commit schema migration transaction")
            return failMigration()
        }
        migrationCommitted = true
        _ = pruneExpiredData()
        return true
    }

    @discardableResult
    private func execute(_ sql: String, operation: String) -> Bool {
        guard let db else { return false }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            log("database operation failed: \(operation)")
            return false
        }
        return true
    }

    private func failMigration() -> Bool {
        initializationError = .migration
        return false
    }

    /// Verifies the shape of a database that already advertises the current
    /// schema version. This intentionally checks only the active tables: old
    /// compatibility tables may remain untouched, while missing active
    /// structures must fail closed instead of being recreated as empty data.
    private func validateCurrentSchema() -> Bool {
        let required: [(table: String, columns: Set<String>)] = [
            (
                "windows",
                [
                    "sort_order", "provider", "name", "x", "y", "width", "height",
                    "workspace", "world_x", "world_y", "world_width", "world_height", "id",
                ]
            ),
            ("projects", ["id", "name", "path", "sort_order"]),
            ("meta", ["key", "value"]),
            (
                "browser_cards",
                [
                    "id", "url", "title", "source_name", "x", "y", "width", "height",
                    "world_x", "world_y", "world_width", "world_height", "sort_order",
                ]
            ),
            (
                "peer_messages",
                [
                    "id", "sender_agent_id", "sender_name", "target_agent_id", "target_name",
                    "body", "conversation_id", "reply_to_id", "status", "created_at",
                    "delivered_at", "inbox_read_at", "completed_at", "error",
                ]
            ),
            (
                "peer_memory",
                [
                    "id", "scope", "scope_id", "memory_key", "value", "author_agent_id",
                    "author_name", "created_at", "updated_at",
                ]
            ),
        ]

        for entry in required {
            guard tableExists(entry.table),
                  let columns = tableColumns(entry.table),
                  columns.isSuperset(of: entry.columns) else {
                return false
            }
        }
        return true
    }

    private func tableExists(_ table: String) -> Bool {
        guard let db else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT type FROM sqlite_master WHERE name = ? LIMIT 1;",
            -1,
            &statement,
            nil
        ) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (table as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let type = sqlite3_column_text(statement, 0) else {
            return false
        }
        return String(cString: type) == "table"
    }

    private func tableColumns(_ table: String) -> Set<String>? {
        guard let db else { return nil }
        let quotedTable = table.replacingOccurrences(of: "\"", with: "\"\"")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "PRAGMA table_info(\"\(quotedTable)\");",
            -1,
            &statement,
            nil
        ) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        var columns = Set<String>()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let name = sqlite3_column_text(statement, 1) else { return nil }
                columns.insert(String(cString: name))
            case SQLITE_DONE:
                return columns
            default:
                return nil
            }
        }
    }

    /// Remove only data that is explicitly past the documented retention
    /// boundary. Active/non-terminal peer messages are never pruned.
    @discardableResult
    func pruneExpiredData(now: Date = Date()) -> PaintADERetentionReport {
        guard isOperational, let db else {
            return PaintADERetentionReport(peerMessagesDeleted: 0, memoryEntriesDeleted: 0)
        }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin retention transaction")
            return PaintADERetentionReport(peerMessagesDeleted: 0, memoryEntriesDeleted: 0)
        }

        let messageCutoff = now.timeIntervalSince1970 - PaintADEStorageRetention.terminalPeerMessageMaxAge
        let memoryCutoff = now.timeIntervalSince1970 - PaintADEStorageRetention.memoryMaxAge
        var deletedMessages = 0
        var deletedMemory = 0
        var ok = true

        var statement: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "DELETE FROM peer_messages WHERE created_at < ? AND status IN ('complete', 'failed');",
            -1,
            &statement,
            nil
        ) == SQLITE_OK {
            sqlite3_bind_double(statement, 1, messageCutoff)
            ok = sqlite3_step(statement) == SQLITE_DONE
            if ok { deletedMessages = Int(sqlite3_changes(db)) }
        } else {
            ok = false
        }
        sqlite3_finalize(statement)
        statement = nil

        if ok, sqlite3_prepare_v2(
            db,
            "DELETE FROM peer_memory WHERE updated_at < ?;",
            -1,
            &statement,
            nil
        ) == SQLITE_OK {
            sqlite3_bind_double(statement, 1, memoryCutoff)
            ok = sqlite3_step(statement) == SQLITE_DONE
            if ok { deletedMemory = Int(sqlite3_changes(db)) }
        } else if ok {
            ok = false
        }
        sqlite3_finalize(statement)

        if ok, sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) == SQLITE_OK {
            if deletedMessages > 0 || deletedMemory > 0 {
                PaintADELog.event("Store", "retention cleanup", fields: [
                    "peerMessagesDeleted": String(deletedMessages),
                    "memoryEntriesDeleted": String(deletedMemory),
                ])
            }
            return PaintADERetentionReport(peerMessagesDeleted: deletedMessages, memoryEntriesDeleted: deletedMemory)
        }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log("retention cleanup failed — rolled back")
        return PaintADERetentionReport(peerMessagesDeleted: 0, memoryEntriesDeleted: 0)
    }

    private func columnExists(_ table: String, _ column: String) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        var exists = false
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let name = sqlite3_column_text(stmt, 1), String(cString: name) == column {
                    exists = true
                    break
                }
            }
        }
        sqlite3_finalize(stmt)
        return exists
    }

    private func optionalDouble(_ statement: OpaquePointer?, index: Int32) -> Double? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index)
    }

    private func bindOptionalDouble(_ statement: OpaquePointer?, index: Int32, value: Double?) {
        if let value {
            sqlite3_bind_double(statement, index, value)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func bindOptionalText(_ statement: OpaquePointer?, index: Int32, value: String?) {
        if let value {
            sqlite3_bind_text(statement, index, (value as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func optionalText(_ statement: OpaquePointer?, index: Int32) -> String? {
        sqlite3_column_type(statement, index) == SQLITE_NULL
            ? nil
            : sqlite3_column_text(statement, index).map { String(cString: $0) }
    }

    func loadWindows() -> [StoredWindow] {
        guard isOperational, let db else { return [] }
        var result: [StoredWindow] = []
        var stmt: OpaquePointer?
        let sql = "SELECT provider, name, x, y, width, height, workspace, world_x, world_y, world_width, world_height, id FROM windows ORDER BY sort_order;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while true {
                let step = sqlite3_step(stmt)
                guard step == SQLITE_ROW || step == SQLITE_DONE else {
                    sqlite3_finalize(stmt)
                    markQueryFailure("could not step windows load")
                    return []
                }
                if step == SQLITE_DONE { break }
                guard let providerText = sqlite3_column_text(stmt, 0),
                      let nameText = sqlite3_column_text(stmt, 1) else {
                    sqlite3_finalize(stmt)
                    markQueryFailure("malformed windows row")
                    return []
                }
                let workspace: String? = sqlite3_column_type(stmt, 6) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_text(stmt, 6).map { String(cString: $0) }
                let id: String? = sqlite3_column_type(stmt, 11) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_text(stmt, 11).map { String(cString: $0) }
                result.append(
                    StoredWindow(
                        providerID: String(cString: providerText),
                        name: String(cString: nameText),
                        x: sqlite3_column_double(stmt, 2),
                        y: sqlite3_column_double(stmt, 3),
                        width: sqlite3_column_double(stmt, 4),
                        height: sqlite3_column_double(stmt, 5),
                        workspace: workspace,
                        worldX: optionalDouble(stmt, index: 7),
                        worldY: optionalDouble(stmt, index: 8),
                        worldWidth: optionalDouble(stmt, index: 9),
                        worldHeight: optionalDouble(stmt, index: 10),
                        id: id
                    )
                )
            }
        } else {
            markQueryFailure("could not prepare windows load")
        }
        sqlite3_finalize(stmt)
        return result
    }

    @discardableResult
    func saveWindows(_ windows: [StoredWindow]) -> Bool {
        guard isOperational, let db else { return false }
        guard beginTransaction(db, operation: "save layout") else { return false }
        return finishTransaction(db, ok: replaceWindows(windows, db: db), failureMessage: "save failed — rolled back, previous layout preserved")
    }

    // MARK: Browser research cards

    func loadBrowsers() -> [StoredBrowser] {
        guard isOperational, let db else { return [] }
        var result: [StoredBrowser] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, url, title, source_name, x, y, width, height, world_x, world_y, world_width, world_height FROM browser_cards ORDER BY sort_order;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while true {
                let step = sqlite3_step(stmt)
                guard step == SQLITE_ROW || step == SQLITE_DONE else {
                    sqlite3_finalize(stmt)
                    markQueryFailure("could not step browser-card load")
                    return []
                }
                if step == SQLITE_DONE { break }
                guard let id = sqlite3_column_text(stmt, 0),
                      let url = sqlite3_column_text(stmt, 1),
                      let title = sqlite3_column_text(stmt, 2) else {
                    sqlite3_finalize(stmt)
                    markQueryFailure("malformed browser-card row")
                    return []
                }
                result.append(StoredBrowser(
                    id: String(cString: id),
                    url: String(cString: url),
                    title: String(cString: title),
                    sourceName: sqlite3_column_type(stmt, 3) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_text(stmt, 3).map { String(cString: $0) },
                    x: sqlite3_column_double(stmt, 4),
                    y: sqlite3_column_double(stmt, 5),
                    width: sqlite3_column_double(stmt, 6),
                    height: sqlite3_column_double(stmt, 7),
                    worldX: optionalDouble(stmt, index: 8),
                    worldY: optionalDouble(stmt, index: 9),
                    worldWidth: optionalDouble(stmt, index: 10),
                    worldHeight: optionalDouble(stmt, index: 11)
                ))
            }
        } else {
            markQueryFailure("could not prepare browser-card load")
        }
        sqlite3_finalize(stmt)
        return result
    }

    @discardableResult
    func saveBrowsers(_ browsers: [StoredBrowser]) -> Bool {
        guard isOperational, let db else { return false }
        guard beginTransaction(db, operation: "browser-card save") else { return false }
        return finishTransaction(db, ok: replaceBrowsers(browsers, db: db), failureMessage: "browser-card save failed — rolled back")
    }

    /// Persists the complete canvas snapshot in one SQLite transaction. The
    /// agent and browser tables must never describe different generations of
    /// the visible workspace after a partial save or crash.
    @discardableResult
    func saveLayout(windows: [StoredWindow], browsers: [StoredBrowser]) -> Bool {
        guard isOperational, let db else { return false }
        guard beginTransaction(db, operation: "combined layout save") else { return false }
        let ok = replaceWindows(windows, db: db) && replaceBrowsers(browsers, db: db)
        return finishTransaction(db, ok: ok, failureMessage: "combined layout save failed — rolled back")
    }

    private func beginTransaction(_ db: OpaquePointer, operation: String) -> Bool {
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin \(operation) transaction")
            return false
        }
        return true
    }

    private func finishTransaction(_ db: OpaquePointer, ok: Bool, failureMessage: String) -> Bool {
        if ok, sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) == SQLITE_OK {
            return true
        }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log(failureMessage)
        return false
    }

    private func replaceWindows(_ windows: [StoredWindow], db: OpaquePointer) -> Bool {
        var ok = sqlite3_exec(db, "DELETE FROM windows;", nil, nil, nil) == SQLITE_OK
        var stmt: OpaquePointer?
        let sql = "INSERT INTO windows (sort_order, provider, name, x, y, width, height, workspace, world_x, world_y, world_width, world_height, id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
        if ok, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for (i, w) in windows.enumerated() {
                sqlite3_reset(stmt)
                sqlite3_bind_int(stmt, 1, Int32(i))
                sqlite3_bind_text(stmt, 2, (w.providerID as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, (w.name as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 4, w.x)
                sqlite3_bind_double(stmt, 5, w.y)
                sqlite3_bind_double(stmt, 6, w.width)
                sqlite3_bind_double(stmt, 7, w.height)
                bindOptionalText(stmt, index: 8, value: w.workspace)
                bindOptionalDouble(stmt, index: 9, value: w.worldX)
                bindOptionalDouble(stmt, index: 10, value: w.worldY)
                bindOptionalDouble(stmt, index: 11, value: w.worldWidth)
                bindOptionalDouble(stmt, index: 12, value: w.worldHeight)
                bindOptionalText(stmt, index: 13, value: w.id)
                if sqlite3_step(stmt) != SQLITE_DONE {
                    ok = false
                    break
                }
            }
        } else {
            ok = false
        }
        sqlite3_finalize(stmt)
        return ok
    }

    private func replaceBrowsers(_ browsers: [StoredBrowser], db: OpaquePointer) -> Bool {
        var ok = sqlite3_exec(db, "DELETE FROM browser_cards;", nil, nil, nil) == SQLITE_OK
        var stmt: OpaquePointer?
        let sql = "INSERT INTO browser_cards (id, url, title, source_name, x, y, width, height, world_x, world_y, world_width, world_height, sort_order) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
        if ok, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for (index, browser) in browsers.enumerated() {
                sqlite3_reset(stmt)
                sqlite3_bind_text(stmt, 1, (browser.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, (browser.url as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, (browser.title as NSString).utf8String, -1, SQLITE_TRANSIENT)
                bindOptionalText(stmt, index: 4, value: browser.sourceName)
                sqlite3_bind_double(stmt, 5, browser.x)
                sqlite3_bind_double(stmt, 6, browser.y)
                sqlite3_bind_double(stmt, 7, browser.width)
                sqlite3_bind_double(stmt, 8, browser.height)
                bindOptionalDouble(stmt, index: 9, value: browser.worldX)
                bindOptionalDouble(stmt, index: 10, value: browser.worldY)
                bindOptionalDouble(stmt, index: 11, value: browser.worldWidth)
                bindOptionalDouble(stmt, index: 12, value: browser.worldHeight)
                sqlite3_bind_int(stmt, 13, Int32(index))
                if sqlite3_step(stmt) != SQLITE_DONE {
                    ok = false
                    break
                }
            }
        } else {
            ok = false
        }
        sqlite3_finalize(stmt)
        return ok
    }

    // MARK: Peer collaboration

    @discardableResult
    func savePeerMessage(_ message: PeerMessage) -> Bool {
        guard isOperational, let db else { return false }
        var stmt: OpaquePointer?
        let sql = """
            INSERT INTO peer_messages
                (id, sender_agent_id, sender_name, target_agent_id, target_name,
                 body, conversation_id, reply_to_id, status, created_at,
                 delivered_at, inbox_read_at, completed_at, error)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO NOTHING;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log("could not prepare peer-message save")
            return false
        }
        bindOptionalText(stmt, index: 1, value: message.id)
        bindOptionalText(stmt, index: 2, value: message.senderAgentID)
        bindOptionalText(stmt, index: 3, value: message.senderName)
        bindOptionalText(stmt, index: 4, value: message.targetAgentID)
        bindOptionalText(stmt, index: 5, value: message.targetName)
        bindOptionalText(stmt, index: 6, value: message.body)
        bindOptionalText(stmt, index: 7, value: message.conversationID)
        bindOptionalText(stmt, index: 8, value: message.replyToID)
        bindOptionalText(stmt, index: 9, value: message.status.rawValue)
        sqlite3_bind_double(stmt, 10, message.createdAt.timeIntervalSince1970)
        bindOptionalDouble(stmt, index: 11, value: message.deliveredAt?.timeIntervalSince1970)
        bindOptionalDouble(stmt, index: 12, value: message.inboxReadAt?.timeIntervalSince1970)
        bindOptionalDouble(stmt, index: 13, value: message.completedAt?.timeIntervalSince1970)
        bindOptionalText(stmt, index: 14, value: message.error)
        let result = sqlite3_step(stmt)
        let changes = sqlite3_changes(db)
        sqlite3_finalize(stmt)
        guard result == SQLITE_DONE else {
            log("could not save peer message \(message.id)")
            return false
        }
        // A retry with the same id is idempotent only when it describes the
        // same durable message. Never overwrite a completed message with a
        // later INSERT that happens to reuse its id.
        return changes > 0 || loadPeerMessage(id: message.id) == message
    }

    func loadPeerMessage(id: String) -> PeerMessage? {
        guard isOperational, let db else { return nil }
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, sender_agent_id, sender_name, target_agent_id, target_name,
                   body, conversation_id, reply_to_id, status, created_at,
                   delivered_at, inbox_read_at, completed_at, error
            FROM peer_messages WHERE id = ? LIMIT 1;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            markQueryFailure("could not prepare peer-message load")
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, index: 1, value: id)
        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW else {
            if step != SQLITE_DONE { markQueryFailure("could not step peer-message load") }
            return nil
        }
        guard let message = decodePeerMessage(stmt) else {
            markQueryFailure("malformed peer-message row")
            return nil
        }
        return message
    }

    func loadPeerMessages(
        targetAgentID: String? = nil,
        senderAgentID: String? = nil,
        status: PeerMessageStatus? = nil,
        targetAgentIDs: Set<String>? = nil,
        limit: Int = PeerMessaging.defaultInboxLimit,
        unreadOnly: Bool = false,
        nonTerminalOnly: Bool = false,
        newestFirst: Bool = false
    ) -> [PeerMessage] {
        do {
            return try loadPeerMessagesThrowing(
                targetAgentID: targetAgentID,
                senderAgentID: senderAgentID,
                status: status,
                targetAgentIDs: targetAgentIDs,
                limit: limit,
                unreadOnly: unreadOnly,
                nonTerminalOnly: nonTerminalOnly,
                newestFirst: newestFirst
            )
        } catch {
            if let storeError = error as? SessionStoreError, storeError == .query {
                markQueryFailure("could not load peer messages")
            }
            return []
        }
    }

    /// Safety-critical callers must distinguish an empty inbox from an
    /// unavailable/corrupt store. The legacy array facade remains for
    /// non-critical UI caches, while peer delivery and voice use this path.
    func loadPeerMessagesOrThrow(
        targetAgentID: String? = nil,
        senderAgentID: String? = nil,
        status: PeerMessageStatus? = nil,
        targetAgentIDs: Set<String>? = nil,
        limit: Int = PeerMessaging.defaultInboxLimit,
        unreadOnly: Bool = false,
        nonTerminalOnly: Bool = false,
        newestFirst: Bool = false
    ) throws -> [PeerMessage] {
        try loadPeerMessagesThrowing(
            targetAgentID: targetAgentID,
            senderAgentID: senderAgentID,
            status: status,
            targetAgentIDs: targetAgentIDs,
            limit: limit,
            unreadOnly: unreadOnly,
            nonTerminalOnly: nonTerminalOnly,
            newestFirst: newestFirst
        )
    }

    private func loadPeerMessagesThrowing(
        targetAgentID: String? = nil,
        senderAgentID: String? = nil,
        status: PeerMessageStatus? = nil,
        targetAgentIDs: Set<String>? = nil,
        limit: Int = PeerMessaging.defaultInboxLimit,
        unreadOnly: Bool = false,
        nonTerminalOnly: Bool = false,
        newestFirst: Bool = false
    ) throws -> [PeerMessage] {
        guard isOperational, let db else { throw SessionStoreError.unavailable }
        guard targetAgentID == nil || targetAgentIDs == nil else { return [] }
        var filters: [String] = []
        var values: [String] = []
        if let targetAgentIDs {
            let sortedIDs = targetAgentIDs.sorted()
            guard !sortedIDs.isEmpty else { return [] }
            let placeholders = Array(repeating: "?", count: sortedIDs.count).joined(separator: ", ")
            filters.append("target_agent_id IN (\(placeholders))")
            values.append(contentsOf: sortedIDs)
        } else if let targetAgentID {
            filters.append("target_agent_id = ?")
            values.append(targetAgentID)
        }
        if let senderAgentID { filters.append("sender_agent_id = ?"); values.append(senderAgentID) }
        if let status { filters.append("status = ?"); values.append(status.rawValue) }
        if unreadOnly { filters.append("inbox_read_at IS NULL") }
        if nonTerminalOnly { filters.append("status NOT IN ('complete', 'failed')") }
        var sql = """
            SELECT id, sender_agent_id, sender_name, target_agent_id, target_name,
                   body, conversation_id, reply_to_id, status, created_at,
                   delivered_at, inbox_read_at, completed_at, error
            FROM peer_messages
        """
        if !filters.isEmpty { sql += " WHERE " + filters.joined(separator: " AND ") }
        sql += newestFirst
            ? " ORDER BY created_at DESC, id DESC LIMIT ?;"
            : " ORDER BY created_at ASC, id ASC LIMIT ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            markQueryFailure("could not prepare peer-message query")
            throw SessionStoreError.query
        }
        defer { sqlite3_finalize(stmt) }
        var bindIndex: Int32 = 1
        for value in values {
            bindOptionalText(stmt, index: bindIndex, value: value)
            bindIndex += 1
        }
        sqlite3_bind_int(stmt, bindIndex, Int32(max(1, min(limit, PeerMessaging.maxInboxLimit))))
        var result: [PeerMessage] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                guard let message = decodePeerMessage(stmt) else {
                    throw SessionStoreError.query
                }
                result.append(message)
            case SQLITE_DONE:
                return result
            default:
                markQueryFailure("could not step peer-message query")
                throw SessionStoreError.query
            }
        }
    }

    /// Pulls and marks an agent's unread peer messages in one SQLite
    /// transaction. A failed decode/update/commit rolls back every read mark,
    /// so a retry sees the complete original batch again.
    func pullPeerInbox(targetAgentID: String, limit: Int) throws -> [PeerMessage] {
        guard isOperational, let db else { throw SessionStoreError.unavailable }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            throw SessionStoreError.transaction
        }
        var committed = false
        defer {
            if !committed { sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil) }
        }

        let messages = try loadPeerMessagesThrowing(
            targetAgentID: targetAgentID,
            limit: limit,
            unreadOnly: true,
            nonTerminalOnly: true
        )
        let readAt = Date()
        var pulled: [PeerMessage] = []
        for message in messages {
            guard let updated = PeerMessageStatusMachine.afterInboxPull(message, at: readAt) else {
                continue
            }
            let deliveredAt = updated.deliveredAt
            guard updatePeerMessage(
                id: message.id,
                status: updated.status,
                deliveredAt: deliveredAt,
                inboxReadAt: readAt,
                error: nil,
                expectedStatus: message.status,
                requireUnread: true
            ) else {
                throw SessionStoreError.transaction
            }
            pulled.append(updated)
        }
        guard sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            throw SessionStoreError.transaction
        }
        committed = true
        return pulled
    }

    @discardableResult
    func updatePeerMessage(
        id: String,
        status: PeerMessageStatus,
        deliveredAt: Date? = nil,
        inboxReadAt: Date? = nil,
        completedAt: Date? = nil,
        error: String? = nil,
        expectedStatus: PeerMessageStatus,
        requireUnread: Bool = false
    ) -> Bool {
        guard isOperational, let db else { return false }
        let isInboxDelivery = requireUnread
            && expectedStatus == .queued
            && status == .delivered
        guard PeerMessageStatusMachine.allowsTransition(from: expectedStatus, to: status) || isInboxDelivery else {
            return false
        }
        var stmt: OpaquePointer?
        var sql = """
            UPDATE peer_messages
            SET status = ?, delivered_at = COALESCE(?, delivered_at),
                inbox_read_at = COALESCE(?, inbox_read_at),
                completed_at = COALESCE(?, completed_at), error = ?
            WHERE id = ?
            """
        sql += " AND status = ?"
        if requireUnread { sql += " AND inbox_read_at IS NULL" }
        sql += ";"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        var index: Int32 = 1
        bindOptionalText(stmt, index: index, value: status.rawValue); index += 1
        bindOptionalDouble(stmt, index: index, value: deliveredAt?.timeIntervalSince1970); index += 1
        bindOptionalDouble(stmt, index: index, value: inboxReadAt?.timeIntervalSince1970); index += 1
        bindOptionalDouble(stmt, index: index, value: completedAt?.timeIntervalSince1970); index += 1
        bindOptionalText(stmt, index: index, value: error); index += 1
        bindOptionalText(stmt, index: index, value: id); index += 1
        bindOptionalText(stmt, index: index, value: expectedStatus.rawValue)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        return sqlite3_changes(db) > 0
    }

    @discardableResult
    func savePeerMemory(_ entry: PeerMemoryEntry) -> Bool {
        guard isOperational, let db else { return false }
        var stmt: OpaquePointer?
        let sql = """
            INSERT INTO peer_memory
                (id, scope, scope_id, memory_key, value, author_agent_id,
                 author_name, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(scope, scope_id, memory_key) DO UPDATE SET
                value = excluded.value,
                author_agent_id = excluded.author_agent_id,
                author_name = excluded.author_name,
                updated_at = excluded.updated_at;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, index: 1, value: entry.id)
        bindOptionalText(stmt, index: 2, value: entry.scope.rawValue)
        bindOptionalText(stmt, index: 3, value: entry.scopeID)
        bindOptionalText(stmt, index: 4, value: entry.key)
        bindOptionalText(stmt, index: 5, value: entry.value)
        bindOptionalText(stmt, index: 6, value: entry.authorAgentID)
        bindOptionalText(stmt, index: 7, value: entry.authorName)
        sqlite3_bind_double(stmt, 8, entry.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 9, entry.updatedAt.timeIntervalSince1970)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    func loadPeerMemory(id: String) -> PeerMemoryEntry? {
        loadPeerMemory(ids: [id], limit: 1).first
    }

    @discardableResult
    func deletePeerMemory(id: String) -> Bool {
        guard isOperational, let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM peer_memory WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
            markQueryFailure("could not prepare peer-memory delete")
            return false
        }
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, index: 1, value: id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            markQueryFailure("could not delete peer-memory row")
            return false
        }
        return sqlite3_changes(db) > 0
    }

    func loadPeerMemory(
        scope: PeerMemoryScope? = nil,
        scopeID: String? = nil,
        key: String? = nil,
        query: String? = nil,
        ids: [String] = [],
        limit: Int = 50
    ) -> [PeerMemoryEntry] {
        guard isOperational, let db else { return [] }
        var filters: [String] = []
        var values: [String] = []
        if let scope { filters.append("scope = ?"); values.append(scope.rawValue) }
        if let scopeID { filters.append("scope_id = ?"); values.append(scopeID) }
        if let key { filters.append("memory_key = ?"); values.append(key) }
        if let query {
            filters.append("(memory_key LIKE ? OR value LIKE ?)")
            values.append("%\(query)%")
            values.append("%\(query)%")
        }
        if !ids.isEmpty {
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
            filters.append("id IN (\(placeholders))")
            values.append(contentsOf: ids)
        }
        var sql = """
            SELECT id, scope, scope_id, memory_key, value, author_agent_id,
                   author_name, created_at, updated_at
            FROM peer_memory
            """
        if !filters.isEmpty { sql += " WHERE " + filters.joined(separator: " AND ") }
        sql += " ORDER BY updated_at DESC, id DESC LIMIT ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            markQueryFailure("could not prepare peer-memory query")
            return []
        }
        defer { sqlite3_finalize(stmt) }
        var bindIndex: Int32 = 1
        for value in values {
            bindOptionalText(stmt, index: bindIndex, value: value)
            bindIndex += 1
        }
        sqlite3_bind_int(stmt, bindIndex, Int32(max(1, min(limit, 200))))
        var result: [PeerMemoryEntry] = []
        while true {
            let step = sqlite3_step(stmt)
            guard step == SQLITE_ROW || step == SQLITE_DONE else {
                markQueryFailure("could not step peer-memory query")
                return []
            }
            if step == SQLITE_DONE { break }
            guard let id = optionalText(stmt, index: 0),
                  let scopeRaw = optionalText(stmt, index: 1),
                  let scope = PeerMemoryScope(rawValue: scopeRaw),
                  let scopeID = optionalText(stmt, index: 2),
                  let key = optionalText(stmt, index: 3),
                  let value = optionalText(stmt, index: 4),
                  let authorName = optionalText(stmt, index: 6) else {
                markQueryFailure("malformed peer-memory row")
                return []
            }
            result.append(PeerMemoryEntry(
                id: id,
                scope: scope,
                scopeID: scopeID,
                key: key,
                value: value,
                authorAgentID: optionalText(stmt, index: 5),
                authorName: authorName,
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
            ))
        }
        return result
    }

    private func decodePeerMessage(_ statement: OpaquePointer?) -> PeerMessage? {
        guard let id = optionalText(statement, index: 0),
              let senderName = optionalText(statement, index: 2),
              let targetAgentID = optionalText(statement, index: 3),
              let targetName = optionalText(statement, index: 4),
              let body = optionalText(statement, index: 5),
              let statusRaw = optionalText(statement, index: 8),
              let status = PeerMessageStatus(rawValue: statusRaw) else { return nil }
        return PeerMessage(
            id: id,
            senderAgentID: optionalText(statement, index: 1),
            senderName: senderName,
            targetAgentID: targetAgentID,
            targetName: targetName,
            body: body,
            conversationID: optionalText(statement, index: 6),
            replyToID: optionalText(statement, index: 7),
            status: status,
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 9)),
            deliveredAt: optionalDouble(statement, index: 10).map { Date(timeIntervalSince1970: $0) },
            inboxReadAt: optionalDouble(statement, index: 11).map { Date(timeIntervalSince1970: $0) },
            completedAt: optionalDouble(statement, index: 12).map { Date(timeIntervalSince1970: $0) },
            error: optionalText(statement, index: 13)
        )
    }

    private func markQueryFailure(_ message: String) {
        if initializationError == nil {
            initializationError = .query
        }
        log(message)
    }

    private func log(_ message: String) {
        let code = db.map { String(sqlite3_errcode($0)) } ?? "not-open"
        PaintADELog.event("Store", message, fields: ["sqliteCode": code])
    }

    // MARK: Projects

    func loadProjects() -> [Project] {
        guard isOperational, let db else { return [] }
        var result: [Project] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, name, path FROM projects ORDER BY sort_order;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while true {
                let step = sqlite3_step(stmt)
                guard step == SQLITE_ROW || step == SQLITE_DONE else {
                    sqlite3_finalize(stmt)
                    markQueryFailure("could not step project load")
                    return []
                }
                if step == SQLITE_DONE { break }
                guard let id = sqlite3_column_text(stmt, 0),
                      let name = sqlite3_column_text(stmt, 1),
                      let path = sqlite3_column_text(stmt, 2) else {
                    sqlite3_finalize(stmt)
                    markQueryFailure("malformed project row")
                    return []
                }
                result.append(Project(
                    id: String(cString: id),
                    name: String(cString: name),
                    path: String(cString: path)
                ))
            }
        } else {
            markQueryFailure("could not prepare project load")
        }
        sqlite3_finalize(stmt)
        return result
    }

    @discardableResult
    func addProject(_ project: Project) -> Bool {
        guard isOperational, let db else { return false }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin add-project transaction")
            return false
        }
        var stmt: OpaquePointer?
        let sql = """
            INSERT INTO projects (id, name, path, sort_order)
            VALUES (?, ?, ?, (SELECT COALESCE(MAX(sort_order), -1) + 1 FROM projects));
            """
        var ok = false
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (project.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, (project.name as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, (project.path as NSString).utf8String, -1, SQLITE_TRANSIENT)
            ok = sqlite3_step(stmt) == SQLITE_DONE
        }
        sqlite3_finalize(stmt)
        if ok, sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) == SQLITE_OK {
            return true
        }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log("add project failed")
        return false
    }

    /// Removes the registry entry (and clears the current pointer when it
    /// points at this project) in ONE transaction. Never touches the folder.
    @discardableResult
    func forgetProject(id: String) -> Bool {
        guard isOperational, let db else { return false }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin forget-project transaction")
            return false
        }
        var stmt: OpaquePointer?
        var ok = sqlite3_prepare_v2(db, "DELETE FROM projects WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK
        if ok {
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
            ok = sqlite3_step(stmt) == SQLITE_DONE
        }
        sqlite3_finalize(stmt)
        stmt = nil
        if ok, sqlite3_prepare_v2(db, "DELETE FROM meta WHERE key = 'current_project' AND value = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
            ok = sqlite3_step(stmt) == SQLITE_DONE
        }
        sqlite3_finalize(stmt)
        if ok, sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) == SQLITE_OK {
            return true
        }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log("forget project failed")
        return false
    }

    func currentProjectID() -> String? {
        guard isOperational, let db else { return nil }
        var stmt: OpaquePointer?
        var value: String?
        if sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'current_project';", -1, &stmt, nil) == SQLITE_OK {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) {
                value = String(cString: text)
            } else if step != SQLITE_DONE {
                markQueryFailure("could not step current-project query")
            }
        } else {
            markQueryFailure("could not prepare current-project query")
        }
        sqlite3_finalize(stmt)
        return value
    }

    @discardableResult
    func setCurrentProject(id: String?) -> Bool {
        guard isOperational, let db else { return false }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin set-current transaction")
            return false
        }
        var ok = sqlite3_exec(db, "DELETE FROM meta WHERE key = 'current_project';", nil, nil, nil) == SQLITE_OK
        if ok, let id {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "INSERT INTO meta (key, value) VALUES ('current_project', ?);", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
                ok = sqlite3_step(stmt) == SQLITE_DONE
            }
            sqlite3_finalize(stmt)
        }
        if ok, sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) == SQLITE_OK {
            return true
        }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log("set current project failed")
        return false
    }
}
