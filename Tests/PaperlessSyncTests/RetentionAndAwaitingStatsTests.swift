// SPDX-License-Identifier: GPL-3.0-only
import Combine
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// Covers the queue-retention policy (only finished history is prunable) and the visibility of
/// `awaiting_confirmation` rows in `UploadStats`.
@MainActor
final class RetentionAndAwaitingStatsTests: XCTestCase {

    private var db: DatabaseManager!
    private var syncRepo: CompositeSyncRepository!

    override func setUp() async throws {
        db = DatabaseManager(path: ":memory:")
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDown() async throws {
        db.close()
        db = nil
        syncRepo = nil
    }

    // MARK: - Helpers

    /// Inserts a queue row with an exact `updated_at`, bypassing the repository so age can be
    /// controlled precisely.
    private func insert(path: String, status: QueueStatus, ageDays: Double) throws {
        let timestamp = Date().timeIntervalSince1970 - ageDays * 86_400
        try db.sync { handle in
            let sql = """
            INSERT INTO queue (file_path, status, retries, created_at, updated_at, file_size)
            VALUES (?, ?, 0, ?, ?, 10)
            """
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, path, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
            sqlite3_bind_text(stmt, 2, status.rawValue, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
            sqlite3_bind_double(stmt, 3, timestamp)
            sqlite3_bind_double(stmt, 4, timestamp)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }
    }

    private func survivingPaths() throws -> Set<String> {
        Set(try syncRepo.getHistory(limit: 1_000).map(\.filePath))
    }

    private static let liveStatuses: [QueueStatus] = [
        .pending, .processing, .awaitingConfirmation, .failed
    ]

    // MARK: - Retention

    func testAgeBasedPruneRemovesOnlyOldFinishedHistory() throws {
        for status in QueueStatus.allCases where status != .unknown {
            try insert(path: "/tmp/old-\(status.rawValue).pdf", status: status, ageDays: 90)
            try insert(path: "/tmp/new-\(status.rawValue).pdf", status: status, ageDays: 1)
        }

        try syncRepo.pruneHistory(olderThanDays: 30)

        var expected: Set<String> = []
        for status in QueueStatus.allCases where status != .unknown {
            expected.insert("/tmp/new-\(status.rawValue).pdf")
            // Only finished history is old enough AND eligible to be deleted.
            if status != .done && status != .skipped {
                expected.insert("/tmp/old-\(status.rawValue).pdf")
            }
        }

        XCTAssertEqual(try survivingPaths(), expected)
    }

    func testAgeBasedPruneNeverRemovesLiveWorkHoweverOld() throws {
        for status in Self.liveStatuses {
            try insert(path: "/tmp/ancient-\(status.rawValue).pdf", status: status, ageDays: 3_650)
        }
        try insert(path: "/tmp/ancient-done.pdf", status: .done, ageDays: 3_650)

        try syncRepo.pruneHistory(olderThanDays: 1)

        let survivors = try survivingPaths()
        XCTAssertFalse(survivors.contains("/tmp/ancient-done.pdf"))
        for status in Self.liveStatuses {
            XCTAssertTrue(
                survivors.contains("/tmp/ancient-\(status.rawValue).pdf"),
                "\(status.rawValue) is live work and must survive retention"
            )
        }
    }

    /// A skipped empty file that grows (upsert re-queues it as pending) between the candidate fetch
    /// and the DELETE must not be deleted.
    func testAgePruneDoesNotDeleteRowRequeuedAfterFetch() throws {
        let path = "/tmp/requeued-\(UUID().uuidString).pdf"
        try insert(path: path, status: .skipped, ageDays: 90)
        _ = try db.sync { handle in
            sqlite3_exec(handle, "UPDATE queue SET file_size = 0 WHERE file_path = '\(path)'", nil, nil, nil)
        }
        let repo = StatsRepository(dbManager: db)
        try repo.pruneHistory(olderThanDays: 30, beforeDelete: { [syncRepo] in
            _ = try? syncRepo?.addFile(path, fileSize: 500)
        })
        let row = try XCTUnwrap(try syncRepo.getHistory(limit: 10).first { $0.filePath == path })
        XCTAssertEqual(row.status, .pending)
    }

    /// Pruning must publish a database change so History and counts refresh.
    func testPruneHistoryPostsChangeNotification() throws {
        let path = "/tmp/notify-\(UUID().uuidString).pdf"
        try insert(path: path, status: .skipped, ageDays: 90)
        let notifications = DatabaseNotification()
        let received = NotificationCounter()
        let cancellable = notifications.publisher.sink { received.increment() }
        defer { cancellable.cancel() }
        try StatsRepository(dbManager: db, notifications: notifications).pruneHistory(olderThanDays: 30)
        XCTAssertEqual(received.value, 1)
    }

    /// Same race on the count-based path, for a `done` row that gets new content.
    func testCountPruneDoesNotDeleteRowRequeuedAfterFetch() throws {
        let path = "/tmp/requeued-done-\(UUID().uuidString).pdf"
        try insert(path: path, status: .done, ageDays: 90)
        try StatsRepository(dbManager: db).pruneHistory(limit: 0, beforeDelete: { [db] in
            _ = try? db?.sync { handle in
                sqlite3_exec(
                    handle,
                    "UPDATE queue SET status = 'pending', updated_at = \(Date().timeIntervalSince1970) WHERE file_path = '\(path)'",
                    nil, nil, nil)
            }
        })
        let row = try XCTUnwrap(try syncRepo.getHistory(limit: 10).first { $0.filePath == path })
        XCTAssertEqual(row.status, .pending)
    }

    /// Item 10: a `done` row whose file is still sitting in the watch folder must survive
    /// retention — pruning it throws away the hash that backs local dedup, and the very next scan
    /// re-uploads the file, once per retention window, forever.
    func testAgeBasedPruneKeepsDoneRowsWhoseFileStillExistsOnDisk() throws {
        let stillOnDisk = FileManager.default.temporaryDirectory
            .appendingPathComponent("retention-survivor-\(UUID().uuidString).pdf")
        try Data("still here".utf8).write(to: stillOnDisk)
        defer { try? FileManager.default.removeItem(at: stillOnDisk) }

        try insert(path: stillOnDisk.path, status: .done, ageDays: 90)
        try insert(path: "/tmp/gone-\(UUID().uuidString).pdf", status: .done, ageDays: 90)

        try syncRepo.pruneHistory(olderThanDays: 30)

        let survivors = try survivingPaths()
        XCTAssertTrue(survivors.contains(stillOnDisk.path), "A done row must survive while its file is still on disk")
        XCTAssertEqual(survivors.count, 1, "The row whose file is genuinely gone must still be pruned")
    }

    /// An unmounted volume makes every file under it look missing; those done rows must survive
    /// because their parent directory is gone too.
    private func exec(_ sql: String) throws {
        try db.sync { handle in XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK) }
    }

    private func hash(of path: String) throws -> String? {
        try db.sync { handle in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT file_hash FROM queue WHERE file_path = ?", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, path, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
            guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
            return String(cString: text)
        }
    }

    /// Clear Hashes must not strip the hash an `awaiting_confirmation` row needs for checksum
    /// confirmation (no task id), nor an in-flight `processing` row.
    func testClearAllHashesKeepsInFlightRowHashes() throws {
        try insert(path: "/tmp/awaiting.pdf", status: .awaitingConfirmation, ageDays: 0)
        try insert(path: "/tmp/proc.pdf", status: .processing, ageDays: 0)
        try insert(path: "/tmp/pend.pdf", status: .pending, ageDays: 0)
        try exec("UPDATE queue SET file_hash = 'h-' || id")

        try syncRepo.clearAllHashes()

        XCTAssertNotNil(try hash(of: "/tmp/awaiting.pdf"))
        XCTAssertNotNil(try hash(of: "/tmp/proc.pdf"))
        XCTAssertNil(try hash(of: "/tmp/pend.pdf"))
    }

    /// Average retries is over done rows only, matching its divisor.
    func testAvgRetriesUsesDoneRowsOnly() throws {
        try insert(path: "/tmp/d.pdf", status: .done, ageDays: 0)
        try insert(path: "/tmp/f.pdf", status: .failed, ageDays: 0)
        try exec("UPDATE queue SET retries = 1 WHERE file_path = '/tmp/d.pdf'")
        try exec("UPDATE queue SET retries = 4 WHERE file_path = '/tmp/f.pdf'")
        XCTAssertEqual(try syncRepo.getStats().avgRetries, 1.0, accuracy: 0.0001)
    }

    /// A failing statement inside a clear/delete transaction must throw, not commit and report success.
    func testClearAndDeleteThrowWhenAStatementFails() throws {
        try insert(path: "/tmp/p.pdf", status: .pending, ageDays: 0)
        try insert(path: "/tmp/d.pdf", status: .done, ageDays: 0)
        try exec("CREATE TRIGGER block_update BEFORE UPDATE ON queue BEGIN SELECT RAISE(ABORT, 'blocked'); END")
        let doneId = try db.sync { handle -> Int64 in sqlite3_last_insert_rowid(handle) }

        XCTAssertThrowsError(try syncRepo.clearUploadHistory())
        XCTAssertThrowsError(try syncRepo.deleteUploads(status: .done))
        XCTAssertThrowsError(try syncRepo.deleteUploads(status: .pending))
        XCTAssertThrowsError(try syncRepo.deleteUploads(ids: [doneId]))
    }

    func testPruneKeepsDoneRowsWhoseParentDirectoryIsMissing() throws {
        let unmounted = "/Volumes/NoSuchVolume-\(UUID().uuidString)/scans/a.pdf"
        try insert(path: unmounted, status: .done, ageDays: 90)
        try syncRepo.pruneHistory(olderThanDays: 30)
        XCTAssertTrue(try survivingPaths().contains(unmounted))

        try syncRepo.pruneHistory(limit: 0)
        XCTAssertTrue(try survivingPaths().contains(unmounted))
    }

    /// Same protection under the count-based cap: a file still on disk must not be evicted just
    /// because newer finished rows pushed it past the `limit`.
    func testCountBasedPruneKeepsDoneRowsWhoseFileStillExistsOnDisk() throws {
        let stillOnDisk = FileManager.default.temporaryDirectory
            .appendingPathComponent("retention-count-survivor-\(UUID().uuidString).pdf")
        try Data("still here".utf8).write(to: stillOnDisk)
        defer { try? FileManager.default.removeItem(at: stillOnDisk) }

        // Oldest of the three, so a plain LIMIT-based prune would evict it first.
        try insert(path: stillOnDisk.path, status: .done, ageDays: 10)
        try insert(path: "/tmp/count-recent-1.pdf", status: .done, ageDays: 1)
        try insert(path: "/tmp/count-recent-2.pdf", status: .done, ageDays: 2)

        try syncRepo.pruneHistory(limit: 2)

        let survivors = try survivingPaths()
        XCTAssertTrue(survivors.contains(stillOnDisk.path), "A done row must survive while its file is still on disk")
        XCTAssertTrue(survivors.contains("/tmp/count-recent-1.pdf"))
        XCTAssertTrue(survivors.contains("/tmp/count-recent-2.pdf"))
    }

    func testCountBasedPruneCapsFinishedHistoryAndSpendsNoSlotOnLiveRows() throws {
        // 5 finished rows, newest first by age.
        for index in 0..<5 {
            try insert(path: "/tmp/done-\(index).pdf", status: .done, ageDays: Double(index + 1))
        }
        for status in Self.liveStatuses {
            try insert(path: "/tmp/live-\(status.rawValue).pdf", status: status, ageDays: 500)
        }

        try syncRepo.pruneHistory(limit: 2)

        let survivors = try survivingPaths()
        // Exactly the two most recently updated finished rows remain.
        XCTAssertTrue(survivors.contains("/tmp/done-0.pdf"))
        XCTAssertTrue(survivors.contains("/tmp/done-1.pdf"))
        XCTAssertFalse(survivors.contains("/tmp/done-2.pdf"))
        XCTAssertFalse(survivors.contains("/tmp/done-3.pdf"))
        XCTAssertFalse(survivors.contains("/tmp/done-4.pdf"))
        // Live rows are neither deleted nor counted against the cap.
        for status in Self.liveStatuses {
            XCTAssertTrue(survivors.contains("/tmp/live-\(status.rawValue).pdf"))
        }
        XCTAssertEqual(survivors.count, 2 + Self.liveStatuses.count)
    }

    // MARK: - vacuumIfNeeded

    func testVacuumIsSkippedOnAHealthyDatabase() throws {
        try insert(path: "/tmp/a.pdf", status: .done, ageDays: 1)
        XCTAssertFalse(db.vacuumIfNeeded(), "A file with no meaningful free space must not be rewritten")
    }

    func testVacuumRunsAfterALargePruneFreesPages() throws {
        // Enough rows with large payloads that deleting them leaves the free-page thresholds met.
        let filler = String(repeating: "x", count: 4_000)
        for index in 0..<3_000 {
            try db.sync { handle in
                let sql = """
                INSERT INTO queue (file_path, status, retries, created_at, updated_at, file_size, last_error)
                VALUES (?, 'done', 0, 0, 0, 10, ?)
                """
                var stmt: OpaquePointer?
                XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &stmt, nil), SQLITE_OK)
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, "/tmp/bulk-\(index).pdf", -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                sqlite3_bind_text(stmt, 2, filler, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
                XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            }
        }
        try insert(path: "/tmp/keep.pdf", status: .pending, ageDays: 0)

        try syncRepo.pruneHistory(olderThanDays: 1)
        XCTAssertTrue(db.vacuumIfNeeded(), "A prune this large leaves enough dead space to justify a VACUUM")
        // And immediately afterwards there is nothing left to reclaim.
        XCTAssertFalse(db.vacuumIfNeeded())
        XCTAssertEqual(try survivingPaths(), ["/tmp/keep.pdf"])
    }

