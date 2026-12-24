// SPDX-License-Identifier: GPL-3.0-only
//
//  UploadErrorNotificationTests.swift
//  Coverage for `handleUploadError` must notify only on a terminal
//  outcome, not on every attempt including ones about to be retried, and a `NetworkError.clientError`
//  (a 4xx the server rejected the bytes for) must be treated as terminal immediately rather than
//  spending `maxRetries` cycles resending the same rejected request.
//

import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

final class UploadErrorNotificationTests: XCTestCase {

    private var watchDirectory: URL!

    override func setUpWithError() throws {
        watchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-error-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let watchDirectory { try? FileManager.default.removeItem(at: watchDirectory) }
        watchDirectory = nil
    }

    /// A transient failure that will still be retried must not notify — otherwise a network hiccup
    /// that resolves itself two seconds later still spams the user once per cycle.
    func testRetryableFailureDoesNotNotify() async throws {
        let source = try makeDocument(named: "transient.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        let notifier = RecordingNotifier()

        await runBatch(repository: repository, notifier: notifier, error: NetworkError.serverError(500))

        let failures = notifier.failureCount
        XCTAssertEqual(failures, 0, "An attempt that will be retried must not notify yet")
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .pending)
        XCTAssertTrue(update.incrementRetry)
    }

    /// The terminal outcome — retries exhausted — is the one notification for the whole sequence.
    func testMaxRetriesExceededNotifiesExactlyOnce() async throws {
        let source = try makeDocument(named: "exhausted.pdf")
        var item = queueItem(for: source)
        item = QueueItem(
            id: item.id, filePath: item.filePath, status: .pending, retries: 3,
            lastError: nil, nextRetryAt: nil, createdAt: item.createdAt, updatedAt: item.updatedAt,
            fileSize: item.fileSize, skippedReason: nil, fileHash: nil
        )
        let repository = RecordingRepository(item: item)
        let notifier = RecordingNotifier()

        await runBatch(repository: repository, notifier: notifier, error: NetworkError.serverError(500), maxRetries: 3)

        let failures = notifier.failureCount
        XCTAssertEqual(failures, 1, "The terminal failure is exactly one notification")
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .failed)
    }

    /// A 4xx the server itself rejected the bytes for will not succeed on an identical retry: it
    /// must fail immediately (no retry spent) with the server's own message, and notify once.
    func testClientErrorIsTerminalWithNoRetry() async throws {
        let source = try makeDocument(named: "rejected-4xx.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        let notifier = RecordingNotifier()

        await runBatch(
            repository: repository, notifier: notifier,
            error: NetworkError.clientError(422, "Invalid correspondent")
        )

        let failures = notifier.failureCount
        XCTAssertEqual(failures, 1)
        let messages = notifier.failureMessages
        XCTAssertEqual(messages, ["Invalid correspondent"])
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .failed, "A rejected request must not be retried")
        XCTAssertFalse(update.incrementRetry)
        XCTAssertNil(update.nextRetry)
    }

    /// Item 3: a row whose file has vanished must be deleted outright, not left `.failed` with
    /// retries < maxRetries — the claim SQL re-claims exactly that state every cycle, which
    /// re-spammed a failure notification each time and could trip the circuit breaker.
    func testMissingFileDeletesTheRowWithoutNotifying() async throws {
        // Never actually created: the row references a file that does not exist on disk.
        let missingPath = watchDirectory.appendingPathComponent("never-existed.pdf")
        let repository = RecordingRepository(item: queueItem(for: missingPath))
        let notifier = RecordingNotifier()

        await runBatch(repository: repository, notifier: notifier, error: NetworkError.serverError(500))

        XCTAssertEqual(notifier.failureCount, 0, "A missing file must not notify")
        XCTAssertTrue(repository.statusUpdates.isEmpty, "The row must be deleted outright, not status-updated")
        XCTAssertEqual(repository.deletedIDs, [1])
    }

    // MARK: - Harness

    private func makeDocument(named name: String) throws -> URL {
        let url = watchDirectory.appendingPathComponent(name)
        try Data("%PDF-1.4 error-test".utf8).write(to: url)
        // Past SyncEngine's upload-time freshness guard (minimumUploadQuietPeriod): these tests
        // exercise the engine directly, bypassing FileEventIntake's own quiet period.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path)
        return url
    }

    private func queueItem(for url: URL) -> QueueItem {
        QueueItem(
            id: 1, filePath: url.path, status: .pending, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970,
            fileSize: 22, skippedReason: nil, fileHash: nil
        )
    }

    private func runBatch(
        repository: RecordingRepository,
        notifier: RecordingNotifier,
        error: Error,
        maxRetries: Int = 3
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
            postUploadAction: PostUploadAction.keep.rawValue,
            archiveFolderPath: "",
            extraHeaders: [:]
        )
        let runtimeConfig = SyncRuntimeConfig(
            debounceInterval: 0,
            maxRetries: maxRetries,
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
            notificationsEnabled: true,
            notificationMode: "both",
            pauseOnLowPowerMode: false,
            pauseOnBattery: false,
            isLowPowerMode: false,
            isOnBattery: false
        )

        let engine = SyncEngine(
            client: ThrowingClient(error: error),
            syncRepo: repository,
            cacheRepo: repository,
            isOpenProvider: { true },
            notifier: notifier,
            runtimeConfigProvider: FixedRuntimeConfig(config: runtimeConfig),
            progressReporter: SilentProgressReporter()
        )
        await engine.runOneBatchForTesting()
    }
}

/// A client whose `upload` always throws the configured error, for exercising `handleUploadError`.
actor ThrowingClient: PaperlessUploading {
    private let error: Error
    private(set) var uploadAttempts = 0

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
        uploadAttempts += 1
        throw error
    }
}

/// Records every `notifyFailure` call so a test can assert on the count and the message, not just
/// the fact that notifications are silently swallowed. A plain lock-guarded class rather than an
/// actor: `NotificationSending`'s methods are synchronous, and a test asserting immediately after
/// `runOneBatchForTesting()` returns must see every call already recorded, not queued on an actor.
final class RecordingNotifier: NotificationSending, @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func notifySuccess(filename: String, mode: NotificationMode, enabled: Bool) {}

    func notifyFailure(filename: String, error: String, mode: NotificationMode, enabled: Bool) {
        lock.lock()
        messages.append(error)
        lock.unlock()
    }

    func notifyDuplicate(filename: String, mode: NotificationMode, enabled: Bool) {}

    var failureMessages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }

    var failureCount: Int { failureMessages.count }
}
