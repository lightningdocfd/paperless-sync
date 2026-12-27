// SPDX-License-Identifier: GPL-3.0-only
//
//  DatabaseManager.swift
//  The SQLite handle, its serial queue, open/close, and row parsing; schema, maintenance and
//  integrity checks live in the DatabaseManager+ extensions.

import Foundation
import OSLog
import PaperlessSyncShared
import SQLite3
import Synchronization

// SAFETY: the SQLite handle `db` is touched only on `queue`, a private serial DispatchQueue
// (com.paperlesssync.db); the two status flags live in one `Mutex` so they can be read from any thread.
final class DatabaseManager: @unchecked Sendable {
    var db: OpaquePointer?
    let dbPath: String
    let queue = DispatchQueue(label: "com.paperlesssync.db", qos: .userInitiated)

    struct Status {
        var isOpen = false
        var wasCorruptedAndReset = false
    }

    let status = Mutex(Status())

    var isOpen: Bool { status.withLock { $0.isOpen } }
    var wasCorruptedAndReset: Bool { status.withLock { $0.wasCorruptedAndReset } }

    /// SQLITE_TRANSIENT (-1 cast to destructor type) tells SQLite to copy the bound value
    /// immediately, before sqlite3_bind_* returns. Using the canonical unsafeBitCast(-1, …)
    /// form matches the C macro definition exactly and avoids an intermediate OpaquePointer.
    static let SQLITE_TRANSIENT_PTR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Current schema version. Increment when adding migrations.
    static let currentSchemaVersion = 14

    /// Milliseconds SQLite waits on a locked database; applied as soon as the handle opens.
    let busyTimeoutMs: Int32

    /// Test seam: replaces the real `quickCheckInternal()` during `open()`.
    var quickCheckOverride: (() -> QuickCheckResult)?

    /// Test seam: replaces the result text of a pragma read during `enableWAL()` (nil runs the real pragma).
    var pragmaResultOverride: ((String) -> String?)?

    /// Test seam: replaces `FileManager.moveItem` for the file swaps inside `restoreDatabase`.
    var fileMoveOverride: ((String, String) throws -> Void)?

    /// Number of `.pre-restore-<ts>` copies of replaced databases kept next to the live file.
    static let preRestoreCopiesToKeep = 2

    init(path: String? = nil, busyTimeoutMs: Int32 = 5000) {
        self.busyTimeoutMs = busyTimeoutMs
        if let path {
            self.dbPath = path
        } else {
            let paperlessSyncDir = SettingsStore.supportDirectory
            try? FileManager.default.createDirectory(
                at: paperlessSyncDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paperlessSyncDir.path)
            self.dbPath = paperlessSyncDir.appendingPathComponent("paperlesssync.db").path
        }
    }

    func open() throws {
        try queue.sync {
            try openLocked()
        }
    }

    /// Body of `open()`. Must be called on `queue`.
    func openLocked() throws {
        guard db == nil else { return }

        // SQLite writes a handle into `db` even when open fails, and the docs require closing
        // it regardless. Leaving it non-nil is worse than the leak: `sync()`'s `guard db != nil`
        // would then pass, so every later query would run silently against a dead connection
        // instead of throwing, and a retry of open() would short-circuit on the guard above.
        try openHandleDiscardingOnFailure()

        // `quickCheckInternal()` (PRAGMA quick_check), not the full integrity_check: on a large
        // installed database the full check is slow enough to stall the main actor at launch
        // (`AppController.init` calls `open()` synchronously). See its doc comment for what it
        // trades away and where the full check still runs. `StartupCostStressTests` covers the
        // launch-time budget this exists for.
        // A short busy timeout keeps the synchronous launch-time check bounded; the configured one is
        // restored as soon as the check is done.
        sqlite3_busy_timeout(db, min(busyTimeoutMs, Self.quickCheckBusyTimeoutMs))
        let quickCheck = quickCheckRetryingWhenUnavailable()
        sqlite3_busy_timeout(db, busyTimeoutMs)
        switch quickCheck {
        case .ok:
            break
        case .unavailable(let code):
            Logger.error("Database integrity check could not run (SQLite code \(code)); leaving the file untouched", log: .database)
            closeHandle()
            throw DatabaseError.openFailed
        case .corrupt:
            Logger.error("Database integrity check failed! Renaming corrupted database...", log: .database)
            closeHandle()

            let fm = FileManager.default
            // Millisecond timestamp plus a counter until no file or sidecar already uses the name.
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            var corruptedPath = "\(dbPath).corrupted_\(stamp)"
            var attempt = 1
            while ["", "-wal", "-shm"].contains(where: { fm.fileExists(atPath: corruptedPath + $0) }) {
                corruptedPath = "\(dbPath).corrupted_\(stamp)_\(attempt)"
                attempt += 1
            }
            do {
                try fm.moveItem(atPath: dbPath, toPath: corruptedPath)
            } catch {
                Logger.error("Could not move the corrupted database aside: \(error.localizedDescription)", log: .database)
                throw DatabaseError.openFailed
            }
            // The -wal/-shm sidecars can themselves hold the corruption (or simply hold
            // uncommitted pages that belong with it); leaving them next to a fresh database
            // under the original name would have SQLite replay them into the new file on next
            // open, working right back into whatever produced the corruption in the first place.
            for suffix in ["-wal", "-shm"] {
                try? fm.moveItem(atPath: dbPath + suffix, toPath: corruptedPath + suffix)
            }
            status.withLock { $0.wasCorruptedAndReset = true }

            try openHandleDiscardingOnFailure()
        }

        // Any failure past this point must leave `db == nil`, matching `open()`'s contract that a thrown
        // open is a closed one. `refuseIfSchemaVersionIsNewerThanSupported` must be the first statement
        // in this block, before any mutation, so a newer-version database is refused untouched and
        // within the same catch. `runMigrations` re-checks the version as defense in depth.
        do {
            try refuseIfSchemaVersionIsNewerThanSupported()
            try enableWAL()
            restrictPermissions(atPath: dbPath)
            try createTables()
            try runMigrations()
        } catch {
            closeHandle()
            throw error
        }
        status.withLock { $0.isOpen = true }
    }

