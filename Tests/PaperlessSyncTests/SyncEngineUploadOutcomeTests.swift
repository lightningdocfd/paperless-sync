import Foundation
import XCTest

@testable import PaperlessSyncCore

/// Audit wave 1: exclusion re-check before upload, edited-file requeue on a failure verdict,
/// breaker reset on accepted uploads, and the identity re-check before a destructive action.
final class SyncEngineUploadOutcomeTests: XCTestCase {
    private var root: URL!
    private var watchDirectory: URL!
    private var archiveDirectory: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-wave1-\(UUID().uuidString)", isDirectory: true)
        watchDirectory = root.appendingPathComponent("watch", isDirectory: true)
        archiveDirectory = root.appendingPathComponent("archive", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
    }

    private let notify = NotificationTarget(filename: "doc.pdf", mode: .both, enabled: false)
    private var stale: Double { Date().timeIntervalSince1970 - (UploadConfirmationPolicy.confirmationTimeout + 60) }

    // MARK: - PS-03 exclusion re-check

    func testExcludedFileIsSkippedWithReasonAndNeverUploaded() async throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let repo = CompositeSyncRepository(dbManager: db)
        let file = watchDirectory.appendingPathComponent("bundle.zip")
        try Data("zip-bytes".utf8).write(to: file)
        _ = try repo.addFile(file.path, fileSize: 9)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        let client = ReceiptClient(receipt: .unverified("x"))
        let rules = ExclusionRules(categories: [.archives])
        let engine = makeEngine(repo: repo, cache: CacheRepository(dbManager: db), client: client)

        let result = await engine.processItem(
            item, maxFileSizeBytes: 0, maxRetries: 3, showProgress: false,
            uploadCfg: uploadConfig(action: .keep), watchPaths: [watchDirectory.path],
            exclusions: ExclusionEvaluator(rules: rules, watchRoots: [watchDirectory.path]),
            enableHashDedup: false, enableServerSideDedup: false, correspondentMappings: [:],
            notificationsEnabled: false, notifMode: .both
        )

