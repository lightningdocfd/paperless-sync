// SPDX-License-Identifier: GPL-3.0-only
//
//  QueueRepositoryRegressionTests.swift
//  Targeted regression coverage for queue-row edge cases.
//

import SQLite3
import XCTest

@testable import PaperlessSyncCore

final class QueueRepositoryRegressionTests: XCTestCase {

    var db: DatabaseManager!
    var syncRepo: CompositeSyncRepository!

    override func setUpWithError() throws {
        db = DatabaseManager(path: ":memory:")
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        db = nil
    }

    // MARK: - Item 1: stale task_id must not survive a content change

    /// A row parked on a task id whose file is then rewritten (different size) must lose that
    /// task id on the next upsert — otherwise a retry re-polls the OLD task, sees SUCCESS, and the
    /// NEW content is moved/trashed without ever being uploaded.
    func testChangedFileClearsStaleTaskIDViaAddFile() throws {
        _ = try syncRepo.addFile("/tmp/rewritten.pdf", fileSize: 100)
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setAwaitingConfirmation(id: item.id, taskID: "old-task-id")
        // Simulate the row rejoining the retry path (e.g. confirmation-expiry) with its task id
        // retained on a now-pending row, matching UploadConfirmation's documented behavior.
        try syncRepo.setStatus(id: item.id, status: .pending, error: "confirmation expired", nextRetry: nil, incrementRetry: false)

        // Content changed: same path, different size.
        _ = try syncRepo.addFile("/tmp/rewritten.pdf", fileSize: 200)

        let claimed = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        XCTAssertNil(claimed.taskID, "Stale task id from the old content must be cleared")
        XCTAssertEqual(claimed.fileSize, 200)
    }

    func testChangedFileClearsStaleTaskIDViaAddFilesWithStatus() throws {
        let path = "/tmp/rewritten2.pdf"
        _ = try syncRepo.addFilesWithStatus([ScannedFile(path: path, size: 100, status: .pending)])
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setAwaitingConfirmation(id: item.id, taskID: "old-task-id")
        try syncRepo.setStatus(id: item.id, status: .pending, error: "confirmation expired", nextRetry: nil, incrementRetry: false)

        _ = try syncRepo.addFilesWithStatus([ScannedFile(path: path, size: 200, status: .pending)])

        let claimed = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        XCTAssertNil(claimed.taskID, "Stale task id from the old content must be cleared")
        XCTAssertEqual(claimed.fileSize, 200)
    }

    // MARK: - Item 5: retryItem must not touch a currently-processing row

    func testRetryItemDoesNotResetAProcessingRow() throws {
        _ = try syncRepo.addFile("/tmp/inflight.pdf", fileSize: 10)
        let claimed = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        XCTAssertEqual(claimed.status, .processing)

        // A manual retry request racing with an in-flight upload must be a no-op.
        try syncRepo.retryItem(id: claimed.id)

        let stillProcessing = try syncRepo.fetchAwaitingConfirmation(limit: 10)
        XCTAssertTrue(stillProcessing.isEmpty)
        // Nothing should be pending either -- the row is still processing, not requeued.
        let pending = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        XCTAssertTrue(pending.isEmpty, "retryItem must not requeue a row that is currently processing")
    }

    // MARK: - Regression: a NULL stored file_mtime must not itself mean "changed"

