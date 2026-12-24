// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Pins the bounds on confirmation re-parking, checksum-poll hardening, the persisted manifest
/// source URL and the circuit breaker's success rule.
final class ConfirmationRetryBoundTests: XCTestCase {

    private var watchDirectory: URL!

    override func setUpWithError() throws {
        watchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("retry-bound-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let watchDirectory { try? FileManager.default.removeItem(at: watchDirectory) }
        watchDirectory = nil
    }

    private var stale: Double { Date().timeIntervalSince1970 - (UploadConfirmationPolicy.confirmationTimeout + 60) }

    // MARK: - Still waiting never spends a retry

    func testStaleChecksumMissSpendsNoRetry() async throws {
        let repo = try seeded(taskID: nil, hash: "aaa", updatedAt: stale)
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [false])
        await runBatch(repository: repo, client: client)
        let update = try XCTUnwrap(repo.statusUpdates.last)
        XCTAssertEqual(update.status, .pending)
        XCTAssertFalse(update.incrementRetry)
    }

    func testRepeatedStaleIncompleteNeverGoesTerminal() async throws {
        let repo = try seeded(taskID: "t1", hash: nil, updatedAt: stale, retries: 3)
        let client = ReceiptClient(
            receipt: .unverified("x"), taskStates: Array(repeating: .incomplete, count: 10))
        for _ in 0..<10 {
            await runBatch(repository: repo, client: client, maxRetries: 3)
        }
        XCTAssertEqual(repo.statusUpdates.count, 10)
        for update in repo.statusUpdates {
            XCTAssertEqual(update.status, .pending)
            XCTAssertFalse(update.incrementRetry)
        }
    }

