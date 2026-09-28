//! Schema, inbox CAS, layout, and retention contracts for paintade-core.

use std::fs;
use std::path::Path;

use paintade_core::{
    is_self_send, prepare_message, unix_now, AuditRetentionPolicy, ConfirmationCoordinator,
    MessageOrigin, MessageTarget, PeerError, PeerMemoryEntry, PeerMemoryScope, PeerMessage,
    PeerMessageQuery, PeerMessageStatus, PeerStoreOutcome, Project, SessionStore, StorageRetention,
    StoreError, StoredBrowser, StoredWindow, CURRENT_SCHEMA_VERSION, INBOX_WAKEUP,
    LAYOUT_SAVE_DEBOUNCE_MS,
};
use sqlx::sqlite::{SqliteConnectOptions, SqliteJournalMode};
use sqlx::{Connection, Row, SqliteConnection};
use tempfile::TempDir;

fn db_path(dir: &TempDir, name: &str) -> std::path::PathBuf {
    dir.path().join(name)
}

fn message(id: &str, status: PeerMessageStatus, sender: Option<&str>) -> PeerMessage {
    PeerMessage {
        id: id.to_string(),
        sender_agent_id: sender.map(str::to_string),
        sender_name: if sender.is_none() {
            "user".to_string()
        } else {
            "Sender".to_string()
        },
        target_agent_id: "target".to_string(),
        target_name: "Target".to_string(),
        body: "Inspect the project".to_string(),
        conversation_id: Some("thread-1".to_string()),
        reply_to_id: None,
        status,
        created_at: 1_000.0 + id.len() as f64,
        delivered_at: None,
        inbox_read_at: None,
        completed_at: None,
        error: None,
    }
}

async fn exec_sql(path: &Path, statements: &[&str]) {
    let options = SqliteConnectOptions::new()
        .filename(path)
        .create_if_missing(true)
        .journal_mode(SqliteJournalMode::Delete);
    let mut conn = SqliteConnection::connect_with(&options).await.unwrap();
    for sql in statements {
        sqlx::query(sql).execute(&mut conn).await.unwrap();
    }
    conn.close().await.unwrap();
}

async fn pragma_i32(path: &Path, sql: &str) -> i32 {
    let options = SqliteConnectOptions::new()
        .filename(path)
        .create_if_missing(false)
        .read_only(true)
        .journal_mode(SqliteJournalMode::Delete);
    let mut conn = SqliteConnection::connect_with(&options).await.unwrap();
    let row = sqlx::query(sql).fetch_one(&mut conn).await.unwrap();
    let value = row.try_get::<i32, _>(0).unwrap();
    conn.close().await.unwrap();
    value
}

async fn pragma_text(path: &Path, sql: &str) -> String {
    let options = SqliteConnectOptions::new()
        .filename(path)
        .create_if_missing(false)
        .read_only(true)
        .journal_mode(SqliteJournalMode::Delete);
    let mut conn = SqliteConnection::connect_with(&options).await.unwrap();
    let row = sqlx::query(sql).fetch_one(&mut conn).await.unwrap();
    let value: String = row.try_get(0).unwrap();
    conn.close().await.unwrap();
    value
}

async fn table_sql(path: &Path, name: &str) -> Option<String> {
    let options = SqliteConnectOptions::new()
        .filename(path)
        .create_if_missing(false)
        .read_only(true)
        .journal_mode(SqliteJournalMode::Delete);
    let mut conn = SqliteConnection::connect_with(&options).await.unwrap();
    let row = sqlx::query("SELECT sql FROM sqlite_master WHERE name = ? LIMIT 1;")
        .bind(name)
        .fetch_optional(&mut conn)
        .await
        .unwrap();
    let sql = row.map(|row| row.try_get::<String, _>(0).unwrap());
    conn.close().await.unwrap();
    sql
}

#[tokio::test]
async fn golden_v12_journal_mode_is_delete() {
    let dir = TempDir::new().unwrap();
    let path = db_path(&dir, "sessions.db");
    let store = SessionStore::open(&path).await;
    assert!(store.is_operational().await);
    assert_eq!(
        store.schema_version().await.unwrap(),
        CURRENT_SCHEMA_VERSION
    );
    store.close().await;
    assert_eq!(
        pragma_text(&path, "PRAGMA journal_mode;")
            .await
            .to_lowercase(),
        "delete"
    );
    assert!(!path.with_file_name("sessions.db-wal").exists());
    assert!(!path.with_file_name("sessions.db-shm").exists());
}

