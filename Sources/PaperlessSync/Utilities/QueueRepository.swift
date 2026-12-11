// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3

final class QueueRepository: @unchecked Sendable {
    let dbManager: DatabaseManager
    let notifications: DatabaseNotification
    static let maxQueueSize = 100_000

    init(dbManager: DatabaseManager, notifications: DatabaseNotification) {
        self.dbManager = dbManager
        self.notifications = notifications
    }

    /// The upsert `addFilesWithStatus` runs, built once as a static (see `upsertFileSQL`).
    ///
    /// `changed` does not treat a NULL stored `file_mtime` as changed: legacy rows keep a NULL
    /// forever and would re-upload on every touch. `file_mtime` is refreshed unconditionally, so a
    /// legacy NULL backfills on first touch.
    ///
    /// `skipped_reason` takes `excluded.skipped_reason` whenever `changed` is true, so a fresh reason
    /// (e.g. "Empty file") is recorded when a file shrinks back to zero bytes.
    private static let addFilesWithStatusSQL: String = {
        let changed = """
        (queue.file_size != excluded.file_size \
        OR (queue.file_mtime IS NOT NULL AND excluded.file_mtime IS NOT NULL AND excluded.file_mtime != 0 \
        AND queue.file_mtime != excluded.file_mtime))
        """
        return """
        INSERT INTO queue (file_path, created_at, updated_at, file_size, file_mtime, status, file_hash, skipped_reason)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(file_path) DO UPDATE SET
            updated_at = CASE WHEN \(changed) OR queue.status NOT IN ('done', 'skipped') THEN excluded.updated_at ELSE queue.updated_at END,
            status = CASE WHEN \(changed) THEN excluded.status ELSE queue.status END,
            file_size = CASE WHEN \(changed) THEN excluded.file_size ELSE queue.file_size END,
            file_mtime = CASE WHEN excluded.file_mtime != 0 THEN excluded.file_mtime ELSE queue.file_mtime END,
            file_hash = CASE WHEN \(changed) THEN excluded.file_hash ELSE queue.file_hash END,
            retries = CASE WHEN \(changed) THEN 0 ELSE queue.retries END,
            last_error = CASE WHEN \(changed) THEN NULL ELSE queue.last_error END,
            skipped_reason = CASE WHEN \(changed) THEN excluded.skipped_reason ELSE queue.skipped_reason END,
            next_retry_at = CASE WHEN \(changed) THEN NULL ELSE queue.next_retry_at END,
            task_id = CASE WHEN \(changed) THEN NULL ELSE queue.task_id END,
            document_id = CASE WHEN \(changed) THEN NULL ELSE queue.document_id END,
            terminal = CASE WHEN \(changed) THEN 0 ELSE queue.terminal END,
            hidden = CASE WHEN \(changed) THEN 0 ELSE queue.hidden END
        WHERE queue.status NOT IN ('processing', 'awaiting_confirmation')
          AND (queue.status NOT IN ('done', 'skipped') OR \(changed)
               OR (queue.file_mtime IS NULL AND excluded.file_mtime != 0))
        """
    }()

    /// True when upserting `file` would only fill in a legacy NULL `file_mtime` on an unchanged
    /// `done`/`skipped` row, which is bookkeeping rather than an added file.
    private func isPureMtimeBackfill(db: OpaquePointer?, path: String, size: Int64) -> Bool {
        var stmt: OpaquePointer?
        let sql = "SELECT status, file_size, file_mtime FROM queue WHERE file_path = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, path, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
        guard sqlite3_step(stmt) == SQLITE_ROW, let statusPtr = sqlite3_column_text(stmt, 0) else { return false }
        let status = String(cString: statusPtr)
        return ["done", "skipped"].contains(status)
            && sqlite3_column_int64(stmt, 1) == size
            && sqlite3_column_type(stmt, 2) == SQLITE_NULL
    }

