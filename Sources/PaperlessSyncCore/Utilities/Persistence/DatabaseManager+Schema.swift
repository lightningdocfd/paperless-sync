// SPDX-License-Identifier: GPL-3.0-only
//
//  DatabaseManager+Schema.swift
//  Table creation, versioned migrations and the schema-version guard.
//  Extension on DatabaseManager (see DatabaseManager.swift for the type and its stored state).

import Foundation
import OSLog
import PaperlessSyncShared
import SQLite3

extension DatabaseManager {
    /// Refuses to proceed — without mutating the file — when the database's recorded
    /// `user_version` is newer than `currentSchemaVersion`. Must be called on `queue`, before any
    /// pragma or DDL statement that could touch the file.
    func refuseIfSchemaVersionIsNewerThanSupported() throws {
        let currentVersion = try readSchemaVersion()
        guard currentVersion > Self.currentSchemaVersion else { return }
        Logger.fault(
            "DatabaseManager: Database schema version \(currentVersion) is newer than supported "
                + "version \(Self.currentSchemaVersion). Refusing to open to prevent data corruption.",
            log: .database
        )
        throw DatabaseError.migrationFailed(currentVersion, "Future schema")
    }

    func createTables() throws {
        let sql = """
        CREATE TABLE IF NOT EXISTS queue (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            file_path TEXT NOT NULL UNIQUE,
            status TEXT NOT NULL DEFAULT 'pending',
            retries INTEGER DEFAULT 0,
            last_error TEXT,
            next_retry_at REAL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            processed_at REAL,
            file_size INTEGER DEFAULT 0,
            skipped_reason TEXT,
            file_hash TEXT,
            claimed_at REAL,
            file_mtime REAL,
            task_id TEXT,
            hidden INTEGER NOT NULL DEFAULT 0,
            terminal INTEGER NOT NULL DEFAULT 0,
            document_id INTEGER,
            upload_attempted INTEGER NOT NULL DEFAULT 0,
            uploaded_device INTEGER,
            uploaded_inode INTEGER,
            user_excluded INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_status ON queue(status);
        CREATE INDEX IF NOT EXISTS idx_next_retry ON queue(next_retry_at);

        CREATE TABLE IF NOT EXISTS remote_manifest (
            checksum TEXT PRIMARY KEY,
            server_id INTEGER NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS tag_cache (
            name TEXT PRIMARY KEY,
            server_id INTEGER NOT NULL,
            updated_at REAL NOT NULL
        );
        """
        do {
            try execute(sql: sql, operation: "create database tables")
        } catch {
            throw DatabaseError.createTableFailed
        }
    }

    func runMigrations() throws {
        let currentVersion = try readSchemaVersion()

        if currentVersion > Self.currentSchemaVersion {
            Logger.fault(
                "DatabaseManager: Database schema version \(currentVersion) is newer than supported "
                    + "version \(Self.currentSchemaVersion). Refusing to open to prevent data corruption.",
                log: .database
            )
            throw DatabaseError.migrationFailed(currentVersion, "Future schema")
        }

        try withTransaction(name: "schema migration") {
            try applyMigrationSteps(currentVersion: currentVersion)
        }
    }

    private func applyMigrationSteps(currentVersion: Int) throws {
        if currentVersion < 1 { try execute(sql: "PRAGMA user_version = 1;", operation: "set schema version 1") }

        try addMissingQueueColumns()
        try createCacheTablesIfNeeded(currentVersion: currentVersion)

        // Must run AFTER addMissingQueueColumns: on a database that predates file_hash,
        // `createTables()`'s CREATE TABLE IF NOT EXISTS is a no-op (the table already exists), so
        // the column is not there yet until the migration above adds it — creating this index any
        // earlier would fail with "no such column: file_hash".
        try execute(
            sql: "CREATE INDEX IF NOT EXISTS idx_file_hash ON queue(file_hash);",
            operation: "create idx_file_hash index"
        )
        // Same ordering reason. Partial, so listing and counting excluded files stays cheap on a full queue.
        try execute(
            sql: "CREATE INDEX IF NOT EXISTS idx_user_excluded ON queue(user_excluded) WHERE user_excluded = 1;",
            operation: "create idx_user_excluded index"
        )

        // v9 replaces "Clear History" rewriting status/skipped_reason with a `hidden` flag so
        // dedup and confirmation tracking survive clearing. Legacy rows that were archived under
        // the old scheme (status='skipped', skipped_reason='History Cleared') are hidden here,
        // one time, on the way up from v8; their original status is unrecoverable and is left as
        // 'skipped'.
        if currentVersion < 9 {
            try execute(
                sql: "UPDATE queue SET hidden = 1 WHERE status = 'skipped' AND skipped_reason = 'History Cleared';",
                operation: "hide legacy cleared-history rows"
            )
        }

        // v10: failed rows other than auth failures (retried by design) are permanent, so mark them terminal.
        if currentVersion < 10 {
            let sql = "UPDATE queue SET terminal = 1 WHERE status = 'failed' AND (last_error IS NULL OR last_error NOT LIKE 'Auth failed%')"
            try execute(sql: sql, operation: "mark legacy terminal failures")
        }

        // v12: rows that were parked, done or had a failed attempt count as having attempted an upload.
        if currentVersion < 12 {
            let sql = """
            UPDATE queue SET upload_attempted = 1
            WHERE status IN ('awaiting_confirmation', 'done') OR retries > 0 OR task_id IS NOT NULL OR last_error IS NOT NULL
            """
            try execute(sql: sql, operation: "mark legacy rows with an upload attempt")
        }

        // A database already at the current version only gets the idempotent repair above.
        guard currentVersion < Self.currentSchemaVersion else { return }
        try execute(sql: "PRAGMA user_version = 14;", operation: "set schema version 14")
    }

