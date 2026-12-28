// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared
import SQLite3

final class StatsRepository: @unchecked Sendable {
    let dbManager: DatabaseManager
    let notifications: DatabaseNotification?

    init(dbManager: DatabaseManager, notifications: DatabaseNotification? = nil) {
        self.dbManager = dbManager
        self.notifications = notifications
    }

    func notifyChanged() { notifications?.send() }

    func getDoneFilesLookup() throws -> [String: DoneFileIdentity] {
        try dbManager.sync { db in
            let sql = """
            SELECT file_path, file_size, file_mtime FROM queue
            WHERE status = 'done' OR (status = 'skipped' AND skipped_reason = 'History Cleared')
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }

            let rows: [(String, DoneFileIdentity)?] = try DatabaseManager.collectRows(stmt) { stmt in
                guard let path = DatabaseManager.columnString(stmt, 0) else { return nil }
                let size = sqlite3_column_int64(stmt, 1)
                let mtime: Double? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 2)
                return (path, DoneFileIdentity(size: size, mtime: mtime))
            }
            var lookup: [String: DoneFileIdentity] = [:]
            for case let (path, identity)? in rows { lookup[path] = identity }
            return lookup
        }
    }

    func getQueuedFileStates() throws -> [String: QueuedFileState] {
        try dbManager.sync { db in
            let sql = """
            SELECT file_path, status, file_size, file_mtime, skipped_reason, terminal,
                   upload_attempted != 0 OR task_id IS NOT NULL, user_excluded
            FROM queue
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }

            let rows: [(String, QueuedFileState)?] = try DatabaseManager.collectRows(stmt) { stmt in
                guard let path = DatabaseManager.columnString(stmt, 0) else { return nil }
                let mtime: Double? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 3)
                return (path, QueuedFileState(
                    status: QueueStatus(rawValue: DatabaseManager.columnString(stmt, 1) ?? "") ?? .unknown,
                    identity: DoneFileIdentity(size: sqlite3_column_int64(stmt, 2), mtime: mtime),
                    skippedReason: DatabaseManager.columnString(stmt, 4),
                    isTerminal: sqlite3_column_int(stmt, 5) != 0,
                    wasSent: sqlite3_column_int(stmt, 6) != 0,
                    isUserExcluded: sqlite3_column_int(stmt, 7) != 0
                ))
            }
            var states: [String: QueuedFileState] = [:]
            for case let (path, state)? in rows { states[path] = state }
            return states
        }
    }

    func getHistory(limit: Int = 50, includeHidden: Bool = false) throws -> [QueueItem] {
        try dbManager.sync { db in
            let sql = """
            SELECT id, file_path, status, retries, last_error, next_retry_at, created_at, updated_at,
                   file_size, skipped_reason, file_hash, task_id, file_mtime, document_id, upload_attempted,
                   uploaded_device, uploaded_inode, user_excluded
            FROM queue \(includeHidden ? "" : "WHERE hidden = 0") ORDER BY updated_at DESC LIMIT ?
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(limit))
            return try DatabaseManager.collectRows(stmt) { dbManager.parseQueueItem($0) }
        }
    }

    func getStats() throws -> UploadStats {
        // Intentionally not filtered on `hidden`: hiding history removes rows from the History
        // view, not from the app's lifetime counters. Stats stay truthful about everything that
        // ever happened, cleared or not.
        try dbManager.sync { db in
            var tally = QueueStatusTally()
            var oldestPending: Double?
            var lastSuccess: Date?

            let sql = "SELECT status, COUNT(*), SUM(retries), SUM(file_size), MIN(created_at), MAX(processed_at) FROM queue GROUP BY status"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
            do {
                defer { sqlite3_finalize(stmt) }
                var stepResult = sqlite3_step(stmt)
                while stepResult == SQLITE_ROW {
                    defer { stepResult = sqlite3_step(stmt) }
                    guard let statusPtr = sqlite3_column_text(stmt, 0) else { continue }
                    let status = String(cString: statusPtr)
                    let count = Int(sqlite3_column_int(stmt, 1))
                    let retries = Int(sqlite3_column_int(stmt, 2))
                    let bytes = sqlite3_column_int64(stmt, 3)

                    tally.accumulate(status: status, count: count, retries: retries, bytes: bytes)
                    if status == "done", sqlite3_column_type(stmt, 5) != SQLITE_NULL {
                        lastSuccess = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
                    }
                    if status == "pending", sqlite3_column_type(stmt, 4) != SQLITE_NULL {
                        oldestPending = Date().timeIntervalSince1970 - sqlite3_column_double(stmt, 4)
                    }
                }
                guard stepResult == SQLITE_DONE else { throw DatabaseError.executionFailed }
            }

            // Work still owed a retry: auth-failed rows (failed, not terminal) plus pending retries.
            let backlogSQL = """
            SELECT COUNT(*) FROM queue
            WHERE (status = 'failed' AND terminal = 0) OR (status = 'pending' AND retries > 0)
            """
            var backlogStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, backlogSQL, -1, &backlogStmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed
            }
            defer { sqlite3_finalize(backlogStmt) }
            guard sqlite3_step(backlogStmt) == SQLITE_ROW else { throw DatabaseError.executionFailed }
            let retryBacklog = Int(sqlite3_column_int64(backlogStmt, 0))

            return UploadStats(
                totalUploaded: tally.uploaded, totalFailed: tally.failed,
                totalSkipped: tally.skipped, totalPending: tally.pending,
                totalAwaitingConfirmation: tally.awaiting,
                totalBytes: tally.totalBytes,
                avgRetries: tally.uploaded > 0 ? Double(tally.totalRetries) / Double(tally.uploaded) : 0,
                retryBacklog: retryBacklog, oldestPendingAgeSeconds: oldestPending,
                lastSuccessfulUploadAt: lastSuccess
            )
        }
    }

    func getDailyUploads(days: Int = 7) throws -> [DailyUploadCount] {
        // Same rationale as getStats(): daily counts are historical facts, not affected by hiding.
        try dbManager.sync { db in
            let (windowSeconds, overflow) = days.multipliedReportingOverflow(by: 86_400)
            let cutoff = overflow ? 0 : max(0, Date().timeIntervalSince1970 - Double(windowSeconds))
            let sql = """
            SELECT DATE(processed_at, 'unixepoch', 'localtime') as day, COUNT(*) as cnt
            FROM queue WHERE status = 'done' AND processed_at >= ?
            GROUP BY day ORDER BY day ASC
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, cutoff)
            let rows: [DailyUploadCount?] = try DatabaseManager.collectRows(stmt) { stmt in
                guard let dayPtr = sqlite3_column_text(stmt, 0) else { return nil }
                return DailyUploadCount(date: String(cString: dayPtr), count: Int(sqlite3_column_int(stmt, 1)))
            }
            return rows.compactMap { $0 }
        }
    }

    func clearUploadHistory() throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "clear upload history") {
                // Hide, don't rewrite (and don't touch updated_at: hiding is not activity, and
                // count-based retention orders by updated_at — bumping it here would let hidden
                // rows outrank and evict still-visible history): status stays 'done'/'skipped' so local hash dedup
                // (fileHashExists, status = 'done') and any later confirmation polling keep
                // working on a row the user has merely hidden from the History view.
                let hideSql = "UPDATE queue SET hidden = 1 WHERE status IN ('done', 'skipped')"
                try Self.stepOnce(db, hideSql) { _ in }

                // Auth-failed rows (failed, not terminal) are still owed work and stay in the queue.
                let deleteSql = "DELETE FROM queue WHERE status = 'failed' AND terminal = 1"
                if sqlite3_exec(db, deleteSql, nil, nil, nil) != SQLITE_OK {
                    Logger.error("StatsRepository: DELETE failed", log: .database)
                    throw DatabaseError.executionFailed
                }
            }
            notifications?.reconcileCapacity(db: db)
        }
    }

    func deleteUploads(status: QueueStatus) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "delete uploads by status") {
                switch status {
                case .failed:
                    if sqlite3_exec(db, "DELETE FROM queue WHERE status = 'failed' AND terminal = 1", nil, nil, nil) != SQLITE_OK {
                        Logger.error("StatsRepository: DELETE failed", log: .database)
                        throw DatabaseError.executionFailed
                    }
                case .done, .skipped:
                    try Self.stepOnce(db, "UPDATE queue SET hidden = 1 WHERE status = ?") {
                        sqlite3_bind_text($0, 1, status.rawValue, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                    }
                case .pending:
                    // "Delete" on still-pending work means cancel it, not pretend it was ever
                    // processed: mark skipped/hidden and clear the retry/task bookkeeping so it
                    // cannot resurface on a later cycle.
                    let sql = """
                    UPDATE queue
                    SET status = 'skipped', terminal = 0, skipped_reason = 'Cancelled', hidden = 1,
                        next_retry_at = NULL, task_id = NULL, document_id = NULL,
                        uploaded_device = NULL, uploaded_inode = NULL, updated_at = ?
                    WHERE status = ?
                    """
                    try Self.stepOnce(db, sql) {
                        sqlite3_bind_double($0, 1, Date().timeIntervalSince1970)
                        sqlite3_bind_text($0, 2, status.rawValue, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                    }
                case .processing, .awaitingConfirmation:
                    // Never touch in-flight work: a processing row has a live upload underway, and
                    // an awaiting_confirmation row is carrying a task_id that a later cycle still
                    // needs to poll. Silently doing nothing would look like a bug, so log it.
                    Logger.info(
                        "StatsRepository: deleteUploads(status: \(status.rawValue)) is a no-op "
                            + "— in-flight rows are never hidden or cancelled",
                        log: .database
                    )
                case .unknown:
                    break
                }
            }
            notifications?.reconcileCapacity(db: db)
        }
    }

    /// Prepares, binds and runs one statement; throws if it cannot prepare or does not finish.
    private static func stepOnce(_ db: OpaquePointer?, _ sql: String, bind: (OpaquePointer?) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
        bind(stmt)
        let result = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        guard result == SQLITE_DONE else { throw DatabaseError.executionFailed }
    }

    func deleteUploads(ids: [Int64]) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "delete uploads by ids") {
                for id in ids {
                    let checkSql = "SELECT status FROM queue WHERE id = ?"
                    var checkStmt: OpaquePointer?
                    var status: QueueStatus = .unknown
                    guard sqlite3_prepare_v2(db, checkSql, -1, &checkStmt, nil) == SQLITE_OK else {
                        throw DatabaseError.prepareFailed
                    }
                    defer { sqlite3_finalize(checkStmt) }
                    sqlite3_bind_int64(checkStmt, 1, id)
                    let checkResult = sqlite3_step(checkStmt)
                    if checkResult == SQLITE_ROW, let rawPtr = sqlite3_column_text(checkStmt, 0) {
                        status = QueueStatus(rawValue: String(cString: rawPtr)) ?? .unknown
                    } else if checkResult != SQLITE_ROW && checkResult != SQLITE_DONE {
                        throw DatabaseError.executionFailed
                    }

                    switch status {
                    case .failed:
                        // A terminal failure is removed; an auth-failed row stays visible and is reclaimed.
                        try Self.stepOnce(db, "DELETE FROM queue WHERE id = ? AND terminal = 1") { sqlite3_bind_int64($0, 1, id) }
                    case .done, .skipped:
                        try Self.stepOnce(db, "UPDATE queue SET hidden = 1 WHERE id = ?") { sqlite3_bind_int64($0, 1, id) }
                    case .pending:
                        let sql = """
                        UPDATE queue
                        SET status = 'skipped', terminal = 0, skipped_reason = 'Cancelled', hidden = 1,
                            next_retry_at = NULL, task_id = NULL, document_id = NULL,
                        uploaded_device = NULL, uploaded_inode = NULL, updated_at = ?
                        WHERE id = ?
                        """
                        try Self.stepOnce(db, sql) {
                            sqlite3_bind_double($0, 1, Date().timeIntervalSince1970)
                            sqlite3_bind_int64($0, 2, id)
                        }
                    case .processing, .awaitingConfirmation, .unknown:
                        // Same rationale as deleteUploads(status:) — never discard in-flight
                        // tracking (a running upload, or a task_id a later cycle must still poll).
                        Logger.info(
                            "StatsRepository: deleteUploads(ids:) skipped id \(id) — status \(status.rawValue) is in-flight",
                            log: .database
                        )
                    }
                }
            }
            notifications?.reconcileCapacity(db: db)
        }
    }

    func clearAllHashes() throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "clear all hashes") {
                // In-flight rows keep their hash: an awaiting_confirmation row without a task id
                // settles by checksum, and a processing row is mid-upload. A file the user excluded keeps its
                // row, which is what holds the exclusion.
                let deleteSql = "DELETE FROM queue WHERE \(Self.prunableRows)"
                guard sqlite3_exec(db, deleteSql, nil, nil, nil) == SQLITE_OK,
                    sqlite3_exec(
                        db, "UPDATE queue SET file_hash = NULL WHERE status NOT IN ('processing', 'awaiting_confirmation')",
                        nil, nil, nil
                    ) == SQLITE_OK
                else {
                    Logger.error("StatsRepository: clear hashes failed", log: .database)
                    throw DatabaseError.executionFailed
                }
            }
            notifications?.reconcileCapacity(db: db)
        }
    }

    /// Whether another row with this hash is parked for confirmation, and the earliest of their next polls.
    func awaitingConfirmationTwin(hash: String, excludingID: Int64) throws -> (exists: Bool, nextPollAt: Double?) {
        try dbManager.sync { db in
            let sql = """
                SELECT COUNT(*), MIN(next_retry_at) FROM queue
                WHERE file_hash = ? AND status = 'awaiting_confirmation' AND id != ?
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, hash, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
            sqlite3_bind_int64(stmt, 2, excludingID)
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw DatabaseError.executionFailed }
            let exists = sqlite3_column_int64(stmt, 0) > 0
            let next = sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 1)
            return (exists, next)
        }
    }

    func fileHashExists(_ hash: String) throws -> Bool {
        try dbManager.sync { db in
            // Only 'done' counts as proof that this content reached the server. A 'skipped' row
            // means the opposite — the file was never uploaded (too large, unsupported type, or
            // itself judged a duplicate) — so treating it as proof would let one skip poison the
            // hash permanently and silently suppress every future copy of that content.
            let sql = "SELECT 1 FROM queue WHERE file_hash = ? AND status = 'done' LIMIT 1"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, hash, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
            let result = sqlite3_step(stmt)
            guard result == SQLITE_ROW || result == SQLITE_DONE else { throw DatabaseError.executionFailed }
            return result == SQLITE_ROW
        }
    }

    func setFileHash(id: Int64, hash: String) throws {
        try dbManager.sync { db in
            let sql = "UPDATE queue SET file_hash = ? WHERE id = ?"
            try Self.stepOnce(db, sql) {
                sqlite3_bind_text($0, 1, hash, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                sqlite3_bind_int64($0, 2, id)
            }
        }
    }

}

/// Running totals built from the `GROUP BY status` roll-up in `getStats()`.
///
/// Exists so `accumulate` takes one mutable receiver instead of a dozen `inout` counters.
struct QueueStatusTally {
    var uploaded = 0
    var failed = 0
    var skipped = 0
    var pending = 0
    var awaiting = 0
    var totalBytes: Int64 = 0
    var totalRetries = 0

    /// Folds one `(status, count, retries, bytes)` group row into the totals.
    mutating func accumulate(status: String, count: Int, retries: Int, bytes: Int64) {
        switch status {
        case QueueStatus.done.rawValue:
            totalRetries += retries
            uploaded += count
            totalBytes += bytes
        case QueueStatus.failed.rawValue:
            failed += count
        case QueueStatus.skipped.rawValue:
            skipped += count
        case QueueStatus.pending.rawValue, QueueStatus.processing.rawValue:
            pending += count
        case QueueStatus.awaitingConfirmation.rawValue:
            // In-flight work: the bytes are with the server but the consume task has not settled,
            // so the row is neither uploaded nor finished. Counted separately so the UI can name
            // the state, and rolled into the pending total so it can never vanish from the
            // "outstanding work" figure a user reads.
            awaiting += count
            pending += count
        default:
            break
        }
    }
}

extension DatabaseManager {
    /// Steps `stmt` to completion, mapping each row; throws unless the loop ends in `SQLITE_DONE`.
    static func collectRows<T>(_ stmt: OpaquePointer?, _ map: (OpaquePointer?) -> T) throws -> [T] {
        var rows: [T] = []
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW {
            rows.append(map(stmt))
            result = sqlite3_step(stmt)
        }
        guard result == SQLITE_DONE else { throw DatabaseError.executionFailed }
        return rows
    }
}
