// SPDX-License-Identifier: GPL-3.0-only
//
//  QueueRepository+Exclusion.swift
//  Files the user excluded from uploads in History.
//
//  The exclusion is a flag on the file's own row, so it is keyed by path: it holds through edits, rescans and
//  restarts, and a renamed or moved file counts as a new one. The row is set to `skipped`, but an engine write
//  already under way can leave it `failed` or `pending`, so the claim and every statement that deletes or
//  re-queues queue rows leave a flagged row alone.

import Foundation
import PaperlessSyncShared
import SQLite3

extension QueueRepository {
    /// Only an upload that failed or was skipped, including one waiting for its next retry. The check runs in
    /// the UPDATE, so a row the engine claimed since the list was drawn is left to finish.
    ///
    /// The row leaves the main History list, which holds only the newest rows, so excluding many files makes room
    /// for the next ones. A later edit unhides it, still excluded, so new content is never ignored unseen.
    ///
    /// The error, hash and task id stay, so a file allowed again resumes where it left off instead of sending
    /// bytes the server may already hold.
    private static let excludeSQL = """
        UPDATE queue
        SET user_excluded = 1, hidden = 1, status = 'skipped', terminal = 0, next_retry_at = NULL, claimed_at = NULL
        WHERE id = ? AND user_excluded = 0
          AND (status IN ('failed', 'skipped') OR (status = 'pending' AND last_error IS NOT NULL))
        """

    /// Puts the file back in the queue as a fresh attempt, the same reset as `retryItem`. A flagged row is always
    /// `skipped`, unless an engine write that was already under way landed on it; then its outcome stands and only
    /// the flag is lifted.
    ///
    /// An empty file goes back to plain skipped, since the server rejects one; it queues once it has content.
    static let symlinkSkipReason = "Symbolic link; not uploaded"

    /// `upload_attempted` for a row going back to the queue. A rule, size or symlink skip says nothing about an earlier
    /// send, so its evidence stays and the server is asked by checksum before sending again. Any other skip (a rejected
    /// duplicate, or a type 1.0.3 refused before sending) drops it: a match must not count as this row's own upload and
    /// move or trash the original.
    static let keptEvidenceSQL = """
        CASE WHEN task_id IS NULL AND skipped_reason NOT LIKE '\(ExclusionReason.skippedPrefix)%' \
        AND skipped_reason NOT LIKE 'File size %' AND skipped_reason != '\(symlinkSkipReason)' \
        THEN 0 ELSE upload_attempted END
        """

    private static let allowSQL = """
        UPDATE queue
        SET user_excluded = 0,
            status = CASE WHEN status IN ('done', 'processing', 'awaiting_confirmation') OR skipped_reason = 'Empty file'
                THEN status ELSE 'pending' END,
            upload_attempted = \(keptEvidenceSQL),
            terminal = 0, retries = 0, last_error = NULL, next_retry_at = NULL, hidden = 0,
            skipped_reason = CASE WHEN skipped_reason = 'Empty file' THEN skipped_reason END,
            updated_at = ?2
        WHERE id = ?1 AND user_excluded = 1
        """

    func excludeFromUploads(ids: [Int64]) throws -> Int {
        let changed = try updateExclusion(Self.excludeSQL, ids: ids, bindsUpdatedAt: false)
        // Excluded rows take no queue space, so a full queue may have room again.
        if changed > 0 { try dbManager.sync { notifications.reconcileCapacity(db: $0) } }
        return changed
    }

    func allowUploads(ids: [Int64]) throws -> Int {
        try updateExclusion(Self.allowSQL, ids: ids, bindsUpdatedAt: true)
    }

    /// Runs `sql` once per id in one transaction, so a failure part way leaves every row as it was.
    private func updateExclusion(_ sql: String, ids: [Int64], bindsUpdatedAt: Bool) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        let changed = try dbManager.sync { db in
            try dbManager.withTransaction(name: "update upload exclusion") {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                let now = Date().timeIntervalSince1970
                var changed = 0
                for id in ids {
                    sqlite3_reset(stmt)
                    sqlite3_bind_int64(stmt, 1, id)
                    if bindsUpdatedAt { sqlite3_bind_double(stmt, 2, now) }
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw DatabaseError.executionFailed }
                    changed += Int(sqlite3_changes(db))
                }
                return changed
            }
        }
        if changed > 0 { notifications.send() }
        return changed
    }

    /// Has no limit and ignores `hidden`: a file excluded by mistake must always be findable.
    func getExcludedUploads() throws -> [QueueItem] {
        try dbManager.sync { db in
            let sql = """
            SELECT id, file_path, status, retries, last_error, next_retry_at, created_at, updated_at,
                   file_size, skipped_reason, file_hash, task_id, file_mtime, document_id, upload_attempted,
                   uploaded_device, uploaded_inode, user_excluded
            FROM queue WHERE user_excluded = 1 ORDER BY updated_at DESC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            return try DatabaseManager.collectRows(stmt) { dbManager.parseQueueItem($0) }
        }
    }
}
