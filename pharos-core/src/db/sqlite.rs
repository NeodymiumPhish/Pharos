use rusqlite::{Connection, Result as SqliteResult};
use std::path::Path;

use crate::models::{AddTagRules, AppSettings, ConnectionConfig, CreateSavedQuery, CreateTag, ModelFeedbackEntry, NewTagRule, QueryHistoryEntry, QueryVariable, SavedQuery, Session, SessionTab, SessionWindow, SshTunnelConfig, SslMode, Tag, TagRule, UpdateSavedQuery, UpdateTag, UpdateTagRule};

// ==================== Compression Helpers ====================

/// Safety cap for gzip-decompressed cached result blobs (256 MB).
const MAX_DECOMPRESSED_BYTES: u64 = 256 * 1024 * 1024;

/// A stored result's rows, either a raw PRB1 block or legacy JSON text.
pub enum StoredResultRows {
    Block(Vec<u8>),
    Json(String),
}

pub(crate) fn compress_bytes(data: &[u8]) -> Result<Vec<u8>, String> {
    use flate2::write::GzEncoder;
    use flate2::Compression;
    use std::io::Write;
    // Level 3, not fast (1): on the live store's 886 history blobs (487.6 MB
    // of JSON, miniz_oxide) it wrote 72.8 MB where level 1 wrote 94.4 MB, at
    // twice the time (the largest blob, 9 MB, 70 ms) — and every caller runs
    // it outside the store lock. Level 6 saved only 4 MB more at twice that
    // again. Measured 2026-10-23; reading is no slower at any level.
    let mut encoder = GzEncoder::new(Vec::new(), Compression::new(3));
    encoder.write_all(data).map_err(|e| e.to_string())?;
    encoder.finish().map_err(|e| e.to_string())
}

pub(crate) fn compress_data(data: &str) -> Result<Vec<u8>, String> {
    compress_bytes(data.as_bytes())
}

pub(crate) fn decompress_bytes_or_passthrough(data: Vec<u8>) -> Result<Vec<u8>, String> {
    if data.len() >= 2 && data[0] == 0x1f && data[1] == 0x8b {
        // Gzip compressed data (bounded to prevent decompression bombs).
        use flate2::read::GzDecoder;
        use std::io::Read;
        let mut decoder = GzDecoder::new(&data[..]).take(MAX_DECOMPRESSED_BYTES + 1);
        let mut result = Vec::new();
        decoder.read_to_end(&mut result).map_err(|e| e.to_string())?;
        if result.len() as u64 > MAX_DECOMPRESSED_BYTES {
            return Err("Cached result exceeds the 256 MB safety limit.".to_string());
        }
        Ok(result)
    } else {
        Ok(data)
    }
}

pub(crate) fn decompress_or_passthrough(data: Vec<u8>) -> Result<String, String> {
    let bytes = decompress_bytes_or_passthrough(data)?;
    String::from_utf8(bytes).map_err(|e| e.to_string())
}

fn cutoff_upper_bound(days: u32) -> String {
    // One-day cushion so mixed timezone offsets or `Z` vs `+00:00` are never
    // skipped by the sargable B-tree bound; `datetime(...)` enforces exact age.
    (chrono::Utc::now() - chrono::Duration::days((days as i64).saturating_sub(1)))
        .format("%Y-%m-%dT23:59:59Z")
        .to_string()
}

const DELETE_CHUNK_SIZE: usize = 900;

// ==================== FTS5 Helpers ====================

/// Tokenise user input into quoted FTS5 prefix terms. Shared by the plain and
/// the column-scoped escapers so the two can never disagree about what counts
/// as a token.
fn fts5_terms(input: &str) -> Vec<String> {
    input
        .split_whitespace()
        .map(|word| format!("\"{}\"*", word.replace('"', "\"\"")))
        .collect()
}

/// Escape user input for safe use in FTS5 MATCH queries.
/// Each token is quoted as a literal with prefix matching (*).
fn escape_fts5_query(input: &str) -> String {
    fts5_terms(input).join(" ")
}

/// Escape user input for an FTS5 MATCH query restricted to a single column.
///
/// Each token is quoted and prefix-matched exactly as `escape_fts5_query` does,
/// then the whole list is wrapped in parentheses behind a column filter. The
/// parentheses are required: FTS5 applies a bare column filter to the next term
/// only, so `{sql} : "a"* "b"*` would leave `"b"*` searching every column.
///
/// Returns `None` when the input holds no tokens. `{sql} : ()` is an FTS5
/// syntax error, so the caller must skip the query rather than run it.
///
/// `column` is interpolated into the expression as given: it is neither
/// validated nor quoted, so it must name a real column of the target FTS5
/// table. A wrong value fails at run time with `no such column`.
fn escape_fts5_query_scoped(input: &str, column: &str) -> Option<String> {
    let terms = fts5_terms(input);
    if terms.is_empty() {
        return None;
    }
    Some(format!("{{{}}} : ({})", column, terms.join(" ")))
}

#[cfg(test)]
mod fts5_scoped_tests {
    use super::*;

    #[test]
    fn single_word_is_quoted_prefixed_and_scoped() {
        assert_eq!(
            escape_fts5_query_scoped("orders", "sql").as_deref(),
            Some(r#"{sql} : ("orders"*)"#)
        );
    }

    #[test]
    fn every_term_sits_inside_the_parentheses() {
        // FTS5 applies a bare column filter to the next term only. Without the
        // parentheses `"2024"*` would match connection_name too.
        assert_eq!(
            escape_fts5_query_scoped("orders 2024", "sql").as_deref(),
            Some(r#"{sql} : ("orders"* "2024"*)"#)
        );
    }

    #[test]
    fn embedded_quotes_are_doubled() {
        assert_eq!(
            escape_fts5_query_scoped("a\"b", "sql").as_deref(),
            Some(r#"{sql} : ("a""b"*)"#)
        );
    }

    #[test]
    fn input_without_tokens_yields_none() {
        // `{sql} : ()` is an FTS5 syntax error, so the caller must skip the
        // query entirely rather than run an empty expression.
        assert_eq!(escape_fts5_query_scoped("   ", "sql"), None);
        assert_eq!(escape_fts5_query_scoped("", "sql"), None);
    }
}

/// Resolve a workspace's display name. Custom names win; otherwise use the
/// first-queried connection name, suffixed with " +N" when N additional
/// distinct databases were queried in the same workspace.
pub fn resolve_workspace_name(
    name: Option<&str>,
    name_is_custom: bool,
    connection_name: &str,
    distinct_db_count: i64,
) -> String {
    if name_is_custom {
        if let Some(n) = name {
            if !n.is_empty() {
                return n.to_string();
            }
        }
    }
    let base = if connection_name.is_empty() { "Untitled" } else { connection_name };
    if distinct_db_count > 1 {
        format!("{} +{}", base, distinct_db_count - 1)
    } else {
        base.to_string()
    }
}

/// Given a workspace's cached results as (id, blob_bytes) ordered OLDEST-FIRST,
/// return the ids whose blobs must be dropped so the total is <= budget_bytes.
pub fn results_to_demote(sizes_oldest_first: &[(String, i64)], budget_bytes: i64) -> Vec<String> {
    let mut total: i64 = sizes_oldest_first.iter().map(|(_, sz)| *sz).sum();
    let mut demote = Vec::new();
    for (id, sz) in sizes_oldest_first {
        if total <= budget_bytes {
            break;
        }
        demote.push(id.clone());
        total -= *sz;
    }
    demote
}

/// Initialize the SQLite database and create tables if they don't exist
pub fn init_database(app_data_dir: &Path) -> SqliteResult<Connection> {
    std::fs::create_dir_all(app_data_dir).ok();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(app_data_dir, std::fs::Permissions::from_mode(0o700));
    }
    let db_path = app_data_dir.join("pharos.db");

    let conn = Connection::open(&db_path)?;

    // Before anything writes the file: on a new file this alone turns
    // incremental auto-vacuum on. On an older file it only records the wish,
    // and `convert_to_incremental_vacuum` below does the conversion.
    conn.execute_batch("PRAGMA auto_vacuum = INCREMENTAL;")?;
    let auto_vacuum: i64 = conn.query_row("PRAGMA auto_vacuum", [], |r| r.get(0))?;

    // Enable WAL mode for better concurrent read/write performance
    conn.execute_batch(
        "PRAGMA journal_mode=WAL;
         PRAGMA synchronous=NORMAL;
         PRAGMA busy_timeout=5000;"
    )?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for suffix in ["", "-wal", "-shm"] {
            let p = app_data_dir.join(format!("pharos.db{suffix}"));
            if p.exists() {
                let _ = std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o600));
            }
        }
    }

    create_schema(&conn)?;

    if auto_vacuum != AUTO_VACUUM_INCREMENTAL {
        // Not fatal: the store works as before, and the next launch tries again.
        if let Err(e) = convert_to_incremental_vacuum(&conn) {
            log::warn!("Could not turn on incremental vacuum for the store: {}", e);
        }
    }
    if let Err(e) = reclaim_free_pages(&conn) {
        log::warn!("Could not give the store's free pages back: {}", e);
    }

    Ok(conn)
}

/// `PRAGMA auto_vacuum`'s value for INCREMENTAL.
const AUTO_VACUUM_INCREMENTAL: i64 = 2;

/// Convert a store made before incremental auto-vacuum (mode 0, which never
/// gives a deleted page back to the disk: the live store was 47% free pages,
/// 112 MB of 241 MB, on 2026-10-23). Needs the `PRAGMA auto_vacuum =
/// INCREMENTAL` that `init_database` issues on this connection first.
///
/// Once per store: a full VACUUM (1.4 s for that store) rewrites the file in
/// the new mode. VACUUM may renumber the rowids of a table with no INTEGER
/// PRIMARY KEY, and both FTS indexes are keyed by the rowid of exactly such a
/// table, so they are rebuilt from their content tables (0.4 s) rather than
/// trusted. The WAL, which the VACUUM fills with a copy of the whole file, is
/// truncated last.
fn convert_to_incremental_vacuum(conn: &Connection) -> SqliteResult<()> {
    conn.execute_batch(
        "VACUUM;
         INSERT INTO query_history_fts(query_history_fts) VALUES('rebuild');
         INSERT INTO workspaces_fts(workspaces_fts) VALUES('rebuild');",
    )?;
    conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))?;
    Ok(())
}

/// Give the store's free pages back to the disk, and return how many there
/// were. Cheap when there are none; otherwise its cost follows the pages
/// moved (0.6 s for 55 MB). A no-op on a store that is not in incremental
/// mode yet.
///
/// Called at launch and after Clear History. Not after the automatic prune:
/// that runs on the query path, the pages it frees are reused by the next
/// inserts, and the next launch returns the rest.
pub(crate) fn reclaim_free_pages(conn: &Connection) -> SqliteResult<i64> {
    let free: i64 = conn.query_row("PRAGMA freelist_count", [], |r| r.get(0))?;
    if free == 0 {
        return Ok(0);
    }
    // One page per step: the statement must be run to the end.
    let mut statement = conn.prepare("PRAGMA incremental_vacuum")?;
    let mut rows = statement.query([])?;
    while rows.next()?.is_some() {}
    drop(rows);
    drop(statement);
    // The file only gets shorter when the WAL is checkpointed.
    conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))?;
    Ok(free)
}