        guard case .skipped(let reason) = result else { return XCTFail("expected skipped, got \(result)") }
        XCTAssertTrue(reason.contains("Excluded"), reason)
        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0)
        let row = try XCTUnwrap(try repo.getHistory(limit: 10).first { $0.id == item.id })
        XCTAssertEqual(row.status, .skipped)
        XCTAssertEqual(row.skippedReason, reason)
    }

    // MARK: - PS-12 upload marker

    func testUploadMarksTheRowAsAttemptedBeforeThePost() async throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let repo = CompositeSyncRepository(dbManager: db)
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 marked".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: file.path)
        _ = try repo.addFile(file.path, fileSize: 15)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        XCTAssertFalse(item.uploadAttempted)
        let client = ReceiptClient(receipt: UploadReceipt(taskID: nil, confirmation: .confirmed(documentID: 9)))
        let engine = makeEngine(repo: repo, cache: CacheRepository(dbManager: db), client: client)

        _ = await engine.processItem(
            item, maxFileSizeBytes: 0, maxRetries: 3, showProgress: false,
            uploadCfg: uploadConfig(action: .keep), watchPaths: [watchDirectory.path],
            exclusions: ExclusionEvaluator(rules: ExclusionRules(), watchRoots: [watchDirectory.path]),
            enableHashDedup: false, enableServerSideDedup: false, correspondentMappings: [:],
            notificationsEnabled: false, notifMode: .both
        )

        let row = try XCTUnwrap(try repo.getHistory(limit: 10).first { $0.id == item.id })
        XCTAssertTrue(row.uploadAttempted)
    }

    // MARK: - PS-04 edited file on a failure verdict

    func testFailureVerdictForAnEditedFileRequeuesWithoutSpendingARetry() async throws {
        let repo = try seededAwaiting(editedSinceUpload: true, updatedAt: Date().timeIntervalSince1970)
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.failure(message: "consume failed")])
        let engine = makeEngine(repo: repo, cache: nil, client: client)

        _ = await engine.processAwaitingConfirmations(syncCfg: runtimeConfig(maxRetries: 3), notifMode: .both)

        XCTAssertEqual(repo.deferrals.count, 1, "an edited file must be re-queued for fresh judgement")
        XCTAssertEqual(repo.deferrals.first?.clearFileIdentity, true)
        XCTAssertFalse(repo.statusUpdates.contains { $0.incrementRetry }, "no retry may be spent")
    }

    func testExpiredUnknownVerdictForAnEditedFileRequeuesWithoutSpendingARetry() async throws {
        let repo = try seededAwaiting(editedSinceUpload: true, updatedAt: stale)
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.unknown])
        let engine = makeEngine(repo: repo, cache: nil, client: client)

        _ = await engine.processAwaitingConfirmations(syncCfg: runtimeConfig(maxRetries: 3), notifMode: .both)

        XCTAssertEqual(repo.deferrals.count, 1)
        XCTAssertFalse(repo.statusUpdates.contains { $0.incrementRetry })
    }

    func testFailureVerdictForAnUntouchedFileStillSpendsARetry() async throws {
        let repo = try seededAwaiting(editedSinceUpload: false, updatedAt: Date().timeIntervalSince1970)
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.failure(message: "consume failed")])
        let engine = makeEngine(repo: repo, cache: nil, client: client)

        _ = await engine.processAwaitingConfirmations(syncCfg: runtimeConfig(maxRetries: 3), notifMode: .both)

        XCTAssertTrue(repo.deferrals.isEmpty)
        XCTAssertTrue(repo.statusUpdates.contains { $0.incrementRetry })
    }

    // MARK: - PS-15 breaker

    func testFailuresInterleavedWithAcceptedUploadsNeverTripTheBreaker() async throws {
        let breaker = CircuitBreaker()
        let repo = RecordingRepository(item: queueItem(path: "/tmp/none.pdf"))
        let engine = makeEngine(repo: repo, cache: nil, client: ReceiptClient(receipt: .unverified("x")), breaker: breaker)
        let cfg = runtimeConfig(maxRetries: 3)
        for _ in 0..<6 {
            await engine.recordCycleOutcome(failedCount: 10, successCount: 1, syncCfg: cfg, notifMode: .both)
        }
        let paused = await engine.pauseManager.isPausedByBreaker
        XCTAssertFalse(paused, "a cycle with a server-accepted upload breaks the failure streak")
    }

    func testFailuresWithNoSuccessStillTripTheBreaker() async throws {
        let breaker = CircuitBreaker()
        let repo = RecordingRepository(item: queueItem(path: "/tmp/none.pdf"))
        let engine = makeEngine(repo: repo, cache: nil, client: ReceiptClient(receipt: .unverified("x")), breaker: breaker)
        let cfg = runtimeConfig(maxRetries: 3)
        for _ in 0..<2 {
            await engine.recordCycleOutcome(failedCount: 10, successCount: 0, syncCfg: cfg, notifMode: .both)
        }
        let paused = await engine.pauseManager.isPausedByBreaker
        XCTAssertTrue(paused)
    }

    func testParkingAnAcceptedUploadReportsAccepted() async throws {
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 accepted".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: file.path)
        let item = queueItem(path: file.path, fileSize: 17)
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: UploadReceipt(taskID: "task-1", confirmation: .unverified(reason: "queued")))
        let engine = makeEngine(repo: repo, cache: nil, client: client)

        let result = await engine.processItem(
            item, maxFileSizeBytes: 0, maxRetries: 3, showProgress: false,
            uploadCfg: uploadConfig(action: .moveToArchive), watchPaths: [watchDirectory.path],
            exclusions: ExclusionEvaluator(rules: ExclusionRules(), watchRoots: [watchDirectory.path]),
            enableHashDedup: false, enableServerSideDedup: false, correspondentMappings: [:],
            notificationsEnabled: false, notifMode: .both
        )

        guard case .accepted = result else { return XCTFail("expected accepted, got \(result)") }
    }

    // MARK: - PS-01 identity re-check before the destructive action

    func testFileReplacedBeforeTheActionIsNotMovedAndIsRequeued() async throws {
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 original".utf8).write(to: file)
        let mtime = Date().addingTimeInterval(-30)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        let item = queueItem(path: file.path, fileSize: 17, mtime: mtime.timeIntervalSince1970)
        let repo = RecordingRepository(item: item)
        let replacement = root.appendingPathComponent("replacement.pdf")
        repo.onSetStatus = { status in
            guard status == .done else { return }
            // A different file with the same size and mtime lands on the path (new inode).
            try? Data("%PDF-1.4 REPLACED".utf8).write(to: replacement)
            try? FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: replacement.path)
            _ = try? FileManager.default.replaceItemAt(file, withItemAt: replacement)
        }
        let engine = makeEngine(repo: repo, cache: nil, client: ReceiptClient(receipt: .unverified("x")))

        try await engine.closeOutAsDone(
            item: item, notify: notify,
            context: SyncEngine.PostUploadContext(
                uploadCfg: uploadConfig(action: .moveToArchive), watchPaths: [watchDirectory.path]),
            documentID: nil, mode: .confirmedRow
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the new file must not be archived")
        XCTAssertEqual(repo.deferrals.count, 1, "the replacement is re-queued to be judged fresh")
        XCTAssertEqual(repo.deferrals.first?.clearFileIdentity, true)
    }

    func testUntouchedFileStillRunsTheAction() async throws {
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 original".utf8).write(to: file)
        let mtime = Date().addingTimeInterval(-30)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        let item = queueItem(path: file.path, fileSize: 17, mtime: mtime.timeIntervalSince1970)
        let repo = RecordingRepository(item: item)
        let engine = makeEngine(repo: repo, cache: nil, client: ReceiptClient(receipt: .unverified("x")))

        try await engine.closeOutAsDone(
            item: item, notify: notify,
            context: SyncEngine.PostUploadContext(
                uploadCfg: uploadConfig(action: .moveToArchive), watchPaths: [watchDirectory.path]),
            documentID: nil, mode: .confirmedRow
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(repo.deferrals.isEmpty)
    }

    // MARK: - Harness

    private func queueItem(
        path: String, fileSize: Int64 = 22, mtime: Double? = nil, uploadAttempted: Bool = false,
        device: Int64? = nil, inode: Int64? = nil, hash: String? = nil, taskID: String? = nil
    ) -> QueueItem {
        QueueItem(
            id: 1, filePath: path, status: .pending, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: 0, updatedAt: 0, fileSize: fileSize, skippedReason: nil, fileHash: hash, taskID: taskID,
            fileMtime: mtime, uploadAttempted: uploadAttempted, uploadedDevice: device, uploadedInode: inode
        )
    }

    private func seededAwaiting(editedSinceUpload: Bool, updatedAt: Double) throws -> RecordingRepository {
        let file = watchDirectory.appendingPathComponent("doc-\(UUID().uuidString).pdf")
        try Data("%PDF-1.4 checksum-test".utf8).write(to: file)
        let actual = Date().addingTimeInterval(-60)
        try FileManager.default.setAttributes([.modificationDate: actual], ofItemAtPath: file.path)
        let storedMtime = editedSinceUpload ? actual.timeIntervalSince1970 - 500 : actual.timeIntervalSince1970
        let repo = RecordingRepository(item: queueItem(path: file.path))
        repo.claimsPending = false
        repo.seedAwaiting([
            QueueItem(
                id: 1, filePath: file.path, status: .awaitingConfirmation, retries: 0, lastError: nil,
                nextRetryAt: nil, createdAt: updatedAt, updatedAt: updatedAt, fileSize: 22, skippedReason: nil,
                fileHash: nil, taskID: "t1", fileMtime: storedMtime
            )
        ])
        return repo
    }

    private func uploadConfig(action: PostUploadAction) -> UploadConfig {
        UploadConfig(
            paperlessURL: "https://example.com", apiToken: "token", username: "", password: "",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:], folderTagRules: [:],
            filenameTagRules: [:], filenameCorrespondentRules: [:], documentTypeRules: [:],
            postUploadAction: action.rawValue, archiveFolderPath: archiveDirectory.path, extraHeaders: [:]
        )
    }

    private func runtimeConfig(maxRetries: Int) -> SyncRuntimeConfig {
        SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: maxRetries, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: uploadConfig(action: .moveToArchive), watchPaths: [watchDirectory.path],
            exclusionRules: ExclusionRules(), networkShouldPause: false, maxConcurrentUploads: 1,
            enableHashDedup: false, enableServerSideDedup: false, correspondentMappings: [:],
            notificationsEnabled: false, notificationMode: "both", pauseOnLowPowerMode: false,
            pauseOnBattery: false, isLowPowerMode: false, isOnBattery: false
        )
    }

    private func makeEngine(
        repo: any SyncRepositoryProtocol, cache: (any CacheRepositoryProtocol)?, client: ReceiptClient,
        breaker: CircuitBreaker = CircuitBreaker()
    ) -> SyncEngine {
        let cacheRepo: any CacheRepositoryProtocol
        if let cache { cacheRepo = cache } else if let both = repo as? any CacheRepositoryProtocol { cacheRepo = both } else {
            preconditionFailure("a repository without a cache needs an explicit cache")
        }
        return SyncEngine(
            client: client, syncRepo: repo, cacheRepo: cacheRepo, isOpenProvider: { true },
            notifier: SilentNotifier(), runtimeConfigProvider: FixedRuntimeConfig(config: runtimeConfig(maxRetries: 3)),
            progressReporter: SilentProgressReporter(), circuitBreaker: breaker
        )
    }
}

