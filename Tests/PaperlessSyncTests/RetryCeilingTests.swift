// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// The retry ceiling must be exact: a row that fails its last allowed attempt ends `failed` and
/// notifies once, never stranded as `pending` with `retries == maxRetries` (which the claim guard
/// `retries < maxRetries` can never hand out again). Also covers recovery of rows already stranded.
final class RetryCeilingTests: XCTestCase {

    private var watchDirectory: URL!
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!

    override func setUpWithError() throws {
        watchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("retry-ceiling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
        db = DatabaseManager(path: ":memory:")
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        if let watchDirectory { try? FileManager.default.removeItem(at: watchDirectory) }
        db.close()
        db = nil
        repo = nil
    }

    func testRepeatedUploadFailuresEndFailedAndNotifyOnce() async throws {
        let url = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 ceiling".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path)
        _ = try repo.addFile(url.path, fileSize: 16)

        let notifier = RecordingNotifier()
        let engine = makeEngine(notifier: notifier, maxRetries: 3)

        var finalStatus: QueueStatus?
        for _ in 0..<8 {
            await engine.runOneBatchForTesting()
            let row = try XCTUnwrap(try repo.getHistory(limit: 5).first)
            finalStatus = row.status
            if row.status == .failed { break }
            XCTAssertEqual(row.status, .pending)
            // Skip the backoff so the next batch can claim it.
            try repo.setStatus(
                id: row.id, status: .pending, error: row.lastError,
                nextRetry: Date().timeIntervalSince1970 - 1, incrementRetry: false)
        }
        XCTAssertEqual(finalStatus, .failed, "Row must end failed, not stranded pending")
        XCTAssertEqual(notifier.failureCount, 1)
        let again = try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 5)
        XCTAssertTrue(again.isEmpty, "A failed row must not be re-claimed")
    }