/// Create every table and run every migration. Split out of `init_database` so
/// a test can build the same schema in memory.
///
/// NOTE: `PRAGMA foreign_keys` is deliberately NOT set, here or in
/// `init_database`, but it is nevertheless ON: `rusqlite`'s `bundled` feature
/// compiles SQLite with `SQLITE_DEFAULT_FOREIGN_KEYS=1`, so every connection
/// enforces foreign keys from the start. `foreign_keys_are_enforced` in
/// `tag_schema_tests` pins that fact.
///
/// Two consequences for the tag tables below. First, the `ON DELETE CASCADE`
/// clauses on the older cache tables are live, so this feature must not rely on
/// the pragma being flipped either way. Second, the tag tables use
/// `ON DELETE CASCADE`, so the database removes children itself: deleting a
/// tag removes its tuples in one statement. Inserts must still go `tags` ->
/// `tag_tuples`, because a child still needs its parent to exist.
///
/// The row-identity tag model (`tag_labels`/`row_tags`/`row_tag_keys`) that
/// preceded the tuple model is dropped by migration below, not created here.
pub fn create_schema(conn: &Connection) -> SqliteResult<()> {
    // Create tables
    conn.execute_batch(
        r#"
        -- Connection configurations (passwords stored in OS keychain, not here)
        CREATE TABLE IF NOT EXISTS connections (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            host TEXT NOT NULL,
            port INTEGER NOT NULL,
            database TEXT NOT NULL,
            username TEXT NOT NULL,
            ssl_mode TEXT NOT NULL DEFAULT 'prefer',
            sort_order INTEGER NOT NULL DEFAULT 0,
            created_at TEXT DEFAULT CURRENT_TIMESTAMP,
            updated_at TEXT DEFAULT CURRENT_TIMESTAMP
        );

        "#,
    )?;

    // Migration: Check if old schema with password column exists and migrate
    let has_password_column: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = 'password'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if has_password_column {
        // Migrate: recreate table without password column
        conn.execute_batch(
            r#"
            -- Create new table without password column
            CREATE TABLE IF NOT EXISTS connections_new (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                host TEXT NOT NULL,
                port INTEGER NOT NULL,
                database TEXT NOT NULL,
                username TEXT NOT NULL,
                ssl_mode TEXT NOT NULL DEFAULT 'prefer',
                sort_order INTEGER NOT NULL DEFAULT 0,
                created_at TEXT DEFAULT CURRENT_TIMESTAMP,
                updated_at TEXT DEFAULT CURRENT_TIMESTAMP
            );

            -- Copy data from old table (excluding password)
            INSERT OR IGNORE INTO connections_new (id, name, host, port, database, username, ssl_mode, sort_order, created_at, updated_at)
            SELECT id, name, host, port, database, username, COALESCE(ssl_mode, 'prefer'), 0, created_at, updated_at
            FROM connections;

            -- Drop old table and rename new one
            DROP TABLE connections;
            ALTER TABLE connections_new RENAME TO connections;
            "#,
        )?;
    } else {
        // Migration: Add ssl_mode column if it doesn't exist (for databases without password but missing ssl_mode)
        let has_ssl_mode: bool = conn
            .prepare("SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = 'ssl_mode'")?
            .query_row([], |row| row.get::<_, i64>(0))
            .map(|count| count > 0)
            .unwrap_or(false);

        if !has_ssl_mode {
            conn.execute(
                "ALTER TABLE connections ADD COLUMN ssl_mode TEXT NOT NULL DEFAULT 'prefer'",
                [],
            )?;
        }
    }

    // Migration: Add sort_order column if it doesn't exist
    let has_sort_order: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = 'sort_order'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_sort_order {
        conn.execute(
            "ALTER TABLE connections ADD COLUMN sort_order INTEGER NOT NULL DEFAULT 0",
            [],
        )?;
    }

    // Migration: Add color column if it doesn't exist. The app no longer reads
    // or writes it (the connection colour was removed); the column stays so a
    // store keeps one shape for older builds.
    let has_color: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = 'color'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_color {
        conn.execute(
            "ALTER TABLE connections ADD COLUMN color TEXT",
            [],
        )?;
    }

    // Migration: Add default_schema column if it doesn't exist
    let has_default_schema: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = 'default_schema'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_default_schema {
        conn.execute(
            "ALTER TABLE connections ADD COLUMN default_schema TEXT",
            [],
        )?;
    }

    // Migration: Add requires_authentication column if it doesn't exist.
    // Existing records must keep connecting without a prompt, so the default
    // is 0 — the flag is opt-in per connection.
    let has_requires_authentication: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = 'requires_authentication'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_requires_authentication {
        conn.execute(
            "ALTER TABLE connections ADD COLUMN requires_authentication INTEGER NOT NULL DEFAULT 0",
            [],
        )?;
    }

    // Migration: Add ssh_tunnel column if it doesn't exist. The column holds
    // the tunnel as JSON with an EMPTY secret — the secret lives in the
    // Keychain under "<connection id>/ssh" (see db/credentials.rs). NULL means
    // the connection has no tunnel, which is every existing record.
    let has_ssh_tunnel: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = 'ssh_tunnel'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_ssh_tunnel {
        conn.execute(
            "ALTER TABLE connections ADD COLUMN ssh_tunnel TEXT",
            [],
        )?;
    }

    // Migration: the five per-connection fields of the Connections slice, in
    // ONE block. Each default is what every existing record already does:
    // writes allowed, password remembered, no connect at launch, the server's
    // own time zone, the system trust store. Guarded by `pragma_table_info`
    // like every migration above, so a second launch is a no-op.
    for (column, ddl) in [
        ("read_only", "ALTER TABLE connections ADD COLUMN read_only INTEGER NOT NULL DEFAULT 0"),
        ("remember_password", "ALTER TABLE connections ADD COLUMN remember_password INTEGER NOT NULL DEFAULT 1"),
        ("connect_on_launch", "ALTER TABLE connections ADD COLUMN connect_on_launch INTEGER NOT NULL DEFAULT 0"),
        ("mcp_access", "ALTER TABLE connections ADD COLUMN mcp_access TEXT NOT NULL DEFAULT 'off'"),
        ("session_time_zone", "ALTER TABLE connections ADD COLUMN session_time_zone TEXT"),
        ("ssl_root_cert_path", "ALTER TABLE connections ADD COLUMN ssl_root_cert_path TEXT"),
    ] {
        let present: bool = conn
            .prepare("SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = ?1")?
            .query_row([column], |row| row.get::<_, i64>(0))
            .map(|count| count > 0)
            .unwrap_or(false);
        if !present {
            conn.execute(ddl, [])?;
        }
    }

    conn.execute_batch(
        r#"

        -- Schema metadata cache
        CREATE TABLE IF NOT EXISTS schema_cache (
            connection_id TEXT NOT NULL,
            schema_name TEXT NOT NULL,
            updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (connection_id, schema_name),
            FOREIGN KEY (connection_id) REFERENCES connections(id) ON DELETE CASCADE
        );

        -- Table metadata cache
        CREATE TABLE IF NOT EXISTS table_cache (
            connection_id TEXT NOT NULL,
            schema_name TEXT NOT NULL,
            table_name TEXT NOT NULL,
            table_type TEXT NOT NULL,
            row_count_estimate INTEGER,
            updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (connection_id, schema_name, table_name),
            FOREIGN KEY (connection_id) REFERENCES connections(id) ON DELETE CASCADE
        );

        -- Column metadata cache
        CREATE TABLE IF NOT EXISTS column_cache (
            connection_id TEXT NOT NULL,
            schema_name TEXT NOT NULL,
            table_name TEXT NOT NULL,
            column_name TEXT NOT NULL,
            data_type TEXT NOT NULL,
            is_nullable INTEGER NOT NULL,
            is_primary_key INTEGER NOT NULL,
            ordinal_position INTEGER NOT NULL,
            column_default TEXT,
            updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (connection_id, schema_name, table_name, column_name),
            FOREIGN KEY (connection_id) REFERENCES connections(id) ON DELETE CASCADE
        );

        -- Saved queries
        CREATE TABLE IF NOT EXISTS saved_queries (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            folder TEXT,
            sql TEXT NOT NULL,
            connection_id TEXT,
            variables TEXT,
            created_at TEXT DEFAULT CURRENT_TIMESTAMP,
            updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (connection_id) REFERENCES connections(id) ON DELETE SET NULL
        );

        -- App settings (single row)
        CREATE TABLE IF NOT EXISTS app_settings (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            settings_json TEXT NOT NULL,
            updated_at TEXT DEFAULT CURRENT_TIMESTAMP
        );

        -- A settings blob that failed to parse is copied here before the app
        -- falls back to defaults, so the user's values are never overwritten
        -- silently by the next save. Newest first; `load_settings` keeps five.
        CREATE TABLE IF NOT EXISTS app_settings_backup (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            settings_json TEXT NOT NULL,
            reason TEXT NOT NULL,
            created_at TEXT DEFAULT CURRENT_TIMESTAMP
        );

        -- Query history
        CREATE TABLE IF NOT EXISTS query_history (
            id TEXT PRIMARY KEY,
            connection_id TEXT NOT NULL,
            connection_name TEXT NOT NULL,
            sql TEXT NOT NULL,
            row_count INTEGER,
            execution_time_ms INTEGER NOT NULL,
            executed_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_query_history_executed_at
            ON query_history(executed_at DESC);

        CREATE INDEX IF NOT EXISTS idx_query_history_connection
            ON query_history(connection_id, executed_at DESC);

        -- FTS5 virtual table for full-text search on query history
        CREATE VIRTUAL TABLE IF NOT EXISTS query_history_fts USING fts5(
            sql,
            connection_name,
            content='query_history',
            content_rowid='rowid'
        );

        -- Triggers to keep FTS5 index in sync
        CREATE TRIGGER IF NOT EXISTS query_history_ai AFTER INSERT ON query_history BEGIN
            INSERT INTO query_history_fts(rowid, sql, connection_name)
            VALUES (new.rowid, new.sql, new.connection_name);
        END;

        CREATE TRIGGER IF NOT EXISTS query_history_ad AFTER DELETE ON query_history BEGIN
            INSERT INTO query_history_fts(query_history_fts, rowid, sql, connection_name)
            VALUES ('delete', old.rowid, old.sql, old.connection_name);
        END;

        -- Workspaces: one per editor-tab working session
        CREATE TABLE IF NOT EXISTS workspaces (
            id TEXT PRIMARY KEY,
            name TEXT,
            name_is_custom INTEGER NOT NULL DEFAULT 0,
            connection_id TEXT NOT NULL,
            connection_name TEXT NOT NULL,
            editor_text TEXT NOT NULL DEFAULT '',
            variables_json TEXT NOT NULL DEFAULT '[]',
            cursor_position INTEGER,
            created_at TEXT NOT NULL,
            last_activity_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_workspaces_last_activity
            ON workspaces(last_activity_at DESC);

        -- The set of editor tabs open at the end of the last run, so the next
        -- launch can put them back. One row per tab; `tab_index` is the tab's
        -- position in its window's tab bar, `window_id` groups one window's
        -- rows and `window_index` is that window's position in the window
        -- order. The whole table is rewritten on each save.
        --
        -- A store written before Pharos had more than one window has no window
        -- columns; the migration below adds them and puts every existing row
        -- into one synthetic window rather than dropping the user's tabs.
        CREATE TABLE IF NOT EXISTS session_tabs (
            tab_index INTEGER NOT NULL,
            window_id TEXT NOT NULL DEFAULT 'window-1',
            window_index INTEGER NOT NULL DEFAULT 0,
            frame TEXT,
            workspace_id TEXT,
            name TEXT NOT NULL,
            name_is_custom INTEGER NOT NULL DEFAULT 0,
            connection_id TEXT,
            schema_name TEXT,
            sql TEXT NOT NULL,
            cursor_position INTEGER NOT NULL DEFAULT 0,
            variables_json TEXT,
            is_active INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (window_id, tab_index)
        );

        -- App-wide query variables: the `{{name}}` tokens the editor resolves
        -- against, ONE list for every window, tab and connection. `position`
        -- is the user's order; the whole table is rewritten on each save, the
        -- way `session_tabs` is, so a save can never leave a mixed list behind.
        -- `type` is Swift's VariableType raw value, opaque here.
        CREATE TABLE IF NOT EXISTS query_variables (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            value TEXT NOT NULL DEFAULT '',
            type TEXT NOT NULL DEFAULT 'literal',
            position INTEGER NOT NULL
        );

        -- The sidebar's Files navigator: every DuckDB database and data
        -- file the user opened, with no limit (the system's recent documents
        -- keep only the newest few). `kind` is Swift's ("duckdb" or "data"),
        -- opaque here; `last_opened_at` is ISO 8601 UTC, so MAX() as text is
        -- the newest. History pruning never touches this table.
        CREATE TABLE IF NOT EXISTS recent_files (
            path TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            last_opened_at TEXT NOT NULL
        );

        -- The databases a DuckDB record attaches each time it opens (Query ▸
        -- Attach Database…; `commands::duck_attach`). One row per alias. `kind`
        -- is DuckDB's database type ("postgres", "duckdb", "sqlite"); a
        -- PostgreSQL row names its connection, a file row its normalized path.
        -- No password is kept here. No foreign keys: `delete_connection`
        -- removes the rows of a deleted record on either side.
        CREATE TABLE IF NOT EXISTS duck_attachments (
            duck_connection_id TEXT NOT NULL,
            alias TEXT NOT NULL,
            kind TEXT NOT NULL,
            pg_connection_id TEXT,
            file_path TEXT,
            read_only INTEGER NOT NULL,
            position INTEGER NOT NULL,
            PRIMARY KEY (duck_connection_id, alias)
        );

        -- Thumbs up / thumbs down on what the on-device model wrote. One row
        -- per press, so a user who changes their mind leaves two rows and the
        -- later one wins by `created_at`.
        --
        -- `prompt_hash` is a short digest, NEVER the prompt: the prompt can
        -- carry the user's own schema names and row values, and this table is
        -- only here to tell which FEATURE is answering badly.
        CREATE TABLE IF NOT EXISTS model_feedback (
            id TEXT PRIMARY KEY,
            feature TEXT NOT NULL,
            prompt_hash TEXT NOT NULL,
            rating INTEGER NOT NULL,
            created_at TEXT NOT NULL
        );
        "#,
    )?;

    // Migration: Add result storage columns to query_history
    let has_result_columns: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'result_columns'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_result_columns {
        conn.execute_batch(
            "ALTER TABLE query_history ADD COLUMN result_columns TEXT;
             ALTER TABLE query_history ADD COLUMN result_rows TEXT;"
        )?;
    }

    // Migration: Add schema, column_count, table_names columns to query_history
    let has_schema_column: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'schema'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_schema_column {
        conn.execute_batch(
            "ALTER TABLE query_history ADD COLUMN schema TEXT;
             ALTER TABLE query_history ADD COLUMN column_count INTEGER;
             ALTER TABLE query_history ADD COLUMN table_names TEXT;"
        )?;
    }

    // Migration: Add workspace association columns to query_history
    let has_workspace_col: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'workspace_id'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_workspace_col {
        // Single execute_batch => one implicit transaction, so the column adds,
        // index, FTS table, and triggers all commit or fail as a unit. (If these
        // were split, a crash between them could leave the guard column present
        // but workspaces_fts missing, with no self-heal path.)
        conn.execute_batch(
            "ALTER TABLE query_history ADD COLUMN workspace_id TEXT;
             ALTER TABLE query_history ADD COLUMN result_order INTEGER;
             ALTER TABLE query_history ADD COLUMN color_index INTEGER;
             ALTER TABLE query_history ADD COLUMN custom_label TEXT;
             CREATE INDEX IF NOT EXISTS idx_query_history_workspace
                 ON query_history(workspace_id, result_order);
             CREATE VIRTUAL TABLE IF NOT EXISTS workspaces_fts USING fts5(
                 name, editor_text, content='workspaces', content_rowid='rowid'
             );
             CREATE TRIGGER IF NOT EXISTS workspaces_ai AFTER INSERT ON workspaces BEGIN
                 INSERT INTO workspaces_fts(rowid, name, editor_text)
                 VALUES (new.rowid, COALESCE(new.name,''), new.editor_text);
             END;
             CREATE TRIGGER IF NOT EXISTS workspaces_ad AFTER DELETE ON workspaces BEGIN
                 INSERT INTO workspaces_fts(workspaces_fts, rowid, name, editor_text)
                 VALUES ('delete', old.rowid, COALESCE(old.name,''), old.editor_text);
             END;
             CREATE TRIGGER IF NOT EXISTS workspaces_au AFTER UPDATE ON workspaces BEGIN
                 INSERT INTO workspaces_fts(workspaces_fts, rowid, name, editor_text)
                 VALUES ('delete', old.rowid, COALESCE(old.name,''), old.editor_text);
                 INSERT INTO workspaces_fts(rowid, name, editor_text)
                 VALUES (new.rowid, COALESCE(new.name,''), new.editor_text);
             END;"
        )?;
    }

    // Migration: Add chart view-state blob to query_history
    let has_chart_col: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'chart_view_state_json'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_chart_col {
        conn.execute_batch(
            "ALTER TABLE query_history ADD COLUMN chart_view_state_json TEXT;"
        )?;
    }

    // Migration: Add source tag column to query_history (e.g. "chart-aggregation"
    // for push-down server-aggregation runs, so they stay labelled in the audit trail).
    let has_source_col: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'source'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_source_col {
        conn.execute_batch(
            "ALTER TABLE query_history ADD COLUMN source TEXT;"
        )?;
    }

    // Migration: Add raw (pre-substitution, {{var}}-form) SQL column to query_history.
    // Holds the editor segment text used to re-locate a result's query for highlighting;
    // `sql` keeps the substituted text that actually ran. Migration-only (no base CREATE
    // entry), matching the convention of every other later column here.
    let has_raw_sql_col: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'raw_sql'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_raw_sql_col {
        conn.execute_batch(
            "ALTER TABLE query_history ADD COLUMN raw_sql TEXT;"
        )?;
    }

    // Migration: Add the editor line range a result was produced from.
    // 1-based and inclusive, and NULL when the result came from no editor
    // segment at all — a browse action, a whole-editor run, a drill. The result
    // tab's derived name ("L1-3: users") is built from this, so without it a
    // reopened workspace could only show the table name. Migration-only, as
    // above.
    let has_line_range_cols: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'line_start'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_line_range_cols {
        conn.execute_batch(
            "ALTER TABLE query_history ADD COLUMN line_start INTEGER;
             ALTER TABLE query_history ADD COLUMN line_end INTEGER;"
        )?;
    }

    // Migration: Backfill FTS5 index if it's empty but history has data
    let fts_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM query_history_fts", [], |row| row.get(0))
        .unwrap_or(0);
    let history_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM query_history", [], |row| row.get(0))
        .unwrap_or(0);

    if fts_count == 0 && history_count > 0 {
        // `rebuild` reads every indexed column from the content table, so it
        // is right for the index before and after card notes joined it.
        conn.execute_batch("INSERT INTO query_history_fts(query_history_fts) VALUES('rebuild');")?;
    }

    // Migration: Add variables column to saved_queries if it doesn't exist
    let has_variables_column: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('saved_queries') WHERE name = 'variables'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_variables_column {
        conn.execute("ALTER TABLE saved_queries ADD COLUMN variables TEXT", [])?;
    }

    // Migration: the row-identity tag model is replaced by the value-tuple one
    // (design 2026-08-13). Replace, not migrate: a row tag anchors on a table
    // key and carries no values, so there is nothing in it a tuple could be
    // built from, and the data is dev-only on an unreleased branch. Children
    // first, because foreign keys are enforced.
    conn.execute_batch(
        "DROP TABLE IF EXISTS row_tag_keys;
         DROP TABLE IF EXISTS row_tags;
         DROP TABLE IF EXISTS tag_labels;",
    )?;

    // Unified tags (design 2026-08-13). A tag is a named indicator set; each
    // tagged row contributes one TUPLE of normalized values. Matching consults
    // families and values only — `origin_*` is provenance for the Inspector,
    // never match input.
    //
    // ON DELETE CASCADE is live here for the same reason it is on the tables
    // above: foreign keys ARE enforced (see the note on create_schema), so the
    // database removes a tag's tuples itself.
    //
    // `tuple_values`, not `values`: VALUES is an SQLite keyword and a column of
    // that name is a syntax error. The JSON field on the wire is still `values`.
    conn.execute_batch(
        r#"
        CREATE TABLE IF NOT EXISTS tags (
            id          TEXT PRIMARY KEY,
            name        TEXT NOT NULL,
            color_index INTEGER NOT NULL,
            note        TEXT,
            created_at  TEXT NOT NULL,
            updated_at  TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS tag_tuples (
            id                TEXT PRIMARY KEY,
            tag_id            TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
            -- JSON array of {family, kind?, value, operand2?, display}. `value`
            -- is the normalized form the matcher compares; `display` is the
            -- captured text. A blob written before the column name was dropped
            -- still carries a `column` key; serde ignores it.
            tuple_values      TEXT NOT NULL,
            -- Canonical string of the (family, value) pairs, sorted. The
            -- duplicate key: re-tagging one row into one tag is a no-op.
            tuple_key         TEXT NOT NULL,
            origin_connection TEXT NOT NULL,
            origin_table      TEXT NOT NULL,
            created_at        TEXT NOT NULL
        );

        CREATE UNIQUE INDEX IF NOT EXISTS tag_tuples_identity
            ON tag_tuples(tag_id, tuple_key);
        CREATE INDEX IF NOT EXISTS tag_tuples_tag ON tag_tuples(tag_id);
        "#,
    )?;

    // Migration: cache the row identity block beside the cached result rows,
    // so a reopened workspace restores its tags.
    let has_row_identity: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'result_row_identity'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_row_identity {
        conn.execute_batch("ALTER TABLE query_history ADD COLUMN result_row_identity TEXT;")?;
    }

    // Migration: a query that FAILED now leaves a row too, so every row says
    // how its run ended.
    //
    // `DEFAULT 'ok'` is not a taste: every row already in this table is a
    // success, because a failure was never recorded before this column
    // existed. So the default is the truth about the old rows, and they read
    // back unchanged. The index is on `status` because the Results History
    // navigator's scope control filters on it, and a failure list must not
    // scan the whole history.
    let has_status_col: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'status'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_status_col {
        conn.execute_batch(
            "ALTER TABLE query_history ADD COLUMN status TEXT NOT NULL DEFAULT 'ok';
             ALTER TABLE query_history ADD COLUMN error_message TEXT;
             CREATE INDEX IF NOT EXISTS idx_query_history_status
                 ON query_history(status);"
        )?;
    }

    // Migration: one main window became many, so every session row now names
    // the window it belongs to. The old table's primary key was `tab_index`
    // alone, and SQLite cannot change a primary key in place, so the table is
    // rebuilt.
    //
    // The existing rows are CARRIED OVER into one synthetic window, never
    // dropped: losing the user's open tabs on an upgrade is the exact damage
    // the Phase 6 disclosure named.
    let has_window_id: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('session_tabs') WHERE name = 'window_id'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);

    if !has_window_id {
        conn.execute_batch(
            r#"
            CREATE TABLE session_tabs_new (
                tab_index INTEGER NOT NULL,
                window_id TEXT NOT NULL DEFAULT 'window-1',
                window_index INTEGER NOT NULL DEFAULT 0,
                frame TEXT,
                workspace_id TEXT,
                name TEXT NOT NULL,
                name_is_custom INTEGER NOT NULL DEFAULT 0,
                connection_id TEXT,
                schema_name TEXT,
                sql TEXT NOT NULL,
                cursor_position INTEGER NOT NULL DEFAULT 0,
                variables_json TEXT,
                is_active INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (window_id, tab_index)
            );

            INSERT INTO session_tabs_new
                (tab_index, window_id, window_index, frame, workspace_id, name,
                 name_is_custom, connection_id, schema_name, sql, cursor_position,
                 variables_json, is_active)
            SELECT tab_index, 'window-1', 0, NULL, workspace_id, name,
                   name_is_custom, connection_id, schema_name, sql, cursor_position,
                   variables_json, is_active
            FROM session_tabs;

            DROP TABLE session_tabs;
            ALTER TABLE session_tabs_new RENAME TO session_tabs;
            "#,
        )?;
    }

    // Migration: query cards. Each editor tab, workspace and saved query keeps
    // its cards as JSON beside the flat SQL text (Swift's `CardPersistence`);
    // each result names the card it belongs to. A session tab also keeps the
    // file and the saved query it was opened from. All nullable: a row from
    // before cards existed is split from its text.
    for (table, column, decl) in [
        ("session_tabs", "cards_json", "TEXT"),
        ("session_tabs", "source_path", "TEXT"),
        ("session_tabs", "saved_query_id", "TEXT"),
        ("session_tabs", "mcp_allowed_apps_json", "TEXT"),
        ("session_tabs", "mcp_restrict_to_schema", "INTEGER NOT NULL DEFAULT 1"),
        ("workspaces", "cards_json", "TEXT"),
        ("saved_queries", "cards_json", "TEXT"),
        ("query_history", "card_id", "TEXT"),
        ("query_history", "card_version", "INTEGER"),
        ("query_history", "card_notes", "TEXT"),
    ] {
        add_column_if_missing(conn, table, column, decl)?;
    }
    migrate_history_search_to_card_notes(conn)?;
    redact_existing_history(conn)?;

    // Migration: DuckDB. A connection names its engine; a row from before
    // the column existed is PostgreSQL. A DuckDB row keeps its file path in
    // `database` and empty host and user, so no column is relaxed.
    add_column_if_missing(conn, "connections", "engine", "TEXT NOT NULL DEFAULT 'postgres'")?;
    // Migration: DuckDB files are opened, not saved. A record is listed in the
    // Connections Manager only when `saved`; servers always are.
    add_column_if_missing(conn, "connections", "saved", "INTEGER NOT NULL DEFAULT 1")?;
    // Migration: a variable can be linked to connections (JSON array of
    // record ids). NULL is global, which every older row is.
    add_column_if_missing(conn, "query_variables", "connection_ids", "TEXT")?;
    // Migration: which AI apps may use a variable (`local` or `all`). NULL
    // is off, which every older row is.
    add_column_if_missing(conn, "query_variables", "mcp_access", "TEXT")?;
    add_column_if_missing(conn, "query_variables", "name_since", "INTEGER")?;
    mark_duckdb_records_not_saved(conn)?;
    conn.execute_batch(
        "CREATE INDEX IF NOT EXISTS idx_query_history_workspace_card ON query_history(workspace_id, card_id);",
    )?;

    // Migration: saved Sessions. A saved query keeps the tab's schema and the
    // snapshot of results saved with it (`saved_query_results`). All nullable:
    // a saved query from before Sessions is a Session with no results.
    for (column, decl) in [
        ("schema_name", "TEXT"),
        ("results_snapshot_id", "TEXT"),
        ("results_saved_at", "TEXT"),
        ("results_bytes", "INTEGER"),
        ("result_count", "INTEGER"),
    ] {
        add_column_if_missing(conn, "saved_queries", column, decl)?;
    }
    super::saved_query_results::create_schema(conn)?;

    Ok(())
}

/// Once: the DuckDB records written before the `saved` flag become "not
/// saved", so the Connections Manager lists servers only until the user saves
/// a file with Save as Connection. A record that carries a setting only the
/// Connections Manager can set — Connect at Launch, Read-only, a Default
/// Schema — stays saved: the user chose it there. `pharos_migrations`
/// remembers that it ran, so a file the user saves later is never unsaved
/// again.
fn mark_duckdb_records_not_saved(conn: &Connection) -> SqliteResult<()> {
    const NAME: &str = "duckdb_records_not_saved_v1";
    conn.execute_batch("CREATE TABLE IF NOT EXISTS pharos_migrations (name TEXT PRIMARY KEY, ran_at TEXT NOT NULL)")?;
    let done: bool = conn
        .query_row("SELECT count(*) > 0 FROM pharos_migrations WHERE name = ?1", [NAME], |r| r.get(0))?;
    if done {
        return Ok(());
    }
    conn.execute(
        "UPDATE connections SET saved = 0 \
         WHERE engine = 'duckdb' AND COALESCE(connect_on_launch, 0) = 0 AND COALESCE(read_only, 0) = 0 \
           AND TRIM(COALESCE(default_schema, '')) = ''",
        [],
    )?;
    conn.execute("INSERT INTO pharos_migrations (name, ran_at) VALUES (?1, datetime('now'))", [NAME])?;
    Ok(())
}

/// Migration (once): history written before redaction existed loses its
/// passwords and secret keys too (`commands::redact`). Only rows that may
/// hold one are read; the update trigger keeps the search index in step.
/// `pharos_migrations` remembers that it ran.
fn redact_existing_history(conn: &Connection) -> SqliteResult<()> {
    const NAME: &str = "redact_history_secrets_v1";
    conn.execute_batch("CREATE TABLE IF NOT EXISTS pharos_migrations (name TEXT PRIMARY KEY, ran_at TEXT NOT NULL)")?;
    let done: bool = conn
        .query_row("SELECT count(*) > 0 FROM pharos_migrations WHERE name = ?1", [NAME], |r| r.get(0))?;
    if done {
        return Ok(());
    }
    let like = "(lower({c}) LIKE '%password%' OR lower({c}) LIKE '%secret%' OR lower({c}) LIKE '%token%' \
                 OR lower({c}) LIKE '%key%' OR lower({c}) LIKE '%uri%' OR {c} LIKE '%://%')";
    let sql = format!(
        "SELECT id, sql, raw_sql, error_message FROM query_history WHERE {} OR {} OR {}",
        like.replace("{c}", "sql"),
        like.replace("{c}", "raw_sql"),
        like.replace("{c}", "error_message")
    );
    let rows: Vec<(String, String, Option<String>, Option<String>)> = conn
        .prepare(&sql)?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
        .collect::<SqliteResult<_>>()?;
    conn.execute_batch("SAVEPOINT redact_history")?;
    for (id, sql, raw, err) in rows {
        let new_sql = crate::commands::redact::redact_secrets(&sql);
        let new_raw = crate::commands::redact::redact_opt(raw.as_deref());
        let new_err = crate::commands::redact::redact_opt(err.as_deref());
        let changed = matches!(new_sql, std::borrow::Cow::Owned(_))
            || matches!(new_raw, Some(std::borrow::Cow::Owned(_)))
            || matches!(new_err, Some(std::borrow::Cow::Owned(_)));
        if changed {
            conn.execute(
                "UPDATE query_history SET sql = ?2, raw_sql = ?3, error_message = ?4 WHERE id = ?1",
                (&id, new_sql.as_ref(), new_raw.as_deref(), new_err.as_deref()),
            )?;
        }
    }
    conn.execute("INSERT INTO pharos_migrations (name, ran_at) VALUES (?1, datetime('now'))", [NAME])?;
    conn.execute_batch("RELEASE redact_history")?;
    Ok(())
}

/// Migration: Results History search also finds a card's notes. FTS5 has no
/// ADD COLUMN, so the index is made again with a `card_notes` column and
/// rebuilt from `query_history`. Notes change after a run, so an update
/// trigger joins the insert and delete triggers. Runs once: the next launch
/// finds the column.
fn migrate_history_search_to_card_notes(conn: &Connection) -> SqliteResult<()> {
    let has_notes: bool = conn
        .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history_fts') WHERE name = 'card_notes'")?
        .query_row([], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);
    if has_notes {
        return Ok(());
    }
    conn.execute_batch(
        "SAVEPOINT history_search_card_notes;
         DROP TRIGGER IF EXISTS query_history_ai;
         DROP TRIGGER IF EXISTS query_history_ad;
         DROP TRIGGER IF EXISTS query_history_au;
         DROP TABLE IF EXISTS query_history_fts;
         CREATE VIRTUAL TABLE query_history_fts USING fts5(
             sql,
             connection_name,
             card_notes,
             content='query_history',
             content_rowid='rowid'
         );
         CREATE TRIGGER query_history_ai AFTER INSERT ON query_history BEGIN
             INSERT INTO query_history_fts(rowid, sql, connection_name, card_notes)
             VALUES (new.rowid, new.sql, new.connection_name, new.card_notes);
         END;
         CREATE TRIGGER query_history_ad AFTER DELETE ON query_history BEGIN
             INSERT INTO query_history_fts(query_history_fts, rowid, sql, connection_name, card_notes)
             VALUES ('delete', old.rowid, old.sql, old.connection_name, old.card_notes);
         END;
         CREATE TRIGGER query_history_au AFTER UPDATE OF sql, connection_name, card_notes ON query_history BEGIN
             INSERT INTO query_history_fts(query_history_fts, rowid, sql, connection_name, card_notes)
             VALUES ('delete', old.rowid, old.sql, old.connection_name, old.card_notes);
             INSERT INTO query_history_fts(rowid, sql, connection_name, card_notes)
             VALUES (new.rowid, new.sql, new.connection_name, new.card_notes);
         END;
         INSERT INTO query_history_fts(query_history_fts) VALUES('rebuild');
         RELEASE history_search_card_notes;",
    )
}

/// `ALTER TABLE … ADD COLUMN` unless the column is there already.
fn add_column_if_missing(conn: &Connection, table: &str, column: &str, decl: &str) -> SqliteResult<()> {
    let present: bool = conn
        .prepare(&format!("SELECT COUNT(*) FROM pragma_table_info('{}') WHERE name = ?1", table))?
        .query_row([column], |row| row.get::<_, i64>(0))
        .map(|count| count > 0)
        .unwrap_or(false);
    if !present {
        conn.execute_batch(&format!("ALTER TABLE {} ADD COLUMN {} {};", table, column, decl))?;
    }
    Ok(())
}

/// The value the `ssh_tunnel` column takes for a config.
///
/// The secret is cleared first, so the column can never hold it however the
/// caller filled the struct — the Keychain is the only store for it. `None`
/// (no tunnel) writes SQL NULL. A serialize failure is impossible for this
/// struct, but it must not lose the rest of the record, so it degrades to NULL
/// with a warning.
fn ssh_tunnel_column(tunnel: Option<&SshTunnelConfig>) -> Option<String> {
    let tunnel = tunnel?;
    let mut stored = tunnel.clone();
    stored.secret = String::new();
    match serde_json::to_string(&stored) {
        Ok(json) => Some(json),
        Err(e) => {
            log::warn!("Could not serialize the SSH tunnel; the column stays NULL: {}", e);
            None
        }
    }
}

/// Save a connection configuration to the database (password stored separately in keychain)
pub fn save_connection(conn: &Connection, config: &ConnectionConfig) -> SqliteResult<()> {
    // Get the next sort_order value for new connections
    let next_order: i32 = conn
        .query_row(
            "SELECT COALESCE(MAX(sort_order), -1) + 1 FROM connections",
            [],
            |row| row.get(0),
        )
        .unwrap_or(0);

    conn.execute(
        r#"
        INSERT INTO connections (id, name, host, port, database, username, ssl_mode, sort_order, default_schema, requires_authentication, ssh_tunnel, read_only, remember_password, connect_on_launch, session_time_zone, ssl_root_cert_path, engine, saved, mcp_access, updated_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, CURRENT_TIMESTAMP)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            host = excluded.host,
            port = excluded.port,
            database = excluded.database,
            username = excluded.username,
            ssl_mode = excluded.ssl_mode,
            default_schema = excluded.default_schema,
            requires_authentication = excluded.requires_authentication,
            ssh_tunnel = excluded.ssh_tunnel,
            read_only = excluded.read_only,
            remember_password = excluded.remember_password,
            connect_on_launch = excluded.connect_on_launch,
            session_time_zone = excluded.session_time_zone,
            ssl_root_cert_path = excluded.ssl_root_cert_path,
            engine = excluded.engine,
            saved = excluded.saved,
            mcp_access = excluded.mcp_access,
            updated_at = CURRENT_TIMESTAMP
        "#,
        rusqlite::params![
            &config.id,
            &config.name,
            &config.host,
            config.port,
            &config.database,
            &config.username,
            &config.ssl_mode.to_string(),
            next_order,
            &config.default_schema,
            config.requires_authentication,
            ssh_tunnel_column(config.ssh_tunnel.as_ref()),
            config.read_only,
            config.remember_password,
            config.connect_on_launch,
            // An empty string is not a time zone; store SQL NULL for it, so
            // "" and absent read back the same way.
            config.session_time_zone.as_deref().filter(|s| !s.trim().is_empty()),
            config.ssl_root_cert_path.as_deref().filter(|s| !s.trim().is_empty()),
            config.engine.as_str(),
            config.saved,
            config.mcp_access.as_str(),
        ],
    )?;
    // History and workspaces keep the name the connection had when they
    // were written. A rename (or a DuckDB record renamed after its file)
    // follows into them, so search finds the name the user sees. The FTS
    // trigger reindexes the history rows.
    for table in ["query_history", "workspaces"] {
        conn.execute(
            &format!("UPDATE {table} SET connection_name = ?2 WHERE connection_id = ?1 AND connection_name <> ?2"),
            rusqlite::params![&config.id, &config.name],
        )?;
    }
    Ok(())
}

/// Read the `ssh_tunnel` column back.
///
/// NULL is the normal "no tunnel" case. A row that will not parse is reported
/// and read as no tunnel, so one damaged record cannot stop the whole
/// connection list loading — the user sees that connection without its tunnel
/// rather than an empty Connections Manager.
fn parse_ssh_tunnel_column(raw: Option<String>, connection_id: &str) -> Option<SshTunnelConfig> {
    let raw = raw?;
    if raw.trim().is_empty() {
        return None;
    }
    match serde_json::from_str(&raw) {
        Ok(tunnel) => Some(tunnel),
        Err(e) => {
            log::warn!(
                "Connection {} has an unreadable ssh_tunnel column; it loads without a tunnel: {}",
                connection_id,
                e
            );
            None
        }
    }
}

/// Load all connection configurations from the database (passwords loaded from keychain separately)
pub fn load_connections(conn: &Connection) -> SqliteResult<Vec<ConnectionConfig>> {
    let mut stmt = conn.prepare(
        "SELECT id, name, host, port, database, username, COALESCE(ssl_mode, 'prefer') as ssl_mode, default_schema, COALESCE(requires_authentication, 0), ssh_tunnel, \
         COALESCE(read_only, 0), COALESCE(remember_password, 1), COALESCE(connect_on_launch, 0), session_time_zone, ssl_root_cert_path, \
         COALESCE(engine, 'postgres'), COALESCE(saved, 1), COALESCE(mcp_access, 'off') \
         FROM connections ORDER BY sort_order, name",
    )?;

    let configs = stmt.query_map([], |row| {
        let ssl_mode_str: String = row.get(6)?;
        let ssl_mode = SslMode::from_wire(&ssl_mode_str);
        let id: String = row.get(0)?;
        Ok(ConnectionConfig {
            id: id.clone(),
            name: row.get(1)?,
            host: row.get(2)?,
            port: row.get(3)?,
            database: row.get(4)?,
            username: row.get(5)?,
            password: String::new(), // Password loaded from keychain separately
            ssl_mode,
            default_schema: row.get(7)?,
            requires_authentication: row.get(8)?,
            ssh_tunnel: parse_ssh_tunnel_column(row.get::<_, Option<String>>(9)?, &id),
            read_only: row.get(10)?,
            remember_password: row.get(11)?,
            connect_on_launch: row.get(12)?,
            mcp_access: crate::models::McpScope::from_column(row.get(17)?),
            saved: row.get(16)?,
            session_time_zone: row.get(13)?,
            ssl_root_cert_path: row.get(14)?,
            engine: crate::models::Engine::from_wire(&row.get::<_, String>(15)?),
        })
    })?;

    configs.collect()
}

/// Delete a connection configuration from the database
pub fn delete_connection(conn: &Connection, connection_id: &str) -> SqliteResult<()> {
    conn.execute("DELETE FROM connections WHERE id = ?1", [connection_id])?;
    conn.execute(
        "DELETE FROM duck_attachments WHERE duck_connection_id = ?1 OR pg_connection_id = ?1",
        [connection_id],
    )?;
    Ok(())
}

/// Persist a new ordering of connections. `ids` is the ordered list of
/// connection IDs (top-to-bottom in the UI); each row's sort_order is
/// rewritten to match its index in the slice. IDs not present in the slice
/// are left untouched, so callers should pass the full current list.
pub fn reorder_connections(conn: &mut Connection, ids: &[String]) -> SqliteResult<()> {
    let tx = conn.transaction()?;
    for (idx, id) in ids.iter().enumerate() {
        tx.execute(
            "UPDATE connections SET sort_order = ?1 WHERE id = ?2",
            (idx as i32, id),
        )?;
    }
    tx.commit()
}

#[cfg(test)]
mod connection_auth_flag_tests {
    use super::*;
    use std::path::PathBuf;

    fn temp_db_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("pharos_test_{}_{}", tag, uuid::Uuid::new_v4()))
    }

    fn config(id: &str, requires_authentication: bool) -> ConnectionConfig {
        ConnectionConfig {
            id: id.to_string(),
            name: format!("conn-{}", id),
            host: "127.0.0.1".to_string(),
            port: 5432,
            database: "nfinn".to_string(),
            username: "nfinn".to_string(),
            password: String::new(),
            ssl_mode: SslMode::Disable,
            default_schema: None,
            requires_authentication,
            ssh_tunnel: None,
            read_only: false,
            remember_password: true,
            connect_on_launch: false,
            mcp_access: Default::default(),
            saved: true,
            session_time_zone: None,
            ssl_root_cert_path: None,
            engine: Default::default(),
        }
    }

    fn loaded(conn: &Connection, id: &str) -> ConnectionConfig {
        load_connections(conn)
            .expect("load_connections")
            .into_iter()
            .find(|c| c.id == id)
            .unwrap_or_else(|| panic!("connection {} present", id))
    }

    /// A rename follows into history and workspaces, and history search
    /// finds the new name.
    #[test]
    fn a_rename_follows_into_history_and_workspaces() {
        let dir = temp_db_dir("conn_rename");
        let conn = init_database(&dir).expect("init_database");
        let mut c = config("r", false);
        c.name = "data".to_string();
        save_connection(&conn, &c).expect("save");
        conn.execute_batch(
            "INSERT INTO query_history (id, connection_id, connection_name, sql, execution_time_ms, executed_at)
                 VALUES ('h1', 'r', 'data', 'SELECT 1', 1, '2026-10-21T00:00:00Z'),
                        ('h2', 'other', 'data', 'SELECT 2', 1, '2026-10-21T00:00:00Z');
             INSERT INTO workspaces (id, connection_id, connection_name, created_at, last_activity_at)
                 VALUES ('w1', 'r', 'data', 'x', 'x');",
        )
        .expect("rows");
        c.name = "data (Reports)".to_string();
        save_connection(&conn, &c).expect("rename");
        let names: Vec<String> = conn
            .prepare("SELECT connection_name FROM query_history ORDER BY id").unwrap()
            .query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect();
        assert_eq!(names, vec!["data (Reports)".to_string(), "data".to_string()], "only this record's rows");
        let ws: String = conn.query_row("SELECT connection_name FROM workspaces WHERE id = 'w1'", [], |r| r.get(0)).unwrap();
        assert_eq!(ws, "data (Reports)");
        let found: i64 = conn
            .query_row("SELECT count(*) FROM query_history_fts WHERE query_history_fts MATCH '\"Reports\"'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(found, 1, "search finds the new name");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Every stored column, set to a value that is not its default, read back.
    /// The save and the select name their columns by position, so a column
    /// added or removed in one list and not the other shifts every later field;
    /// this is the test that sees it (the connection colour was removed here).
    #[test]
    fn every_stored_field_round_trips() {
        let dir = temp_db_dir("conn_all_fields");
        let conn = init_database(&dir).expect("init_database");
        let mut c = config("all", true);
        c.name = "All Fields".to_string();
        c.host = "db.example.com".to_string();
        c.port = 6543;
        c.database = "warehouse".to_string();
        c.username = "analyst".to_string();
        c.ssl_mode = SslMode::VerifyFull;
        c.default_schema = Some("zeek".to_string());
        c.read_only = true;
        c.remember_password = false;
        c.connect_on_launch = true;
        c.session_time_zone = Some("Europe/Dublin".to_string());
        c.ssl_root_cert_path = Some("/tmp/root.pem".to_string());
        save_connection(&conn, &c).expect("save");

        let got = loaded(&conn, "all");
        assert_eq!(got.name, "All Fields");
        assert_eq!(got.host, "db.example.com");
        assert_eq!(got.port, 6543);
        assert_eq!(got.database, "warehouse");
        assert_eq!(got.username, "analyst");
        assert_eq!(got.ssl_mode, SslMode::VerifyFull);
        assert_eq!(got.default_schema.as_deref(), Some("zeek"));
        assert!(got.requires_authentication);
        assert!(got.read_only);
        assert!(!got.remember_password);
        assert!(got.connect_on_launch);
        assert_eq!(got.session_time_zone.as_deref(), Some("Europe/Dublin"));
        assert_eq!(got.ssl_root_cert_path.as_deref(), Some("/tmp/root.pem"));
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The flag survives save → load, and BOTH values are asserted from the same
    /// store: a select that dropped the column would read every record as false
    /// and a select that hard-coded true would fail on `off`, so the pair pins
    /// the column rather than the default.
    #[test]
    fn requires_authentication_round_trips_through_save_and_load() {
        let dir = temp_db_dir("conn_auth_round_trip");
        let conn = init_database(&dir).expect("init_database");

        save_connection(&conn, &config("on", true)).expect("save on");
        save_connection(&conn, &config("off", false)).expect("save off");

        assert!(loaded(&conn, "on").requires_authentication, "flag set survives the round trip");
        assert!(!loaded(&conn, "off").requires_authentication, "flag clear survives the round trip");

        // The upsert branch: re-saving an existing record must carry the new
        // value, so the user can turn the gate back off.
        save_connection(&conn, &config("on", false)).expect("re-save on");
        assert!(!loaded(&conn, "on").requires_authentication, "the conflict branch updates the flag");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The guarded ALTER has to survive a second init, and a record saved before
    /// the column existed has to read back as `false` rather than failing the
    /// decode. The second init stands in for "an existing store on disk".
    #[test]
    fn requires_authentication_migration_is_idempotent() {
        let dir = temp_db_dir("conn_auth_migration");
        let conn = init_database(&dir).expect("init 1");
        save_connection(&conn, &config("legacy", false)).expect("save legacy");
        drop(conn);

        let conn = init_database(&dir).expect("init 2 idempotent");
        let count: i64 = conn
            .prepare("SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = 'requires_authentication'")
            .expect("prepare")
            .query_row([], |r| r.get(0))
            .expect("query_row");
        assert_eq!(count, 1, "requires_authentication column present after migration");
        assert!(!loaded(&conn, "legacy").requires_authentication, "an untouched record stays ungated");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// The `ssh_tunnel` column: the migration, the round trip, and the one rule
/// that matters most — the secret must never reach SQLite.
#[cfg(test)]
mod connection_ssh_tunnel_tests {
    use super::*;
    use crate::models::SshAuth;
    use std::path::PathBuf;

    const SECRET: &str = "not-in-the-database";

    fn temp_db_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("pharos_test_{}_{}", tag, uuid::Uuid::new_v4()))
    }

    /// Every optional field is filled and no field takes its default value, so
    /// a column that dropped one, or a writer that wrote a default, fails.
    fn tunnel() -> SshTunnelConfig {
        SshTunnelConfig {
            host: "bastion.example.com".to_string(),
            port: 2222,
            user: Some("deploy".to_string()),
            auth: SshAuth::KeyFile,
            key_path: Some("/Users/x/.ssh/id_ed25519".to_string()),
            secret: SECRET.to_string(),
            accept_new_host_keys: true,
            remember_secret: true,
        }
    }

    fn config(id: &str, ssh_tunnel: Option<SshTunnelConfig>) -> ConnectionConfig {
        ConnectionConfig {
            id: id.to_string(),
            name: format!("conn-{}", id),
            host: "db.internal".to_string(),
            port: 5432,
            database: "nbt".to_string(),
            username: "app".to_string(),
            password: String::new(),
            ssl_mode: SslMode::Disable,
            default_schema: None,
            requires_authentication: false,
            ssh_tunnel,
            read_only: false,
            remember_password: true,
            connect_on_launch: false,
            mcp_access: Default::default(),
            saved: true,
            session_time_zone: None,
            ssl_root_cert_path: None,
            engine: Default::default(),
        }
    }

    fn loaded(conn: &Connection, id: &str) -> ConnectionConfig {
        load_connections(conn)
            .expect("load_connections")
            .into_iter()
            .find(|c| c.id == id)
            .unwrap_or_else(|| panic!("connection {} present", id))
    }

    fn raw_column(conn: &Connection, id: &str) -> Option<String> {
        conn.query_row(
            "SELECT ssh_tunnel FROM connections WHERE id = ?1",
            [id],
            |row| row.get(0),
        )
        .expect("read the raw column")
    }

    /// Save → load keeps every field, and the stored column carries an EMPTY
    /// secret. The raw-text assertion is the load-bearing one: the Keychain is
    /// the only store for the secret, and a `skip_serializing_if` that stopped
    /// working would be invisible to the struct comparison alone.
    #[test]
    fn a_tunnel_round_trips_and_its_secret_stays_out_of_the_column() {
        let dir = temp_db_dir("ssh_round_trip");
        let conn = init_database(&dir).expect("init_database");

        save_connection(&conn, &config("t1", Some(tunnel()))).expect("save");

        let raw = raw_column(&conn, "t1").expect("the column holds JSON");
        assert!(
            !raw.contains(SECRET),
            "the SSH secret reached SQLite: {raw}"
        );
        assert!(
            !raw.contains("secret"),
            "an empty secret must be omitted, not written: {raw}"
        );

        let back = loaded(&conn, "t1").ssh_tunnel.expect("the tunnel loads back");
        let mut expected = tunnel();
        expected.secret = String::new(); // filled from the Keychain, not from here
        assert_eq!(back, expected);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Turning the tunnel off must clear the column. Without
    /// `ssh_tunnel = excluded.ssh_tunnel` in the upsert the old tunnel would
    /// survive and the connection would keep tunnelling after the user
    /// switched it off.
    #[test]
    fn the_upsert_branch_clears_a_tunnel() {
        let dir = temp_db_dir("ssh_upsert");
        let conn = init_database(&dir).expect("init_database");

        save_connection(&conn, &config("t1", Some(tunnel()))).expect("save with");
        assert!(loaded(&conn, "t1").ssh_tunnel.is_some());

        save_connection(&conn, &config("t1", None)).expect("save without");
        assert_eq!(raw_column(&conn, "t1"), None, "the column must be NULL again");
        assert!(loaded(&conn, "t1").ssh_tunnel.is_none());

        // And back on again, so the branch is proved in both directions.
        save_connection(&conn, &config("t1", Some(tunnel()))).expect("save with again");
        assert!(loaded(&conn, "t1").ssh_tunnel.is_some());

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A store written before this feature has no column at all. Dropping the
    /// column reproduces that state exactly, which `init_database` alone
    /// cannot — the first init already creates it.
    #[test]
    fn the_migration_adds_the_column_to_an_older_store_and_is_idempotent() {
        let dir = temp_db_dir("ssh_migration");
        let conn = init_database(&dir).expect("init 1");
        save_connection(&conn, &config("legacy", None)).expect("save legacy");
        conn.execute("ALTER TABLE connections DROP COLUMN ssh_tunnel", [])
            .expect("make the store look pre-migration");
        let gone: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = 'ssh_tunnel'",
                [],
                |r| r.get(0),
            )
            .expect("count");
        assert_eq!(gone, 0, "the fixture must really be missing the column");
        drop(conn);

        let conn = init_database(&dir).expect("init 2 migrates");
        let count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = 'ssh_tunnel'",
                [],
                |r| r.get(0),
            )
            .expect("count");
        assert_eq!(count, 1, "the column is back");
        assert!(
            loaded(&conn, "legacy").ssh_tunnel.is_none(),
            "a record from before the feature has no tunnel"
        );
        drop(conn);

        // A third init must not try the ALTER a second time.
        let conn = init_database(&dir).expect("init 3 is idempotent");
        assert!(loaded(&conn, "legacy").ssh_tunnel.is_none());

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// One damaged row must cost the user that row's tunnel, not the whole
    /// Connections Manager. The good row is checked in the same load, so a
    /// failure that aborted the query would fail this too.
    #[test]
    fn an_unreadable_column_loads_as_no_tunnel_and_does_not_stop_the_list() {
        let dir = temp_db_dir("ssh_bad_json");
        let conn = init_database(&dir).expect("init_database");

        save_connection(&conn, &config("bad", Some(tunnel()))).expect("save bad");
        save_connection(&conn, &config("good", Some(tunnel()))).expect("save good");
        conn.execute(
            "UPDATE connections SET ssh_tunnel = '{ this is not json' WHERE id = 'bad'",
            [],
        )
        .expect("damage the row");

        let all = load_connections(&conn).expect("the list must still load");
        assert_eq!(all.len(), 2, "both rows are listed");
        let bad = all.iter().find(|c| c.id == "bad").expect("bad row");
        let good = all.iter().find(|c| c.id == "good").expect("good row");
        assert!(bad.ssh_tunnel.is_none(), "the damaged tunnel reads as absent");
        assert_eq!(
            good.ssh_tunnel.as_ref().map(|t| t.host.as_str()),
            Some("bastion.example.com"),
            "the healthy row keeps its tunnel"
        );

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

// ==================== Saved Queries ====================

/// Create a new saved query
pub fn create_saved_query(conn: &Connection, id: &str, query: &CreateSavedQuery) -> SqliteResult<SavedQuery> {
    let now = chrono::Utc::now().to_rfc3339();

    conn.execute(
        r#"
        INSERT INTO saved_queries (id, name, folder, sql, connection_id, variables, created_at, updated_at, cards_json, schema_name)
        VALUES (?1, ?2, ?3, ?4, (SELECT id FROM connections WHERE id = ?5), ?6, ?7, ?8, ?9, ?10)
        "#,
        (
            id,
            &query.name,
            &query.folder,
            &query.sql,
            &query.connection_id,
            &query.variables,
            &now,
            &now,
            &query.cards_json,
            &query.schema_name,
        ),
    )?;

    // Read back: a connection id that no longer exists was stored as NULL.
    get_saved_query(conn, id)?.ok_or(rusqlite::Error::QueryReturnedNoRows)
}

const SAVED_QUERY_COLUMNS: &str = "id, name, folder, sql, connection_id, created_at, updated_at, variables, cards_json, \
     schema_name, results_snapshot_id, results_saved_at, results_bytes, result_count";

fn saved_query_from_row(row: &rusqlite::Row) -> SqliteResult<SavedQuery> {
    Ok(SavedQuery {
        id: row.get(0)?,
        name: row.get(1)?,
        folder: row.get(2)?,
        sql: row.get(3)?,
        connection_id: row.get(4)?,
        created_at: row.get(5)?,
        updated_at: row.get(6)?,
        variables: row.get(7)?,
        cards_json: row.get(8)?,
        schema_name: row.get(9)?,
        results_snapshot_id: row.get(10)?,
        results_saved_at: row.get(11)?,
        results_bytes: row.get(12)?,
        result_count: row.get(13)?,
    })
}

/// Load all saved queries
pub fn load_saved_queries(conn: &Connection) -> SqliteResult<Vec<SavedQuery>> {
    let mut stmt = conn.prepare(&format!("SELECT {} FROM saved_queries ORDER BY name", SAVED_QUERY_COLUMNS))?;
    let queries = stmt.query_map([], saved_query_from_row)?;
    queries.collect()
}

/// Get a single saved query by ID
pub fn get_saved_query(conn: &Connection, query_id: &str) -> SqliteResult<Option<SavedQuery>> {
    let mut stmt = conn.prepare(&format!("SELECT {} FROM saved_queries WHERE id = ?1", SAVED_QUERY_COLUMNS))?;
    let mut rows = stmt.query([query_id])?;
    rows.next()?.map(saved_query_from_row).transpose()
}

/// Update a saved query
pub fn update_saved_query(conn: &Connection, update: &UpdateSavedQuery) -> SqliteResult<Option<SavedQuery>> {
    let now = chrono::Utc::now().to_rfc3339();

    // Build dynamic update query based on which fields are provided
    let mut params: Vec<Box<dyn rusqlite::ToSql>> = vec![Box::new(now.clone())];

    if let Some(ref name) = update.name {
        params.push(Box::new(name.clone()));
    }
    if let Some(ref folder) = update.folder {
        params.push(Box::new(folder.clone()));
    }
    if let Some(ref sql) = update.sql {
        params.push(Box::new(sql.clone()));
    }
    if let Some(ref variables) = update.variables {
        params.push(Box::new(variables.clone()));
    }
    if let Some(ref cards_json) = update.cards_json {
        params.push(Box::new(cards_json.clone()));
    }

    params.push(Box::new(update.id.clone()));

    // Build the SQL with proper placeholders
    let mut sql_parts = vec!["updated_at = ?1".to_string()];
    let mut idx = 2;
    if update.name.is_some() {
        sql_parts.push(format!("name = ?{}", idx));
        idx += 1;
    }
    if update.folder.is_some() {
        sql_parts.push(format!("folder = ?{}", idx));
        idx += 1;
    }
    if update.sql.is_some() {
        sql_parts.push(format!("sql = ?{}", idx));
        idx += 1;
    }
    if update.variables.is_some() {
        sql_parts.push(format!("variables = ?{}", idx));
        idx += 1;
    }
    if update.cards_json.is_some() {
        sql_parts.push(format!("cards_json = ?{}", idx));
        idx += 1;
    }

    let sql = format!(
        "UPDATE saved_queries SET {} WHERE id = ?{}",
        sql_parts.join(", "),
        idx
    );

    let params_refs: Vec<&dyn rusqlite::ToSql> = params.iter().map(|p| p.as_ref()).collect();
    conn.execute(&sql, params_refs.as_slice())?;

    get_saved_query(conn, &update.id)
}

/// Delete a saved query
pub fn delete_saved_query(conn: &Connection, query_id: &str) -> SqliteResult<bool> {
    let rows_affected = conn.execute("DELETE FROM saved_queries WHERE id = ?1", [query_id])?;
    Ok(rows_affected > 0)
}

/// Batch delete saved queries by IDs in transaction-wrapped chunks.
pub fn batch_delete_saved_queries(conn: &Connection, ids: &[String]) -> SqliteResult<usize> {
    if ids.is_empty() {
        return Ok(0);
    }
    let tx = conn.unchecked_transaction()?;
    let mut total = 0usize;
    for chunk in ids.chunks(DELETE_CHUNK_SIZE) {
        let placeholders: Vec<String> = (1..=chunk.len()).map(|i| format!("?{}", i)).collect();
        let sql = format!(
            "DELETE FROM saved_queries WHERE id IN ({})",
            placeholders.join(", ")
        );
        let params: Vec<&dyn rusqlite::ToSql> =
            chunk.iter().map(|id| id as &dyn rusqlite::ToSql).collect();
        total += tx.execute(&sql, params.as_slice())?;
    }
    tx.commit()?;
    Ok(total)
}

// ==================== Unified Tags ====================

/// Insert one tuple. `INSERT OR IGNORE` is what makes a re-tag a no-op: the
/// unique index on (tag_id, tuple_key) refuses the repeat and the statement
/// reports 0 rows instead of failing the whole write.
fn insert_tag_tuple(
    conn: &Connection,
    tag_id: &str,
    tuple: &NewTagRule,
    now: &str,
) -> SqliteResult<usize> {
    let values_json = serde_json::to_string(&tuple.conditions).unwrap_or_else(|_| "[]".to_string());
    conn.execute(
        r#"
        INSERT OR IGNORE INTO tag_tuples
            (id, tag_id, tuple_values, tuple_key, origin_connection, origin_table, created_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
        "#,
        (
            uuid::Uuid::new_v4().to_string(),
            tag_id,
            values_json,
            &tuple.tuple_key,
            &tuple.origin_connection,
            &tuple.origin_table,
            now,
        ),
    )
}

/// Create a tag and its first tuples in one transaction, then read it back so
/// the caller gets the stored ids and timestamps rather than its own payload.
pub fn create_tag(conn: &Connection, id: &str, create: &CreateTag) -> SqliteResult<Tag> {
    let now = chrono::Utc::now().to_rfc3339();
    let tx = conn.unchecked_transaction()?;
    tx.execute(
        r#"
        INSERT INTO tags (id, name, color_index, note, created_at, updated_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?5)
        "#,
        (id, &create.name, create.color_index, &create.note, &now),
    )?;
    for tuple in &create.rules {
        insert_tag_tuple(&tx, id, tuple, &now)?;
    }
    tx.commit()?;

    get_tag(conn, id)?.ok_or(rusqlite::Error::QueryReturnedNoRows)
}

/// Append tuples to an existing tag. Returns how many were actually inserted,
/// which is fewer than sent when a tuple was already there.
pub fn add_tag_tuples(conn: &Connection, payload: &AddTagRules) -> SqliteResult<usize> {
    let now = chrono::Utc::now().to_rfc3339();
    let tx = conn.unchecked_transaction()?;
    let mut inserted = 0;
    for tuple in &payload.rules {
        inserted += insert_tag_tuple(&tx, &payload.tag_id, tuple, &now)?;
    }
    tx.execute("UPDATE tags SET updated_at = ?2 WHERE id = ?1", (&payload.tag_id, &now))?;
    tx.commit()?;
    Ok(inserted)
}

/// Replace one rule's conditions in place, keeping its id and `created_at`.
///
/// A plain `UPDATE`, NOT `UPDATE OR IGNORE`. The insert path ignores a conflict
/// on purpose — re-tagging one row into one tag should be a no-op. An edit is
/// the opposite: the analyst asked for a change, and one that silently vanished
/// would be worse than one that failed. So a collision on
/// `tag_tuples_identity` surfaces as an error. `TagManagerModel` blocks a
/// colliding edit before it reaches here; this is the backstop for when that
/// model is wrong.
///
/// `origin_connection` and `origin_table` are left alone: they record where the
/// finding was first OBSERVED, which editing its conditions does not change.
///
/// Returns rows affected: 0 means no rule has that id.
pub fn update_tag_rule(conn: &Connection, payload: &UpdateTagRule) -> SqliteResult<usize> {
    let now = chrono::Utc::now().to_rfc3339();
    let values_json =
        serde_json::to_string(&payload.conditions).unwrap_or_else(|_| "[]".to_string());
    let tx = conn.unchecked_transaction()?;
    let affected = tx.execute(
        r#"
        UPDATE tag_tuples SET tuple_values = ?2, tuple_key = ?3 WHERE id = ?1
        "#,
        (&payload.rule_id, &values_json, &payload.tuple_key),
    )?;
    // Only touch the tag when a rule actually moved.
    if affected > 0 {
        tx.execute(
            r#"
            UPDATE tags SET updated_at = ?2
            WHERE id = (SELECT tag_id FROM tag_tuples WHERE id = ?1)
            "#,
            (&payload.rule_id, &now),
        )?;
    }
    tx.commit()?;
    Ok(affected)
}

fn read_tag_tuples(conn: &Connection, tag_id: &str) -> SqliteResult<Vec<TagRule>> {
    // Tie-break on `rowid`, not `id`: a multi-tuple create or add stamps every
    // tuple with the SAME `created_at`, so an `id ASC` tie-break would order
    // ties by a random UUID instead of insertion order. `rowid` is SQLite's
    // implicit monotonic counter (the table has no INTEGER PRIMARY KEY and
    // isn't WITHOUT ROWID), so it recovers insertion order exactly.
    let mut stmt = conn.prepare(
        "SELECT id, tuple_values, tuple_key, origin_connection, origin_table, created_at \
         FROM tag_tuples WHERE tag_id = ?1 ORDER BY created_at ASC, rowid ASC",
    )?;
    // Bound, not chained: `stmt.query_map(...)?.collect()` fails borrowck
    // (E0597) because the `?` desugars to a temporary that holds the
    // `MappedRows` borrow of `stmt`, and that temporary is dropped at the end
    // of the tail expression — after `stmt` itself has already gone out of
    // scope. Binding `tuples` first ends the borrow before `stmt` drops.
    let tuples = stmt
        .query_map([tag_id], |row| {
            let values: String = row.get(1)?;
            Ok(TagRule {
                id: row.get(0)?,
                // Bad JSON gives an empty list, not a failed load. An empty
                // tuple is inert in the matcher, so a corrupt row costs its
                // own match, never the whole tag.
                conditions: serde_json::from_str(&values).unwrap_or_default(),
                tuple_key: row.get(2)?,
                origin_connection: row.get(3)?,
                origin_table: row.get(4)?,
                created_at: row.get(5)?,
            })
        })?
        .collect();
    tuples
}

fn get_tag(conn: &Connection, tag_id: &str) -> SqliteResult<Option<Tag>> {
    let mut stmt = conn.prepare(
        "SELECT id, name, color_index, note, created_at, updated_at FROM tags WHERE id = ?1",
    )?;
    let mut rows = stmt.query([tag_id])?;
    let Some(row) = rows.next()? else { return Ok(None) };
    let id: String = row.get(0)?;
    Ok(Some(Tag {
        rules: read_tag_tuples(conn, &id)?,
        id,
        name: row.get(1)?,
        color_index: row.get(2)?,
        note: row.get(3)?,
        created_at: row.get(4)?,
        updated_at: row.get(5)?,
    }))
}

/// Every tag with its tuples. Tags are GLOBAL — no connection filter, which is
/// the point of the model: an entity is the same entity in every dataset.
pub fn load_tags(conn: &Connection) -> SqliteResult<Vec<Tag>> {
    let mut stmt = conn.prepare(
        "SELECT id, name, color_index, note, created_at, updated_at FROM tags \
         ORDER BY created_at ASC, id ASC",
    )?;
    let heads: Vec<(String, String, i64, Option<String>, String, String)> = stmt
        .query_map([], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?, row.get(5)?))
        })?
        .collect::<SqliteResult<Vec<_>>>()?;

    let mut by_tag: std::collections::HashMap<String, Vec<TagRule>> = std::collections::HashMap::new();
    let mut rules_stmt = conn.prepare(
        "SELECT tag_id, id, tuple_values, tuple_key, origin_connection, origin_table, created_at \
         FROM tag_tuples ORDER BY created_at ASC, rowid ASC",
    )?;
    let rule_rows = rules_stmt.query_map([], |row| {
        let tag_id: String = row.get(0)?;
        let values: String = row.get(2)?;
        Ok((
            tag_id,
            TagRule {
                id: row.get(1)?,
                conditions: serde_json::from_str(&values).unwrap_or_default(),
                tuple_key: row.get(3)?,
                origin_connection: row.get(4)?,
                origin_table: row.get(5)?,
                created_at: row.get(6)?,
            },
        ))
    })?;
    for row in rule_rows {
        let (tag_id, rule) = row?;
        by_tag.entry(tag_id).or_default().push(rule);
    }

    Ok(heads
        .into_iter()
        .map(|(id, name, color_index, note, created_at, updated_at)| Tag {
            rules: by_tag.remove(&id).unwrap_or_default(),
            id,
            name,
            color_index,
            note,
            created_at,
            updated_at,
        })
        .collect())
}

/// Change only the fields the payload gives; COALESCE does the "absent field
/// keeps its value" rule in the statement itself.
pub fn update_tag(conn: &Connection, update: &UpdateTag) -> SqliteResult<Option<Tag>> {
    conn.execute(
        r#"
        UPDATE tags SET
            name        = COALESCE(?2, name),
            color_index = COALESCE(?3, color_index),
            note        = COALESCE(?4, note),
            updated_at  = ?5
        WHERE id = ?1
        "#,
        (
            &update.id,
            &update.name,
            update.color_index,
            &update.note,
            chrono::Utc::now().to_rfc3339(),
        ),
    )?;
    get_tag(conn, &update.id)
}

/// Delete a tag. ON DELETE CASCADE takes its tuples, so one statement is the
/// whole job.
pub fn delete_tag(conn: &Connection, tag_id: &str) -> SqliteResult<bool> {
    Ok(conn.execute("DELETE FROM tags WHERE id = ?1", [tag_id])? > 0)
}

/// Delete individual tuples — the "Remove From Tag" path. A tag that loses
/// every tuple SURVIVES: it is still a named case the analyst may grow again.
pub fn delete_tag_tuples(conn: &Connection, tuple_ids: &[String]) -> SqliteResult<usize> {
    if tuple_ids.is_empty() {
        return Ok(0);
    }
    let tx = conn.unchecked_transaction()?;
    let mut deleted = 0;
    for id in tuple_ids {
        deleted += tx.execute("DELETE FROM tag_tuples WHERE id = ?1", [id])?;
    }
    tx.commit()?;
    Ok(deleted)
}

// ==================== App Settings ====================

/// How many unreadable blobs `load_settings` keeps in `app_settings_backup`.
const SETTINGS_BACKUP_KEEP: i64 = 5;

/// Load app settings from the database. Returns the default when there is no
/// row.
///
/// A row that does not parse ALSO returns the default — the app must start —
/// but the raw blob is copied into `app_settings_backup` first and an error
/// is logged, so the next save (which overwrites the row) does not destroy
/// the user's values without a trace.
pub fn load_settings(conn: &Connection) -> SqliteResult<AppSettings> {
    let mut stmt = conn.prepare("SELECT settings_json FROM app_settings WHERE id = 1")?;
    let mut rows = stmt.query([])?;

    if let Some(row) = rows.next()? {
        let json: String = row.get(0)?;
        match serde_json::from_str(&json) {
            Ok(settings) => Ok(settings),
            Err(e) => {
                log::error!("Settings blob does not parse ({}); backing it up and using defaults", e);
                backup_unreadable_settings(conn, &json, &e.to_string())?;
                Ok(AppSettings::default())
            }
        }
    } else {
        Ok(AppSettings::default())
    }
}

/// Copy an unreadable blob into `app_settings_backup`, then trim the table
/// to the newest `SETTINGS_BACKUP_KEEP` rows.
fn backup_unreadable_settings(conn: &Connection, json: &str, reason: &str) -> SqliteResult<()> {
    conn.execute(
        "INSERT INTO app_settings_backup (settings_json, reason) VALUES (?1, ?2)",
        rusqlite::params![json, reason],
    )?;
    conn.execute(
        r#"
        DELETE FROM app_settings_backup
        WHERE id NOT IN (
            SELECT id FROM app_settings_backup ORDER BY id DESC LIMIT ?1
        )
        "#,
        [SETTINGS_BACKUP_KEEP],
    )?;
    Ok(())
}

/// Save app settings to the database
pub fn save_settings(conn: &Connection, settings: &AppSettings) -> SqliteResult<()> {
    let json = serde_json::to_string(settings).unwrap_or_else(|_| "{}".to_string());

    conn.execute(
        r#"
        INSERT INTO app_settings (id, settings_json, updated_at)
        VALUES (1, ?1, CURRENT_TIMESTAMP)
        ON CONFLICT(id) DO UPDATE SET
            settings_json = excluded.settings_json,
            updated_at = CURRENT_TIMESTAMP
        "#,
        [&json],
    )?;
    Ok(())
}

// ==================== Model Feedback ====================

/// Store one rating. Every press is its own row — nothing is updated in place,
/// so a user who presses thumbs-down and then thumbs-up leaves both.
pub fn record_model_feedback(
    conn: &Connection,
    id: &str,
    feature: &str,
    prompt_hash: &str,
    rating: i32,
) -> SqliteResult<()> {
    let now = chrono::Utc::now().to_rfc3339();
    conn.execute(
        "INSERT INTO model_feedback (id, feature, prompt_hash, rating, created_at) \
         VALUES (?1, ?2, ?3, ?4, ?5)",
        (id, feature, prompt_hash, rating, &now),
    )?;
    Ok(())
}

/// The most recent ratings, newest first.
///
/// `id` breaks the tie on `created_at`: two presses inside the same
/// millisecond would otherwise come back in an arbitrary order, and a caller
/// that pages through this would see a row twice or not at all.
pub fn load_model_feedback(conn: &Connection, limit: i32) -> SqliteResult<Vec<ModelFeedbackEntry>> {
    let mut stmt = conn.prepare(
        "SELECT id, feature, prompt_hash, rating, created_at FROM model_feedback \
         ORDER BY created_at DESC, id DESC LIMIT ?1",
    )?;

    let rows = stmt.query_map([limit.max(0)], |row| {
        Ok(ModelFeedbackEntry {
            id: row.get(0)?,
            feature: row.get(1)?,
            prompt_hash: row.get(2)?,
            rating: row.get(3)?,
            created_at: row.get(4)?,
        })
    })?;

    rows.collect()
}

// ==================== Session (open tabs) ====================

/// Replace the stored session with `session`. One transaction: the table is
/// emptied and rewritten, so a save can never leave a half-old, half-new tab
/// set behind. The row's `window_index` and `tab_index` are the window's and
/// the tab's positions, not indexes in the incoming vectors, so the caller
/// owns both orderings.
///
/// A window's frame is repeated on each of its rows. One table keeps the whole
/// session in one transaction; a second table would be a second write to keep
/// in step with this one.
pub fn save_session(conn: &mut Connection, session: &Session) -> SqliteResult<()> {
    let tx = conn.transaction()?;
    tx.execute("DELETE FROM session_tabs", [])?;
    for window in &session.windows {
        for tab in &window.tabs {
            tx.execute(
                r#"
                INSERT INTO session_tabs
                    (tab_index, window_id, window_index, frame, workspace_id, name,
                     name_is_custom, connection_id, schema_name, sql, cursor_position,
                     variables_json, is_active, cards_json, source_path, saved_query_id,
                     mcp_allowed_apps_json, mcp_restrict_to_schema)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18)
                "#,
                rusqlite::params![
                    tab.tab_index,
                    window.window_id,
                    window.window_index,
                    window.frame,
                    tab.workspace_id,
                    tab.name,
                    tab.name_is_custom as i64,
                    tab.connection_id,
                    tab.schema_name,
                    tab.sql,
                    tab.cursor_position,
                    tab.variables_json,
                    tab.is_active as i64,
                    tab.cards_json,
                    tab.source_path,
                    tab.saved_query_id,
                    tab.mcp_allowed_apps_json,
                    tab.mcp_restrict_to_schema as i64,
                ],
            )?;
        }
    }
    tx.commit()?;
    Ok(())
}

// ---------------------------------------------------------------------------
// DuckDB attaches to restore (`duck_attachments`)
// ---------------------------------------------------------------------------

/// One database a DuckDB record attaches each time it opens.
#[derive(Debug, Clone, PartialEq)]
pub struct DuckAttachmentRow {
    pub duck_connection_id: String,
    pub alias: String,
    /// DuckDB's database type: "postgres", "duckdb" or "sqlite".
    pub kind: String,
    pub pg_connection_id: Option<String>,
    pub file_path: Option<String>,
    pub read_only: bool,
}

const DUCK_ATTACHMENT_COLUMNS: &str = "duck_connection_id, alias, kind, pg_connection_id, file_path, read_only";

fn duck_attachment_row(row: &rusqlite::Row) -> SqliteResult<DuckAttachmentRow> {
    Ok(DuckAttachmentRow {
        duck_connection_id: row.get(0)?,
        alias: row.get(1)?,
        kind: row.get(2)?,
        pg_connection_id: row.get(3)?,
        file_path: row.get(4)?,
        read_only: row.get(5)?,
    })
}

/// The attaches of one DuckDB record, in the order the user made them.
pub fn load_duck_attachments(conn: &Connection, duck_connection_id: &str) -> SqliteResult<Vec<DuckAttachmentRow>> {
    let mut stmt = conn.prepare(&format!(
        "SELECT {} FROM duck_attachments WHERE duck_connection_id = ?1 ORDER BY position, alias",
        DUCK_ATTACHMENT_COLUMNS
    ))?;
    let rows = stmt.query_map([duck_connection_id], duck_attachment_row)?;
    rows.collect()
}

/// Every attach of one PostgreSQL connection, on any DuckDB record.
pub fn load_duck_attachments_for_pg(conn: &Connection, pg_connection_id: &str) -> SqliteResult<Vec<DuckAttachmentRow>> {
    let mut stmt = conn.prepare(&format!(
        "SELECT {} FROM duck_attachments WHERE pg_connection_id = ?1 ORDER BY duck_connection_id, position",
        DUCK_ATTACHMENT_COLUMNS
    ))?;
    let rows = stmt.query_map([pg_connection_id], duck_attachment_row)?;
    rows.collect()
}

/// Remember an attach. A row with the same alias is replaced in place (it
/// keeps its position); a new one goes last.
pub fn save_duck_attachment(conn: &Connection, row: &DuckAttachmentRow) -> SqliteResult<()> {
    conn.execute(
        "INSERT INTO duck_attachments (duck_connection_id, alias, kind, pg_connection_id, file_path, read_only, position)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6,
                 (SELECT COALESCE(MAX(position) + 1, 0) FROM duck_attachments WHERE duck_connection_id = ?1))
         ON CONFLICT(duck_connection_id, alias) DO UPDATE SET kind = excluded.kind,
             pg_connection_id = excluded.pg_connection_id, file_path = excluded.file_path,
             read_only = excluded.read_only",
        rusqlite::params![
            &row.duck_connection_id,
            &row.alias,
            &row.kind,
            &row.pg_connection_id,
            &row.file_path,
            row.read_only
        ],
    )?;
    Ok(())
}

/// Forget an attach (Detach). No row is not an error.
pub fn delete_duck_attachment(conn: &Connection, duck_connection_id: &str, alias: &str) -> SqliteResult<()> {
    conn.execute(
        "DELETE FROM duck_attachments WHERE duck_connection_id = ?1 AND alias = ?2",
        [duck_connection_id, alias],
    )?;
    Ok(())
}

// ---------------------------------------------------------------------------
// Query variables (app-wide `{{name}}` list)
// ---------------------------------------------------------------------------

/// Every recent file, newest first (path breaks a tie, so the order is stable).
pub fn load_recent_files(conn: &Connection) -> SqliteResult<Vec<crate::models::RecentFile>> {
    let mut stmt =
        conn.prepare("SELECT path, kind, last_opened_at FROM recent_files ORDER BY last_opened_at DESC, path")?;
    let rows = stmt.query_map([], |row| {
        Ok(crate::models::RecentFile { path: row.get(0)?, kind: row.get(1)?, last_opened_at: row.get(2)? })
    })?;
    rows.collect()
}

/// Note files as opened, in one transaction. An existing entry keeps the
/// newer time and takes the given kind.
pub fn touch_recent_files(conn: &mut Connection, files: &[crate::models::RecentFile]) -> SqliteResult<()> {
    let tx = conn.transaction()?;
    for file in files {
        tx.execute(
            "INSERT INTO recent_files (path, kind, last_opened_at) VALUES (?1, ?2, ?3)
             ON CONFLICT(path) DO UPDATE SET kind = excluded.kind,
                 last_opened_at = MAX(recent_files.last_opened_at, excluded.last_opened_at)",
            rusqlite::params![&file.path, &file.kind, &file.last_opened_at],
        )?;
    }
    tx.commit()
}

/// Remove paths from the list, in one transaction.
pub fn remove_recent_files(conn: &mut Connection, paths: &[String]) -> SqliteResult<()> {
    let tx = conn.transaction()?;
    for path in paths {
        tx.execute("DELETE FROM recent_files WHERE path = ?1", [path])?;
    }
    tx.commit()
}

/// Every stored variable, in `position` order. An empty table is a valid
/// answer — the list starts empty and there is no migration from the old
/// per-tab copies.
pub fn load_query_variables(conn: &Connection) -> SqliteResult<Vec<QueryVariable>> {
    let mut stmt = conn.prepare(
        "SELECT id, name, value, type, connection_ids, mcp_access, name_since FROM query_variables ORDER BY position ASC",
    )?;
    let rows = stmt.query_map([], |row| {
        // NULL (every variable written before scopes) and an unreadable
        // value both read as global.
        let ids: Option<String> = row.get(4)?;
        Ok(QueryVariable {
            id: row.get(0)?,
            name: row.get(1)?,
            value: row.get(2)?,
            kind: row.get(3)?,
            connection_ids: ids.and_then(|j| serde_json::from_str(&j).ok()).unwrap_or_default(),
            mcp_access: row.get(5)?,
            name_since: row.get(6)?,
        })
    })?;
    rows.collect()
}

/// Replace the stored list with `variables`, the array index becoming
/// `position`. One transaction: the table is emptied and rewritten, so a
/// half-old, half-new list can never be observed.
///
/// `name_since` is decided here, not by the caller (see the field): a row
/// that keeps its id and name keeps its stamp, a renamed one is stamped now,
/// and a new one is stamped now unless it brings a stamp of its own (a
/// restored backup's, so a restore does not hide every earlier run).
pub fn save_query_variables(conn: &mut Connection, variables: &[QueryVariable]) -> SqliteResult<()> {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let tx = conn.transaction()?;
    let existing: std::collections::HashMap<String, (String, Option<i64>)> = {
        let mut stmt = tx.prepare("SELECT id, name, name_since FROM query_variables")?;
        let rows = stmt.query_map([], |row| Ok((row.get::<_, String>(0)?, (row.get::<_, String>(1)?, row.get::<_, Option<i64>>(2)?))))?;
        rows.collect::<SqliteResult<_>>()?
    };
    tx.execute("DELETE FROM query_variables", [])?;
    for (position, variable) in variables.iter().enumerate() {
        let name_since = match existing.get(&variable.id) {
            Some((name, since)) if *name == variable.name => *since,
            Some(_) => Some(now),
            None => variable.name_since.or(Some(now)),
        };
        tx.execute(
            "INSERT INTO query_variables (id, name, value, type, position, connection_ids, mcp_access, name_since) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            rusqlite::params![
                variable.id,
                variable.name,
                variable.value,
                variable.kind,
                position as i64,
                // Global stays SQL NULL, as every row before scopes.
                (!variable.connection_ids.is_empty())
                    .then(|| serde_json::to_string(&variable.connection_ids).unwrap_or_default()),
                // Off stays SQL NULL, as every row before this column.
                variable.mcp_access.as_deref().filter(|a| *a != "off"),
                name_since,
            ],
        )?;
    }
    tx.commit()?;
    Ok(())
}

#[cfg(test)]
mod query_variable_tests {
    use super::*;

    fn db() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        create_schema(&conn).unwrap();
        conn
    }

    /// The stored list without its `name_since` stamps, which the save sets.
    fn loaded_unstamped(conn: &Connection) -> Vec<QueryVariable> {
        let mut loaded = load_query_variables(conn).unwrap();
        for v in &mut loaded {
            v.name_since = None;
        }
        loaded
    }

    fn stamp(conn: &Connection, id: &str) -> Option<i64> {
        load_query_variables(conn).unwrap().into_iter().find(|v| v.id == id).and_then(|v| v.name_since)
    }

    /// The save decides when a variable took its name: a caller cannot
    /// back-date one, and a name taken later never reads as the earlier one.
    #[test]
    fn name_since_is_stamped_by_the_save() {
        let mut conn = db();
        let before = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as i64;
        save_query_variables(&mut conn, &[variable("a", "api_key", "s3cret", "text")]).unwrap();
        let created = stamp(&conn, "a").expect("a new variable is stamped");
        assert!(created >= before);

        // Same id, same name: the stamp stays, whatever the caller sends.
        conn.execute("UPDATE query_variables SET name_since = 1000 WHERE id = 'a'", []).unwrap();
        let back_dated = QueryVariable { name_since: Some(5), value: "other".into(), ..variable("a", "api_key", "", "text") };
        save_query_variables(&mut conn, &[back_dated]).unwrap();
        assert_eq!(stamp(&conn, "a"), Some(1000));

        // Renamed: stamped now, not what the caller sends.
        let renamed = QueryVariable { name_since: Some(5), ..variable("a", "token", "other", "text") };
        save_query_variables(&mut conn, &[renamed]).unwrap();
        assert!(stamp(&conn, "a").unwrap() >= before);

        // Deleted, and the name taken by another variable: stamped now.
        save_query_variables(&mut conn, &[]).unwrap();
        save_query_variables(&mut conn, &[variable("b", "api_key", "x", "text")]).unwrap();
        assert!(stamp(&conn, "b").unwrap() >= before);
    }

    /// A row written before the column has no stamp, and keeps none while
    /// its name stays: it has had the name for as long as anything knows.
    #[test]
    fn an_old_row_keeps_no_stamp_until_it_is_renamed() {
        let mut conn = db();
        save_query_variables(&mut conn, &[variable("a", "env", "p", "text")]).unwrap();
        conn.execute("UPDATE query_variables SET name_since = NULL", []).unwrap();
        save_query_variables(&mut conn, &[variable("a", "env", "q", "text")]).unwrap();
        assert_eq!(stamp(&conn, "a"), None);
        save_query_variables(&mut conn, &[variable("a", "environment", "q", "text")]).unwrap();
        assert!(stamp(&conn, "a").is_some());
    }

    /// A restored backup brings its own stamps for variables the store does
    /// not have, so a restore does not hide every earlier run.
    #[test]
    fn a_new_row_may_bring_its_own_stamp() {
        let mut conn = db();
        let restored = QueryVariable { name_since: Some(1234), ..variable("a", "env", "p", "text") };
        save_query_variables(&mut conn, &[restored]).unwrap();
        assert_eq!(stamp(&conn, "a"), Some(1234));
    }

    fn variable(id: &str, name: &str, value: &str, kind: &str) -> QueryVariable {
        QueryVariable {
            id: id.to_string(),
            name: name.to_string(),
            value: value.to_string(),
            kind: kind.to_string(),
            connection_ids: Vec::new(),
            mcp_access: None,
            name_since: None,
        }
    }

    /// A shared variable keeps its AI apps choice; one that is off stays
    /// NULL in the column and out of the JSON, so its document is unchanged.
    #[test]
    fn mcp_access_round_trip() {
        let mut conn = db();
        let shared = QueryVariable { mcp_access: Some("local".into()), ..variable("a", "env", "p", "text") };
        let off = QueryVariable { mcp_access: Some("off".into()), ..variable("c", "region", "eu", "text") };
        save_query_variables(&mut conn, &[shared.clone(), variable("b", "limit", "5", "number"), off]).unwrap();
        let loaded = loaded_unstamped(&conn);
        assert_eq!(loaded[0].mcp_access.as_deref(), Some("local"));
        assert_eq!(loaded[1].mcp_access, None, "never chosen");
        assert_eq!(loaded[2].mcp_access, None, "off is stored as NULL");
        let json = serde_json::to_string(&shared).unwrap();
        assert!(json.contains(r#""mcpAccess":"local""#), "Swift's key: {json}");
        let json = serde_json::to_string(&loaded[1]).unwrap();
        assert!(!json.contains("mcpAccess"), "left out when off: {json}");
        let old: QueryVariable = serde_json::from_str(r#"{"id":"x","name":"n"}"#).unwrap();
        assert_eq!(old.mcp_access, None, "a document from before the key");
    }

    /// A store from before the column gains it, with every variable off.
    #[test]
    fn mcp_access_column_is_added_to_an_old_table() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "CREATE TABLE query_variables (id TEXT PRIMARY KEY, name TEXT NOT NULL, value TEXT NOT NULL DEFAULT '',
                 type TEXT NOT NULL DEFAULT 'literal', position INTEGER NOT NULL);
             INSERT INTO query_variables (id, name, value, type, position) VALUES ('a', 'token', 's3cret', 'text', 0);",
        ).unwrap();
        create_schema(&conn).unwrap();
        let loaded = loaded_unstamped(&conn);
        assert_eq!(loaded.len(), 1);
        assert_eq!(loaded[0].mcp_access, None, "an older variable is not shared with AI apps");
    }

    /// A linked variable keeps its connections; a global one stays NULL in
    /// the column and keeps its JSON unchanged.
    #[test]
    fn connection_ids_round_trip() {
        let mut conn = db();
        let linked = QueryVariable { connection_ids: vec!["prod".into(), "staging".into()], ..variable("a", "env", "p", "text") };
        save_query_variables(&mut conn, &[linked.clone(), variable("b", "limit", "5", "number")]).unwrap();
        let loaded = loaded_unstamped(&conn);
        assert_eq!(loaded[0].connection_ids, ["prod", "staging"]);
        assert!(loaded[1].connection_ids.is_empty(), "global");
        let raw: Option<String> = conn
            .query_row("SELECT connection_ids FROM query_variables WHERE id = 'b'", [], |r| r.get(0)).unwrap();
        assert_eq!(raw, None, "a global variable is NULL in the column");
        let json = serde_json::to_string(&linked).unwrap();
        assert!(json.contains(r#""connectionIds":["prod","staging"]"#), "Swift's key: {json}");
    }

    #[test]
    fn round_trips_three_in_order() {
        let mut conn = db();
        let saved = vec![
            variable("c", "target_ip", "10.0.0.1", "text"),
            variable("a", "limit", "50", "number"),
            variable("b", "note", "it's \"quoted\"\nand multi-line", "literal"),
        ];
        save_query_variables(&mut conn, &saved).unwrap();
        let loaded = loaded_unstamped(&conn);
        assert_eq!(loaded, saved, "array order, not id order, is the stored order");
    }

    #[test]
    fn replace_with_one_keeps_only_that_one() {
        let mut conn = db();
        save_query_variables(&mut conn, &[variable("a", "x", "1", "literal"), variable("b", "y", "2", "literal")]).unwrap();
        save_query_variables(&mut conn, &[variable("b", "y", "3", "number")]).unwrap();
        let loaded = loaded_unstamped(&conn);
        assert_eq!(loaded, vec![variable("b", "y", "3", "number")]);
    }

    #[test]
    fn replace_with_empty_clears_the_table() {
        let mut conn = db();
        save_query_variables(&mut conn, &[variable("a", "x", "1", "literal")]).unwrap();
        save_query_variables(&mut conn, &[]).unwrap();
        assert!(loaded_unstamped(&conn).is_empty());
    }

    /// `type` is opaque to Rust: a value written by a newer Swift build must
    /// come back exactly as stored, never rejected or normalised.
    #[test]
    fn unknown_type_survives_verbatim() {
        let mut conn = db();
        save_query_variables(&mut conn, &[variable("a", "x", "1", "hexadecimal")]).unwrap();
        assert_eq!(loaded_unstamped(&conn)[0].kind, "hexadecimal");
    }

    /// The Date, Timestamp and List types (2026-10-28) carry their sub-option
    /// in the raw string; each one, and its stored value form, round-trips.
    #[test]
    fn date_timestamp_and_list_types_round_trip() {
        let mut conn = db();
        let vars = vec![
            variable("a", "d", "2026-10-28", "date"),
            variable("b", "t", "now", "timestamp"),
            variable("c", "tz", "2026-10-28 14:30:00 America/New_York", "timestamptz"),
            variable("d", "names", "a\nb'c", "list_text"),
            variable("e", "ids", "1\n2.5\n-3", "list_number"),
        ];
        save_query_variables(&mut conn, &vars).unwrap();
        assert_eq!(loaded_unstamped(&conn), vars);
    }

    /// The JSON keys are the Swift CodingKeys: `type`, not `kind`, and a
    /// missing `value`/`type` takes the defaults.
    #[test]
    fn json_keys_match_swift() {
        let v = variable("a", "x", "1", "bool");
        let json = serde_json::to_string(&v).unwrap();
        assert_eq!(json, r#"{"id":"a","name":"x","value":"1","type":"bool"}"#);
        let sparse: QueryVariable = serde_json::from_str(r#"{"id":"b","name":"y"}"#).unwrap();
        assert_eq!(sparse, variable("b", "y", "", "literal"));
    }
}

/// Read the stored session back: windows ordered by `window_index`, each
/// window's tabs ordered by `tab_index`. An empty table is a valid answer —
/// it means nothing to restore, not an error.
///
/// Rows are grouped by `window_id`, and the ORDER BY is what makes one pass
/// enough: every row of a window arrives together and in tab order.
pub fn load_session(conn: &Connection) -> SqliteResult<Session> {
    let mut stmt = conn.prepare(
        "SELECT tab_index, window_id, window_index, frame, workspace_id, name,
                name_is_custom, connection_id, schema_name, sql, cursor_position,
                variables_json, is_active, cards_json, source_path, saved_query_id,
                mcp_allowed_apps_json, mcp_restrict_to_schema
         FROM session_tabs ORDER BY window_index, window_id, tab_index",
    )?;
    let rows = stmt.query_map([], |row| {
        let name_is_custom: i64 = row.get(6)?;
        let is_active: i64 = row.get(12)?;
        let mcp_restrict_to_schema: i64 = row.get(17)?;
        Ok((
            row.get::<_, String>(1)?,
            row.get::<_, i64>(2)?,
            row.get::<_, Option<String>>(3)?,
            SessionTab {
                tab_index: row.get(0)?,
                workspace_id: row.get(4)?,
                name: row.get(5)?,
                name_is_custom: name_is_custom != 0,
                connection_id: row.get(7)?,
                schema_name: row.get(8)?,
                sql: row.get(9)?,
                cursor_position: row.get(10)?,
                variables_json: row.get(11)?,
                is_active: is_active != 0,
                cards_json: row.get(13)?,
                source_path: row.get(14)?,
                saved_query_id: row.get(15)?,
                mcp_allowed_apps_json: row.get(16)?,
                mcp_restrict_to_schema: mcp_restrict_to_schema != 0,
            },
        ))
    })?;

    let mut windows: Vec<SessionWindow> = Vec::new();
    for row in rows {
        let (window_id, window_index, frame, tab) = row?;
        match windows.last_mut() {
            Some(last) if last.window_id == window_id => last.tabs.push(tab),
            _ => windows.push(SessionWindow {
                window_id,
                window_index,
                frame,
                tabs: vec![tab],
            }),
        }
    }
    Ok(Session { windows })
}

// ==================== Query History ====================

/// How long Query History is kept, and how many entries at most.
///
/// Replaces the hardcoded `HISTORY_RETENTION_DAYS: i64 = 90` at
/// `sqlite.rs`. Both limits apply: whichever removes a row first wins, so a
/// user who asks for "forever, at most 500 entries" gets exactly that.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HistoryPrunePolicy {
    /// Days to keep. 0 means forever.
    pub retention_days: u32,
    /// Most entries to keep, newest first. 0 means no ceiling.
    pub max_entries: u32,
}

impl Default for HistoryPrunePolicy {
    /// The values the app had before this was a setting, so an existing
    /// installation prunes exactly as it did.
    fn default() -> Self {
        HistoryPrunePolicy { retention_days: 90, max_entries: 0 }
    }
}

impl HistoryPrunePolicy {
    /// Whether anything at all would be removed. A policy that removes
    /// nothing must not run the DELETEs: they are the expensive part of
    /// `save_query_history`, and running them to delete nothing is the
    /// whole cost with none of the benefit.
    pub fn prunes_anything(&self) -> bool {
        self.retention_days > 0 || self.max_entries > 0
    }

    /// The SQLite modifier for the age cut-off, or None when forever.
    pub fn cutoff_modifier(&self) -> Option<String> {
        if self.retention_days == 0 {
            None
        } else {
            Some(format!("-{} days", self.retention_days))
        }
    }
}

#[cfg(test)]
mod history_prune_tests {
    use super::*;

    /// The default must be the literal the code had before the setting
    /// existed, or an upgrade silently changes how much history a user keeps.
    #[test]
    fn default_matches_the_old_hardcoded_value() {
        let policy = HistoryPrunePolicy::default();
        assert_eq!(policy.retention_days, 90, "90 days is what sqlite.rs had");
        assert_eq!(policy.max_entries, 0, "there was no count ceiling before");
        assert_eq!(policy.cutoff_modifier().as_deref(), Some("-90 days"));
        assert!(policy.prunes_anything());
    }

    #[test]
    fn forever_with_no_ceiling_prunes_nothing() {
        let policy = HistoryPrunePolicy { retention_days: 0, max_entries: 0 };
        assert!(!policy.prunes_anything());
        assert_eq!(policy.cutoff_modifier(), None);
    }

    #[test]
    fn a_count_ceiling_alone_still_prunes() {
        let policy = HistoryPrunePolicy { retention_days: 0, max_entries: 500 };
        assert!(policy.prunes_anything(), "forever, but at most 500 entries");
        assert_eq!(policy.cutoff_modifier(), None, "and no age cut-off");
    }

    #[test]
    fn cutoff_modifier_is_the_sqlite_form() {
        let policy = HistoryPrunePolicy { retention_days: 7, max_entries: 0 };
        assert_eq!(policy.cutoff_modifier().as_deref(), Some("-7 days"));
    }
}


/// Save a query history entry with optional cached results (and prune entries older than 90 days)
pub fn save_query_history(
    conn: &Connection,
    entry: &QueryHistoryEntry,
    result_columns_json: Option<&str>,
    result_rows_json: Option<&str>,
    result_row_identity_json: Option<&str>,
) -> SqliteResult<()> {
    save_query_history_with_policy(
        conn, entry, result_columns_json, result_rows_json, result_row_identity_json,
        HistoryPrunePolicy::default(),
    )
}

/// `save_query_history`, pruning by the USER's policy rather than the
/// built-in default.
///
/// The default overload exists for the dozens of tests that do not care, but
/// production must call THIS one: passing `HistoryPrunePolicy::default()`
/// from the call site is the hardcoded 90-day literal wearing a struct, which
/// is the thing the policy was written to remove.
pub fn save_query_history_with_policy(
    conn: &Connection,
    entry: &QueryHistoryEntry,
    result_columns_json: Option<&str>,
    result_rows_json: Option<&str>,
    result_row_identity_json: Option<&str>,
    policy: HistoryPrunePolicy,
) -> SqliteResult<()> {
    // History never keeps a password or secret key (`commands::redact`);
    // a server error can quote the statement, so its message too.
    let sql = crate::commands::redact::redact_secrets(&entry.sql);
    let error_message = crate::commands::redact::redact_opt(entry.error_message.as_deref());

    // Compress result data if present
    let compressed_columns = result_columns_json.and_then(|s| compress_data(s).ok());
    let compressed_rows = result_rows_json.and_then(|s| compress_data(s).ok());
    let compressed_identity = result_row_identity_json.and_then(|s| compress_data(s).ok());

    conn.execute(
        r#"
        INSERT INTO query_history (id, connection_id, connection_name, sql, row_count, execution_time_ms, executed_at, result_columns, result_rows, schema, column_count, table_names, source, result_row_identity, status, error_message)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)
        "#,
        (
            &entry.id,
            &entry.connection_id,
            &entry.connection_name,
            sql.as_ref(),
            &entry.row_count,
            entry.execution_time_ms,
            &entry.executed_at,
            &compressed_columns.as_deref(),
            &compressed_rows.as_deref(),
            &entry.schema,
            &entry.column_count,
            &entry.table_names,
            &entry.source,
            &compressed_identity.as_deref(),
            &entry.status,
            error_message.as_deref(),
        ),
    )?;

    prune_query_history(conn, policy)?;

    Ok(())
}

/// A history row's result blobs, compressed. Made BEFORE the store lock is
/// taken: the gzip is the part whose cost grows with the result, and every
/// other store call waits on that lock.
pub struct HistoryResultBlobs {
    columns: Option<Vec<u8>>,
    rows: Option<Vec<u8>>,
    row_identity: Option<Vec<u8>>,
}

impl HistoryResultBlobs {
    pub fn compress(result_columns_json: &str, result_rows_json: &str, result_row_identity_json: Option<&str>) -> Self {
        HistoryResultBlobs {
            columns: compress_data(result_columns_json).ok(),
            rows: compress_data(result_rows_json).ok(),
            row_identity: result_row_identity_json.and_then(|s| compress_data(s).ok()),
        }
    }

    /// Compress a result whose rows are already encoded as a binary PRB1 block,
    /// avoiding JSON serialization and parsing on save and reopen.
    pub fn compress_block(result_columns_json: &str, result_rows_block: &[u8], result_row_identity_json: Option<&str>) -> Self {
        HistoryResultBlobs {
            columns: compress_data(result_columns_json).ok(),
            rows: compress_bytes(result_rows_block).ok(),
            row_identity: result_row_identity_json.and_then(|s| compress_data(s).ok()),
        }
    }
}

/// Attach the cached result blobs to a history row that was inserted without
/// them, so the caller can run this off the query's critical path:
/// `execute_query` inserts the row first — Swift attaches the new id to a
/// workspace the moment it has it, so the row must exist by then — and hands
/// the gzip (`HistoryResultBlobs::compress`) and this write to a blocking task.
///
/// Returns how many rows changed. Zero is not an error: the row may have been
/// pruned between the insert and this write, and a blob for a row that is gone
/// has nowhere to go.
pub fn attach_query_history_result(conn: &Connection, entry_id: &str, blobs: &HistoryResultBlobs) -> SqliteResult<usize> {
    conn.execute(
        "UPDATE query_history SET result_columns = ?2, result_rows = ?3, result_row_identity = ?4 WHERE id = ?1",
        (
            entry_id,
            &blobs.columns.as_deref(),
            &blobs.rows.as_deref(),
            &blobs.row_identity.as_deref(),
        ),
    )
}

/// What `clear_query_history` removes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClearHistoryScope {
    /// Everything.
    All,
    /// Entries older than this many days.
    OlderThanDays(u32),
}

/// Clear Query History, and return how many history rows went.
///
/// History rows are deleted first, then the workspaces that have none left.
/// That order matters: a workspace is the parent, and deleting it first would
/// leave its rows orphaned rather than removed. The FTS triggers on
/// `query_history` keep `query_history_fts` in step on their own, so the
/// search index needs no separate pass.
pub fn clear_query_history(conn: &Connection, scope: ClearHistoryScope) -> SqliteResult<usize> {
    let deleted = match scope {
        ClearHistoryScope::All => conn.execute("DELETE FROM query_history", [])?,
        ClearHistoryScope::OlderThanDays(days) => {
            let cutoff = format!("-{} days", days);
            let upper = cutoff_upper_bound(days);
            // A row belongs to its workspace's last activity when it has one,
            // and to its own timestamp when it does not (legacy rows). Using
            // `executed_at` for a workspace row would strand old rows under a
            // workspace the user is still using.
            let by_workspace = conn.execute(
                "DELETE FROM query_history WHERE workspace_id IN
                     (SELECT id FROM workspaces WHERE last_activity_at <= ?2 AND datetime(last_activity_at) < datetime('now', ?1))",
                (&cutoff, &upper),
            )?;
            let legacy = conn.execute(
                "DELETE FROM query_history
                  WHERE workspace_id IS NULL AND executed_at <= ?2 AND datetime(executed_at) < datetime('now', ?1)",
                (&cutoff, &upper),
            )?;
            by_workspace + legacy
        }
    };

    // Workspaces with nothing left in them. `workspaces` is not touched for
    // any other reason: a workspace the user still has open keeps its row.
    conn.execute(
        "DELETE FROM workspaces WHERE id NOT IN
             (SELECT DISTINCT workspace_id FROM query_history WHERE workspace_id IS NOT NULL)",
        [],
    )?;

    // The user cleared history to get the space back: give it to the disk now.
    if let Err(e) = reclaim_free_pages(conn) {
        log::warn!("Could not give the store's free pages back: {}", e);
    }

    Ok(deleted)
}

/// How many history rows a clear would remove, without removing them. The
/// confirmation dialog says the number before the user agrees to it.
pub fn count_query_history(conn: &Connection, scope: ClearHistoryScope) -> SqliteResult<usize> {
    let count: i64 = match scope {
        ClearHistoryScope::All => conn.query_row("SELECT COUNT(*) FROM query_history", [], |r| r.get(0))?,
        ClearHistoryScope::OlderThanDays(days) => {
            let cutoff = format!("-{} days", days);
            let upper = cutoff_upper_bound(days);
            conn.query_row(
                "SELECT COUNT(*) FROM query_history
                  WHERE (workspace_id IN
                            (SELECT id FROM workspaces WHERE last_activity_at <= ?2 AND datetime(last_activity_at) < datetime('now', ?1)))
                     OR (workspace_id IS NULL AND executed_at <= ?2 AND datetime(executed_at) < datetime('now', ?1))",
                (&cutoff, &upper),
                |r| r.get(0),
            )?
        }
    };
    Ok(count.max(0) as usize)
}

/// Drop history the policy says is past keeping. Runs roughly every 100
/// queries, because the DELETEs are the expensive part of saving one.
///
/// Separate from `save_query_history` so a test can drive it directly rather
/// than saving a hundred rows to make the counter come round.
fn prune_query_history(conn: &Connection, policy: HistoryPrunePolicy) -> SqliteResult<()> {
    use std::sync::atomic::{AtomicU32, Ordering};
    static PRUNE_COUNTER: AtomicU32 = AtomicU32::new(0);
    if PRUNE_COUNTER.fetch_add(1, Ordering::Relaxed) % 100 != 0 {
        return Ok(());
    }
    prune_query_history_now(conn, policy)
}

/// The prune itself, with no sampling. `prune_query_history` is this behind
/// the counter.
pub fn prune_query_history_now(conn: &Connection, policy: HistoryPrunePolicy) -> SqliteResult<()> {
    if !policy.prunes_anything() {
        return Ok(());
    }
    if let Some(cutoff) = policy.cutoff_modifier() {
        let upper = cutoff_upper_bound(policy.retention_days);
        // Drop stale workspaces (by last activity) and their children.
        conn.execute(
            "DELETE FROM query_history WHERE workspace_id IN
                (SELECT id FROM workspaces WHERE last_activity_at <= ?2 AND datetime(last_activity_at) < datetime('now', ?1))",
            (&cutoff, &upper),
        )?;
        conn.execute(
            "DELETE FROM workspaces WHERE last_activity_at <= ?2 AND datetime(last_activity_at) < datetime('now', ?1)",
            (&cutoff, &upper),
        )?;
        // Drop stale legacy (workspace_id IS NULL) rows by their own executed_at.
        conn.execute(
            "DELETE FROM query_history WHERE workspace_id IS NULL AND executed_at <= ?2 AND datetime(executed_at) < datetime('now', ?1)",
            (&cutoff, &upper),
        )?;
    }

    // The count ceiling, newest kept. Applied after the age cut-off so the
    // two compose: "90 days, and at most 500 of those".
    if policy.max_entries > 0 {
        conn.execute(
            "DELETE FROM query_history WHERE id NOT IN (
                 SELECT id FROM query_history ORDER BY datetime(executed_at) DESC LIMIT ?1
             )",
            [policy.max_entries as i64],
        )?;
        // A workspace with no history rows left is an empty shell.
        conn.execute(
            "DELETE FROM workspaces WHERE id NOT IN (
                 SELECT DISTINCT workspace_id FROM query_history WHERE workspace_id IS NOT NULL
             )",
            [],
        )?;
    }

    Ok(())
}

