// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore

/// Cases where the upload switches, History exclusion and older queue rows meet.
final class UploadMergeEdgeTests: XCTestCase {
    private var base: URL!
    private var watched: URL!
    private var archive: URL!
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("merge-edge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        base = URL(fileURLWithPath: FileMonitor.canonicalRoots([base.path])[0])
        watched = base.appendingPathComponent("watched")
        archive = base.appendingPathComponent("archive")
        for name in ["watched", "archive"] {
            let url = base.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        db = DatabaseManager(path: base.appendingPathComponent("queue.db").path)
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        try FileManager.default.removeItem(at: base)
    }

    private func write(_ text: String, _ name: String) throws -> String {
        let url = watched.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        var times = [timeval](repeating: timeval(tv_sec: Int(Date().timeIntervalSince1970) - 600, tv_usec: 0), count: 2)
        XCTAssertEqual(lutimes(url.path, &times), 0)
        return url.path
    }

    private func row() throws -> QueueItem { try XCTUnwrap(try repo.getHistoryIncludingHidden(limit: 1).first) }

    private func scan(_ rules: ExclusionRules = .defaultRules) async {
        await FileScanner().scanDirectory(
            path: watched, exclusions: ExclusionEvaluator(rules: rules, watchRoots: [watched.path]),
            initialStatus: .pending, threshold: nil, repository: repo)
    }

    private func run(_ client: MockUploadClient, serverDedup: Bool = false) async {
        let engine = SyncEngine(
            client: client, syncRepo: repo, cacheRepo: CacheRepository(dbManager: db), isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig(
                uploadConfig: makeTestUploadConfig(
                    postUploadAction: PostUploadAction.moveToArchive.rawValue, archiveFolderPath: archive.path),
                watchPaths: [watched.path], enableHashDedup: true, enableServerSideDedup: serverDedup,
                exclusionRules: .defaultRules)),
            progressReporter: MockProgressReporter())
        for _ in 0..<3 { await engine.runOneBatchForTesting() }
    }

    /// 1.0.3 marked the attempt before its type check threw, so nothing was ever sent.
    private func neverSentRow(_ name: String, reason: String) throws -> (String, Int64) {
        let path = try write("never sent", name)
        _ = try repo.addFile(path, fileSize: 10)
        let id = try row().id
        try repo.setFileHash(id: id, hash: try ChecksumUtility.computeSHA256(path: path))
        try repo.markUploadAttempted(id: id, device: nil, inode: nil)
        try repo.setSkipped(id: id, reason: reason)
        return (path, id)
    }

    private let old = "Unsupported file type: Paperless-ngx rejects 'application/octet-stream'. Please check the file extension."

    func testScanReopeningAnOldUnsupportedRowUploadsItBeforeMovingIt() async throws {
        let (path, _) = try neverSentRow("a.heic", reason: old)
        await scan()
        XCTAssertFalse(try row().uploadAttempted, "nothing was ever sent")
        let client = MockUploadClient()
        await client.setHashExistsRemotely(true)
        await run(client)
        let sent = await client.uploadedPaths
        XCTAssertEqual(sent, [path])
    }

    func testAllowingAnOldUnsupportedRowUploadsItBeforeMovingIt() async throws {
        let (path, id) = try neverSentRow("a.heic", reason: old)
        _ = try repo.excludeFromUploads(ids: [id])
        _ = try repo.allowUploads(ids: [id])
        XCTAssertFalse(try row().uploadAttempted, "nothing was ever sent")
        let client = MockUploadClient()
        await client.setHashExistsRemotely(true)
        await run(client)
        let sent = await client.uploadedPaths
        XCTAssertEqual(sent, [path])
    }

    func testRetryingARejectedDuplicateDropsItsEvidence() throws {
        let (_, id) = try neverSentRow("a.pdf", reason: "Duplicate (rejected by the server during processing)")
        try repo.retryItem(id: id)
        XCTAssertFalse(try row().uploadAttempted, "a checksum match would move the kept original")
    }

    func testFileRestoredAfterSymlinkSkipIsQueuedAgain() async throws {
        let path = try write("original", "a.pdf")
        await scan()
        let aside = base.appendingPathComponent("aside.pdf").path
        try FileManager.default.moveItem(atPath: path, toPath: aside)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: aside)
        await run(MockUploadClient())
        XCTAssertEqual(try row().skippedReason, QueueRepository.symlinkSkipReason)
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.moveItem(atPath: aside, toPath: path)
        await scan()
        let client = MockUploadClient()
        await run(client)
        let sent = await client.uploadedPaths
        XCTAssertEqual(sent, [path], "restored file never uploads")
    }

    private func compare(_ path: String, proposed: ExclusionRules, cutoff: Date? = nil) -> ExclusionComparison {
        var found = ExclusionCandidates()
        _ = found.add(path, newest: Date().addingTimeInterval(-600), limit: 10)
        let facts = ExclusionScanFacts.gather(found, repository: repo, limits: ExclusionScanLimits(cutoff: cutoff))
        return ExclusionTester.compare(
            current: .defaultRules, proposed: proposed, files: found.files, roots: [watched.path], facts: facts)
    }

    func testPreviewDoesNotCountAnUnreadableFileAsUploading() async throws {
        let path = try write("%PDF-1", "a.pdf")
        XCTAssertEqual(chmod(path, 0), 0)
        defer { _ = chmod(path, 0o600) }
        await scan()
        XCTAssertTrue(try repo.getHistoryIncludingHidden(limit: 1).isEmpty, "the scan leaves it out")
        XCTAssertEqual(compare(path, proposed: .defaultRules).includedCount, 0)
    }

    func testPreviewCountsAuthFailedRowsAsQueued() async throws {
        let path = try write("%PDF-1", "a.pdf")
        await scan()
        try repo.setStatus(id: try row().id, status: .failed, error: "Auth failed: 401", nextRetry: nil, incrementRetry: false)
        var off = ExclusionRules.defaultRules
        off.categories.insert(.pdf)
        let result = compare(path, proposed: off, cutoff: Date())
        XCTAssertEqual(result.newlyExcludedInQueue, 1)
        XCTAssertEqual(result.newlyExcludedOlder, 0)
        XCTAssertEqual(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 5).count, 1, "the engine would send it")
    }
}
