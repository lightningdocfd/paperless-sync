// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

/// Coverage for the gate between "the server accepted the bytes" and "the app may destroy the
/// user's original".
///
/// `post_document` is asynchronous, so a 2xx says only that the upload was queued. `SyncEngine`
/// used to run the post-upload action on the strength of that 2xx — moving or trashing the file
/// even when the consume task went on to reject it, which is unrecoverable when the watched folder
/// held the only copy. These tests pin the rule that replaced it: destructive actions run only on a
/// confirmed receipt.
final class PostUploadConfirmationGateTests: XCTestCase {

    private var watchDirectory: URL!
    private var archiveDirectory: URL!

    override func setUpWithError() throws {
        watchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gate-watch-\(UUID().uuidString)", isDirectory: true)
        archiveDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gate-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let watchDirectory { try? FileManager.default.removeItem(at: watchDirectory) }
        if let archiveDirectory { try? FileManager.default.removeItem(at: archiveDirectory) }
        watchDirectory = nil
        archiveDirectory = nil
    }

    // MARK: - The gate

    /// The defect, stated as a test: the server accepted the upload but never confirmed storage,
    /// the configured action is to move the original out of the watched folder, and — unlike the
    /// checksum-confirmation tests in `DeferredConfirmationTests` — there is no hash to fall back
    /// on either (simulated here via `computeSHA256Error`). With neither a task id nor a checksum
    /// to confirm by, the row must still rejoin the ordinary retry path rather than being closed
    /// out or parked forever.
    func testUnconfirmedUploadLeavesTheOriginalInPlace() async throws {
        let source = try makeDocument(named: "unconfirmed.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))

        await runBatch(
            repository: repository,
            receipt: .unverified("the server had not finished processing it"),
            action: .moveToArchive,
            computeSHA256Error: NSError(domain: "test", code: 1)
        )

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: source.path),
            "An upload the server never confirmed must not move the user's only copy"
        )
        XCTAssertEqual(archivedFilenames(), [], "Nothing may reach the archive without confirmation")