/// Create or update a workspace. Connection identity + created_at are set only
/// on first insert. Editor snapshot fields are always refreshed. A non-custom
/// upsert never overwrites an existing custom name.
pub fn upsert_workspace(conn: &Connection, w: &crate::models::WorkspaceUpsert) -> SqliteResult<()> {
    let now = chrono::Utc::now().to_rfc3339();
    conn.execute(
        r#"
        INSERT INTO workspaces
            (id, name, name_is_custom, connection_id, connection_name,
             editor_text, variables_json, cursor_position, created_at, last_activity_at, cards_json)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?9, ?10)
        ON CONFLICT(id) DO UPDATE SET
            editor_text = excluded.editor_text,
            cards_json = COALESCE(excluded.cards_json, workspaces.cards_json),
            variables_json = excluded.variables_json,
            cursor_position = excluded.cursor_position,
            last_activity_at = excluded.last_activity_at,
            name = CASE WHEN excluded.name_is_custom = 1 THEN excluded.name ELSE workspaces.name END,
            name_is_custom = CASE WHEN excluded.name_is_custom = 1 THEN 1 ELSE workspaces.name_is_custom END
        "#,
        (
            &w.id,
            &w.name,
            &(w.name_is_custom as i64),
            &w.connection_id,
            &w.connection_name,
            &w.editor_text,
            &w.variables_json,
            &w.cursor_position,
            &now,
            &w.cards_json,
        ),
    )?;
    Ok(())
}