    func testFreshIncompleteSpendsNothing() async throws {
        let repo = try seeded(taskID: "t1", hash: nil, updatedAt: Date().timeIntervalSince1970)
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.incomplete])
        await runBatch(repository: repo, client: client)
        XCTAssertTrue(repo.statusUpdates.isEmpty)
    }

    func testStalePollErrorSpendsNoRetry() async throws {
        let repo = try seeded(taskID: "t1", hash: nil, updatedAt: stale)
        let client = ReceiptClient(receipt: .unverified("x"), taskStateError: NetworkError.invalidURL)
        await runBatch(repository: repo, client: client)
        XCTAssertFalse(try XCTUnwrap(repo.statusUpdates.last).incrementRetry)
    }

    func testStaleAuthRejectionSpendsNoRetry() async throws {
        let repo = try seeded(taskID: "t1", hash: nil, updatedAt: stale)
        let client = ReceiptClient(receipt: .unverified("x"), taskStateError: NetworkError.unauthorized)
        await runBatch(repository: repo, client: client)
        XCTAssertFalse(try XCTUnwrap(repo.statusUpdates.last).incrementRetry)
    }

    // MARK: - settleByChecksum hardening

    func testChecksumPollRejectsNonHTTPScheme() async throws {
        let repo = try seeded(taskID: nil, hash: "aaa", updatedAt: stale)
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [true])
        await runBatch(repository: repo, client: client, url: "ftp://example.com")
        let queries = await client.checksumQueries
        XCTAssertTrue(queries.isEmpty, "A non-http URL must never be queried")
        XCTAssertFalse(try XCTUnwrap(repo.statusUpdates.last).incrementRetry)
    }

    func testChecksumPollAuthRejectionSpendsNoRetry() async throws {
        let repo = try seeded(taskID: nil, hash: "aaa", updatedAt: stale)
        let client = ReceiptClient(receipt: .unverified("x"), checksumError: NetworkError.unauthorized)
        let breaker = CircuitBreaker()
        await runBatch(repository: repo, client: client, circuitBreaker: breaker)
        XCTAssertFalse(try XCTUnwrap(repo.statusUpdates.last).incrementRetry)
        let lockout = await breaker.checkAuthLockout()
        XCTAssertNil(lockout)
        let stillToNotify = await breaker.shouldNotifyAuthFailure()
        XCTAssertFalse(stillToNotify, "The rejection must already have been fed to the auth breaker")
    }

    // MARK: - Manifest source URL

    func testManifestSourceURLRoundTripsAndClears() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let cache = CacheRepository(dbManager: db)
        XCTAssertNil(cache.remoteManifestSourceURL())
        try cache.replaceRemoteManifest(checksums: ["c1": 1], sourceURL: "https://a.example")
        XCTAssertEqual(cache.remoteManifestSourceURL(), "https://a.example")
        XCTAssertTrue(cache.isChecksumRemote("c1"))
        try cache.replaceRemoteManifest(checksums: [:])
        XCTAssertNil(cache.remoteManifestSourceURL())
    }

    func testPersistedManifestFromAnotherServerIsDroppedAfterFailedRefresh() async throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let cache = CacheRepository(dbManager: db)
        try cache.replaceRemoteManifest(checksums: ["old-hash": 1], sourceURL: "https://old.example")

        let repo = RecordingRepository(item: queueItem(path: "/tmp/none.pdf"))
        // ftp makes the refresh fail, standing in for an unreachable new server.
        let engine = makeEngine(repo: repo, cache: cache, url: "ftp://new.example", client: ReceiptClient(receipt: .unverified("x")))
        await engine.refreshSnapshotIfStale(syncCfg: config(url: "ftp://new.example"))
        XCTAssertFalse(cache.isChecksumRemote("old-hash"), "The old server's manifest must not drive dedup")
    }

    func testPersistedManifestFromSameServerSurvivesFailedRefresh() async throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let cache = CacheRepository(dbManager: db)
        try cache.replaceRemoteManifest(checksums: ["kept": 1], sourceURL: ManifestSource.identifier(for: "ftp://same.example"))
        let engine = makeEngine(
            repo: RecordingRepository(item: queueItem(path: "/tmp/none.pdf")), cache: cache,
            url: "ftp://same.example", client: ReceiptClient(receipt: .unverified("x"))
        )
        await engine.refreshSnapshotIfStale(syncCfg: config(url: "ftp://same.example"))
        XCTAssertTrue(cache.isChecksumRemote("kept"))
    }

    // MARK: - Circuit breaker

    func testAllSkippedBatchDoesNotResetTheBreaker() async throws {
        let breaker = CircuitBreaker()
        _ = await breaker.recordGlobalFailures(19)
        let engine = makeEngine(
            repo: RecordingRepository(item: queueItem(path: "/tmp/none.pdf")), cache: nil, url: "https://x.example",
            client: ReceiptClient(receipt: .unverified("x")), breaker: breaker
        )
        await engine.recordCycleOutcome(
            failedCount: 0, successCount: 0, syncCfg: config(url: "https://x.example"), notifMode: .both
        )
        let tripped = await breaker.recordGlobalFailures(1)
        XCTAssertTrue(tripped, "A batch with no successes must not clear the failure streak")
    }

    func testBatchWithASuccessResetsTheBreaker() async throws {
        let breaker = CircuitBreaker()
        _ = await breaker.recordGlobalFailures(19)
        let engine = makeEngine(
            repo: RecordingRepository(item: queueItem(path: "/tmp/none.pdf")), cache: nil, url: "https://x.example",
            client: ReceiptClient(receipt: .unverified("x")), breaker: breaker
        )
        await engine.recordCycleOutcome(
            failedCount: 0, successCount: 1, syncCfg: config(url: "https://x.example"), notifMode: .both
        )
        let tripped = await breaker.recordGlobalFailures(1)
        XCTAssertFalse(tripped)
    }

    // MARK: - Helpers

    private func queueItem(path: String, retries: Int = 0) -> QueueItem {
        QueueItem(
            id: 1, filePath: path, status: .pending, retries: retries, lastError: nil, nextRetryAt: nil,
            createdAt: 0, updatedAt: 0, fileSize: 22, skippedReason: nil, fileHash: nil, taskID: nil
        )
    }

    private func seeded(taskID: String?, hash: String?, updatedAt: Double, retries: Int = 0) throws -> RecordingRepository {
        let url = watchDirectory.appendingPathComponent("doc-\(UUID().uuidString).pdf")
        try Data("%PDF-1.4 checksum-test".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path
        )
        let repo = RecordingRepository(item: queueItem(path: url.path))
        repo.claimsPending = false
        repo.seedAwaiting([
            QueueItem(
                id: 1, filePath: url.path, status: .awaitingConfirmation, retries: retries, lastError: nil,
                nextRetryAt: nil, createdAt: updatedAt, updatedAt: updatedAt, fileSize: 22, skippedReason: nil,
                fileHash: hash, taskID: taskID
            )
        ])
        return repo
    }

    private func config(url: String, maxRetries: Int = 3) -> SyncRuntimeConfig {
        let upload = UploadConfig(
            paperlessURL: url, apiToken: "token", username: "", password: "", applyFolderTags: false,
            skipDuplicates: false, correspondentMappings: [:], folderTagRules: [:], filenameTagRules: [:],
            filenameCorrespondentRules: [:], documentTypeRules: [:], postUploadAction: PostUploadAction.moveToArchive.rawValue,
            archiveFolderPath: watchDirectory.path, extraHeaders: [:]
        )
        return SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: maxRetries, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: upload, watchPaths: [watchDirectory.path], exclusionRules: ExclusionRules(),
            networkShouldPause: false, maxConcurrentUploads: 1, enableHashDedup: false,
            enableServerSideDedup: false, correspondentMappings: [:], notificationsEnabled: false,
            notificationMode: "both", pauseOnLowPowerMode: false, pauseOnBattery: false,
            isLowPowerMode: false, isOnBattery: false
        )
    }

    private func makeEngine(
        repo: RecordingRepository, cache: CacheRepository?, url: String, client: ReceiptClient,
        breaker: CircuitBreaker = CircuitBreaker()
    ) -> SyncEngine {
        SyncEngine(
            client: client, syncRepo: repo, cacheRepo: cache.map { $0 as any CacheRepositoryProtocol } ?? repo,
            isOpenProvider: { true }, notifier: SilentNotifier(),
            runtimeConfigProvider: FixedRuntimeConfig(config: config(url: url)),
            progressReporter: SilentProgressReporter(), circuitBreaker: breaker
        )
    }

    private func runBatch(
        repository: RecordingRepository, client: ReceiptClient, url: String = "https://example.com",
        maxRetries: Int = 3, circuitBreaker: CircuitBreaker = CircuitBreaker()
    ) async {
        let engine = makeEngine(repo: repository, cache: nil, url: url, client: client, breaker: circuitBreaker)
        let engineConfig = config(url: url, maxRetries: maxRetries)
        _ = await engine.processAwaitingConfirmations(syncCfg: engineConfig, notifMode: .both)
    }
}
