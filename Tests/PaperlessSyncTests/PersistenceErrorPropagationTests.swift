// SPDX-License-Identifier: GPL-3.0-only
//
//  PersistenceErrorPropagationTests.swift
//  SQLite failures must surface as thrown errors, never as silent success or "not found".
//

import Combine
import SQLite3
import XCTest

@testable import PaperlessSyncCore

final class PersistenceErrorPropagationTests: XCTestCase {
    var db: DatabaseManager!
    var repo: CompositeSyncRepository!
    var cancellable: AnyCancellable?
    private let notificationCount = NotificationCounter()

    override func setUpWithError() throws {
        db = DatabaseManager(path: ":memory:")
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
        cancellable = repo.notifications.publisher.sink { [notificationCount] in notificationCount.increment() }
    }

    override func tearDownWithError() throws {
        cancellable = nil
        db.close()
        db = nil
    }

    private func exec(_ sql: String) throws {
        try db.sync { handle in
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, sql)
        }
    }

    private func status(of path: String) throws -> QueueStatus? {
        try repo.getHistory(limit: 50).first { $0.filePath == path }?.status
    }

    private func makeDone(_ path: String, hash: String? = nil) throws -> Int64 {
        _ = try repo.addFile(path, fileSize: 100)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        if let hash { try repo.setFileHash(id: item.id, hash: hash) }
        return item.id
    }

    // MARK: - H7

    func testFileHashExistsThrowsWhenQueryCannotPrepare() throws {
        try exec("DROP TABLE queue")
        XCTAssertThrowsError(try repo.fileHashExists("abc"))
    }

    // MARK: - H8 StatsRepository

    func testSetFileHashThrowsWhenQueryCannotPrepare() throws {
        let id = try makeDone("/tmp/h8-hash.pdf")
        try exec("DROP TABLE queue")
        XCTAssertThrowsError(try repo.setFileHash(id: id, hash: "abc"))
    }

    func testGetStatsThrowsWhenRollupCannotPrepare() throws {
        _ = try makeDone("/tmp/h8-stats.pdf")
        try exec("ALTER TABLE queue DROP COLUMN file_size")
        XCTAssertThrowsError(try repo.getStats())
    }

    func testClearUploadHistoryThrowsAndRollsBackWhenHideCannotPrepare() throws {
        _ = try makeDone("/tmp/h8-clear-done.pdf")
        _ = try repo.addFile("/tmp/h8-clear-failed.pdf", fileSize: 1)
        let failing = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setTerminalFailure(id: failing.id, error: "boom")
        try exec("ALTER TABLE queue DROP COLUMN hidden")

        XCTAssertThrowsError(try repo.clearUploadHistory())
        XCTAssertEqual(try repo.count(status: .failed), 1, "A thrown clear must roll back the failed-row delete")
    }

    func testDeleteUploadsByStatusThrowsWhenHideCannotPrepare() throws {
        _ = try makeDone("/tmp/h8-status-done.pdf")
        try exec("ALTER TABLE queue DROP COLUMN hidden")
        XCTAssertThrowsError(try repo.deleteUploads(status: .done))
    }

    func testDeleteUploadsByStatusThrowsWhenCancelCannotPrepare() throws {
        _ = try repo.addFile("/tmp/h8-status-pending.pdf", fileSize: 1)
        try exec("ALTER TABLE queue DROP COLUMN hidden")
        XCTAssertThrowsError(try repo.deleteUploads(status: .pending))
    }

    func testDeleteUploadsByIDsThrowsWhenStatusLookupCannotPrepare() throws {
        let id = try makeDone("/tmp/h8-ids.pdf")
        try exec("DROP TABLE queue")
        XCTAssertThrowsError(try repo.deleteUploads(ids: [id]))
    }

    // MARK: - H8 QueueRepository+Confirmation

    func testRetryItemThrowsRollsBackAndStaysSilentWhenUpdateFails() throws {
        _ = try repo.addFile("/tmp/h8-retry.pdf", fileSize: 1)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setTerminalFailure(id: item.id, error: "boom")
        try exec("CREATE TRIGGER block_update BEFORE UPDATE ON queue BEGIN SELECT RAISE(ABORT, 'blocked'); END")
        notificationCount.reset()

        XCTAssertThrowsError(try repo.retryItem(id: item.id))
        XCTAssertEqual(notificationCount.value, 0, "A failed retry must not notify")
        XCTAssertEqual(try status(of: "/tmp/h8-retry.pdf"), .failed)
    }

    func testRetryItemThrowsWhenQueryCannotPrepare() throws {
        try exec("ALTER TABLE queue DROP COLUMN terminal")
        XCTAssertThrowsError(try repo.retryItem(id: 1))
    }

    func testDeleteItemThrowsAndStaysSilentWhenDeleteFails() throws {
        _ = try repo.addFile("/tmp/h8-delete.pdf", fileSize: 1)
        let id = try XCTUnwrap(try repo.getHistory(limit: 1).first).id
        try exec("CREATE TRIGGER block_delete BEFORE DELETE ON queue BEGIN SELECT RAISE(ABORT, 'blocked'); END")
        notificationCount.reset()

        XCTAssertThrowsError(try repo.deleteItem(id: id))
        XCTAssertEqual(notificationCount.value, 0)
        XCTAssertEqual(try repo.count(status: .pending), 1)
    }

    func testDeletePendingOrFailedThrowsWhenDeleteFails() throws {
        _ = try repo.addFile("/tmp/h8-delete-path.pdf", fileSize: 1)
        try exec("CREATE TRIGGER block_delete BEFORE DELETE ON queue BEGIN SELECT RAISE(ABORT, 'blocked'); END")
        notificationCount.reset()

        XCTAssertThrowsError(try repo.deletePendingOrFailed(path: "/tmp/h8-delete-path.pdf"))
        XCTAssertEqual(notificationCount.value, 0)
        XCTAssertEqual(try repo.count(status: .pending), 1)
    }

    // MARK: - H9

    func testSchemaVersionReadFailureThrowsInsteadOfReportingZero() throws {
        db.queue.sync { db.closeHandle() }
        XCTAssertThrowsError(try db.queue.sync { try db.readSchemaVersion() })
        XCTAssertThrowsError(try db.queue.sync { try db.refuseIfSchemaVersionIsNewerThanSupported() })
        XCTAssertThrowsError(try db.queue.sync { try db.runMigrations() })
        XCTAssertThrowsError(try db.queue.sync { try db.getColumnNames(table: "queue") })
    }

    func testSchemaVersionReadsRealVersion() throws {
        XCTAssertEqual(try db.queue.sync { try db.readSchemaVersion() }, DatabaseManager.currentSchemaVersion)
    }

    // MARK: - H10

    func testAddFileOnUnchangedDoneRowIsANoOp() throws {
        let path = NSTemporaryDirectory() + "h10-\(UUID().uuidString).pdf"
        try Data(repeating: 1, count: 100).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try repo.addFile(path, fileSize: 100)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        let before = try XCTUnwrap(try repo.getHistory(limit: 1).first).updatedAt
        Thread.sleep(forTimeInterval: 0.05)
        notificationCount.reset()

        let changed = try repo.addFile(path, fileSize: 100)

        XCTAssertFalse(changed)
        XCTAssertEqual(notificationCount.value, 0)
        XCTAssertEqual(try XCTUnwrap(try repo.getHistory(limit: 1).first).updatedAt, before)
        XCTAssertEqual(try status(of: path), .done)
    }

    func testAddFileOnChangedDoneRowStillRequeues() throws {
        let path = NSTemporaryDirectory() + "h10c-\(UUID().uuidString).pdf"
        try Data(repeating: 1, count: 100).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try repo.addFile(path, fileSize: 100)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)

        XCTAssertTrue(try repo.addFile(path, fileSize: 200))
        XCTAssertEqual(try status(of: path), .pending)
    }

    func testAddFileBackfillsNullMtimeOnceWithoutRequeueing() throws {
        let path = NSTemporaryDirectory() + "h10n-\(UUID().uuidString).pdf"
        try Data(repeating: 1, count: 100).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try repo.addFile(path, fileSize: 100)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        try exec("UPDATE queue SET file_mtime = NULL")

        XCTAssertFalse(try repo.addFile(path, fileSize: 100), "a pure mtime backfill queues no new work")
        XCTAssertEqual(try status(of: path), .done)
        var nullMtimeRows = -1
        try db.sync { handle in
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM queue WHERE file_mtime IS NULL", -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW { nullMtimeRows = Int(sqlite3_column_int(stmt, 0)) }
        }
        XCTAssertEqual(nullMtimeRows, 0, "the legacy NULL mtime is still backfilled")
        XCTAssertFalse(try repo.addFile(path, fileSize: 100), "once backfilled, an unchanged row is a no-op")
    }
}

private final class NotificationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
    func reset() { lock.withLock { count = 0 } }
}
