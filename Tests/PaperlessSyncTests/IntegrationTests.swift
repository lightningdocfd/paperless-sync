// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Lock-guarded tally shared by the concurrent write test.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Lock-guarded accumulator for the ids claimed by concurrent callers.
private final class ClaimedIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [Int64] = []

    func append(_ id: Int64) {
        lock.lock()
        ids.append(id)
        lock.unlock()
    }

    var values: [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }
}

final class IntegrationTests: XCTestCase {
    var db: DatabaseManager!
    var syncRepo: CompositeSyncRepository!

    override func setUpWithError() throws {
        // Use in-memory DB for isolation
        db = DatabaseManager(path: ":memory:")
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        db = nil
    }

    // MARK: - Concurrency & Load

    func testConcurrentFileAddition() throws {
        let count = 100
        let repo = try XCTUnwrap(syncRepo)
        let successes = Counter()

        // `concurrentPerform` blocks until every iteration has returned, so the
        // successful-write count is complete by the time it comes back.
        DispatchQueue.concurrentPerform(iterations: count) { i in
            do {
                _ = try repo.addFile("/path/to/file_\(i).pdf", fileSize: 1024)
                successes.increment()
            } catch {
                XCTFail("Failed to add file \(i): \(error)")
            }
        }

        XCTAssertEqual(successes.value, count, "Every concurrent write should have succeeded")

        // Verify count
        let pending = try syncRepo.getStats().totalPending
        XCTAssertEqual(pending, count, "Should have \(count) pending items")
    }

    // MARK: - Deduplication & Status

    func testDeduplicationAndStatusProtection() throws {
        let path = "/path/to/duplicate.pdf"
        
        // 1. Add file (Pending)
        _ = try syncRepo.addFile(path)
        let items = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.status, .processing)

        // 2. Mark as Done
        let id = try XCTUnwrap(items.first).id
        try syncRepo.setStatus(id: id, status: .done)

        // 3. Try add again (Should NOT change status to pending)
        _ = try syncRepo.addFile(path)
        
        // Verify it is NOT pending
        let pendingCount = try syncRepo.getStats().totalPending
        XCTAssertEqual(pendingCount, 0, "Done file should not be re-queued as pending")
        
        // Verify direct fetch
        // (We assume claimNextPendingBatch filters correct, but let's check queue table via raw query or re-fetching)
        // Since we can't easily query raw, we rely on pendingCount.
    }

    func testProcessingStatusProtection() throws {
        let path = "/path/to/processing.pdf"
        _ = try syncRepo.addFile(path)
        let items = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        let id = try XCTUnwrap(items.first).id
        
        // Mark as processing
        try syncRepo.setStatus(id: id, status: .processing)
        
        // Try add again (simulate FSEvents update)
        _ = try syncRepo.addFile(path)
        
        // Should STILL be processing (not pending)
        // claimNextPendingBatch should NOT return it
        let nextBatch = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        XCTAssertTrue(nextBatch.isEmpty, "Processing item should not be fetched as pending")
        
        // If we reset it to failed, it becomes eligible (if retries left)
        try syncRepo.setStatus(id: id, status: .failed, error: "test")
        let retryBatch = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        XCTAssertFalse(retryBatch.isEmpty, "Failed item should be retried")
    }

    // MARK: - Auto-Cleanup

    // MARK: - Atomic Claim Concurrency

    /// Two concurrent claim calls must not return the same item. Each pending row
    /// is claimed by exactly one caller when the DB serialises the UPDATE+SELECT.
    func testAtomicClaimPreventsDoubleProcessing() throws {
        let path = "/path/atomic_claim_test.pdf"
        _ = try syncRepo.addFile(path)

        let iterations = 20
        let repo = try XCTUnwrap(syncRepo)
        let claimedIDs = ClaimedIDs()

        DispatchQueue.concurrentPerform(iterations: iterations) { _ in
            guard let items = try? repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1),
                  let item = items.first else { return }
            claimedIDs.append(item.id)
        }

        // Only one caller should have successfully claimed the single pending item.
        XCTAssertEqual(claimedIDs.values.count, 1,
                       "Exactly one concurrent claim should succeed for a single pending item")
    }

    // MARK: - mtime Change Detection

    /// Completing a file and re-queuing it with the same size but a newer mtime
    /// must reset it to pending so the changed content is re-uploaded.
    func testMtimeChangeRequeuesCompletedFile() throws {
        let path = "/tmp/watcher_mtime_test_\(UUID().uuidString).pdf"
        FileManager.default.createFile(atPath: path, contents: Data("v1".utf8))
        defer { try? FileManager.default.removeItem(atPath: path) }

        // First queue + complete.
        _ = try syncRepo.addFile(path, fileSize: 2)
        let batch1 = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        let id = try XCTUnwrap(batch1.first).id
        try syncRepo.setStatus(id: id, status: .done)

        // Touch mtime without changing content length.
        let futureDate = Date().addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: path)

        // Re-add with same size — mtime change should trigger re-queue.
        _ = try syncRepo.addFile(path, fileSize: 2)

        let pending = try syncRepo.getStats().totalPending
        XCTAssertEqual(pending, 1, "Updated mtime on a completed file should re-queue it for upload")
    }

    func testPruneHistory() throws {
        // Add items to prune
        for i in 0..<10 {
            _ = try syncRepo.addFile("/tmp/old_\(i).pdf")
            let batch = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
             let id = try XCTUnwrap(batch.first).id
             try syncRepo.setStatus(id: id, status: .done)
        }
        
        // Prune to last 5
        try syncRepo.pruneHistory(limit: 5)
        
        let stats = try syncRepo.getStats()
        // Total items = uploaded + failed + skipped + pending
        XCTAssertEqual(stats.totalItems, 5, "Should prune to 5 items")
    }
}