        // An unconfirmed upload is more likely a missed upload than a silent success, so the item
        // goes back to pending on the standard backoff instead of being recorded as done.
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .pending, "An unconfirmed upload must be retried, not closed out")
        XCTAssertTrue(update.incrementRetry, "The retry has to count towards maxRetries")
        let nextRetry = try XCTUnwrap(update.nextRetry, "The retry must be delayed, not immediate")
        XCTAssertGreaterThan(nextRetry, Date().timeIntervalSince1970, "The retry must be scheduled in the future")
        let note = try XCTUnwrap(update.note, "The user has to be told why the file stayed put")
        XCTAssertTrue(note.contains("not confirmed"), "Unexpected note: \(note)")
    }

    /// The retry is bounded: once `maxRetries` is spent the item fails rather than looping forever.
    /// Again with no hash to fall back on, so the row takes the plain upload-retry path rather
    /// than parking for checksum confirmation.
    func testUnconfirmedUploadEventuallyFailsInsteadOfRetryingForever() async throws {
        let source = try makeDocument(named: "exhausted.pdf")
        var item = queueItem(for: source)
        item = QueueItem(
            id: item.id, filePath: item.filePath, status: .pending, retries: 3,
            lastError: nil, nextRetryAt: nil, createdAt: item.createdAt, updatedAt: item.updatedAt,
            fileSize: item.fileSize, skippedReason: nil, fileHash: nil
        )
        let repository = RecordingRepository(item: item)

        await runBatch(
            repository: repository,
            receipt: .unverified("the server had not finished processing it"),
            action: .moveToArchive,
            computeSHA256Error: NSError(domain: "test", code: 1)
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .failed)
        XCTAssertNil(update.nextRetry)
    }

    /// The other half of the gate: a confirmed upload must still archive, or the fix would be
    /// indistinguishable from disabling post-upload actions entirely.
    func testConfirmedUploadStillRunsThePostUploadAction() async throws {
        let source = try makeDocument(named: "confirmed.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))

        await runBatch(
            repository: repository,
            receipt: UploadReceipt(taskID: "task", confirmation: .confirmed(documentID: 7)),
            action: .moveToArchive
        )

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: source.path),
            "A confirmed upload must still move the original"
        )
        XCTAssertEqual(archivedFilenames(), ["confirmed.pdf"])

        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .done)
        XCTAssertNil(update.note, "A confirmed, archived upload has nothing to report")
    }

    /// Paperless reports "it is a duplicate" as a task failure. The server already holds the
    /// content, but this upload stored nothing — record it as a duplicate and leave the file alone
    /// rather than treating it as a successful upload and deleting the original.
    func testServerReportedDuplicateIsSkippedAndKeepsTheFile() async throws {
        let source = try makeDocument(named: "duplicate.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))

        await runBatch(
            repository: repository,
            receipt: UploadReceipt(taskID: "task", confirmation: .duplicate(message: "It is a duplicate of x (#12)")),
            action: .moveToArchive
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(archivedFilenames(), [])

        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .skipped)
    }

    /// Users who keep their originals pay nothing for any of this: no confirmation is requested,
    /// and the absence of one must not decorate their history with warnings.
    func testKeepActionIsUnaffectedByAnUnverifiedReceipt() async throws {
        let source = try makeDocument(named: "kept.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))

        await runBatch(
            repository: repository,
            receipt: .unverified("the post-upload action keeps the original"),
            action: .keep
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))

        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .done)
        XCTAssertNil(update.note, "A `keep` upload must not be annotated with a confirmation warning")
    }

    /// Item 7: the row must be recorded `done` BEFORE the post-upload action runs, so a failing
    /// action never leaves the row looking unfinished for content the server already has. Proven
    /// here by triggering a deterministic action failure (an unconfigured archive folder) and
    /// checking both writes landed: the plain `done`, then a second write carrying the action's
    /// own error.
    func testConfirmedUploadRecordsDoneBeforeRunningPostUploadAction() async throws {
        let source = try makeDocument(named: "action-fails.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))

        await runBatch(
            repository: repository,
            receipt: UploadReceipt(taskID: "task", confirmation: .confirmed(documentID: 1)),
            action: .moveToArchive,
            archiveFolderPathOverride: ""
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "A failed action must not lose the file")
        XCTAssertEqual(repository.statusUpdates.count, 2, "Expect the plain done write, then the error write")
        XCTAssertEqual(repository.statusUpdates[0].status, .done)
        XCTAssertNil(repository.statusUpdates[0].note, "The first write must not already carry the action's error")
        XCTAssertEqual(repository.statusUpdates[1].status, .done)
        let note = try XCTUnwrap(repository.statusUpdates[1].note)
        XCTAssertTrue(note.contains("Post-upload action failed"), "Unexpected note: \(note)")
    }

    /// Item 9: a `keep` upload for which the server DID return a task id must still be parked for
    /// confirmation, the same as a destructive action — otherwise its hash seeds local dedup
    /// immediately, and a consume failure the app never learns about makes every future copy of
    /// that content silently skipped forever.
    func testKeepActionWithATaskIDIsParkedNotRecordedDoneImmediately() async throws {
        let source = try makeDocument(named: "kept-with-task.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))

        await runBatch(
            repository: repository,
            receipt: .unverified("awaiting consume", taskID: "task-keep-1"),
            action: .keep
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .awaitingConfirmation, "A task id must be parked, even for `keep`")
        XCTAssertEqual(update.note, "task-keep-1")
    }

    // MARK: - Harness

    private func makeDocument(named name: String) throws -> URL {
        let url = watchDirectory.appendingPathComponent(name)
        try Data("%PDF-1.4 gate-test".utf8).write(to: url)
        // Past SyncEngine's upload-time freshness guard (minimumUploadQuietPeriod): these tests
        // exercise the engine directly, bypassing FileEventIntake's own quiet period.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path)
        return url
    }

    private func archivedFilenames() -> [String] {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: archiveDirectory.path)) ?? []
        return contents.filter { $0 != ".DS_Store" }.sorted()
    }

    func queueItem(for url: URL) -> QueueItem {
        QueueItem(
            id: 1,
            filePath: url.path,
            status: .pending,
            retries: 0,
            lastError: nil,
            nextRetryAt: nil,
            createdAt: Date().timeIntervalSince1970,
            updatedAt: Date().timeIntervalSince1970,
            fileSize: 18,
            skippedReason: nil,
            fileHash: nil
        )
    }

    private func runBatch(
        repository: RecordingRepository,
        receipt: UploadReceipt,
        action: PostUploadAction,
        archiveFolderPathOverride: String? = nil,
        computeSHA256Error: Error? = nil
    ) async {
        let uploadConfig = UploadConfig(
            paperlessURL: "https://example.com",
            apiToken: "token",
            username: "",
            password: "",
            applyFolderTags: false,
            skipDuplicates: false,
            correspondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: action.rawValue,
            archiveFolderPath: archiveFolderPathOverride ?? archiveDirectory.path,
            extraHeaders: [:]
        )
        let runtimeConfig = SyncRuntimeConfig(
            debounceInterval: 0,
            maxRetries: 3,
            maxFileSizeBytes: 0,
            showUploadProgress: false,
            uploadConfig: uploadConfig,
            watchPaths: [watchDirectory.path],
            exclusionRules: ExclusionRules(),
            networkShouldPause: false,
            maxConcurrentUploads: 1,
            enableHashDedup: false,
            enableServerSideDedup: false,
            correspondentMappings: [:],
            notificationsEnabled: false,
            notificationMode: "both",
            pauseOnLowPowerMode: false,
            pauseOnBattery: false,
            isLowPowerMode: false,
            isOnBattery: false
        )

        let engine = SyncEngine(
            client: ReceiptClient(receipt: receipt, computeSHA256Error: computeSHA256Error),
            syncRepo: repository,
            cacheRepo: repository,
            isOpenProvider: { true },
            notifier: SilentNotifier(),
            runtimeConfigProvider: FixedRuntimeConfig(config: runtimeConfig),
            progressReporter: SilentProgressReporter()
        )
        await engine.runOneBatchForTesting()
    }
}

