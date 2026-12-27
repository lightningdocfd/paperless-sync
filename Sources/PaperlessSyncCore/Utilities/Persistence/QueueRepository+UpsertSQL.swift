// SPDX-License-Identifier: GPL-3.0-only
import Foundation

extension QueueRepository {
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
        return """
        INSERT INTO queue (file_path, created_at, updated_at, file_size, file_mtime, status, file_hash, skipped_reason)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(file_path) DO UPDATE SET
            updated_at = CASE WHEN \(changed) OR queue.status NOT IN ('done', 'skipped') THEN excluded.updated_at ELSE queue.updated_at END,
            status = CASE WHEN \(changed) AND queue.user_excluded = 0 THEN excluded.status ELSE queue.status END,
            file_size = CASE WHEN \(changed) THEN excluded.file_size ELSE queue.file_size END,
            file_mtime = CASE WHEN excluded.file_mtime != 0 THEN excluded.file_mtime ELSE queue.file_mtime END,
            file_hash = CASE WHEN \(changed) THEN excluded.file_hash ELSE queue.file_hash END,
            retries = CASE WHEN \(changed) THEN 0 ELSE queue.retries END,
            last_error = CASE WHEN \(changed) THEN NULL ELSE queue.last_error END,
            skipped_reason = CASE WHEN \(changed) THEN excluded.skipped_reason ELSE queue.skipped_reason END,
            next_retry_at = CASE WHEN \(changed) THEN NULL ELSE queue.next_retry_at END,
            task_id = CASE WHEN \(changed) THEN NULL ELSE queue.task_id END,
            upload_attempted = CASE WHEN \(changed) THEN 0 ELSE queue.upload_attempted END,
            uploaded_device = CASE WHEN \(changed) THEN NULL ELSE queue.uploaded_device END,
            uploaded_inode = CASE WHEN \(changed) THEN NULL ELSE queue.uploaded_inode END,
            document_id = CASE WHEN \(changed) THEN NULL ELSE queue.document_id END,
            terminal = CASE WHEN \(changed) THEN 0 ELSE queue.terminal END,
            hidden = CASE WHEN \(changed) THEN 0 ELSE queue.hidden END
        WHERE queue.status NOT IN ('processing', 'awaiting_confirmation')
          AND (queue.status NOT IN ('done', 'skipped') OR \(changed)
               OR (queue.file_mtime IS NULL AND excluded.file_mtime != 0))
        """
    }()
}
