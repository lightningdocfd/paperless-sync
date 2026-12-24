// SPDX-License-Identifier: GPL-3.0-only
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// A raw snapshot of one `queue` row's tracking columns, read directly via SQLite so tests can
/// assert on fields `QueueItem` doesn't expose (`hidden`) without tripping SwiftLint's
/// large-tuple rule.
private struct RawRow {
    let status: String
    let skippedReason: String?
    let taskID: String?
    let hidden: Int32
}

/// Covers the v9 `queue.hidden` column: "Clear History" hides rows instead of rewriting their
/// status, so local hash dedup and in-flight confirmation tracking survive being cleared.
final class HiddenHistoryTests: XCTestCase {

    private var db: DatabaseManager!
    private var syncRepo: CompositeSyncRepository!

    override func setUpWithError() throws {
        db = DatabaseManager(path: ":memory:")
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        db = nil
        syncRepo = nil
    }

    private func rawRow(id: Int64) throws -> RawRow {
        try db.sync { handle in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT status, skipped_reason, task_id, hidden FROM queue WHERE id = ?", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            return RawRow(
                status: String(cString: sqlite3_column_text(stmt, 0)),
                skippedReason: sqlite3_column_text(stmt, 1).map { String(cString: $0) },
                taskID: sqlite3_column_text(stmt, 2).map { String(cString: $0) },
                hidden: sqlite3_column_int(stmt, 3)
            )
        }
    }

    // MARK: - clearUploadHistory

    func testClearUploadHistoryHidesDoneRowButKeepsStatusAndHash() throws {
        _ = try syncRepo.addFile("/tmp/done.pdf")
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setStatus(id: item.id, status: .done)
        try syncRepo.setFileHash(id: item.id, hash: "hash-done")

        try syncRepo.clearUploadHistory()

        XCTAssertTrue(try syncRepo.fileHashExists("hash-done"), "Dedup proof must survive Clear History")
        XCTAssertTrue(
            try syncRepo.getHistory(limit: 50).allSatisfy { $0.id != item.id },
            "Cleared row must not appear in history"
        )

        // Underlying status is untouched — verify directly since QueueItem doesn't expose `hidden`.
        let rawStatus = try db.sync { handle -> String in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT status, hidden FROM queue WHERE id = ?", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, item.id)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            XCTAssertEqual(sqlite3_column_int(stmt, 1), 1, "Row must be hidden")
            return String(cString: sqlite3_column_text(stmt, 0))
        }
        XCTAssertEqual(rawStatus, "done", "Status must stay 'done', not be rewritten to 'skipped'")
    }

    func testClearUploadHistoryStillDeletesFailedRows() throws {
        _ = try syncRepo.addFile("/tmp/failed.pdf")
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setTerminalFailure(id: item.id, error: "boom")

        try syncRepo.clearUploadHistory()

        let count = try db.sync { handle -> Int in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM queue WHERE id = ?", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, item.id)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            return Int(sqlite3_column_int(stmt, 0))
        }
        XCTAssertEqual(count, 0, "Failed rows must still be deleted outright")
    }

    // MARK: - deleteUploads(ids:)

    func testDeleteUploadsByIdsLeavesAwaitingConfirmationUntouched() throws {
        _ = try syncRepo.addFile("/tmp/awaiting.pdf")
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try db.sync { handle in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "UPDATE queue SET status = 'awaiting_confirmation', task_id = ? WHERE id = ?", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, "task-123", -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
            sqlite3_bind_int64(stmt, 2, item.id)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }

        try syncRepo.deleteUploads(ids: [item.id])

        let row = try rawRow(id: item.id)
        XCTAssertEqual(row.status, "awaiting_confirmation", "Must not touch an in-flight confirmation row")
        XCTAssertEqual(row.taskID, "task-123", "task_id must be preserved so polling can continue")
        XCTAssertEqual(row.hidden, 0, "Must not hide a row that is still being tracked")
    }

    func testDeleteUploadsByIdsCancelsPendingRow() throws {
        _ = try syncRepo.addFile("/tmp/pending.pdf")
        let history = try syncRepo.getHistory(limit: 1)
        let item = try XCTUnwrap(history.first)
        XCTAssertEqual(item.status, .pending)

        try syncRepo.deleteUploads(ids: [item.id])

        let row = try rawRow(id: item.id)
        XCTAssertEqual(row.status, "skipped")
        XCTAssertEqual(row.skippedReason, "Cancelled")
        XCTAssertEqual(row.hidden, 1)
    }

    func testDeleteUploadsByStatusDoneHidesWithoutDeleting() throws {
        _ = try syncRepo.addFile("/tmp/done2.pdf")
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setStatus(id: item.id, status: .done)

        try syncRepo.deleteUploads(status: .done)

        let count = try db.sync { handle -> Int in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM queue WHERE id = ? AND status = 'done'", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, item.id)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            return Int(sqlite3_column_int(stmt, 0))
        }
        XCTAssertEqual(count, 1, "Row must still exist as 'done', just hidden")
        XCTAssertTrue(try syncRepo.getHistory(limit: 50).isEmpty)
    }

    func testDeleteUploadsByStatusProcessingIsNoOp() throws {
        _ = try syncRepo.addFile("/tmp/processing.pdf")
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        XCTAssertEqual(item.status, .processing)

        try syncRepo.deleteUploads(status: .processing)

        let history = try syncRepo.getHistory(limit: 50)
        XCTAssertTrue(history.contains(where: { $0.id == item.id }), "Processing row must remain visible and untouched")
    }

    // MARK: - v8 -> v9 migration

    func testOpeningV8DatabaseMigratesLegacyClearedRowsToHidden() throws {
        let tempPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("hidden-migration-\(UUID().uuidString).db").path

        // Build a raw v8 schema (no `hidden` column) with one legacy "cleared" row and one
        // ordinary done row, mirroring what a real pre-v9 install would have on disk.
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(tempPath, &raw), SQLITE_OK)
        let createSQL = """
        CREATE TABLE queue (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            file_path TEXT NOT NULL UNIQUE,
            status TEXT NOT NULL DEFAULT 'pending',
            retries INTEGER DEFAULT 0,
            last_error TEXT,
            next_retry_at REAL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            processed_at REAL,
            file_size INTEGER DEFAULT 0,
            skipped_reason TEXT,
            file_hash TEXT,
            claimed_at REAL,
            file_mtime REAL,
            task_id TEXT
        );
        INSERT INTO queue (file_path, status, created_at, updated_at, skipped_reason)
        VALUES ('/tmp/legacy-cleared.pdf', 'skipped', 0, 0, 'History Cleared');
        INSERT INTO queue (file_path, status, created_at, updated_at)
        VALUES ('/tmp/legacy-active.pdf', 'done', 0, 0);
        PRAGMA user_version = 8;
        """
        XCTAssertEqual(sqlite3_exec(raw, createSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)

        let migratedDB = DatabaseManager(path: tempPath)
        try migratedDB.open()
        defer {
            migratedDB.close()
            try? FileManager.default.removeItem(atPath: tempPath)
        }

        func hiddenFlag(for path: String, handle: OpaquePointer?) -> Int32 {
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT hidden FROM queue WHERE file_path = ?", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, path, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            return sqlite3_column_int(stmt, 0)
        }

        let version = try migratedDB.sync { handle -> Int in
            var versionStmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "PRAGMA user_version;", -1, &versionStmt, nil)
            defer { sqlite3_finalize(versionStmt) }
            XCTAssertEqual(sqlite3_step(versionStmt), SQLITE_ROW)
            return Int(sqlite3_column_int(versionStmt, 0))
        }
        let clearedHidden = try migratedDB.sync { hiddenFlag(for: "/tmp/legacy-cleared.pdf", handle: $0) }
        let activeHidden = try migratedDB.sync { hiddenFlag(for: "/tmp/legacy-active.pdf", handle: $0) }

        XCTAssertEqual(version, DatabaseManager.currentSchemaVersion)
        XCTAssertEqual(clearedHidden, 1, "Legacy 'History Cleared' row must be migrated to hidden = 1")
        XCTAssertEqual(activeHidden, 0, "An ordinary done row must not be hidden by the migration")
    }

    // MARK: - Re-queue must un-hide

    /// Item 3: a hidden `done` row must reappear in History once the underlying file changes and
    /// gets re-queued, via `addFilesWithStatus` (the FileScanner path).
    func testAddFilesWithStatusUnhidesRowOnContentChange() throws {
        let path = "/tmp/hidden-requeue.pdf"
        _ = try syncRepo.addFile(path, fileSize: 100)
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setStatus(id: item.id, status: .done)
        try syncRepo.clearUploadHistory()

        XCTAssertEqual(try rawRow(id: item.id).hidden, 1, "Row must start hidden after Clear History")
        XCTAssertTrue(try syncRepo.getHistory(limit: 50).isEmpty)

        let addedCount = try syncRepo.addFilesWithStatus(
            [ScannedFile(path: path, size: 200, status: .pending, hash: nil, mtime: nil)]
        )

        XCTAssertEqual(addedCount, 1)
        let row = try rawRow(id: item.id)
        XCTAssertEqual(row.status, "pending", "Row must be re-queued as pending")
        XCTAssertEqual(row.hidden, 0, "Row must be un-hidden so it reappears in History")
        XCTAssertTrue(
            try syncRepo.getHistory(limit: 50).contains { $0.id == item.id },
            "Re-queued row must reappear in History"
        )
    }

    /// The `upsertFileSQL` path (`addFile`) must un-hide on the same content-change condition.
    func testAddFileUnhidesRowOnContentChange() throws {
        let path = "/tmp/hidden-requeue-2.pdf"
        _ = try syncRepo.addFile(path, fileSize: 100)
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setStatus(id: item.id, status: .done)
        try syncRepo.clearUploadHistory()

        XCTAssertEqual(try rawRow(id: item.id).hidden, 1)

        let changed = try syncRepo.addFile(path, fileSize: 300)

        XCTAssertTrue(changed)
        let row = try rawRow(id: item.id)
        XCTAssertEqual(row.status, "pending")
        XCTAssertEqual(row.hidden, 0)
    }
}

