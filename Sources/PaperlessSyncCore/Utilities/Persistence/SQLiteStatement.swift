// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared
import SQLite3

/// A lightweight RAII wrapper around a prepared SQLite statement.
///
/// Usage:
/// ```swift
/// let stmt = try SQLiteStatement(db: db, sql: "SELECT id FROM queue WHERE status = ?")
/// stmt.bind(1, text: "pending")
/// while stmt.step() { ... }
/// // finalize happens automatically in deinit
/// ```
final class SQLiteStatement {
    private let stmt: OpaquePointer

    /// Prepares `sql` against `db`. Throws `DatabaseError.prepareFailed` on failure.
    init(db: OpaquePointer?, sql: String) throws {
        var raw: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &raw, nil) == SQLITE_OK, let prepared = raw else {
            throw DatabaseError.prepareFailed
        }
        self.stmt = prepared
    }

    deinit {
        sqlite3_finalize(stmt)
    }

    // MARK: - Bind helpers

    func bind(_ index: Int32, text: String) {
        sqlite3_bind_text(stmt, index, text, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
    }

    // MARK: - Execution

    /// Steps the statement. Returns `true` while rows are available (`SQLITE_ROW`).
    /// Returns `false` on `SQLITE_DONE`. Throws `DatabaseError.executionFailed` on any other result.
    @discardableResult
    func step() throws -> Bool {
        let result = sqlite3_step(stmt)
        switch result {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseError.executionFailed
        }
    }

    // MARK: - Column readers

    // periphery:ignore - test hook: column reader used directly by SQLite-layer tests
    func columnInt(_ index: Int32) -> Int32 { sqlite3_column_int(stmt, index) }
}
