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
    /// Explicit orchestration context. Metadata only: no browser contents
    /// ever enter persistence.
    var taskID: String? = nil
    var runID: String? = nil
}

/// A project: a real folder on disk + a name. Windows opened while the
/// project is current start inside it.
struct Project {
    let id: String
    var name: String
    var path: String
}

/// SQLite-backed persistence for the desktop layout (which agent windows are open
/// and where they are). Uses the system SQLite (no extra dependency).
final class SessionStore {
    private var db: OpaquePointer?
    private let databaseURL: URL

    // SQLite makes a copy of bound text with this destructor, so temporary
    // NSString buffers do not need to outlive the bind call.
    private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(databaseURL: URL? = nil) {
        self.databaseURL = databaseURL ?? SessionStore.defaultURL()
        openDatabase()
        migrate()
    }

    private static func defaultURL() -> URL {
        let dir = PaintADEPaths.root
        // Owner-only: layout, tasks and the bridge token live under here.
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
            db = nil
            return
        }
        if sqlite3_open(path, &db) != SQLITE_OK {
            log("could not open database at \(path)")
            db = nil
            return
        }
        guard chmod(path, mode_t(BridgeFilePermissions.fileMode)) == 0,
              BridgeFilePermissions.mode(of: databaseURL) == BridgeFilePermissions.fileMode else {
            log("could not restrict database file to 0600")
            sqlite3_close(db)
            db = nil
            return
        }
    }

    /// Schema setup + legacy upgrade. Idempotent: fresh installs get the full
    /// schema; pre-project databases get the workspace column added once
    /// (the column-existence check survives half-finished attempts).
    private func migrate() {
        guard let db else { return }
        sqlite3_exec(db, """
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
            """, nil, nil, nil)
        sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS projects (
                id         TEXT PRIMARY KEY,
                name       TEXT NOT NULL,
                path       TEXT NOT NULL UNIQUE,
                sort_order INTEGER NOT NULL
            );
            """, nil, nil, nil)
        sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS meta (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """, nil, nil, nil)
        sqlite3_exec(db, """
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
                task_id    TEXT,
                run_id     TEXT,
                sort_order INTEGER NOT NULL
            );
            """, nil, nil, nil)
        sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS task_activity (
                id          TEXT PRIMARY KEY,
                target_name TEXT NOT NULL,
                source_name TEXT,
                text        TEXT NOT NULL,
                state       TEXT NOT NULL,
                created_at  REAL NOT NULL,
                updated_at  REAL NOT NULL,
                target_agent_id TEXT,
                source_agent_id TEXT,
                expected_output TEXT,
                result      TEXT,
                result_origin TEXT,
                next_step   TEXT,
                retry_count INTEGER NOT NULL DEFAULT 0,
                claimed_by_agent_id TEXT,
                claimed_at REAL
            );
            """, nil, nil, nil)

        var version: Int32 = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                version = sqlite3_column_int(stmt, 0)
            }
        }
        sqlite3_finalize(stmt)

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
                sqlite3_exec(db, "PRAGMA user_version = 1;", nil, nil, nil)
                version = 1
            }
        }
        // Browser cards are a fresh table, so this migration is naturally
        // idempotent and cannot alter or discard the agent-session rows.
        if version < 2 {
            sqlite3_exec(db, "PRAGMA user_version = 2;", nil, nil, nil)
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
                sqlite3_exec(db, "PRAGMA user_version = 3;", nil, nil, nil)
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
            if ok { sqlite3_exec(db, "PRAGMA user_version = 4;", nil, nil, nil) }
        }

        if version < 5 {
            // Orchestration protocol: stable window ids + full task records.
            // Column-existence checks keep a half-finished attempt resumable.
            var ok = true
            let additions: [(String, String, String)] = [
                ("windows", "id", "TEXT"),
                ("task_activity", "target_agent_id", "TEXT"),
                ("task_activity", "source_agent_id", "TEXT"),
                ("task_activity", "expected_output", "TEXT"),
                ("task_activity", "result", "TEXT"),
                ("task_activity", "next_step", "TEXT"),
                ("task_activity", "retry_count", "INTEGER NOT NULL DEFAULT 0"),
            ]
            for (table, column, type) in additions where !columnExists(table, column) {
                if sqlite3_exec(db, "ALTER TABLE \(table) ADD COLUMN \(column) \(type);", nil, nil, nil) != SQLITE_OK {
                    ok = false
                    log("could not add \(table).\(column) — will retry on next launch")
                    break
                }
            }
            if ok { sqlite3_exec(db, "PRAGMA user_version = 5;", nil, nil, nil) }
        }

        if version < 6 {
            // Orchestrator runs: runs + the APPEND-ONLY event trail +
            // decisions + research release metadata, and run membership on
            // tasks. Same gated pattern: every step must land before the
            // version bump, else the next launch retries.
            sqlite3_exec(db, """
                CREATE TABLE IF NOT EXISTS runs (
                    id TEXT PRIMARY KEY,
                    display_index INTEGER NOT NULL,
                    goal TEXT NOT NULL,
                    plan_json TEXT,
                    status TEXT NOT NULL,
                    paused_from TEXT,
                    orchestrator_agent_id TEXT NOT NULL,
                    orchestrator_name TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    started_at REAL,
                    ended_at REAL,
                    updated_at REAL NOT NULL,
                    accumulated_runtime REAL NOT NULL DEFAULT 0,
                    runtime_checkpoint REAL,
                    last_notified_seq INTEGER NOT NULL DEFAULT 0,
                    synthesis_json TEXT,
                    failure_reason TEXT,
                    limits_json TEXT NOT NULL,
                    security_json TEXT NOT NULL
                );
                """, nil, nil, nil)
            // seq AUTOINCREMENT is the monotone --since cursor, forever.
            sqlite3_exec(db, """
                CREATE TABLE IF NOT EXISTS run_events (
                    seq INTEGER PRIMARY KEY AUTOINCREMENT,
                    run_id TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    actor TEXT NOT NULL,
                    task_id TEXT,
                    agent_id TEXT,
                    research_id TEXT,
                    decision_id TEXT,
                    outcome TEXT NOT NULL,
                    detail TEXT NOT NULL DEFAULT '',
                    source_title TEXT,
                    source_url TEXT,
                    created_at REAL NOT NULL
                );
                """, nil, nil, nil)
            sqlite3_exec(db, """
                CREATE INDEX IF NOT EXISTS idx_run_events_run_seq
                ON run_events(run_id, seq);
                """, nil, nil, nil)
            sqlite3_exec(db, """
                CREATE TABLE IF NOT EXISTS run_decisions (
                    id TEXT PRIMARY KEY,
                    run_id TEXT NOT NULL,
                    question TEXT NOT NULL,
                    options TEXT,
                    state TEXT NOT NULL,
                    answer TEXT,
                    asked_by_agent_id TEXT NOT NULL,
                    task_id TEXT,
                    asked_at REAL NOT NULL,
                    answered_at REAL
                );
                """, nil, nil, nil)
            // Metadata ONLY — pinned by self-test that no summary/content
            // column exists on this table.
            sqlite3_exec(db, """
                CREATE TABLE IF NOT EXISTS research_releases (
                    id TEXT PRIMARY KEY,
                    research_id TEXT NOT NULL,
                    run_id TEXT,
                    task_id TEXT,
                    target_agent_id TEXT,
                    page_title TEXT NOT NULL,
                    page_url TEXT NOT NULL,
                    released_at REAL NOT NULL
                );
                """, nil, nil, nil)
            var ok = true
            let additions: [(String, String, String)] = [
                ("task_activity", "run_id", "TEXT"),
                ("task_activity", "plan_entry_id", "TEXT"),
                ("task_activity", "depth", "INTEGER NOT NULL DEFAULT 0"),
                ("task_activity", "required", "INTEGER NOT NULL DEFAULT 1"),
            ]
            for (table, column, type) in additions where !columnExists(table, column) {
                if sqlite3_exec(db, "ALTER TABLE \(table) ADD COLUMN \(column) \(type);", nil, nil, nil) != SQLITE_OK {
                    ok = false
                    log("could not add \(table).\(column) — will retry on next launch")
                    break
                }
            }
            if ok { sqlite3_exec(db, "PRAGMA user_version = 6;", nil, nil, nil) }
        }

        if version < 7 {
            // Browser cards are durable run/task artifacts. Only ids are
            // stored; page bodies, cookies and summaries remain outside this
            // table and the explicit release flow.
            var ok = true
            for column in ["task_id", "run_id"] where !columnExists("browser_cards", column) {
                if sqlite3_exec(db, "ALTER TABLE browser_cards ADD COLUMN \(column) TEXT;", nil, nil, nil) != SQLITE_OK {
                    ok = false
                    log("could not add browser_cards.\(column) — will retry on next launch")
                    break
                }
            }
            if ok { sqlite3_exec(db, "PRAGMA user_version = 7;", nil, nil, nil) }
        }

        if version < 8 {
            // Result provenance is separate from state: an app delivery
            // failure must never render as a confirmed worker response.
            let ok = columnExists("task_activity", "result_origin") ||
                sqlite3_exec(db, "ALTER TABLE task_activity ADD COLUMN result_origin TEXT;", nil, nil, nil) == SQLITE_OK
            if ok {
                sqlite3_exec(db, "PRAGMA user_version = 8;", nil, nil, nil)
            } else {
                log("could not add task_activity.result_origin — will retry on next launch")
            }
        }

        if version < 9 {
            var ok = true
            for (column, type) in [("claimed_by_agent_id", "TEXT"), ("claimed_at", "REAL")] where !columnExists("task_activity", column) {
                if sqlite3_exec(db, "ALTER TABLE task_activity ADD COLUMN \(column) \(type);", nil, nil, nil) != SQLITE_OK {
                    ok = false
                    log("could not add task_activity.\(column) — will retry on next launch")
                    break
                }
            }
            if ok { sqlite3_exec(db, "PRAGMA user_version = 9;", nil, nil, nil) }
        }

        if version < 10 {
            // Durable mark that claim trail (audit + run-event) was emitted.
            let ok = columnExists("task_activity", "claim_trail_recorded_at") ||
                sqlite3_exec(db, "ALTER TABLE task_activity ADD COLUMN claim_trail_recorded_at REAL;", nil, nil, nil) == SQLITE_OK
            if ok {
                sqlite3_exec(db, "PRAGMA user_version = 10;", nil, nil, nil)
            } else {
                log("could not add task_activity.claim_trail_recorded_at — will retry on next launch")
            }
        }

        if version < 11 {
            // Peer collaboration is separate from the legacy board. Messages
            // are durable, directly addressed, and have their own lifecycle;
            // no lead/collect relation is encoded here.
            var ok = sqlite3_exec(db, """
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
                """, nil, nil, nil) == SQLITE_OK
            ok = ok && sqlite3_exec(db, """
                CREATE INDEX IF NOT EXISTS idx_peer_messages_target_status_created
                ON peer_messages(target_agent_id, status, created_at);
                """, nil, nil, nil) == SQLITE_OK
            ok = ok && sqlite3_exec(db, """
                CREATE INDEX IF NOT EXISTS idx_peer_messages_sender_created
                ON peer_messages(sender_agent_id, created_at);
                """, nil, nil, nil) == SQLITE_OK
            ok = ok && sqlite3_exec(db, """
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
                """, nil, nil, nil) == SQLITE_OK
            ok = ok && sqlite3_exec(db, """
                CREATE INDEX IF NOT EXISTS idx_peer_memory_scope_updated
                ON peer_memory(scope, scope_id, updated_at);
                """, nil, nil, nil) == SQLITE_OK
            if ok {
                sqlite3_exec(db, "PRAGMA user_version = 11;", nil, nil, nil)
            } else {
                log("could not create peer collaboration tables — will retry on next launch")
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
                sqlite3_exec(db, "PRAGMA user_version = 12;", nil, nil, nil)
            } else {
                log("could not add peer_messages.inbox_read_at — will retry on next launch")
            }
        }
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
        guard let db else { return [] }
        var result: [StoredWindow] = []
        var stmt: OpaquePointer?
        let sql = "SELECT provider, name, x, y, width, height, workspace, world_x, world_y, world_width, world_height, id FROM windows ORDER BY sort_order;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let providerText = sqlite3_column_text(stmt, 0),
                      let nameText = sqlite3_column_text(stmt, 1) else {
                    log("skipping malformed row (NULL text column)")
                    continue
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
            log("could not prepare load query")
        }
        sqlite3_finalize(stmt)
        return result
    }

    func saveWindows(_ windows: [StoredWindow]) {
        guard let db else { return }
        // Wrap DELETE + re-INSERT in a transaction so a crash mid-save cannot
        // leave an empty table (which would silently reset the layout).
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin save transaction")
            return
        }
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
                if let workspace = w.workspace {
                    sqlite3_bind_text(stmt, 8, (workspace as NSString).utf8String, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(stmt, 8) // NULL, never empty string
                }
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
        if ok, sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) == SQLITE_OK {
            return
        }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log("save failed — rolled back, previous layout preserved")
    }

    // MARK: Browser research cards

    func loadBrowsers() -> [StoredBrowser] {
        guard let db else { return [] }
        var result: [StoredBrowser] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, url, title, source_name, x, y, width, height, world_x, world_y, world_width, world_height, task_id, run_id FROM browser_cards ORDER BY sort_order;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = sqlite3_column_text(stmt, 0),
                      let url = sqlite3_column_text(stmt, 1),
                      let title = sqlite3_column_text(stmt, 2) else { continue }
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
                    worldHeight: optionalDouble(stmt, index: 11),
                    taskID: sqlite3_column_type(stmt, 12) == SQLITE_NULL ? nil : sqlite3_column_text(stmt, 12).map { String(cString: $0) },
                    runID: sqlite3_column_type(stmt, 13) == SQLITE_NULL ? nil : sqlite3_column_text(stmt, 13).map { String(cString: $0) }
                ))
            }
        } else {
            log("could not prepare browser-card load")
        }
        sqlite3_finalize(stmt)
        return result
    }

    func saveBrowsers(_ browsers: [StoredBrowser]) {
        guard let db else { return }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin browser-card save")
            return
        }
        var ok = sqlite3_exec(db, "DELETE FROM browser_cards;", nil, nil, nil) == SQLITE_OK
        var stmt: OpaquePointer?
        let sql = "INSERT INTO browser_cards (id, url, title, source_name, x, y, width, height, world_x, world_y, world_width, world_height, task_id, run_id, sort_order) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
        if ok, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for (index, browser) in browsers.enumerated() {
                sqlite3_reset(stmt)
                sqlite3_bind_text(stmt, 1, (browser.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, (browser.url as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, (browser.title as NSString).utf8String, -1, SQLITE_TRANSIENT)
                if let sourceName = browser.sourceName {
                    sqlite3_bind_text(stmt, 4, (sourceName as NSString).utf8String, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(stmt, 4)
                }
                sqlite3_bind_double(stmt, 5, browser.x)
                sqlite3_bind_double(stmt, 6, browser.y)
                sqlite3_bind_double(stmt, 7, browser.width)
                sqlite3_bind_double(stmt, 8, browser.height)
                bindOptionalDouble(stmt, index: 9, value: browser.worldX)
                bindOptionalDouble(stmt, index: 10, value: browser.worldY)
                bindOptionalDouble(stmt, index: 11, value: browser.worldWidth)
                bindOptionalDouble(stmt, index: 12, value: browser.worldHeight)
                if let taskID = browser.taskID {
                    sqlite3_bind_text(stmt, 13, (taskID as NSString).utf8String, -1, SQLITE_TRANSIENT)
                } else { sqlite3_bind_null(stmt, 13) }
                if let runID = browser.runID {
                    sqlite3_bind_text(stmt, 14, (runID as NSString).utf8String, -1, SQLITE_TRANSIENT)
                } else { sqlite3_bind_null(stmt, 14) }
                sqlite3_bind_int(stmt, 15, Int32(index))
                if sqlite3_step(stmt) != SQLITE_DONE {
                    ok = false
                    break
                }
            }
        } else {
            ok = false
        }
        sqlite3_finalize(stmt)
        if ok, sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) == SQLITE_OK { return }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log("browser-card save failed — rolled back")
    }

    // MARK: Task activity

    func loadTaskActivities() -> [TaskActivity] {
        guard let db else { return [] }
        var result: [TaskActivity] = []
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, target_name, source_name, text, state, created_at, updated_at,
                   target_agent_id, source_agent_id, expected_output, result, result_origin, next_step, retry_count,
                   run_id, plan_entry_id, depth, required, claimed_by_agent_id, claimed_at, claim_trail_recorded_at
            FROM task_activity ORDER BY created_at DESC;
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = sqlite3_column_text(stmt, 0),
                      let target = sqlite3_column_text(stmt, 1),
                      let text = sqlite3_column_text(stmt, 3),
                      let stateRaw = sqlite3_column_text(stmt, 4),
                      // Legacy "completed" rows map onto .done on load.
                      let state = TaskActivityState(stored: String(cString: stateRaw)) else { continue }
                var activity = TaskActivity(
                    id: String(cString: id),
                    targetName: String(cString: target),
                    sourceName: optionalText(stmt, index: 2),
                    text: String(cString: text),
                    state: state,
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
                )
                activity.targetAgentID = optionalText(stmt, index: 7)
                activity.sourceAgentID = optionalText(stmt, index: 8)
                activity.expectedOutput = optionalText(stmt, index: 9)
                activity.result = optionalText(stmt, index: 10)
                activity.resultOrigin = optionalText(stmt, index: 11).flatMap(TaskResultOrigin.init(rawValue:))
                activity.nextStep = optionalText(stmt, index: 12)
                activity.retryCount = Int(sqlite3_column_int(stmt, 13))
                activity.runID = optionalText(stmt, index: 14)
                activity.planEntryID = optionalText(stmt, index: 15)
                activity.depth = Int(sqlite3_column_int(stmt, 16))
                // Legacy rows read 1 (the DEFAULT) = required; 0 would only
                // ever come from an explicit --optional flag.
                activity.required = sqlite3_column_int(stmt, 17) != 0
                activity.claimedByAgentID = optionalText(stmt, index: 18)
                if sqlite3_column_type(stmt, 19) != SQLITE_NULL {
                    activity.claimedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 19))
                }
                if sqlite3_column_type(stmt, 20) != SQLITE_NULL {
                    activity.claimTrailRecordedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 20))
                }
                result.append(activity)
            }
        } else {
            log("could not prepare task-activity load")
        }
        sqlite3_finalize(stmt)
        return result
    }

    func saveTaskActivities(_ activities: [TaskActivity]) {
        guard let db else { return }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin task-activity save")
            return
        }
        var ok = sqlite3_exec(db, "DELETE FROM task_activity;", nil, nil, nil) == SQLITE_OK
        var stmt: OpaquePointer?
        let sql = """
            INSERT INTO task_activity
                (id, target_name, source_name, text, state, created_at, updated_at,
                 target_agent_id, source_agent_id, expected_output, result, result_origin, next_step, retry_count,
                 run_id, plan_entry_id, depth, required, claimed_by_agent_id, claimed_at, claim_trail_recorded_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        if ok, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for activity in activities {
                sqlite3_reset(stmt)
                sqlite3_bind_text(stmt, 1, (activity.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, (activity.targetName as NSString).utf8String, -1, SQLITE_TRANSIENT)
                bindOptionalText(stmt, index: 3, value: activity.sourceName)
                sqlite3_bind_text(stmt, 4, (activity.text as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 5, (activity.state.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 6, activity.createdAt.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 7, activity.updatedAt.timeIntervalSince1970)
                bindOptionalText(stmt, index: 8, value: activity.targetAgentID)
                bindOptionalText(stmt, index: 9, value: activity.sourceAgentID)
                bindOptionalText(stmt, index: 10, value: activity.expectedOutput)
                bindOptionalText(stmt, index: 11, value: activity.result)
                bindOptionalText(stmt, index: 12, value: activity.resultOrigin?.rawValue)
                bindOptionalText(stmt, index: 13, value: activity.nextStep)
                sqlite3_bind_int(stmt, 14, Int32(activity.retryCount))
                bindOptionalText(stmt, index: 15, value: activity.runID)
                bindOptionalText(stmt, index: 16, value: activity.planEntryID)
                sqlite3_bind_int(stmt, 17, Int32(activity.depth))
                sqlite3_bind_int(stmt, 18, activity.required ? 1 : 0)
                bindOptionalText(stmt, index: 19, value: activity.claimedByAgentID)
                if let claimedAt = activity.claimedAt { sqlite3_bind_double(stmt, 20, claimedAt.timeIntervalSince1970) }
                else { sqlite3_bind_null(stmt, 20) }
                if let trailAt = activity.claimTrailRecordedAt { sqlite3_bind_double(stmt, 21, trailAt.timeIntervalSince1970) }
                else { sqlite3_bind_null(stmt, 21) }
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false; break }
            }
        } else {
            ok = false
        }
        sqlite3_finalize(stmt)
        if ok, sqlite3_exec(db, "COMMIT TRANSACTION;", nil, nil, nil) == SQLITE_OK { return }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log("task-activity save failed — rolled back")
    }

    // MARK: Peer collaboration

    @discardableResult
    func savePeerMessage(_ message: PeerMessage) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO peer_messages
                (id, sender_agent_id, sender_name, target_agent_id, target_name,
                 body, conversation_id, reply_to_id, status, created_at,
                 delivered_at, inbox_read_at, completed_at, error)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log("could not prepare peer-message save")
            return false
        }
        defer { sqlite3_finalize(stmt) }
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
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            log("could not save peer message \(message.id)")
            return false
        }
        return true
    }

    func loadPeerMessage(id: String) -> PeerMessage? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, sender_agent_id, sender_name, target_agent_id, target_name,
                   body, conversation_id, reply_to_id, status, created_at,
                   delivered_at, inbox_read_at, completed_at, error
            FROM peer_messages WHERE id = ? LIMIT 1;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, index: 1, value: id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodePeerMessage(stmt)
    }

    func loadPeerMessages(
        targetAgentID: String? = nil,
        senderAgentID: String? = nil,
        status: PeerMessageStatus? = nil,
        limit: Int = PeerMessaging.defaultInboxLimit,
        unreadOnly: Bool = false
    ) -> [PeerMessage] {
        guard let db else { return [] }
        var filters: [String] = []
        var values: [String] = []
        if let targetAgentID { filters.append("target_agent_id = ?"); values.append(targetAgentID) }
        if let senderAgentID { filters.append("sender_agent_id = ?"); values.append(senderAgentID) }
        if let status { filters.append("status = ?"); values.append(status.rawValue) }
        if unreadOnly { filters.append("inbox_read_at IS NULL") }
        var sql = """
            SELECT id, sender_agent_id, sender_name, target_agent_id, target_name,
                   body, conversation_id, reply_to_id, status, created_at,
                   delivered_at, inbox_read_at, completed_at, error
            FROM peer_messages
            """
        if !filters.isEmpty { sql += " WHERE " + filters.joined(separator: " AND ") }
        sql += " ORDER BY created_at ASC, id ASC LIMIT ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var bindIndex: Int32 = 1
        for value in values {
            bindOptionalText(stmt, index: bindIndex, value: value)
            bindIndex += 1
        }
        sqlite3_bind_int(stmt, bindIndex, Int32(max(1, min(limit, PeerMessaging.maxInboxLimit))))
        var result: [PeerMessage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let message = decodePeerMessage(stmt) { result.append(message) }
        }
        return result
    }

    @discardableResult
    func updatePeerMessage(
        id: String,
        status: PeerMessageStatus,
        deliveredAt: Date? = nil,
        inboxReadAt: Date? = nil,
        completedAt: Date? = nil,
        error: String? = nil
    ) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = """
            UPDATE peer_messages
            SET status = ?, delivered_at = COALESCE(?, delivered_at),
                inbox_read_at = COALESCE(?, inbox_read_at),
                completed_at = COALESCE(?, completed_at), error = ?
            WHERE id = ?;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, index: 1, value: status.rawValue)
        bindOptionalDouble(stmt, index: 2, value: deliveredAt?.timeIntervalSince1970)
        bindOptionalDouble(stmt, index: 3, value: inboxReadAt?.timeIntervalSince1970)
        bindOptionalDouble(stmt, index: 4, value: completedAt?.timeIntervalSince1970)
        bindOptionalText(stmt, index: 5, value: error)
        bindOptionalText(stmt, index: 6, value: id)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        return sqlite3_changes(db) > 0
    }

    @discardableResult
    func savePeerMemory(_ entry: PeerMemoryEntry) -> Bool {
        guard let db else { return false }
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

    func loadPeerMemory(
        scope: PeerMemoryScope? = nil,
        scopeID: String? = nil,
        key: String? = nil,
        query: String? = nil,
        limit: Int = 50
    ) -> [PeerMemoryEntry] {
        guard let db else { return [] }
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
        var sql = """
            SELECT id, scope, scope_id, memory_key, value, author_agent_id,
                   author_name, created_at, updated_at
            FROM peer_memory
            """
        if !filters.isEmpty { sql += " WHERE " + filters.joined(separator: " AND ") }
        sql += " ORDER BY updated_at DESC, id DESC LIMIT ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var bindIndex: Int32 = 1
        for value in values {
            bindOptionalText(stmt, index: bindIndex, value: value)
            bindIndex += 1
        }
        sqlite3_bind_int(stmt, bindIndex, Int32(max(1, min(limit, 200))))
        var result: [PeerMemoryEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = optionalText(stmt, index: 0),
                  let scopeRaw = optionalText(stmt, index: 1),
                  let scope = PeerMemoryScope(rawValue: scopeRaw),
                  let scopeID = optionalText(stmt, index: 2),
                  let key = optionalText(stmt, index: 3),
                  let value = optionalText(stmt, index: 4),
                  let authorName = optionalText(stmt, index: 6) else { continue }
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

    private func log(_ message: String) {
        let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? "database not open"
        print("[Store] \(message) (\(detail))")
    }

    // MARK: Orchestrator runs

    private func encodeJSON<T: Encodable>(_ value: T, context: String) -> String? {
        guard let data = try? JSONEncoder().encode(value) else {
            log("could not encode \(context)")
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Corrupt JSON degrades to the fallback + a logged error — a damaged
    /// column must never crash a load.
    private func decodeJSON<T: Decodable>(_ text: String?, fallback: T, context: String) -> T {
        guard let text, let data = text.data(using: .utf8) else { return fallback }
        guard let value = try? JSONDecoder().decode(T.self, from: data) else {
            log("corrupt \(context) JSON degraded to default")
            return fallback
        }
        return value
    }

    func saveRun(_ run: Run) {
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO runs
                (id, display_index, goal, plan_json, status, paused_from,
                 orchestrator_agent_id, orchestrator_name, created_at, started_at, ended_at,
                 updated_at, accumulated_runtime, runtime_checkpoint, last_notified_seq,
                 synthesis_json, failure_reason, limits_json, security_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log("could not prepare run save")
            return
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (run.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(run.displayIndex))
        sqlite3_bind_text(stmt, 3, (run.goal as NSString).utf8String, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, index: 4, value: encodeJSON(run.plan, context: "run.plan"))
        sqlite3_bind_text(stmt, 5, (run.status.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, index: 6, value: run.pausedFrom?.rawValue)
        sqlite3_bind_text(stmt, 7, (run.orchestratorAgentID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 8, (run.orchestratorName as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 9, run.createdAt.timeIntervalSince1970)
        bindOptionalDouble(stmt, index: 10, value: run.startedAt?.timeIntervalSince1970)
        bindOptionalDouble(stmt, index: 11, value: run.endedAt?.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 12, run.updatedAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 13, run.accumulatedRuntime)
        bindOptionalDouble(stmt, index: 14, value: run.runtimeCheckpoint?.timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 15, run.lastNotifiedSeq)
        if let synthesis = run.synthesis {
            bindOptionalText(stmt, index: 16, value: encodeJSON(synthesis, context: "run.synthesis"))
        } else {
            sqlite3_bind_null(stmt, 16)
        }
        bindOptionalText(stmt, index: 17, value: run.failureReason)
        let limitsJSON = encodeJSON(run.limits, context: "run.limits") ?? "{}"
        let securityJSON = encodeJSON(run.security, context: "run.security") ?? "{}"
        sqlite3_bind_text(stmt, 18, (limitsJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 19, (securityJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            log("could not save run \(run.id)")
        }
    }

    func loadRuns() -> [Run] {
        guard let db else { return [] }
        var result: [Run] = []
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, display_index, goal, plan_json, status, paused_from,
                   orchestrator_agent_id, orchestrator_name, created_at, started_at, ended_at,
                   updated_at, accumulated_runtime, runtime_checkpoint, last_notified_seq,
                   synthesis_json, failure_reason, limits_json, security_json
            FROM runs ORDER BY display_index;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log("could not prepare run load")
            return []
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = sqlite3_column_text(stmt, 0),
                  let goal = sqlite3_column_text(stmt, 2),
                  let statusRaw = sqlite3_column_text(stmt, 4),
                  let status = RunStatus(rawValue: String(cString: statusRaw)),
                  let orchestratorAgentID = sqlite3_column_text(stmt, 6),
                  let orchestratorName = sqlite3_column_text(stmt, 7) else { continue }
            let plan = decodeJSON(optionalText(stmt, index: 3), fallback: [RunPlanEntry](), context: "run.plan")
            let synthesis: RunSynthesis? = optionalText(stmt, index: 15).flatMap { text in
                guard let data = text.data(using: .utf8),
                      let value = try? JSONDecoder().decode(RunSynthesis.self, from: data) else { return nil }
                return value
            }
            result.append(Run(
                id: String(cString: id),
                displayIndex: Int(sqlite3_column_int(stmt, 1)),
                goal: String(cString: goal),
                plan: plan,
                status: status,
                pausedFrom: optionalText(stmt, index: 5).flatMap { RunStatus(rawValue: $0) },
                orchestratorAgentID: String(cString: orchestratorAgentID),
                orchestratorName: String(cString: orchestratorName),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)),
                startedAt: optionalDouble(stmt, index: 9).map { Date(timeIntervalSince1970: $0) },
                endedAt: optionalDouble(stmt, index: 10).map { Date(timeIntervalSince1970: $0) },
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11)),
                accumulatedRuntime: sqlite3_column_double(stmt, 12),
                runtimeCheckpoint: optionalDouble(stmt, index: 13).map { Date(timeIntervalSince1970: $0) },
                lastNotifiedSeq: sqlite3_column_int64(stmt, 14),
                synthesis: synthesis,
                failureReason: optionalText(stmt, index: 16),
                limits: decodeJSON(optionalText(stmt, index: 17), fallback: .defaults, context: "run.limits"),
                security: decodeJSON(
                    optionalText(stmt, index: 18),
                    fallback: RunSecuritySnapshot(confirmMode: "dangerous", agentPermissionMode: "normal", capturedAt: Date(timeIntervalSince1970: 0)),
                    context: "run.security")
            ))
        }
        return result
    }

    func nextRunDisplayIndex() -> Int {
        guard let db else { return 1 }
        var stmt: OpaquePointer?
        var next = 1
        if sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(display_index), 0) + 1 FROM runs;", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                next = Int(sqlite3_column_int(stmt, 0))
            }
        }
        sqlite3_finalize(stmt)
        return next
    }

    /// APPEND-ONLY: the event trail has no update/delete path reachable from
    /// any snapshot routine (retention pruning is a separate explicit call).
    /// Returns the new monotone seq (the --since cursor).
    @discardableResult
    func appendRunEvent(
        runID: String,
        kind: RunEventKind,
        actor: RunActor,
        taskID: String? = nil,
        agentID: String? = nil,
        researchID: String? = nil,
        decisionID: String? = nil,
        outcome: String,
        detail: String = "",
        sourceTitle: String? = nil,
        sourceURL: String? = nil,
        createdAt: Date
    ) -> Int64? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        let sql = """
            INSERT INTO run_events
                (run_id, kind, actor, task_id, agent_id, research_id, decision_id,
                 outcome, detail, source_title, source_url, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log("could not prepare run-event append")
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (runID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (kind.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (actor.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, index: 4, value: taskID)
        bindOptionalText(stmt, index: 5, value: agentID)
        bindOptionalText(stmt, index: 6, value: researchID)
        bindOptionalText(stmt, index: 7, value: decisionID)
        sqlite3_bind_text(stmt, 8, (outcome as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 9, (detail as NSString).utf8String, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, index: 10, value: sourceTitle)
        bindOptionalText(stmt, index: 11, value: sourceURL)
        sqlite3_bind_double(stmt, 12, createdAt.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            log("could not append run event")
            return nil
        }
        return sqlite3_last_insert_rowid(db)
    }

    func loadRunEvents(runID: String, since seq: Int64 = 0, limit: Int = 200, kinds: [RunEventKind]? = nil) -> [RunEvent] {
        guard let db else { return [] }
        var result: [RunEvent] = []
        var stmt: OpaquePointer?
        // The kinds filter lives IN SQL so LIMIT bounds the filtered result
        // set, not the raw scan window (a Swift-side post-filter would make
        // --limit return fewer-than-limit matches and break hasMore/cursors).
        // Kind names come from the RunEventKind enum (injection-safe).
        var sql = """
            SELECT seq, run_id, kind, actor, task_id, agent_id, research_id, decision_id,
                   outcome, detail, source_title, source_url, created_at
            FROM run_events WHERE run_id = ? AND seq > ?
            """
        if let kinds, !kinds.isEmpty {
            let placeholders = kinds.map { _ in "?" }.joined(separator: ", ")
            sql += " AND kind IN (\(placeholders))"
        }
        sql += " ORDER BY seq ASC LIMIT ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log("could not prepare run-event load")
            return []
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (runID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, seq)
        var bindIndex: Int32 = 3
        if let kinds, !kinds.isEmpty {
            for kind in kinds {
                sqlite3_bind_text(stmt, bindIndex, (kind.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
                bindIndex += 1
            }
        }
        sqlite3_bind_int(stmt, bindIndex, Int32(max(1, min(limit, 200))))
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let kindRaw = sqlite3_column_text(stmt, 2),
                  let kind = RunEventKind(rawValue: String(cString: kindRaw)),
                  let actorRaw = sqlite3_column_text(stmt, 3),
                  let actor = RunActor(rawValue: String(cString: actorRaw)),
                  let runIDText = sqlite3_column_text(stmt, 1),
                  let outcome = sqlite3_column_text(stmt, 8) else { continue }
            result.append(RunEvent(
                seq: sqlite3_column_int64(stmt, 0),
                runID: String(cString: runIDText),
                kind: kind,
                actor: actor,
                taskID: optionalText(stmt, index: 4),
                agentID: optionalText(stmt, index: 5),
                researchID: optionalText(stmt, index: 6),
                decisionID: optionalText(stmt, index: 7),
                outcome: String(cString: outcome),
                detail: optionalText(stmt, index: 9) ?? "",
                sourceTitle: optionalText(stmt, index: 10),
                sourceURL: optionalText(stmt, index: 11),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
            ))
        }
        return result
    }

    func runEventCount(runID: String) -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        var count = 0
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM run_events WHERE run_id = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (runID as NSString).utf8String, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int(stmt, 0))
            }
        }
        sqlite3_finalize(stmt)
        return count
    }

    func maxRunEventSeq(runID: String) -> Int64 {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        var maxSeq: Int64 = 0
        if sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(seq), 0) FROM run_events WHERE run_id = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (runID as NSString).utf8String, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) == SQLITE_ROW {
                maxSeq = sqlite3_column_int64(stmt, 0)
            }
        }
        sqlite3_finalize(stmt)
        return maxSeq
    }

    /// Retention: events of runs ended before the cutoff (the ONLY deletion
    /// path — caller emits the audited count). Returns rows removed.
    @discardableResult
    func pruneRunEvents(finishedBefore cutoff: Date) -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        let sql = """
            DELETE FROM run_events WHERE run_id IN (
                SELECT id FROM runs
                WHERE ended_at IS NOT NULL AND ended_at < ?
                  AND status IN ('completed', 'failed', 'cancelled')
            );
            """
        var deleted = 0
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970)
            if sqlite3_step(stmt) == SQLITE_DONE {
                deleted = Int(sqlite3_changes(db))
            }
        }
        sqlite3_finalize(stmt)
        return deleted
    }

    // MARK: Run decisions

    func saveDecision(_ decision: RunDecision) {
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO run_decisions
                (id, run_id, question, options, state, answer, asked_by_agent_id, task_id, asked_at, answered_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log("could not prepare decision save")
            return
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (decision.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (decision.runID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, (decision.question as NSString).utf8String, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, index: 4, value: decision.options)
        sqlite3_bind_text(stmt, 5, (decision.state.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, index: 6, value: decision.answer)
        sqlite3_bind_text(stmt, 7, (decision.askedByAgentID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_null(stmt, 8) // task_id reserved
        sqlite3_bind_double(stmt, 9, decision.askedAt.timeIntervalSince1970)
        bindOptionalDouble(stmt, index: 10, value: decision.answeredAt?.timeIntervalSince1970)
        if sqlite3_step(stmt) != SQLITE_DONE {
            log("could not save decision \(decision.id)")
        }
    }

    func loadDecisions(runID: String) -> [RunDecision] {
        guard let db else { return [] }
        var result: [RunDecision] = []
        var stmt: OpaquePointer?
        let sql = """
            SELECT id, run_id, question, options, state, answer, asked_by_agent_id, asked_at, answered_at
            FROM run_decisions WHERE run_id = ? ORDER BY asked_at;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log("could not prepare decision load")
            return []
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (runID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = sqlite3_column_text(stmt, 0),
                  let runIDText = sqlite3_column_text(stmt, 1),
                  let question = sqlite3_column_text(stmt, 2),
                  let stateRaw = sqlite3_column_text(stmt, 4),
                  let state = DecisionState(rawValue: String(cString: stateRaw)),
                  let askedBy = sqlite3_column_text(stmt, 6) else { continue }
            result.append(RunDecision(
                id: String(cString: id),
                runID: String(cString: runIDText),
                question: String(cString: question),
                options: optionalText(stmt, index: 3),
                state: state,
                answer: optionalText(stmt, index: 5),
                askedByAgentID: String(cString: askedBy),
                askedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)),
                answeredAt: optionalDouble(stmt, index: 8).map { Date(timeIntervalSince1970: $0) }
            ))
        }
        return result
    }

    // MARK: Research releases (metadata only)

    func recordResearchRelease(_ release: ResearchReleaseRecord) {
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO research_releases
                (id, research_id, run_id, task_id, target_agent_id, page_title, page_url, released_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log("could not prepare release record")
            return
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (release.id as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (release.researchID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, index: 3, value: release.runID)
        bindOptionalText(stmt, index: 4, value: release.taskID)
        bindOptionalText(stmt, index: 5, value: release.targetAgentID)
        sqlite3_bind_text(stmt, 6, (release.pageTitle as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, (release.pageURL as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 8, release.releasedAt.timeIntervalSince1970)
        if sqlite3_step(stmt) != SQLITE_DONE {
            log("could not record research release \(release.id)")
        }
    }

    func loadResearchReleases(runID: String? = nil) -> [ResearchReleaseRecord] {
        guard let db else { return [] }
        var result: [ResearchReleaseRecord] = []
        var stmt: OpaquePointer?
        let sql: String
        if runID != nil {
            sql = "SELECT id, research_id, run_id, task_id, target_agent_id, page_title, page_url, released_at FROM research_releases WHERE run_id = ? ORDER BY released_at;"
        } else {
            sql = "SELECT id, research_id, run_id, task_id, target_agent_id, page_title, page_url, released_at FROM research_releases ORDER BY released_at;"
        }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            log("could not prepare release load")
            return []
        }
        defer { sqlite3_finalize(stmt) }
        if let runID {
            sqlite3_bind_text(stmt, 1, (runID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = sqlite3_column_text(stmt, 0),
                  let researchID = sqlite3_column_text(stmt, 1),
                  let title = sqlite3_column_text(stmt, 5),
                  let url = sqlite3_column_text(stmt, 6) else { continue }
            result.append(ResearchReleaseRecord(
                id: String(cString: id),
                researchID: String(cString: researchID),
                runID: optionalText(stmt, index: 2),
                taskID: optionalText(stmt, index: 3),
                targetAgentID: optionalText(stmt, index: 4),
                pageTitle: String(cString: title),
                pageURL: String(cString: url),
                releasedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
            ))
        }
        return result
    }

    // MARK: Projects

    func loadProjects() -> [Project] {
        guard let db else { return [] }
        var result: [Project] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, name, path FROM projects ORDER BY sort_order;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = sqlite3_column_text(stmt, 0),
                      let name = sqlite3_column_text(stmt, 1),
                      let path = sqlite3_column_text(stmt, 2) else { continue }
                result.append(Project(
                    id: String(cString: id),
                    name: String(cString: name),
                    path: String(cString: path)
                ))
            }
        }
        sqlite3_finalize(stmt)
        return result
    }

    func addProject(_ project: Project) {
        guard let db else { return }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin add-project transaction")
            return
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
            return
        }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log("add project failed")
    }

    /// Removes the registry entry (and clears the current pointer when it
    /// points at this project) in ONE transaction. Never touches the folder.
    func forgetProject(id: String) {
        guard let db else { return }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin forget-project transaction")
            return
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
            return
        }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log("forget project failed")
    }

    func currentProjectID() -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        var value: String?
        if sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'current_project';", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) {
                value = String(cString: text)
            }
        }
        sqlite3_finalize(stmt)
        return value
    }

    func setCurrentProject(id: String?) {
        guard let db else { return }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            log("could not begin set-current transaction")
            return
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
            return
        }
        sqlite3_exec(db, "ROLLBACK TRANSACTION;", nil, nil, nil)
        log("set current project failed")
    }
}
