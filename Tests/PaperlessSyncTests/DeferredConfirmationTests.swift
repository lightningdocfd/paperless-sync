// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// Coverage for confirmation being deferred off the upload path.
///
/// Confirming inline made every destructive upload hold one of `maxConcurrentUploads` slots for as
/// long as the server's consume pipeline took — three slow OCR jobs stalled the whole cycle. These
/// tests pin the replacement: the upload returns as soon as the bytes are accepted, the consume-task
/// id is persisted on the queue row, and a later cycle settles it. They also pin the corollary — a
/// retry that already holds a task id re-polls it rather than sending the same document twice.
final class DeferredConfirmationTests: XCTestCase {

    private var watchDirectory: URL!
    private var archiveDirectory: URL!

    override func setUpWithError() throws {
        watchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("defer-watch-\(UUID().uuidString)", isDirectory: true)
        archiveDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("defer-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let watchDirectory { try? FileManager.default.removeItem(at: watchDirectory) }
        if let archiveDirectory { try? FileManager.default.removeItem(at: archiveDirectory) }
        watchDirectory = nil
        archiveDirectory = nil
    }

    // MARK: - Fix A: the upload slot is released before confirmation

    /// A destructive upload parks the row on the task id and returns. Nothing is polled during the
    /// upload, and the user's original is neither moved nor closed out.
    func testDestructiveUploadParksTheRowInsteadOfWaitingOnThePoll() async throws {
        let source = try makeDocument(named: "deferred.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        let client = ReceiptClient(receipt: .unverified("not polled yet", taskID: "task-42"))

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        let queries = await client.taskStateQueries
        XCTAssertTrue(queries.isEmpty, "The upload path must not poll the consume task at all")

        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .awaitingConfirmation, "The row must be parked, not closed out")
        XCTAssertEqual(update.note, "task-42", "The task id has to be persisted with the row")

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(archivedFilenames(), [], "Nothing may be archived before the server confirms")
    }

    /// The later cycle: a parked row whose task has succeeded gets its post-upload action and is
    /// recorded as done, without any new upload.
    func testConfirmationOnALaterCycleRunsThePostUploadAction() async throws {
        let source = try makeDocument(named: "later.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        repository.claimsPending = false
        repository.seedAwaiting([awaitingItem(for: source, taskID: "task-7")])
        let client = ReceiptClient(
            receipt: .unverified("not polled yet", taskID: "task-7"),
            taskStates: [.success(documentID: 7)]
        )

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0, "Confirming must never re-send the document")
        XCTAssertEqual(archivedFilenames(), ["later.pdf"], "A confirmed upload must run the post-upload action")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))

        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .done)
    }

    /// A parked row whose task is still running stays parked and untouched.
    func testStillRunningTaskLeavesTheRowParkedAndTheFileAlone() async throws {
        let source = try makeDocument(named: "running.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        repository.claimsPending = false
        repository.seedAwaiting([awaitingItem(for: source, taskID: "task-9")])
        let client = ReceiptClient(receipt: .unverified("x", taskID: "task-9"), taskStates: [.incomplete])

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(archivedFilenames(), [])
        XCTAssertTrue(repository.statusUpdates.isEmpty, "An unsettled task must not move the row anywhere")
    }

    /// A consume task that failed for a real reason rejoins the retry path, and the file stays put.
    func testFailedConsumeTaskRequeuesTheItem() async throws {
        let source = try makeDocument(named: "rejected.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        repository.claimsPending = false
        repository.seedAwaiting([awaitingItem(for: source, taskID: "task-11")])
        let client = ReceiptClient(
            receipt: .unverified("x", taskID: "task-11"),
            taskStates: [.failure(message: "Error while consuming document")]
        )

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(archivedFilenames(), [])
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .pending)
        XCTAssertTrue(update.incrementRetry)
    }

    /// A confirmed upload whose file no longer matches what was uploaded (edited during the
    /// confirmation window) must be re-queued, not archived — the destructive action must never
    /// run against stale identity.
    func testConfirmedUploadRequeuesInsteadOfArchivingWhenFileChanged() async throws {
        let source = try makeDocument(named: "edited-during-confirmation.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        repository.claimsPending = false
        // The stored size (999) no longer matches the file now on disk, simulating an edit that
        // landed while the row sat in awaiting_confirmation.
        repository.seedAwaiting([awaitingItem(for: source, taskID: "task-9", fileSize: 999)])
        let client = ReceiptClient(
            receipt: .unverified("not polled yet", taskID: "task-9"),
            taskStates: [.success(documentID: 9)]
        )

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "The edited file must not be touched")
        XCTAssertEqual(archivedFilenames(), [], "Stale content must never be archived")
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .pending, "Must rejoin the retry path rather than being closed out")
        let deferral = try XCTUnwrap(repository.deferrals.last, "Identity must be refreshed via deferWithoutRetry")
        XCTAssertTrue(deferral.clearFileIdentity, "The stale task id and hash must be cleared")
        XCTAssertNotEqual(deferral.freshFileSize, 999, "Stored size must be refreshed to the file on disk")
    }

    // MARK: - Fix B: a retry re-polls before it re-uploads

    /// The row carries a task id from a previous attempt, so the bytes may already be on the
    /// server. The retry must ask about that task before sending anything.
    func testRetryWithAStoredTaskIDRePollsInsteadOfReUploading() async throws {
        let source = try makeDocument(named: "retry.pdf")
        let repository = RecordingRepository(item: queueItem(for: source, taskID: "task-77"))
        let client = ReceiptClient(
            receipt: .unverified("x", taskID: "task-77"),
            taskStates: [.success(documentID: 3)]
        )

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        let uploads = await client.uploadCount
        let queries = await client.taskStateQueries
        XCTAssertEqual(uploads, 0, "The bytes were already accepted; re-uploading them is the bug")
        XCTAssertEqual(queries, ["task-77"], "The retry must re-poll the task it already has")

        XCTAssertEqual(archivedFilenames(), ["retry.pdf"])
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .done)
    }

    /// When the stored task is genuinely gone, the retry does upload again — otherwise a lost task
    /// would strand the file forever.
    func testRetryUploadsAgainWhenTheStoredTaskIsGone() async throws {
        let source = try makeDocument(named: "gone.pdf")
        let repository = RecordingRepository(item: queueItem(for: source, taskID: "task-missing"))
        let client = ReceiptClient(
            receipt: .unverified("not polled yet", taskID: "task-new"),
            taskStates: [.unknown]
        )

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 1, "A vanished task means those bytes produced nothing")
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .awaitingConfirmation)
        XCTAssertEqual(update.note, "task-new")
    }

    // MARK: - Item 4: confirmation expiry must not eat retries for "still waiting" outcomes

    /// A task still running past the confirmation window (a slow OCR queue, observed live to sit
    /// over 20 minutes behind other jobs) must rejoin the retry path WITHOUT spending a retry —
    /// otherwise a document the server eventually does store can still hit "Max retries exceeded".
    func testStaleIncompleteConfirmationDoesNotSpendARetry() async throws {
        let source = try makeDocument(named: "still-running.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        repository.claimsPending = false
        let longAgo = Date().timeIntervalSince1970 - (UploadConfirmationPolicy.confirmationTimeout + 60)
        repository.seedAwaiting([awaitingItem(for: source, taskID: "task-slow", updatedAt: longAgo)])
        let client = ReceiptClient(receipt: .unverified("x", taskID: "task-slow"), taskStates: [.incomplete])

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .pending)
        XCTAssertFalse(update.incrementRetry, "Still running is not a failure signal and must not cost a retry")
    }

    /// A task the server no longer recognises IS a genuine failure signal once the window has
    /// passed, and — unlike "still running" — does count toward `maxRetries`.
    func testStaleUnknownConfirmationDoesSpendARetry() async throws {
        let source = try makeDocument(named: "vanished.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        repository.claimsPending = false
        let longAgo = Date().timeIntervalSince1970 - (UploadConfirmationPolicy.confirmationTimeout + 60)
        repository.seedAwaiting([awaitingItem(for: source, taskID: "task-vanished", updatedAt: longAgo)])
        let client = ReceiptClient(receipt: .unverified("x", taskID: "task-vanished"), taskStates: [.unknown])

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .pending)
        XCTAssertTrue(update.incrementRetry, "A task the server no longer recognises is a real failure signal")
    }

    // MARK: - Migration

    /// v7 rows must survive the upgrade to the current schema intact, and gain a null `task_id`
    /// rather than being rewritten or dropped.
    func testMigrationFromVersion7PreservesExistingRows() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("migrate-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        try writeVersion7Database(at: path)

        let manager = DatabaseManager(path: path)
        try manager.open()
        defer { manager.close() }

        let version = try manager.sync { db -> Int in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else { return -1 }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : -1
        }
        XCTAssertEqual(version, DatabaseManager.currentSchemaVersion, "Opening a v7 database must migrate it to the current schema version")

        let repository = CompositeSyncRepository(dbManager: manager)
        let claimed = try repository.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 10)
        XCTAssertEqual(claimed.map(\.filePath), ["/tmp/legacy-one.pdf"])
        let row = try XCTUnwrap(claimed.first)
        XCTAssertEqual(row.fileSize, 111)
        XCTAssertEqual(row.fileHash, "abc123")
        XCTAssertNil(row.taskID, "A migrated row has no consume task yet")

        // The done row must be untouched by the migration too.
        XCTAssertEqual(try repository.count(status: .done), 1)
        XCTAssertEqual(try repository.count(status: nil), 2)
    }

    // MARK: - Helpers

    /// Builds a queue table exactly as schema v7 left it: no `task_id` column, `user_version = 7`.
    private func writeVersion7Database(at path: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close_v2(db) }
        let sql = """
        CREATE TABLE queue (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            file_path TEXT NOT NULL UNIQUE,
            status TEXT NOT NULL DEFAULT 'pending',
            retries INTEGER DEFAULT 0,
            last_error TEXT,
            next_retry_at REAL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            processed_at REAL,
            file_size INTEGER DEFAULT 0,
            skipped_reason TEXT,
            file_hash TEXT,
            claimed_at REAL,
            file_mtime REAL
        );
        INSERT INTO queue (file_path, status, created_at, updated_at, file_size, file_hash)
            VALUES ('/tmp/legacy-one.pdf', 'pending', 1.0, 1.0, 111, 'abc123');
        INSERT INTO queue (file_path, status, created_at, updated_at, file_size)
            VALUES ('/tmp/legacy-two.pdf', 'done', 1.0, 1.0, 222);
        PRAGMA user_version = 7;
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func makeDocument(named name: String) throws -> URL {
        let url = watchDirectory.appendingPathComponent(name)
        try Data("%PDF-1.4 deferred-test".utf8).write(to: url)
        // Past SyncEngine's upload-time freshness guard (minimumUploadQuietPeriod): these tests
        // exercise the engine directly, bypassing FileEventIntake's own quiet period.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path)
        return url
    }

    private func archivedFilenames() -> [String] {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: archiveDirectory.path)) ?? []
        return contents.filter { $0 != ".DS_Store" }.sorted()
    }

    private func queueItem(for url: URL, taskID: String? = nil, fileHash: String? = nil) -> QueueItem {
        QueueItem(
            id: 1, filePath: url.path, status: .pending, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970,
            fileSize: 22, skippedReason: nil, fileHash: fileHash, taskID: taskID
        )
    }

    private func awaitingItem(
        for url: URL,
        taskID: String?,
        fileHash: String? = nil,
        fileSize: Int64 = 22,
        updatedAt: Double = Date().timeIntervalSince1970
    ) -> QueueItem {
        QueueItem(
            id: 1, filePath: url.path, status: .awaitingConfirmation, retries: 0, lastError: nil,
            nextRetryAt: nil, createdAt: updatedAt,
            updatedAt: updatedAt, fileSize: fileSize, skippedReason: nil,
            fileHash: fileHash, taskID: taskID
        )
    }

    private func runBatch(
        repository: RecordingRepository,
        client: ReceiptClient,
        action: PostUploadAction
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
            archiveFolderPath: archiveDirectory.path,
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
            client: client,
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
