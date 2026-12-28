// SPDX-License-Identifier: GPL-3.0-only
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// What a queued row may send or act on once the file or the exclusion changes under it.
final class UploadExclusionSafetyTests: XCTestCase {
    private var base: URL!
    private var watched: URL!
    private var outside: URL!
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("exclusion-safety-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        watched = base.appendingPathComponent("watched")
        outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        db = DatabaseManager(path: base.appendingPathComponent("queue.db").path)
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        try FileManager.default.removeItem(at: base)
    }

    private func write(_ text: String, to url: URL) throws -> String {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try backdate(url.path)
        return url.path
    }

    /// Past the quiet period; `lutimes` dates a link itself rather than its target.
    private func backdate(_ path: String) throws {
        var times = [timeval](repeating: timeval(tv_sec: Int(Date().timeIntervalSince1970) - 600, tv_usec: 0), count: 2)
        XCTAssertEqual(lutimes(path, &times), 0)
    }

    private func replaceWithLink(_ path: String, to target: String) throws {
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        try backdate(path)
    }

    private func row() throws -> QueueItem {
        try XCTUnwrap(try repo.getHistoryIncludingHidden(limit: 1).first)
    }

    private func upload(
        with client: MockUploadClient = MockUploadClient(), watchPaths: [String]? = nil
    ) async -> [String] {
        let engine = SyncEngine(
            client: client, syncRepo: repo, cacheRepo: CacheRepository(dbManager: db), isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(
                config: makeTestRuntimeConfig(watchPaths: watchPaths ?? [watched.path])),
            progressReporter: MockProgressReporter())
        for _ in 0..<3 { await engine.runOneBatchForTesting() }
        return await client.uploadedPaths
    }

    // MARK: - Symlinks

    private func queuedThenSkipped(_ path: String) throws -> Int64 {
        _ = try repo.addFile(path, fileSize: 8, initialStatus: .skipped, skippedReason: "Duplicate")
        return try row().id
    }

    func testAllowingAFileReplacedByALinkDoesNotUploadTheTarget() async throws {
        let path = try write("original", to: watched.appendingPathComponent("a.pdf"))
        let id = try queuedThenSkipped(path)
        _ = try repo.excludeFromUploads(ids: [id])
        try replaceWithLink(path, to: try write("private", to: outside.appendingPathComponent("p.pdf")))
        _ = try repo.allowUploads(ids: [id])

        let uploaded = await upload()

        XCTAssertEqual(uploaded, [])
        XCTAssertEqual(try row().status, .skipped)
    }

    func testRetryingAFileReplacedByALinkDoesNotUploadTheTarget() async throws {
        let path = try write("original", to: watched.appendingPathComponent("a.pdf"))
        let id = try queuedThenSkipped(path)
        try replaceWithLink(path, to: try write("private", to: outside.appendingPathComponent("p.pdf")))
        try repo.retryItem(id: id)

        let uploaded = await upload()

        XCTAssertEqual(uploaded, [])
        XCTAssertEqual(try row().status, .skipped)
    }

    func testAFolderReplacedByALinkDoesNotUploadFromItsTarget() async throws {
        let path = try write("original", to: watched.appendingPathComponent("sub/a.pdf"))
        let id = try queuedThenSkipped(path)
        _ = try write("original", to: outside.appendingPathComponent("a.pdf"))
        try FileManager.default.removeItem(at: watched.appendingPathComponent("sub"))
        try FileManager.default.createSymbolicLink(at: watched.appendingPathComponent("sub"), withDestinationURL: outside)
        try repo.retryItem(id: id)

        let uploaded = await upload()

        XCTAssertEqual(uploaded, [])
        XCTAssertEqual(try row().status, .skipped)
    }

    /// Scans resolve a watch folder that is itself a link, so its files still upload, under either spelling.
    func testALinkedWatchFolderStillUploads() async throws {
        let link = base.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: watched)
        _ = try write("original", to: watched.appendingPathComponent("a.pdf"))
        let path = link.appendingPathComponent("a.pdf").path
        _ = try repo.addFilesWithStatus(
            [ScannedFile(path: path, size: 8, status: .pending, mtime: nil)], bypassDebounce: true)

        let uploaded = await upload(watchPaths: [link.path])

        XCTAssertEqual(uploaded, [path])
    }

    // MARK: - Evidence of an earlier send

    /// A row whose earlier send got no answer, then was skipped by a rule, excluded and allowed again.
    private func sentThenAllowed(reason: String) throws -> String {
        let path = try write("original", to: watched.appendingPathComponent("sent.pdf"))
        _ = try repo.addFile(path, fileSize: 8)
        let id = try row().id
        try repo.setFileHash(id: id, hash: try ChecksumUtility.computeSHA256(path: path))
        try repo.markUploadAttempted(id: id, device: nil, inode: nil)
        try repo.setSkipped(id: id, reason: reason)
        _ = try repo.excludeFromUploads(ids: [id])
        _ = try repo.allowUploads(ids: [id])
        return path
    }

    func testAllowingASentFileAsksByChecksumInsteadOfSendingAgain() async throws {
        for reason in ["Excluded by rule: PDF turned off", "File size 9MB exceeds 1MB limit"] {
            _ = try sentThenAllowed(reason: reason)
            XCTAssertTrue(try row().uploadAttempted)
            let client = MockUploadClient()
            await client.setHashExistsRemotely(true)

            let uploaded = await upload(with: client)

            XCTAssertEqual(uploaded, [], reason)
            XCTAssertEqual(try row().status, .done, reason)
            try repo.deleteUploads(ids: [try row().id])
        }
    }

    func testAllowingARejectedUploadDropsItsEvidence() throws {
        for reason in ["Duplicate (rejected by the server during processing)", "Unsupported file type"] {
            _ = try sentThenAllowed(reason: reason)
            XCTAssertFalse(try row().uploadAttempted, reason)
            try repo.deleteUploads(ids: [try row().id])
        }
    }

    // MARK: - Capacity

    private func fill(excluded: Int) throws {
        try db.sync { handle in
            let sql = """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(excluded))
            INSERT INTO queue (file_path, created_at, updated_at, file_size, status, user_excluded, hidden)
            SELECT '/gone/' || i, 0, 0, 1, 'skipped', 1, 1 FROM n
            """
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        }
    }

    func testExcludedRowsDoNotFillTheQueue() throws {
        try fill(excluded: QueueRepository.maxQueueSize)

        XCTAssertNoThrow(try repo.addFile("/w/new.pdf", fileSize: 1))
        XCTAssertNoThrow(try repo.addFilesWithStatus(
            [ScannedFile(path: "/w/scanned.pdf", size: 1, status: .pending, mtime: 1)]))
        try repo.pruneHistory(limit: 0)
        XCTAssertEqual(try repo.getExcludedUploads().count, QueueRepository.maxQueueSize)
    }

    func testExcludingAFileFreesRoomInAFullQueue() throws {
        try db.sync { handle in
            let sql = """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(QueueRepository.maxQueueSize))
            INSERT INTO queue (file_path, created_at, updated_at, file_size, status)
            SELECT '/failed/' || i, 0, 0, 1, 'skipped' FROM n
            """
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        }
        XCTAssertThrowsError(try repo.addFile("/w/new.pdf", fileSize: 1))
        XCTAssertTrue(repo.notifications.capacity.isFull)

        XCTAssertEqual(try repo.excludeFromUploads(ids: [try row().id]), 1)

        XCTAssertFalse(repo.notifications.capacity.isFull)
        XCTAssertNoThrow(try repo.addFile("/w/new.pdf", fileSize: 1))
    }
}