    /// One column added to `queue` by a migration.
    private struct ColumnAddition {
        let column: String
        let type: String
    }

    /// Reads `PRAGMA user_version`; throws when the read itself fails so a failure is never taken as v0.
    func readSchemaVersion() throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            throw DatabaseError.prepareFailed
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw DatabaseError.executionFailed }
        return Int(sqlite3_column_int(stmt, 0))
    }

    /// Adds every `queue` column introduced since v1 that is absent, on every open and whatever the recorded
    /// version, so a current-version backup missing a later column is repaired. `ADD COLUMN` errors on an
    /// existing column, hence the presence check.
    private func addMissingQueueColumns() throws {
        let columns = try getColumnNames(table: "queue")
        let additions = [
            ColumnAddition(column: "file_size", type: "INTEGER DEFAULT 0"),
            ColumnAddition(column: "skipped_reason", type: "TEXT"),
            ColumnAddition(column: "file_hash", type: "TEXT"),
            ColumnAddition(column: "claimed_at", type: "REAL"),
            ColumnAddition(column: "file_mtime", type: "REAL"),
            ColumnAddition(column: "task_id", type: "TEXT"),
            ColumnAddition(column: "hidden", type: "INTEGER NOT NULL DEFAULT 0"),
            ColumnAddition(column: "terminal", type: "INTEGER NOT NULL DEFAULT 0"),
            ColumnAddition(column: "document_id", type: "INTEGER"),
            ColumnAddition(column: "upload_attempted", type: "INTEGER NOT NULL DEFAULT 0"),
            ColumnAddition(column: "uploaded_device", type: "INTEGER"),
            ColumnAddition(column: "uploaded_inode", type: "INTEGER"),
            ColumnAddition(column: "user_excluded", type: "INTEGER NOT NULL DEFAULT 0")
        ]

        for addition in additions where !columns.contains(addition.column) {
            try execute(
                sql: "ALTER TABLE queue ADD COLUMN \(addition.column) \(addition.type);",
                operation: "add queue.\(addition.column) column"
            )
        }
    }

    private func createCacheTablesIfNeeded(currentVersion: Int) throws {
        guard currentVersion < 5 else { return }
        try execute(
            sql: """
            CREATE TABLE IF NOT EXISTS remote_manifest (
                checksum TEXT PRIMARY KEY, server_id INTEGER NOT NULL, updated_at REAL NOT NULL
            );
            """,
            operation: "create remote_manifest table"
        )
        try execute(
            sql: """
            CREATE TABLE IF NOT EXISTS tag_cache (
                name TEXT PRIMARY KEY, server_id INTEGER NOT NULL, updated_at REAL NOT NULL
            );
            """,
            operation: "create tag_cache table"
        )
    }

    func getColumnNames(table: String) throws -> [String] {
        var columns: [String] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            throw DatabaseError.prepareFailed
        }
        defer { sqlite3_finalize(stmt) }
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW {
            if let namePtr = sqlite3_column_text(stmt, 1) { columns.append(String(cString: namePtr)) }
            result = sqlite3_step(stmt)
        }
        guard result == SQLITE_DONE else { throw DatabaseError.executionFailed }
        return columns
    }
}