extension SyncEngineUploadOutcomeTests {
    // MARK: - Review follow-ups

    func testRowThatAlreadyUploadedIsNotSkippedForExclusion() async throws {
        let file = watchDirectory.appendingPathComponent("bundle.zip")
        try Data("zip-bytes".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: file.path)
        let item = queueItem(path: file.path, fileSize: 9, uploadAttempted: true, hash: "abc")
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [true])
        let engine = makeEngine(repo: repo, cache: nil, client: client)

        _ = await engine.processItem(
            item, maxFileSizeBytes: 0, maxRetries: 3, showProgress: false,
            uploadCfg: uploadConfig(action: .keep), watchPaths: [watchDirectory.path],
            exclusions: ExclusionEvaluator(rules: ExclusionRules(categories: [.archives]), watchRoots: [watchDirectory.path]),
            enableHashDedup: false, enableServerSideDedup: false, correspondentMappings: [:],
            notificationsEnabled: false, notifMode: .both
        )

        XCTAssertFalse(repo.statusUpdates.contains { $0.status == .skipped }, "an uploaded row must reach the checksum path")
        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0)
    }

    func testExcludedRowWhoseTaskFailedIsSkippedNotReposted() async throws {
        let file = watchDirectory.appendingPathComponent("bundle.zip")
        try Data("zip-bytes".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: file.path)
        let item = queueItem(path: file.path, fileSize: 9, uploadAttempted: true, hash: nil, taskID: "task-dead")
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.failure(message: "consume failed")])
        let engine = makeEngine(repo: repo, cache: nil, client: client)

        _ = await engine.processItem(
            item, maxFileSizeBytes: 0, maxRetries: 3, showProgress: false,
            uploadCfg: uploadConfig(action: .keep), watchPaths: [watchDirectory.path],
            exclusions: ExclusionEvaluator(rules: ExclusionRules(categories: [.archives]), watchRoots: [watchDirectory.path]),
            enableHashDedup: false, enableServerSideDedup: false, correspondentMappings: [:],
            notificationsEnabled: false, notifMode: .both
        )

        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0, "an excluded file must not be re-posted after its consume task died")
        XCTAssertTrue(repo.statusUpdates.contains { $0.status == .skipped }, "the row must be recorded as skipped")
    }

    func testFailureVerdictForAnEditedFileCountsAsSkippedNotFailed() async throws {
        let repo = try seededAwaiting(editedSinceUpload: true, updatedAt: Date().timeIntervalSince1970)
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.failure(message: "consume failed")])
        let engine = makeEngine(repo: repo, cache: nil, client: client)

        let batch = await engine.processAwaitingConfirmations(syncCfg: runtimeConfig(maxRetries: 3), notifMode: .both)

        XCTAssertEqual(batch.failed, 0)
        XCTAssertEqual(batch.skipped, 1)
    }

    func testFileVanishedBeforeTheActionSkipsTheActionButStaysDone() async throws {
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 original".utf8).write(to: file)
        let mtime = Date().addingTimeInterval(-30)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        let item = queueItem(path: file.path, fileSize: 17, mtime: mtime.timeIntervalSince1970)
        let repo = RecordingRepository(item: item)
        repo.onSetStatus = { status in
            if status == .done { try? FileManager.default.removeItem(at: file) }
        }
        let engine = makeEngine(repo: repo, cache: nil, client: ReceiptClient(receipt: .unverified("x")))

        try await engine.closeOutAsDone(
            item: item, notify: notify,
            context: SyncEngine.PostUploadContext(
                uploadCfg: uploadConfig(action: .moveToArchive), watchPaths: [watchDirectory.path]),
            documentID: nil, mode: .confirmedRow
        )

        XCTAssertEqual(repo.statusUpdates.filter { $0.status == .done }.count, 1, "no second write recording an action failure")
        XCTAssertTrue(repo.statusUpdates.allSatisfy { $0.note == nil })
        XCTAssertTrue(repo.deferrals.isEmpty)
    }

    func testReplacementWithIdenticalSizeAndMtimeIsDetectedFromTheStoredIdentity() async throws {
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 original".utf8).write(to: file)
        let mtime = Date().addingTimeInterval(-30)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        let original = try XCTUnwrap(SyncEngine.fileIdentity(atPath: file.path))
        let replacement = root.appendingPathComponent("replacement.pdf")
        try Data("%PDF-1.4 REPLACED".utf8).write(to: replacement)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: replacement.path)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: replacement)
        let item = queueItem(
            path: file.path, fileSize: 17, mtime: mtime.timeIntervalSince1970,
            device: original.deviceToken, inode: Int64(truncatingIfNeeded: original.fileID)
        )
        let repo = RecordingRepository(item: item)
        let engine = makeEngine(repo: repo, cache: nil, client: ReceiptClient(receipt: .unverified("x")))

        let state = await engine.uploadedIdentityState(item)
        XCTAssertEqual(state, .changed)
        try await engine.closeOutAsDone(
            item: item, notify: notify,
            context: SyncEngine.PostUploadContext(
                uploadCfg: uploadConfig(action: .moveToArchive), watchPaths: [watchDirectory.path]),
            documentID: nil, mode: .confirmedRow
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the replacement must not be archived")
        XCTAssertEqual(repo.deferrals.count, 1)
    }

    func testRowWithoutStoredIdentityFallsBackToSizeAndMtime() async throws {
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 original".utf8).write(to: file)
        let mtime = Date().addingTimeInterval(-30)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        let item = queueItem(path: file.path, fileSize: 17, mtime: mtime.timeIntervalSince1970)
        let engine = makeEngine(
            repo: RecordingRepository(item: item), cache: nil, client: ReceiptClient(receipt: .unverified("x")))
        let state = await engine.uploadedIdentityState(item)
        XCTAssertEqual(state, .matches)
    }
}