/// The host drives store calls through `block_on` while its runtime workers
/// may be parked (`host_block_on` blocks them). A sqlx pool returned each
/// connection via a task spawned on that runtime, so with no free worker the
/// single connection stayed checked out and the next call waited out the
/// acquire timeout — the bridge stalls and `unavailable` peer sends. The
/// owned connection needs no runtime worker between calls.
#[test]
fn back_to_back_calls_do_not_need_a_free_runtime_worker() {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
        .unwrap();
    let dir = TempDir::new().unwrap();
    let path = db_path(&dir, "sessions.db");
    let store = runtime.block_on(SessionStore::open(&path));
    assert!(store.is_operational_now());
    // Park the only worker with a blocking wait, like `host_block_on` does.
    let (release, parked) = std::sync::mpsc::channel::<()>();
    runtime.spawn(async move {
        let _ = parked.recv_timeout(std::time::Duration::from_secs(20));
    });
    std::thread::sleep(std::time::Duration::from_millis(100));
    let started = std::time::Instant::now();
    for _ in 0..4 {
        assert!(runtime.block_on(store.load_projects()).is_ok());
        assert!(runtime.block_on(store.load_windows()).is_ok());
    }
    assert!(
        started.elapsed() < std::time::Duration::from_secs(2),
        "store calls queued behind a parked runtime worker: {:?}",
        started.elapsed()
    );
    release.send(()).unwrap();
    runtime.block_on(store.close());
}

#[tokio::test]
async fn wal_mode_file_is_healed_back_to_delete() {
    // Journal mode persists in the DB header (bytes 18-19: 0x02 = WAL). A
    // file flipped to WAL by a foreign or experimental open must still open:
    // the journal_mode=delete pragma on connect converts it back. A read-only
    // validation connection would fail with SQLITE_IOERR_LOCK instead.
    let dir = TempDir::new().unwrap();
    let path = db_path(&dir, "sessions.db");
    let store = SessionStore::open(&path).await;
    assert!(store.is_operational().await);
    store.close().await;

    let wal_options = SqliteConnectOptions::new()
        .filename(&path)
        .create_if_missing(false)
        .journal_mode(SqliteJournalMode::Wal);
    let conn = SqliteConnection::connect_with(&wal_options).await.unwrap();
    conn.close().await.unwrap();
    let header = fs::read(&path).unwrap();
    assert_eq!(&header[18..20], &[2, 2], "file should be in WAL mode");

    let store = SessionStore::open(&path).await;
    assert!(store.is_operational().await);
    assert_eq!(
        store.schema_version().await.unwrap(),
        CURRENT_SCHEMA_VERSION
    );
    assert_eq!(store.load_windows().await.unwrap().len(), 0);
    store.close().await;

    assert_eq!(
        pragma_text(&path, "PRAGMA journal_mode;")
            .await
            .to_lowercase(),
        "delete"
    );
    assert!(!path.with_file_name("sessions.db-wal").exists());
    assert!(!path.with_file_name("sessions.db-shm").exists());
}

#[tokio::test]
async fn future_schema_writes_zero_bytes() {
    let dir = TempDir::new().unwrap();
    let path = db_path(&dir, "future.db");
    let store = SessionStore::open(&path).await;
    assert!(store.is_operational().await);
    store.close().await;
    exec_sql(&path, &["PRAGMA user_version = 13;"]).await;
    let before = fs::read(&path).unwrap();
    let rejected = SessionStore::open(&path).await;
    assert!(!rejected.is_operational().await);
    assert_eq!(
        rejected.initialization_error().await,
        Some(StoreError::Migration)
    );
    rejected.close().await;
    let after = fs::read(&path).unwrap();
    assert_eq!(before, after);
    assert_eq!(pragma_i32(&path, "PRAGMA user_version;").await, 13);
}

/// A file that already occupies the database path but is not a readable
/// SQLite database — empty or garbage — is corruption, not a fresh start:
/// the store fails closed and the file stays untouched instead of being
/// silently re-initialized over lost state.
#[tokio::test]
async fn existing_non_sqlite_file_fails_closed() {
    let dir = TempDir::new().unwrap();
    for (name, bytes) in [
        (
            "garbage.db",
            b"this is not a sqlite database file".as_slice(),
        ),
        ("empty.db", b"".as_slice()),
    ] {
        let path = db_path(&dir, name);
        fs::write(&path, bytes).unwrap();
        let store = SessionStore::open(&path).await;
        assert!(!store.is_operational().await, "{name} must not open");
        assert_eq!(
            store.initialization_error().await,
            Some(StoreError::Unavailable),
            "{name} must fail closed"
        );
        store.close().await;
        assert_eq!(fs::read(&path).unwrap(), bytes, "{name} must be untouched");
    }
}

