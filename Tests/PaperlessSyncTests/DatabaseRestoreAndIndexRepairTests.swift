@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
// SPDX-License-Identifier: GPL-3.0-only
import SQLite3
import XCTest

final class DatabaseRestoreAndIndexRepairTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dbfix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testRestoreClearsStaleCorruptResetFlag() throws {
        let manager = DatabaseManager(path: dir.appendingPathComponent("live.db").path)
        try manager.open()
        defer { manager.close() }
        let backup = dir.appendingPathComponent("backup.db")
        try manager.backupDatabase(to: backup)
        manager.status.withLock { $0.wasCorruptedAndReset = true }

        try manager.restoreDatabase(from: backup)

        XCTAssertFalse(manager.wasCorruptedAndReset, "a clean restore must not inherit an earlier reset flag")
        XCTAssertTrue(manager.isOpen)
    }

    func testCurrentVersionDatabaseRepairsIndexAndKeepsVersionOnReopen() throws {
        let path = dir.appendingPathComponent("v11.db").path
        let first = DatabaseManager(path: path)
        try first.open()
        try first.sync { db in
            _ = sqlite3_exec(db, "DROP INDEX idx_file_hash;", nil, nil, nil)
            _ = sqlite3_exec(db, "ALTER TABLE queue DROP COLUMN file_hash;", nil, nil, nil)
        }
        first.close()

        let second = DatabaseManager(path: path)
        try second.open()
        defer { second.close() }
        let hasIndex = try second.sync { db -> Bool in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE name = 'idx_file_hash'", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW
        }
        XCTAssertTrue(hasIndex, "the idempotent repair must still run on a current-version database")
        XCTAssertTrue(try second.getColumnNames(table: "queue").contains("file_hash"))
        XCTAssertEqual(try second.readSchemaVersion(), DatabaseManager.currentSchemaVersion)
    }

    func testFullQueueStillUpdatesExistingPathButRejectsNewOnes() throws {
        let manager = DatabaseManager(path: ":memory:")
        try manager.open()
        defer { manager.close() }
        let repo = CompositeSyncRepository(dbManager: manager)
        let limit = QueueRepository.maxQueueSize
        try manager.sync { db in
            let sql = """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(limit))
            INSERT INTO queue (file_path, status, created_at, updated_at, file_size, file_mtime)
            SELECT '/full/' || i, 'done', 1, 1, 10, 1 FROM n;
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }

        XCTAssertThrowsError(try repo.addFile("/new/path.pdf", fileSize: 1))
        XCTAssertThrowsError(
            try repo.addFilesWithStatus([ScannedFile(path: "/new/other.pdf", size: 1, status: .pending, hash: nil)])
        ) { error in
            guard case DatabaseError.queueFull(let refused, _) = error else { return XCTFail("got \(error)") }
            XCTAssertEqual(refused, 1)
        }

        XCTAssertTrue(try repo.addFile("/full/1", fileSize: 999), "an existing row must still be re-queued when full")
        XCTAssertEqual(try repo.count(status: .pending), 1)
        XCTAssertEqual(try repo.count(status: nil), limit)
    }
}