    /// Binds one `ScannedFile` and steps the prepared upsert, returning whether it actually changed
    /// a row (vs. being skipped by the `WHERE` guard, e.g. a row currently `processing`).
    private func bindAndStepAddFilesWithStatus(
        stmt: OpaquePointer?, db: OpaquePointer?, file: ScannedFile, now: Double, updatedAt: Double
    ) throws -> Bool {
        let backfillOnly = isPureMtimeBackfill(db: db, path: file.path, size: file.size)
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        sqlite3_bind_text(stmt, 1, file.path, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
        sqlite3_bind_double(stmt, 2, now)
        sqlite3_bind_double(stmt, 3, updatedAt)
        sqlite3_bind_int64(stmt, 4, file.size)
        if let mtime = file.mtime {
            sqlite3_bind_double(stmt, 5, mtime)
        } else {
            sqlite3_bind_null(stmt, 5)
        }
        sqlite3_bind_text(stmt, 6, file.status.rawValue, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
        if let hash = file.hash {
            sqlite3_bind_text(stmt, 7, hash, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
        } else {
            sqlite3_bind_null(stmt, 7)
        }
        if let skippedReason = file.skippedReason {
            sqlite3_bind_text(stmt, 8, skippedReason, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
        } else {
            sqlite3_bind_null(stmt, 8)
        }

        if sqlite3_step(stmt) != SQLITE_DONE {
            throw DatabaseError.executionFailed
        }
        return sqlite3_changes(db) > 0 && !backfillOnly
    }

    func addFilesWithStatus(_ files: [ScannedFile], bypassDebounce: Bool = false) throws -> Int {
        try dbManager.sync { db in
            let currentCount = try countInternal(db: db, status: nil)
            let toAdd = try filesToAdd(db: db, files: files, remainingSpace: max(0, Self.maxQueueSize - currentCount))

            if toAdd.isEmpty { return 0 }

            let addedCount = try dbManager.withTransaction(name: "add files with status") {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, Self.addFilesWithStatusSQL, -1, &stmt, nil) != SQLITE_OK {
                    throw DatabaseError.prepareFailed
                }
                defer { sqlite3_finalize(stmt) }

                let now = Date().timeIntervalSince1970
                let updatedAt = bypassDebounce ? (now - 3600) : now
                var addedCount = 0
                for file in toAdd
                where try bindAndStepAddFilesWithStatus(stmt: stmt, db: db, file: file, now: now, updatedAt: updatedAt) {
                    addedCount += 1
                }
                return addedCount
            }

            if addedCount > 0 {
                notifications.send()
            }
            return addedCount
        }
    }

    /// The upsert `addFile` runs.
    ///
    /// Built once as a static rather than rebuilt per call: the `changed` predicate is
    /// interpolated into eight `CASE` arms, and keeping them in one place is what stops an arm
    /// from being updated without the others when the change-detection rule changes.
    private static let upsertFileSQL: String = {
        // Re-queue when file size OR mtime changes so same-size content replacements are detected.
        //
        // A NULL stored `file_mtime` is not "changed" on its own: legacy rows keep a NULL forever and
        // would re-upload on every touch. `file_mtime` is refreshed outside this predicate, so a legacy
        // NULL backfills silently on first touch.
        let changed = """
        (queue.file_size != excluded.file_size \
        OR (queue.file_mtime IS NOT NULL AND excluded.file_mtime != 0 AND queue.file_mtime != excluded.file_mtime))
        """
        return """
        INSERT INTO queue (file_path, created_at, updated_at, file_size, file_mtime, status, skipped_reason)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(file_path) DO UPDATE SET
            updated_at = CASE WHEN \(changed) OR queue.status NOT IN ('done', 'skipped') THEN excluded.updated_at ELSE queue.updated_at END,
            status = CASE WHEN \(changed) THEN excluded.status ELSE queue.status END,
            file_size = CASE WHEN \(changed) THEN excluded.file_size ELSE queue.file_size END,
            file_mtime = CASE WHEN excluded.file_mtime != 0 THEN excluded.file_mtime ELSE queue.file_mtime END,
            file_hash = CASE WHEN \(changed) THEN NULL ELSE queue.file_hash END,
            retries = CASE WHEN \(changed) THEN 0 ELSE queue.retries END,
            last_error = CASE WHEN \(changed) THEN NULL ELSE queue.last_error END,
            skipped_reason = CASE WHEN \(changed) THEN excluded.skipped_reason ELSE queue.skipped_reason END,
            next_retry_at = CASE WHEN \(changed) THEN NULL ELSE queue.next_retry_at END,
            task_id = CASE WHEN \(changed) THEN NULL ELSE queue.task_id END,
            document_id = CASE WHEN \(changed) THEN NULL ELSE queue.document_id END,
            terminal = CASE WHEN \(changed) THEN 0 ELSE queue.terminal END,
            hidden = CASE WHEN \(changed) THEN 0 ELSE queue.hidden END
        WHERE queue.status NOT IN ('processing', 'awaiting_confirmation')
          AND (queue.status NOT IN ('done', 'skipped') OR \(changed)
               OR (queue.file_mtime IS NULL AND excluded.file_mtime != 0))
        """
    }()

    func addFile(
        _ path: String, fileSize: Int64 = 0, initialStatus: QueueStatus = .pending, skippedReason: String? = nil
    ) throws -> Bool {
        // Read mtime from disk; fall back to 0 if unavailable.
        let fileMtime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
            .map { $0.timeIntervalSince1970 } ?? 0.0

        return try dbManager.sync { db in
            let count = try countInternal(db: db, status: nil)
            if count >= Self.maxQueueSize, try !pathExists(db: db, path: path) { return false }

            return try dbManager.withTransaction(name: "add file") {
                let backfillOnly = isPureMtimeBackfill(db: db, path: path, size: fileSize)
                let sql = Self.upsertFileSQL
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }

                let now = Date().timeIntervalSince1970
                sqlite3_bind_text(stmt, 1, path, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                sqlite3_bind_double(stmt, 2, now)
                sqlite3_bind_double(stmt, 3, now)
                sqlite3_bind_int64(stmt, 4, fileSize)
                sqlite3_bind_double(stmt, 5, fileMtime)
                sqlite3_bind_text(stmt, 6, initialStatus.rawValue, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                if let skippedReason {
                    sqlite3_bind_text(stmt, 7, skippedReason, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                } else {
                    sqlite3_bind_null(stmt, 7)
                }

                // A step failure (e.g. SQLITE_FULL) throws rather than returning false, which a no-op upsert
                // also returns; `FileEventIntake` discards the result, so a swallowed failure would drop the
                // file with no error.
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw DatabaseError.executionFailed }
                if sqlite3_changes(db) > 0, !backfillOnly {
                    notifications.send()
                    return true
                }
                return false
            }
        }
    }

    func claimNextPendingBatch(debounce: Double, maxRetries: Int, limit: Int) throws -> [QueueItem] {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "claim pending batch") {
                let now = Date().timeIntervalSince1970

                // Atomically claim eligible rows by marking them processing in the same transaction.
                // This prevents duplicate work when the engine re-enters or two processes share the DB.
                //
                // Three distinct kinds of row are eligible, and the middle one is easy to lose:
                //   1. A fresh pending row, gated by the debounce so a file still being written settles first.
                //   2. A pending row re-queued after a transient failure. SyncEngine writes these with a
                //      future `next_retry_at`, so the backoff — not the debounce — is what gates them.
                //      Requiring `next_retry_at IS NULL` on the pending branch stranded every one of these
                //      forever: the row is `pending`, so the `failed` branch never saw it either.
                //   3. A `failed` row that is not `terminal` (an auth failure, which spends no retry).
                // Mirrors RetryPolicy: a pending retry is claimable while `retries <= maxRetries`.
                try failStrandedRetryRows(db: db, now: now, policy: RetryPolicy(maxRetries: maxRetries))

                let claimSQL = """
                UPDATE queue
                SET status = 'processing', hidden = 0, claimed_at = ?, updated_at = ?
                WHERE id IN (
                    SELECT id FROM queue
                    WHERE (status = 'pending' AND next_retry_at IS NULL AND updated_at <= ?)
                       OR (status = 'pending' AND next_retry_at IS NOT NULL AND next_retry_at <= ? AND retries <= ?)
                       OR (status = 'failed' AND terminal = 0 AND (next_retry_at IS NULL OR next_retry_at <= ?))
                    ORDER BY created_at ASC
                    LIMIT ?
                )
                """
                var claimStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, claimSQL, -1, &claimStmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(claimStmt) }

                sqlite3_bind_double(claimStmt, 1, now)
                sqlite3_bind_double(claimStmt, 2, now)
                sqlite3_bind_double(claimStmt, 3, now - debounce)
                sqlite3_bind_double(claimStmt, 4, now)
                sqlite3_bind_int64(claimStmt, 5, Int64(max(0, maxRetries)))
                sqlite3_bind_double(claimStmt, 6, now)
                sqlite3_bind_int64(claimStmt, 7, Int64(limit))

                if sqlite3_step(claimStmt) != SQLITE_DONE { throw DatabaseError.executionFailed }

                // Now fetch the rows we just claimed.
                let fetchSQL = """
                SELECT id, file_path, status, retries, last_error, next_retry_at, created_at, updated_at,
                       file_size, skipped_reason, file_hash, task_id, file_mtime, document_id
                FROM queue
                WHERE status = 'processing' AND claimed_at = ?
                ORDER BY created_at ASC
                """
                var fetchStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, fetchSQL, -1, &fetchStmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(fetchStmt) }

                sqlite3_bind_double(fetchStmt, 1, now)

                var items: [QueueItem] = []
                var fetchResult = sqlite3_step(fetchStmt)
                while fetchResult == SQLITE_ROW {
                    items.append(dbManager.parseQueueItem(fetchStmt))
                    fetchResult = sqlite3_step(fetchStmt)
                }
                guard fetchResult == SQLITE_DONE else { throw DatabaseError.executionFailed }
                return items
            }
        }
    }

