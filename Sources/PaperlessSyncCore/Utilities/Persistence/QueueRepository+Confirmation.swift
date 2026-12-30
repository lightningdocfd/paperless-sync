// SPDX-License-Identifier: GPL-3.0-only
//
//  QueueRepository+Confirmation.swift
//  Queue rows parked on a Paperless consume task, plus the manual retry entry point.
//
//  Split out of QueueRepository.swift to keep the class body readable.

import Foundation
import PaperlessSyncShared
import SQLite3

extension QueueRepository {
    // MARK: - Deferred upload confirmation

    /// Rows whose bytes the server accepted but whose consume task has not been resolved yet.
    ///
    /// Deliberately not a claim: these hold no upload slot, cost one cheap GET each, and the engine
    /// is a single actor, so marking them in-flight would only add a state to recover from.
    func fetchAwaitingConfirmation(limit: Int) throws -> [QueueItem] {
        try dbManager.sync { db in
            let sql = """
            SELECT id, file_path, status, retries, last_error, next_retry_at, created_at, updated_at,
                   file_size, skipped_reason, file_hash, task_id, file_mtime, document_id, upload_attempted,
                   uploaded_device, uploaded_inode
            FROM queue
            WHERE status = 'awaiting_confirmation' AND (next_retry_at IS NULL OR next_retry_at <= ?)
            ORDER BY updated_at ASC
            LIMIT ?
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 2, Int64(limit))
            return try DatabaseManager.collectRows(stmt) { dbManager.parseQueueItem($0) }
        }
    }

    /// Updates only the poll backoff for a row parked in `awaiting_confirmation`, leaving
    /// `updated_at` untouched. `expireConfirmationIfStale` measures the 3600s confirmation window
    /// from `updated_at`; touching it here on every poll would silently keep re-extending that
    /// window and a slow consume task would never expire back onto the retry path.
    func setConfirmationPollAfter(id: Int64, date: Date) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "set confirmation poll after") {
                let sql = "UPDATE queue SET next_retry_at = ? WHERE id = ? AND status = 'awaiting_confirmation'"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 2, id)
                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
            }
        }
    }

    /// Parks a row until its consume task settles, recording the identifier it will be polled by.
    func setAwaitingConfirmation(id: Int64, taskID: String) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "set awaiting confirmation") {
                // swiftlint:disable:next line_length
                let sql = "UPDATE queue SET status = 'awaiting_confirmation', terminal = 0, document_id = NULL, upload_attempted = 1, task_id = ?, last_error = NULL, next_retry_at = NULL, updated_at = ? WHERE id = ?"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, taskID, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 3, id)
                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
                notifications.send()
            }
        }
    }

    /// Parks a row for confirmation by checksum: the server accepted the bytes but returned no
    /// consume-task id at all (very old servers, or a proxy that rewrites the response body).
    /// `task_id` is left NULL so `settleConfirmation` knows to confirm by checksum instead of
    /// polling `/api/tasks/`.
    func setAwaitingConfirmationByChecksum(id: Int64) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "set awaiting confirmation by checksum") {
                let sql = """
                UPDATE queue SET status = 'awaiting_confirmation', terminal = 0, document_id = NULL,
                                 upload_attempted = 1, task_id = NULL, last_error = NULL,
                                 next_retry_at = NULL, updated_at = ? WHERE id = ?
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 2, id)
                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
                notifications.send()
            }
        }
    }

    /// Records that this row's bytes are about to be POSTed; the device token and inode are stored only while NULL.
    func markUploadAttempted(id: Int64, device: Int64?, inode: Int64?) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "mark upload attempted") {
                var stmt: OpaquePointer?
                let sql = """
                UPDATE queue SET upload_attempted = 1, uploaded_device = COALESCE(uploaded_device, ?),
                    uploaded_inode = COALESCE(uploaded_inode, ?) WHERE id = ?
                """
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
                    throw DatabaseError.prepareFailed
                }
                defer { sqlite3_finalize(stmt) }
                if let device { sqlite3_bind_int64(stmt, 1, device) } else { sqlite3_bind_null(stmt, 1) }
                if let inode { sqlite3_bind_int64(stmt, 2, inode) } else { sqlite3_bind_null(stmt, 2) }
                sqlite3_bind_int64(stmt, 3, id)
                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
            }
        }
    }

    /// Sets or clears the stored consume-task identifier without touching the row's status.
    /// Clearing it is what makes a retry upload again rather than re-poll.
    func setTaskID(id: Int64, taskID: String?) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "set task id") {
                let sql = "UPDATE queue SET task_id = ?1 WHERE id = ?2"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                if let taskID {
                    sqlite3_bind_text(stmt, 1, taskID, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                } else {
                    sqlite3_bind_null(stmt, 1)
                }
                sqlite3_bind_int64(stmt, 2, id)
                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
            }
        }
    }

    /// Records the Paperless document id on a row that is still `done`, without touching status or
    /// `updated_at`; a row re-queued by an edit since the `.done` write is left alone.
    func setDocumentID(id: Int64, documentID: Int?) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "set document id") {
                var stmt: OpaquePointer?
                let sql = "UPDATE queue SET document_id = ? WHERE id = ? AND status = 'done'"
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
                    throw DatabaseError.prepareFailed
                }
                defer { sqlite3_finalize(stmt) }
                if let documentID { sqlite3_bind_int64(stmt, 1, Int64(documentID)) } else { sqlite3_bind_null(stmt, 1) }
                sqlite3_bind_int64(stmt, 2, id)
                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
                notifications.send()
            }
        }
    }

    func deleteItem(id: Int64) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "delete item") {
                let sql = "DELETE FROM queue WHERE id = ? AND user_excluded = 0"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, id)
                if sqlite3_step(stmt) != SQLITE_DONE {
                    Logger.error("QueueRepository: deleteItem SQLite step failed", log: .database)
                    throw DatabaseError.executionFailed
                }
                notifications.send()
            }
            notifications.reconcileCapacity(db: db)
        }
    }

    /// Removes a row for `path` only when it is `pending` or `failed` — i.e. only work that has
    /// not started and nothing the app is actively tracking. Used when FSEvents reports the file
    /// was removed: a `processing` upload in flight, a row `awaiting_confirmation` on the server's
    /// consume task, a `done`/`skipped` history row, or an excluded row must never be touched by this.
    func deletePendingOrFailed(path: String) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "delete pending or failed by path") {
                let sql = """
                DELETE FROM queue WHERE file_path = ? AND status IN ('pending', 'failed') AND user_excluded = 0
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, path, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                if sqlite3_step(stmt) != SQLITE_DONE {
                    Logger.error("QueueRepository: deletePendingOrFailed SQLite step failed", log: .database)
                    throw DatabaseError.executionFailed
                }
                if sqlite3_changes(db) > 0 {
                    notifications.send()
                }
            }
            notifications.reconcileCapacity(db: db)
        }
    }

    /// Directory variant of `deletePendingOrFailed(path:)`: same status restriction, matched by path prefix.
    func deletePendingOrFailed(underDirectory directory: String) throws {
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "delete pending or failed by directory") {
                let sql = """
                DELETE FROM queue WHERE substr(file_path, 1, length(?1)) = ?1 AND status IN ('pending', 'failed') \
                AND user_excluded = 0
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, prefix, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                if sqlite3_step(stmt) != SQLITE_DONE {
                    Logger.error("QueueRepository: deletePendingOrFailed(underDirectory:) step failed", log: .database)
                    throw DatabaseError.executionFailed
                }
                if sqlite3_changes(db) > 0 {
                    notifications.send()
                }
            }
            notifications.reconcileCapacity(db: db)
        }
    }

    /// See `SyncRepositoryProtocol.deleteNeverSent`. Matching is done in Swift, not SQL, which compares bytes.
    func deleteNeverSent(where matches: (String) -> Bool) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "delete never sent by path") {
                let ids = try neverSentIDs(db, where: matches)
                if ids.isEmpty { return }
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM queue WHERE id = ?", -1, &stmt, nil) != SQLITE_OK {
                    throw DatabaseError.prepareFailed
                }
                defer { sqlite3_finalize(stmt) }
                for id in ids {
                    sqlite3_reset(stmt)
                    sqlite3_bind_int64(stmt, 1, id)
                    if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
                }
                notifications.send()
            }
            notifications.reconcileCapacity(db: db)
        }
    }

    private func neverSentIDs(_ db: OpaquePointer?, where matches: (String) -> Bool) throws -> [Int64] {
        let sql = """
        SELECT id, file_path FROM queue WHERE status IN ('pending', 'failed')
            AND IFNULL(task_id, '') = '' AND upload_attempted = 0 AND user_excluded = 0
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
        defer { sqlite3_finalize(stmt) }
        var ids: [Int64] = []
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            if let path = sqlite3_column_text(stmt, 1), matches(String(cString: path)) {
                ids.append(sqlite3_column_int64(stmt, 0))
            }
            step = sqlite3_step(stmt)
        }
        if step != SQLITE_DONE { throw DatabaseError.executionFailed }
        return ids
    }

    /// See `SyncRepositoryProtocol.setTerminalFailure`: one atomic UPDATE that keeps the true retry count.
    func setTerminalFailure(id: Int64, error: String) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "set terminal failure") {
                let sql = """
                UPDATE queue
                SET status = 'failed', terminal = 1, hidden = 0, document_id = NULL, last_error = ?, next_retry_at = NULL, updated_at = ?
                WHERE id = ?
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }

                sqlite3_bind_text(stmt, 1, error, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 3, id)

                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
                notifications.send()
            }
        }
    }

    func retryItem(id: Int64) throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "retry item") {
                let sql = """
                UPDATE queue
                SET status = 'pending', terminal = 0, document_id = NULL, retries = 0, last_error = NULL,
                    next_retry_at = NULL, hidden = 0, skipped_reason = NULL, updated_at = ?,
                    upload_attempted = \(Self.keptEvidenceSQL)
                WHERE id = ? AND status IN ('failed', 'skipped') AND user_excluded = 0
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 2, id)
                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
                if sqlite3_changes(db) > 0 { notifications.send() }
            }
        }
    }

    func resetAllFailures() throws {
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "reset all failures") {
                let sql = """
                UPDATE queue
                SET status = 'pending', terminal = 0, document_id = NULL, retries = 0, last_error = NULL,
                    next_retry_at = NULL, updated_at = ?
                WHERE status IN ('failed', 'pending') AND user_excluded = 0
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }

                sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)

                if sqlite3_step(stmt) != SQLITE_DONE { throw DatabaseError.executionFailed }
                notifications.send()
            }
        }
    }
}
