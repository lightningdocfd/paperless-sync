// SPDX-License-Identifier: GPL-3.0-only
import Foundation

extension QueueRepository {
    /// True for a row that a rule skipped and that a scan or event now submits: only files the current rules
    /// allow are submitted, so the rule no longer applies. `upload_attempted` and the stored hash are kept, so
    /// when there is a hash the server is asked before a file that was sent once is sent again. The conditions
    /// mirror `ExclusionReason.isReopened(skippedReason:)`.
    static let reopensRuleSkip = """
        (queue.status = 'skipped' AND excluded.status != 'skipped' AND queue.user_excluded = 0 \
        AND (queue.skipped_reason LIKE '\(ExclusionReason.skippedPrefix)%' \
        OR queue.skipped_reason LIKE '\(ExclusionReason.oldUnsupportedPrefix)%' \
        OR queue.skipped_reason = '\(symlinkSkipReason)'))
        """

    /// 1.0.3 marked the attempt before refusing a type, so these rows never reached the server.
    static let skippedByOldType = "queue.skipped_reason LIKE '\(ExclusionReason.oldUnsupportedPrefix)%'"

    /// The upsert `addFile` runs. A file the user excluded keeps its status through any edit and rule change.
    ///
    /// Built once as a static rather than rebuilt per call: the `changed` predicate is
    /// interpolated into eight `CASE` arms, and keeping them in one place is what stops an arm
    /// from being updated without the others when the change-detection rule changes.
    static let upsertFileSQL: String = {
        // Re-queue when file size OR mtime changes so same-size content replacements are detected.
        //
        // A NULL stored `file_mtime` is not "changed" on its own: legacy rows keep a NULL forever and
        // would re-upload on every touch. `file_mtime` is refreshed outside this predicate, so a legacy
        // NULL backfills silently on first touch.
        let changed = """
        (queue.file_size != excluded.file_size \
        OR (queue.file_mtime IS NOT NULL AND excluded.file_mtime != 0 AND queue.file_mtime != excluded.file_mtime))
        """
        let requeued = "(\(changed) OR \(reopensRuleSkip))"
        let unsent = "(\(changed) OR (\(reopensRuleSkip) AND \(skippedByOldType)))"
        return """
        INSERT INTO queue (file_path, created_at, updated_at, file_size, file_mtime, status, skipped_reason)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(file_path) DO UPDATE SET
            updated_at = CASE WHEN \(requeued) OR queue.status NOT IN ('done', 'skipped')
                THEN excluded.updated_at ELSE queue.updated_at END,
            status = CASE WHEN \(requeued) AND queue.user_excluded = 0 THEN excluded.status ELSE queue.status END,
            file_size = CASE WHEN \(changed) THEN excluded.file_size ELSE queue.file_size END,
            file_mtime = CASE WHEN excluded.file_mtime != 0 THEN excluded.file_mtime ELSE queue.file_mtime END,
            file_hash = CASE WHEN \(changed) THEN NULL ELSE queue.file_hash END,
            retries = CASE WHEN \(requeued) THEN 0 ELSE queue.retries END,
            last_error = CASE WHEN \(requeued) THEN NULL ELSE queue.last_error END,
            skipped_reason = CASE WHEN \(requeued) THEN excluded.skipped_reason ELSE queue.skipped_reason END,
            next_retry_at = CASE WHEN \(requeued) THEN NULL ELSE queue.next_retry_at END,
            task_id = CASE WHEN \(changed) THEN NULL ELSE queue.task_id END,
            upload_attempted = CASE WHEN \(unsent) THEN 0 ELSE queue.upload_attempted END,
            uploaded_device = CASE WHEN \(changed) THEN NULL ELSE queue.uploaded_device END,
            uploaded_inode = CASE WHEN \(changed) THEN NULL ELSE queue.uploaded_inode END,
            document_id = CASE WHEN \(changed) THEN NULL ELSE queue.document_id END,
            terminal = CASE WHEN \(requeued) THEN 0 ELSE queue.terminal END,
            hidden = CASE WHEN \(requeued) THEN 0 ELSE queue.hidden END
        WHERE queue.status NOT IN ('processing', 'awaiting_confirmation')
          AND (queue.status NOT IN ('done', 'skipped') OR \(requeued)
               OR (queue.file_mtime IS NULL AND excluded.file_mtime != 0))
        """
    }()

    /// The upsert `addFilesWithStatus` runs, built once as a static (see `upsertFileSQL`).
    ///
    /// `changed` does not treat a NULL stored `file_mtime` as changed: legacy rows keep a NULL
    /// forever and would re-upload on every touch. `file_mtime` is refreshed unconditionally, so a
    /// legacy NULL backfills on first touch.
    ///
    /// `skipped_reason` takes `excluded.skipped_reason` whenever `changed` is true, so a fresh reason
    /// (e.g. "Empty file") is recorded when a file shrinks back to zero bytes.
    ///
    /// A file the user excluded keeps its status through any edit, as in `upsertFileSQL`.
    static let addFilesWithStatusSQL: String = {
        let changed = """
        (queue.file_size != excluded.file_size \
        OR (queue.file_mtime IS NOT NULL AND excluded.file_mtime IS NOT NULL AND excluded.file_mtime != 0 \
        AND queue.file_mtime != excluded.file_mtime))
        """
        let requeued = "(\(changed) OR \(reopensRuleSkip))"
        let unsent = "(\(changed) OR (\(reopensRuleSkip) AND \(skippedByOldType)))"
        return """
        INSERT INTO queue (file_path, created_at, updated_at, file_size, file_mtime, status, file_hash, skipped_reason)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(file_path) DO UPDATE SET
            updated_at = CASE WHEN \(requeued) OR queue.status NOT IN ('done', 'skipped')
                THEN excluded.updated_at ELSE queue.updated_at END,
            status = CASE WHEN \(requeued) AND queue.user_excluded = 0 THEN excluded.status ELSE queue.status END,
            file_size = CASE WHEN \(changed) THEN excluded.file_size ELSE queue.file_size END,
            file_mtime = CASE WHEN excluded.file_mtime != 0 THEN excluded.file_mtime ELSE queue.file_mtime END,
            file_hash = CASE WHEN \(changed) THEN excluded.file_hash ELSE queue.file_hash END,
            retries = CASE WHEN \(requeued) THEN 0 ELSE queue.retries END,
            last_error = CASE WHEN \(requeued) THEN NULL ELSE queue.last_error END,
            skipped_reason = CASE WHEN \(requeued) THEN excluded.skipped_reason ELSE queue.skipped_reason END,
            next_retry_at = CASE WHEN \(requeued) THEN NULL ELSE queue.next_retry_at END,
            task_id = CASE WHEN \(changed) THEN NULL ELSE queue.task_id END,
            upload_attempted = CASE WHEN \(unsent) THEN 0 ELSE queue.upload_attempted END,
            uploaded_device = CASE WHEN \(changed) THEN NULL ELSE queue.uploaded_device END,
            uploaded_inode = CASE WHEN \(changed) THEN NULL ELSE queue.uploaded_inode END,
            document_id = CASE WHEN \(changed) THEN NULL ELSE queue.document_id END,
            terminal = CASE WHEN \(requeued) THEN 0 ELSE queue.terminal END,
            hidden = CASE WHEN \(requeued) THEN 0 ELSE queue.hidden END
        WHERE queue.status NOT IN ('processing', 'awaiting_confirmation')
          AND (queue.status NOT IN ('done', 'skipped') OR \(requeued)
               OR (queue.file_mtime IS NULL AND excluded.file_mtime != 0))
        """
    }()
}
