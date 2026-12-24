// SPDX-License-Identifier: GPL-3.0-only
//
//  ConfirmationPollBackoffTests.swift
//  Per-row backoff for confirmation polling: `SyncEngine.processAwaitingConfirmations` used to
//  poll every parked row on every sync cycle (every 2-3s), even though a slow consume task can sit
//  pending for 20+ minutes. These tests pin the replacement: a still-running poll, and a poll that
//  itself errors, both schedule a future poll time via `next_retry_at` instead of being re-polled
//  immediately, and the ladder that computes the delay is monotone and capped.

import Foundation
import XCTest

@testable import PaperlessSyncCore

final class ConfirmationPollBackoffTests: XCTestCase {

    private var watchDirectory: URL!
    private var archiveDirectory: URL!

    override func setUpWithError() throws {
        watchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("poll-backoff-watch-\(UUID().uuidString)", isDirectory: true)
        archiveDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("poll-backoff-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let watchDirectory { try? FileManager.default.removeItem(at: watchDirectory) }
        if let archiveDirectory { try? FileManager.default.removeItem(at: archiveDirectory) }
        watchDirectory = nil
        archiveDirectory = nil
    }

    /// A still-running poll must not close the row out, but it must record a future poll time so
    /// the row is not hammered every sync cycle.
    func testStillRunningPollRecordsAFuturePollTime() async throws {
        let source = try makeDocument(named: "still-running-backoff.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        repository.claimsPending = false
        repository.seedAwaiting([awaitingItem(for: source, taskID: "task-backoff")])
        let client = ReceiptClient(receipt: .unverified("x", taskID: "task-backoff"), taskStates: [.incomplete])

        let before = Date()
        await runBatch(repository: repository, client: client)

        let pollAfter = try XCTUnwrap(repository.pollAfterDates.last)
        XCTAssertGreaterThan(pollAfter, before, "The next poll must be scheduled in the future")
        XCTAssertLessThanOrEqual(
            pollAfter.timeIntervalSince(before), 60,
            "The very first backoff step must be well under the 60s ceiling"
        )
    }

    /// A poll that itself errors (network hiccup) must never spend a retry, but it still must not
    /// be re-polled next cycle — it needs the same backoff as an explicit "still running" answer.
    func testPollErrorAlsoBacksOff() async throws {
        let source = try makeDocument(named: "poll-error-backoff.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        repository.claimsPending = false
        repository.seedAwaiting([awaitingItem(for: source, taskID: "task-poll-error")])
        struct PollError: Error {}
        let client = ReceiptClient(receipt: .unverified("x", taskID: "task-poll-error"), taskStateError: PollError())

        await runBatch(repository: repository, client: client)

        XCTAssertTrue(repository.statusUpdates.isEmpty, "A poll error must not touch status or spend a retry")
        XCTAssertFalse(repository.pollAfterDates.isEmpty, "A poll error must still back off the next poll")
    }

    /// Pure function coverage: the ladder must be monotone non-decreasing in elapsed time and
    /// capped at 60s, with quick first polls for a fast-settling task.
    func testConfirmationPollBackoffLadderIsMonotoneAndCapped() {
        let samples: [TimeInterval] = [0, 1, 29, 30, 31, 90, 119, 120, 121, 600, 3_599]
        let delays = samples.map { UploadConfirmationPolicy.confirmationPollBackoff(elapsedSinceParked: $0) }

        for (previous, next) in zip(delays, delays.dropFirst()) {
            XCTAssertLessThanOrEqual(previous, next, "The ladder must never shrink as elapsed time grows")
        }
        XCTAssertEqual(UploadConfirmationPolicy.confirmationPollBackoff(elapsedSinceParked: 0), 5)
        XCTAssertEqual(UploadConfirmationPolicy.confirmationPollBackoff(elapsedSinceParked: 29), 5)
        XCTAssertEqual(UploadConfirmationPolicy.confirmationPollBackoff(elapsedSinceParked: 30), 15)
        XCTAssertEqual(UploadConfirmationPolicy.confirmationPollBackoff(elapsedSinceParked: 119), 15)
        XCTAssertEqual(UploadConfirmationPolicy.confirmationPollBackoff(elapsedSinceParked: 120), 60)
        XCTAssertEqual(
            UploadConfirmationPolicy.confirmationPollBackoff(elapsedSinceParked: 3_599), 60,
            "The steady state must be capped at 60s no matter how long the row has been parked"
        )
    }

    // MARK: - Helpers

    private func makeDocument(named name: String) throws -> URL {
        let url = watchDirectory.appendingPathComponent(name)
        try Data("%PDF-1.4 poll-backoff-test".utf8).write(to: url)
        return url
    }

    private func queueItem(for url: URL, taskID: String? = nil) -> QueueItem {
        QueueItem(
            id: 1, filePath: url.path, status: .pending, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970,
            fileSize: 22, skippedReason: nil, fileHash: nil, taskID: taskID
        )
    }

    private func awaitingItem(
        for url: URL, taskID: String, updatedAt: Double = Date().timeIntervalSince1970
    ) -> QueueItem {
        QueueItem(
            id: 1, filePath: url.path, status: .awaitingConfirmation, retries: 0, lastError: nil,
            nextRetryAt: nil, createdAt: updatedAt,
            updatedAt: updatedAt, fileSize: 22, skippedReason: nil,
            fileHash: nil, taskID: taskID
        )
    }

    private func runBatch(repository: RecordingRepository, client: ReceiptClient) async {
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
            postUploadAction: PostUploadAction.moveToArchive.rawValue,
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
