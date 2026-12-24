// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// The retry path SyncEngine actually writes: a transient failure re-queues the row as `pending`
/// with a future `next_retry_at`. These tests assert the queue hands that row back once the
/// backoff has elapsed, which is the difference between "retries later" and "never uploads".
final class RetryEligibilityTests: XCTestCase {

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

    private func queueAndClaimOne(_ path: String) throws -> QueueItem {
        _ = try syncRepo.addFile(path, fileSize: 10)
        let claimed = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        return try XCTUnwrap(claimed.first)
    }

    /// A backoff that has already elapsed must make the row claimable again.
    func testElapsedBackoffMakesPendingRowClaimableAgain() throws {
        let item = try queueAndClaimOne("/tmp/retry-elapsed.pdf")

        // Exactly what SyncEngine.handleUploadError writes for a transient failure.
        try syncRepo.setStatus(
            id: item.id, status: .pending, error: "Connection lost",
            nextRetry: Date().timeIntervalSince1970 - 1, incrementRetry: true
        )

        let reclaimed = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        XCTAssertEqual(reclaimed.first?.id, item.id, "A row whose backoff has elapsed must be retried")
        XCTAssertEqual(reclaimed.first?.retries, 1)
    }

    /// The same row must NOT be picked up before its backoff expires.
    func testFutureBackoffIsNotClaimedEarly() throws {
        let item = try queueAndClaimOne("/tmp/retry-future.pdf")

        try syncRepo.setStatus(
            id: item.id, status: .pending, error: "Connection lost",
            nextRetry: Date().timeIntervalSince1970 + 600, incrementRetry: true
        )

        let reclaimed = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        XCTAssertTrue(reclaimed.isEmpty, "A row still inside its backoff window must not be claimed")
    }

    /// An unconfirmed upload re-queued past its confirmation window follows the same path.
    func testRequeuedUnconfirmedUploadIsRetried() throws {
        let item = try queueAndClaimOne("/tmp/unconfirmed.pdf")
        try syncRepo.setAwaitingConfirmation(id: item.id, taskID: "task-abc")

        // SyncEngine.requeueAfterConfirmationFailure writes exactly this.
        try syncRepo.setStatus(
            id: item.id, status: .pending, error: "Upload not confirmed",
            nextRetry: Date().timeIntervalSince1970 - 1, incrementRetry: true
        )

        let reclaimed = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        XCTAssertEqual(reclaimed.first?.id, item.id, "An expired unconfirmed upload must rejoin the retry path")
        XCTAssertEqual(reclaimed.first?.taskID, "task-abc", "The task id must survive so the retry re-polls instead of re-uploading")
    }

    /// Once retries are exhausted the row must stop being handed out.
    func testExhaustedRetriesAreNotClaimed() throws {
        let item = try queueAndClaimOne("/tmp/retry-exhausted.pdf")
        try syncRepo.setTerminalFailure(id: item.id, error: "Max retries exceeded")

        let reclaimed = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 0, limit: 1)
        XCTAssertTrue(reclaimed.isEmpty, "A row at its retry ceiling must not be claimed")
    }
}
