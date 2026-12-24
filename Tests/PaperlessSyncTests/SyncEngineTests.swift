// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

final class SyncEngineTests: XCTestCase {

    func testSafePaperlessURLForLogsRemovesCredentialsAndQuery() {
        let safeURL = SyncEngine.safePaperlessURLForLogs("https://alice:supersecret@example.com/api/documents/?token=abc")

        XCTAssertEqual(safeURL, "https://example.com/api/documents/")
    }

    func testSafePaperlessURLForLogsReturnsInvalidPlaceholderForMalformedURL() {
        let safeURL = SyncEngine.safePaperlessURLForLogs("not a url at all")

        XCTAssertEqual(safeURL, "<invalid-url>")
    }

    func testForceSyncInterruptsCycleDelay() async {
        let runtimeConfig = SyncRuntimeConfig(
            debounceInterval: 0,
            maxRetries: 3,
            maxFileSizeBytes: 0,
            showUploadProgress: false,
            uploadConfig: UploadConfig(
                paperlessURL: "https://example.com",
                apiToken: "",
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
            ),
            watchPaths: [],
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
        let mockRepo = MockQueueRepository()
        let engine = SyncEngine(
            client: MockUploadClient(),
            syncRepo: mockRepo,
            cacheRepo: mockRepo,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: MockProgressReporter()
        )
        let clock = ContinuousClock()
        let start = clock.now

        let waiter = Task {
            await engine.waitForNextCycleSignal(timeout: .seconds(5))
            return clock.now
        }

        try? await Task.sleep(for: .milliseconds(150))
        await engine.forceSync()

        let end = await waiter.value
        XCTAssertLessThan(start.duration(to: end), .seconds(1), "forceSync should wake the engine promptly")
    }

    func testProcessBatchUsesInjectedDependencies() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("paperlesssync-sync-engine-\(UUID().uuidString).pdf")
        try Data("test".utf8).write(to: tempFile)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: tempFile.path)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let queue = MockQueueRepository()
        queue.items = [
            QueueItem(
                id: 42,
                filePath: tempFile.path,
                status: .pending,
                retries: 0,
                lastError: nil,
                nextRetryAt: nil,
                createdAt: Date().timeIntervalSince1970,
                updatedAt: Date().timeIntervalSince1970,
                fileSize: 4,
                skippedReason: nil,
                fileHash: nil
            )
        ]

        let uploader = MockUploadClient()
        let reporter = MockProgressReporter()
        let runtimeConfig = makeTestRuntimeConfig(
            watchPaths: [FileManager.default.temporaryDirectory.path]
        )

        let engine = SyncEngine(
            client: uploader,
            syncRepo: queue,
            cacheRepo: queue,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: reporter
        )

        await engine.runOneBatchForTesting()

        let uploadedPaths = await uploader.uploadedPaths
        let transitions = await reporter.recordedTransitions()
        let progressEvents = await reporter.recordedProgressEvents()