#[tokio::test]
async fn v12_missing_column_is_untouched_and_fail_closed() {
    let dir = TempDir::new().unwrap();
    let path = db_path(&dir, "missing-column.db");
    let store = SessionStore::open(&path).await;
    assert!(store.is_operational().await);
    store.close().await;
    exec_sql(
        &path,
        &[
            "ALTER TABLE windows RENAME TO windows_backup;",
            r#"
            CREATE TABLE windows (
                sort_order INTEGER PRIMARY KEY,
                provider TEXT NOT NULL,
                name TEXT NOT NULL,
                x REAL NOT NULL,
                y REAL NOT NULL,
                width REAL NOT NULL,
                height REAL NOT NULL,
                workspace TEXT,
                world_x REAL,
                world_y REAL,
                world_width REAL,
                id TEXT
            );
            "#,
            "DROP TABLE windows_backup;",
            "PRAGMA user_version = 12;",
        ],
    )
    .await;
    let before = fs::read(&path).unwrap();
    let rejected = SessionStore::open(&path).await;
    assert!(!rejected.is_operational().await);
    assert_eq!(
        rejected.initialization_error().await,
        Some(StoreError::Migration)
    );
    rejected.close().await;
    assert_eq!(fs::read(&path).unwrap(), before);
}

#[tokio::test]
async fn historic_v0_empty_and_v0_row_migrate_to_v12() {
    let dir = TempDir::new().unwrap();
    let empty = db_path(&dir, "empty.db");
    let store = SessionStore::open(&empty).await;
    assert!(store.is_operational().await);
    assert_eq!(store.schema_version().await.unwrap(), 12);
    assert!(store.load_windows().await.unwrap().is_empty());
    store.close().await;

    let historic = db_path(&dir, "v0.db");
    exec_sql(
        &historic,
        &[
            r#"
            CREATE TABLE windows (
                sort_order INTEGER PRIMARY KEY,
                provider TEXT NOT NULL,
                name TEXT NOT NULL,
                x REAL NOT NULL,
                y REAL NOT NULL,
                width REAL NOT NULL,
                height REAL NOT NULL
            );
            "#,
            "INSERT INTO windows VALUES (0, 'codex', 'Chase', 10, 20, 600, 400);",
            "PRAGMA user_version = 0;",
        ],
    )
    .await;
    let migrated = SessionStore::open(&historic).await;
    assert!(migrated.is_operational().await);
    assert_eq!(migrated.schema_version().await.unwrap(), 12);
    let windows = migrated.load_windows().await.unwrap();
    assert_eq!(windows[0].name, "Chase");
    assert!(table_sql(&historic, "peer_messages").await.is_some());
    migrated.close().await;
}

#[tokio::test]
async fn historic_v5_migrates_to_v12_keeping_rows() {
    let dir = TempDir::new().unwrap();
    let path = db_path(&dir, "v5.db");
    exec_sql(
        &path,
        &[
            r#"
            CREATE TABLE windows (
                sort_order INTEGER PRIMARY KEY,
                provider TEXT NOT NULL,
                name TEXT NOT NULL,
                x REAL NOT NULL,
                y REAL NOT NULL,
                width REAL NOT NULL,
                height REAL NOT NULL,
                workspace TEXT,
                world_x REAL,
                world_y REAL,
                world_width REAL,
                world_height REAL,
                id TEXT
            );
            "#,
            r#"
            CREATE TABLE projects (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                path TEXT NOT NULL UNIQUE,
                sort_order INTEGER NOT NULL
            );
            "#,
            "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);",
            r#"
            CREATE TABLE browser_cards (
                id TEXT PRIMARY KEY,
                url TEXT NOT NULL,
                title TEXT NOT NULL,
                source_name TEXT,
                x REAL NOT NULL,
                y REAL NOT NULL,
                width REAL NOT NULL,
                height REAL NOT NULL,
                world_x REAL,
                world_y REAL,
                world_width REAL,
                world_height REAL,
                sort_order INTEGER NOT NULL
            );
            "#,
            "CREATE TABLE runs (id TEXT PRIMARY KEY, payload TEXT);",
            "INSERT INTO runs VALUES ('legacy-1', 'historical');",
            "INSERT INTO windows (sort_order, provider, name, x, y, width, height, id) VALUES (0, 'codex', 'Rumi', 1, 2, 3, 4, 'agent-v5');",
            "INSERT INTO browser_cards (id, url, title, x, y, width, height, sort_order) VALUES ('browser-v5', 'https://example.com', 'Example', 5, 6, 7, 8, 0);",
            "PRAGMA user_version = 5;",
        ],
    )
    .await;
    let store = SessionStore::open(&path).await;
    assert!(store.is_operational().await);
    assert_eq!(store.schema_version().await.unwrap(), 12);
    assert_eq!(
        store.load_windows().await.unwrap()[0].id.as_deref(),
        Some("agent-v5")
    );
    assert_eq!(store.load_browsers().await.unwrap()[0].id, "browser-v5");
    store.close().await;
    assert!(table_sql(&path, "peer_messages")
        .await
        .unwrap()
        .contains("inbox_read_at"));
    assert!(table_sql(&path, "runs").await.unwrap().contains("payload"));
}