    /// Opens `dbPath` into `db`, guaranteeing `db == nil` if the open did not succeed.
    /// Must be called on `queue`.
    func openHandleDiscardingOnFailure() throws {
        guard sqlite3_open(dbPath, &db) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(db)
            db = nil
            Logger.error("Failed to open database: \(message)", log: .database)
            throw DatabaseError.openFailed
        }
        sqlite3_busy_timeout(db, busyTimeoutMs)
    }

    /// Closes `db` and clears it. Must be called on `queue`.
    ///
    /// Uses `sqlite3_close_v2` rather than `sqlite3_close`: the latter returns SQLITE_BUSY and
    /// does *not* free the connection when a prepared statement is still unfinalized, which would
    /// leave `restoreDatabase` deleting the file while the old connection still holds WAL locks.
    /// `close_v2` marks the connection zombie and frees it once the last statement finalizes.
    func closeHandle() {
        guard db != nil else { return }
        let result = sqlite3_close_v2(db)
        if result != SQLITE_OK {
            Logger.error("sqlite3_close_v2 returned \(result) while closing the database", log: .database)
        }
        db = nil
    }

    func close() {
        queue.sync {
            guard db != nil else { return }
            closeHandle()
            status.withLock { $0.isOpen = false }
        }
    }

    /// Executes a closure on the database queue, providing the raw SQLite pointer.
    /// This ensures thread-safe access to the database.
    func sync<T>(_ closure: (OpaquePointer?) throws -> T) throws -> T {
        try queue.sync {
            guard db != nil else { throw DatabaseError.openFailed }
            return try closure(db)
        }
    }

    /// Switches to WAL with secure_delete on and reads both back; throws if SQLite did not apply them.
    func enableWAL() throws {
        let mode = try pragmaText("PRAGMA journal_mode=WAL;").lowercased()
        guard mode == "wal" || mode == "memory" else {
            Logger.error("SQLite journal_mode is '\(mode)', expected WAL", log: .database)
            throw DatabaseError.queryFailed("enable WAL journal mode: journal_mode is \(mode)")
        }
        try execute(sql: "PRAGMA secure_delete = ON;", operation: "enable secure delete")
        let secureDelete = try pragmaText("PRAGMA secure_delete;")
        guard secureDelete == "1" else {
            Logger.error("SQLite secure_delete reads back '\(secureDelete)', expected 1", log: .database)
            throw DatabaseError.queryFailed("enable secure delete: secure_delete is \(secureDelete)")
        }
    }

    /// First column of the first row `sql` returns, or "" when it returns none.
    private func pragmaText(_ sql: String) throws -> String {
        if let text = pragmaResultOverride?(sql) { return text }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            throw DatabaseError.queryFailed("\(sql): \(lastErrorMessage())")
        }
        defer { sqlite3_finalize(stmt) }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return Self.columnString(stmt, 0) ?? ""
        case SQLITE_DONE: return ""
        default: throw DatabaseError.queryFailed("\(sql): \(lastErrorMessage())")
        }
    }

    /// Owner-only mode for the database file; a failure is logged, not fatal.
    func restrictPermissions(atPath path: String) {
        guard path != ":memory:" else { return }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            Logger.error("Could not restrict database file permissions: \(error.localizedDescription)", log: .database)
        }
    }

    // periphery:ignore - test hook: underlies checkIntegrity(), called directly by tests to check
    // the pragma result without going through the serial queue
    func checkIntegrityInternal() -> Bool {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                if let result = sqlite3_column_text(stmt, 0) {
                    return String(cString: result) == "ok"
                }
            }
        }
        return false
    }

    // periphery:ignore - test hook: exercised directly by DatabaseManager integrity tests
    /// Full integrity check, used by the user-triggered Advanced-settings check — never on the
    /// startup path (see `quickCheckInternal` in `DatabaseManager+IntegrityCheck.swift`, where it lives to
    /// keep this class body within the type-body-length budget).
    func checkIntegrity() -> Bool {
        queue.sync { checkIntegrityInternal() }
    }

    /// Text of column `index`, or nil when the column is NULL.
    static func columnString(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        sqlite3_column_text(stmt, index).map { String(cString: $0) }
    }

    func parseQueueItem(_ stmt: OpaquePointer?) -> QueueItem {
        guard let statement = stmt else {
            return QueueItem(
                id: 0, filePath: "", status: .unknown, retries: 0, lastError: nil, nextRetryAt: nil,
                createdAt: 0, updatedAt: 0, fileSize: 0, skippedReason: nil, fileHash: nil
            )
        }
        let statusString = Self.columnString(statement, 2) ?? ""
        // Callers whose SELECT predates the task_id column simply do not supply it; reading past
        // the last column is undefined, so bound it explicitly rather than trusting the index.
        let taskID: String? = sqlite3_column_count(statement) > 11
            ? sqlite3_column_text(statement, 11).map { String(cString: $0) }
            : nil
        // Same rationale as task_id above: a SELECT written before file_mtime was added to the
        // projection simply does not supply column 12.
        let fileMtime: Double? = sqlite3_column_count(statement) > 12
            && sqlite3_column_type(statement, 12) != SQLITE_NULL
            ? sqlite3_column_double(statement, 12)
            : nil
        // Column 13: the Paperless document id, absent from older projections.
        let documentID: Int? = sqlite3_column_count(statement) > 13
            && sqlite3_column_type(statement, 13) != SQLITE_NULL
            ? Int(sqlite3_column_int64(statement, 13))
            : nil
        // Column 14: whether an upload was ever attempted, absent from older projections.
        let uploadAttempted = sqlite3_column_count(statement) > 14 && sqlite3_column_int(statement, 14) != 0
        // Columns 15 and 16: the file's device and inode at the first upload attempt, absent from older projections.
        let hasIdentity = sqlite3_column_count(statement) > 16
        let uploadedDevice: Int64? = hasIdentity && sqlite3_column_type(statement, 15) != SQLITE_NULL
            ? sqlite3_column_int64(statement, 15) : nil
        let uploadedInode: Int64? = hasIdentity && sqlite3_column_type(statement, 16) != SQLITE_NULL
            ? sqlite3_column_int64(statement, 16) : nil
        // Column 17: whether the user excluded the file in History, absent from projections that do not need it.
        let isExcluded = sqlite3_column_count(statement) > 17 && sqlite3_column_int(statement, 17) != 0
        return QueueItem(
            id: sqlite3_column_int64(statement, 0),
            filePath: Self.columnString(statement, 1) ?? "",
            status: QueueStatus(rawValue: statusString) ?? .unknown,
            retries: Int(sqlite3_column_int(statement, 3)),
            lastError: sqlite3_column_text(statement, 4).map { String(cString: $0) },
            nextRetryAt: sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 5),
            createdAt: sqlite3_column_double(statement, 6),
            updatedAt: sqlite3_column_double(statement, 7),
            fileSize: sqlite3_column_int64(statement, 8),
            skippedReason: sqlite3_column_text(statement, 9).map { String(cString: $0) },
            fileHash: sqlite3_column_text(statement, 10).map { String(cString: $0) },
            taskID: taskID,
            fileMtime: fileMtime,
            documentID: documentID,
            uploadAttempted: uploadAttempted,
            uploadedDevice: uploadedDevice,
            uploadedInode: uploadedInode,
            isExcluded: isExcluded
        )
    }

    /// Writes a consistent copy of the database to `url` via `VACUUM INTO`.
    ///
    /// Every failure must throw. This backs a user-facing "Back Up Database" button, and silently
    /// reporting success for a file that was never written is the one outcome a backup feature
    /// must never produce.
}
