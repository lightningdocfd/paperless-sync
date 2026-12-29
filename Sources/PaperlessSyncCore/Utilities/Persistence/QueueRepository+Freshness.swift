// SPDX-License-Identifier: GPL-3.0-only
//
//  QueueRepository+Freshness.swift
//  Releasing a claimed row without spending a retry, for the upload-time freshness guard.
//
//  Split out of QueueRepository.swift to keep the class body within the file-length budget.

import Foundation
import PaperlessSyncShared
import SQLite3

extension QueueRepository {
    /// Releases a claimed row back to `pending` without spending a retry, refreshing the file
    /// identity to what was just observed on disk. Used by the upload-time freshness guard: a file
    /// modified too recently to trust must not be hashed or uploaded, but rescheduling it should
    /// never count against `maxRetries` the way a real failure does.
    ///
    /// `clearFileIdentity` clears `file_hash`, `task_id`, `document_id`, `retries` and `last_error` — pass `true` whenever the fresh stat
    /// disagrees with what the row remembered, mirroring what `addFile`'s upsert does on a genuine
    /// change, so nothing is later confirmed or uploaded against bytes that no longer exist.
    func deferWithoutRetry(id: Int64, until: Date, freshFileSize: Int64, freshFileMtime: Double?, clearFileIdentity: Bool) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "defer without retry") {
                let sql = """
                UPDATE queue
                SET status = 'pending',
                    terminal = 0,
                    next_retry_at = ?,
                    claimed_at = NULL,
                    updated_at = ?,
                    file_size = ?,
                    file_mtime = COALESCE(?, file_mtime),
                    file_hash = CASE WHEN ? THEN NULL ELSE file_hash END,
                    task_id = CASE WHEN ? THEN NULL ELSE task_id END,
                    document_id = CASE WHEN ? THEN NULL ELSE document_id END,
                    upload_attempted = CASE WHEN ?8 THEN 0 ELSE upload_attempted END,
                    uploaded_device = CASE WHEN ?8 THEN NULL ELSE uploaded_device END,
                    uploaded_inode = CASE WHEN ?8 THEN NULL ELSE uploaded_inode END,
                    retries = CASE WHEN ? THEN 0 ELSE retries END,
                    last_error = CASE WHEN ? THEN NULL ELSE last_error END,
                    hidden = CASE WHEN ? THEN 0 ELSE hidden END,
                    skipped_reason = NULL
                WHERE id = ?
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }

                let now = Date().timeIntervalSince1970
                sqlite3_bind_double(stmt, 1, until.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 2, now)
                sqlite3_bind_int64(stmt, 3, freshFileSize)
                if let freshFileMtime { sqlite3_bind_double(stmt, 4, freshFileMtime) } else { sqlite3_bind_null(stmt, 4) }
                sqlite3_bind_int(stmt, 5, clearFileIdentity ? 1 : 0)
                sqlite3_bind_int(stmt, 6, clearFileIdentity ? 1 : 0)
                sqlite3_bind_int(stmt, 7, clearFileIdentity ? 1 : 0)
                sqlite3_bind_int(stmt, 8, clearFileIdentity ? 1 : 0)
                sqlite3_bind_int(stmt, 9, clearFileIdentity ? 1 : 0)
                sqlite3_bind_int(stmt, 10, clearFileIdentity ? 1 : 0)
                sqlite3_bind_int(stmt, 11, clearFileIdentity ? 1 : 0)
                sqlite3_bind_int64(stmt, 12, id)

                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
                notifications.send()
            }
        }
    }

    /// Closes out pending rows whose `retries` is above the `RetryPolicy` claim ceiling, which the
    /// claim can never hand out. Runs inside the claim transaction.
    func failStrandedRetryRows(db: OpaquePointer?, now: Double, policy: RetryPolicy) throws {
        // Claimable while retries <= maxRetries (see RetryPolicy), so retries > maxRetries is stranded.
        let sql = """
        UPDATE queue
        SET status = 'failed', terminal = 1, last_error = 'Max retries exceeded', next_retry_at = NULL, updated_at = ?
        WHERE status = 'pending' AND next_retry_at IS NOT NULL AND retries > ?
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now)
        sqlite3_bind_int64(stmt, 2, Int64(policy.maxRetries))
        if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
        if sqlite3_changes(db) > 0 { notifications.send() }
    }
}

extension QueueRepository {
    func pathExists(db: OpaquePointer?, path: String) throws -> Bool {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT 1 FROM queue WHERE file_path = ? LIMIT 1", -1, &stmt, nil) != SQLITE_OK {
            throw DatabaseError.prepareFailed
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, path, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseError.executionFailed
        }
    }

    /// Rows counted against `maxQueueSize`: all but the files the user excluded.
    static let capacityCountSQL = """
    SELECT (SELECT COUNT(*) FROM queue) - (SELECT COUNT(*) FROM queue WHERE user_excluded = 1)
    """

    func capacityCount(db: OpaquePointer?) throws -> Int {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, Self.capacityCountSQL, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw DatabaseError.executionFailed }
        return Int(sqlite3_column_int(stmt, 0))
    }

    /// A full queue still updates paths it already holds; only new paths consume `remainingSpace`.
    func filesToAdd(
        db: OpaquePointer?, files: [ScannedFile], remainingSpace: Int
    ) throws -> (selected: [ScannedFile], refusedPaths: [String]) {
        var space = remainingSpace
        var selected: [ScannedFile] = []
        var refusedPaths: [String] = []
        for file in files {
            let exists = try pathExists(db: db, path: file.path)
            if exists || space > 0 {
                if !exists { space -= 1 }
                selected.append(file)
            } else {
                refusedPaths.append(file.path)
            }
        }
        return (selected, refusedPaths)
    }

    /// Returns claimed rows that were never started to `pending`, spending no retry.
    /// `updated_at` is dated `settledFor` seconds back, so they do not wait out the debounce a second time
    /// and still sort as recent in History.
    func releaseClaims(ids: [Int64], settledFor: Double) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "release claims") {
                let sql = """
                UPDATE queue SET status = 'pending', claimed_at = NULL, updated_at = ?
                WHERE id = ? AND status = 'processing'
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed
                }
                defer { sqlite3_finalize(stmt) }
                let settledAt = Date().timeIntervalSince1970 - settledFor
                for id in ids {
                    sqlite3_reset(stmt)
                    sqlite3_bind_double(stmt, 1, settledAt)
                    sqlite3_bind_int64(stmt, 2, id)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw DatabaseError.executionFailed }
                }
            }
            notifications.send()
        }
    }

    /// Resets processing items whose lease is older than `leaseTimeout` seconds.
    /// Use during normal runtime to recover from stale claims without a full reset.
    func resetExpiredLeases(leaseTimeout: Double = 600) {
        do {
            try resetExpiredLeasesThrowing(leaseTimeout: leaseTimeout)
        } catch {
            Logger.error("resetExpiredLeases failed: \(error.localizedDescription)", log: .database)
        }
    }

    private func resetExpiredLeasesThrowing(leaseTimeout: Double) throws {
        try dbManager.sync { db in
            let expiry = Date().timeIntervalSince1970 - leaseTimeout
            let sql = """
            UPDATE queue SET status = 'pending', claimed_at = NULL
            WHERE status = 'processing' AND (claimed_at IS NULL OR claimed_at < ?)
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, expiry)
            let result = sqlite3_step(stmt)
            guard result == SQLITE_DONE else {
                throw DatabaseError.executionFailed
            }
            if sqlite3_changes(db) > 0 { notifications.send() }
        }
    }
}