    /// A `done` row written before `file_mtime` existed (or through any path that never supplied
    /// one) has a NULL `file_mtime` forever. An earlier version of the item-1/item-2c fix treated
    /// that NULL as "changed" on its own, so a same-size touch (Spotlight reindex, Time Machine,
    /// a cloud-sync client — anything that only bumps mtime) reset the row to `pending` and
    /// re-uploaded a file whose content never changed. Exercised via `addFile`, the single-file
    /// real-time upsert FSEvents actually uses, which has no `doneLookup` pre-filter to hide this.
    func testNullStoredMtimeDoesNotForceADoneRowToReupload() throws {
        _ = try syncRepo.addFile("/tmp/legacy-done.pdf", fileSize: 100)
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        // Simulate a legacy row: force file_mtime back to NULL, as if this row predated the column.
        try db.sync { handle in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            _ = sqlite3_prepare_v2(handle, "UPDATE queue SET file_mtime = NULL WHERE id = ?", -1, &stmt, nil)
            sqlite3_bind_int64(stmt, 1, item.id)
            _ = sqlite3_step(stmt)
        }

        // Same size, freshly-read (non-NULL) mtime — exactly what a same-content re-touch looks like.
        _ = try syncRepo.addFile("/tmp/legacy-done.pdf", fileSize: 100)

        XCTAssertEqual(try syncRepo.count(status: .done), 1, "An untouched done row must not be reset to pending")
        XCTAssertEqual(try syncRepo.count(status: .pending), 0)
    }

    func testNullStoredMtimeDoesNotForceADoneRowToReuploadViaAddFilesWithStatus() throws {
        let path = "/tmp/legacy-done-batch.pdf"
        _ = try syncRepo.addFilesWithStatus([ScannedFile(path: path, size: 100, status: .pending)])
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        try db.sync { handle in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            _ = sqlite3_prepare_v2(handle, "UPDATE queue SET file_mtime = NULL WHERE id = ?", -1, &stmt, nil)
            sqlite3_bind_int64(stmt, 1, item.id)
            _ = sqlite3_step(stmt)
        }

        _ = try syncRepo.addFilesWithStatus([ScannedFile(path: path, size: 100, status: .pending, mtime: 12345)])

        XCTAssertEqual(try syncRepo.count(status: .done), 1, "An untouched done row must not be reset to pending")
        XCTAssertEqual(try syncRepo.count(status: .pending), 0)
    }

    // MARK: - Item 3 (second half): FSEvents ItemRemoved deletes only pending/failed rows