const WORKSPACE_BUDGET_BYTES: i64 = 100 * 1024 * 1024; // 100 MB compressed

/// Stamp a query_history row with its workspace association + result-tab display
/// metadata, then enforce the per-workspace blob budget by demoting oldest cached
/// results to "SQL only".
pub fn associate_result_to_workspace(
    conn: &Connection,
    a: &crate::models::ResultAssociation,
) -> SqliteResult<()> {
    // `COALESCE` on the line range and the name, plain assignment on the rest.
    // The range and the name are the two fields a caller can legitimately have
    // nothing to say about — a browse action sits at no editor line, an ordinary
    // run authors no name — and this row may already hold a name the user typed.
    // Erasing that on a re-association would be a silent data loss.
    conn.execute(
        "UPDATE query_history
            SET workspace_id = ?1, result_order = ?2, color_index = ?3, raw_sql = ?4,
                line_start   = COALESCE(?5, line_start),
                line_end     = COALESCE(?6, line_end),
                custom_label = COALESCE(?7, custom_label),
                card_id      = COALESCE(?9, card_id),
                card_version = COALESCE(?10, card_version),
                card_notes   = CASE WHEN ?11 IS NULL THEN card_notes
                                    WHEN ?11 = ''    THEN NULL
                                    ELSE ?11 END
          WHERE id = ?8",
        (
            &a.workspace_id, a.result_order, a.color_index,
            crate::commands::redact::redact_opt(a.raw_sql.as_deref()).as_deref(),
            a.line_start, a.line_end, a.custom_label.as_deref(), &a.history_id,
            a.card_id.as_deref(), a.card_version, a.card_notes.as_deref(),
        ),
    )?;
    enforce_workspace_budget(conn, &a.workspace_id)?;
    Ok(())
}

/// Drop cached blobs from the oldest results in a workspace until the total
/// compressed blob size is within WORKSPACE_BUDGET_BYTES. Rows are kept (SQL only).
pub fn enforce_workspace_budget(conn: &Connection, workspace_id: &str) -> SqliteResult<()> {
    let mut stmt = conn.prepare(
        "SELECT id, COALESCE(LENGTH(result_columns),0) + COALESCE(LENGTH(result_rows),0)
                  + COALESCE(LENGTH(result_row_identity),0) AS sz
         FROM query_history
         WHERE workspace_id = ?1 AND result_columns IS NOT NULL
         ORDER BY result_order ASC, executed_at ASC",
    )?;
    let sizes: Vec<(String, i64)> = stmt
        .query_map([workspace_id], |row| Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?)))?
        .collect::<SqliteResult<Vec<_>>>()?;

    for id in results_to_demote(&sizes, WORKSPACE_BUDGET_BYTES) {
        conn.execute(
            "UPDATE query_history SET result_columns = NULL, result_rows = NULL, result_row_identity = NULL WHERE id = ?1",
            [&id],
        )?;
    }
    Ok(())
}

/// Attach the IDs of each summary's queries whose SQL matched the filter.
///
/// `scoped_match` must already be column-filtered to `sql` and `card_notes`.
/// `query_history_fts` also indexes `connection_name`, and an unscoped match on
/// a connection name would mark every query in the workspace, which tells the
/// user nothing.
///
/// The query is restricted to the workspaces in `summaries`, so rows for
/// workspaces outside the current page are never read.
///
/// IDs come back in `result_order ASC, executed_at ASC` — the same order
/// `load_workspace` returns its rows in, so the ID list and the preview rows
/// agree.
fn attach_matching_result_ids(
    conn: &Connection,
    scoped_match: &str,
    summaries: &mut [crate::models::WorkspaceSummary],
) -> SqliteResult<()> {
    use std::collections::HashMap;

    if summaries.is_empty() {
        return Ok(());
    }

    // Restrict to the workspaces on this page. Without it, a one-character
    // filter prefix-matches most of the 90-day history and this runs on every
    // debounced keystroke while the metadata mutex is held. The caller's limit
    // is 200, so the bound variable count stays far below SQLite's cap.
    //
    // `IN (...)` never matches NULL, so this also subsumes the previous
    // `qh.workspace_id IS NOT NULL` test — unassociated history rows are
    // excluded by the IN list itself.
    let holes = (1..=summaries.len())
        .map(|i| format!("?{}", i))
        .collect::<Vec<_>>()
        .join(",");
    let sql = format!(
        "SELECT qh.workspace_id, qh.id FROM query_history qh
         WHERE qh.workspace_id IN ({})
           AND qh.rowid IN (SELECT rowid FROM query_history_fts WHERE query_history_fts MATCH ?{})
         ORDER BY qh.result_order ASC, qh.executed_at ASC",
        holes,
        summaries.len() + 1
    );

    let mut params: Vec<&dyn rusqlite::ToSql> =
        summaries.iter().map(|s| &s.id as &dyn rusqlite::ToSql).collect();
    params.push(&scoped_match);

    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(params.as_slice(), |row| {
        Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
    })?;

    let mut by_workspace: HashMap<String, Vec<String>> = HashMap::new();
    for row in rows {
        let (workspace_id, result_id) = row?;
        by_workspace.entry(workspace_id).or_default().push(result_id);
    }

    for summary in summaries.iter_mut() {
        if let Some(ids) = by_workspace.remove(&summary.id) {
            summary.matching_result_ids = ids;
        }
    }
    Ok(())
}

/// Load workspace summaries, newest activity first. When `search` is set, a
/// workspace matches if its name/editor_text match OR any child query SQL matches.
pub fn load_workspaces(
    conn: &Connection,
    search: Option<&str>,
    limit: i64,
    offset: i64,
) -> SqliteResult<Vec<crate::models::WorkspaceSummary>> {
    let mut sql = String::from(
        "SELECT w.id, w.name, w.name_is_custom, w.connection_name, w.last_activity_at,
                (SELECT COUNT(*) FROM query_history qh WHERE qh.workspace_id = w.id) AS query_count,
                (SELECT COUNT(DISTINCT qh.connection_id) FROM query_history qh WHERE qh.workspace_id = w.id) AS distinct_db_count
         FROM workspaces w WHERE 1=1",
    );
    let mut params: Vec<Box<dyn rusqlite::ToSql>> = Vec::new();
    let mut idx = 1;

    if let Some(q) = search {
        // Guard on the *escaped* expression, not the raw input. A filter of
        // whitespace only is non-empty but tokenises to nothing, and `MATCH ''`
        // is an FTS5 syntax error that only the caller's fallback hides.
        let escaped = escape_fts5_query(q);
        if !escaped.is_empty() {
            sql.push_str(&format!(
                " AND (w.rowid IN (SELECT rowid FROM workspaces_fts WHERE workspaces_fts MATCH ?{i})
                       OR w.id IN (SELECT qh.workspace_id FROM query_history qh
                                   WHERE qh.workspace_id IS NOT NULL
                                     AND qh.rowid IN (SELECT rowid FROM query_history_fts WHERE query_history_fts MATCH ?{i})))",
                i = idx
            ));
            params.push(Box::new(escaped));
            idx += 1;
        }
    }

    sql.push_str(&format!(" ORDER BY w.last_activity_at DESC LIMIT ?{} OFFSET ?{}", idx, idx + 1));
    params.push(Box::new(limit));
    params.push(Box::new(offset));

    let params_refs: Vec<&dyn rusqlite::ToSql> = params.iter().map(|p| p.as_ref()).collect();
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(params_refs.as_slice(), |row| {
        let name: Option<String> = row.get(1)?;
        let name_is_custom: i64 = row.get(2)?;
        let connection_name: String = row.get(3)?;
        let distinct_db_count: i64 = row.get(6)?;
        Ok(crate::models::WorkspaceSummary {
            id: row.get(0)?,
            name: resolve_workspace_name(name.as_deref(), name_is_custom != 0, &connection_name, distinct_db_count),
            connection_name,
            distinct_db_count,
            query_count: row.get(5)?,
            last_activity_at: row.get(4)?,
            matching_result_ids: Vec::new(),
        })
    })?;
    let mut summaries: Vec<crate::models::WorkspaceSummary> =
        rows.collect::<SqliteResult<Vec<_>>>()?;

    // Which individual queries matched, for marking rows in the preview pane.
    //
    // The error is logged and then swallowed on purpose. If it escaped, the
    // fallback in commands::workspace::load_workspaces would re-run the whole
    // load with `search: None` — turning a lost highlight into a lost filter,
    // and showing every workspace. A lost highlight is the smaller failure, so
    // the filtered list below is returned as-is with the highlights missing.
    if let Some(q) = search {
        if let Some(scoped) = escape_fts5_query_scoped(q, "sql card_notes") {
            if let Err(e) = attach_matching_result_ids(conn, &scoped, &mut summaries) {
                log::warn!("Match-highlight IDs unavailable, list still filtered: {}", e);
            }
        }
    }

    Ok(summaries)
}

/// Load a workspace with its ordered child results (metadata only; blobs are
/// fetched per-result via get_query_history_result).
pub fn load_workspace(conn: &Connection, id: &str) -> SqliteResult<Option<crate::models::WorkspaceDetail>> {
    let head = conn.query_row(
        "SELECT id, name, name_is_custom, connection_id, connection_name, editor_text, variables_json, cursor_position,
                cards_json
         FROM workspaces WHERE id = ?1",
        [id],
        |row| {
            let name: Option<String> = row.get(1)?;
            let name_is_custom: i64 = row.get(2)?;
            let connection_name: String = row.get(4)?;
            // Custom only when the custom name is there to show: the same rule
            // `resolve_workspace_name` applies.
            let custom = name_is_custom != 0 && name.as_deref().is_some_and(|n| !n.is_empty());
            Ok((
                row.get::<_, String>(0)?,
                resolve_workspace_name(name.as_deref(), name_is_custom != 0, &connection_name, 1),
                custom,
                row.get::<_, String>(3)?,
                connection_name,
                row.get::<_, String>(5)?,
                row.get::<_, String>(6)?,
                row.get::<_, Option<i64>>(7)?,
                row.get::<_, Option<String>>(8)?,
            ))
        },
    );

    let (wid, resolved_name, name_is_custom, connection_id, connection_name, editor_text, variables_json, cursor_position, cards_json) =
        match head {
            Ok(v) => v,
            Err(rusqlite::Error::QueryReturnedNoRows) => return Ok(None),
            Err(e) => return Err(e),
        };

    let mut stmt = conn.prepare(
        "SELECT id, sql, result_order, color_index, custom_label, row_count, column_count,
                schema, table_names, (result_columns IS NOT NULL) AS has_results,
                execution_time_ms, executed_at, chart_view_state_json, raw_sql,
                line_start, line_end, status, error_message, card_id, card_version
         FROM query_history WHERE workspace_id = ?1
         ORDER BY result_order ASC, executed_at ASC",
    )?;
    let results = stmt
        .query_map([id], |row| {
            Ok(crate::models::WorkspaceResultMeta {
                id: row.get(0)?,
                sql: row.get(1)?,
                result_order: row.get(2)?,
                color_index: row.get(3)?,
                custom_label: row.get(4)?,
                row_count: row.get(5)?,
                column_count: row.get(6)?,
                schema: row.get(7)?,
                table_names: row.get(8)?,
                has_results: row.get(9)?,
                execution_time_ms: row.get(10)?,
                executed_at: row.get(11)?,
                chart_view_state_json: row.get(12)?,
                raw_sql: row.get(13)?,
                line_start: row.get(14)?,
                line_end: row.get(15)?,
                status: row.get(16)?,
                error_message: row.get(17)?,
                card_id: row.get(18)?,
                card_version: row.get(19)?,
            })
        })?
        .collect::<SqliteResult<Vec<_>>>()?;

    let mut connection_ids: Vec<String> = conn
        .prepare("SELECT DISTINCT connection_id FROM query_history WHERE workspace_id = ?1")?
        .query_map([id], |row| row.get::<_, String>(0))?
        .collect::<SqliteResult<Vec<_>>>()?;
    connection_ids.push(connection_id.clone());
    connection_ids.sort();
    connection_ids.dedup();

    Ok(Some(crate::models::WorkspaceDetail {
        id: wid,
        name: resolved_name,
        connection_id,
        connection_name,
        editor_text,
        variables_json,
        cursor_position,
        results,
        cards_json,
        name_is_custom,
        connection_ids,
    }))
}

/// Rename a workspace (sets it custom so auto-naming stops overriding it). Also
/// bumps last_activity_at so a workspace the user deliberately renamed to keep
/// isn't pruned out from under them at the retention horizon.
pub fn rename_workspace(conn: &Connection, id: &str, name: &str) -> SqliteResult<bool> {
    let now = chrono::Utc::now().to_rfc3339();
    let n = conn.execute(
        "UPDATE workspaces SET name = ?1, name_is_custom = 1, last_activity_at = ?3 WHERE id = ?2",
        (name, id, &now),
    )?;
    Ok(n > 0)
}

/// Delete a workspace and cascade-delete its child results.
pub fn delete_workspace(conn: &Connection, id: &str) -> SqliteResult<bool> {
    conn.execute("DELETE FROM query_history WHERE workspace_id = ?1", [id])?;
    let n = conn.execute("DELETE FROM workspaces WHERE id = ?1", [id])?;
    Ok(n > 0)
}

/// Delete a single child result from a workspace.
pub fn delete_workspace_result(conn: &Connection, result_id: &str) -> SqliteResult<bool> {
    let n = conn.execute(
        "DELETE FROM query_history WHERE id = ?1 AND workspace_id IS NOT NULL",
        [result_id],
    )?;
    Ok(n > 0)
}

/// A query card was deleted: let go of the rows its runs stored in the
/// workspace. The history rows stay, "SQL only", as the budget leaves them.
/// Returns how many rows held results.
pub fn drop_workspace_card_results(conn: &Connection, workspace_id: &str, card_id: &str) -> SqliteResult<usize> {
    conn.execute(
        "UPDATE query_history
            SET result_columns = NULL, result_rows = NULL, result_row_identity = NULL
          WHERE workspace_id = ?1 AND card_id = ?2 AND result_columns IS NOT NULL",
        [workspace_id, card_id],
    )
}

/// Update a child result's display metadata (custom label, color index, card
/// notes).
///
/// `None` means "leave this field alone", so a caller changing only the colour
/// need not know the name. That leaves no way to express "clear the name", which
/// a result-tab rename needs — an emptied field restores the name derived from
/// the query — so the EMPTY STRING is that instruction: `Some("")` sets
/// `custom_label` back to NULL. An empty name is not a name, so nothing is lost
/// by spending the value this way. `card_notes` follows the same rule.
pub fn update_result_meta(
    conn: &Connection,
    result_id: &str,
    custom_label: Option<&str>,
    color_index: Option<i64>,
    card_notes: Option<&str>,
) -> SqliteResult<bool> {
    let n = conn.execute(
        "UPDATE query_history
         SET custom_label = CASE WHEN ?2 IS NULL THEN custom_label
                                 WHEN ?2 = ''    THEN NULL
                                 ELSE ?2 END,
             color_index  = COALESCE(?3, color_index),
             card_notes   = CASE WHEN ?4 IS NULL THEN card_notes
                                 WHEN ?4 = ''    THEN NULL
                                 ELSE ?4 END
         WHERE id = ?1",
        (result_id, custom_label, color_index, card_notes),
    )?;
    Ok(n > 0)
}

/// Persist a chart view-state JSON blob (view mode + chart config) for a result.
pub fn update_result_chart_state(
    conn: &Connection,
    result_id: &str,
    json: &str,
) -> SqliteResult<bool> {
    let n = conn.execute(
        "UPDATE query_history SET chart_view_state_json = ?2 WHERE id = ?1",
        (result_id, json),
    )?;
    Ok(n > 0)
}

