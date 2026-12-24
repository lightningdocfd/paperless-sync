// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// Opening a pre-v10 file marks every failed row except auth failures `terminal`.
final class SchemaV10MigrationTests: XCTestCase {
    private struct SeedRow {
        let status: String
        let retries: Int
        let error: String?
        init(_ status: String, _ retries: Int, _ error: String?) {
            self.status = status
            self.retries = retries
            self.error = error
        }
    }

    private var path = ""

    override func setUpWithError() throws {
        path = FileManager.default.temporaryDirectory
            .appendingPathComponent("v10-\(UUID().uuidString).db").path
    }

    override func tearDownWithError() throws {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
    }

    /// Builds a v9-shaped file (no `terminal` column) holding the given `(status, retries, last_error)` rows.
    private func makeV9File(rows: [SeedRow]) throws {
        let fresh = DatabaseManager(path: path)
        try fresh.open()
        let freshRepo = CompositeSyncRepository(dbManager: fresh)
        for index in rows.indices { _ = try freshRepo.addFile("/tmp/f\(index).pdf", fileSize: 1) }
        fresh.close()

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        for (index, row) in rows.enumerated() {
            let sql = "UPDATE queue SET status = ?, retries = ?, last_error = ? WHERE file_path = '/tmp/f\(index).pdf'"
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
            sqlite3_bind_text(stmt, 1, row.status, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
            sqlite3_bind_int(stmt, 2, Int32(row.retries))
            if let error = row.error {
                sqlite3_bind_text(stmt, 3, error, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        XCTAssertEqual(sqlite3_exec(handle, "ALTER TABLE queue DROP COLUMN terminal", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "PRAGMA user_version = 9", nil, nil, nil), SQLITE_OK)
    }

    private func terminalFlags(_ db: DatabaseManager, count: Int) throws -> [Int] {
        try (0..<count).map { index in
            try db.sync { handle in
                var stmt: OpaquePointer?
                let sql = "SELECT terminal FROM queue WHERE file_path = '/tmp/f\(index).pdf'"
                sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
                defer { sqlite3_finalize(stmt) }
                return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : -1
            }
        }
    }

    func testRestoredV9FileIsMigratedOnOpen() throws {
        // One row per writer shape: max-retries, 4xx, stranded sweep, confirmation failure,
        // legacy failed with no message, auth failure, plus non-failed rows.
        try makeV9File(rows: [
            SeedRow("failed", 4, "Max retries exceeded: boom"),
            SeedRow("failed", 0, "HTTP 400: bad metadata"),
            SeedRow("failed", 0, "Max retries exceeded"),
            SeedRow("failed", 3, "Max retries exceeded: Upload not confirmed (timeout)"),
            SeedRow("failed", 3, nil),
            SeedRow("failed", 0, "Auth failed: HTTP 401"),
            SeedRow("pending", 1, "boom"),
            SeedRow("done", 0, nil)
        ])
        let db = DatabaseManager(path: path)
        try db.open()
        defer { db.close() }
        XCTAssertEqual(try terminalFlags(db, count: 8), [1, 1, 1, 1, 1, 0, 0, 0])
        XCTAssertGreaterThanOrEqual(DatabaseManager.currentSchemaVersion, 10)

        // Migrated terminal rows are never claimed whatever maxRetries is; the auth row and pending row are.
        let repo = CompositeSyncRepository(dbManager: db)
        let claimed = try repo.claimNextPendingBatch(debounce: 0, maxRetries: 50, limit: 50)
        XCTAssertEqual(Set(claimed.map(\.filePath)), ["/tmp/f5.pdf", "/tmp/f6.pdf"])
    }

    func testMigrationRunsOnlyOnce() throws {
        try makeV9File(rows: [SeedRow("failed", 0, "boom")])
        var db = DatabaseManager(path: path)
        try db.open()
        let repo = CompositeSyncRepository(dbManager: db)
        try repo.retryItem(id: try XCTUnwrap(try repo.getHistory(limit: 5).first).id)
        db.close()
        // A second open must not re-mark the user-retried row.
        db = DatabaseManager(path: path)
        try db.open()
        defer { db.close() }
        XCTAssertEqual(try terminalFlags(db, count: 1), [0])
    }
}