    func testDeletePendingOrFailedRemovesAPendingRow() throws {
        _ = try syncRepo.addFile("/tmp/removed-pending.pdf", fileSize: 10)

        try syncRepo.deletePendingOrFailed(path: "/tmp/removed-pending.pdf")

        XCTAssertTrue(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).isEmpty)
    }

    func testDeletePendingOrFailedRemovesAFailedRow() throws {
        _ = try syncRepo.addFile("/tmp/removed-failed.pdf", fileSize: 10)
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setStatus(id: item.id, status: .failed, error: "x", nextRetry: nil, incrementRetry: false)

        try syncRepo.deletePendingOrFailed(path: "/tmp/removed-failed.pdf")

        XCTAssertEqual(try syncRepo.count(status: nil), 0)
    }

    func testDeletePendingOrFailedLeavesAnInFlightUploadAlone() throws {
        _ = try syncRepo.addFile("/tmp/removed-processing.pdf", fileSize: 10)
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        XCTAssertEqual(item.status, .processing)

        try syncRepo.deletePendingOrFailed(path: "/tmp/removed-processing.pdf")

        XCTAssertEqual(try syncRepo.count(status: nil), 1, "A row actively being uploaded must never be deleted here")
    }

    // MARK: - Per-row confirmation poll backoff (fetchAwaitingConfirmation gating)

    /// A parked row with a future `next_retry_at` must not be handed back to the poller until
    /// that time passes — that is the whole point of the backoff.
    func testFetchAwaitingConfirmationHidesARowUntilItsBackoffPasses() throws {
        _ = try syncRepo.addFile("/tmp/parked.pdf", fileSize: 10)
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setAwaitingConfirmation(id: item.id, taskID: "task-1")

        try syncRepo.setConfirmationPollAfter(id: item.id, date: Date().addingTimeInterval(60))
        XCTAssertTrue(
            try syncRepo.fetchAwaitingConfirmation(limit: 10).isEmpty,
            "A row backed off into the future must not be polled again yet"
        )

        try syncRepo.setConfirmationPollAfter(id: item.id, date: Date().addingTimeInterval(-1))
        XCTAssertEqual(
            try syncRepo.fetchAwaitingConfirmation(limit: 10).map(\.id), [item.id],
            "Once the backoff has elapsed the row must be eligible again"
        )
    }

    /// A freshly-parked row (no backoff set yet, `next_retry_at IS NULL`) must still be polled —
    /// the gate is additive on top of the existing behavior, not a new precondition to park.
    func testFetchAwaitingConfirmationReturnsARowWithNoBackoffSet() throws {
        _ = try syncRepo.addFile("/tmp/fresh-parked.pdf", fileSize: 10)
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setAwaitingConfirmation(id: item.id, taskID: "task-2")

        XCTAssertEqual(try syncRepo.fetchAwaitingConfirmation(limit: 10).map(\.id), [item.id])
    }

    /// `expireConfirmationIfStale` measures the 3600s confirmation window from `updated_at`.
    /// `setConfirmationPollAfter` must never touch it, or every poll would silently push that
    /// deadline back out and a stuck row would never expire onto the retry path.
    func testSetConfirmationPollAfterDoesNotChangeUpdatedAt() throws {
        _ = try syncRepo.addFile("/tmp/updated-at-pinned.pdf", fileSize: 10)
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setAwaitingConfirmation(id: item.id, taskID: "task-3")
        let updatedAtBefore = try readUpdatedAt(id: item.id)

        try syncRepo.setConfirmationPollAfter(id: item.id, date: Date().addingTimeInterval(60))

        XCTAssertEqual(try readUpdatedAt(id: item.id), updatedAtBefore, "updated_at must be untouched by the backoff write")
        XCTAssertEqual(try readNextRetryAt(id: item.id), try readUpdatedAt(id: item.id) + 60, accuracy: 2)
    }

    private func readUpdatedAt(id: Int64) throws -> Double {
        try db.sync { handle in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            _ = sqlite3_prepare_v2(handle, "SELECT updated_at FROM queue WHERE id = ?", -1, &stmt, nil)
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
            return sqlite3_column_double(stmt, 0)
        }
    }

    private func readNextRetryAt(id: Int64) throws -> Double {
        try db.sync { handle in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            _ = sqlite3_prepare_v2(handle, "SELECT next_retry_at FROM queue WHERE id = ?", -1, &stmt, nil)
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
            return sqlite3_column_double(stmt, 0)
        }
    }

    func testDeletePendingOrFailedLeavesADoneRowAlone() throws {
        _ = try syncRepo.addFile("/tmp/removed-done.pdf", fileSize: 10)
        let item = try XCTUnwrap(try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)

        try syncRepo.deletePendingOrFailed(path: "/tmp/removed-done.pdf")

        XCTAssertEqual(try syncRepo.count(status: nil), 1, "History must survive the original file being removed")
    }

    // MARK: - Directory removal drops only not-yet-started rows beneath it

    func testDeletePendingOrFailedUnderDirectoryKeepsInFlightDoneAndSiblingRows() throws {
        _ = try syncRepo.addFile("/tmp/dirA/one.pdf", fileSize: 10)
        _ = try syncRepo.addFile("/tmp/dirA/sub/two.pdf", fileSize: 10)
        _ = try syncRepo.addFile("/tmp/dirAB/three.pdf", fileSize: 10)
        _ = try syncRepo.addFile("/tmp/dirA/done.pdf", fileSize: 10)
        _ = try syncRepo.addFile("/tmp/dirA/busy.pdf", fileSize: 10)
        let claimed = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 10)
        for item in claimed {
            switch item.filePath {
            case "/tmp/dirA/done.pdf":
                try syncRepo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)
            case "/tmp/dirA/busy.pdf":
                break
            default:
                try syncRepo.setStatus(id: item.id, status: .pending, error: nil, nextRetry: nil, incrementRetry: false)
            }
        }

        try syncRepo.deletePendingOrFailed(underDirectory: "/tmp/dirA")

        XCTAssertEqual(try syncRepo.count(status: nil), 3, "Only dirAB/three, done and in-flight rows remain")
        XCTAssertEqual(try syncRepo.count(status: .done), 1)
        XCTAssertEqual(try syncRepo.count(status: .processing), 1)
    }
}
