// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

final class DatabaseManagerTests: XCTestCase {

    var db: DatabaseManager!
    var syncRepo: CompositeSyncRepository!
    var cacheRepo: CacheRepository!

    override func setUpWithError() throws {
        db = DatabaseManager(path: ":memory:")
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
        cacheRepo = CacheRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        db = nil
    }

    // MARK: - Basic CRUD

    func testAddFile() throws {
        let added = try syncRepo.addFile("/tmp/test.pdf")
        XCTAssertTrue(added, "Should return true for new file")

        let claimed = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        XCTAssertNotNil(claimed)
        XCTAssertEqual(claimed?.filePath, "/tmp/test.pdf")
        XCTAssertEqual(claimed?.status, .processing)
        XCTAssertEqual(claimed?.retries, 0)
    }

    func testAddFilesDuplicateProtection() throws {
        // 1. Add a file and mark it done
        _ = try syncRepo.addFile("/tmp/already-done.pdf", fileSize: 100)
        let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        let itemID = try XCTUnwrap(item).id
        try syncRepo.setStatus(id: itemID, status: .done)
        
        // 2. Batch add it again (same size, should be ignored)
        let files: [ScannedFile] = [
            ScannedFile(path: "/tmp/already-done.pdf", size: Int64(100), status: .pending, hash: nil)
        ]
        let added = try syncRepo.addFilesWithStatus(files)
        
        // 3. Verify it was NOT added/updated to pending
        XCTAssertEqual(added, 0)
        let count = try syncRepo.count(status: .pending)
        XCTAssertEqual(count, 0)
        
        let history = try syncRepo.getHistory()
        XCTAssertEqual(history.first?.status, .done)
    }

    func testBatchAddFiles() throws {
        let files: [ScannedFile] = [
            ScannedFile(path: "/tmp/1.pdf", size: Int64(100), status: .pending, hash: "h1"),
            ScannedFile(path: "/tmp/2.pdf", size: Int64(200), status: .skipped, hash: "h2"),
            ScannedFile(path: "/tmp/3.pdf", size: Int64(300), status: .pending, hash: nil)
        ]
        let addedCount = try syncRepo.addFilesWithStatus(files)
        XCTAssertEqual(addedCount, 3)
        
        XCTAssertEqual(try syncRepo.count(status: .pending), 2)
        XCTAssertEqual(try syncRepo.count(status: .skipped), 1)

        let history = try syncRepo.getHistory()
        XCTAssertTrue(history.contains(where: { $0.fileHash == "h1" }))
        XCTAssertTrue(history.contains(where: { $0.fileHash == "h2" }))
    }

    func testAddFileWithSize() throws {
        let added = try syncRepo.addFile("/tmp/big.pdf", fileSize: 15_000_000)
        XCTAssertTrue(added)

        let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        XCTAssertNotNil(item)
        XCTAssertEqual(item?.fileSize, 15_000_000)
    }

    func testAddDuplicateFileUpdatesTimestamp() throws {
        _ = try syncRepo.addFile("/tmp/duplicate.pdf")
        Thread.sleep(forTimeInterval: 1.1)
        let updated = try syncRepo.addFile("/tmp/duplicate.pdf")
        XCTAssertTrue(updated)

        let item = try syncRepo.getHistory(limit: 1).first
        XCTAssertNotNil(item)
        XCTAssertNotEqual(item?.createdAt, item?.updatedAt)
    }

    func testDeleteItem() throws {
        _ = try syncRepo.addFile("/tmp/delete-me.pdf")
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }

        try syncRepo.deleteItem(id: item.id)