    func setStatus(id: Int64, status: QueueStatus, error: String? = nil, nextRetry: Double? = nil, incrementRetry: Bool = false) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "set status") {
                let sql: String
                if status == .done {
                    // swiftlint:disable:next line_length
                    sql = "UPDATE queue SET status = ?, terminal = 0, hidden = 0, last_error = ?, next_retry_at = ?, processed_at = ?, updated_at = ? WHERE id = ?"
                } else if incrementRetry {
                    sql = """
                    UPDATE queue
                    SET status = ?, terminal = 0, document_id = NULL, last_error = ?, next_retry_at = ?,
                        retries = retries + 1, updated_at = ?
                    WHERE id = ?
                    """
                } else {
                    sql = """
                    UPDATE queue
                    SET status = ?, terminal = 0, document_id = NULL, last_error = ?, next_retry_at = ?, updated_at = ?
                    WHERE id = ?
                    """
                }

                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }

                let now = Date().timeIntervalSince1970
                sqlite3_bind_text(stmt, 1, status.rawValue, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                if let error {
                    sqlite3_bind_text(stmt, 2, error, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                } else {
                    sqlite3_bind_null(stmt, 2)
                }
                if let nextRetry { sqlite3_bind_double(stmt, 3, nextRetry) } else { sqlite3_bind_null(stmt, 3) }

                if status == .done {
                    sqlite3_bind_double(stmt, 4, now)
                    sqlite3_bind_double(stmt, 5, now)
                    sqlite3_bind_int64(stmt, 6, id)
                } else {
                    sqlite3_bind_double(stmt, 4, now)
                    sqlite3_bind_int64(stmt, 5, id)
                }

                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
                notifications.send()
            }
        }
    }

    func setSkipped(id: Int64, reason: String) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "set skipped") {
                let sql = """
                UPDATE queue SET status = 'skipped', terminal = 0, document_id = NULL, task_id = NULL,
                    last_error = NULL, next_retry_at = NULL, claimed_at = NULL, skipped_reason = ?, updated_at = ?
                WHERE id = ?
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }

                sqlite3_bind_text(stmt, 1, reason, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 3, id)

                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
                notifications.send()
            }
        }
    }

    func count(status: QueueStatus?) throws -> Int {
        try dbManager.sync { db in try countInternal(db: db, status: status) }
    }

    private func countInternal(db: OpaquePointer?, status: QueueStatus?) throws -> Int {
        let sql = (status != nil) ? "SELECT COUNT(*) FROM queue WHERE status = ?" : "SELECT COUNT(*) FROM queue"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
        defer { sqlite3_finalize(stmt) }
        if let status { sqlite3_bind_text(stmt, 1, status.rawValue, -1, DatabaseManager.SQLITE_TRANSIENT_PTR) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw DatabaseError.executionFailed }
        return Int(sqlite3_column_int(stmt, 0))
    }

    /// Resets all processing items. Call on startup (crash recovery) to release any rows
    /// that were left in-flight by a prior process.
    func resetAllProcessingItems() {
        let sql = "UPDATE queue SET status = 'pending', claimed_at = NULL WHERE status = 'processing'"
        do {
            try dbManager.sync { db in
                guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw DatabaseError.executionFailed }
            }
            notifications.send()
        } catch { Logger.error("resetAllProcessingItems failed: \(error.localizedDescription)", log: .database) }
    }

}