    // MARK: - awaiting_confirmation visibility

    func testAwaitingConfirmationIsCountedAndNotLost() throws {
        try insert(path: "/tmp/done.pdf", status: .done, ageDays: 0)
        try insert(path: "/tmp/pending.pdf", status: .pending, ageDays: 0)
        try insert(path: "/tmp/awaiting-1.pdf", status: .awaitingConfirmation, ageDays: 0)
        try insert(path: "/tmp/awaiting-2.pdf", status: .awaitingConfirmation, ageDays: 0)

        let stats = try syncRepo.getStats()

        XCTAssertEqual(stats.totalAwaitingConfirmation, 2, "Parked uploads must be reported")
        XCTAssertEqual(stats.totalPending, 3, "Parked uploads are outstanding work and roll into pending")
        XCTAssertEqual(stats.totalUploaded, 1, "A parked upload is not a completed upload")
        XCTAssertEqual(stats.totalSkipped, 0)
        XCTAssertEqual(stats.totalFailed, 0)
        // The row must not fall out of the totals entirely.
        XCTAssertEqual(stats.totalItems, 4)
    }

    func testAwaitingConfirmationRowsAppearInHistoryWithTheirState() throws {
        try insert(path: "/tmp/awaiting.pdf", status: .awaitingConfirmation, ageDays: 0)

        let history = try syncRepo.getHistory(limit: 50)
        let item = try XCTUnwrap(history.first(where: { $0.filePath == "/tmp/awaiting.pdf" }))
        XCTAssertEqual(item.status, .awaitingConfirmation)
        XCTAssertEqual(StatusBadge(status: item.status.rawValue).label, "Awaiting Confirmation")
    }

    func testAwaitingConfirmationCountIsQueryableForTheUI() throws {
        try insert(path: "/tmp/awaiting.pdf", status: .awaitingConfirmation, ageDays: 0)
        try insert(path: "/tmp/pending.pdf", status: .pending, ageDays: 0)

        XCTAssertEqual(try syncRepo.count(status: .awaitingConfirmation), 1)
        XCTAssertEqual(try syncRepo.count(status: .pending), 1)
    }
}

private final class NotificationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