/// Duplicate a workspace (new id) including its children and cached blobs.
/// Returns the new workspace id.
pub fn duplicate_workspace(conn: &Connection, id: &str) -> SqliteResult<Option<String>> {
    let tx = conn.unchecked_transaction()?;
    let exists: bool = tx
        .query_row("SELECT COUNT(*) FROM workspaces WHERE id = ?1", [id], |r| r.get::<_, i64>(0))
        .map(|c| c > 0)
        .unwrap_or(false);
    if !exists {
        return Ok(None);
    }
    let new_id = uuid::Uuid::new_v4().to_string();
    let now = chrono::Utc::now().to_rfc3339();
    tx.execute(
        "INSERT INTO workspaces
            (id, name, name_is_custom, connection_id, connection_name, editor_text, variables_json, cursor_position, created_at, last_activity_at, cards_json)
         SELECT ?1,
                CASE WHEN name IS NULL THEN NULL ELSE name || ' (copy)' END,
                name_is_custom, connection_id, connection_name, editor_text, variables_json, cursor_position, ?2, ?2, cards_json
         FROM workspaces WHERE id = ?3",
        (&new_id, &now, id),
    )?;
    // Copy children with fresh ids, preserving order/blobs/metadata.
    let rows: Vec<_> = {
        let mut stmt = tx.prepare(
            "SELECT connection_id, connection_name, sql, row_count, execution_time_ms, executed_at,
                    result_columns, result_rows, schema, column_count, table_names,
                    result_order, color_index, custom_label, chart_view_state_json, raw_sql,
                    line_start, line_end, status, error_message,
                    card_id, card_version, result_row_identity, source, card_notes
             FROM query_history WHERE workspace_id = ?1 ORDER BY result_order ASC, executed_at ASC",
        )?;
        let mapped = stmt
            .query_map([id], |r| {
                Ok((
                    r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?,
                    r.get::<_, Option<i64>>(3)?, r.get::<_, i64>(4)?, r.get::<_, String>(5)?,
                    r.get::<_, Option<Vec<u8>>>(6)?, r.get::<_, Option<Vec<u8>>>(7)?,
                    r.get::<_, Option<String>>(8)?, r.get::<_, Option<i64>>(9)?, r.get::<_, Option<String>>(10)?,
                    r.get::<_, Option<i64>>(11)?, r.get::<_, Option<i64>>(12)?, r.get::<_, Option<String>>(13)?,
                    r.get::<_, Option<String>>(14)?, r.get::<_, Option<String>>(15)?,
                    r.get::<_, Option<i64>>(16)?, r.get::<_, Option<i64>>(17)?,
                    r.get::<_, String>(18)?, r.get::<_, Option<String>>(19)?,
                    r.get::<_, Option<String>>(20)?, r.get::<_, Option<i64>>(21)?,
                    // Copied as whatever SQLite holds (text, or a compressed blob).
                    r.get::<_, rusqlite::types::Value>(22)?, r.get::<_, Option<String>>(23)?,
                    r.get::<_, Option<String>>(24)?,
                ))
            })?
            .collect::<SqliteResult<Vec<_>>>()?;
        mapped
    };
    {
        let mut insert = tx.prepare(
            "INSERT INTO query_history
                (id, connection_id, connection_name, sql, row_count, execution_time_ms, executed_at,
                 result_columns, result_rows, schema, column_count, table_names,
                 workspace_id, result_order, color_index, custom_label, chart_view_state_json, raw_sql,
                 line_start, line_end, status, error_message,
                 card_id, card_version, result_row_identity, source, card_notes)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,?22,?23,?24,?25,?26,?27)",
        )?;
        for row in rows {
            let child_id = uuid::Uuid::new_v4().to_string();
            insert.execute(rusqlite::params![
                child_id, row.0, row.1, row.2, row.3, row.4, row.5,
                row.6, row.7, row.8, row.9, row.10,
                new_id, row.11, row.12, row.13, row.14, row.15,
                row.16, row.17, row.18, row.19,
                row.20, row.21, row.22, row.23, row.24,
            ])?;
        }
    }
    tx.commit()?;
    Ok(Some(new_id))
}

/// Load query history entries with optional filters
pub fn load_query_history(
    conn: &Connection,
    connection_id: Option<&str>,
    search: Option<&str>,
    limit: i64,
    offset: i64,
    only_legacy: bool,
    status_scope: crate::models::HistoryStatusScope,
) -> SqliteResult<Vec<QueryHistoryEntry>> {
    let mut sql = String::from(
        "SELECT id, connection_id, connection_name, sql, row_count, execution_time_ms, executed_at, (result_columns IS NOT NULL) as has_results, schema, column_count, table_names, source, status, error_message, raw_sql FROM query_history WHERE 1=1"
    );
    let mut params: Vec<Box<dyn rusqlite::ToSql>> = Vec::new();
    let mut param_idx = 1;

    if only_legacy {
        sql.push_str(" AND workspace_id IS NULL");
    }

    // No bound parameter: the only value in the fragment is this crate's own
    // `HISTORY_STATUS_OK`. See `HistoryStatusScope::sql_predicate`.
    if let Some(predicate) = status_scope.sql_predicate() {
        sql.push_str(predicate);
    }

    if let Some(cid) = connection_id {
        sql.push_str(&format!(" AND connection_id = ?{}", param_idx));
        params.push(Box::new(cid.to_string()));
        param_idx += 1;
    }

    if let Some(q) = search {
        // Guard on the *escaped* expression, not the raw input. A filter of
        // whitespace only is non-empty but tokenises to nothing, and `MATCH ''`
        // is an FTS5 syntax error that only the caller's fallback hides. The
        // sidebar sends the same filter text here and to load_workspaces, so
        // both call sites need this guard.
        let escaped = escape_fts5_query(q);
        if !escaped.is_empty() {
            sql.push_str(&format!(
                " AND rowid IN (SELECT rowid FROM query_history_fts WHERE query_history_fts MATCH ?{})",
                param_idx
            ));
            params.push(Box::new(escaped));
            param_idx += 1;
        }
    }

    sql.push_str(&format!(" ORDER BY executed_at DESC LIMIT ?{} OFFSET ?{}", param_idx, param_idx + 1));
    params.push(Box::new(limit));
    params.push(Box::new(offset));

    let params_refs: Vec<&dyn rusqlite::ToSql> = params.iter().map(|p| p.as_ref()).collect();

    let mut stmt = conn.prepare(&sql)?;
    let entries = stmt.query_map(params_refs.as_slice(), |row| {
        Ok(QueryHistoryEntry {
            id: row.get(0)?,
            connection_id: row.get(1)?,
            connection_name: row.get(2)?,
            sql: row.get(3)?,
            row_count: row.get(4)?,
            execution_time_ms: row.get(5)?,
            executed_at: row.get(6)?,
            has_results: row.get(7)?,
            schema: row.get(8)?,
            column_count: row.get(9)?,
            table_names: row.get(10)?,
            source: row.get(11)?,
            status: row.get(12)?,
            error_message: row.get(13)?,
            raw_sql: row.get(14)?,
        })
    })?;

    entries.collect()
}

/// Delete a single query history entry
pub fn delete_query_history_entry(conn: &Connection, entry_id: &str) -> SqliteResult<bool> {
    let rows_affected = conn.execute("DELETE FROM query_history WHERE id = ?1", [entry_id])?;
    Ok(rows_affected > 0)
}

/// Batch delete query history entries by IDs in transaction-wrapped chunks.
pub fn batch_delete_query_history_entries(conn: &Connection, ids: &[String]) -> SqliteResult<usize> {
    if ids.is_empty() {
        return Ok(0);
    }
    let tx = conn.unchecked_transaction()?;
    let mut total = 0usize;
    for chunk in ids.chunks(DELETE_CHUNK_SIZE) {
        let placeholders: Vec<String> = (1..=chunk.len()).map(|i| format!("?{}", i)).collect();
        let sql = format!(
            "DELETE FROM query_history WHERE id IN ({})",
            placeholders.join(", ")
        );
        let params: Vec<&dyn rusqlite::ToSql> =
            chunk.iter().map(|id| id as &dyn rusqlite::ToSql).collect();
        total += tx.execute(&sql, params.as_slice())?;
    }
    tx.commit()?;
    Ok(total)
}

/// Load cached result data for a specific history entry (decompresses if gzip-compressed).
/// The third element is the row identity block, absent for an entry saved
/// before that column existed.
pub fn get_query_history_result(
    conn: &Connection,
    entry_id: &str,
) -> SqliteResult<Option<(String, String, Option<String>)>> {
    get_query_history_result_blobs(conn, entry_id)?
        .map(decode_query_history_result)
        .transpose()
}

/// The stored blobs of a history entry's cached result — columns, rows and
/// row identity — as written (gzip, or legacy text). Only the read needs the
/// connection: a caller holding the metadata lock should release it before
/// `decode_query_history_result`, because the gunzip of a large result is the
/// slow part and every other store call waits on that lock.
pub fn get_query_history_result_blobs(
    conn: &Connection,
    entry_id: &str,
) -> SqliteResult<Option<(Vec<u8>, Vec<u8>, Option<Vec<u8>>)>> {
    let mut stmt = conn.prepare(
        "SELECT result_columns, result_rows, result_row_identity FROM query_history WHERE id = ?1 AND result_columns IS NOT NULL"
    )?;
    let mut rows = stmt.query([entry_id])?;
    if let Some(row) = rows.next()? {
        Ok(Some((row.get(0)?, row.get(1)?, row.get(2)?)))
    } else {
        Ok(None)
    }
}

/// Decompress the blobs `get_query_history_result_blobs` read, keeping PRB1
/// row blocks intact without converting them to JSON. Needs no connection.
pub fn decode_query_history_result_raw(
    (columns_raw, rows_raw, identity_raw): (Vec<u8>, Vec<u8>, Option<Vec<u8>>),
) -> SqliteResult<(String, StoredResultRows, Option<String>)> {
    let bad_data = |e: String| {
        rusqlite::Error::ToSqlConversionFailure(Box::new(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            e,
        )))
    };
    let columns = decompress_or_passthrough(columns_raw).map_err(bad_data)?;
    let rows_bytes = decompress_bytes_or_passthrough(rows_raw).map_err(bad_data)?;
    let rows = if rows_bytes.starts_with(b"PRB1") {
        StoredResultRows::Block(rows_bytes)
    } else {
        StoredResultRows::Json(String::from_utf8(rows_bytes).map_err(|e| bad_data(e.to_string()))?)
    };
    let identity = identity_raw
        .map(|raw| decompress_or_passthrough(raw).map_err(bad_data))
        .transpose()?;
    Ok((columns, rows, identity))
}

/// Decompress the blobs `get_query_history_result_blobs` read into JSON text.
/// Transparently converts stored PRB1 blocks to JSON for legacy callers/tests.
pub fn decode_query_history_result(
    blobs: (Vec<u8>, Vec<u8>, Option<Vec<u8>>),
) -> SqliteResult<(String, String, Option<String>)> {
    let bad_data = |e: String| {
        rusqlite::Error::ToSqlConversionFailure(Box::new(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            e,
        )))
    };
    let (columns, rows, identity) = decode_query_history_result_raw(blobs)?;
    let rows_str = match rows {
        StoredResultRows::Json(s) => s,
        StoredResultRows::Block(block) => {
            crate::commands::result_block::to_json_rows(&block).map_err(bad_data)?
        }
    };
    Ok((columns, rows_str, identity))
}

#[cfg(test)]
mod workspace_name_tests {
    use super::resolve_workspace_name;

    #[test]
    fn custom_name_wins() {
        assert_eq!(resolve_workspace_name(Some("My Analysis"), true, "prod-db", 3), "My Analysis");
    }
    #[test]
    fn single_db_uses_connection_name() {
        assert_eq!(resolve_workspace_name(None, false, "prod-db", 1), "prod-db");
    }
    #[test]
    fn multi_db_appends_plus_n() {
        assert_eq!(resolve_workspace_name(None, false, "prod-db", 3), "prod-db +2");
    }
    #[test]
    fn zero_dbs_falls_back_to_connection_name() {
        assert_eq!(resolve_workspace_name(None, false, "prod-db", 0), "prod-db");
    }
    #[test]
    fn empty_connection_name_is_untitled() {
        assert_eq!(resolve_workspace_name(None, false, "", 1), "Untitled");
    }
    #[test]
    fn custom_but_empty_falls_back() {
        assert_eq!(resolve_workspace_name(Some(""), true, "prod-db", 1), "prod-db");
    }
}

#[cfg(test)]
mod budget_tests {
    use super::results_to_demote;

    fn ids(v: &[&str]) -> Vec<String> { v.iter().map(|s| s.to_string()).collect() }

    #[test]
    fn under_budget_demotes_nothing() {
        let sizes = vec![("a".into(), 10i64), ("b".into(), 20)];
        assert_eq!(results_to_demote(&sizes, 100), Vec::<String>::new());
    }
    #[test]
    fn demotes_oldest_first_until_under_budget() {
        let sizes = vec![("a".into(), 50i64), ("b".into(), 40), ("c".into(), 30)];
        assert_eq!(results_to_demote(&sizes, 100), ids(&["a"]));
    }
    #[test]
    fn demotes_multiple_when_needed() {
        let sizes = vec![("a".into(), 60i64), ("b".into(), 60), ("c".into(), 60)];
        assert_eq!(results_to_demote(&sizes, 100), ids(&["a", "b"]));
    }
    #[test]
    fn exactly_at_budget_demotes_nothing() {
        let sizes = vec![("a".into(), 100i64)];
        assert_eq!(results_to_demote(&sizes, 100), Vec::<String>::new());
    }
}

/// Real SQLite round-trip tests for the workspace storage layer: init_database
/// creates a real on-disk DB, and every assertion here reads back through the
/// actual rusqlite row -> struct decode path (not hand-built structs), per the
/// project lesson that pure composer tests miss decode bugs.
#[cfg(test)]
mod workspace_roundtrip_tests {
    use super::*;
    use crate::models::{ResultAssociation, WorkspaceUpsert};
    use std::path::PathBuf;

