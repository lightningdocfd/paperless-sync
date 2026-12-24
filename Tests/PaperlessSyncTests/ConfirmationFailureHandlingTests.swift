// SPDX-License-Identifier: GPL-3.0-only
import SQLite3
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Failure notifications and database-error logging on the confirmation and auth-failure paths.
final class ConfirmationFailureHandlingTests: XCTestCase {

    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!
    private var directory: URL!
    private var breadcrumbDirectory: URL!

    override func setUpWithError() throws {
        db = DatabaseManager(path: ":memory:")
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("confirm-failure-\(UUID().uuidString)", isDirectory: true)
        breadcrumbDirectory = directory.appendingPathComponent("crumbs", isDirectory: true)
        try FileManager.default.createDirectory(at: breadcrumbDirectory, withIntermediateDirectories: true)
        Logger.configureBreadcrumbRecorderForTesting(
            url: breadcrumbDirectory.appendingPathComponent("paperlesssync_crash_trace.log")
        )
    }

    override func tearDownWithError() throws {
        Logger.configureBreadcrumbRecorderForTesting(url: Logger.breadcrumbLogURL())
        db.close()
        db = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Failure verdicts

    /// A FAILURE verdict that is re-queued for another attempt must stay silent.
    func testFailureVerdictWithRetriesLeftDoesNotNotify() async throws {
        let item = try parkedItem(retries: 0)
        let notifier = RecordingNotifier()
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.failure(message: "boom")])
        let engine = makeEngine(client: client, notifier: notifier)

        let result = await engine.processAwaitingConfirmations(syncCfg: config(maxRetries: 3), notifMode: .both)