        let pending = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        XCTAssertNil(pending, "Item should be deleted")
    }

    // MARK: - Debounce Logic

    func testDebounceLogic() throws {
        _ = try syncRepo.addFile("/tmp/debounce.pdf")

        // With 2s debounce, item should not be returned immediately
        var pending = try syncRepo.claimNextPendingBatch(debounce: 2.0, maxRetries: 3, limit: 1).first
        XCTAssertNil(pending, "Should be nil because of debounce interval")

        // With 0s debounce, should be fetchable
        pending = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        XCTAssertNotNil(pending, "Should be picked up with 0 debounce")
    }

    // MARK: - Status Transitions

    func testMarkDone() throws {
        _ = try syncRepo.addFile("/tmp/done.pdf")
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }

        try syncRepo.setStatus(id: item.id, status: .done)

        let pending = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        XCTAssertNil(pending, "Should have no pending items")

        let history = try syncRepo.getHistory()
        XCTAssertEqual(history.first?.status, .done)
    }

    func testSetStatusUpdatesUpdatedAt() throws {
        _ = try syncRepo.addFile("/tmp/stability.pdf")
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }

        let originalUpdatedAt = item.updatedAt
        Thread.sleep(forTimeInterval: 0.1)
        try syncRepo.setStatus(id: item.id, status: .done)

        let history = try syncRepo.getHistory(limit: 1)
        XCTAssertGreaterThan(history.first?.updatedAt ?? 0, originalUpdatedAt,
                             "setStatus should update updated_at")
    }

    func testMarkFailedWithError() throws {
        _ = try syncRepo.addFile("/tmp/fail.pdf")
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }

        try syncRepo.setStatus(id: item.id, status: .failed, error: "Network timeout")

        let history = try syncRepo.getHistory(limit: 1)
        XCTAssertEqual(history.first?.status, .failed)
        XCTAssertEqual(history.first?.lastError, "Network timeout")
    }

    func testIncrementRetry() throws {
        _ = try syncRepo.addFile("/tmp/retry.pdf")
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }

        let futureTime = Date().timeIntervalSince1970 + 9999
        try syncRepo.setStatus(id: item.id, status: .pending, error: "Temp error",
                         nextRetry: futureTime, incrementRetry: true)

        let pending = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        XCTAssertNil(pending, "Item with future next_retry_at should not be dequeued")

        let history = try syncRepo.getHistory(limit: 1)
        XCTAssertEqual(history.first?.retries, 1)
    }

    func testFailedItemRespectsNextRetryAt() throws {
        _ = try syncRepo.addFile("/tmp/backoff.pdf")
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }

        let futureTime = Date().timeIntervalSince1970 + 9999
        try syncRepo.setStatus(id: item.id, status: .failed, error: "Server error",
                         nextRetry: futureTime, incrementRetry: true)

        let pending = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        XCTAssertNil(pending, "Failed item with future next_retry_at should wait")
    }

    // MARK: - Skipped Items

    func testSetSkipped() throws {
        _ = try syncRepo.addFile("/tmp/big.pdf", fileSize: 500_000_000)
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }

        let originalUpdatedAt = item.updatedAt
        Thread.sleep(forTimeInterval: 0.1)
        try syncRepo.setSkipped(id: item.id, reason: "File too large")

        let history = try syncRepo.getHistory(limit: 1)
        XCTAssertEqual(history.first?.status, .skipped)
        XCTAssertEqual(history.first?.skippedReason, "File too large")
        XCTAssertGreaterThan(history.first?.updatedAt ?? 0, originalUpdatedAt)
    }

    // MARK: - Counts

    func testCount() throws {
        _ = try syncRepo.addFile("/tmp/a.pdf")
        _ = try syncRepo.addFile("/tmp/b.pdf")
        _ = try syncRepo.addFile("/tmp/c.pdf")

        let pendingCount = try syncRepo.count(status: .pending)
        XCTAssertEqual(pendingCount, 3)

        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item"); return
        }
        try syncRepo.setStatus(id: item.id, status: .done)

        let doneCount = try syncRepo.count(status: .done)
        XCTAssertEqual(doneCount, 1)

        let remainingPending = try syncRepo.count(status: .pending)
        XCTAssertEqual(remainingPending, 2)
    }

    // MARK: - Multiple open() calls

    func testDoubleOpenIsIdempotent() throws {
        try db.open()
        // No crash = pass
    }

    // MARK: - History

    func testHistoryOrder() throws {
        _ = try syncRepo.addFile("/tmp/first.pdf")
        Thread.sleep(forTimeInterval: 0.1)
        _ = try syncRepo.addFile("/tmp/second.pdf")
        Thread.sleep(forTimeInterval: 0.1)
        _ = try syncRepo.addFile("/tmp/third.pdf")

        let history = try syncRepo.getHistory()
        XCTAssertEqual(history.count, 3)
        XCTAssertEqual(history[0].filePath, "/tmp/third.pdf")
        XCTAssertEqual(history[2].filePath, "/tmp/first.pdf")
    }

    func testHistoryLimit() throws {
        for i in 0..<10 {
            _ = try syncRepo.addFile("/tmp/file\(i).pdf")
        }
        let history = try syncRepo.getHistory(limit: 3)
        XCTAssertEqual(history.count, 3)
    }

    // MARK: - Unicode

    func testUnicodeFilePath() throws {
        let path = "/tmp/日本語ファイル名.pdf"
        let added = try syncRepo.addFile(path)
        XCTAssertTrue(added)

        let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        XCTAssertEqual(item?.filePath, path)
    }

    func testPathWithSpaces() throws {
        let path = "/tmp/My Documents/Important File (2024).pdf"
        let added = try syncRepo.addFile(path)
        XCTAssertTrue(added)

        let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        XCTAssertEqual(item?.filePath, path)
    }

    // MARK: - Migrations

    func testMigrationsRun() throws {
        // In-memory DB already ran migrations during open().
        // Verify columns exist by adding a file with size and checking skipped_reason.
        _ = try syncRepo.addFile("/tmp/migrated.pdf", fileSize: 42)
        let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        XCTAssertNotNil(item)
        XCTAssertEqual(item?.fileSize, 42)
        XCTAssertNil(item?.skippedReason)
        XCTAssertNil(item?.fileHash, "New items should have nil hash")
    }

    // MARK: - Close

    func testCloseAndReopen() throws {
        _ = try syncRepo.addFile("/tmp/close.pdf")
        db.close()

        // After close, reopen should work
        try db.open()
        let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        // In-memory DB is gone after close, so item should be nil (new DB)
        XCTAssertNil(item)
    }

}