    func testClaimMarksStrandedPendingRowsFailed() throws {
        _ = try repo.addFile("/tmp/stranded.pdf", fileSize: 1)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        // The stranded shape: pending, elapsed next_retry_at, retries > maxRetries.
        for _ in 0..<4 {
            try repo.setStatus(
                id: item.id, status: .pending, error: "boom",
                nextRetry: Date().timeIntervalSince1970 - 1, incrementRetry: true)
        }
        // An unrelated healthy pending row must be left alone and still claimed.
        _ = try repo.addFile("/tmp/healthy.pdf", fileSize: 1)

        let claimed = try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 5)
        XCTAssertEqual(claimed.map(\.filePath), ["/tmp/healthy.pdf"])
        let stranded = try XCTUnwrap(try repo.getHistory(limit: 10).first { $0.id == item.id })
        XCTAssertEqual(stranded.status, .failed)
        XCTAssertEqual(stranded.lastError, "Max retries exceeded")
    }

    /// A file edited while parked must be re-queued with its stored identity refreshed to the new
    /// bytes, so the next upload is not judged against the stale size again.
    func testChangedFileRequeueRefreshesStoredIdentity() async throws {
        let url = watchDirectory.appendingPathComponent("edited.pdf")
        try Data("%PDF-1.4 original".utf8).write(to: url)
        _ = try repo.addFile(url.path, fileSize: 17)
        let claimed = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setFileHash(id: claimed.id, hash: "oldhash")
        try repo.setAwaitingConfirmation(id: claimed.id, taskID: "task-1")
        // Edited after the upload, well before the re-upload.
        let edited = Data("%PDF-1.4 edited and longer".utf8)
        try edited.write(to: url)
        let newMtime = Date().addingTimeInterval(-60)
        try FileManager.default.setAttributes([.modificationDate: newMtime], ofItemAtPath: url.path)

        let engine = makeEngine(notifier: RecordingNotifier(), maxRetries: 3)
        let item = try XCTUnwrap(try repo.fetchAwaitingConfirmation(limit: 5).first)
        let outcome = try await engine.finalizeConfirmedUpload(
            item: item,
            notify: NotificationTarget(filename: "edited.pdf", mode: .both, enabled: false),
            syncCfg: try XCTUnwrap(engineConfig))
        guard case .fileChangedSinceUpload = outcome else { return XCTFail("expected requeue") }

        let row = try XCTUnwrap(try repo.getHistory(limit: 5).first)
        XCTAssertEqual(row.status, .pending)
        XCTAssertEqual(row.fileSize, Int64(edited.count))
        XCTAssertEqual(try XCTUnwrap(row.fileMtime), newMtime.timeIntervalSince1970, accuracy: 1)
        XCTAssertNil(row.taskID)
        XCTAssertNil(row.fileHash)
        let matches = await engine.fileMatchesUploadedIdentity(row)
        XCTAssertTrue(matches, "Stored identity must match the file now on disk")
    }

    // MARK: - maxRetries means N retries after the first attempt

    /// Runs batches (skipping backoff) until the row is `failed`; returns the number of upload attempts.
    private func attemptsUntilFailed(maxRetries: Int) async throws -> (attempts: Int, notifications: Int) {
        let url = watchDirectory.appendingPathComponent("attempts-\(maxRetries).pdf")
        try Data("%PDF-1.4 attempts".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path)
        _ = try repo.addFile(url.path, fileSize: 17)
        let notifier = RecordingNotifier()
        let client = ThrowingClient(error: NetworkError.serverError(500))
        let engine = makeEngine(notifier: notifier, maxRetries: maxRetries, client: client)
        for _ in 0..<(maxRetries + 6) {
            await engine.runOneBatchForTesting()
            let row = try XCTUnwrap(try repo.getHistory(limit: 5).first)
            if row.status == .failed { break }
            try repo.setStatus(
                id: row.id, status: .pending, error: row.lastError,
                nextRetry: Date().timeIntervalSince1970 - 1, incrementRetry: false)
        }
        // Extra batches must not re-attempt a terminal row.
        await engine.runOneBatchForTesting()
        await engine.runOneBatchForTesting()
        return (await client.uploadAttempts, notifier.failureCount)
    }

    func testMaxRetriesZeroAllowsExactlyOneAttempt() async throws {
        let result = try await attemptsUntilFailed(maxRetries: 0)
        XCTAssertEqual(result.attempts, 1)
        XCTAssertEqual(result.notifications, 1)
        let row = try XCTUnwrap(try repo.getHistory(limit: 5).first)
        XCTAssertEqual(row.status, .failed)
    }

    func testMaxRetriesThreeAllowsExactlyFourAttempts() async throws {
        let result = try await attemptsUntilFailed(maxRetries: 3)
        XCTAssertEqual(result.attempts, 4)
        XCTAssertEqual(result.notifications, 1)
    }

    /// A row re-queued by `deferWithoutRetry` (retries 0, non-NULL next_retry_at) stays claimable at maxRetries 0.
    func testDeferredRowIsClaimableWhenMaxRetriesIsZero() throws {
        _ = try repo.addFile("/tmp/deferred-zero.pdf", fileSize: 1)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 0, limit: 1).first)
        try repo.deferWithoutRetry(
            id: item.id, until: Date().addingTimeInterval(-1), freshFileSize: 1, freshFileMtime: nil,
            clearFileIdentity: false)
        let claimed = try repo.claimNextPendingBatch(debounce: 0, maxRetries: 0, limit: 1)
        XCTAssertEqual(claimed.first?.id, item.id)
        let row = try XCTUnwrap(try repo.getHistory(limit: 5).first)
        XCTAssertEqual(row.status, .processing)
    }

    private func assertTerminalFailureNotReclaimed(maxRetries: Int) throws {
        _ = try repo.addFile("/tmp/terminal-\(maxRetries).pdf", fileSize: 1)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: maxRetries, limit: 1).first)
        try repo.setTerminalFailure(id: item.id, error: "400 rejected")
        let again = try repo.claimNextPendingBatch(debounce: 0, maxRetries: maxRetries, limit: 5)
        XCTAssertTrue(again.isEmpty, "terminal row reclaimed at maxRetries \(maxRetries)")
    }

    func testTerminalFailureIsNeverReclaimedAtZero() throws { try assertTerminalFailureNotReclaimed(maxRetries: 0) }
    func testTerminalFailureIsNeverReclaimedAtThree() throws { try assertTerminalFailureNotReclaimed(maxRetries: 3) }

    private var engineConfig: SyncRuntimeConfig?

    private func makeEngine(
        notifier: RecordingNotifier, maxRetries: Int,
        client: ThrowingClient = ThrowingClient(error: NetworkError.serverError(500))
    ) -> SyncEngine {
        let uploadConfig = UploadConfig(
            paperlessURL: "https://example.com", apiToken: "token", username: "", password: "",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
            folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
            documentTypeRules: [:], postUploadAction: PostUploadAction.keep.rawValue,
            archiveFolderPath: "", extraHeaders: [:])
        let cfg = SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: maxRetries, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: uploadConfig, watchPaths: [watchDirectory.path], exclusionRules: ExclusionRules(),
            networkShouldPause: false, maxConcurrentUploads: 1, enableHashDedup: false,
            enableServerSideDedup: false, correspondentMappings: [:], notificationsEnabled: true,
            notificationMode: "both", pauseOnLowPowerMode: false, pauseOnBattery: false,
            isLowPowerMode: false, isOnBattery: false)
        engineConfig = cfg
        return SyncEngine(
            client: client,
            syncRepo: repo, cacheRepo: CacheRepository(dbManager: db), isOpenProvider: { true }, notifier: notifier,
            runtimeConfigProvider: FixedRuntimeConfig(config: cfg),
            progressReporter: SilentProgressReporter())
    }
}