    /// Unique temp dir per test so parallel `cargo test` runs never collide.
    fn temp_db_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("pharos_test_{}_{}", tag, uuid::Uuid::new_v4()))
    }

    /// Real "now" (offset by a few seconds for ordering) so entries never trip
    /// the 90-day retention prune that save_query_history runs periodically.
    fn now_offset(seconds: i64) -> String {
        (chrono::Utc::now() + chrono::Duration::seconds(seconds)).to_rfc3339()
    }

    fn history_entry(id: &str, connection_id: &str, connection_name: &str, executed_at: &str) -> QueryHistoryEntry {
        QueryHistoryEntry {
            id: id.to_string(),
            connection_id: connection_id.to_string(),
            connection_name: connection_name.to_string(),
            sql: format!("SELECT * FROM t_{}", id),
            row_count: Some(3),
            execution_time_ms: 12,
            executed_at: executed_at.to_string(),
            has_results: false, // not written by save_query_history; derived on read
            schema: Some("public".to_string()),
            column_count: Some(2),
            table_names: Some("t".to_string()),
            source: None,
            status: crate::models::HISTORY_STATUS_OK.to_string(),
            error_message: None,
            raw_sql: None,
        }
    }

    /// The ordinary association: a run that recorded no editor line range and
    /// authored no name. Tests that care about those two fields build the struct
    /// themselves.
    fn assoc(
        history_id: &str, workspace_id: &str, result_order: i64, color_index: i64,
        raw_sql: Option<&str>,
    ) -> ResultAssociation {
        ResultAssociation { card_id: Default::default(), card_version: Default::default(), card_notes: Default::default(),
            history_id: history_id.to_string(),
            workspace_id: workspace_id.to_string(),
            result_order,
            color_index,
            raw_sql: raw_sql.map(str::to_string),
            line_start: None,
            line_end: None,
            custom_label: None,
        }
    }

    #[test]
    fn whitespace_only_filter_behaves_as_no_filter() {
        let dir = temp_db_dir("ws_blank_filter");
        let conn = init_database(&dir).expect("init_database");
        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws1".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "SELECT 1".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: None,
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        // Before the guard this built `MATCH ''`, an FTS5 syntax error, which only
        // the caller's fallback hid.
        let summaries = load_workspaces(&conn, Some("   "), 50, 0)
            .expect("a whitespace-only filter must not error");
        assert_eq!(summaries.len(), 1);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn whitespace_only_history_filter_behaves_as_no_filter() {
        // The sidebar sends the same filter text to load_workspaces and to
        // load_query_history, so both call sites need the escaped-expression
        // guard. `"   "` is non-empty but tokenises to nothing, and `MATCH ''`
        // is an FTS5 syntax error that only the caller's fallback hid.
        let dir = temp_db_dir("history_blank_filter");
        let conn = init_database(&dir).expect("init_database");
        let h1 = history_entry("h1", "c1", "prod-db", &now_offset(0));
        save_query_history(&conn, &h1, None, None, None).expect("save h1");

        let entries = load_query_history(&conn, None, Some("   "), 50, 0, false, crate::models::HistoryStatusScope::All)
            .expect("a whitespace-only filter must not error");
        assert_eq!(entries.len(), 1, "the filter must be ignored, not applied");
        assert_eq!(entries[0].id, "h1");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ---------------------------------------------------------------------
    // Failed queries in history (plan §5.2 D)
    // ---------------------------------------------------------------------

    /// The migration's whole promise: a database written before the `status`
    /// column existed opens, and the rows already in it are UNCHANGED and read
    /// back as successes.
    ///
    /// The old database is built by hand, with the `query_history` shape this
    /// file created before any of the later migrations, so the test exercises
    /// the real ALTER path rather than a fresh `CREATE TABLE`.
    #[test]
    fn an_old_database_migrates_and_its_rows_are_unchanged() {
        let dir = temp_db_dir("history_status_migration");
        std::fs::create_dir_all(&dir).expect("create dir");

        {
            let old = Connection::open(dir.join("pharos.db")).expect("open old db");
            old.execute_batch(
                "CREATE TABLE query_history (
                     id TEXT PRIMARY KEY,
                     connection_id TEXT NOT NULL,
                     connection_name TEXT NOT NULL,
                     sql TEXT NOT NULL,
                     row_count INTEGER,
                     execution_time_ms INTEGER NOT NULL,
                     executed_at TEXT NOT NULL
                 );",
            )
            .expect("old schema");
            old.execute(
                "INSERT INTO query_history (id, connection_id, connection_name, sql, row_count, execution_time_ms, executed_at)
                 VALUES ('legacy', 'c1', 'prod-db', 'SELECT 1', 7, 42, ?1)",
                [now_offset(0)],
            )
            .expect("old row");
        }

        let conn = init_database(&dir).expect("init_database migrates the old file");

        let has_status: i64 = conn
            .query_row("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'status'", [], |r| r.get(0))
            .expect("pragma");
        assert_eq!(has_status, 1, "the migration must add `status`");
        let has_error: i64 = conn
            .query_row("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'error_message'", [], |r| r.get(0))
            .expect("pragma");
        assert_eq!(has_error, 1, "the migration must add `error_message`");
        let has_index: i64 = conn
            .query_row("SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'idx_query_history_status'", [], |r| r.get(0))
            .expect("sqlite_master");
        assert_eq!(has_index, 1, "the migration must index `status`");

        let loaded = load_query_history(&conn, None, None, 50, 0, false, crate::models::HistoryStatusScope::All)
            .expect("load after migration");
        assert_eq!(loaded.len(), 1);
        let row = &loaded[0];
        assert_eq!(row.id, "legacy");
        assert_eq!(row.status, crate::models::HISTORY_STATUS_OK, "an existing row is a success");
        assert_eq!(row.error_message, None);
        // Unchanged, field by field: a migration that rewrote a row would be
        // the failure this test exists to catch.
        assert_eq!(row.sql, "SELECT 1");
        assert_eq!(row.row_count, Some(7));
        assert_eq!(row.execution_time_ms, 42);
        assert_eq!(row.connection_name, "prod-db");

        // …and it is still there under "Succeeded", which is what the scope
        // control will ask for.
        let succeeded = load_query_history(&conn, None, None, 50, 0, false, crate::models::HistoryStatusScope::Succeeded)
            .expect("load succeeded");
        assert_eq!(succeeded.len(), 1);
        let failed = load_query_history(&conn, None, None, 50, 0, false, crate::models::HistoryStatusScope::Failed)
            .expect("load failed");
        assert!(failed.is_empty(), "a migrated row must never read as a failure");

        // Running the migration a second time must not fail or duplicate.
        drop(conn);
        let conn = init_database(&dir).expect("init_database is idempotent");
        assert_eq!(
            load_query_history(&conn, None, None, 50, 0, false, crate::models::HistoryStatusScope::All)
                .expect("reload").len(),
            1
        );

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A failed row round-trips its status and its message, and each scope
    /// answers with exactly its own rows.
    #[test]
    fn status_scope_splits_successes_from_failures() {
        let dir = temp_db_dir("history_status_scope");
        let conn = init_database(&dir).expect("init_database");

        let ok = history_entry("h_ok", "c1", "prod-db", &now_offset(0));
        let mut boom = history_entry("h_error", "c1", "prod-db", &now_offset(1));
        boom.status = crate::models::HISTORY_STATUS_ERROR.to_string();
        boom.error_message = Some("relation \"nope\" does not exist".to_string());
        boom.row_count = None;
        let mut stopped = history_entry("h_cancelled", "c1", "prod-db", &now_offset(2));
        stopped.status = crate::models::HISTORY_STATUS_CANCELLED.to_string();
        stopped.error_message = Some("cancelled".to_string());

        save_query_history(&conn, &ok, None, None, None).expect("save ok");
        save_query_history(&conn, &boom, None, None, None).expect("save error");
        save_query_history(&conn, &stopped, None, None, None).expect("save cancelled");

        let all = load_query_history(&conn, None, None, 50, 0, false, crate::models::HistoryStatusScope::All)
            .expect("all");
        assert_eq!(all.len(), 3);

        let succeeded = load_query_history(&conn, None, None, 50, 0, false, crate::models::HistoryStatusScope::Succeeded)
            .expect("succeeded");
        assert_eq!(succeeded.iter().map(|e| e.id.as_str()).collect::<Vec<_>>(), vec!["h_ok"]);

        let failed = load_query_history(&conn, None, None, 50, 0, false, crate::models::HistoryStatusScope::Failed)
            .expect("failed");
        let mut ids: Vec<&str> = failed.iter().map(|e| e.id.as_str()).collect();
        ids.sort();
        assert_eq!(ids, vec!["h_cancelled", "h_error"], "cancelled is a failure, not a success");

        let decoded = failed.iter().find(|e| e.id == "h_error").expect("the error row");
        assert_eq!(decoded.status, crate::models::HISTORY_STATUS_ERROR);
        assert_eq!(decoded.error_message.as_deref(), Some("relation \"nope\" does not exist"));
        assert_eq!(decoded.row_count, None, "a failed run produced no rows, which is not zero rows");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A workspace holds the failures its tab produced beside its results, and
    /// `load_workspace` says which is which — the rebuild in
    /// `ContentViewController` reads exactly this field to skip them.
    #[test]
    fn load_workspace_marks_a_failed_child() {
        let dir = temp_db_dir("workspace_failed_child");
        let conn = init_database(&dir).expect("init_database");

        upsert_workspace(&conn, &WorkspaceUpsert { cards_json: Default::default(),
            id: "ws1".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "SELECT 1".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: Some(0),
        })
        .expect("upsert_workspace");

        let ok = history_entry("h_ok", "c1", "prod-db", &now_offset(0));
        let mut boom = history_entry("h_error", "c1", "prod-db", &now_offset(1));
        boom.status = crate::models::HISTORY_STATUS_ERROR.to_string();
        boom.error_message = Some("syntax error at or near \"SELCT\"".to_string());
        save_query_history(&conn, &ok, Some(r#"[{"name":"id"}]"#), Some(r#"[[1]]"#), None).expect("save ok");
        save_query_history(&conn, &boom, None, None, None).expect("save error");
        associate_result_to_workspace(&conn, &assoc("h_ok", "ws1", 0, 0, None)).expect("associate ok");
        // -1 is the order `record_failed_query` uses: a failure takes no
        // result-tab slot.
        associate_result_to_workspace(&conn, &assoc("h_error", "ws1", -1, 0, None)).expect("associate error");

        let detail = load_workspace(&conn, "ws1").expect("load_workspace").expect("ws1 exists");
        assert_eq!(detail.results.len(), 2, "the failure is a child of the workspace too");
        let failed = detail.results.iter().find(|r| r.id == "h_error").expect("failed child present");
        assert_eq!(failed.status, crate::models::HISTORY_STATUS_ERROR);
        assert_eq!(failed.error_message.as_deref(), Some("syntax error at or near \"SELCT\""));
        assert!(!failed.has_results, "a failed run cached nothing");
        let good = detail.results.iter().find(|r| r.id == "h_ok").expect("ok child present");
        assert_eq!(good.status, crate::models::HISTORY_STATUS_OK);

        // A duplicate keeps each child's status — a copied failure must not
        // become a copied success.
        let copy_id = duplicate_workspace(&conn, "ws1").expect("duplicate").expect("duplicated");
        let copy = load_workspace(&conn, &copy_id).expect("load copy").expect("copy exists");
        let mut statuses: Vec<&str> = copy.results.iter().map(|r| r.status.as_str()).collect();
        statuses.sort();
        assert_eq!(statuses, vec!["error", "ok"]);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn workspace_full_lifecycle_roundtrip() {
        let dir = temp_db_dir("workspace_full");
        let conn = init_database(&dir).expect("init_database");

        // 1 + 2. Upsert workspace, connection "prod-db".
        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws1".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "SELECT 1".to_string(),
            variables_json: r#"[{"id":"v1","name":"x","value":"1","type":"literal"}]"#.to_string(),
            cursor_position: Some(5),
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        // 3. Two history rows on distinct connections; only h1 gets a cached blob.
        let h1 = history_entry("h1", "c1", "prod-db", &now_offset(0));
        let h2 = history_entry("h2", "c2", "other-db", &now_offset(1));
        save_query_history(&conn, &h1, Some(r#"[{"name":"id"}]"#), Some(r#"[[1]]"#), None).expect("save h1");
        save_query_history(&conn, &h2, None, None, None).expect("save h2");
        associate_result_to_workspace(&conn, &assoc("h1", "ws1", 0, 0, None)).expect("associate h1");
        associate_result_to_workspace(&conn, &assoc("h2", "ws1", 1, 1, None)).expect("associate h2");

        // 4. load_workspaces: resolved name ("prod-db +1" for 2 distinct dbs),
        // query_count, distinct_db_count all come back through the real decode.
        let summaries = load_workspaces(&conn, None, 50, 0).expect("load_workspaces");
        let summary = summaries.iter().find(|s| s.id == "ws1").expect("ws1 present in summaries");
        assert_eq!(summary.name, "prod-db +1");
        assert_eq!(summary.query_count, 2);
        assert_eq!(summary.distinct_db_count, 2);

        // 5. load_workspace: editor snapshot verbatim + ordered, correctly-decoded children.
        let detail = load_workspace(&conn, "ws1").expect("load_workspace").expect("ws1 exists");
        assert_eq!(detail.id, "ws1");
        assert_eq!(detail.connection_id, "c1");
        assert_eq!(detail.connection_ids, vec!["c1".to_string(), "c2".to_string()],
                   "every connection the workspace's results ran on");
        assert_eq!(detail.connection_name, "prod-db");
        assert_eq!(detail.editor_text, "SELECT 1");
        assert_eq!(detail.variables_json, ws.variables_json);
        assert_eq!(detail.cursor_position, Some(5));
        assert_eq!(detail.results.len(), 2);
        assert!(!detail.name_is_custom, "an unrenamed workspace's name is not custom");

        let r0 = &detail.results[0];
        assert_eq!(r0.id, "h1");
        assert_eq!(r0.sql, h1.sql);
        assert_eq!(r0.result_order, Some(0));
        assert_eq!(r0.color_index, Some(0));
        assert!(r0.has_results, "h1 was saved with a cached blob");
        assert_eq!(r0.row_count, Some(3));
        assert_eq!(r0.column_count, Some(2));
        assert_eq!(r0.schema.as_deref(), Some("public"));
        assert_eq!(r0.table_names.as_deref(), Some("t"));
        assert_eq!(r0.execution_time_ms, 12);
        assert_eq!(r0.executed_at, h1.executed_at);

        let r1 = &detail.results[1];
        assert_eq!(r1.id, "h2");
        assert_eq!(r1.result_order, Some(1));
        assert!(!r1.has_results, "h2 was saved without a cached blob");

        // 6. rename_workspace: custom name wins over auto-resolved name.
        assert!(rename_workspace(&conn, "ws1", "My WS").expect("rename_workspace"));
        let summaries2 = load_workspaces(&conn, None, 50, 0).expect("load_workspaces after rename");
        let summary2 = summaries2.iter().find(|s| s.id == "ws1").expect("ws1 present after rename");
        assert_eq!(summary2.name, "My WS");
        let renamed = load_workspace(&conn, "ws1").expect("load after rename").expect("ws1 exists");
        assert_eq!(renamed.name, "My WS");
        assert!(renamed.name_is_custom, "a renamed workspace reopens with its name locked");

        // 7. delete_workspace: cascades to child query_history rows.
        assert!(delete_workspace(&conn, "ws1").expect("delete_workspace"));
        assert!(load_workspace(&conn, "ws1").expect("load_workspace after delete").is_none());
        let remaining_children: i64 = conn
            .query_row("SELECT COUNT(*) FROM query_history WHERE workspace_id = 'ws1'", [], |r| r.get(0))
            .expect("count remaining children");
        assert_eq!(remaining_children, 0);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn row_identity_block_round_trips() {
        let dir = temp_db_dir("identity_roundtrip");
        let conn = init_database(&dir).expect("init_database");

        let identity = r#"{"rows":[{"pk":"V2:42"}],"tableDisplay":"public.t"}"#;
        let entry = history_entry("h1", "c1", "prod-db", &now_offset(0));
        save_query_history(
            &conn,
            &entry,
            Some(r#"[{"name":"id"}]"#),
            Some(r#"[[1]]"#),
            Some(identity),
        )
        .expect("save h1");

        let (_columns, _rows, loaded_identity) = get_query_history_result(&conn, "h1")
            .expect("get_query_history_result")
            .expect("entry should have cached results");
        assert_eq!(loaded_identity.as_deref(), Some(identity));

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The reopen reads the blobs under the lock and decompresses after it.
    /// The blobs are STORED compressed (so the decode is real work), and the
    /// split read + decode gives exactly what the one-step read gives.
    #[test]
    fn history_result_blobs_decode_outside_the_connection() {
        let dir = temp_db_dir("blobs_split");
        let conn = init_database(&dir).expect("init_database");

        let entry = history_entry("h1", "c1", "prod-db", &now_offset(0));
        let rows = format!("[{}]", (0..500).map(|i| format!("[\"{}\"]", i)).collect::<Vec<_>>().join(","));
        save_query_history(&conn, &entry, Some(r#"[{"name":"id"}]"#), Some(&rows), Some(r#"{"k":1}"#))
            .expect("save h1");

        let blobs = get_query_history_result_blobs(&conn, "h1")
            .expect("read blobs")
            .expect("entry should have cached results");
        assert_eq!(&blobs.1[..2], &[0x1f, 0x8b], "rows are stored gzip-compressed");
        drop(conn); // the decode needs no connection at all

        let (columns, decoded_rows, identity) = decode_query_history_result(blobs).expect("decode");
        assert_eq!(columns, r#"[{"name":"id"}]"#);
        assert_eq!(decoded_rows, rows);
        assert_eq!(identity.as_deref(), Some(r#"{"k":1}"#));

        let conn = init_database(&dir).expect("reopen");
        assert!(get_query_history_result_blobs(&conn, "missing").expect("read").is_none(),
                "an unknown entry has no blobs");
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_entry_saved_without_an_identity_block_reads_back_none() {
        let dir = temp_db_dir("identity_absent");
        let conn = init_database(&dir).expect("init_database");

        let entry = history_entry("h1", "c1", "prod-db", &now_offset(0));
        save_query_history(&conn, &entry, Some(r#"[{"name":"id"}]"#), Some(r#"[[1]]"#), None)
            .expect("save h1");

        let (_columns, _rows, loaded_identity) = get_query_history_result(&conn, "h1")
            .expect("get_query_history_result")
            .expect("entry should have cached results");
        assert_eq!(loaded_identity, None);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// `execute_query` inserts the row first and attaches the blobs from a
    /// blocking task. The two halves must add up to exactly what one save with
    /// blobs stored: same text back, gzip applied, and `has_results` flipping
    /// from false to true at the attach.
    #[test]
    fn blobs_attached_after_the_insert_read_back_like_a_single_save() {
        let dir = temp_db_dir("attach_after_insert");
        let conn = init_database(&dir).expect("init_database");

        let entry = history_entry("h1", "c1", "prod-db", &now_offset(0));
        save_query_history(&conn, &entry, None, None, None).expect("insert row only");
        assert!(
            get_query_history_result(&conn, "h1").expect("get before attach").is_none(),
            "no blobs yet"
        );

        let columns = r#"[{"name":"id","data_type":"int4"}]"#;
        let rows = r#"[["42"],["43"]]"#;
        let identity = r#"{"table_key":"oid:1"}"#;
        let changed = attach_query_history_result(&conn, "h1", &HistoryResultBlobs::compress(columns, rows, Some(identity)))
            .expect("attach");
        assert_eq!(changed, 1);

        let (c, r, i) = get_query_history_result(&conn, "h1")
            .expect("get after attach")
            .expect("blobs present");
        assert_eq!(c, columns);
        assert_eq!(r, rows);
        assert_eq!(i.as_deref(), Some(identity));

        // Stored compressed, as the single-save path stores them.
        let raw: Vec<u8> = conn
            .query_row("SELECT result_rows FROM query_history WHERE id = 'h1'", [], |row| row.get(0))
            .expect("raw blob");
        assert_eq!(&raw[..2], &[0x1f, 0x8b], "rows blob is gzip");

        // A row that was pruned before the task ran: nothing to attach to, not an error.
        let orphan = attach_query_history_result(&conn, "gone", &HistoryResultBlobs::compress(columns, rows, None))
            .expect("attach to a missing row");
        assert_eq!(orphan, 0);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The identity blob must be inside the budget sum AND inside the demotion
    /// UPDATE. Neither edit has compiler enforcement, so the blob sizes below are
    /// chosen to fail if either one is missing: the result_columns blobs alone
    /// total 60MB (under the 100MB budget, so nothing would be demoted if the sum
    /// ignored the identity column), and the demoted row is then read back to
    /// prove the identity blob went away with the rest.
    #[test]
    fn the_budget_counts_and_clears_the_row_identity_blob() {
        let dir = temp_db_dir("identity_budget");
        let conn = init_database(&dir).expect("init_database");

        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws9".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: String::new(),
            variables_json: "[]".to_string(),
            cursor_position: None,
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        for (i, id) in ["h6", "h7", "h8"].iter().enumerate() {
            let entry = history_entry(id, "c1", "prod-db", &now_offset(i as i64));
            save_query_history(&conn, &entry, Some("[]"), Some("[]"), Some("[]")).expect("save history row");
            associate_result_to_workspace(&conn, &assoc(id, "ws9", i as i64, 0, None)).expect("associate");
        }

        // Exact sizes (bypassing gzip): 20MB of columns + 20MB of identity per row.
        // Columns alone are 60MB, under budget; with identity the total is 120MB,
        // over the 100MB budget, so the oldest 40MB must be demoted.
        let blob = |mb: usize| vec![b'a'; mb * 1024 * 1024];
        for id in ["h6", "h7", "h8"] {
            conn.execute(
                "UPDATE query_history SET result_columns = ?1, result_rows = ?2, result_row_identity = ?3 WHERE id = ?4",
                (blob(20), Vec::<u8>::new(), blob(20), id),
            )
            .expect("seed oversized blobs");
        }

        enforce_workspace_budget(&conn, "ws9").expect("enforce_workspace_budget");

        let mut stmt = conn
            .prepare(
                "SELECT id, result_columns IS NOT NULL, result_row_identity IS NOT NULL
                 FROM query_history WHERE workspace_id = 'ws9' ORDER BY result_order ASC",
            )
            .expect("prepare");
        let rows: Vec<(String, bool, bool)> = stmt
            .query_map([], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?, r.get::<_, bool>(2)?))
            })
            .expect("query_map")
            .collect::<SqliteResult<Vec<_>>>()
            .expect("collect");

        assert_eq!(
            rows[0],
            ("h6".to_string(), false, false),
            "the identity blob must count towards the budget and be cleared with the demoted result"
        );
        assert_eq!(rows[1], ("h7".to_string(), true, true));
        assert_eq!(rows[2], ("h8".to_string(), true, true));

        drop(stmt);
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn enforce_workspace_budget_demotes_oldest_over_budget() {
        let dir = temp_db_dir("workspace_budget");
        let conn = init_database(&dir).expect("init_database");

        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws2".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: String::new(),
            variables_json: "[]".to_string(),
            cursor_position: None,
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        for (i, id) in ["h3", "h4", "h5"].iter().enumerate() {
            let entry = history_entry(id, "c1", "prod-db", &now_offset(i as i64));
            save_query_history(&conn, &entry, Some("[]"), Some("[]"), None).expect("save history row");
            associate_result_to_workspace(&conn, &assoc(id, "ws2", i as i64, 0, None)).expect("associate");
        }

        // Overwrite with large blobs (bypassing gzip so sizes are exact) to exercise
        // the real byte-budget SQL: 50MB/40MB/30MB, sum 120MB > 100MB budget, so the
        // oldest (result_order 0) should be demoted, leaving 70MB which fits.
        let blob = |mb: usize| vec![b'a'; mb * 1024 * 1024];
        for (id, mb) in [("h3", 50usize), ("h4", 40), ("h5", 30)] {
            conn.execute(
                "UPDATE query_history SET result_columns = ?1, result_rows = ?2 WHERE id = ?3",
                (blob(mb), Vec::<u8>::new(), id),
            )
            .expect("seed oversized blob");
        }

        enforce_workspace_budget(&conn, "ws2").expect("enforce_workspace_budget");

        let mut stmt = conn
            .prepare("SELECT id, result_columns IS NOT NULL FROM query_history WHERE workspace_id = 'ws2' ORDER BY result_order ASC")
            .expect("prepare");
        let rows: Vec<(String, bool)> = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?)))
            .expect("query_map")
            .collect::<SqliteResult<Vec<_>>>()
            .expect("collect");

        assert_eq!(rows[0], ("h3".to_string(), false), "oldest over-budget result should be demoted");
        assert_eq!(rows[1], ("h4".to_string(), true));
        assert_eq!(rows[2], ("h5".to_string(), true));

        drop(stmt);
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn chart_view_state_round_trips() {
        let dir = temp_db_dir("chart_view_state");
        let conn = init_database(&dir).expect("init_database");

        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws1".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "SELECT 1".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: None,
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        let h1 = history_entry("h1", "c1", "prod-db", &now_offset(0));
        save_query_history(&conn, &h1, Some(r#"[{"name":"id"}]"#), Some(r#"[[1]]"#), None).expect("save h1");
        associate_result_to_workspace(&conn, &assoc("h1", "ws1", 0, 0, None)).expect("associate h1");

        let json = r#"{"viewMode":"chart","chartConfig":{"chartType":"bar"}}"#;
        let ok = update_result_chart_state(&conn, "h1", json).expect("update_result_chart_state");
        assert!(ok, "update returns true");

        let detail = load_workspace(&conn, "ws1").expect("load_workspace").expect("ws1 exists");
        let r = detail.results.iter().find(|r| r.id == "h1").expect("h1 present");
        assert_eq!(r.chart_view_state_json.as_deref(), Some(json));

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn raw_sql_migration_is_idempotent_and_present() {
        let dir = temp_db_dir("raw_sql_migration");
        let conn = init_database(&dir).expect("init 1");
        drop(conn);
        // Second init must not error (idempotent guarded ALTER).
        let conn = init_database(&dir).expect("init 2 idempotent");
        let count: i64 = conn
            .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'raw_sql'")
            .expect("prepare")
            .query_row([], |r| r.get(0))
            .expect("query_row");
        assert_eq!(count, 1, "raw_sql column present after migration");
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Mirrors `raw_sql_migration_is_idempotent_and_present` for the line-range
    /// columns: a guarded ALTER has to survive a second init, and the guard reads
    /// `line_start` only, so `line_end` must be proved present too.
    #[test]
    fn line_range_migration_is_idempotent_and_present() {
        let dir = temp_db_dir("line_range_migration");
        let conn = init_database(&dir).expect("init 1");
        drop(conn);
        let conn = init_database(&dir).expect("init 2 idempotent");
        let count: i64 = conn
            .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history')
                      WHERE name IN ('line_start', 'line_end')")
            .expect("prepare")
            .query_row([], |r| r.get(0))
            .expect("query_row");
        assert_eq!(count, 2, "both line-range columns present after migration");
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn raw_sql_round_trips_through_associate_and_load() {
        let dir = temp_db_dir("raw_sql_round_trip");
        let conn = init_database(&dir).expect("init_database");

        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws1".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "SELECT * FROM users WHERE id = {{id}}".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: None,
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        let h1 = history_entry("h1", "c1", "prod-db", &now_offset(0));
        save_query_history(&conn, &h1, Some(r#"[{"name":"id"}]"#), Some(r#"[[1]]"#), None).expect("save h1");
        associate_result_to_workspace(
            &conn,
            &assoc("h1", "ws1", 0, 0, Some("SELECT * FROM users WHERE id = {{id}}")),
        ).expect("associate h1");

        let detail = load_workspace(&conn, "ws1").expect("load_workspace").expect("ws1 exists");
        let r = detail.results.iter().find(|r| r.id == "h1").expect("h1 present");
        assert_eq!(r.raw_sql.as_deref(), Some("SELECT * FROM users WHERE id = {{id}}"));

        // The history list carries it too: the MCP server goes by its
        // `{{name}}` tokens to leave out a run that used a variable the app
        // may not (Swift's `MCPVariableAccess`). A row that keeps none is None.
        let h2 = history_entry("h2", "c1", "prod-db", &now_offset(1));
        save_query_history(&conn, &h2, None, None, None).expect("save h2");
        let listed = load_query_history(&conn, None, None, 50, 0, false, crate::models::HistoryStatusScope::All)
            .expect("load_query_history");
        let raw = |id: &str| listed.iter().find(|e| e.id == id).expect("listed").raw_sql.clone();
        assert_eq!(raw("h1").as_deref(), Some("SELECT * FROM users WHERE id = {{id}}"));
        assert_eq!(raw("h2"), None);
        let json = serde_json::to_string(listed.iter().find(|e| e.id == "h1").unwrap()).unwrap();
        assert!(json.contains(r#""rawSql":"SELECT * FROM users WHERE id = {{id}}""#), "Swift's key: {json}");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The result tab's derived name ("L1-3: users") is built from the editor
    /// line range, so the range has to survive the round trip — and so does a
    /// name the caller authored at run time (a browse action names its own
    /// result). Before this, neither was written: a reopened workspace could
    /// only ever show the table name.
    #[test]
    fn associate_result_records_line_range_and_authored_name() {
        let dir = temp_db_dir("assoc_line_range");
        let conn = init_database(&dir).expect("init_database");

        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws1".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "SELECT 1".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: None,
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        // h1: an editor segment on lines 4..6, no authored name.
        // h2: a browse action — no line range, but a name of its own.
        let h1 = history_entry("h1", "c1", "prod-db", &now_offset(0));
        let h2 = history_entry("h2", "c1", "prod-db", &now_offset(1));
        save_query_history(&conn, &h1, None, None, None).expect("save h1");
        save_query_history(&conn, &h2, None, None, None).expect("save h2");

        associate_result_to_workspace(&conn, &ResultAssociation {
            line_start: Some(4),
            line_end: Some(6),
            ..assoc("h1", "ws1", 0, 0, None)
        }).expect("associate h1");
        associate_result_to_workspace(&conn, &ResultAssociation {
            custom_label: Some("users (browse)".to_string()),
            ..assoc("h2", "ws1", 1, 1, None)
        }).expect("associate h2");

        let detail = load_workspace(&conn, "ws1").expect("load_workspace").expect("ws1 exists");
        let r0 = detail.results.iter().find(|r| r.id == "h1").expect("h1 present");
        assert_eq!(r0.line_start, Some(4), "line_start survives the round trip");
        assert_eq!(r0.line_end, Some(6), "line_end survives the round trip");
        assert_eq!(r0.custom_label, None, "an ordinary run authors no name");

        let r1 = detail.results.iter().find(|r| r.id == "h2").expect("h2 present");
        assert_eq!(r1.line_start, None, "a browse action sits at no editor line");
        assert_eq!(r1.line_end, None);
        assert_eq!(r1.custom_label.as_deref(), Some("users (browse)"));

        // A rename must not be erased by a later association that says nothing
        // about the name — the COALESCE in associate_result_to_workspace.
        assert!(update_result_meta(&conn, "h1", Some("Revenue"), None, None).expect("rename h1"));
        associate_result_to_workspace(&conn, &assoc("h1", "ws1", 0, 0, None))
            .expect("re-associate h1");
        let detail2 = load_workspace(&conn, "ws1").expect("load again").expect("ws1 exists");
        let r0b = detail2.results.iter().find(|r| r.id == "h1").expect("h1 present");
        assert_eq!(r0b.custom_label.as_deref(), Some("Revenue"), "the rename is kept");
        assert_eq!(r0b.line_start, Some(4), "…and so is the recorded line range");

        // The duplicate carries both new columns.
        let new_id = duplicate_workspace(&conn, "ws1").expect("duplicate").expect("new id");
        let dup = load_workspace(&conn, &new_id).expect("load dup").expect("dup exists");
        let d0 = dup.results.iter().find(|r| r.line_start.is_some()).expect("the ranged child copied");
        assert_eq!(d0.line_start, Some(4), "line_start copied");
        assert_eq!(d0.line_end, Some(6), "line_end copied");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Deleting a card lets go of the rows of every run it stored, and only
    /// its: the history rows stay, and another card's rows are untouched.
    #[test]
    fn drop_workspace_card_results_clears_only_that_cards_rows() {
        let dir = temp_db_dir("drop_card_results");
        let conn = init_database(&dir).expect("init_database");

        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws1".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "SELECT 1".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: None,
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        // h1, h2: two runs of card A. h3: card B.
        for (i, (id, card)) in [("h1", "A"), ("h2", "A"), ("h3", "B")].iter().enumerate() {
            let h = history_entry(id, "c1", "prod-db", &now_offset(i as i64));
            save_query_history(&conn, &h, Some(r#"[{"name":"id"}]"#), Some(r#"[[1]]"#), None).expect("save");
            associate_result_to_workspace(&conn, &ResultAssociation {
                card_id: Some(card.to_string()),
                ..assoc(id, "ws1", i as i64, 0, None)
            }).expect("associate");
        }

        assert_eq!(drop_workspace_card_results(&conn, "ws1", "A").expect("drop"), 2);
        let detail = load_workspace(&conn, "ws1").expect("load_workspace").expect("ws1 exists");
        let held = |id: &str| detail.results.iter().find(|r| r.id == id).expect("row stays").has_results;
        assert!(!held("h1") && !held("h2"), "the deleted card's rows are let go");
        assert!(held("h3"), "another card keeps its rows");
        assert_eq!(drop_workspace_card_results(&conn, "ws1", "A").expect("drop again"), 0);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn duplicate_workspace_preserves_raw_sql_and_chart_state() {
        let dir = temp_db_dir("dup_raw_sql");
        let conn = init_database(&dir).expect("init_database");

        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws1".to_string(),
            name: Some("Orig".to_string()),
            name_is_custom: true,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "SELECT * FROM users WHERE id = {{id}}".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: None,
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        let h1 = history_entry("h1", "c1", "prod-db", &now_offset(0));
        save_query_history(&conn, &h1, Some(r#"[{"name":"id"}]"#), Some(r#"[[1]]"#), None).expect("save h1");
        associate_result_to_workspace(
            &conn,
            &assoc("h1", "ws1", 0, 0, Some("SELECT * FROM users WHERE id = {{id}}")),
        ).expect("associate h1");
        update_result_chart_state(&conn, "h1", r#"{"viewMode":"chart"}"#).expect("chart state");

        let new_id = duplicate_workspace(&conn, "ws1").expect("duplicate").expect("some new id");
        let detail = load_workspace(&conn, &new_id).expect("load").expect("dup exists");
        assert_eq!(detail.results.len(), 1, "child copied");
        let r = &detail.results[0];
        assert_eq!(r.raw_sql.as_deref(), Some("SELECT * FROM users WHERE id = {{id}}"), "raw_sql copied");
        assert_eq!(r.chart_view_state_json.as_deref(), Some(r#"{"viewMode":"chart"}"#), "chart state copied");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Query cards: a workspace, a saved query and a session tab keep their
    /// cards JSON beside the flat text; a result keeps its card id; a
    /// duplicate copies all of it (and the row identity and source it used to
    /// drop); the migration runs twice without harm.
    #[test]
    fn query_cards_persist_beside_their_text() {
        let dir = temp_db_dir("query_cards");
        let mut conn = init_database(&dir).expect("init_database");
        create_schema(&conn).expect("create_schema again: the card migration is idempotent");

        let ws = WorkspaceUpsert {
            id: "ws1".to_string(),
            name: Some("Cards".to_string()),
            name_is_custom: true,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "-- name: A\nSELECT 1;\n".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: None,
            cards_json: Some(r#"{"format":1,"flatHash":"x"}"#.to_string()),
        };
        upsert_workspace(&conn, &ws).expect("upsert with cards");
        // A writer that says nothing about the cards keeps the stored ones.
        upsert_workspace(&conn, &WorkspaceUpsert { cards_json: None, editor_text: "SELECT 2".to_string(), ..ws.clone() })
            .expect("upsert without cards");

        let mut h1 = history_entry("h1", "c1", "prod-db", &now_offset(0));
        h1.source = Some("card".to_string());
        save_query_history(&conn, &h1, Some(r#"[{"name":"a"}]"#), Some("[[1]]"), Some(r#"{"keys":[]}"#)).expect("save h1");
        let mut a = assoc("h1", "ws1", 0, 2, Some("SELECT 1"));
        a.card_id = Some("card-a".to_string());
        a.card_version = Some(2);
        associate_result_to_workspace(&conn, &a).expect("associate with a card");
        // A re-association that names no card keeps the card.
        associate_result_to_workspace(&conn, &assoc("h1", "ws1", 0, 2, Some("SELECT 1"))).expect("re-associate");

        let detail = load_workspace(&conn, "ws1").expect("load").expect("ws1");
        assert_eq!(detail.cards_json.as_deref(), Some(r#"{"format":1,"flatHash":"x"}"#), "cards kept");
        assert_eq!(detail.editor_text, "SELECT 2", "the text is the latest");
        assert_eq!(detail.results[0].card_id.as_deref(), Some("card-a"));
        assert_eq!(detail.results[0].card_version, Some(2));

        let dup_id = duplicate_workspace(&conn, "ws1").expect("duplicate").expect("new id");
        let dup = load_workspace(&conn, &dup_id).expect("load dup").expect("dup");
        assert_eq!(dup.cards_json, detail.cards_json, "the duplicate has the cards");
        assert_eq!(dup.results[0].card_id.as_deref(), Some("card-a"), "and the card id");
        let (identity, source): (rusqlite::types::Value, Option<String>) = conn
            .query_row("SELECT result_row_identity, source FROM query_history WHERE workspace_id = ?1",
                       [&dup_id], |r| Ok((r.get(0)?, r.get(1)?)))
            .expect("dup row");
        assert!(identity != rusqlite::types::Value::Null, "the row identity is copied");
        assert_eq!(source.as_deref(), Some("card"), "the source is copied");

        let q = create_saved_query(&conn, "q1", &CreateSavedQuery {
            name: "Q".to_string(), folder: None, sql: "SELECT 1;".to_string(), connection_id: None,
            variables: None, cards_json: Some("C1".to_string()), schema_name: None,
        }).expect("create saved query");
        assert_eq!(q.cards_json.as_deref(), Some("C1"));
        let kept = update_saved_query(&conn, &UpdateSavedQuery {
            id: "q1".to_string(), name: Some("Q2".to_string()), folder: None, sql: None, variables: None, cards_json: None,
        }).expect("rename").expect("q1");
        assert_eq!(kept.cards_json.as_deref(), Some("C1"), "an update without cards keeps them");
        let changed = update_saved_query(&conn, &UpdateSavedQuery {
            id: "q1".to_string(), name: None, folder: None, sql: None, variables: None, cards_json: Some("C2".to_string()),
        }).expect("update cards").expect("q1");
        assert_eq!(changed.cards_json.as_deref(), Some("C2"));
        assert_eq!(load_saved_queries(&conn).expect("list")[0].cards_json.as_deref(), Some("C2"));

        let session = Session { windows: vec![SessionWindow {
            window_id: "w".to_string(), window_index: 0, frame: None,
            tabs: vec![SessionTab {
                tab_index: 0, workspace_id: None, name: "Query 1".to_string(), name_is_custom: false,
                connection_id: None, schema_name: None, sql: "SELECT 1;".to_string(), cursor_position: 0,
                variables_json: None, is_active: true, cards_json: Some("S".to_string()),
                source_path: Some("/tmp/a.sql".to_string()), saved_query_id: Some("q1".to_string()),
                mcp_allowed_apps_json: Some(r#"["team:T:app.claude"]"#.to_string()),
                mcp_restrict_to_schema: false,
            }],
        }] };
        save_session(&mut conn, &session).expect("save session");
        assert_eq!(load_session(&conn).expect("load session"), session, "a session tab keeps its cards, file and saved query");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// One workspace ("ws1", connection "prod-db") holding two queries with
    /// distinct SQL: h1 mentions `orders`, h2 mentions `customers`.
    ///
    /// Returns the temp dir with the connection so every caller can clean up,
    /// matching the convention of the other tests in this module.
    fn workspace_with_two_queries(tag: &str) -> (Connection, PathBuf) {
        let dir = temp_db_dir(tag);
        let conn = init_database(&dir).expect("init_database");
        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws1".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "SELECT 1".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: None,
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        let mut h1 = history_entry("h1", "c1", "prod-db", &now_offset(0));
        h1.sql = "SELECT * FROM orders WHERE year = 2024".to_string();
        let mut h2 = history_entry("h2", "c1", "prod-db", &now_offset(1));
        h2.sql = "SELECT * FROM customers".to_string();
        save_query_history(&conn, &h1, None, None, None).expect("save h1");
        save_query_history(&conn, &h2, None, None, None).expect("save h2");
        associate_result_to_workspace(&conn, &assoc("h1", "ws1", 0, 0, None)).expect("associate h1");
        associate_result_to_workspace(&conn, &assoc("h2", "ws1", 1, 1, None)).expect("associate h2");
        (conn, dir)
    }

    #[test]
    fn sql_match_returns_only_the_matching_query_id() {
        let (conn, dir) = workspace_with_two_queries("ws_match_sql");
        let summaries = load_workspaces(&conn, Some("orders"), 50, 0).expect("load_workspaces");
        assert_eq!(summaries.len(), 1);
        assert_eq!(summaries[0].matching_result_ids, vec!["h1".to_string()]);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn connection_name_match_marks_no_query() {
        let (conn, dir) = workspace_with_two_queries("ws_match_conn");
        // query_history_fts indexes connection_name, so "prod" lists the workspace.
        // The scoped expression looks at `sql` only, so no individual query matches.
        let summaries = load_workspaces(&conn, Some("prod"), 50, 0).expect("load_workspaces");
        assert_eq!(summaries.len(), 1, "the workspace is still listed");
        assert!(summaries[0].matching_result_ids.is_empty());

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn workspace_name_match_marks_no_query() {
        let (conn, dir) = workspace_with_two_queries("ws_match_name");
        rename_workspace(&conn, "ws1", "Quarterly review").expect("rename_workspace");
        let summaries = load_workspaces(&conn, Some("quarterly"), 50, 0).expect("load_workspaces");
        assert_eq!(summaries.len(), 1);
        assert!(summaries[0].matching_result_ids.is_empty());

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The ids `load_query_history` finds for `q`.
    fn history_ids(conn: &Connection, q: &str) -> Vec<String> {
        let mut ids: Vec<String> = load_query_history(conn, None, Some(q), 50, 0, false, crate::models::HistoryStatusScope::All)
            .expect("load_query_history")
            .into_iter()
            .map(|e| e.id)
            .collect();
        ids.sort();
        ids
    }

    fn matched(conn: &Connection, q: &str) -> Vec<String> {
        load_workspaces(conn, Some(q), 50, 0)
            .expect("load_workspaces")
            .into_iter()
            .flat_map(|s| s.matching_result_ids)
            .collect()
    }

    #[test]
    fn card_notes_are_searched_and_marked() {
        let (conn, dir) = workspace_with_two_queries("ws_match_notes");
        associate_result_to_workspace(&conn, &ResultAssociation {
            card_notes: Some("quarterly churn review".to_string()),
            ..assoc("h2", "ws1", 1, 1, None)
        }).expect("associate h2 with notes");

        assert_eq!(history_ids(&conn, "churn"), vec!["h2".to_string()], "history search finds the notes");
        assert_eq!(matched(&conn, "churn"), vec!["h2".to_string()], "the notes mark their query");

        // An association that says nothing about notes keeps them.
        associate_result_to_workspace(&conn, &assoc("h2", "ws1", 1, 1, None)).expect("re-associate");
        assert_eq!(history_ids(&conn, "churn"), vec!["h2".to_string()]);

        // Editing the notes keeps the index in step (the update trigger).
        assert!(update_result_meta(&conn, "h2", None, None, Some("renewals")).unwrap());
        assert!(history_ids(&conn, "churn").is_empty(), "old notes are gone from the index");
        assert_eq!(history_ids(&conn, "renewals"), vec!["h2".to_string()]);
        // The SQL is still found after the notes changed.
        assert_eq!(history_ids(&conn, "customers"), vec!["h2".to_string()]);

        // The empty string clears them.
        assert!(update_result_meta(&conn, "h2", None, None, Some("")).unwrap());
        assert!(history_ids(&conn, "renewals").is_empty());
        let notes: Option<String> = conn
            .query_row("SELECT card_notes FROM query_history WHERE id = 'h2'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(notes, None);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn duplicate_workspace_copies_card_notes() {
        let (conn, dir) = workspace_with_two_queries("ws_dup_notes");
        update_result_meta(&conn, "h1", None, None, Some("why h1")).unwrap();
        let new_id = duplicate_workspace(&conn, "ws1").expect("duplicate").expect("new id");
        let notes: Vec<Option<String>> = conn
            .prepare("SELECT card_notes FROM query_history WHERE workspace_id = ?1 ORDER BY result_order")
            .unwrap()
            .query_map([&new_id], |r| r.get(0))
            .unwrap()
            .collect::<SqliteResult<_>>()
            .unwrap();
        assert_eq!(notes, vec![Some("why h1".to_string()), None]);
        // The copies are indexed too.
        assert_eq!(history_ids(&conn, "why").len(), 2);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_notes_search_migration_rebuilds_an_old_index() {
        let (conn, dir) = workspace_with_two_queries("ws_notes_migration");
        // Put the index back the way it was before card notes, and give a row
        // notes the old index never saw.
        conn.execute_batch(
            "DROP TRIGGER query_history_ai; DROP TRIGGER query_history_ad; DROP TRIGGER query_history_au;
             DROP TABLE query_history_fts;
             CREATE VIRTUAL TABLE query_history_fts USING fts5(sql, connection_name, content='query_history', content_rowid='rowid');
             CREATE TRIGGER query_history_ai AFTER INSERT ON query_history BEGIN
                 INSERT INTO query_history_fts(rowid, sql, connection_name) VALUES (new.rowid, new.sql, new.connection_name);
             END;
             CREATE TRIGGER query_history_ad AFTER DELETE ON query_history BEGIN
                 INSERT INTO query_history_fts(query_history_fts, rowid, sql, connection_name) VALUES ('delete', old.rowid, old.sql, old.connection_name);
             END;
             INSERT INTO query_history_fts(query_history_fts) VALUES('rebuild');
             UPDATE query_history SET card_notes = 'legacy annotation' WHERE id = 'h1';",
        ).expect("old index");
        assert!(history_ids(&conn, "orders").contains(&"h1".to_string()));

        create_schema(&conn).expect("migrate");
        assert_eq!(history_ids(&conn, "annotation"), vec!["h1".to_string()], "old rows' notes are indexed");
        assert_eq!(history_ids(&conn, "orders"), vec!["h1".to_string()], "old rows' SQL is still indexed");
        create_schema(&conn).expect("migrate again");
        assert_eq!(history_ids(&conn, "annotation"), vec!["h1".to_string()], "a second run changes nothing");

        // Deleting a row takes it out of the index.
        conn.execute("DELETE FROM query_history WHERE id = 'h1'", []).unwrap();
        assert!(history_ids(&conn, "annotation").is_empty());

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn no_filter_yields_empty_match_sets() {
        let (conn, dir) = workspace_with_two_queries("ws_match_none");
        let summaries = load_workspaces(&conn, None, 50, 0).expect("load_workspaces");
        assert_eq!(summaries.len(), 1);
        assert!(summaries[0].matching_result_ids.is_empty());

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn multi_word_filter_can_list_a_workspace_with_no_marked_query() {
        let (conn, dir) = workspace_with_two_queries("ws_match_split");
        // The list filter is unscoped, so h2 matches it: "customers" is in its sql
        // and "prod" is in its connection_name. No single query holds both terms in
        // its sql, so the scoped expression marks nothing.
        let summaries =
            load_workspaces(&conn, Some("customers prod"), 50, 0).expect("load_workspaces");
        assert_eq!(summaries.len(), 1, "the workspace is still listed");
        assert!(summaries[0].matching_result_ids.is_empty());

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn every_matching_query_in_a_workspace_is_listed_in_order() {
        // Two things at once.
        //
        // Accumulation: every other match test asserts 0 or 1 ID, so an
        // overwrite in place of the `entry().or_default().push(...)` would pass
        // them all. Both queries here match, and both must come back.
        //
        // Order: the row inserted SECOND carries result_order 0, so the natural
        // rowid scan order and the result_order the preview pane draws in
        // disagree. Drop or reverse the ORDER BY and this test fails.
        let dir = temp_db_dir("ws_match_both");
        let conn = init_database(&dir).expect("init_database");
        let ws = WorkspaceUpsert { cards_json: Default::default(),
            id: "ws1".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            editor_text: "SELECT 1".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: None,
        };
        upsert_workspace(&conn, &ws).expect("upsert_workspace");

        let mut first = history_entry("h_inserted_first", "c1", "prod-db", &now_offset(0));
        first.sql = "SELECT * FROM orders".to_string();
        let mut second = history_entry("h_inserted_second", "c1", "prod-db", &now_offset(1));
        second.sql = "SELECT * FROM customers".to_string();
        save_query_history(&conn, &first, None, None, None).expect("save first");
        save_query_history(&conn, &second, None, None, None).expect("save second");
        // Deliberately inverted: the second-inserted row is the first tab.
        associate_result_to_workspace(&conn, &assoc("h_inserted_first", "ws1", 1, 0, None))
            .expect("associate first");
        associate_result_to_workspace(&conn, &assoc("h_inserted_second", "ws1", 0, 1, None))
            .expect("associate second");

        let summaries = load_workspaces(&conn, Some("select"), 50, 0).expect("load_workspaces");
        assert_eq!(summaries.len(), 1);
        assert_eq!(
            summaries[0].matching_result_ids,
            vec!["h_inserted_second".to_string(), "h_inserted_first".to_string()],
            "both queries match, ordered by result_order, not by insertion"
        );

        // The IDs must line up with the rows load_workspace hands the preview pane.
        let detail = load_workspace(&conn, "ws1").expect("load_workspace").expect("ws1 exists");
        let detail_order: Vec<String> = detail.results.iter().map(|r| r.id.clone()).collect();
        assert_eq!(
            summaries[0].matching_result_ids, detail_order,
            "the ID list and the preview rows must agree"
        );

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_matching_history_row_with_no_workspace_is_ignored() {
        // The page restriction is an `IN (...)` list of workspace ids, and
        // `IN (...)` never matches NULL. An unassociated history row must
        // therefore never be attributed to a workspace, nor make the load fail.
        let (conn, dir) = workspace_with_two_queries("ws_match_orphan");
        let mut orphan = history_entry("h_orphan", "c1", "prod-db", &now_offset(2));
        orphan.sql = "SELECT * FROM orders_archive".to_string();
        save_query_history(&conn, &orphan, None, None, None).expect("save orphan");
        // Deliberately never associated to a workspace.

        let summaries = load_workspaces(&conn, Some("orders"), 50, 0).expect("load_workspaces");
        assert_eq!(summaries.len(), 1, "the orphan lists no workspace of its own");
        assert_eq!(
            summaries[0].matching_result_ids,
            vec!["h1".to_string()],
            "the workspace reports only its own query"
        );

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn each_listed_workspace_gets_only_its_own_ids() {
        // The paging test uses limit 1, so per-summary partitioning is proven for
        // a single row only. With two rows on one page each must keep its own ID.
        let dir = temp_db_dir("ws_match_two_rows");
        let conn = init_database(&dir).expect("init_database");
        for (workspace_id, history_id, executed_offset) in
            [("ws_a", "h_a", 0i64), ("ws_b", "h_b", 1i64)]
        {
            let ws = WorkspaceUpsert { cards_json: Default::default(),
                id: workspace_id.to_string(),
                name: None,
                name_is_custom: false,
                connection_id: "c1".to_string(),
                connection_name: "prod-db".to_string(),
                editor_text: "SELECT 1".to_string(),
                variables_json: "[]".to_string(),
                cursor_position: None,
            };
            upsert_workspace(&conn, &ws).expect("upsert_workspace");
            let mut h = history_entry(history_id, "c1", "prod-db", &now_offset(executed_offset));
            h.sql = "SELECT * FROM orders".to_string();
            save_query_history(&conn, &h, None, None, None).expect("save history");
            associate_result_to_workspace(&conn, &assoc(history_id, workspace_id, 0, 0, None))
                .expect("associate");
        }

        let summaries = load_workspaces(&conn, Some("orders"), 50, 0).expect("load_workspaces");
        assert_eq!(summaries.len(), 2, "both workspaces are on the page");
        let a = summaries.iter().find(|s| s.id == "ws_a").expect("ws_a listed");
        let b = summaries.iter().find(|s| s.id == "ws_b").expect("ws_b listed");
        assert_eq!(a.matching_result_ids, vec!["h_a".to_string()]);
        assert_eq!(b.matching_result_ids, vec!["h_b".to_string()]);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn punctuation_only_filter_does_not_error() {
        // Same failure class as the whitespace-only filter, but it lands
        // differently. Our tokeniser sees one token, so the filter IS applied:
        // `"-"*` is a well-formed FTS5 expression whose quoted phrase holds
        // nothing indexable, so it matches nothing. The whitespace case skips
        // the filter and lists everything; this one applies it and lists
        // nothing. What both must never do is error, which would drop the
        // caller into its unfiltered fallback and show every workspace.
        let (conn, dir) = workspace_with_two_queries("ws_match_punct");
        let summaries = load_workspaces(&conn, Some("-"), 50, 0)
            .expect("a punctuation-only filter must not error");
        assert!(summaries.is_empty(), "the filter applies and matches nothing");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn matching_result_ids_serialises_as_matching_result_ids_camel_case() {
        // The Swift side declares matchingResultIds as non-optional, so a casing
        // slip here breaks every history load at run time with no compile-time
        // signal on either side of the FFI.
        //
        // Asserted as a whole payload, not just the one key, because this exact
        // string is the fixture that `PharosTests/WorkspaceHistoryMatchTests.swift`
        // decodes. The two must be edited together — that pairing is what proves
        // the Swift struct still matches what Rust emits.
        let summary = crate::models::WorkspaceSummary {
            id: "ws1".to_string(),
            name: "prod-db".to_string(),
            connection_name: "prod-db".to_string(),
            distinct_db_count: 1,
            query_count: 1,
            last_activity_at: "2026-07-31T00:00:00Z".to_string(),
            matching_result_ids: vec!["h1".to_string()],
        };
        let json = serde_json::to_string(&summary).expect("serialise WorkspaceSummary");
        assert_eq!(
            json,
            r#"{"id":"ws1","name":"prod-db","connectionName":"prod-db","distinctDbCount":1,"queryCount":1,"lastActivityAt":"2026-07-31T00:00:00Z","matchingResultIds":["h1"]}"#
        );
    }

    #[test]
    fn matches_for_workspaces_outside_the_page_are_dropped() {
        let dir = temp_db_dir("ws_match_page");
        let conn = init_database(&dir).expect("init_database");
        for (workspace_id, history_id, executed_offset) in
            [("ws_old", "h_old", 0i64), ("ws_new", "h_new", 10i64)]
        {
            let ws = WorkspaceUpsert { cards_json: Default::default(),
                id: workspace_id.to_string(),
                name: None,
                name_is_custom: false,
                connection_id: "c1".to_string(),
                connection_name: "prod-db".to_string(),
                editor_text: "SELECT 1".to_string(),
                variables_json: "[]".to_string(),
                cursor_position: None,
            };
            upsert_workspace(&conn, &ws).expect("upsert_workspace");
            let mut h = history_entry(history_id, "c1", "prod-db", &now_offset(executed_offset));
            h.sql = "SELECT * FROM orders".to_string();
            save_query_history(&conn, &h, None, None, None).expect("save history");
            associate_result_to_workspace(&conn, &assoc(history_id, workspace_id, 0, 0, None))
                .expect("associate");
        }

        // Pin the sort order rather than trusting the two Utc::now() stamps
        // upsert_workspace wrote. to_rfc3339() uses SecondsFormat::AutoSi, which
        // prints 0, 3, 6 or 9 subsecond digits, and the '+' of the "+00:00"
        // suffix (0x2B) sorts below the digits -- so a later stamp printing fewer
        // digits can sort below an earlier one in the text ORDER BY. Millis is a
        // fixed width, so these two compare chronologically. Both stay well
        // inside the 90-day window, or the retention prune would delete them.
        let base = chrono::Utc::now();
        for (workspace_id, seconds_ago) in [("ws_old", 60i64), ("ws_new", 10i64)] {
            let stamp = (base - chrono::Duration::seconds(seconds_ago))
                .to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
            conn.execute(
                "UPDATE workspaces SET last_activity_at = ?1 WHERE id = ?2",
                (&stamp, workspace_id),
            )
            .expect("pin last_activity_at");
        }

        let summaries = load_workspaces(&conn, Some("orders"), 1, 0).expect("load_workspaces");
        assert_eq!(summaries.len(), 1);
        assert_eq!(summaries[0].id, "ws_new");
        assert_eq!(summaries[0].matching_result_ids, vec!["h_new".to_string()]);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// `source` tag column on query_history: chart-aggregation runs (and any other
/// tagged origin) round-trip through save_query_history -> load_query_history,
/// while normal (untagged) runs read back as None. Real on-disk DB + real
/// decode path, per the project lesson that hand-built structs miss decode bugs.
#[cfg(test)]
mod history_source_tests {
    use super::*;
    use std::path::PathBuf;

    fn temp_db_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("pharos_test_{}_{}", tag, uuid::Uuid::new_v4()))
    }

    fn history_entry(id: &str, source: Option<&str>) -> QueryHistoryEntry {
        QueryHistoryEntry {
            id: id.to_string(),
            connection_id: "c1".to_string(),
            connection_name: "prod-db".to_string(),
            sql: format!("SELECT * FROM t_{}", id),
            row_count: Some(3),
            execution_time_ms: 12,
            executed_at: chrono::Utc::now().to_rfc3339(),
            has_results: false,
            schema: None,
            column_count: Some(2),
            table_names: None,
            source: source.map(|s| s.to_string()),
            status: crate::models::HISTORY_STATUS_OK.to_string(),
            error_message: None,
            raw_sql: None,
        }
    }

    #[test]
    fn source_tag_round_trips_and_defaults_to_none() {
        let dir = temp_db_dir("history_source");
        let conn = init_database(&dir).expect("init_database");

        let tagged = history_entry("h_tagged", Some("chart-aggregation"));
        let untagged = history_entry("h_untagged", None);
        save_query_history(&conn, &tagged, None, None, None).expect("save tagged");
        save_query_history(&conn, &untagged, None, None, None).expect("save untagged");

        let loaded = load_query_history(&conn, Some("c1"), None, 10, 0, false, crate::models::HistoryStatusScope::All).expect("load_query_history");
        let loaded_tagged = loaded.iter().find(|e| e.id == "h_tagged").expect("tagged entry present");
        let loaded_untagged = loaded.iter().find(|e| e.id == "h_untagged").expect("untagged entry present");

        assert_eq!(loaded_tagged.source.as_deref(), Some("chart-aggregation"));
        assert_eq!(loaded_untagged.source, None);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }
}



#[cfg(test)]
mod tag_schema_tests {
    use super::*;

    /// A database with the full schema, built the way init_database builds it.
    fn db() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        create_schema(&conn).unwrap();
        conn
    }

    #[test]
    fn query_history_has_the_row_identity_column() {
        let conn = db();
        let count: i64 = conn
            .prepare("SELECT COUNT(*) FROM pragma_table_info('query_history') WHERE name = 'result_row_identity'")
            .unwrap()
            .query_row([], |r| r.get(0))
            .unwrap();
        assert_eq!(count, 1);
    }

    /// The tag CRUD builds on top of `tags`/`tag_tuples`, and their
    /// `ON DELETE CASCADE` clauses depend on this pragma. It is not set
    /// anywhere in this file, so pin it here: `rusqlite`'s `bundled` feature
    /// turns it on at compile time.
    #[test]
    fn foreign_keys_are_enforced() {
        let conn = db();
        let on: bool = conn
            .prepare("PRAGMA foreign_keys")
            .unwrap()
            .query_row([], |r| r.get(0))
            .unwrap();
        assert!(on, "tag_tuples inserts depend on their parent tag existing");
    }

    #[test]
    fn tag_tuple_tables_exist_with_cascade_and_unique_key() {
        let conn = Connection::open_in_memory().unwrap();
        create_schema(&conn).unwrap();

        let now = chrono::Utc::now().to_rfc3339();
        conn.execute(
            "INSERT INTO tags (id, name, color_index, note, created_at, updated_at) \
             VALUES ('t1', 'Suspect infra', 2, 'may sprint', ?1, ?1)",
            [&now],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO tag_tuples (id, tag_id, tuple_values, tuple_key, origin_connection, \
             origin_table, created_at) VALUES ('u1', 't1', '[]', 'K4:textV3:abc', 'c1', \
             'public.flows', ?1)",
            [&now],
        )
        .unwrap();

        // The unique index absorbs a re-tag of the same row into the same tag.
        let duplicate = conn.execute(
            "INSERT INTO tag_tuples (id, tag_id, tuple_values, tuple_key, origin_connection, \
             origin_table, created_at) VALUES ('u2', 't1', '[]', 'K4:textV3:abc', 'c1', \
             'public.flows', ?1)",
            [&now],
        );
        assert!(duplicate.is_err(), "duplicate tuple_key must be refused");

        // A tuple of a DIFFERENT tag may hold the same key.
        conn.execute(
            "INSERT INTO tags (id, name, color_index, note, created_at, updated_at) \
             VALUES ('t2', 'Watchlist', 4, NULL, ?1, ?1)",
            [&now],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO tag_tuples (id, tag_id, tuple_values, tuple_key, origin_connection, \
             origin_table, created_at) VALUES ('u3', 't2', '[]', 'K4:textV3:abc', 'c1', \
             'public.flows', ?1)",
            [&now],
        )
        .unwrap();

        // The cascade is the database's job, not the caller's.
        conn.execute("DELETE FROM tags WHERE id = 't1'", []).unwrap();
        let orphans: i64 = conn
            .query_row("SELECT COUNT(*) FROM tag_tuples WHERE tag_id = 't1'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(orphans, 0, "tag delete must cascade to its tuples");
    }

    fn sample_tuple(key: &str, value: &str) -> crate::models::NewTagRule {
        crate::models::NewTagRule {
            conditions: vec![crate::models::TagCondition {
                family: "text".into(),
                kind: None,
                value: value.into(),
                operand2: None,
                display: value.to_uppercase(),
            }],
            tuple_key: key.into(),
            origin_connection: "c1".into(),
            origin_table: "public.certs".into(),
        }
    }

    #[test]
    fn tag_crud_round_trip() {
        let conn = Connection::open_in_memory().unwrap();
        create_schema(&conn).unwrap();

        let created = create_tag(
            &conn,
            "tag-1",
            &crate::models::CreateTag {
                name: "Suspect infra".into(),
                color_index: 2,
                note: Some("may sprint".into()),
                rules: vec![sample_tuple("k1", "d41d8c"), sample_tuple("k2", "aabbcc")],
            },
        )
        .unwrap();
        assert_eq!(created.rules.len(), 2);

        // Add-to-existing, with one repeat: the unique index absorbs it.
        let added = add_tag_tuples(
            &conn,
            &crate::models::AddTagRules {
                tag_id: "tag-1".into(),
                rules: vec![sample_tuple("k2", "aabbcc"), sample_tuple("k3", "ddeeff")],
            },
        )
        .unwrap();
        assert_eq!(added, 1, "the repeated tuple_key must not insert twice");

        let loaded = load_tags(&conn).unwrap();
        assert_eq!(loaded.len(), 1);
        assert_eq!(loaded[0].rules.len(), 3);
        assert_eq!(loaded[0].rules[0].conditions[0].display, "D41D8C");

        let renamed = update_tag(
            &conn,
            &crate::models::UpdateTag {
                id: "tag-1".into(),
                name: Some("Renamed".into()),
                color_index: None,
                note: None,
            },
        )
        .unwrap()
        .unwrap();
        assert_eq!(renamed.name, "Renamed");
        assert_eq!(renamed.color_index, 2, "an absent field keeps its value");

        let ids: Vec<String> = loaded[0].rules.iter().take(2).map(|t| t.id.clone()).collect();
        assert_eq!(delete_tag_tuples(&conn, &ids).unwrap(), 2);
        assert_eq!(load_tags(&conn).unwrap()[0].rules.len(), 1);

        assert!(delete_tag(&conn, "tag-1").unwrap());
        assert!(load_tags(&conn).unwrap().is_empty());
        assert!(!delete_tag(&conn, "tag-1").unwrap(), "unknown id is false, not an error");
    }

    /// A tag with `keys.len()` rules, one condition each.
    fn tag_with_rules(conn: &Connection, id: &str, keys: &[&str]) -> crate::models::Tag {
        create_tag(
            conn,
            id,
            &crate::models::CreateTag {
                name: "Suspect infra".into(),
                color_index: 2,
                note: None,
                rules: keys.iter().map(|k| sample_tuple(k, k)).collect(),
            },
        )
        .unwrap()
    }

    fn edit(rule_id: &str, value: &str, key: &str) -> crate::models::UpdateTagRule {
        crate::models::UpdateTagRule {
            rule_id: rule_id.into(),
            conditions: vec![crate::models::TagCondition {
                family: "address".into(),
                kind: None,
                value: value.into(),
                operand2: None,
                display: value.into(),
            }],
            tuple_key: key.into(),
        }
    }

    /// The whole point of the verb: a rule keeps its identity and the moment the
    /// finding was first recorded. The delete-plus-add it replaces loses both.
    #[test]
    fn update_tag_rule_keeps_id_and_created_at() {
        let conn = db();
        let created = tag_with_rules(&conn, "tag-1", &["k1"]);
        assert_eq!(created.rules.len(), 1, "fixture must have one rule");
        let (id, created_at) = (created.rules[0].id.clone(), created.rules[0].created_at.clone());

        let affected = update_tag_rule(&conn, &edit(&id, "10.0.0.1", "k1-edited")).unwrap();
        assert_eq!(affected, 1);

        let loaded = load_tags(&conn).unwrap();
        assert_eq!(loaded.len(), 1);
        assert_eq!(loaded[0].rules.len(), 1, "an edit must not add a rule");
        let after = &loaded[0].rules[0];
        assert_eq!(after.id, id, "the rule id must survive an edit");
        assert_eq!(after.created_at, created_at, "first-seen time must survive an edit");
        assert_eq!(after.tuple_key, "k1-edited", "the key must be replaced");
        assert_eq!(after.conditions.len(), 1);
        assert_eq!(after.conditions[0].value, "10.0.0.1", "conditions must be replaced");
        assert_eq!(after.conditions[0].family, "address");
    }

    /// Provenance records where the finding was first OBSERVED. Editing what it
    /// matches does not move it to a different connection or table.
    #[test]
    fn update_tag_rule_keeps_origin_connection_and_table() {
        let conn = db();
        let created = tag_with_rules(&conn, "tag-1", &["k1"]);
        assert_eq!(created.rules.len(), 1, "fixture must have one rule");
        let rule = created.rules[0].clone();
        assert_eq!(rule.origin_connection, "c1");
        assert_eq!(rule.origin_table, "public.certs");

        update_tag_rule(&conn, &edit(&rule.id, "10.0.0.1", "k1-edited")).unwrap();

        let loaded = load_tags(&conn).unwrap();
        assert_eq!(loaded[0].rules.len(), 1);
        let after = &loaded[0].rules[0];
        assert_eq!(after.origin_connection, "c1", "origin connection must survive an edit");
        assert_eq!(after.origin_table, "public.certs", "origin table must survive an edit");
    }

    /// An edit is a change to the tag, exactly as an add is, so the tag's own
    /// `updated_at` moves with it.
    #[test]
    fn update_tag_rule_bumps_the_tags_updated_at() {
        let conn = db();
        let created = tag_with_rules(&conn, "tag-1", &["k1"]);
        assert_eq!(created.rules.len(), 1, "fixture must have one rule");
        let before = created.updated_at.clone();

        update_tag_rule(&conn, &edit(&created.rules[0].id, "10.0.0.1", "k1-edited")).unwrap();

        let after = load_tags(&conn).unwrap()[0].updated_at.clone();
        assert_ne!(
            after, before,
            "the tag's updated_at must move with the edit (equal strings here would \
             mean the clock did not advance between two Utc::now() calls, which is \
             worth investigating rather than ignoring)"
        );
        assert!(after > before, "updated_at must move FORWARD: {} -> {}", before, after);
    }

    /// 0, not an error, matching how `delete_tag` reports an unknown id. And the
    /// tag is left completely alone — the bump is guarded on the rule count.
    #[test]
    fn an_unknown_rule_id_reports_zero_and_changes_nothing() {
        let conn = db();
        let created = tag_with_rules(&conn, "tag-1", &["k1"]);
        assert_eq!(created.rules.len(), 1, "fixture must have one rule");
        let before = created.rules[0].clone();

        let affected = update_tag_rule(&conn, &edit("no-such-rule", "10.0.0.1", "k9")).unwrap();
        assert_eq!(affected, 0, "an unknown rule id reports 0, not an error");

        let loaded = load_tags(&conn).unwrap();
        assert_eq!(loaded[0].updated_at, created.updated_at, "a no-op must not bump the tag");
        assert_eq!(loaded[0].rules.len(), 1);
        assert_eq!(loaded[0].rules[0].tuple_key, before.tuple_key);
        assert_eq!(loaded[0].rules[0].conditions, before.conditions);
    }

    /// The test that pins `UPDATE` rather than `UPDATE OR IGNORE`. An analyst
    /// asked for this change; an edit that silently vanished would be worse than
    /// one that failed. So the collision on `tag_tuples_identity` must SURFACE,
    /// and rule A must be genuinely unchanged afterwards, not merely reported as
    /// failed.
    #[test]
    fn a_colliding_edit_fails_and_leaves_the_rule_untouched() {
        let conn = db();
        let created = tag_with_rules(&conn, "tag-1", &["k1", "k2"]);
        assert_eq!(created.rules.len(), 2, "fixture must have two rules");
        let rule_a = created.rules[0].clone();
        let key_b = created.rules[1].tuple_key.clone();

        let result = update_tag_rule(&conn, &edit(&rule_a.id, "10.0.0.1", &key_b));
        assert!(
            result.is_err(),
            "a collision must be an error, never a silent no-op; got {:?}",
            result
        );

        let loaded = load_tags(&conn).unwrap();
        assert_eq!(loaded[0].rules.len(), 2, "both rules must still be there");
        let after = loaded[0]
            .rules
            .iter()
            .find(|r| r.id == rule_a.id)
            .expect("rule A must still be there after a refused edit");
        assert_eq!(after.tuple_key, rule_a.tuple_key, "a refused edit must not move the key");
        assert_eq!(after.conditions, rule_a.conditions, "a refused edit must not move conditions");
        assert_eq!(after.created_at, rule_a.created_at);
        assert_eq!(
            loaded[0].updated_at, created.updated_at,
            "a refused edit must not bump the tag either"
        );
    }

    /// The `updated_at` bump finds its tag by subquery on `tag_tuples.id`, which
    /// is a PRIMARY KEY — so it can never resolve to more than one tag. Pin
    /// that: a sibling tag holding its own rule must not move.
    #[test]
    fn the_bump_reaches_only_the_edited_rules_own_tag() {
        let conn = db();
        let one = tag_with_rules(&conn, "tag-1", &["k1"]);
        let two = tag_with_rules(&conn, "tag-2", &["k9"]);
        assert_eq!(one.rules.len(), 1, "fixture must have one rule");

        update_tag_rule(&conn, &edit(&one.rules[0].id, "10.0.0.1", "k1-edited")).unwrap();

        let loaded = load_tags(&conn).unwrap();
        assert_eq!(loaded.len(), 2);
        let sibling = loaded.iter().find(|t| t.id == "tag-2").expect("tag-2 must still be there");
        assert_eq!(sibling.updated_at, two.updated_at, "an edit must bump ONE tag only");
        assert_eq!(sibling.rules.len(), 1);
        assert_eq!(sibling.rules[0].tuple_key, "k9", "a sibling rule must not move");
    }

    #[test]
    fn row_tag_tables_are_gone() {
        let conn = Connection::open_in_memory().unwrap();
        // Build the OLD shape first, exactly as a developer's database has it,
        // then let create_schema run: the drop must be a migration, not merely
        // an absence of CREATE statements.
        conn.execute_batch(
            "CREATE TABLE tag_labels (id TEXT PRIMARY KEY, name TEXT NOT NULL, \
                 color_index INTEGER NOT NULL, sort_order INTEGER NOT NULL, \
                 created_at TEXT NOT NULL);
             CREATE TABLE row_tags (id TEXT PRIMARY KEY, connection_id TEXT NOT NULL, \
                 label_id TEXT NOT NULL REFERENCES tag_labels(id) ON DELETE CASCADE, \
                 note TEXT, primary_kind TEXT NOT NULL, table_key TEXT NOT NULL, \
                 table_display TEXT NOT NULL, identity_columns TEXT NOT NULL, \
                 identity_values TEXT NOT NULL, created_at TEXT NOT NULL, \
                 updated_at TEXT NOT NULL);
             CREATE TABLE row_tag_keys (tag_id TEXT NOT NULL REFERENCES row_tags(id) \
                 ON DELETE CASCADE, connection_id TEXT NOT NULL, table_key TEXT NOT NULL, \
                 identity_kind TEXT NOT NULL, identity_value TEXT NOT NULL);",
        )
        .unwrap();

        create_schema(&conn).unwrap();

        let left: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' \
                 AND name IN ('tag_labels', 'row_tags', 'row_tag_keys')",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(left, 0, "the row-tag tables must be dropped");
        // And the new ones are there beside the drop.
        let kept: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' \
                 AND name IN ('tags', 'tag_tuples')",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(kept, 2, "the tag tables must survive the drop");
    }
}

#[cfg(test)]
mod result_meta_tests {
    use super::*;

    /// A database with the full schema, built the way init_database builds it.
    fn db() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        create_schema(&conn).unwrap();
        conn
    }

    /// One history row to rename. Real "now" so it never trips the retention
    /// prune, and a colour index set up front so the label-only updates below
    /// can be shown not to disturb it.
    fn seed(conn: &Connection, id: &str) {
        let now = chrono::Utc::now().to_rfc3339();
        conn.execute(
            "INSERT INTO query_history \
             (id, connection_id, connection_name, sql, row_count, execution_time_ms, \
              executed_at, color_index) \
             VALUES (?1, 'c1', 'prod-db', 'SELECT * FROM users', 3, 12, ?2, 4)",
            (id, &now),
        )
        .unwrap();
    }

    fn label(conn: &Connection, id: &str) -> Option<String> {
        conn.query_row("SELECT custom_label FROM query_history WHERE id = ?1", [id], |r| r.get(0))
            .unwrap()
    }

    fn color(conn: &Connection, id: &str) -> Option<i64> {
        conn.query_row("SELECT color_index FROM query_history WHERE id = ?1", [id], |r| r.get(0))
            .unwrap()
    }

    #[test]
    fn a_name_is_stored() {
        let conn = db();
        seed(&conn, "h1");
        assert!(update_result_meta(&conn, "h1", Some("Revenue by month"), None, None).unwrap());
        assert_eq!(label(&conn, "h1").as_deref(), Some("Revenue by month"));
    }

    #[test]
    fn none_leaves_an_existing_name_alone() {
        // What a colour-only caller relies on: it does not have to know, or
        // re-send, the name the user chose.
        let conn = db();
        seed(&conn, "h1");
        update_result_meta(&conn, "h1", Some("Revenue"), None, None).unwrap();
        update_result_meta(&conn, "h1", None, Some(2), None).unwrap();
        assert_eq!(label(&conn, "h1").as_deref(), Some("Revenue"));
        assert_eq!(color(&conn, "h1"), Some(2));
    }

    #[test]
    fn the_empty_string_clears_the_name() {
        // The rename path's "restore the derived name" answer. It must land as
        // NULL, not as an empty string: the reopen path reads the column and
        // would show a blank result tab.
        let conn = db();
        seed(&conn, "h1");
        update_result_meta(&conn, "h1", Some("Revenue"), None, None).unwrap();
        assert!(update_result_meta(&conn, "h1", Some(""), None, None).unwrap());
        assert_eq!(label(&conn, "h1"), None, "an emptied name is NULL, not \"\"");
    }

    #[test]
    fn clearing_a_name_that_was_never_set_is_harmless() {
        let conn = db();
        seed(&conn, "h1");
        assert!(update_result_meta(&conn, "h1", Some(""), None, None).unwrap());
        assert_eq!(label(&conn, "h1"), None);
    }

    #[test]
    fn a_name_only_update_does_not_disturb_the_colour() {
        // The result tab's dot is drawn from color_index, so a rename that reset
        // it would recolour the tab and its gutter stripe.
        let conn = db();
        seed(&conn, "h1");
        update_result_meta(&conn, "h1", Some("Revenue"), None, None).unwrap();
        assert_eq!(color(&conn, "h1"), Some(4), "the seeded colour survives a rename");
        update_result_meta(&conn, "h1", Some(""), None, None).unwrap();
        assert_eq!(color(&conn, "h1"), Some(4), "and survives a cleared name too");
    }

    #[test]
    fn an_unknown_result_reports_no_update() {
        // The Swift side treats false as "nothing was saved"; a silent true here
        // would hide a rename that went nowhere.
        let conn = db();
        seed(&conn, "h1");
        assert!(!update_result_meta(&conn, "nope", Some("Revenue"), None, None).unwrap());
    }

    #[test]
    fn one_result_is_renamed_and_not_its_siblings() {
        let conn = db();
        seed(&conn, "h1");
        seed(&conn, "h2");
        update_result_meta(&conn, "h1", Some("Revenue"), None, None).unwrap();
        assert_eq!(label(&conn, "h1").as_deref(), Some("Revenue"));
        assert_eq!(label(&conn, "h2"), None);
    }
}

/// Round-trip tests for the session store, through a real on-disk database
/// built by `init_database` — the same path the app uses — so the row ->
/// struct decode is exercised, not a hand-built struct.
#[cfg(test)]
mod session_roundtrip_tests {
    use super::*;
    use std::path::PathBuf;

    fn temp_db_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("pharos_test_{}_{}", tag, uuid::Uuid::new_v4()))
    }

    fn tab(index: i64, workspace_id: Option<&str>, name: &str, active: bool) -> SessionTab {
        SessionTab { cards_json: Default::default(), saved_query_id: Default::default(), source_path: Default::default(),
            mcp_allowed_apps_json: Default::default(), mcp_restrict_to_schema: true,
            tab_index: index,
            workspace_id: workspace_id.map(|s| s.to_string()),
            name: name.to_string(),
            name_is_custom: workspace_id.is_some(),
            connection_id: Some("conn-1".to_string()),
            schema_name: Some("public".to_string()),
            sql: format!("SELECT {}", index),
            cursor_position: index * 7,
            variables_json: Some("[]".to_string()),
            is_active: active,
        }
    }

    fn window(id: &str, index: i64, frame: Option<&str>, tabs: Vec<SessionTab>) -> SessionWindow {
        SessionWindow {
            window_id: id.to_string(),
            window_index: index,
            frame: frame.map(|s| s.to_string()),
            tabs,
        }
    }

    #[test]
    fn saves_and_loads_two_tabs_in_order() {
        let dir = temp_db_dir("session_two");
        let mut conn = init_database(&dir).expect("init");

        let session = Session {
            windows: vec![window(
                "win-a",
                0,
                Some("100,200,1200,800"),
                vec![
                    tab(0, Some("ws-1"), "Analysis", false),
                    tab(1, None, "Query 2", true),
                ],
            )],
        };
        save_session(&mut conn, &session).expect("save");

        let loaded = load_session(&conn).expect("load");
        assert_eq!(loaded, session);
        assert_eq!(loaded.windows[0].frame.as_deref(), Some("100,200,1200,800"));
        assert_eq!(loaded.windows[0].tabs[0].tab_index, 0);
        assert_eq!(loaded.windows[0].tabs[0].workspace_id.as_deref(), Some("ws-1"));
        assert!(loaded.windows[0].tabs[1].workspace_id.is_none());
        assert!(loaded.windows[0].tabs[1].is_active);
        assert!(!loaded.windows[0].tabs[0].is_active);

        std::fs::remove_dir_all(&dir).ok();
    }

    /// Two windows, each with its own tabs, its own frame and its own active
    /// tab. A flat store could pass every other test in this module; only this
    /// one says the rows are grouped by window.
    #[test]
    fn saves_and_loads_two_windows() {
        let dir = temp_db_dir("session_two_windows");
        let mut conn = init_database(&dir).expect("init");

        let session = Session {
            windows: vec![
                window(
                    "win-a",
                    0,
                    Some("0,0,1200,800"),
                    vec![tab(0, None, "Left", true), tab(1, None, "Left 2", false)],
                ),
                window("win-b", 1, Some("40,40,900,600"), vec![tab(0, None, "Right", true)]),
            ],
        };
        save_session(&mut conn, &session).expect("save");

        let loaded = load_session(&conn).expect("load");
        assert_eq!(loaded, session);
        assert_eq!(loaded.windows.len(), 2, "both windows come back");
        assert_eq!(loaded.windows[0].tabs.len(), 2);
        assert_eq!(loaded.windows[1].tabs.len(), 1);
        assert_eq!(loaded.windows[1].window_id, "win-b");
        assert_eq!(loaded.windows[1].frame.as_deref(), Some("40,40,900,600"));
        // Each window names its OWN active tab; the two do not compete.
        assert_eq!(loaded.windows[0].tabs[0].name, "Left");
        assert!(loaded.windows[0].tabs[0].is_active);
        assert!(loaded.windows[1].tabs[0].is_active);

        std::fs::remove_dir_all(&dir).ok();
    }

    /// A window with no frame is a valid window — the first launch after the
    /// migration has one.
    #[test]
    fn a_window_with_no_frame_round_trips() {
        let dir = temp_db_dir("session_no_frame");
        let mut conn = init_database(&dir).expect("init");

        let session = Session {
            windows: vec![window("win-a", 0, None, vec![tab(0, None, "Query 1", true)])],
        };
        save_session(&mut conn, &session).expect("save");

        let loaded = load_session(&conn).expect("load");
        assert_eq!(loaded, session);
        assert!(loaded.windows[0].frame.is_none());

        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn rows_come_back_ordered_by_window_then_tab_index_not_insert_order() {
        let dir = temp_db_dir("session_order");
        let mut conn = init_database(&dir).expect("init");

        // Both orderings are scrambled on the way in.
        let session = Session {
            windows: vec![
                window(
                    "win-b",
                    1,
                    None,
                    vec![tab(1, None, "B second", false), tab(0, None, "B first", true)],
                ),
                window(
                    "win-a",
                    0,
                    None,
                    vec![
                        tab(2, None, "A third", false),
                        tab(0, None, "A first", true),
                        tab(1, None, "A second", false),
                    ],
                ),
            ],
        };
        save_session(&mut conn, &session).expect("save");

        let loaded = load_session(&conn).expect("load");
        let names: Vec<&str> = loaded
            .windows
            .iter()
            .flat_map(|w| w.tabs.iter().map(|t| t.name.as_str()))
            .collect();
        assert_eq!(
            names,
            vec!["A first", "A second", "A third", "B first", "B second"]
        );
        assert_eq!(loaded.windows[0].window_id, "win-a");

        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn empty_session_replaces_the_previous_one() {
        let dir = temp_db_dir("session_empty");
        let mut conn = init_database(&dir).expect("init");

        save_session(
            &mut conn,
            &Session { windows: vec![window("win-a", 0, None, vec![tab(0, None, "Query 1", true)])] },
        )
        .expect("save");
        save_session(&mut conn, &Session::default()).expect("save empty");

        let loaded = load_session(&conn).expect("load");
        assert!(loaded.windows.is_empty());

        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_fresh_database_has_no_session() {
        let dir = temp_db_dir("session_fresh");
        let conn = init_database(&dir).expect("init");
        assert!(load_session(&conn).expect("load").windows.is_empty());
        std::fs::remove_dir_all(&dir).ok();
    }

    /// The upgrade path: a store written before Pharos had more than one
    /// window has `session_tabs` keyed on `tab_index` alone and no window
    /// columns. The migration must CARRY those rows into one synthetic window
    /// — dropping them loses the user's open tabs, which is the damage the
    /// Phase 6 disclosure named.
    #[test]
    fn old_shape_rows_migrate_into_one_window() {
        let dir = temp_db_dir("session_migration");
        std::fs::create_dir_all(&dir).expect("mkdir");
        let path = dir.join("pharos.db");

        // A store exactly as the previous version left it.
        {
            let conn = Connection::open(&path).expect("open");
            conn.execute_batch(
                r#"
                CREATE TABLE session_tabs (
                    tab_index INTEGER PRIMARY KEY,
                    workspace_id TEXT,
                    name TEXT NOT NULL,
                    name_is_custom INTEGER NOT NULL DEFAULT 0,
                    connection_id TEXT,
                    schema_name TEXT,
                    sql TEXT NOT NULL,
                    cursor_position INTEGER NOT NULL DEFAULT 0,
                    variables_json TEXT,
                    is_active INTEGER NOT NULL DEFAULT 0
                );
                INSERT INTO session_tabs
                    (tab_index, workspace_id, name, name_is_custom, connection_id,
                     schema_name, sql, cursor_position, variables_json, is_active)
                VALUES
                    (0, 'ws-1', 'Analysis', 1, 'conn-1', 'public', 'SELECT 1', 4, '[]', 0),
                    (1, NULL, 'Query 2', 0, 'conn-1', 'public', 'SELECT 2', 0, '[]', 1);
                "#,
            )
            .expect("old schema");
        }

        let conn = init_database(&dir).expect("init_database runs the migration");

        let loaded = load_session(&conn).expect("load");
        assert_eq!(loaded.windows.len(), 1, "the old rows land in ONE window");
        let w = &loaded.windows[0];
        assert_eq!(w.window_index, 0);
        assert!(w.frame.is_none(), "an upgraded window has no stored frame yet");
        assert_eq!(w.tabs.len(), 2, "no tab is lost in the upgrade");
        assert_eq!(w.tabs[0].name, "Analysis");
        assert_eq!(w.tabs[0].workspace_id.as_deref(), Some("ws-1"));
        assert!(w.tabs[0].name_is_custom);
        assert_eq!(w.tabs[0].sql, "SELECT 1");
        assert_eq!(w.tabs[0].cursor_position, 4);
        assert!(!w.tabs[0].is_active);
        assert_eq!(w.tabs[1].name, "Query 2");
        assert!(w.tabs[1].is_active, "the active tab is still the active one");

        // Idempotent: a second run must not rebuild or empty the table.
        drop(conn);
        let conn = init_database(&dir).expect("init_database again");
        assert_eq!(load_session(&conn).expect("load").windows[0].tabs.len(), 2);

        // And the migrated store still takes a normal save.
        drop(conn);
        let mut conn = init_database(&dir).expect("init_database third");
        save_session(
            &mut conn,
            &Session { windows: vec![window("win-x", 0, Some("1,2,3,4"), vec![tab(0, None, "New", true)])] },
        )
        .expect("save after migration");
        let loaded = load_session(&conn).expect("load");
        assert_eq!(loaded.windows[0].window_id, "win-x");
        assert_eq!(loaded.windows[0].frame.as_deref(), Some("1,2,3,4"));

        drop(conn);
        std::fs::remove_dir_all(&dir).ok();
    }
}

#[cfg(test)]
mod settings_backup_tests {
    use super::*;

    fn db() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        create_schema(&conn).unwrap();
        conn
    }

    fn put_raw(conn: &Connection, json: &str) {
        conn.execute(
            "INSERT INTO app_settings (id, settings_json) VALUES (1, ?1)
             ON CONFLICT(id) DO UPDATE SET settings_json = excluded.settings_json",
            [json],
        )
        .unwrap();
    }

    fn backups(conn: &Connection) -> Vec<String> {
        let mut stmt = conn
            .prepare("SELECT settings_json FROM app_settings_backup ORDER BY id DESC")
            .unwrap();
        stmt.query_map([], |r| r.get::<_, String>(0)).unwrap().map(|r| r.unwrap()).collect()
    }

    /// The point of the table: a blob that does not parse comes back as the
    /// default AND is kept, byte for byte, with the parser's reason.
    #[test]
    fn unreadable_blob_is_backed_up_and_defaults_returned() {
        let conn = db();
        put_raw(&conn, "{\"theme\": 42}");
        let loaded = load_settings(&conn).unwrap();
        assert_eq!(loaded, AppSettings::default());
        assert_eq!(backups(&conn), vec!["{\"theme\": 42}".to_string()]);
        let reason: String = conn
            .query_row("SELECT reason FROM app_settings_backup", [], |r| r.get(0))
            .unwrap();
        assert!(!reason.is_empty(), "the parse error is recorded");
    }

    /// A blob that parses leaves the backup table alone.
    #[test]
    fn readable_blob_is_not_backed_up() {
        let conn = db();
        save_settings(&conn, &AppSettings::default()).unwrap();
        load_settings(&conn).unwrap();
        assert!(backups(&conn).is_empty());
    }

    /// Only the newest five are kept, so a blob that is broken at every launch
    /// does not grow the database without bound.
    #[test]
    fn keeps_the_newest_five_backups() {
        let conn = db();
        for i in 0..7 {
            put_raw(&conn, &format!("{{\"theme\": {}}}", i));
            load_settings(&conn).unwrap();
        }
        let kept = backups(&conn);
        assert_eq!(kept.len(), 5);
        assert_eq!(kept[0], "{\"theme\": 6}", "newest first");
        assert_eq!(kept[4], "{\"theme\": 2}", "the two oldest are gone");
    }
}

/// Clearing Query History, and the prune policy that replaced the hardcoded
/// 90-day literal. Both delete rows the user cannot get back, so the shape of
/// what goes — and what must NOT go — is pinned here rather than in a live run.
#[cfg(test)]
mod clear_history_tests {
    use super::*;

    fn db() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        create_schema(&conn).unwrap();
        conn
    }

    fn days_ago(days: i64) -> String {
        (chrono::Utc::now() - chrono::Duration::days(days)).to_rfc3339()
    }

    fn entry(id: &str, executed_at: &str) -> QueryHistoryEntry {
        QueryHistoryEntry {
            id: id.to_string(),
            connection_id: "c1".to_string(),
            connection_name: "c1".to_string(),
            sql: format!("SELECT {}", id),
            row_count: Some(1),
            execution_time_ms: 1,
            executed_at: executed_at.to_string(),
            has_results: false,
            schema: None,
            column_count: None,
            table_names: None,
            source: None,
            status: crate::models::HISTORY_STATUS_OK.to_string(),
            error_message: None,
            raw_sql: None,
        }
    }

    /// A policy that removes nothing, so an insert is only an insert.
    const FOREVER: HistoryPrunePolicy = HistoryPrunePolicy { retention_days: 0, max_entries: 0 };

    /// Insert a legacy (no workspace) history row directly, so its own
    /// `executed_at` is what the age rule reads.
    ///
    /// The insert carries a FOREVER policy, and must. The rows here are
    /// deliberately old — that is what the age rule is read against — and
    /// `save_query_history` would prune them on the way in: it samples a
    /// counter that is global to the PROCESS, one in a hundred saves, and
    /// then prunes by the 90-day default. Which of these inserts landed on a
    /// sample depended on how many history rows the other test modules had
    /// written first, so under the default test threads this module failed
    /// about one run in three. These tests drive `clear_query_history` and
    /// `prune_query_history_now` themselves, so removing the incidental
    /// prune takes nothing away from what they assert.
    fn put_legacy(conn: &Connection, id: &str, executed_at: &str) {
        save_query_history_with_policy(conn, &entry(id, executed_at), None, None, None, FOREVER)
            .unwrap();
    }

    fn history_count(conn: &Connection) -> i64 {
        conn.query_row("SELECT COUNT(*) FROM query_history", [], |r| r.get(0)).unwrap()
    }

    fn workspace_count(conn: &Connection) -> i64 {
        conn.query_row("SELECT COUNT(*) FROM workspaces", [], |r| r.get(0)).unwrap()
    }

    #[test]
    fn clear_all_removes_every_row_and_reports_the_count() {
        let conn = db();
        for i in 0..3 {
            put_legacy(&conn, &format!("h{i}"), &days_ago(1));
        }
        assert_eq!(count_query_history(&conn, ClearHistoryScope::All).unwrap(), 3,
                   "the preview count is what the dialog shows");
        assert_eq!(clear_query_history(&conn, ClearHistoryScope::All).unwrap(), 3);
        assert_eq!(history_count(&conn), 0);
    }

    /// The age rule keeps what is inside the window. A clear that took
    /// everything would be a different button.
    #[test]
    fn clear_older_than_keeps_recent_rows() {
        let conn = db();
        put_legacy(&conn, "old", &days_ago(100));
        put_legacy(&conn, "new", &days_ago(1));
        assert_eq!(count_query_history(&conn, ClearHistoryScope::OlderThanDays(30)).unwrap(), 1);
        assert_eq!(clear_query_history(&conn, ClearHistoryScope::OlderThanDays(30)).unwrap(), 1);
        let left: Vec<String> = {
            let mut stmt = conn.prepare("SELECT id FROM query_history").unwrap();
            let rows = stmt.query_map([], |r| r.get::<_, String>(0)).unwrap();
            rows.map(|r| r.unwrap()).collect()
        };
        assert_eq!(left, vec!["new".to_string()]);
    }

    /// The count is a preview, not a side effect.
    #[test]
    fn counting_removes_nothing() {
        let conn = db();
        put_legacy(&conn, "h", &days_ago(1));
        count_query_history(&conn, ClearHistoryScope::All).unwrap();
        count_query_history(&conn, ClearHistoryScope::OlderThanDays(0)).unwrap();
        assert_eq!(history_count(&conn), 1);
    }

    #[test]
    fn clearing_an_empty_history_is_not_an_error() {
        let conn = db();
        assert_eq!(clear_query_history(&conn, ClearHistoryScope::All).unwrap(), 0);
        assert_eq!(count_query_history(&conn, ClearHistoryScope::All).unwrap(), 0);
    }

    /// A workspace with rows left must SURVIVE. The sweep that removes empty
    /// shells is the one place this could take an open tab's workspace away.
    #[test]
    fn a_workspace_with_rows_left_survives() {
        let conn = db();
        let w = crate::models::WorkspaceUpsert { cards_json: Default::default(),
            id: "w1".to_string(),
            name: None,
            name_is_custom: false,
            connection_id: "c1".to_string(),
            connection_name: "c1".to_string(),
            editor_text: "SELECT 1".to_string(),
            variables_json: "[]".to_string(),
            cursor_position: Some(0),
        };
        upsert_workspace(&conn, &w).unwrap();
        assert_eq!(workspace_count(&conn), 1);

        // No history rows point at it, so an "All" clear takes the shell.
        clear_query_history(&conn, ClearHistoryScope::All).unwrap();
        assert_eq!(workspace_count(&conn), 0, "a workspace with no rows is a shell");
    }

    /// The prune policy's two limits compose, and the count ceiling keeps the
    /// NEWEST rows — keeping the oldest would be the opposite of the point.
    #[test]
    fn the_count_ceiling_keeps_the_newest() {
        let conn = db();
        for i in 0..5 {
            put_legacy(&conn, &format!("h{i}"), &days_ago(5 - i as i64));
        }
        prune_query_history_now(&conn, HistoryPrunePolicy { retention_days: 0, max_entries: 2 }).unwrap();
        let left: Vec<String> = {
            let mut stmt = conn
                .prepare("SELECT id FROM query_history ORDER BY datetime(executed_at) DESC")
                .unwrap();
            let rows = stmt.query_map([], |r| r.get::<_, String>(0)).unwrap();
            rows.map(|r| r.unwrap()).collect()
        };
        assert_eq!(left, vec!["h4".to_string(), "h3".to_string()], "the two newest are kept");
    }

    /// "Forever, no ceiling" must run no DELETE at all.
    ///
    /// The row is inserted with a FOREVER policy, not the default one. This
    /// test failed until that was so: `save_query_history` prunes on a
    /// sampled counter that is global to the process, so whether the insert
    /// itself deleted the 5000-day-old row depended on how many history rows
    /// other tests had written first. The defect it exposed was real and is
    /// fixed — the production call site now passes the user's policy, and
    /// `HistoryPrunePolicy::default()` at a call site is the 90-day literal
    /// wearing a struct.
    #[test]
    fn a_policy_that_prunes_nothing_leaves_everything() {
        let conn = db();
        save_query_history_with_policy(&conn, &entry("ancient", &days_ago(5000)), None, None, None, FOREVER)
            .unwrap();
        prune_query_history_now(&conn, FOREVER).unwrap();
        assert_eq!(history_count(&conn), 1, "forever means forever");
    }

    /// The other half of the same defect: a policy handed to the SAVE must be
    /// the one that runs, not the default. Sampling makes the age rule fire
    /// only sometimes, so this drives the prune directly after an insert that
    /// used a forever policy.
    #[test]
    fn the_save_path_uses_the_policy_it_is_given() {
        let conn = db();
        save_query_history_with_policy(&conn, &entry("ancient", &days_ago(5000)), None, None, None, FOREVER)
            .unwrap();
        assert_eq!(history_count(&conn), 1, "a forever policy kept it");
        prune_query_history_now(&conn, HistoryPrunePolicy { retention_days: 90, max_entries: 0 }).unwrap();
        assert_eq!(history_count(&conn), 0, "and a 90-day policy takes it");
    }

    /// The age rule on its own, through the prune path.
    #[test]
    fn the_age_rule_drops_only_what_is_past_the_window() {
        let conn = db();
        put_legacy(&conn, "old", &days_ago(200));
        put_legacy(&conn, "new", &days_ago(2));
        prune_query_history_now(&conn, HistoryPrunePolicy { retention_days: 90, max_entries: 0 }).unwrap();
        assert_eq!(history_count(&conn), 1);
    }
}

/// The five per-connection columns of the Connections slice: the migration,
/// the round trip, and the rule that an untouched record keeps doing exactly
/// what it did before the columns existed.
///
/// Same shape as `connection_ssh_tunnel_tests` above: a real database in a
/// temp directory, `init_database` twice to prove the guard, and a `config`
/// helper in which no field takes its default value, so a column dropped from
/// the upsert or the SELECT fails.
#[cfg(test)]
mod connection_slice_column_tests {
    use super::*;
    use std::path::PathBuf;

    fn temp_db_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("pharos_test_{}_{}", tag, uuid::Uuid::new_v4()))
    }

    /// Every new field moved off its default.
    fn config(id: &str) -> ConnectionConfig {
        ConnectionConfig {
            id: id.to_string(),
            name: format!("conn-{}", id),
            host: "db.internal".to_string(),
            port: 5432,
            database: "nbt".to_string(),
            username: "app".to_string(),
            password: String::new(),
            ssl_mode: SslMode::VerifyFull,
            default_schema: None,
            requires_authentication: false,
            ssh_tunnel: None,
            read_only: true,
            remember_password: false,
            connect_on_launch: true,
            mcp_access: crate::models::McpScope::Local,
            saved: true,
            session_time_zone: Some("Asia/Tokyo".to_string()),
            ssl_root_cert_path: Some("/etc/ssl/root.crt".to_string()),
            engine: Default::default(),
        }
    }

    fn loaded(conn: &Connection, id: &str) -> ConnectionConfig {
        load_connections(conn)
            .expect("load_connections")
            .into_iter()
            .find(|c| c.id == id)
            .unwrap_or_else(|| panic!("connection {} present", id))
    }

    #[test]
    fn every_new_field_round_trips() {
        let dir = temp_db_dir("conn_slice_round_trip");
        let conn = init_database(&dir).expect("init_database");
        save_connection(&conn, &config("c1")).expect("save");

        let back = loaded(&conn, "c1");
        assert!(back.read_only, "read_only");
        assert!(!back.remember_password, "remember_password");
        assert!(back.connect_on_launch, "connect_on_launch");
        assert_eq!(back.mcp_access, crate::models::McpScope::Local, "mcp_access");
        assert_eq!(back.session_time_zone.as_deref(), Some("Asia/Tokyo"));
        assert_eq!(back.ssl_root_cert_path.as_deref(), Some("/etc/ssl/root.crt"));
        assert_eq!(back.ssl_mode, SslMode::VerifyFull, "verify-full survives the column");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The conflict branch of the upsert updates all five. A save that
    /// inserted them and then never wrote them again would look right on the
    /// first save and silently keep the old values on every later one.
    #[test]
    fn a_second_save_updates_every_new_field() {
        let dir = temp_db_dir("conn_slice_update");
        let conn = init_database(&dir).expect("init_database");
        save_connection(&conn, &config("c1")).expect("save 1");

        let mut changed = config("c1");
        changed.read_only = false;
        changed.remember_password = true;
        changed.connect_on_launch = false;
        changed.mcp_access = crate::models::McpScope::Off;
        changed.session_time_zone = None;
        changed.ssl_root_cert_path = None;
        changed.ssl_mode = SslMode::VerifyCa;
        save_connection(&conn, &changed).expect("save 2");

        let back = loaded(&conn, "c1");
        assert!(!back.read_only);
        assert!(back.remember_password);
        assert!(!back.connect_on_launch);
        assert_eq!(back.mcp_access, crate::models::McpScope::Off, "MCP access can be taken away again");
        assert_eq!(back.session_time_zone, None);
        assert_eq!(back.ssl_root_cert_path, None);
        assert_eq!(back.ssl_mode, SslMode::VerifyCa);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// An empty string is not a time zone and not a path: both store SQL NULL,
    /// so "" and absent read back identically and the session builder has one
    /// case to handle instead of two.
    #[test]
    fn empty_strings_are_stored_as_null() {
        let dir = temp_db_dir("conn_slice_empty");
        let conn = init_database(&dir).expect("init_database");
        let mut c = config("c1");
        c.session_time_zone = Some("   ".to_string());
        c.ssl_root_cert_path = Some(String::new());
        save_connection(&conn, &c).expect("save");

        let back = loaded(&conn, "c1");
        assert_eq!(back.session_time_zone, None, "a blank time zone is no time zone");
        assert_eq!(back.ssl_root_cert_path, None, "a blank path is no path");

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The migration runs once, and a record written before it keeps today's
    /// behaviour: writes allowed, password remembered, no connect at launch.
    #[test]
    fn the_migration_is_idempotent_and_leaves_old_records_unchanged() {
        let dir = temp_db_dir("conn_slice_migration");
        let conn = init_database(&dir).expect("init 1");
        // Write the row the way a build before this slice did: the five new
        // columns are left to their SQL defaults.
        conn.execute(
            "INSERT INTO connections (id, name, host, port, database, username, ssl_mode, sort_order) \
             VALUES ('legacy', 'legacy', 'db', 5432, 'nbt', 'app', 'prefer', 0)",
            [],
        )
        .expect("insert a legacy row");
        drop(conn);

        let conn = init_database(&dir).expect("init 2 idempotent");
        for column in [
            "read_only",
            "remember_password",
            "connect_on_launch",
            "mcp_access",
            "session_time_zone",
            "ssl_root_cert_path",
        ] {
            let count: i64 = conn
                .prepare("SELECT COUNT(*) FROM pragma_table_info('connections') WHERE name = ?1")
                .expect("prepare")
                .query_row([column], |r| r.get(0))
                .expect("query_row");
            assert_eq!(count, 1, "{} present exactly once after two inits", column);
        }

        let back = loaded(&conn, "legacy");
        assert!(!back.read_only, "an untouched record still writes");
        assert!(back.remember_password, "an untouched record still remembers its password");
        assert!(!back.connect_on_launch, "an untouched record does not connect at launch");
        assert_eq!(back.mcp_access, crate::models::McpScope::Off, "an untouched record is not shared with AI apps");
        assert_eq!(back.session_time_zone, None);
        assert_eq!(back.ssl_root_cert_path, None);

        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod history_redaction_tests {
    use super::*;
    use std::path::PathBuf;

    fn temp_db_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("pharos_test_{}_{}", tag, uuid::Uuid::new_v4()))
    }

    fn entry(id: &str, sql: &str, error: Option<&str>) -> QueryHistoryEntry {
        QueryHistoryEntry {
            id: id.to_string(),
            connection_id: "c".to_string(),
            connection_name: "Local".to_string(),
            sql: sql.to_string(),
            row_count: None,
            execution_time_ms: 1,
            executed_at: chrono::Utc::now().to_rfc3339(),
            has_results: false,
            schema: None,
            column_count: None,
            table_names: None,
            source: None,
            status: crate::models::HISTORY_STATUS_OK.to_string(),
            error_message: error.map(str::to_string),
            raw_sql: None,
        }
    }

    fn fts_hits(conn: &Connection, term: &str) -> i64 {
        conn.query_row("SELECT count(*) FROM query_history_fts WHERE query_history_fts MATCH ?1", [term], |r| r.get(0))
            .unwrap()
    }

    /// A saved entry, its error, its raw editor text and the search index
    /// hold no secret; ordinary SQL is stored unchanged.
    #[test]
    fn history_never_stores_a_secret() {
        let dir = temp_db_dir("redact");
        let conn = init_database(&dir).expect("db");
        save_query_history_with_policy(
            &conn,
            &entry("h1", "ALTER ROLE ana PASSWORD 'hunter2'", Some("ERROR at ALTER ROLE ana PASSWORD 'hunter2'")),
            None, None, None, HistoryPrunePolicy::default(),
        )
        .unwrap();
        save_query_history_with_policy(&conn, &entry("h2", "SELECT 1", None), None, None, None, HistoryPrunePolicy::default()).unwrap();
        associate_result_to_workspace(
            &conn,
            &crate::models::ResultAssociation {
                history_id: "h1".into(), workspace_id: "w".into(), result_order: 0, color_index: 0,
                raw_sql: Some("ALTER ROLE ana PASSWORD 'hunter2'".into()),
                line_start: None, line_end: None, custom_label: None,
                card_id: None, card_version: None, card_notes: None,
            },
        )
        .unwrap();
        let (sql, raw, err): (String, String, String) = conn
            .query_row("SELECT sql, raw_sql, error_message FROM query_history WHERE id = 'h1'", [], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .unwrap();
        for text in [&sql, &raw, &err] {
            assert!(!text.contains("hunter2"), "{text}");
            assert!(text.contains("PASSWORD '********'"), "{text}");
        }
        assert_eq!(fts_hits(&conn, "hunter2"), 0, "the search index has no secret");
        assert_eq!(fts_hits(&conn, "ana"), 1, "the rest is still searchable");
        let plain: String = conn.query_row("SELECT sql FROM query_history WHERE id = 'h2'", [], |r| r.get(0)).unwrap();
        assert_eq!(plain, "SELECT 1");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// History written before redaction is redacted once at startup, and the
    /// search index follows.
    #[test]
    fn old_history_is_redacted_once() {
        let dir = temp_db_dir("redact_migration");
        let conn = init_database(&dir).expect("db");
        conn.execute(
            "INSERT INTO query_history (id, connection_id, connection_name, sql, execution_time_ms, executed_at)
             VALUES ('old', 'c', 'Local', 'CREATE SECRET (TYPE s3, KEY_ID ''k'', SECRET ''s3cr3tkey'')', 1, ?1)",
            [chrono::Utc::now().to_rfc3339()],
        )
        .unwrap();
        conn.execute("DELETE FROM pharos_migrations", []).unwrap();
        assert_eq!(fts_hits(&conn, "s3cr3tkey"), 1, "the old row is indexed before the migration");
        drop(conn);

        let conn = init_database(&dir).expect("db again");
        let sql: String = conn.query_row("SELECT sql FROM query_history WHERE id = 'old'", [], |r| r.get(0)).unwrap();
        assert_eq!(sql, "CREATE SECRET (TYPE s3, KEY_ID 'k', SECRET '********')");
        assert_eq!(fts_hits(&conn, "s3cr3tkey"), 0);
        // Its own row: other one-shot migrations share the table.
        let ran: i64 = conn
            .query_row("SELECT count(*) FROM pharos_migrations WHERE name = 'redact_history_secrets_v1'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(ran, 1);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// `connections.saved`: a DuckDB file or in-memory database that was opened,
/// not saved, stays out of the Connections Manager. The round trip, the
/// one-shot migration of the records written before the flag, and the wire
/// default for an older producer.
#[cfg(test)]
mod connection_saved_flag_tests {
    use super::*;
    use crate::models::Engine;
    use std::path::PathBuf;

    fn temp_db_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("pharos_test_{}_{}", tag, uuid::Uuid::new_v4()))
    }

    fn duck(id: &str) -> ConnectionConfig {
        ConnectionConfig {
            id: id.to_string(),
            name: id.to_string(),
            host: String::new(),
            port: 0,
            database: format!("/tmp/{id}.duckdb"),
            username: String::new(),
            password: String::new(),
            ssl_mode: SslMode::Prefer,
            default_schema: None,
            requires_authentication: false,
            ssh_tunnel: None,
            read_only: false,
            remember_password: true,
            connect_on_launch: false,
            mcp_access: Default::default(),
            saved: true,
            session_time_zone: None,
            ssl_root_cert_path: None,
            engine: Engine::Duckdb,
        }
    }

    fn saved(conn: &Connection, id: &str) -> bool {
        load_connections(conn).expect("load").into_iter().find(|c| c.id == id).expect("present").saved
    }

    #[test]
    fn the_flag_round_trips_through_insert_and_update() {
        let dir = temp_db_dir("saved_round_trip");
        let conn = init_database(&dir).expect("init_database");
        save_connection(&conn, &ConnectionConfig { saved: false, ..duck("d1") }).expect("insert");
        assert!(!saved(&conn, "d1"), "an opened file is stored not saved");
        save_connection(&conn, &duck("d1")).expect("update");
        assert!(saved(&conn, "d1"), "Save as Connection: the upsert's update branch writes the flag");
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_migration_unsaves_plain_duckdb_records_once() {
        let dir = temp_db_dir("saved_migration");
        let conn = init_database(&dir).expect("init_database");
        save_connection(&conn, &duck("plain")).expect("save");
        save_connection(&conn, &ConnectionConfig { read_only: true, ..duck("ro") }).expect("save");
        save_connection(&conn, &ConnectionConfig { connect_on_launch: true, ..duck("launch") }).expect("save");
        save_connection(&conn, &ConnectionConfig { default_schema: Some("sales".into()), ..duck("schema") }).expect("save");
        save_connection(&conn, &ConnectionConfig { default_schema: Some("  ".into()), ..duck("blank") }).expect("save");
        save_connection(&conn, &ConnectionConfig {
            engine: Engine::Postgres, host: "db".into(), port: 5432, database: "app".into(), ..duck("pg")
        }).expect("save");
        // As on a store from before the flag: the migration has not run yet.
        conn.execute("DELETE FROM pharos_migrations WHERE name = 'duckdb_records_not_saved_v1'", []).expect("reset");

        mark_duckdb_records_not_saved(&conn).expect("migrate");
        assert!(!saved(&conn, "plain"), "a plain DuckDB file becomes not saved");
        assert!(!saved(&conn, "blank"), "a blank default schema is no setting");
        assert!(saved(&conn, "ro"), "Read-only was set in the Connections Manager: stays saved");
        assert!(saved(&conn, "launch"), "Connect at Launch: stays saved");
        assert!(saved(&conn, "schema"), "a Default Schema: stays saved");
        assert!(saved(&conn, "pg"), "a server is always saved");

        // Saved later by the user, it is never unsaved again.
        save_connection(&conn, &duck("plain")).expect("save as connection");
        mark_duckdb_records_not_saved(&conn).expect("second run");
        drop(conn);
        let conn = init_database(&dir).expect("reopen");
        assert!(saved(&conn, "plain"), "the migration runs once");
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_older_producer_without_the_key_means_saved() {
        let mut json = serde_json::to_value(duck("d")).expect("encode");
        assert_eq!(json["saved"], serde_json::Value::Bool(true), "always on the wire");
        json.as_object_mut().unwrap().remove("saved");
        let back: ConnectionConfig = serde_json::from_value(json).expect("decode");
        assert!(back.saved, "absent means saved");
    }
}

/// The Files navigator's store: no limit, the newer time wins, removal by path.
#[cfg(test)]
mod recent_files_tests {
    use super::*;
    use crate::models::RecentFile;

    fn file(path: &str, kind: &str, at: &str) -> RecentFile {
        RecentFile { path: path.into(), kind: kind.into(), last_opened_at: at.into() }
    }

    #[test]
    fn touch_load_and_remove() {
        let dir = std::env::temp_dir().join(format!("pharos_test_recent_files_{}", uuid::Uuid::new_v4()));
        let mut conn = init_database(&dir).expect("init_database");
        touch_recent_files(&mut conn, &[
            file("/a/sales.duckdb", "duckdb", "2026-10-20T10:00:00Z"),
            file("/a/q3.csv", "data", "2026-10-22T09:00:00Z"),
            file("/a/old.parquet", "data", "2026-01-01T00:00:00Z"),
        ]).expect("touch");
        let paths: Vec<String> = load_recent_files(&conn).unwrap().into_iter().map(|f| f.path).collect();
        assert_eq!(paths, ["/a/q3.csv", "/a/sales.duckdb", "/a/old.parquet"], "newest first");

        // A seed with an older time does not move a file down; a newer one moves it up.
        touch_recent_files(&mut conn, &[file("/a/q3.csv", "data", "2025-01-01T00:00:00Z")]).unwrap();
        touch_recent_files(&mut conn, &[file("/a/old.parquet", "data", "2026-10-22T12:00:00Z")]).unwrap();
        let back = load_recent_files(&conn).unwrap();
        assert_eq!(back[0].path, "/a/old.parquet", "a newer open moves the file to the top");
        assert_eq!(back.iter().find(|f| f.path == "/a/q3.csv").unwrap().last_opened_at, "2026-10-22T09:00:00Z",
                   "an older time never replaces a newer one");
        assert_eq!(back.len(), 3, "one entry per path");

        remove_recent_files(&mut conn, &["/a/sales.duckdb".to_string(), "/not/there".to_string()]).unwrap();
        let left: Vec<String> = load_recent_files(&conn).unwrap().into_iter().map(|f| f.path).collect();
        assert_eq!(left, ["/a/old.parquet", "/a/q3.csv"], "removed by path; an unknown path is no error");

        // No limit: 500 entries all stay.
        let many: Vec<RecentFile> = (0..500).map(|i| file(&format!("/m/{i}.csv"), "data", "2026-10-22T00:00:00Z")).collect();
        touch_recent_files(&mut conn, &many).unwrap();
        assert_eq!(load_recent_files(&conn).unwrap().len(), 502);
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod store_vacuum_tests {
    use super::*;
    use std::path::PathBuf;

    fn temp_db_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("pharos_test_{}_{}", tag, uuid::Uuid::new_v4()))
    }

    const FOREVER: HistoryPrunePolicy = HistoryPrunePolicy { retention_days: 0, max_entries: 0 };

    fn entry(id: &str, sql: &str) -> QueryHistoryEntry {
        QueryHistoryEntry {
            id: id.to_string(),
            connection_id: "c1".to_string(),
            connection_name: "prod".to_string(),
            sql: sql.to_string(),
            row_count: Some(1),
            execution_time_ms: 1,
            executed_at: chrono::Utc::now().to_rfc3339(),
            has_results: false,
            schema: None,
            column_count: None,
            table_names: None,
            source: None,
            status: crate::models::HISTORY_STATUS_OK.to_string(),
            error_message: None,
            raw_sql: None,
        }
    }

    /// JSON that gzip cannot shrink much, so a blob takes real pages.
    fn noisy_rows(seed: u64, bytes: usize) -> String {
        let mut x = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let mut s = String::with_capacity(bytes + 16);
        s.push_str("[[\"");
        while s.len() < bytes {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            s.push_str(&format!("{:016x}", x));
        }
        s.push_str("\"]]");
        s
    }

    fn pragma(conn: &Connection, name: &str) -> i64 {
        conn.query_row(&format!("PRAGMA {}", name), [], |r| r.get(0)).unwrap()
    }

    fn search(conn: &Connection, text: &str) -> Vec<String> {
        load_query_history(conn, None, Some(text), 50, 0, false, crate::models::HistoryStatusScope::All)
            .unwrap()
            .into_iter()
            .map(|e| e.id)
            .collect()
    }

    #[test]
    fn a_new_store_is_in_incremental_mode_from_the_start() {
        let dir = temp_db_dir("vacuum_new");
        let conn = init_database(&dir).expect("init_database");
        assert_eq!(pragma(&conn, "auto_vacuum"), AUTO_VACUUM_INCREMENTAL);
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A store made before this change (auto_vacuum 0, free pages, rowid gaps)
    /// opens in incremental mode with every row, its rowid and its search hit.
    #[test]
    fn an_older_store_is_converted_once_and_keeps_its_rows_and_search() {
        let dir = temp_db_dir("vacuum_convert");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("pharos.db");
        {
            let old = Connection::open(&path).unwrap();
            old.execute_batch("PRAGMA journal_mode=WAL;").unwrap();
            create_schema(&old).unwrap();
            assert_eq!(pragma(&old, "auto_vacuum"), 0, "the old default");
            for i in 0..40 {
                let e = entry(&format!("h{}", i), &format!("SELECT marker_{} FROM t", i));
                save_query_history_with_policy(&old, &e, Some("[]"), Some(&noisy_rows(i, 64 * 1024)), None, FOREVER)
                    .unwrap();
            }
            // Gaps in the rowids, and free pages.
            old.execute("DELETE FROM query_history WHERE CAST(substr(id, 2) AS INTEGER) % 3 = 0", []).unwrap();
            assert!(pragma(&old, "freelist_count") > 0);
        }
        let before: Vec<(i64, String)> = {
            let c = Connection::open(&path).unwrap();
            let mut st = c.prepare("SELECT rowid, id FROM query_history ORDER BY rowid").unwrap();
            let rows = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(|r| r.unwrap()).collect();
            rows
        };
        let size_before = std::fs::metadata(&path).unwrap().len();

        let conn = init_database(&dir).expect("init_database converts");
        assert_eq!(pragma(&conn, "auto_vacuum"), AUTO_VACUUM_INCREMENTAL);
        assert_eq!(pragma(&conn, "freelist_count"), 0);
        let after: Vec<(i64, String)> = {
            let mut st = conn.prepare("SELECT rowid, id FROM query_history ORDER BY rowid").unwrap();
            let rows = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(|r| r.unwrap()).collect();
            rows
        };
        assert_eq!(after.len(), before.len());
        assert_eq!(after.iter().map(|r| &r.1).collect::<Vec<_>>(), before.iter().map(|r| &r.1).collect::<Vec<_>>());
        conn.execute("INSERT INTO query_history_fts(query_history_fts, rank) VALUES('integrity-check', 1)", [])
            .expect("history search index matches its rows");
        conn.execute("INSERT INTO workspaces_fts(workspaces_fts, rank) VALUES('integrity-check', 1)", [])
            .expect("workspace search index matches its rows");
        assert_eq!(search(&conn, "marker_7"), vec!["h7".to_string()]);
        assert!(search(&conn, "marker_6").is_empty(), "a deleted row stays deleted");
        assert!(std::fs::metadata(&path).unwrap().len() < size_before, "the free pages went back to the disk");

        // Once only: a second launch has nothing to convert.
        drop(conn);
        let again = init_database(&dir).expect("second launch");
        assert_eq!(pragma(&again, "auto_vacuum"), AUTO_VACUUM_INCREMENTAL);
        drop(again);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn clear_history_gives_the_space_back_to_the_disk() {
        let dir = temp_db_dir("vacuum_clear");
        let conn = init_database(&dir).expect("init_database");
        let path = dir.join("pharos.db");
        for i in 0..30 {
            let e = entry(&format!("h{}", i), "SELECT 1");
            save_query_history_with_policy(&conn, &e, Some("[]"), Some(&noisy_rows(i, 128 * 1024)), None, FOREVER)
                .unwrap();
        }
        conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(())).unwrap();
        let full = std::fs::metadata(&path).unwrap().len();
        assert!(full > 2 * 1024 * 1024, "the blobs take real space ({} bytes)", full);

        assert_eq!(clear_query_history(&conn, ClearHistoryScope::All).unwrap(), 30);
        assert_eq!(pragma(&conn, "freelist_count"), 0);
        let cleared = std::fs::metadata(&path).unwrap().len();
        assert!(cleared < full / 4, "{} bytes after clear, {} before", cleared, full);
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn reclaim_with_no_free_pages_does_nothing() {
        let dir = temp_db_dir("vacuum_none");
        let conn = init_database(&dir).expect("init_database");
        assert_eq!(reclaim_free_pages(&conn).unwrap(), 0);
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The level-3 blobs read back through the same reader as the level-1
    /// blobs already in every store.
    #[test]
    fn blobs_of_both_levels_read_back() {
        use flate2::write::GzEncoder;
        use std::io::Write;
        let text = noisy_rows(9, 10_000);
        let mut old = GzEncoder::new(Vec::new(), flate2::Compression::fast());
        old.write_all(text.as_bytes()).unwrap();
        assert_eq!(decompress_or_passthrough(old.finish().unwrap()).unwrap(), text);
        assert_eq!(decompress_or_passthrough(compress_data(&text).unwrap()).unwrap(), text);
    }
}

#[cfg(test)]
mod duck_attachment_tests {
    use super::*;

    fn row(duck: &str, alias: &str, pg: Option<&str>, file: Option<&str>) -> DuckAttachmentRow {
        DuckAttachmentRow {
            duck_connection_id: duck.into(),
            alias: alias.into(),
            kind: if pg.is_some() { "postgres" } else { "duckdb" }.into(),
            pg_connection_id: pg.map(Into::into),
            file_path: file.map(Into::into),
            read_only: true,
        }
    }

    #[test]
    fn save_load_replace_and_forget() {
        let dir = std::env::temp_dir().join(format!("pharos_test_duck_attach_{}", uuid::Uuid::new_v4()));
        let conn = init_database(&dir).expect("init_database");
        save_duck_attachment(&conn, &row("d1", "live", Some("pg1"), None)).unwrap();
        save_duck_attachment(&conn, &row("d1", "sales", None, Some("/a/sales.duckdb"))).unwrap();
        save_duck_attachment(&conn, &row("d2", "live", Some("pg1"), None)).unwrap();
        let aliases: Vec<String> = load_duck_attachments(&conn, "d1").unwrap().into_iter().map(|r| r.alias).collect();
        assert_eq!(aliases, ["live", "sales"], "the order the user made them");

        // The same alias again replaces the row and keeps its place.
        save_duck_attachment(&conn, &DuckAttachmentRow { read_only: false, ..row("d1", "live", Some("pg1"), None) }).unwrap();
        let back = load_duck_attachments(&conn, "d1").unwrap();
        assert_eq!(back.len(), 2);
        assert_eq!(back[0].alias, "live");
        assert!(!back[0].read_only);

        assert_eq!(load_duck_attachments_for_pg(&conn, "pg1").unwrap().len(), 2);
        delete_duck_attachment(&conn, "d1", "sales").unwrap();
        assert_eq!(load_duck_attachments(&conn, "d1").unwrap().len(), 1);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn deleting_either_record_forgets_its_rows() {
        let dir = std::env::temp_dir().join(format!("pharos_test_duck_attach_del_{}", uuid::Uuid::new_v4()));
        let conn = init_database(&dir).expect("init_database");
        save_duck_attachment(&conn, &row("d1", "live", Some("pg1"), None)).unwrap();
        save_duck_attachment(&conn, &row("d1", "sales", None, Some("/a/s.duckdb"))).unwrap();
        save_duck_attachment(&conn, &row("d2", "live", Some("pg1"), None)).unwrap();
        delete_connection(&conn, "pg1").unwrap();
        assert_eq!(load_duck_attachments(&conn, "d1").unwrap().len(), 1, "the PostgreSQL rows go");
        assert!(load_duck_attachments(&conn, "d2").unwrap().is_empty());
        delete_connection(&conn, "d1").unwrap();
        assert!(load_duck_attachments(&conn, "d1").unwrap().is_empty(), "the DuckDB record's rows go");
        let _ = std::fs::remove_dir_all(dir);
    }
}
