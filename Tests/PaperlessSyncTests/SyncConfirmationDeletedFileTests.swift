// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Scripted server for the sync confirmation tests: every answer is configurable and uploads are counted.
actor R3Client: PaperlessUploading {
    var taskResult: Result<PaperlessTaskState, Error> = .success(.incomplete)
    var hashResult: Result<(exists: Bool, documentID: Int?), Error> = .success((false, nil))
    var receipt = UploadReceipt(taskID: "r3-task", confirmation: .confirmed(documentID: 7))
    var onUpload: (@Sendable () -> Void)?
    var cancelCallerOnPoll = false
    var uploadError: Error?
    var cancelCallerOnUpload = false
    private(set) var uploads = 0

    func setUploadError(_ value: Error?, cancelCaller: Bool) {
        uploadError = value
        cancelCallerOnUpload = cancelCaller
    }
    func setCancelCallerOnPoll(_ value: Bool) { cancelCallerOnPoll = value }

    func setTaskResult(_ value: Result<PaperlessTaskState, Error>) { taskResult = value }
    func setHashResult(_ value: Result<(exists: Bool, documentID: Int?), Error>) { hashResult = value }
    func setOnUpload(_ value: (@Sendable () -> Void)?) { onUpload = value }

    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState {
        if cancelCallerOnPoll { withUnsafeCurrentTask { $0?.cancel() } }
        return try taskResult.get()
    }
    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {}
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    func fetchRemoteTags(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    nonisolated func computeSHA256(url: URL) throws -> String { try ChecksumUtility.computeSHA256(url: url) }
    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool {
        false
    }
    func findDocumentByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> (exists: Bool, documentID: Int?) {
        try hashResult.get()
    }
    func upload(
        filePath: String, routing: SyncRoutingDecision, uploadConfig: UploadConfig,
        timeout: TimeInterval?, progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt {
        uploads += 1
        onUpload?()
        if cancelCallerOnUpload { withUnsafeCurrentTask { $0?.cancel() } }
        if let uploadError { throw uploadError }
        return receipt
    }
}

// swiftlint:disable:next type_body_length
final class SyncConfirmationDeletedFileTests: XCTestCase {
    private var dir: URL!
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!
    private var config: SyncRuntimeConfig!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r3-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = DatabaseManager(path: ":memory:")
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        db.close()
    }

    private func makeEngine(
        client: R3Client, action: PostUploadAction = .keep, hashDedup: Bool = false
    ) -> SyncEngine {
        let upload = UploadConfig(
            paperlessURL: "https://example.com", apiToken: "token", username: "", password: "",
            applyFolderTags: false, skipDuplicates: hashDedup, correspondentMappings: [:],
            folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
            documentTypeRules: [:], postUploadAction: action.rawValue,
            archiveFolderPath: "", extraHeaders: [:])
        config = SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 3, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: upload, watchPaths: [dir.path], exclusionRules: ExclusionRules(),
            networkShouldPause: false, maxConcurrentUploads: 1, enableHashDedup: hashDedup,
            enableServerSideDedup: false, correspondentMappings: [:], notificationsEnabled: false,
            notificationMode: "both", pauseOnLowPowerMode: false, pauseOnBattery: false,
            isLowPowerMode: false, isOnBattery: false)
        return SyncEngine(
            client: client, syncRepo: repo, cacheRepo: CacheRepository(dbManager: db), isOpenProvider: { true },
            notifier: SilentNotifier(), runtimeConfigProvider: FixedRuntimeConfig(config: config),
            progressReporter: SilentProgressReporter())
    }

    /// Writes an old-enough file and queues it.
    private func queueFile(_ name: String, content: String = "%PDF-1.4 r3", claim: Bool = true) throws -> (URL, QueueItem) {
        let url = dir.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: url.path)
        _ = try repo.addFile(url.path, fileSize: Int64(content.utf8.count))
        if !claim {
            return (url, try XCTUnwrap(try repo.getHistory(limit: 50).first { $0.filePath == url.path }))
        }
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        return (url, item)
    }

    private func row(_ id: Int64) throws -> QueueItem {
        try XCTUnwrap(try repo.getHistory(limit: 50).first { $0.id == id })
    }

    // MARK: - 1. Confirmed upload whose file is gone

    func testTaskSuccessWithDeletedFileRecordsDoneAndKeepsHistory() async throws {
        let client = R3Client()
        await client.setTaskResult(.success(.success(documentID: 42)))
        let engine = makeEngine(client: client, action: .trash)
        let (url, item) = try queueFile("gone.pdf")
        try repo.setFileHash(id: item.id, hash: "hash-gone")
        try repo.setAwaitingConfirmation(id: item.id, taskID: "t1")
        try FileManager.default.removeItem(at: url)

        _ = await engine.processAwaitingConfirmations(syncCfg: config, notifMode: .both)

        let done = try row(item.id)
        XCTAssertEqual(done.status, .done)
        XCTAssertEqual(done.documentID, 42)
        XCTAssertNil(done.taskID)
        XCTAssertEqual(done.fileHash, "hash-gone")
        XCTAssertNil(done.lastError)
        await engine.runOneBatchForTesting()
        XCTAssertEqual(try row(item.id).status, .done, "A later cycle must not delete the done row")
    }

    func testChecksumConfirmationWithDeletedFileRecordsDone() async throws {
        let client = R3Client()
        await client.setHashResult(.success((true, 9)))
        let engine = makeEngine(client: client, action: .trash)
        let (url, item) = try queueFile("gone-checksum.pdf")
        try repo.setFileHash(id: item.id, hash: "hash-cs")
        try repo.setAwaitingConfirmationByChecksum(id: item.id)
        try FileManager.default.removeItem(at: url)

        _ = await engine.processAwaitingConfirmations(syncCfg: config, notifMode: .both)

        let done = try row(item.id)
        XCTAssertEqual(done.status, .done)
        XCTAssertEqual(done.documentID, 9)
    }

    func testRetryPrePollSuccessWithDeletedFileRecordsDone() async throws {
        let client = R3Client()
        await client.setTaskResult(.success(.success(documentID: 5)))
        let engine = makeEngine(client: client, action: .trash)
        let (url, item) = try queueFile("gone-retry.pdf")
        try repo.setTaskID(id: item.id, taskID: "t-retry")
        try FileManager.default.removeItem(at: url)
        let claimed = try row(item.id)
        XCTAssertEqual(claimed.taskID, "t-retry")

        let result = try await engine.resumeConfirmation(
            item: claimed, notify: NotificationTarget(filename: "x", mode: .both, enabled: false),
            taskID: "t-retry", uploadCfg: config.uploadConfig, watchPaths: config.watchPaths)

        guard case .success = result else { return XCTFail("expected success, got \(String(describing: result))") }
        XCTAssertEqual(try row(item.id).status, .done)
        XCTAssertEqual(try row(item.id).documentID, 5)
    }

    func testUnmountedVolumeIsNotTreatedAsDeleted() async throws {
        let client = R3Client()
        await client.setTaskResult(.success(.success(documentID: 1)))
        let engine = makeEngine(client: client, action: .trash)
        let missingParent = dir.appendingPathComponent("unmounted", isDirectory: true)
        let path = missingParent.appendingPathComponent("a.pdf").path
        _ = try repo.addFile(path, fileSize: 10)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setAwaitingConfirmation(id: item.id, taskID: "t-unmounted")
        // The watch root itself is gone (an unmounted volume), unlike a deleted subfolder under a present root.
        let unmounted = makeTestRuntimeConfig(
            uploadConfig: try XCTUnwrap(config).uploadConfig, watchPaths: [missingParent.path]
        )

        _ = await engine.processAwaitingConfirmations(syncCfg: unmounted, notifMode: .both)

        XCTAssertNotEqual(try row(item.id).status, .done)
    }

    // MARK: - 2. File deleted during upload

    func testFileDeletedDuringUploadSkipsPostUploadAction() async throws {
        let client = R3Client()
        let engine = makeEngine(client: client, action: .trash)
        let (url, item) = try queueFile("vanishing.pdf", claim: false)
        let path = url.path
        await client.setOnUpload { try? FileManager.default.removeItem(atPath: path) }

        await engine.runOneBatchForTesting()

        let done = try row(item.id)
        XCTAssertEqual(done.status, .done)
        XCTAssertNil(done.lastError, "No post-upload action error for a file that is gone")
        XCTAssertEqual(done.documentID, 7)
    }

    // MARK: - 3. Identical content parked by another row

    func testIdenticalRowDefersWhileTwinAwaitsConfirmation() async throws {
        let client = R3Client()
        let engine = makeEngine(client: client, action: .trash, hashDedup: true)
        let (_, parked) = try queueFile("a.pdf", content: "%PDF-1.4 same")
        let hash = try ChecksumUtility.computeSHA256(url: dir.appendingPathComponent("a.pdf"))
        try repo.setFileHash(id: parked.id, hash: hash)
        try repo.setAwaitingConfirmation(id: parked.id, taskID: "twin")
        let (_, twin) = try queueFile("b.pdf", content: "%PDF-1.4 same", claim: false)

        await engine.runOneBatchForTesting()

        let uploads = await client.uploads
        XCTAssertEqual(uploads, 0, "Twin must not upload while its identical sibling awaits confirmation")
        let twinRow = try row(twin.id)
        XCTAssertEqual(twinRow.status, .pending)
        XCTAssertEqual(twinRow.retries, 0)
        XCTAssertEqual(try row(parked.id).status, .awaitingConfirmation)
    }

    func testTwinUploadsOnceSiblingConfirmationFails() async throws {
        let client = R3Client()
        let engine = makeEngine(client: client, action: .keep, hashDedup: true)
        let (_, parked) = try queueFile("a.pdf", content: "%PDF-1.4 same")
        let hash = try ChecksumUtility.computeSHA256(url: dir.appendingPathComponent("a.pdf"))
        try repo.setFileHash(id: parked.id, hash: hash)
        try repo.setAwaitingConfirmation(id: parked.id, taskID: "twin")
        try repo.setTerminalFailure(id: parked.id, error: "boom")
        let (_, twin) = try queueFile("b.pdf", content: "%PDF-1.4 same", claim: false)

        await engine.runOneBatchForTesting()

        let uploads = await client.uploads
        XCTAssertEqual(uploads, 1)
        XCTAssertEqual(try row(twin.id).status, .done)
    }

    // MARK: - 4. Cancellation

    func testUncancelledURLCancelledPollBacksOffLikeAnyPollError() async throws {
        let client = R3Client()
        await client.setTaskResult(.failure(URLError(.cancelled)))
        let engine = makeEngine(client: client, action: .trash)
        let (_, item) = try queueFile("cancel.pdf")
        try repo.setAwaitingConfirmation(id: item.id, taskID: "t-cancel")

        _ = await engine.processAwaitingConfirmations(syncCfg: config, notifMode: .both)

        let after = try row(item.id)
        XCTAssertEqual(after.status, .awaitingConfirmation)
        XCTAssertNotNil(after.nextRetryAt, "A pinning failure surfaces as URLError(.cancelled) and must back off")
        XCTAssertEqual(after.retries, 0)
    }

    func testGenuinelyCancelledPollLeavesParkedRowUntouched() async throws {
        let client = R3Client()
        await client.setTaskResult(.failure(URLError(.cancelled)))
        await client.setCancelCallerOnPoll(true)
        let engine = makeEngine(client: client, action: .trash)
        let (_, item) = try queueFile("cancel-real.pdf")
        try repo.setAwaitingConfirmation(id: item.id, taskID: "t-cancel")
        let before = try row(item.id)
        let cfg = try XCTUnwrap(config)

        await Task { _ = await engine.processAwaitingConfirmations(syncCfg: cfg, notifMode: .both) }.value

        let after = try row(item.id)
        XCTAssertEqual(after.status, .awaitingConfirmation)
        XCTAssertNil(after.nextRetryAt, "A cancelled poll must not write a backoff")
        XCTAssertEqual(after.updatedAt, before.updatedAt)
        XCTAssertEqual(after.retries, before.retries)
    }

    func testUncancelledURLCancelledChecksumPollBacksOff() async throws {
        let client = R3Client()
        await client.setHashResult(.failure(URLError(.cancelled)))
        let engine = makeEngine(client: client, action: .trash)
        let (_, item) = try queueFile("cancel-cs.pdf")
        try repo.setFileHash(id: item.id, hash: "h")
        try repo.setAwaitingConfirmationByChecksum(id: item.id)

        _ = await engine.processAwaitingConfirmations(syncCfg: config, notifMode: .both)

        let after = try row(item.id)
        XCTAssertEqual(after.status, .awaitingConfirmation)
        XCTAssertNotNil(after.nextRetryAt)
    }

    func testGenuinelyCancelledRetryPrePollDoesNotReParkOrUpload() async throws {
        let client = R3Client()
        await client.setTaskResult(.failure(CancellationError()))
        let engine = makeEngine(client: client, action: .trash)
        let (_, item) = try queueFile("cancel-retry.pdf", claim: false)
        try repo.setTaskID(id: item.id, taskID: "t-retry")

        await engine.runOneBatchForTesting()

        let after = try row(item.id)
        XCTAssertNotEqual(after.status, .awaitingConfirmation, "Cancellation must not re-park (resets the timeout)")
        XCTAssertEqual(after.retries, 0)
        XCTAssertEqual(after.taskID, "t-retry")
        let uploads = await client.uploads
        XCTAssertEqual(uploads, 0)
    }

    // MARK: - Missing file on a claimed row

    func testRetryRowWithSucceededTaskAndMissingFileBecomesDone() async throws {
        let client = R3Client()
        await client.setTaskResult(.success(.success(documentID: 77)))
        let engine = makeEngine(client: client, action: .trash)
        let (url, item) = try queueFile("gone-retry.pdf", claim: false)
        try repo.setFileHash(id: item.id, hash: "hash-gone-retry")
        try repo.setTaskID(id: item.id, taskID: "t-gone")
        try FileManager.default.removeItem(at: url)

        await engine.runOneBatchForTesting()

        let after = try row(item.id)
        XCTAssertEqual(after.status, .done)
        XCTAssertEqual(after.documentID, 77)
        XCTAssertEqual(after.fileHash, "hash-gone-retry")
    }

    func testMissingWatchRootKeepsRowEndToEnd() async throws {
        let client = R3Client()
        let engine = makeEngine(client: client, action: .keep)
        let sub = dir.appendingPathComponent("vol", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let url = sub.appendingPathComponent("unmounted.pdf")
        try Data("%PDF-1.4 r3".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: url.path)
        _ = try repo.addFile(url.path, fileSize: 11)
        let id = try XCTUnwrap(try repo.getHistory(limit: 5).first { $0.filePath == url.path }).id
        try FileManager.default.removeItem(at: dir)

        await engine.runOneBatchForTesting()

        let after = try row(id)
        XCTAssertEqual(after.status, .pending)
        XCTAssertEqual(after.retries, 0)
    }

    func testMissingFileWithoutTaskStillDeletesRow() async throws {
        let client = R3Client()
        let engine = makeEngine(client: client, action: .keep)
        let (url, item) = try queueFile("vanished.pdf", claim: false)
        try FileManager.default.removeItem(at: url)

        await engine.runOneBatchForTesting()

        XCTAssertNil(try repo.getHistory(limit: 50).first { $0.id == item.id })
    }

    // MARK: - Twin deferral

    func testTwinDeferralUsesStoredHashAndTwinSchedule() async throws {
        let client = R3Client()
        let engine = makeEngine(client: client, action: .trash, hashDedup: true)
        let (_, twin) = try queueFile("twin-a.pdf", content: "%PDF-1.4 twin")
        try repo.setFileHash(id: twin.id, hash: "stored-twin-hash")
        try repo.setAwaitingConfirmation(id: twin.id, taskID: "t-twin")
        try repo.setConfirmationPollAfter(id: twin.id, date: Date().addingTimeInterval(40))
        let (url, item) = try queueFile("twin-b.pdf", content: "%PDF-1.4 twin", claim: false)
        // The stored hash is deliberately not the file's real hash: a rehash would find no twin.
        try repo.setFileHash(id: item.id, hash: "stored-twin-hash")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970
        try repo.deferWithoutRetry(
            id: item.id, until: Date(), freshFileSize: item.fileSize, freshFileMtime: mtime, clearFileIdentity: false)

        await engine.runOneBatchForTesting()

        let after = try row(item.id)
        XCTAssertEqual(after.status, .pending)
        XCTAssertEqual(after.retries, 0)
        XCTAssertGreaterThan(after.nextRetryAt ?? 0, Date().timeIntervalSince1970 + 30)
        let uploads = await client.uploads
        XCTAssertEqual(uploads, 0)
    }

    // MARK: - 6. Stale claim-time hash

    func testCompletedUploadDoesNotWriteBackStaleClaimHash() async throws {
        let client = R3Client()
        let engine = makeEngine(client: client, action: .keep, hashDedup: true)
        let (_, item) = try queueFile("stale.pdf")
        try repo.setFileHash(id: item.id, hash: "stale-hash")
        let claimed = try row(item.id)
        XCTAssertEqual(claimed.fileHash, "stale-hash")
        // An edit during the upload clears the stored hash before the upload is recorded.
        try repo.deferWithoutRetry(
            id: item.id, until: Date(), freshFileSize: 1, freshFileMtime: nil, clearFileIdentity: true)

        let notify = NotificationTarget(filename: "stale.pdf", mode: .both, enabled: false)
        _ = try await engine.recordCompletedUpload(
            item: claimed, notify: notify, uploadCfg: config.uploadConfig, watchPaths: config.watchPaths)

        XCTAssertNotEqual(try row(item.id).fileHash, "stale-hash")
    }

    // MARK: - 5. addFilesWithStatus mtime

    func testAddFilesWithStatusKeepsStoredMtimeWhenScanHasNone() throws {
        let path = "/tmp/r3-mtime.pdf"
        _ = try repo.addFilesWithStatus([ScannedFile(path: path, size: 5, status: .pending, mtime: 500)])
        _ = try repo.addFilesWithStatus([ScannedFile(path: path, size: 5, status: .pending, mtime: nil)])
        let stored = try XCTUnwrap(try repo.getHistory(limit: 5).first)
        XCTAssertEqual(stored.fileMtime, 500)
    }

    func testPureMtimeBackfillIsNotCountedAsAdded() throws {
        let path = "/tmp/r3-backfill.pdf"
        _ = try repo.addFilesWithStatus([ScannedFile(path: path, size: 100, status: .pending)])
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setStatus(id: item.id, status: .done)
        let added = try repo.addFilesWithStatus([ScannedFile(path: path, size: 100, status: .pending, mtime: 321)])
        XCTAssertEqual(added, 0)
        XCTAssertEqual(try row(item.id).fileMtime, 321, "The backfill itself still happens")
        XCTAssertEqual(try row(item.id).status, .done)
        let changed = try repo.addFilesWithStatus([ScannedFile(path: path, size: 101, status: .pending, mtime: 322)])
        XCTAssertEqual(changed, 1)
    }

    // MARK: - Missing file with an inconclusive checksum lookup

    private func missingHashedRow(_ name: String) throws -> QueueItem {
        let (url, item) = try queueFile(name, claim: false)
        try repo.setFileHash(id: item.id, hash: "hash-\(name)")
        try repo.markUploadAttempted(id: item.id, device: nil, inode: nil)
        try FileManager.default.removeItem(at: url)
        return item
    }

    func testMissingFileKeepsRowWhenChecksumLookupIsUnauthorized() async throws {
        let client = R3Client()
        await client.setHashResult(.failure(NetworkError.unauthorized))
        let engine = makeEngine(client: client, action: .keep)
        let item = try missingHashedRow("auth-gone.pdf")

        await engine.runOneBatchForTesting()

        let after = try row(item.id)
        XCTAssertEqual(after.status, .failed)
        XCTAssertEqual(after.retries, 0)
        XCTAssertEqual(after.fileHash, "hash-auth-gone.pdf")
        XCTAssertTrue(after.lastError?.hasPrefix(RetryPolicy.authFailureErrorPrefix) == true)
    }

    func testMissingFileKeepsRowWhenChecksumLookupFailsTransiently() async throws {
        let client = R3Client()
        await client.setHashResult(.failure(NetworkError.serverError(503)))
        let engine = makeEngine(client: client, action: .keep)
        let item = try missingHashedRow("net-gone.pdf")

        await engine.runOneBatchForTesting()

        let after = try row(item.id)
        XCTAssertEqual(after.status, .pending)
        XCTAssertEqual(after.retries, 0)
        XCTAssertEqual(after.fileHash, "hash-net-gone.pdf")
    }

    func testMissingFileWithDefinitivelyEmptyChecksumLookupDeletesRow() async throws {
        let client = R3Client()
        await client.setHashResult(.success((false, nil)))
        let engine = makeEngine(client: client, action: .keep)
        let item = try missingHashedRow("empty-gone.pdf")

        await engine.runOneBatchForTesting()

        XCTAssertNil(try repo.getHistory(limit: 50).first { $0.id == item.id })
    }

    // MARK: - addFile backfill

    func testAddFilePureMtimeBackfillReturnsFalseAndSendsNoNotification() throws {
        let url = dir.appendingPathComponent("addfile-backfill.pdf")
        try Data("%PDF-1.4 bf".utf8).write(to: url)
        let size = Int64("%PDF-1.4 bf".utf8.count)
        _ = try repo.addFile(url.path, fileSize: size)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setStatus(id: item.id, status: .done)
        var sent = 0
        let cancellable = repo.notifications.publisher.sink { sent += 1 }
        defer { cancellable.cancel() }
        try exec("UPDATE queue SET file_mtime = NULL")
        let updatedBefore = try row(item.id).updatedAt

        XCTAssertFalse(try repo.addFile(url.path, fileSize: size))

        XCTAssertEqual(sent, 0)
        XCTAssertNotNil(try row(item.id).fileMtime, "The backfill itself still happens")
        XCTAssertEqual(try row(item.id).status, .done)
        XCTAssertEqual(try row(item.id).updatedAt, updatedBefore)
    }

    private func exec(_ sql: String) throws {
        try db.sync { handle in
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        }
    }

    // MARK: - Missing-file rows and cancelled uploads

    func testDeletedSubfolderUnderExistingWatchRootRemovesRow() async throws {
        let engine = makeEngine(client: R3Client())
        let sub = dir.appendingPathComponent("gone-sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let url = sub.appendingPathComponent("a.pdf")
        try Data("%PDF-1.4".utf8).write(to: url)
        _ = try repo.addFile(url.path, fileSize: 8)
        try FileManager.default.removeItem(at: sub)

        await engine.runOneBatchForTesting()

        XCTAssertNil(try repo.getHistory(limit: 50).first { $0.filePath == url.path })
    }

    func testMissingWatchRootKeepsRow() async throws {
        let engine = makeEngine(client: R3Client())
        let missingRoot = dir.appendingPathComponent("unmounted", isDirectory: true)
        let url = missingRoot.appendingPathComponent("sub/a.pdf")
        _ = try repo.addFile(url.path, fileSize: 8)
        let item = try XCTUnwrap(try repo.getHistory(limit: 50).first { $0.filePath == url.path })
        let kept = await engine.missingFileIsDeleted(item, watchPaths: [missingRoot.path])
        let removed = await engine.missingFileIsDeleted(item, watchPaths: [dir.path])
        XCTAssertFalse(kept)
        XCTAssertTrue(removed)
    }

    func testCancelledUploadWithURLErrorSpendsNoRetry() async throws {
        let client = R3Client()
        await client.setUploadError(URLError(.cancelled), cancelCaller: true)
        let engine = makeEngine(client: client)
        let (_, item) = try queueFile("cancel-up.pdf", claim: false)

        await Task { await engine.runOneBatchForTesting() }.value

        let after = try row(item.id)
        XCTAssertEqual(after.retries, 0, "A real cancellation must not spend a retry")
        XCTAssertEqual(after.status, .pending)
    }

    func testUncancelledURLCancelledUploadStillSpendsRetry() async throws {
        let client = R3Client()
        await client.setUploadError(URLError(.cancelled), cancelCaller: false)
        let engine = makeEngine(client: client)
        let (_, item) = try queueFile("pin-up.pdf", claim: false)

        await engine.runOneBatchForTesting()

        XCTAssertEqual(try row(item.id).retries, 1)
    }
}
