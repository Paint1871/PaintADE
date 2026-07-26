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
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("PaintADE", isDirectory: true)
        // Owner-only: layout, tasks and the bridge token live under here.
        BridgeFilePermissions.ensureRestrictedDirectory(dir)
        return dir.appendingPathComponent("sessions.db")
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    private func openDatabase() {
        let path = databaseURL.path
        if sqlite3_open(path, &db) != SQLITE_OK {
            log("could not open database at \(path)")
            db = nil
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
                next_step   TEXT,
                retry_count INTEGER NOT NULL DEFAULT 0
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
        let sql = "SELECT id, url, title, source_name, x, y, width, height, world_x, world_y, world_width, world_height FROM browser_cards ORDER BY sort_order;"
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
                    worldHeight: optionalDouble(stmt, index: 11)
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
        let sql = "INSERT INTO browser_cards (id, url, title, source_name, x, y, width, height, world_x, world_y, world_width, world_height, sort_order) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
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
                   target_agent_id, source_agent_id, expected_output, result, next_step, retry_count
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
                activity.nextStep = optionalText(stmt, index: 11)
                activity.retryCount = Int(sqlite3_column_int(stmt, 12))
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
                 target_agent_id, source_agent_id, expected_output, result, next_step, retry_count)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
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
                bindOptionalText(stmt, index: 12, value: activity.nextStep)
                sqlite3_bind_int(stmt, 13, Int32(activity.retryCount))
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

    private func log(_ message: String) {
        let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? "database not open"
        print("[Store] \(message) (\(detail))")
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
