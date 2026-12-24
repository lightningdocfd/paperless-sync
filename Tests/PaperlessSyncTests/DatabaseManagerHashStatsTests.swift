// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

// Split out of DatabaseManagerTests.swift: hash storage, batch queries, and stats.
extension DatabaseManagerTests {
    // MARK: - Phase 7: File Hash

    func testSetFileHash() throws {
        _ = try syncRepo.addFile("/tmp/hashed.pdf")
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }

        try syncRepo.setFileHash(id: item.id, hash: "abc123def456")

        let history = try syncRepo.getHistory(limit: 1)
        XCTAssertEqual(history.first?.fileHash, "abc123def456")
    }

    func testFileHashExistsReturnsTrue() throws {
        _ = try syncRepo.addFile("/tmp/original.pdf")
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }

        try syncRepo.setStatus(id: item.id, status: .done)
        try syncRepo.setFileHash(id: item.id, hash: "sha256_test_hash")

        let exists = try syncRepo.fileHashExists("sha256_test_hash")
        XCTAssertTrue(exists, "Hash should exist for done item")
    }

    func testFileHashExistsReturnsFalseForPending() throws {
        _ = try syncRepo.addFile("/tmp/pending-hash.pdf")
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }

        try syncRepo.setFileHash(id: item.id, hash: "pending_hash_value")

        let exists = try syncRepo.fileHashExists("pending_hash_value")
        XCTAssertFalse(exists, "Hash check should only match done items")
    }

    func testFileHashExistsReturnsFalseForUnknown() throws {
        let exists = try syncRepo.fileHashExists("nonexistent_hash")
        XCTAssertFalse(exists, "Unknown hash should not exist")
    }

    // MARK: - Phase 7: Batch Query

    func testGetNextPendingBatch() throws {
        _ = try syncRepo.addFile("/tmp/batch1.pdf")
        _ = try syncRepo.addFile("/tmp/batch2.pdf")
        _ = try syncRepo.addFile("/tmp/batch3.pdf")
        _ = try syncRepo.addFile("/tmp/batch4.pdf")
        _ = try syncRepo.addFile("/tmp/batch5.pdf")

        let batch = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 3)
        XCTAssertEqual(batch.count, 3, "Should return exactly 3 items")
    }

    func testGetNextPendingBatchReturnsLessThanLimit() throws {
        _ = try syncRepo.addFile("/tmp/only1.pdf")
        _ = try syncRepo.addFile("/tmp/only2.pdf")

        let batch = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 5)
        XCTAssertEqual(batch.count, 2, "Should return only available items")
    }

    func testGetNextPendingBatchReturnsEmptyWhenNone() throws {
        let batch = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 5)
        XCTAssertEqual(batch.count, 0, "Should return empty when no items")
    }

    func testGetNextPendingBatchSkipsDoneItems() throws {
        _ = try syncRepo.addFile("/tmp/done-batch.pdf")
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("No item found"); return
        }
        try syncRepo.setStatus(id: item.id, status: .done)

        _ = try syncRepo.addFile("/tmp/pending-batch.pdf")

        let batch = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 10)
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(batch.first?.filePath, "/tmp/pending-batch.pdf")
    }

    // MARK: - Phase 7: Stats

    func testGetStatsEmpty() throws {
        let stats = try syncRepo.getStats()
        XCTAssertEqual(stats.totalUploaded, 0)
        XCTAssertEqual(stats.totalFailed, 0)
        XCTAssertEqual(stats.totalSkipped, 0)
        XCTAssertEqual(stats.totalPending, 0)
        XCTAssertEqual(stats.totalBytes, 0)
        XCTAssertEqual(stats.retryBacklog, 0)
        XCTAssertNil(stats.oldestPendingAgeSeconds)
        XCTAssertNil(stats.lastSuccessfulUploadAt)
        XCTAssertNil(stats.successRate, "no finished attempts yet - UI should show a dash, not 0%")
    }

    func testGetStatsWithMixedStatuses() throws {
        // Add items with various statuses
        _ = try syncRepo.addFile("/tmp/s1.pdf", fileSize: 1000)
        _ = try syncRepo.addFile("/tmp/s2.pdf", fileSize: 2000)
        _ = try syncRepo.addFile("/tmp/s3.pdf", fileSize: 3000)
        _ = try syncRepo.addFile("/tmp/s4.pdf", fileSize: 4000)

        // Get all 4 items by history (avoids getNextPending re-fetching failed items)
        let all = try syncRepo.getHistory(limit: 10)
        XCTAssertEqual(all.count, 4)

        // History is newest-first, so reverse to get insertion order
        let sorted = all.sorted { $0.createdAt < $1.createdAt }

        try syncRepo.setStatus(id: sorted[0].id, status: .done)
        try syncRepo.setStatus(id: sorted[1].id, status: .failed, error: "err")
        try syncRepo.setSkipped(id: sorted[2].id, reason: "too big")
        // sorted[3] stays pending

        let stats = try syncRepo.getStats()
        XCTAssertEqual(stats.totalUploaded, 1)
        XCTAssertEqual(stats.totalFailed, 1)
        XCTAssertEqual(stats.totalSkipped, 1)
        XCTAssertEqual(stats.totalPending, 1)
        XCTAssertEqual(stats.totalBytes, 1000) // Only done items count
        XCTAssertNotNil(stats.lastSuccessfulUploadAt)
    }

    func testGetStatsSuccessRate() throws {
        _ = try syncRepo.addFile("/tmp/rate1.pdf")
        _ = try syncRepo.addFile("/tmp/rate2.pdf")
        _ = try syncRepo.addFile("/tmp/rate3.pdf")
        _ = try syncRepo.addFile("/tmp/rate4.pdf")

        // Mark 3 as done, 1 as failed
        for _ in 0..<3 {
            guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
                XCTFail("Expected pending item for done batch")
                return
            }
            try syncRepo.setStatus(id: item.id, status: .done)
        }
        guard let failItem = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("Expected fourth pending item for failure")
            return
        }
        try syncRepo.setStatus(id: failItem.id, status: .failed, error: "err")

        let stats = try syncRepo.getStats()
        let rate = try XCTUnwrap(stats.successRate)
        XCTAssertEqual(rate, 75.0, accuracy: 0.1)
    }

    func testGetStatsSuccessRateExcludesSkippedAndPending() throws {
        // 2 done, 1 skipped, 1 pending: the skipped/pending rows are not failures and must not
        // drag the rate down from 100%.
        _ = try syncRepo.addFile("/tmp/excl1.pdf")
        _ = try syncRepo.addFile("/tmp/excl2.pdf")
        _ = try syncRepo.addFile("/tmp/excl3.pdf")
        _ = try syncRepo.addFile("/tmp/excl4.pdf")

        for _ in 0..<2 {
            guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
                XCTFail("Expected pending item for done batch")
                return
            }
            try syncRepo.setStatus(id: item.id, status: .done)
        }
        guard let skipItem = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {
            XCTFail("Expected pending item to skip")
            return
        }
        try syncRepo.setSkipped(id: skipItem.id, reason: "too big")
        // Fourth file stays pending.

        let stats = try syncRepo.getStats()
        XCTAssertEqual(stats.totalUploaded, 2)
        XCTAssertEqual(stats.totalSkipped, 1)
        XCTAssertEqual(stats.totalPending, 1)
        let rate = try XCTUnwrap(stats.successRate)
        XCTAssertEqual(rate, 100.0, accuracy: 0.1)
    }

    func testGetStatsIncludesRetryBacklogAndPendingAge() throws {
        _ = try syncRepo.addFile("/tmp/backlog1.pdf")
        _ = try syncRepo.addFile("/tmp/backlog2.pdf")

        guard let first = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first else {

            XCTFail("Expected pending item to check retry backlog")

            return

        }
        try syncRepo.setStatus(
            id: first.id, status: .failed, error: "err",
            nextRetry: Date().timeIntervalSince1970 + 60, incrementRetry: true)

        let stats = try syncRepo.getStats()
        XCTAssertEqual(stats.retryBacklog, 1)
        XCTAssertNotNil(stats.oldestPendingAgeSeconds)
    }

    func testGetDailyUploadsEmpty() throws {
        let daily = try syncRepo.getDailyUploads(days: 7)
        XCTAssertEqual(daily.count, 0)
    }
}