        XCTAssertEqual(queue.statusUpdates.map(\.1), ["done"])
        XCTAssertEqual(uploadedPaths, [tempFile.path])
        XCTAssertEqual(transitions, [true, false])
        XCTAssertGreaterThan(progressEvents, 0)
    }

    /// Item 6: `resetAllProcessingItems` only ever runs once, at startup, so a row that crashes or
    /// hangs mid-upload is never reclaimed after that. `resetExpiredLeases` has to run every cycle
    /// instead, with a lease long enough to never reclaim a row a live upload still holds.
    func testProcessBatchResetsExpiredLeasesEveryCycle() async throws {
        let queue = MockQueueRepository()
        let runtimeConfig = makeTestRuntimeConfig(watchPaths: [FileManager.default.temporaryDirectory.path])

        let engine = SyncEngine(
            client: MockUploadClient(),
            syncRepo: queue,
            cacheRepo: queue,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: MockProgressReporter()
        )

        await engine.runOneBatchForTesting()

        XCTAssertEqual(queue.resetExpiredLeasesCalls, [SyncEngine.processingLeaseTimeout])
    }

    /// Item 15: `snapshotNeedsRefresh` was time-only, so switching servers (primary/secondary
    /// fallback, or editing the URL) kept dedup consulting the OLD server's cached manifest for up
    /// to an hour — silently skipping uploads to the new server as "already there". A target URL
    /// change must force a refresh immediately, even moments after the last one.
    func testSnapshotRefreshesImmediatelyWhenTheTargetURLChanges() async throws {
        let queue = MockQueueRepository()
        let uploader = MockUploadClient()
        let engine = SyncEngine(
            client: uploader,
            syncRepo: queue,
            cacheRepo: queue,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig()),
            progressReporter: MockProgressReporter()
        )

        let firstConfig = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(paperlessURL: "https://primary.example.com")
        )
        await engine.refreshSnapshotIfStale(syncCfg: firstConfig)

        // Immediately after — well inside the hour-long time-based cache window.
        let secondConfig = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(paperlessURL: "https://secondary.example.com")
        )
        await engine.refreshSnapshotIfStale(syncCfg: secondConfig)

        let calls = await uploader.fetchRemoteManifestCalls
        XCTAssertEqual(
            calls.map(\.absoluteString), ["https://primary.example.com", "https://secondary.example.com"],
            "A target URL change must force an immediate re-fetch, not wait out the time-based cache"
        )

        // A third call with the SAME URL, still well inside the window, must not re-fetch again.
        await engine.refreshSnapshotIfStale(syncCfg: secondConfig)
        let callsAfterRepeat = await uploader.fetchRemoteManifestCalls
        XCTAssertEqual(callsAfterRepeat.count, 2, "An unchanged URL must still respect the time-based cache")
    }

    func testRepeatedAuthFailuresActivateAuthPauseReporting() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("paperlesssync-auth-pause-\(UUID().uuidString).pdf")
        try Data("test".utf8).write(to: tempFile)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: tempFile.path)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let queue = MockQueueRepository()
        queue.items = [
            QueueItem(
                id: 7,
                filePath: tempFile.path,
                status: .pending,
                retries: 0,
                lastError: nil,
                nextRetryAt: nil,
                createdAt: Date().timeIntervalSince1970,
                updatedAt: Date().timeIntervalSince1970,
                fileSize: 4,
                skippedReason: nil,
                fileHash: nil
            )
        ]

        let uploader = MockUploadClient()
        await uploader.setUploadError(NetworkError.unauthorized)
        let reporter = MockProgressReporter()
        let runtimeConfig = makeTestRuntimeConfig(
            watchPaths: [FileManager.default.temporaryDirectory.path],
            showUploadProgress: false
        )

        let engine = SyncEngine(
            client: uploader,
            syncRepo: queue,
            cacheRepo: queue,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: reporter
        )

        for _ in 0..<5 {
            await engine.runOneBatchForTesting()
        }

        let authTransitions = await reporter.recordedAuthPauseTransitions()
        XCTAssertTrue(authTransitions.contains(true))
    }

    func testInvalidPaperlessURLSkipsLiveDedupCheckAndStillUploads() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("paperlesssync-invalid-url-\(UUID().uuidString).pdf")
        try Data("test".utf8).write(to: tempFile)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: tempFile.path)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let queue = MockQueueRepository()
        queue.items = [
            QueueItem(
                id: 99,
                filePath: tempFile.path,
                status: .pending,
                retries: 0,
                lastError: nil,
                nextRetryAt: nil,
                createdAt: Date().timeIntervalSince1970,
                updatedAt: Date().timeIntervalSince1970,
                fileSize: 4,
                skippedReason: nil,
                fileHash: nil
            )
        ]

        let uploader = MockUploadClient()
        let reporter = MockProgressReporter()
        let runtimeConfig = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(paperlessURL: "not a url at all"),
            watchPaths: [FileManager.default.temporaryDirectory.path],
            showUploadProgress: false,
            enableHashDedup: true,
            enableServerSideDedup: true
        )

        let engine = SyncEngine(
            client: uploader,
            syncRepo: queue,
            cacheRepo: queue,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: reporter
        )

        await engine.runOneBatchForTesting()

        let uploadedPaths = await uploader.uploadedPaths
        let liveHashChecks = await uploader.recordedLiveHashChecks()
        let engineStalledTransitions = await reporter.recordedEngineStalledTransitions()

        XCTAssertEqual(uploadedPaths, [tempFile.path], "The file should still be uploaded when the live dedup check is skipped.")
        XCTAssertTrue(liveHashChecks.isEmpty, "Malformed Paperless URLs should skip the live dedup API check instead of crashing.")
        XCTAssertFalse(engineStalledTransitions.contains(true), "Engine should not be stalled on success.")
    }

    /// The upload-time freshness guard: a file modified moments ago must not be hashed or
    /// uploaded even though it already cleared `FileEventIntake`'s own quiet period (e.g. a row
    /// that survived a restart, or a file edited again right after being queued). It should be
    /// deferred back to pending without spending a retry, then uploaded once its mtime is old
    /// enough.
    func testRecentlyModifiedFileIsDeferredNotUploadedThenUploadedOnceQuiet() async throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperlesssync-freshness-guard-\(UUID().uuidString).pdf")
        try Data("test".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: tempFile.path)

        let queue = MockQueueRepository()
        let item = QueueItem(
            id: 99,
            filePath: tempFile.path,
            status: .pending,
            retries: 0,
            lastError: nil,
            nextRetryAt: nil,
            createdAt: Date().timeIntervalSince1970,
            updatedAt: Date().timeIntervalSince1970,
            fileSize: 4,
            skippedReason: nil,
            fileHash: nil
        )
        queue.items = [item]

        let uploader = MockUploadClient()
        let runtimeConfig = makeTestRuntimeConfig(watchPaths: [FileManager.default.temporaryDirectory.path])
        let engine = SyncEngine(
            client: uploader,
            syncRepo: queue,
            cacheRepo: queue,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: MockProgressReporter()
        )

        await engine.runOneBatchForTesting()

        var uploadedPaths = await uploader.uploadedPaths
        XCTAssertTrue(uploadedPaths.isEmpty, "A file modified 0s ago must not be uploaded")
        XCTAssertEqual(queue.deferrals.count, 1)
        XCTAssertEqual(queue.statusUpdates.map(\.1), ["pending"])
        XCTAssertEqual(item.retries, 0, "Deferring for freshness must not spend a retry")
        XCTAssertGreaterThan(queue.deferrals[0].until, Date(), "Row should be released back with a future next_retry_at")

        // Age the file past the 2s quiet period and run another cycle: it should now upload.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3)], ofItemAtPath: tempFile.path
        )
        await engine.runOneBatchForTesting()

        uploadedPaths = await uploader.uploadedPaths
        XCTAssertEqual(uploadedPaths, [tempFile.path], "Once quiet for 2s the file should upload")
    }
}

