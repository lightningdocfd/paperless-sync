// SPDX-License-Identifier: GPL-3.0-only
//
//  StatsRepository+Retention.swift
//  Age- and count-based history retention. Split out of StatsRepository.swift to keep the main
//  class body within the type-body-length budget.
//

import Foundation
import PaperlessSyncShared
import SQLite3

extension StatsRepository {
    /// Rows that retention and Clear Dedup Hashes are allowed to delete.
    ///
    /// `done` and `skipped` are history — a record of work that has already finished. Everything
    /// else (`pending`, `processing`, `awaiting_confirmation`, `failed`, and any status this app
    /// does not recognise) is live work: deleting it by age would silently drop a queued upload, an
    /// upload whose consume task has not been polled yet, or a failure the user has not seen. Age
    /// is not evidence that live work is finished; an app that was closed for two months comes back
    /// to a queue whose rows are all "old".
    ///
    /// A file the user excluded is kept too: its row is the exclusion, and deleting it would let the
    /// next scan upload the file.
    static let prunableRows = "status IN ('done', 'skipped') AND user_excluded = 0"

    /// A `done` row still backs local hash dedup (`getDoneFilesLookup`), so pruning it while its
    /// file is still sitting in the watch folder throws that protection away: the very next scan
    /// re-uploads the file, once per retention window, forever. `skipped` rows carry no such
    /// concern — the file was never this row's own upload — so only `done` is checked against disk.
    private struct PruneCandidate {
        let id: Int64
        let status: String
        let filePath: String
        let updatedAt: Double
    }

    private func fetchPruneCandidates(
        db: OpaquePointer?, selectSQL: String, bind: (OpaquePointer?) -> Void
    ) throws -> [PruneCandidate] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)

        return try DatabaseManager.collectRows(stmt) { stmt in
            PruneCandidate(
                id: sqlite3_column_int64(stmt, 0),
                status: DatabaseManager.columnString(stmt, 1) ?? "",
                filePath: DatabaseManager.columnString(stmt, 2) ?? "",
                updatedAt: sqlite3_column_double(stmt, 3)
            )
        }
    }

    /// Candidates safe to prune: any non-`done` row, or a `done` row whose file is gone while its
    /// parent directory still exists (a missing parent means an unmounted volume, not a deletion).
    /// Runs outside the database queue so slow or stalled volumes never block it.
    private func safeToPrune(_ candidates: [PruneCandidate]) -> [PruneCandidate] {
        let fm = FileManager.default
        return candidates.filter { candidate in
            guard candidate.status == QueueStatus.done.rawValue else { return true }
            if fm.fileExists(atPath: candidate.filePath) { return false }
            let parent = (candidate.filePath as NSString).deletingLastPathComponent
            return fm.fileExists(atPath: parent)
        }
    }

    /// Deletes exactly the candidates that are safe to prune, inside one transaction, and logs how
    /// many were removed vs. kept because their file may still exist.
    private func deleteSafeToPruneCandidates(
        candidates: [PruneCandidate], logSuffix: String, beforeDelete: (() -> Void)?
    ) throws {
        let toDelete = safeToPrune(candidates)
        guard !toDelete.isEmpty else { return }
        beforeDelete?()

        // Each DELETE re-checks status and updated_at so a row the upsert touched since the fetch survives.
        var deleted = 0
        try dbManager.sync { db in
            try dbManager.withTransaction(name: "prune history") {
                let sql = "DELETE FROM queue WHERE id = ? AND \(Self.prunableRows) AND updated_at = ?"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed
                }
                defer { sqlite3_finalize(stmt) }
                for candidate in toDelete {
                    sqlite3_reset(stmt)
                    sqlite3_bind_int64(stmt, 1, candidate.id)
                    sqlite3_bind_double(stmt, 2, candidate.updatedAt)
                    guard sqlite3_step(stmt) == SQLITE_DONE else {
                        Logger.error("StatsRepository: prune delete failed", log: .database)
                        throw DatabaseError.executionFailed
                    }
                    deleted += Int(sqlite3_changes(db))
                }
            }
            if deleted > 0 { notifications?.reconcileCapacity(db: db) }
        }
        if deleted > 0 { notifyChanged() }
        let kept = candidates.count - deleted
        var message = "Retention pruned \(deleted) history row(s) \(logSuffix)"
        if kept > 0 {
            message += ", kept \(kept) done row(s) whose file may still exist"
        }
        Logger.info(message, log: .database)
    }

    /// Deletes finished history rows older than `days`.
    ///
    /// Live rows are never touched regardless of age — see `prunableRows`.
    func pruneHistory(olderThanDays days: Int) throws {
        try pruneHistory(olderThanDays: days, beforeDelete: nil)
    }

    /// `beforeDelete` is a test seam that runs after candidates are vetted and before the DELETE.
    func pruneHistory(olderThanDays days: Int, beforeDelete: (() -> Void)?) throws {
        let cutoff = Date().addingTimeInterval(Double(-days) * 86_400).timeIntervalSince1970
        let candidates = try dbManager.sync { db in
            try fetchPruneCandidates(
                db: db,
                selectSQL: "SELECT id, status, file_path, updated_at FROM queue "
                    + "WHERE \(Self.prunableRows) AND updated_at < ?",
                bind: { sqlite3_bind_double($0, 1, cutoff) }
            )
        }
        try deleteSafeToPruneCandidates(candidates: candidates, logSuffix: "older than \(days) day(s)", beforeDelete: beforeDelete)
    }

    /// Caps retained history at the `limit` most recently updated finished rows.
    ///
    /// The `LIMIT` subquery is itself restricted to prunable rows, so live rows neither occupy
    /// a retention slot nor get deleted for falling outside one.
    func pruneHistory(limit: Int) throws {
        try pruneHistory(limit: limit, beforeDelete: nil)
    }

    /// `beforeDelete` is a test seam that runs after candidates are vetted and before the DELETE.
    func pruneHistory(limit: Int, beforeDelete: (() -> Void)?) throws {
        let selectSQL = """
            SELECT id, status, file_path, updated_at FROM queue
            WHERE \(Self.prunableRows)
              AND id NOT IN (
                SELECT id FROM queue WHERE \(Self.prunableRows)
                ORDER BY updated_at DESC LIMIT ?
              )
            """
        let candidates = try dbManager.sync { db in
            try fetchPruneCandidates(
                db: db, selectSQL: selectSQL, bind: { sqlite3_bind_int64($0, 1, Int64(limit)) }
            )
        }
        try deleteSafeToPruneCandidates(candidates: candidates, logSuffix: "beyond the \(limit)-item cap", beforeDelete: beforeDelete)
    }
}

extension StatsRepository {
    /// Removes the terminal failures, or only `id`. An excluded failure, terminal or not, holds the exclusion, so it
    /// goes back to hidden `skipped` instead and leaves the failed count.
    static func removeTerminalFailures(_ db: OpaquePointer?, id: Int64? = nil) throws {
        let match = "status = 'failed' AND (?1 IS NULL OR id = ?1)"
        let statements = [
            """
            UPDATE queue SET status = 'skipped', terminal = 0, next_retry_at = NULL, hidden = 1
            WHERE \(match) AND user_excluded = 1
            """,
            "DELETE FROM queue WHERE \(match) AND terminal = 1 AND user_excluded = 0"
        ]
        for sql in statements {
            try stepOnce(db, sql) { if let id { sqlite3_bind_int64($0, 1, id) } }
        }
    }
}