// MARK: - Retention interplay

extension HiddenHistoryTests {
    private func setUpdatedAt(id: Int64, ageDays: Double) throws {
        try db.sync { handle in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "UPDATE queue SET updated_at = ? WHERE id = ?", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970 - ageDays * 86_400)
            sqlite3_bind_int64(stmt, 2, id)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }
    }

    /// Hiding is not activity: it must not bump `updated_at`, otherwise count-based retention
    /// (which keeps the N most recently updated finished rows) would keep the rows the user just
    /// hid and permanently delete the older ones that are still visible in History.
    func testHidingDoesNotOutrankVisibleHistoryUnderCountBasedRetention() throws {
        var ids: [Int64] = []
        for index in 0..<3 {
            _ = try syncRepo.addFile("/tmp/retention-\(index).pdf", fileSize: 10)
            let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
            try syncRepo.setStatus(id: item.id, status: .done)
            ids.append(item.id)
        }
        // ids[0] is the oldest, ids[2] the newest.
        for (index, id) in ids.enumerated() {
            try setUpdatedAt(id: id, ageDays: Double(3 - index))
        }

        try syncRepo.deleteUploads(ids: [ids[0]])
        XCTAssertEqual(try rawRow(id: ids[0]).hidden, 1)

        try syncRepo.pruneHistory(limit: 2)

        let remaining = try syncRepo.getHistory(limit: 50).map(\.id)
        XCTAssertTrue(remaining.contains(ids[1]), "Older visible row must survive the cap")
        XCTAssertTrue(remaining.contains(ids[2]), "Newest visible row must survive the cap")
        XCTAssertEqual(try syncRepo.count(status: .done), 2, "The hidden, oldest row is the one the cap evicts")
    }
}