extension SyncEngineTests {
    /// A camera or scanner with a wrong clock stamps files in the future. That is not "still being
    /// written": the freshness guard must let such a file through on the first cycle instead of
    /// deferring it by the whole clock skew.
    func testFileWithFutureMtimeIsUploadedImmediately() async throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperlesssync-future-mtime-\(UUID().uuidString).pdf")
        try Data("test".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(3_600)], ofItemAtPath: tempFile.path
        )

        let queue = MockQueueRepository()
        queue.items = [
            QueueItem(
                id: 100, filePath: tempFile.path, status: .pending, retries: 0, lastError: nil,
                nextRetryAt: nil, createdAt: Date().timeIntervalSince1970,
                updatedAt: Date().timeIntervalSince1970, fileSize: 4, skippedReason: nil, fileHash: nil
            )
        ]
        let uploader = MockUploadClient()
        let runtimeConfig = makeTestRuntimeConfig(watchPaths: [FileManager.default.temporaryDirectory.path])
        let engine = SyncEngine(
            client: uploader, syncRepo: queue, cacheRepo: queue, isOpenProvider: { true },
            notifier: MockNotifier(), runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: MockProgressReporter()
        )

        await engine.runOneBatchForTesting()

        let uploadedPaths = await uploader.uploadedPaths
        XCTAssertEqual(uploadedPaths, [tempFile.path], "A future mtime must not defer the upload")
        XCTAssertTrue(queue.deferrals.isEmpty)
    }
}