// MARK: - Test doubles

/// A client that reports whatever the test says the server decided.
actor ReceiptClient: PaperlessUploading {
    private let receipt: UploadReceipt
    private var taskStates: [PaperlessTaskState]
    private let taskStateError: Error?
    private var checksumResults: [Bool]
    private let checksumError: Error?
    /// Document ids `findDocumentByHash` reports alongside each `checksumResults` entry.
    private var checksumDocumentIDs: [Int?]
    /// When set, `computeSHA256` throws this instead of hashing the real file — simulates a row
    /// that reaches confirmation with neither a task id nor any way to derive a checksum.
    private nonisolated let computeSHA256Error: Error?
    private(set) var uploadCount = 0
    private(set) var taskStateQueries: [String] = []
    private(set) var checksumQueries: [String] = []

    init(
        receipt: UploadReceipt,
        taskStates: [PaperlessTaskState] = [],
        taskStateError: Error? = nil,
        checksumResults: [Bool] = [],
        checksumError: Error? = nil,
        checksumDocumentIDs: [Int?] = [],
        computeSHA256Error: Error? = nil
    ) {
        self.receipt = receipt
        self.taskStates = taskStates
        self.taskStateError = taskStateError
        self.checksumResults = checksumResults
        self.checksumError = checksumError
        self.checksumDocumentIDs = checksumDocumentIDs
        self.computeSHA256Error = computeSHA256Error
    }

    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState {
        taskStateQueries.append(taskID)
        if let taskStateError { throw taskStateError }
        return taskStates.isEmpty ? .unknown : taskStates.removeFirst()
    }

    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {}
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    func fetchRemoteTags(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws -> [String: Int] {
        [:]
    }
    nonisolated func computeSHA256(url: URL) throws -> String {
        if let computeSHA256Error { throw computeSHA256Error }
        return try ChecksumUtility.computeSHA256(url: url)
    }
    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool {
        checksumQueries.append(hash)
        if let checksumError { throw checksumError }
        return checksumResults.isEmpty ? false : checksumResults.removeFirst()
    }

    func findDocumentByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> (exists: Bool, documentID: Int?) {
        let exists = try await checkDocumentExistsByHash(
            hash: hash, baseURL: baseURL, credentials: credentials, extraHeaders: extraHeaders
        )
        let documentID = checksumDocumentIDs.isEmpty ? nil : checksumDocumentIDs.removeFirst()
        return (exists, documentID)
    }

    func upload(
        filePath: String,
        routing: SyncRoutingDecision,
        uploadConfig: UploadConfig,
        timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt {
        uploadCount += 1
        return receipt
    }
}

/// Records the status transitions and the notes attached to them.
final class RecordingRepository: @unchecked Sendable, SyncRepositoryProtocol, CacheRepositoryProtocol {
    struct Update {
        let status: QueueStatus
        let note: String?
        var nextRetry: Double?
        var incrementRetry = false
    }

    private let lock = NSLock()
    private var updates: [Update] = []
    private let item: QueueItem
    var isOpen = true
    let notifications = DatabaseNotification()

    var statusUpdates: [Update] {
        lock.lock()
        defer { lock.unlock() }
        return updates
    }

    init(item: QueueItem) {
        self.item = item
    }

    private func record(_ update: Update) {
        lock.lock()
        updates.append(update)
        lock.unlock()
    }

    var claimsPending = true
    func claimNextPendingBatch(debounce: Double, maxRetries: Int, limit: Int) throws -> [QueueItem] {
        claimsPending ? [item] : []
    }

    /// Runs after each recorded status write, so a test can change the file between writes.
    var onSetStatus: (@Sendable (QueueStatus) -> Void)?

    func setStatus(id: Int64, status: QueueStatus, error: String?, nextRetry: Double?, incrementRetry: Bool) throws {
        defer { onSetStatus?(status) }
        record(Update(status: status, note: error, nextRetry: nextRetry, incrementRetry: incrementRetry))
    }

    private(set) var deferrals: [DeferralRecord] = []
    func deferWithoutRetry(
        id: Int64, until: Date, freshFileSize: Int64, freshFileMtime: Double?, clearFileIdentity: Bool
    ) throws {
        lock.lock()
        deferrals.append(
            DeferralRecord(
                id: id, until: until, freshFileSize: freshFileSize, freshFileMtime: freshFileMtime,
                clearFileIdentity: clearFileIdentity
            )
        )
        lock.unlock()
        record(Update(status: .pending, note: nil, nextRetry: until.timeIntervalSince1970, incrementRetry: false))
    }

    func releaseClaims(ids: [Int64], settledFor: Double) throws {}
    func setSkipped(id: Int64, reason: String) throws {
        record(Update(status: .skipped, note: reason))
    }

    func setTerminalFailure(id: Int64, error: String) throws {
        record(Update(status: .failed, note: error, nextRetry: nil, incrementRetry: false))
    }

    private var awaiting: [QueueItem] = []
    private(set) var storedTaskIDs: [String?] = []

    var awaitingRows: [QueueItem] {
        lock.lock()
        defer { lock.unlock() }
        return awaiting
    }

    func seedAwaiting(_ items: [QueueItem]) {
        lock.lock()
        awaiting = items
        lock.unlock()
    }

    func fetchAwaitingConfirmation(limit: Int) throws -> [QueueItem] {
        lock.lock()
        defer { lock.unlock() }
        return Array(awaiting.prefix(limit))
    }

    func setAwaitingConfirmation(id: Int64, taskID: String) throws {
        record(Update(status: .awaitingConfirmation, note: taskID))
    }

    func setAwaitingConfirmationByChecksum(id: Int64) throws {
        record(Update(status: .awaitingConfirmation, note: nil))
    }

    func setTaskID(id: Int64, taskID: String?) throws {
        lock.lock()
        storedTaskIDs.append(taskID)
        lock.unlock()
    }

    private(set) var documentIDs: [Int64: Int] = [:]
    func setDocumentID(id: Int64, documentID: Int?) throws {
        lock.lock()
        documentIDs[id] = documentID
        lock.unlock()
    }

    private(set) var pollAfterDates: [Date] = []
    func setConfirmationPollAfter(id: Int64, date: Date) throws {
        lock.lock()
        pollAfterDates.append(date)
        lock.unlock()
    }

    func addFilesWithStatus(_ files: [ScannedFile], bypassDebounce: Bool) throws -> Int { 0 }
    func addFile(_ path: String, fileSize: Int64, initialStatus: QueueStatus, skippedReason: String?) throws -> Bool {
        true
    }
    func resetAllFailures() throws {}

    private var deletedIDsStorage: [Int64] = []
    var deletedIDs: [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return deletedIDsStorage
    }
    func deleteItem(id: Int64) throws {
        lock.lock()
        deletedIDsStorage.append(id)
        lock.unlock()
    }
    func deletePendingOrFailed(path: String) throws {}
    func deletePendingOrFailed(underDirectory directory: String) throws {}
    func deleteNeverSent(underDirectory directory: String, keeping: [String]) throws {}
    func count(status: QueueStatus?) throws -> Int { 0 }
    func resetAllProcessingItems() {}
    func resetExpiredLeases(leaseTimeout: Double) {}
    func retryItem(id: Int64) throws {}
    private var storedFileHashesStorage: [String] = []
    var storedFileHashes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storedFileHashesStorage
    }
    func setFileHash(id: Int64, hash: String) throws {
        lock.lock()
        storedFileHashesStorage.append(hash)
        lock.unlock()
    }
    func fileHashExists(_ hash: String) throws -> Bool { false }
    func isChecksumRemote(_ hash: String) -> Bool { false }
    func replaceRemoteManifest(checksums: [String: Int]) throws {}
    func upsertTagCache(tags: [String: Int]) throws {}
    func getDoneFilesLookup() throws -> [String: DoneFileIdentity] { [:] }
    func getHistory(limit: Int) throws -> [QueueItem] { [] }
    func getStats() throws -> UploadStats {
        UploadStats(
            totalUploaded: 0, totalFailed: 0, totalSkipped: 0, totalPending: 0, totalBytes: 0, avgRetries: 0,
            retryBacklog: 0, oldestPendingAgeSeconds: nil, lastSuccessfulUploadAt: nil)
    }
    func getDailyUploads(days: Int) throws -> [DailyUploadCount] { [] }
    func clearUploadHistory() throws {}
    func deleteUploads(status: QueueStatus) throws {}
    func deleteUploads(ids: [Int64]) throws {}
    func clearAllHashes() throws {}
    func pruneHistory(olderThanDays days: Int) throws {}
    func pruneHistory(limit: Int) throws {}
}

struct SilentNotifier: NotificationSending {
    func notifySuccess(filename: String, mode: NotificationMode, enabled: Bool) {}
    func notifyFailure(filename: String, error: String, mode: NotificationMode, enabled: Bool) {}
    func notifyDuplicate(filename: String, mode: NotificationMode, enabled: Bool) {}
}

struct FixedRuntimeConfig: SyncRuntimeConfigProviding {
    let config: SyncRuntimeConfig
    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig { config }
}

actor SilentProgressReporter: SyncProgressReporting {
    func setSyncing(_ isSyncing: Bool) async {}
    func setUploadProgress(_ progress: UploadProgress?) async {}
    func setAuthPauseActive(_ isActive: Bool) async {}
    func setEngineStalled(_ isStalled: Bool) async {}
}
