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
        createTable()
    }

    private static func defaultURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("PaintADE", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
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

    private func createTable() {
        guard let db else { return }
        let sql = """
            CREATE TABLE IF NOT EXISTS windows (
                sort_order INTEGER PRIMARY KEY,
                provider   TEXT NOT NULL,
                name       TEXT NOT NULL,
                x          REAL NOT NULL,
                y          REAL NOT NULL,
                width      REAL NOT NULL,
                height     REAL NOT NULL
            );
            """
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            log("could not create table")
        }
    }

    func loadWindows() -> [StoredWindow] {
        guard let db else { return [] }
        var result: [StoredWindow] = []
        var stmt: OpaquePointer?
        let sql = "SELECT provider, name, x, y, width, height FROM windows ORDER BY sort_order;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let providerText = sqlite3_column_text(stmt, 0),
                      let nameText = sqlite3_column_text(stmt, 1) else {
                    log("skipping malformed row (NULL text column)")
                    continue
                }
                result.append(
                    StoredWindow(
                        providerID: String(cString: providerText),
                        name: String(cString: nameText),
                        x: sqlite3_column_double(stmt, 2),
                        y: sqlite3_column_double(stmt, 3),
                        width: sqlite3_column_double(stmt, 4),
                        height: sqlite3_column_double(stmt, 5)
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
        let sql = "INSERT INTO windows (sort_order, provider, name, x, y, width, height) VALUES (?, ?, ?, ?, ?, ?, ?);"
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

    private func log(_ message: String) {
        let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? "database not open"
        print("[Store] \(message) (\(detail))")
    }
}