extension SyncEngineUploadOutcomeTests {
    // MARK: - Exclusion and size limit after the resume paths

    private func process(
        _ item: QueueItem, repo: RecordingRepository, client: ReceiptClient, maxSize: Int64 = 0, excluded: Bool = false
    ) async -> SyncEngine.SyncItemResult {
        let engine = makeEngine(repo: repo, cache: nil, client: client)
        let rules = excluded ? ExclusionRules(categories: [.archives]) : ExclusionRules()
        return await engine.processItem(
            item, maxFileSizeBytes: maxSize, maxRetries: 3, showProgress: false,
            uploadCfg: uploadConfig(action: .keep), watchPaths: [watchDirectory.path],
            exclusions: ExclusionEvaluator(rules: rules, watchRoots: [watchDirectory.path]),
            enableHashDedup: false, enableServerSideDedup: false, correspondentMappings: [:],
            notificationsEnabled: false, notifMode: .both
        )
    }

    private func zipFile(named name: String = "bundle.zip") throws -> URL {
        let file = watchDirectory.appendingPathComponent(name)
        try Data("zip-bytes".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: file.path)
        return file
    }

    func testAttemptedExcludedRowWithNoServerCopyIsSkippedNotUploaded() async throws {
        let file = try zipFile()
        let item = queueItem(path: file.path, fileSize: 9, uploadAttempted: true, hash: "abc")
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [false])

