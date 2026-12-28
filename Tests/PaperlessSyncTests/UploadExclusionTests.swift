// SPDX-License-Identifier: GPL-3.0-only
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// Files excluded in History: which rows can be excluded, what the exclusion survives, and how it is lifted.
final class UploadExclusionTests: XCTestCase {
    private var directory: URL!
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("exclusion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try reopen()
    }

    override func tearDownWithError() throws {
        db.close()
        try FileManager.default.removeItem(at: directory)
    }

    private var dbPath: String { directory.appendingPathComponent("queue.db").path }

    private func reopen() throws {
        db?.close()
        db = DatabaseManager(path: dbPath)
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    private func exec(_ sql: String) throws {
        try db.sync { XCTAssertEqual(sqlite3_exec($0, sql, nil, nil, nil), SQLITE_OK, sql) }
    }

    private func row(_ path: String) throws -> QueueItem {
        try XCTUnwrap(try repo.getHistoryIncludingHidden(limit: 100).first { $0.filePath == path }, "no row for \(path)")
    }

    private func scanned(_ path: String, size: Int64, mtime: Double) -> ScannedFile {
        ScannedFile(path: path, size: size, status: .pending, mtime: mtime)
    }

    /// Queues `path` and settles it as skipped, then excludes it.
    @discardableResult
    private func addExcluded(_ path: String) throws -> Int64 {
        _ = try repo.addFilesWithStatus([scanned(path, size: 10, mtime: 100)], bypassDebounce: true)
        let id = try row(path).id
        try repo.setSkipped(id: id, reason: "Unsupported file type")
        XCTAssertEqual(try repo.excludeFromUploads(ids: [id]), 1)
        return id
    }

    private func claimedPaths() throws -> [String] {
        try repo.claimNextPendingBatch(debounce: 0, maxRetries: 5, limit: 100).map(\.filePath)
    }

    // MARK: - Which rows can be excluded

    func testAMixedSelectionExcludesOnlyFailedAndSkippedRows() throws {
        for status in ["done", "processing", "awaiting_confirmation", "pending", "failed", "skipped", "retrying"] {
            _ = try repo.addFile("/w/\(status).pdf", fileSize: 1)
            let stored = status == "retrying" ? "pending" : status
            let error = ["failed", "retrying"].contains(status) ? "'HTTP 500'" : "NULL"
            try exec("UPDATE queue SET status = '\(stored)', last_error = \(error) WHERE file_path = '/w/\(status).pdf'")
        }
        let ids = try repo.getHistory(limit: 100).map(\.id)

        XCTAssertEqual(try repo.excludeFromUploads(ids: ids), 3)

        XCTAssertEqual(
            Set(try repo.getExcludedUploads().map(\.filePath)), ["/w/failed.pdf", "/w/skipped.pdf", "/w/retrying.pdf"])
        XCTAssertEqual(try row("/w/done.pdf").status, .done)
        XCTAssertEqual(try row("/w/processing.pdf").status, .processing)
        XCTAssertEqual(try row("/w/awaiting_confirmation.pdf").status, .awaitingConfirmation)
        XCTAssertEqual(try row("/w/pending.pdf").status, .pending)
    }

    func testEmptyUnknownAndRepeatedIdsChangeNothing() throws {
        let id = try addExcluded("/w/a.pdf")
        XCTAssertEqual(try repo.excludeFromUploads(ids: []), 0)
        XCTAssertEqual(try repo.excludeFromUploads(ids: [id, 9_999, -1]), 0)
        XCTAssertEqual(try repo.allowUploads(ids: [9_999]), 0)
        XCTAssertEqual(try repo.getExcludedUploads().map(\.id), [id])
    }

    func testExcludingKeepsTheErrorAndStopsCountingAsFailed() throws {
        _ = try repo.addFile("/w/a.pdf", fileSize: 1)
        let id = try row("/w/a.pdf").id
        try repo.setTerminalFailure(id: id, error: "HTTP 400")

        XCTAssertEqual(try repo.excludeFromUploads(ids: [id]), 1)

        let excluded = try row("/w/a.pdf")
        XCTAssertTrue(excluded.isExcluded)
        XCTAssertEqual(excluded.lastError, "HTTP 400")
        XCTAssertEqual(try repo.count(status: .failed), 0, "an excluded file no longer counts as failed")
    }

    /// The main list holds only the newest rows, so excluded ones must not crowd out the next failures.
    func testExcludingMakesRoomInHistoryForTheNextRows() throws {
        for index in 0..<60 {
            _ = try repo.addFile("/w/\(index).pdf", fileSize: 1)
            try repo.setTerminalFailure(id: try row("/w/\(index).pdf").id, error: "HTTP 400")
        }
        let shown = Set(try repo.getHistory(limit: 50).map(\.id))
        XCTAssertEqual(try repo.excludeFromUploads(ids: Array(shown)), 50)
        let next = try repo.getHistory(limit: 50).map(\.id)
        XCTAssertEqual(next.count, 10)
        XCTAssertTrue(shown.isDisjoint(with: next))
    }

    func testAnEditBringsAnExcludedFileBackIntoViewStillExcluded() throws {
        let id = try addExcluded("/w/a.pdf")
        XCTAssertTrue(try repo.getHistory(limit: 100).isEmpty)
        _ = try repo.addFilesWithStatus([scanned("/w/a.pdf", size: 10, mtime: 100)], bypassDebounce: true)
        XCTAssertTrue(try repo.getHistory(limit: 100).isEmpty, "a rescan of an unchanged file changes nothing")

        _ = try repo.addFilesWithStatus([scanned("/w/a.pdf", size: 20, mtime: 200)], bypassDebounce: true)

        XCTAssertEqual(try repo.getHistory(limit: 100).map(\.id), [id])
        XCTAssertTrue(try row("/w/a.pdf").isExcluded)
    }

    /// The scanner end to end: a real file, excluded, edited on disk and scanned again.
    func testAFolderScanLeavesAnEditedExcludedFileAlone() async throws {
        let folder = directory.appendingPathComponent("watch")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("a.pdf")
        try Data("one".utf8).write(to: file)
        await FileScanner().scanDirectory(
            path: folder, exclusions: .none, initialStatus: .pending, threshold: nil, repository: repo)
        let queued = try XCTUnwrap(try repo.getHistory(limit: 1).first)
        try repo.setTerminalFailure(id: queued.id, error: "HTTP 400")
        XCTAssertEqual(try repo.excludeFromUploads(ids: [queued.id]), 1)

        try Data("a longer second version".utf8).write(to: file)
        await FileScanner().scanDirectory(
            path: folder, exclusions: .none, initialStatus: .pending, threshold: nil, repository: repo)

        XCTAssertEqual(try claimedPaths(), [])
        XCTAssertEqual(try repo.getExcludedUploads().map(\.fileSize), [23])
        XCTAssertEqual(try repo.getExcludedUploads().map(\.status), [.skipped])
        XCTAssertEqual(try Data(contentsOf: file), Data("a longer second version".utf8))
    }

    // MARK: - What it survives

    func testAnEditedFileIsQueuedAgainOnlyWhenNotExcluded() throws {
        try addExcluded("/w/excluded.pdf")
        _ = try repo.addFilesWithStatus([scanned("/w/skipped.pdf", size: 10, mtime: 100)], bypassDebounce: true)
        try repo.setSkipped(id: try row("/w/skipped.pdf").id, reason: "Unsupported file type")

        _ = try repo.addFilesWithStatus(
            [scanned("/w/excluded.pdf", size: 20, mtime: 200), scanned("/w/skipped.pdf", size: 20, mtime: 200)],
            bypassDebounce: true)

        XCTAssertEqual(try row("/w/excluded.pdf").status, .skipped)
        XCTAssertTrue(try row("/w/excluded.pdf").isExcluded)
        XCTAssertEqual(try row("/w/excluded.pdf").fileSize, 20, "the new content is recorded")
        XCTAssertEqual(try claimedPaths(), ["/w/skipped.pdf"])
    }

    func testAFileEventForAnEditedExcludedFileDoesNotQueueIt() throws {
        let path = directory.appendingPathComponent("a.pdf").path
        try Data(repeating: 1, count: 10).write(to: URL(fileURLWithPath: path))
        _ = try repo.addFile(path, fileSize: 10)
        let id = try row(path).id
        try repo.setTerminalFailure(id: id, error: "HTTP 400")
        XCTAssertEqual(try repo.excludeFromUploads(ids: [id]), 1)

        _ = try repo.addFile(path, fileSize: 999)

        XCTAssertEqual(try row(path).status, .skipped)
        XCTAssertEqual(try claimedPaths(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "the original is never touched")
    }

    func testAnEditDropsTheOldUploadEvidenceOfAnExcludedFile() throws {
        let id = try addExcluded("/w/a.pdf")
        try repo.setFileHash(id: id, hash: "old")
        try repo.setTaskID(id: id, taskID: "task")
        try repo.markUploadAttempted(id: id, device: 1, inode: 2)

        _ = try repo.addFilesWithStatus([scanned("/w/a.pdf", size: 20, mtime: 200)], bypassDebounce: true)

        let edited = try row("/w/a.pdf")
        XCTAssertNil(edited.fileHash)
        XCTAssertNil(edited.taskID)
        XCTAssertFalse(edited.uploadAttempted)
        XCTAssertNil(edited.uploadedInode)
    }

    func testTheExclusionSurvivesARestart() throws {
        try addExcluded("/w/a.pdf")
        try reopen()
        repo.resetAllProcessingItems()
        try repo.resetAllFailures()
        XCTAssertEqual(try repo.getExcludedUploads().map(\.filePath), ["/w/a.pdf"])
        XCTAssertEqual(try claimedPaths(), [])
    }

    func testTheExclusionSurvivesClearingAndRetention() throws {
        let id = try addExcluded("/w/excluded.pdf")
        try exec("UPDATE queue SET updated_at = 1")
        _ = try repo.addFile("/w/skipped.pdf", fileSize: 1)
        try repo.setSkipped(id: try row("/w/skipped.pdf").id, reason: "Unsupported file type")

        try repo.clearUploadHistory()
        try repo.deleteUploads(status: .skipped)
        try repo.deleteUploads(ids: [id])
        try repo.pruneHistory(olderThanDays: 1)
        try repo.pruneHistory(limit: 0)
        try repo.clearAllHashes()
        try repo.deletePendingOrFailed(path: "/w/excluded.pdf")
        try repo.deletePendingOrFailed(underDirectory: "/w")

        XCTAssertEqual(try repo.count(status: nil), 1, "only the excluded row is kept")
        XCTAssertEqual(try repo.getExcludedUploads().map(\.id), [id], "it stays findable")
    }

    /// History shows the 50 newest rows, so an older excluded file is only reachable through its own list.
    func testTheExcludedListHasNoLimit() throws {
        for index in 0..<60 { try addExcluded("/w/\(index).pdf") }
        XCTAssertEqual(try repo.getExcludedUploads().count, 60)
    }

    func testRetryDoesNotLiftTheExclusion() throws {
        let id = try addExcluded("/w/a.pdf")
        try repo.retryItem(id: id)
        XCTAssertEqual(try row("/w/a.pdf").status, .skipped)
    }

    /// The claim is the last gate, whatever status a late engine write leaves on the row.
    func testTheClaimNeverTakesAFlaggedRow() throws {
        let id = try addExcluded("/w/a.pdf")
        try repo.setStatus(id: id, status: .pending)
        XCTAssertEqual(try claimedPaths(), [])
        try repo.setStatus(id: id, status: .failed, error: "Auth failed")
        XCTAssertEqual(try claimedPaths(), [])
        try repo.setStatus(id: id, status: .pending, error: "HTTP 500", nextRetry: 1)
        XCTAssertEqual(try claimedPaths(), [])
    }

    func testARenamedFileIsANewFile() throws {
        try addExcluded("/w/old.pdf")
        _ = try repo.addFilesWithStatus([scanned("/w/new.pdf", size: 10, mtime: 100)], bypassDebounce: true)
        XCTAssertEqual(try claimedPaths(), ["/w/new.pdf"])
    }

    // MARK: - Lifting it

    func testAllowingUploadsPutsTheFileBackInTheQueue() throws {
        let kept = try addExcluded("/w/kept.pdf")
        let lifted = try addExcluded("/w/lifted.pdf")

        XCTAssertEqual(try repo.allowUploads(ids: [lifted]), 1)

        XCTAssertEqual(try repo.getExcludedUploads().map(\.id), [kept])
        XCTAssertEqual(try repo.getHistory(limit: 100).map(\.id), [lifted], "it is visible again")
        XCTAssertNil(try row("/w/lifted.pdf").skippedReason)
        XCTAssertEqual(try claimedPaths(), ["/w/lifted.pdf"])
    }

    /// The server rejects an empty upload, so intake skips empty files and allowing one must not queue it.
    func testAllowingAnEmptyFileQueuesItOnlyOnceItHasContent() throws {
        let empty = ScannedFile(path: "/w/a.pdf", size: 0, status: .skipped, mtime: 100, skippedReason: "Empty file")
        _ = try repo.addFilesWithStatus([empty], bypassDebounce: true)
        let id = try row("/w/a.pdf").id
        XCTAssertEqual(try repo.excludeFromUploads(ids: [id]), 1)
        XCTAssertEqual(try repo.allowUploads(ids: [id]), 1)
        XCTAssertFalse(try row("/w/a.pdf").isExcluded)
        XCTAssertEqual(try row("/w/a.pdf").skippedReason, "Empty file")
        XCTAssertEqual(try claimedPaths(), [])

        _ = try repo.addFilesWithStatus([scanned("/w/a.pdf", size: 5, mtime: 200)], bypassDebounce: true)
        XCTAssertEqual(try claimedPaths(), ["/w/a.pdf"])
    }

    func testAllowingUploadsLeavesASettledRowAlone() throws {
        for status in ["done", "processing", "awaiting_confirmation"] {
            let id = try addExcluded("/w/\(status).pdf")
            try exec("UPDATE queue SET status = '\(status)' WHERE id = \(id)")
            XCTAssertEqual(try repo.allowUploads(ids: [id]), 1)
            XCTAssertEqual(try row("/w/\(status).pdf").status.rawValue, status)
            XCTAssertFalse(try row("/w/\(status).pdf").isExcluded)
        }
    }

    /// A failed upload resumes from its stored task. A rejected duplicate was never this row's own upload, so a later
    /// checksum match must not move or trash an original the app chose to keep.
    func testAllowingUploadsKeepsEvidenceOnlyForAFailedUpload() throws {
        for name in ["failed", "duplicate"] {
            _ = try repo.addFile("/w/\(name).pdf", fileSize: 1)
            let id = try row("/w/\(name).pdf").id
            try repo.markUploadAttempted(id: id, device: 1, inode: 2)
            try repo.setTaskID(id: id, taskID: "task")
            if name == "failed" {
                try repo.setTerminalFailure(id: id, error: "HTTP 500")
            } else {
                try repo.setSkipped(id: id, reason: "Duplicate (server)")
            }
            XCTAssertEqual(try repo.excludeFromUploads(ids: [id]), 1)
            XCTAssertEqual(try repo.allowUploads(ids: [id]), 1)
        }
        XCTAssertTrue(try row("/w/failed.pdf").uploadAttempted)
        XCTAssertEqual(try row("/w/failed.pdf").taskID, "task")
        XCTAssertFalse(try row("/w/duplicate.pdf").uploadAttempted)
    }

    func testAFailurePartWayLeavesEveryRowAsItWas() throws {
        for name in ["a", "b"] {
            _ = try repo.addFile("/w/\(name).pdf", fileSize: 1)
            try repo.setSkipped(id: try row("/w/\(name).pdf").id, reason: "x")
        }
        try exec("""
        CREATE TRIGGER fail_b BEFORE UPDATE ON queue WHEN NEW.file_path = '/w/b.pdf'
        BEGIN SELECT RAISE(ABORT, 'disk full'); END;
        """)
        let ids = [try row("/w/a.pdf").id, try row("/w/b.pdf").id]
        XCTAssertThrowsError(try repo.excludeFromUploads(ids: ids))
        XCTAssertTrue(try repo.getExcludedUploads().isEmpty)
    }

    // MARK: - Upgrade

    func testAnOlderDatabaseGainsTheColumnAndExcludesNothing() throws {
        _ = try repo.addFile("/w/a.pdf", fileSize: 1)
        try repo.setSkipped(id: try row("/w/a.pdf").id, reason: "Unsupported file type")
        try exec("""
        DROP INDEX idx_user_excluded;
        ALTER TABLE queue DROP COLUMN user_excluded;
        PRAGMA user_version = 13;
        """)

        try reopen()

        XCTAssertEqual(try db.queue.sync { try db.readSchemaVersion() }, DatabaseManager.currentSchemaVersion)
        XCTAssertFalse(try row("/w/a.pdf").isExcluded)
        XCTAssertEqual(try repo.excludeFromUploads(ids: [try row("/w/a.pdf").id]), 1)
    }
}
