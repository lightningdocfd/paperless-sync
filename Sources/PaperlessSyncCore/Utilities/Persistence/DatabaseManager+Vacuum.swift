// SPDX-License-Identifier: GPL-3.0-only
//
//  DatabaseManager+Vacuum.swift
//  Conditional VACUUM and the single-integer PRAGMA reader it uses.
//  Extension on DatabaseManager (see DatabaseManager.swift for the type and its stored state).

import Foundation
import OSLog
import PaperlessSyncShared
import SQLite3

// MARK: - Vacuum

/// Extension rather than inline: keeps the main class body within the type-body-length budget.
extension DatabaseManager {
    /// Fraction of the file that must be free pages before a VACUUM is judged worth its cost.
    static let vacuumFreePageRatioThreshold = 0.20

    /// Below this many free pages the reclaimable space is trivial (a page is typically 4 KiB, so
    /// this is on the order of 2 MiB) and rewriting the whole file buys nothing.
    static let vacuumMinimumFreePages = 512

    /// VACUUMs only when the file has enough dead space to justify rewriting it.
    ///
    /// A full `VACUUM` copies the entire database, so calling it on every maintenance pass is pure
    /// I/O cost on a healthy file. This reads `PRAGMA freelist_count` / `PRAGMA page_count` and
    /// rewrites only when free pages are both numerous in absolute terms and a meaningful share of
    /// the file — the state a large retention prune actually leaves behind.
    ///
    /// Runs entirely on the private serial queue. It is synchronous and can take seconds on a large
    /// database, so callers must not invoke it from the main thread; see `LifecycleCoordinator`,
    /// which dispatches it to a detached utility task.
    ///
    /// - Returns: `true` if a VACUUM was actually performed.
    @discardableResult
    public func vacuumIfNeeded() -> Bool {
        queue.sync {
            guard db != nil else { return false }

            let freePages = integerPragma("freelist_count")
            let totalPages = integerPragma("page_count")
            guard let freePages, let totalPages, totalPages > 0 else { return false }

            let ratio = Double(freePages) / Double(totalPages)
            guard freePages >= Self.vacuumMinimumFreePages, ratio >= Self.vacuumFreePageRatioThreshold else {
                Logger.debug("Skipping VACUUM: \(freePages)/\(totalPages) free pages is below threshold", log: .database)
                return false
            }

            do {
                try execute(sql: "PRAGMA wal_checkpoint(TRUNCATE);", operation: "truncate WAL checkpoint")
                try execute(sql: "VACUUM;", operation: "vacuum database")
                Logger.info("VACUUM reclaimed \(freePages) free pages of \(totalPages)", log: .database)
                return true
            } catch {
                Logger.error("Failed to vacuum database: \(error.localizedDescription)", log: .database)
                return false
            }
        }
    }

    /// Reads a single-integer PRAGMA. Must be called on `queue`.
    func integerPragma(_ name: String) -> Int? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA \(name);", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }
}