        let result = await process(item, repo: repo, client: client, excluded: true)

        guard case .skipped(let reason) = result else { return XCTFail("expected skipped, got \(result)") }
        XCTAssertTrue(reason.contains("Excluded"), reason)
        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0)
    }

    func testTaskHoldingExcludedRowIsNeverSkippedByTheExclusionRecheck() async throws {
        let file = try zipFile()
        let item = queueItem(path: file.path, fileSize: 9, uploadAttempted: true, taskID: "t1")
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.success(documentID: 5)])

        _ = await process(item, repo: repo, client: client, excluded: true)

        XCTAssertFalse(repo.statusUpdates.contains { $0.status == .skipped })
    }

    func testAttemptedOversizedRowIsResolvedByChecksumBeforeTheSizeLimit() async throws {
        let file = try zipFile()
        let item = queueItem(path: file.path, fileSize: 9, uploadAttempted: true, hash: "abc")
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [true])

        _ = await process(item, repo: repo, client: client, maxSize: 5)

        XCTAssertFalse(repo.statusUpdates.contains { $0.status == .skipped }, "the server already holds this upload")
        XCTAssertTrue(repo.statusUpdates.contains { $0.status == .done })
    }

    func testTaskHoldingOversizedRowIsResolvedBeforeTheSizeLimit() async throws {
        let file = try zipFile()
        let item = queueItem(path: file.path, fileSize: 9, uploadAttempted: true, taskID: "t1")
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.success(documentID: 5)])

        _ = await process(item, repo: repo, client: client, maxSize: 5)

        XCTAssertFalse(repo.statusUpdates.contains { $0.status == .skipped }, "setSkipped would drop the task id")
        XCTAssertTrue(repo.statusUpdates.contains { $0.status == .done })
    }

    func testAttemptedOversizedRowWithNoServerCopyIsSkippedAfterTheResumeChecks() async throws {
        let file = try zipFile(named: "large.pdf") // A type the app uploads, so only the size limit applies.
        let item = queueItem(path: file.path, fileSize: 9, uploadAttempted: true, hash: "abc")
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [false])

        let result = await process(item, repo: repo, client: client, maxSize: 5)

        guard case .skipped(let reason) = result else { return XCTFail("expected skipped, got \(result)") }
        XCTAssertTrue(reason.contains("exceeds"), reason)
        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0)
    }

    // MARK: - Close-out verifies the verified snapshot

    private func closeOut(_ item: QueueItem, repo: RecordingRepository, action: PostUploadAction = .moveToArchive) async throws {
        let engine = makeEngine(repo: repo, cache: nil, client: ReceiptClient(receipt: .unverified("x")))
        try await engine.closeOutAsDone(
            item: item, notify: notify,
            context: SyncEngine.PostUploadContext(uploadCfg: uploadConfig(action: action), watchPaths: [watchDirectory.path]),
            documentID: nil, mode: .confirmedRow
        )
    }

    func testInPlaceWriteBeforeCloseOutIsNotTrashed() async throws {
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 original".utf8).write(to: file)
        let mtime = Date().addingTimeInterval(-30)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        let identity = try XCTUnwrap(SyncEngine.fileIdentity(atPath: file.path))
        let item = queueItem(
            path: file.path, fileSize: 17, mtime: mtime.timeIntervalSince1970,
            device: identity.deviceToken, inode: Int64(truncatingIfNeeded: identity.fileID))
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(" plus an in-place edit".utf8))
        try handle.close()
        let repo = RecordingRepository(item: item)

        try await closeOut(item, repo: repo)

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the edited file must not be archived")
        XCTAssertEqual(repo.deferrals.count, 1)
    }

    func testNullIdentityRowWithChangedContentIsRequeuedByHash() async throws {
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 original".utf8).write(to: file)
        let originalHash = try ChecksumUtility.computeSHA256(url: file)
        let mtime = Date().addingTimeInterval(-30)
        try Data("%PDF-1.4 REPLACED".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        let item = queueItem(path: file.path, fileSize: 17, mtime: mtime.timeIntervalSince1970, hash: originalHash)
        let repo = RecordingRepository(item: item)

        try await closeOut(item, repo: repo)

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(repo.deferrals.count, 1)
    }

    func testNullIdentityRowWithMatchingHashStillRunsTheAction() async throws {
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 original".utf8).write(to: file)
        let hash = try ChecksumUtility.computeSHA256(url: file)
        let mtime = Date().addingTimeInterval(-30)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        let item = queueItem(path: file.path, fileSize: 17, mtime: mtime.timeIntervalSince1970, hash: hash)
        let repo = RecordingRepository(item: item)

        try await closeOut(item, repo: repo)

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(repo.deferrals.isEmpty)
    }

    // MARK: - Volume-aware device comparison

    func testRemountedVolumeWithANewDeviceNumberStillMatches() async throws {
        let file = watchDirectory.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 original".utf8).write(to: file)
        let mtime = Date().addingTimeInterval(-30)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
        let stored = try XCTUnwrap(SyncEngine.fileIdentity(atPath: file.path, volumeUUID: { _ in "VOL-A" }))
        let item = queueItem(
            path: file.path, fileSize: 17, mtime: mtime.timeIntervalSince1970,
            device: stored.deviceToken, inode: Int64(truncatingIfNeeded: stored.fileID))
        let engine = makeEngine(repo: RecordingRepository(item: item), cache: nil, client: ReceiptClient(receipt: .unverified("x")))

        let sameVolume = await engine.uploadedIdentityState(item, volumeUUID: { _ in "VOL-A" })
        let otherVolume = await engine.uploadedIdentityState(item, volumeUUID: { _ in "VOL-B" })
        let unknownVolume = await engine.uploadedIdentityState(item, volumeUUID: { _ in nil })

        XCTAssertEqual(sameVolume, .matches)
        XCTAssertEqual(otherVolume, .changed)
        XCTAssertEqual(unknownVolume, .matches, "an unavailable volume id leaves the inode as the identity")
    }

    func testDeviceTokenComparisonRules() {
        let volumeToken = SyncEngine.deviceToken(device: 5, volumeUUID: "VOL-A")
        XCTAssertLessThan(volumeToken, 0)
        XCTAssertTrue(SyncEngine.deviceTokenMatches(stored: volumeToken, current: SyncEngine.deviceToken(device: 99, volumeUUID: "VOL-A")))
        XCTAssertFalse(SyncEngine.deviceTokenMatches(stored: volumeToken, current: SyncEngine.deviceToken(device: 5, volumeUUID: "VOL-B")))
        XCTAssertTrue(SyncEngine.deviceTokenMatches(stored: volumeToken, current: 99))
        XCTAssertTrue(SyncEngine.deviceTokenMatches(stored: 5, current: 5))
        XCTAssertFalse(SyncEngine.deviceTokenMatches(stored: 5, current: 6))
        XCTAssertTrue(SyncEngine.deviceTokenMatches(stored: 5, current: SyncEngine.deviceToken(device: 6, volumeUUID: "VOL-A")))
    }
}