#[tokio::test]
async fn historic_v11_adds_inbox_read_at() {
    let dir = TempDir::new().unwrap();
    let path = db_path(&dir, "v11.db");
    exec_sql(
        &path,
        &[
            r#"
            CREATE TABLE windows (
                sort_order INTEGER PRIMARY KEY,
                provider TEXT NOT NULL,
                name TEXT NOT NULL,
                x REAL NOT NULL,
                y REAL NOT NULL,
                width REAL NOT NULL,
                height REAL NOT NULL,
                workspace TEXT,
                world_x REAL,
                world_y REAL,
                world_width REAL,
                world_height REAL,
                id TEXT
            );
            "#,
            "CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT NOT NULL, path TEXT NOT NULL UNIQUE, sort_order INTEGER NOT NULL);",
            "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);",
            r#"
            CREATE TABLE browser_cards (
                id TEXT PRIMARY KEY, url TEXT NOT NULL, title TEXT NOT NULL, source_name TEXT,
                x REAL NOT NULL, y REAL NOT NULL, width REAL NOT NULL, height REAL NOT NULL,
                world_x REAL, world_y REAL, world_width REAL, world_height REAL, sort_order INTEGER NOT NULL
            );
            "#,
            r#"
            CREATE TABLE peer_messages (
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
                completed_at REAL,
                error TEXT
            );
            "#,
            r#"
            CREATE TABLE peer_memory (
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
            "#,
            "INSERT INTO peer_messages (id, sender_name, target_agent_id, target_name, body, status, created_at) VALUES ('m1', 'Sender', 'target', 'Target', 'hello', 'queued', 1000);",
            "PRAGMA user_version = 11;",
        ],
    )
    .await;
    let store = SessionStore::open(&path).await;
    assert!(store.is_operational().await);
    let loaded = store.load_peer_message("m1").await.unwrap().unwrap();
    assert_eq!(loaded.body, "hello");
    assert!(loaded.inbox_read_at.is_none());
    store.close().await;
}

#[tokio::test]
async fn inbox_batch_cas_and_late_wake_cannot_regress() {
    let dir = TempDir::new().unwrap();
    let store = SessionStore::open(db_path(&dir, "inbox.db")).await;
    for id in ["one", "two", "three"] {
        assert!(
            store
                .save_peer_message(&message(id, PeerMessageStatus::Queued, Some("sender")))
                .await
        );
    }
    let candidates = store
        .load_peer_messages(&PeerMessageQuery {
            target_agent_id: Some("target".into()),
            limit: Some(2),
            unread_only: true,
            non_terminal_only: true,
            ..PeerMessageQuery::default()
        })
        .await
        .unwrap();
    let pulled = store
        .mark_peer_inbox_read(
            "target",
            &candidates.iter().map(|m| m.id.clone()).collect::<Vec<_>>(),
        )
        .await
        .unwrap();
    assert_eq!(
        pulled.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
        ["one", "two"]
    );
    assert!(pulled
        .iter()
        .all(|m| m.status == PeerMessageStatus::Delivered && m.inbox_read_at.is_some()));
    let unread = store
        .load_peer_messages(&PeerMessageQuery {
            target_agent_id: Some("target".into()),
            unread_only: true,
            non_terminal_only: true,
            ..PeerMessageQuery::default()
        })
        .await
        .unwrap();
    assert_eq!(
        unread.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
        ["three"]
    );
    assert_eq!(
        store
            .load_peer_message("three")
            .await
            .unwrap()
            .unwrap()
            .status,
        PeerMessageStatus::Queued
    );
    assert!(
        !store
            .update_peer_message(
                "one",
                PeerMessageStatus::Queued,
                None,
                None,
                None,
                Some(paintade_core::WAKE_FAILURE_MESSAGE),
                PeerMessageStatus::Queued,
                true,
            )
            .await
    );
    assert_eq!(
        store
            .load_peer_message("one")
            .await
            .unwrap()
            .unwrap()
            .status,
        PeerMessageStatus::Delivered
    );
    assert!(
        store
            .update_peer_message(
                "one",
                PeerMessageStatus::Processing,
                None,
                None,
                None,
                None,
                PeerMessageStatus::Delivered,
                false,
            )
            .await
    );
    assert_eq!(
        store
            .load_peer_message("one")
            .await
            .unwrap()
            .unwrap()
            .status,
        PeerMessageStatus::Processing
    );
    store.close().await;
}

#[tokio::test]
async fn user_dump_does_not_mark_read() {
    let dir = TempDir::new().unwrap();
    let store = SessionStore::open(db_path(&dir, "dump.db")).await;
    for index in 1..=6 {
        let mut row = message(
            &format!("{index:02}"),
            PeerMessageStatus::Complete,
            Some("sender"),
        );
        if index == 6 {
            row.status = PeerMessageStatus::Queued;
        }
        assert!(store.save_peer_message(&row).await, "{}", row.id);
    }
    let newest = store
        .load_peer_messages(&PeerMessageQuery {
            target_agent_id: Some("target".into()),
            limit: Some(2),
            newest_first: true,
            ..PeerMessageQuery::default()
        })
        .await
        .unwrap();
    assert_eq!(
        newest.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
        ["06", "05"]
    );
    let still_unread = store.load_peer_message("06").await.unwrap().unwrap();
    assert!(still_unread.inbox_read_at.is_none());
    assert_eq!(still_unread.status, PeerMessageStatus::Queued);
    store.close().await;
}

/// The bridge consumes only the ids it can encode — `mark_peer_inbox_read`
/// is the exact-set counterpart to `pull_peer_inbox`'s query-based pull.
#[tokio::test]
async fn mark_peer_inbox_read_consumes_exactly_the_selected_rows() {
    let dir = TempDir::new().unwrap();
    let store = SessionStore::open(db_path(&dir, "mark-inbox.db")).await;
    for id in ["one", "two", "three"] {
        assert!(
            store
                .save_peer_message(&message(id, PeerMessageStatus::Queued, Some("sender")))
                .await
        );
    }
    // Rows addressed to another agent are never consumed.
    let foreign = store
        .mark_peer_inbox_read("other-agent", &["one".to_string()])
        .await
        .unwrap();
    assert!(foreign.is_empty());
    assert!(store
        .load_peer_message("one")
        .await
        .unwrap()
        .unwrap()
        .inbox_read_at
        .is_none());

    let marked = store
        .mark_peer_inbox_read("target", &["one".to_string(), "two".to_string()])
        .await
        .unwrap();
    assert_eq!(
        marked.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
        ["one", "two"]
    );
    assert!(marked
        .iter()
        .all(|m| m.status == PeerMessageStatus::Delivered && m.inbox_read_at.is_some()));
    // Rows outside the selection stay queued and unread.
    let three = store.load_peer_message("three").await.unwrap().unwrap();
    assert_eq!(three.status, PeerMessageStatus::Queued);
    assert!(three.inbox_read_at.is_none());
    // Re-marking a consumed row returns nothing — no double delivery.
    let again = store
        .mark_peer_inbox_read("target", &["one".to_string()])
        .await
        .unwrap();
    assert!(again.is_empty());
    store.close().await;
}

/// An agent inbox pull must never list or consume user-origin rows — a queued
/// user task is typed into the terminal by the delivery path and its flush
/// callback owns the delivered transition.
#[tokio::test]
async fn agent_inbox_pull_never_consumes_user_origin_rows() {
    let dir = TempDir::new().unwrap();
    let store = SessionStore::open(db_path(&dir, "agent-origin.db")).await;
    // A user task still waiting for a prompt and a peer task in the same inbox.
    assert!(
        store
            .save_peer_message(&message("user-task", PeerMessageStatus::Queued, None))
            .await
    );
    assert!(
        store
            .save_peer_message(&message(
                "peer-task",
                PeerMessageStatus::Queued,
                Some("sender")
            ))
            .await
    );

    // The pull query only surfaces agent-originated rows.
    let visible = store
        .load_peer_messages(&PeerMessageQuery {
            target_agent_id: Some("target".into()),
            unread_only: true,
            non_terminal_only: true,
            agent_origin_only: true,
            ..PeerMessageQuery::default()
        })
        .await
        .unwrap();
    assert_eq!(
        visible.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
        ["peer-task"]
    );

    // Even an explicit id selection cannot consume the user row.
    let pulled = store
        .mark_peer_inbox_read(
            "target",
            &["user-task".to_string(), "peer-task".to_string()],
        )
        .await
        .unwrap();
    assert_eq!(
        pulled.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
        ["peer-task"]
    );

    let user_row = store.load_peer_message("user-task").await.unwrap().unwrap();
    assert_eq!(user_row.status, PeerMessageStatus::Queued);
    assert!(user_row.inbox_read_at.is_none());
    let peer_row = store.load_peer_message("peer-task").await.unwrap().unwrap();
    assert_eq!(peer_row.status, PeerMessageStatus::Delivered);
    assert!(peer_row.inbox_read_at.is_some());
    store.close().await;
}

#[tokio::test]
async fn self_send_is_rejected_and_user_is_never_self_send() {
    assert!(is_self_send(Some("nemi-id"), "Nemi", "nemi-id", "Nemi"));
    assert!(is_self_send(Some("nemi-id"), "Nemi", "other-id", "nemi"));
    // Unicode-aware name match — `caseInsensitiveCompare` parity, ASCII-only
    // comparison would miss Ö/ö.
    assert!(is_self_send(Some("mob-id"), "Möbius", "other-id", "möbius"));
    assert!(!is_self_send(Some("nemi-id"), "Nemi", "keno-id", "Keno"));
    assert!(!is_self_send(None, "user", "nemi-id", "Nemi"));
}

#[tokio::test]
async fn prepare_message_rejects_self_send_by_id_or_name() {
    fn target<'a>(id: &'a str, name: &'a str) -> MessageTarget<'a> {
        MessageTarget {
            id,
            name,
            provider: "codex",
        }
    }
    let origin = || MessageOrigin::Agent {
        id: "nemi-id".to_string(),
        name: "Nemi".to_string(),
    };
    // Same id — rejected.
    assert!(matches!(
        prepare_message(target("nemi-id", "Nemi"), "hi", None, None, &origin()),
        Err(PeerError::InvalidArgs(_))
    ));
    // Different id but same display name — rejected (Swift isSelfSend parity;
    // only reachable if a duplicate name slipped past spawn dedup).
    assert!(matches!(
        prepare_message(target("other-id", "nemi"), "hi", None, None, &origin()),
        Err(PeerError::InvalidArgs(_))
    ));
    // A genuinely different agent — allowed.
    assert!(prepare_message(target("keno-id", "Keno"), "hi", None, None, &origin()).is_ok());
    // User origin is never a self-send.
    assert!(prepare_message(
        target("nemi-id", "Nemi"),
        "hi",
        None,
        None,
        &MessageOrigin::User
    )
    .is_ok());
}

#[tokio::test]
async fn save_peer_message_is_idempotent_only_for_the_same_fact() {
    let dir = TempDir::new().unwrap();
    let store = SessionStore::open(db_path(&dir, "idem.db")).await;
    let original = message("same", PeerMessageStatus::Queued, Some("sender"));
    assert!(store.save_peer_message(&original).await);
    assert!(store.save_peer_message(&original).await);
    let mut different = original.clone();
    different.body = "different body".into();
    assert!(!store.save_peer_message(&different).await);
    assert_eq!(
        store.load_peer_message("same").await.unwrap(),
        Some(original)
    );
    store.close().await;
}

#[tokio::test]
async fn complete_cas_miss_is_conflict_unless_already_requested() {
    let delivered = message("cas", PeerMessageStatus::Delivered, Some("sender"));
    match PeerStoreOutcome::update_miss(true, Some(&delivered), PeerMessageStatus::Complete) {
        Err(PeerError::Conflict(_)) => {}
        other => panic!("expected conflict, got {other:?}"),
    }
    let mut complete = message("cas", PeerMessageStatus::Complete, Some("sender"));
    complete.inbox_read_at = Some(1.0);
    match PeerStoreOutcome::update_miss(true, Some(&complete), PeerMessageStatus::Complete) {
        Ok(current) => assert_eq!(current.status, PeerMessageStatus::Complete),
        other => panic!("expected success, got {other:?}"),
    }
    match PeerStoreOutcome::update_miss(false, Some(&delivered), PeerMessageStatus::Complete) {
        Err(PeerError::Persistence) => {}
        other => panic!("expected persistence, got {other:?}"),
    }
    assert_eq!(PeerStoreOutcome::load_miss(true), PeerError::NotFound);
    assert_eq!(PeerStoreOutcome::load_miss(false), PeerError::Persistence);
}

#[tokio::test]
async fn after_user_direct_delivery_marks_delivered_and_read() {
    let dir = TempDir::new().unwrap();
    let store = SessionStore::open(db_path(&dir, "direct.db")).await;
    let queued = message("direct", PeerMessageStatus::Queued, None);
    assert!(store.save_peer_message(&queued).await);
    let delivered = store
        .after_user_direct_delivery("direct", 3_000.0)
        .await
        .unwrap();
    assert_eq!(delivered.status, PeerMessageStatus::Delivered);
    assert_eq!(delivered.delivered_at, Some(3_000.0));
    assert_eq!(delivered.inbox_read_at, Some(3_000.0));
    store.close().await;
}

/// `apply_wake_failure` returns `Some` only when the annotate actually ran:
/// a read, running, terminal, or missing row comes back as `None` untouched.
/// Callers emit the returned row with `prior = Queued` — an unchanged
/// terminal row handed back here would re-announce a transition that already
/// fired (duplicate OS notification and spoken line).
#[tokio::test]
async fn apply_wake_failure_only_returns_rows_it_annotated() {
    let dir = TempDir::new().unwrap();
    let store = SessionStore::open(db_path(&dir, "wake.db")).await;
    // Eligible: still queued and unread — annotated, stays queued.
    let queued = message("wake-queued", PeerMessageStatus::Queued, None);
    assert!(store.save_peer_message(&queued).await);
    let annotated = store
        .apply_wake_failure("wake-queued")
        .await
        .unwrap()
        .expect("queued unread row is annotated");
    assert_eq!(annotated.status, PeerMessageStatus::Queued);
    assert_eq!(
        annotated.error.as_deref(),
        Some(paintade_core::WAKE_FAILURE_MESSAGE)
    );
    // Delivered + read — the raced row the flush callback must not touch.
    let mut read = message("wake-read", PeerMessageStatus::Delivered, None);
    read.delivered_at = Some(1_900.0);
    read.inbox_read_at = Some(2_000.0);
    assert!(store.save_peer_message(&read).await);
    assert!(store
        .apply_wake_failure("wake-read")
        .await
        .unwrap()
        .is_none());
    // Queued but already read — exercises the `inbox_read_at` clause alone.
    let mut queued_read = message("wake-qread", PeerMessageStatus::Queued, None);
    queued_read.inbox_read_at = Some(2_000.0);
    assert!(store.save_peer_message(&queued_read).await);
    assert!(store
        .apply_wake_failure("wake-qread")
        .await
        .unwrap()
        .is_none());
    // Terminal — the double-announce regression case.
    let mut terminal = message("wake-terminal", PeerMessageStatus::Complete, None);
    terminal.inbox_read_at = Some(2_000.0);
    terminal.completed_at = Some(2_100.0);
    assert!(store.save_peer_message(&terminal).await);
    assert!(store
        .apply_wake_failure("wake-terminal")
        .await
        .unwrap()
        .is_none());
    assert!(store
        .apply_wake_failure("wake-missing")
        .await
        .unwrap()
        .is_none());
    // The raced rows were left untouched.
    let terminal_row = store
        .load_peer_message("wake-terminal")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(terminal_row.status, PeerMessageStatus::Complete);
    assert!(terminal_row.error.is_none());
    let read_row = store.load_peer_message("wake-read").await.unwrap().unwrap();
    assert_eq!(read_row.status, PeerMessageStatus::Delivered);
    assert!(read_row.error.is_none());
    store.close().await;
}

#[tokio::test]
async fn layout_save_is_one_transaction() {
    let dir = TempDir::new().unwrap();
    let store = SessionStore::open(db_path(&dir, "layout.db")).await;
    let window = StoredWindow {
        provider_id: "codex".into(),
        name: "Chase".into(),
        x: 10.0,
        y: 20.0,
        width: 600.0,
        height: 400.0,
        workspace: Some("/tmp".into()),
        world_x: None,
        world_y: None,
        world_width: None,
        world_height: None,
        id: Some("agent-1".into()),
    };
    let browser = StoredBrowser {
        id: "browser-1".into(),
        url: "https://example.com".into(),
        title: "Example".into(),
        source_name: Some("Chase".into()),
        x: 30.0,
        y: 40.0,
        width: 700.0,
        height: 500.0,
        world_x: None,
        world_y: None,
        world_width: None,
        world_height: None,
        is_local_preview: false,
    };
    store
        .save_layout(
            std::slice::from_ref(&window),
            std::slice::from_ref(&browser),
        )
        .await
        .unwrap();
    let duplicate = StoredBrowser {
        id: "browser-1".into(),
        ..browser.clone()
    };
    let new_window = StoredWindow {
        name: "Keno".into(),
        id: Some("agent-2".into()),
        ..window.clone()
    };
    assert!(store
        .save_layout(&[new_window], &[browser.clone(), duplicate])
        .await
        .is_err());
    let windows = store.load_windows().await.unwrap();
    let browsers = store.load_browsers().await.unwrap();
    assert_eq!(windows[0].id.as_deref(), Some("agent-1"));
    assert_eq!(browsers[0].id, "browser-1");
    assert_eq!(LAYOUT_SAVE_DEBOUNCE_MS, 400);
    store.close().await;
}

#[tokio::test]
async fn retention_only_deletes_terminal_old_rows() {
    let dir = TempDir::new().unwrap();
    let store = SessionStore::open(db_path(&dir, "retention.db")).await;
    let now = 2_000_000_000.0;
    let old = now - StorageRetention::TERMINAL_PEER_MESSAGE_MAX_AGE_SECS - 1.0;
    let mut old_complete = message("old-complete", PeerMessageStatus::Complete, Some("sender"));
    old_complete.created_at = old;
    old_complete.delivered_at = Some(old);
    old_complete.inbox_read_at = Some(old);
    old_complete.completed_at = Some(old);
    let mut old_queued = message("old-queued", PeerMessageStatus::Queued, Some("sender"));
    old_queued.created_at = old;
    old_queued.body = "keep active body".into();
    assert!(store.save_peer_message(&old_complete).await);
    assert!(store.save_peer_message(&old_queued).await);
    let old_memory_date = now - StorageRetention::MEMORY_MAX_AGE_SECS - 1.0;
    assert!(
        store
            .save_peer_memory(&PeerMemoryEntry {
                id: "old-memory".into(),
                scope: PeerMemoryScope::Shared,
                scope_id: "workspace".into(),
                key: "old".into(),
                value: "historical value".into(),
                author_agent_id: Some("sender".into()),
                author_name: "Sender".into(),
                created_at: old_memory_date,
                updated_at: old_memory_date,
            })
            .await
    );
    let report = store.prune_expired_data(now).await.unwrap();
    assert_eq!(report.peer_messages_deleted, 1);
    assert_eq!(report.memory_entries_deleted, 1);
    assert!(store
        .load_peer_message("old-complete")
        .await
        .unwrap()
        .is_none());
    assert!(store
        .load_peer_message("old-queued")
        .await
        .unwrap()
        .is_some());
    assert!(store
        .load_peer_memory(Some("old"), 50)
        .await
        .unwrap()
        .is_empty());
    store.close().await;
}

#[tokio::test]
async fn confirmation_ttl_constant_and_audit_policy() {
    assert_eq!(ConfirmationCoordinator::DEFAULT_TTL_SECS, 20.0);
    let policy = AuditRetentionPolicy::documented();
    assert_eq!(policy.max_bytes, 1_024 * 1_024);
    assert_eq!(policy.max_archives, 2);
    assert_eq!(INBOX_WAKEUP.as_bytes(), b"PaintADE: New peer message in the inbox. Use paintade_inbox or paintade peer_inbox and reply directly.");
    let _ = unix_now();
    let _ = Project {
        id: "p".into(),
        name: "n".into(),
        path: "/tmp".into(),
    };
}

#[tokio::test]
async fn query_error_is_not_an_empty_inbox() {
    let dir = TempDir::new().unwrap();
    let path = db_path(&dir, "poison.db");
    let store = SessionStore::open(&path).await;
    assert!(store.is_operational().await);
    exec_sql(&path, &["DROP TABLE peer_messages;"]).await;
    let loaded = store
        .load_peer_messages(&PeerMessageQuery {
            target_agent_id: Some("target".into()),
            ..PeerMessageQuery::default()
        })
        .await;
    assert!(loaded.is_err());
    // A query failure is a per-call error, not a dead store — a transient
    // or table-scoped SQL failure must not kill the session. The call still
    // reports its real error instead of an empty inbox or `notFound`.
    assert!(store.is_operational().await);
    assert_eq!(store.initialization_error().await, None);
    assert_eq!(
        store.load_peer_message("m1").await.unwrap_err(),
        StoreError::Query
    );
    assert!(matches!(
        store
            .complete_peer_message(
                "m1",
                PeerMessageStatus::Complete,
                PeerMessageStatus::Delivered,
                None,
                unix_now(),
            )
            .await,
        Err(PeerError::Persistence)
    ));
    // Unaffected tables keep serving the same connection — self-healing.
    assert!(store.get_meta("current_project").await.is_ok());
    store.close().await;
}

/// A COMMIT blocked by a held SHARED lock must roll back: returning the
/// single pooled connection mid-transaction would wedge every later BEGIN
/// while `persistence_ok` stayed true.
#[tokio::test]
async fn failed_commit_rolls_back_and_store_stays_operational() {
    let dir = TempDir::new().unwrap();
    let path = db_path(&dir, "commit-busy.db");
    let store = SessionStore::open(&path).await;
    assert!(store.is_operational().await);
    let window = StoredWindow {
        provider_id: "codex".into(),
        name: "Rumi".into(),
        x: 1.0,
        y: 2.0,
        width: 3.0,
        height: 4.0,
        workspace: None,
        world_x: None,
        world_y: None,
        world_width: None,
        world_height: None,
        id: Some("w1".into()),
    };

    // A reader's SHARED lock is compatible with BEGIN IMMEDIATE (RESERVED)
    // but blocks the COMMIT upgrade to EXCLUSIVE — the classic SQLITE_BUSY
    // commit failure in journal_mode=Delete.
    let options = SqliteConnectOptions::new()
        .filename(&path)
        .create_if_missing(false)
        .journal_mode(SqliteJournalMode::Delete);
    let mut reader = SqliteConnection::connect_with(&options).await.unwrap();
    sqlx::query("BEGIN;").execute(&mut reader).await.unwrap();
    sqlx::query("SELECT count(*) FROM windows;")
        .fetch_one(&mut reader)
        .await
        .unwrap();
    assert_eq!(
        store.save_layout(std::slice::from_ref(&window), &[]).await,
        Err(StoreError::Transaction)
    );
    sqlx::query("ROLLBACK;").execute(&mut reader).await.unwrap();
    reader.close().await.unwrap();

    // The rollback cleaned the connection: a transient busy failure is not
    // a dead store, and the retried write lands.
    assert!(store.is_operational().await);
    assert_eq!(store.initialization_error().await, None);
    store
        .save_layout(std::slice::from_ref(&window), &[])
        .await
        .unwrap();
    assert_eq!(store.load_windows().await.unwrap().len(), 1);
    store.close().await;
}

#[tokio::test]
async fn remove_project_forgets_row_and_clears_current() {
    let dir = TempDir::new().unwrap();
    let path = db_path(&dir, "projects.db");
    let store = SessionStore::open(&path).await;
    assert!(store.is_operational().await);
    let project = Project {
        id: "p1".into(),
        name: "Demo".into(),
        path: "/tmp/demo".into(),
    };
    assert!(store.add_project(&project).await);
    store.set_meta("current_project", "p1").await.unwrap();
    assert!(store.remove_project("p1").await);
    assert!(store.load_projects().await.unwrap().is_empty());
    assert_eq!(store.get_meta("current_project").await.unwrap(), None);
    // Forgetting an unknown id still succeeds (idempotent, never touches disk).
    assert!(store.remove_project("missing").await);
    store.close().await;
}