        XCTAssertEqual(notifier.failureCount, 0, "A re-queued failure must not notify")
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(try status(of: item.id), .pending)
    }

    /// The failure that spends the last retry is terminal and must notify exactly once.
    func testFailureVerdictThatIsTerminalNotifiesOnce() async throws {
        let item = try parkedItem(retries: 3)
        let notifier = RecordingNotifier()
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.failure(message: "boom")])
        let engine = makeEngine(client: client, notifier: notifier)

        let result = await engine.processAwaitingConfirmations(syncCfg: config(maxRetries: 3), notifMode: .both)

        XCTAssertEqual(notifier.failureCount, 1)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(try status(of: item.id), .failed)
    }

    /// A terminal verdict notifies, while a re-queued one in the same cycle stays silent: exactly one notice.
    func testOnlyTheTerminalVerdictNotifiesWhenBothSettleInOneCycle() async throws {
        let terminal = try parkedItem(retries: 3)
        let requeued = try parkedItem(retries: 0)
        let notifier = RecordingNotifier()
        let client = ReceiptClient(
            receipt: .unverified("x"), taskStates: [.failure(message: "boom"), .failure(message: "boom")]
        )
        let engine = makeEngine(client: client, notifier: notifier)

        _ = await engine.processAwaitingConfirmations(syncCfg: config(maxRetries: 3), notifMode: .both)

        XCTAssertEqual(notifier.failureCount, 1, "Only the row that spent its last retry may notify")
        XCTAssertEqual(try status(of: terminal.id), .failed)
        XCTAssertEqual(try status(of: requeued.id), .pending)
    }

    /// A failed requeue write keeps the row parked with its task id, so the verdict is not lost
    /// and the next cycle settles it (spending the retry and, when terminal, notifying).
    func testFailedRequeueWriteKeepsTaskIDAndVerdictIsSettledNextCycle() async throws {
        let item = try parkedItem(retries: 3)
        try execute("""
            CREATE TRIGGER block_requeue BEFORE UPDATE ON queue
            WHEN NEW.status IN ('pending', 'failed')
            BEGIN SELECT RAISE(ABORT, 'write blocked'); END
            """)
        let notifier = RecordingNotifier()
        let client = ReceiptClient(
            receipt: .unverified("x"), taskStates: [.failure(message: "boom"), .failure(message: "boom")]
        )
        let engine = makeEngine(client: client, notifier: notifier)

        _ = await engine.processAwaitingConfirmations(syncCfg: config(maxRetries: 3), notifMode: .both)

        XCTAssertEqual(try status(of: item.id), .awaitingConfirmation)
        let parked = try XCTUnwrap(try repo.fetchAwaitingConfirmation(limit: 10).first { $0.id == item.id })
        XCTAssertEqual(parked.taskID, "task-1", "The task id must survive a failed requeue write")
        XCTAssertEqual(notifier.failureCount, 0)

        try execute("DROP TRIGGER block_requeue")
        _ = await engine.processAwaitingConfirmations(syncCfg: config(maxRetries: 3), notifMode: .both)

        XCTAssertEqual(try status(of: item.id), .failed)
        XCTAssertEqual(notifier.failureCount, 1)
    }

    /// An unconfirmed upload whose window expired with no retries left ends as a visible failure.
    func testTimedOutUnknownVerdictThatIsTerminalNotifiesAndCountsAsFailed() async throws {
        let item = try parkedItem(retries: 3)
        try backdateUpdatedAt(id: item.id, secondsAgo: UploadConfirmationPolicy.confirmationTimeout + 60)
        let notifier = RecordingNotifier()
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.unknown])
        let engine = makeEngine(client: client, notifier: notifier)

        let result = await engine.processAwaitingConfirmations(syncCfg: config(maxRetries: 3), notifMode: .both)

        XCTAssertEqual(try status(of: item.id), .failed)
        XCTAssertEqual(notifier.failureCount, 1)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.skipped, 0)
    }

    /// A timeout that only re-queues stays silent and is counted as skipped.
    func testTimedOutUnknownVerdictWithRetriesLeftStaysSilent() async throws {
        let item = try parkedItem(retries: 0)
        try backdateUpdatedAt(id: item.id, secondsAgo: UploadConfirmationPolicy.confirmationTimeout + 60)
        let notifier = RecordingNotifier()
        let client = ReceiptClient(receipt: .unverified("x"), taskStates: [.unknown])
        let engine = makeEngine(client: client, notifier: notifier)

        let result = await engine.processAwaitingConfirmations(syncCfg: config(maxRetries: 3), notifMode: .both)

        XCTAssertEqual(try status(of: item.id), .pending)
        XCTAssertEqual(notifier.failureCount, 0)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.skipped, 1)
    }

    // MARK: - Swallowed status writes

    /// A failed status write on the auth-failure path is logged, not swallowed.
    func testAuthFailureLogsAFailedStatusWrite() async throws {
        let item = try parkedItem(retries: 0)
        let engine = makeEngine(client: ReceiptClient(receipt: .unverified("x")), notifier: RecordingNotifier())
        db.close()

        let result = await engine.handleAuthFailure(
            .unauthorized, item: item, notify: NotificationTarget(filename: "a.pdf", mode: .both, enabled: false)
        )

        guard case .authFailed = result else { return XCTFail("Expected authFailed, got \(result)") }
        XCTAssertTrue(breadcrumbLines().contains { $0.contains("failed status") }, "Expected an error breadcrumb")
    }

    /// A failed status write when an upload is cancelled is logged, not swallowed.
    func testCancelledUploadLogsAFailedStatusWrite() async throws {
        let file = directory.appendingPathComponent("cancel.pdf")
        try Data("%PDF-1.4 cancel".utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: file.path
        )
        _ = try repo.addFile(file.path, fileSize: 15)
        let manager = try XCTUnwrap(db)
        let client = ClosingCancelledClient { manager.close() }
        let engine = makeEngine(client: client, notifier: RecordingNotifier())

        await engine.runOneBatchForTesting()

        XCTAssertTrue(breadcrumbLines().contains { $0.contains("pending status") }, "Expected an error breadcrumb")
    }

    // MARK: - Harness

    private func parkedItem(retries: Int) throws -> QueueItem {
        let path = directory.appendingPathComponent("doc-\(UUID().uuidString).pdf").path
        _ = try repo.addFile(path, fileSize: 10)
        let claimed = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 10, limit: 1).first)
        for _ in 0..<retries {
            try repo.setStatus(id: claimed.id, status: .pending, error: "x", nextRetry: nil, incrementRetry: true)
        }
        try repo.setAwaitingConfirmation(id: claimed.id, taskID: "task-1")
        return try XCTUnwrap(try repo.fetchAwaitingConfirmation(limit: 10).first { $0.id == claimed.id })
    }

    private func status(of id: Int64) throws -> QueueStatus? {
        try repo.getHistory(limit: 100).first { $0.id == id }?.status
    }

    private func execute(_ sql: String) throws {
        try db.sync { handle in
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        }
    }

    private func backdateUpdatedAt(id: Int64, secondsAgo: Double) throws {
        try db.sync { handle in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            _ = sqlite3_prepare_v2(handle, "UPDATE queue SET updated_at = ? WHERE id = ?", -1, &stmt, nil)
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970 - secondsAgo)
            sqlite3_bind_int64(stmt, 2, id)
            _ = sqlite3_step(stmt)
        }
    }

    private func breadcrumbLines() -> [String] {
        Logger.flushBreadcrumbsForTesting()
        guard let data = FileManager.default.contents(atPath: Logger.breadcrumbLogFilePathForTesting()),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    private func makeEngine(client: any PaperlessUploading, notifier: any NotificationSending) -> SyncEngine {
        SyncEngine(
            client: client,
            syncRepo: repo,
            cacheRepo: CacheRepository(dbManager: db),
            isOpenProvider: { true },
            notifier: notifier,
            runtimeConfigProvider: FixedRuntimeConfig(config: config(maxRetries: 3)),
            progressReporter: SilentProgressReporter()
        )
    }

    private func config(maxRetries: Int) -> SyncRuntimeConfig {
        let upload = UploadConfig(
            paperlessURL: "https://example.com", apiToken: "token", username: "", password: "",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:], folderTagRules: [:],
            filenameTagRules: [:], filenameCorrespondentRules: [:], documentTypeRules: [:],
            postUploadAction: PostUploadAction.keep.rawValue, archiveFolderPath: "", extraHeaders: [:]
        )
        return SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: maxRetries, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: upload, watchPaths: [directory.path], exclusionRules: ExclusionRules(),
            networkShouldPause: false, maxConcurrentUploads: 1, enableHashDedup: false,
            enableServerSideDedup: false, correspondentMappings: [:], notificationsEnabled: true,
            notificationMode: "both", pauseOnLowPowerMode: false, pauseOnBattery: false,
            isLowPowerMode: false, isOnBattery: false
        )
    }
}

/// Closes the database, then reports the upload as cancelled.
private actor ClosingCancelledClient: PaperlessUploading {
    private let beforeCancel: @Sendable () -> Void

    init(beforeCancel: @escaping @Sendable () -> Void) { self.beforeCancel = beforeCancel }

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
    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState { .unknown }
    func upload(
        filePath: String, routing: SyncRoutingDecision, uploadConfig: UploadConfig, timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt {
        beforeCancel()
        throw CancellationError()
    }
}
