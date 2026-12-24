// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// Regression coverage for `SyncEngine.handleUploadError`'s `NetworkError.clientError` branch
/// (`SyncEngine+Confirmation.swift`).
///
/// A 4xx the server itself rejected the bytes for (bad metadata, malformed request, etc.) is
/// written as `status: .failed, nextRetry: nil, incrementRetry: false` — but `retries` is left
/// wherever it already was, almost always still under `maxRetries`. `QueueRepository
/// .claimNextPendingBatch` reclaims any `failed` row with `retries < maxRetries` and
/// `next_retry_at IS NULL`, so a row `handleUploadError` believed was terminal is handed straight
/// back out on the very next cycle, re-uploaded, rejected again, and re-notified — forever.
///
/// Unlike `UploadErrorNotificationTests.testClientErrorIsTerminalWithNoRetry`, this drives a real
/// `CompositeSyncRepository`/`QueueRepository` (not a hand-rolled double whose
/// `claimNextPendingBatch` always hands the same row back regardless of status), so it exercises
/// the actual reclaim SQL the bug lives in.
final class TerminalClientErrorTests: XCTestCase {

    private var db: DatabaseManager!
    private var syncRepo: CompositeSyncRepository!
    private var cacheRepo: CacheRepository!
    private var testDBPath: String!
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        testDBPath = IsolatedRuntime.temporaryDatabasePath()
        db = DatabaseManager(path: testDBPath)
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
        cacheRepo = CacheRepository(dbManager: db)

        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("terminal-client-error-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        db.close()
        try? FileManager.default.removeItem(atPath: testDBPath)
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        syncRepo = nil
        cacheRepo = nil
        tempDir = nil
        try super.tearDownWithError()
    }

    private func write(_ contents: String, to path: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
        // Past `FileEventIntake`'s / the upload-time freshness guard's quiet period so the row is
        // claimable immediately rather than deferred as "still being written".
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: path
        )
    }

    private func makeEngine(client: RejectingUploadClient, notifier: RecordingNotifier, maxRetries: Int = 3) -> SyncEngine {
        let runtimeConfig = makeTestRuntimeConfig(
            watchPaths: [tempDir.path],
            maxRetries: maxRetries,
            notificationsEnabled: true
        )
        return SyncEngine(
            client: client,
            syncRepo: syncRepo,
            cacheRepo: cacheRepo,
            isOpenProvider: { true },
            notifier: notifier,
            runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: MockProgressReporter()
        )
    }

    /// Three sync cycles against a server that always answers with a rejecting 4xx must upload
    /// exactly once (the terminal outcome must not be reclaimed by the next two cycles), leave the
    /// row `.failed`, and notify exactly once — not once per cycle.
    func testRejectedFileIsUploadedOnceAndFailsTerminally() async throws {
        let path = tempDir.appendingPathComponent("rejected.pdf").path
        try write("%PDF-1.4 rejected", to: path)
        _ = try syncRepo.addFile(path, fileSize: 17)

        let client = RejectingUploadClient(error: NetworkError.clientError(422, "Invalid correspondent"))
        let notifier = RecordingNotifier()
        let engine = makeEngine(client: client, notifier: notifier)

        await engine.runOneBatchForTesting()
        await engine.runOneBatchForTesting()
        await engine.runOneBatchForTesting()

        let attempts = await client.uploadCount
        XCTAssertEqual(attempts, 1, "A terminal 4xx must not be re-sent on a later cycle")
        XCTAssertEqual(notifier.failureCount, 1, "The terminal outcome is exactly one notification, not one per cycle")

        let row = try XCTUnwrap(syncRepo.getHistory(limit: 10).first { $0.filePath == path })
        XCTAssertEqual(row.status, .failed, "A rejected upload must stay failed, not be silently dropped")
    }
}

/// A `PaperlessUploading` double whose `upload` always throws the configured error and counts how
/// many times it was actually called — the thing `RecordingRepository`-based tests (whose fake
/// `claimNextPendingBatch` ignores queue state) cannot observe.
actor RejectingUploadClient: PaperlessUploading {
    private let error: Error
    private(set) var uploadCount = 0

    init(error: Error) {
        self.error = error
    }

    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState { .unknown }
    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {}
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    func fetchRemoteTags(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws -> [String: Int] {
        [:]
    }
    nonisolated func computeSHA256(url: URL) throws -> String { try ChecksumUtility.computeSHA256(url: url) }
    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool { false }

    func upload(
        filePath: String,
        routing: SyncRoutingDecision,
        uploadConfig: UploadConfig,
        timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt {
        uploadCount += 1
        throw error
    }
}
