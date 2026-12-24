// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

/// Coverage for confirming an upload by checksum when the server's 2xx carried no consume-task id
/// at all (very old servers, or a proxy that rewrites the response body).
///
/// `SyncEngine+Upload.parkForConfirmation` used to throw `UploadNotConfirmedError` in this case,
/// sending a `moveToArchive`/`trash` row back through the retry path — which re-uploads the same
/// bytes up to `maxRetries` times, creating duplicates on a server that stores them, and then fails
/// anyway. These tests pin the replacement: the row parks with a NULL task id and a computed hash,
/// and a later cycle asks the server whether it already holds that checksum instead of guessing by
/// re-uploading. Shares `RecordingRepository` and `ReceiptClient` with
/// `PostUploadConfirmationGateTests`.
final class ChecksumConfirmationTests: XCTestCase {

    private var watchDirectory: URL!
    private var archiveDirectory: URL!

    override func setUpWithError() throws {
        watchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("checksum-watch-\(UUID().uuidString)", isDirectory: true)
        archiveDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("checksum-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let watchDirectory { try? FileManager.default.removeItem(at: watchDirectory) }
        if let archiveDirectory { try? FileManager.default.removeItem(at: archiveDirectory) }
        watchDirectory = nil
        archiveDirectory = nil
    }

    /// A receipt with no task id must park the row for checksum confirmation instead of throwing
    /// and rejoining the retry path — the file must be left alone and nothing re-uploaded.
    func testNoTaskIDParksTheRowByChecksumInsteadOfRetrying() async throws {
        let source = try makeDocument(named: "no-task-id.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        let client = ReceiptClient(receipt: .unverified("no consume-task identifier"))

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(archivedFilenames(), [], "Nothing may be archived before checksum confirmation")

        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .awaitingConfirmation, "Must park, not throw and retry")
        XCTAssertNil(update.note, "A checksum park carries no task id")
        XCTAssertFalse(repository.storedFileHashes.isEmpty, "A hash must be computed and stored to confirm by later")
    }

    /// The later cycle: the server now shows the checksum, so the row is treated exactly like a
    /// successful task poll — archived and recorded done, with no second upload.
    func testChecksumFoundOnALaterCycleRunsThePostUploadAction() async throws {
        let source = try makeDocument(named: "checksum-found.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        repository.claimsPending = false
        let realHash = try ChecksumUtility.computeSHA256(url: source)
        repository.seedAwaiting([awaitingItem(for: source, fileHash: realHash)])
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [true])

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0, "Confirming by checksum must never re-send the document")
        let queries = await client.checksumQueries
        XCTAssertEqual(queries, [realHash])
        XCTAssertEqual(archivedFilenames(), ["checksum-found.pdf"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))

        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .done)
    }

    /// The server does not (yet) show the checksum. This must be treated like a task still
    /// running: the row stays parked, untouched, and no retry is spent while inside the window.
    func testChecksumNotFoundLeavesTheRowParkedWithoutSpendingARetry() async throws {
        let source = try makeDocument(named: "checksum-missing.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        repository.claimsPending = false
        repository.seedAwaiting([awaitingItem(for: source, fileHash: "def456")])
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [false])

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(archivedFilenames(), [])
        XCTAssertTrue(
            repository.statusUpdates.isEmpty,
            "A checksum not yet on the server must not move the row anywhere or spend a retry"
        )
        XCTAssertFalse(repository.pollAfterDates.isEmpty, "The next poll must still be scheduled with backoff")
    }

    /// With neither a task id nor a hash to fall back on, the original behaviour is preserved: the
    /// row rejoins the retry path via `UploadNotConfirmedError`, and the file is left in place.
    func testNoTaskIDAndNoHashFallsBackToTheRetryPath() async throws {
        let source = try makeDocument(named: "no-task-no-hash.pdf")
        let repository = RecordingRepository(item: queueItem(for: source))
        let client = ReceiptClient(
            receipt: .unverified("no consume-task identifier"),
            computeSHA256Error: NSError(domain: "test", code: 1)
        )

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(archivedFilenames(), [])
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .pending, "No task id and no hash must still rejoin the retry path")
        XCTAssertTrue(update.incrementRetry)
        let note = try XCTUnwrap(update.note)
        XCTAssertTrue(note.contains("not confirmed"), "Unexpected note: \(note)")
    }

    /// A retry that finds its checksum already on the server must still check the file's identity
    /// before archiving/trashing — the same rule `finalizeConfirmedUpload` applies to a task-based
    /// confirmation. A file edited since the row was queued must be re-queued instead of acted on,
    /// even though the server does hold the earlier content under this checksum.
    func testChecksumFoundOnRetryStillRequeuesWhenFileChangedSinceQueued() async throws {
        let source = try makeDocument(named: "checksum-found-but-changed.pdf")
        // The stored size no longer matches the file now on disk, simulating an edit that landed
        // after the row was queued but before this retry ran.
        let repository = RecordingRepository(item: queueItem(for: source, fileHash: "abc123", fileSize: 999))
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [true])

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "The edited file must not be touched")
        XCTAssertEqual(archivedFilenames(), [], "Stale content must never be archived")
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .pending, "Must rejoin the retry path rather than being closed out")
        let deferral = try XCTUnwrap(repository.deferrals.last, "Identity must be refreshed via deferWithoutRetry")
        XCTAssertTrue(deferral.clearFileIdentity)
        XCTAssertNotEqual(deferral.freshFileSize, 999)
    }

    /// The known gap this fix closes: a row parked `awaiting_confirmation` by checksum (no task
    /// id) expires back to `pending` while still keeping its hash. If the user then switches the
    /// post-upload action to `keep` — which does not require confirmation — before the row is
    /// retried, the old gate (`needsConfirmation && hash != nil`, recomputed from the *live*
    /// setting) skipped the checksum re-check entirely and sent the bytes again, creating a
    /// duplicate on a server that stores duplicates. The gate must key off the row having a hash
    /// and a prior upload attempt, not off what the post-upload action happens to be right now.
    func testDuplicateCheckStillRunsAfterPostUploadActionSwitchedToKeepWhileRowWasParked() async throws {
        let source = try makeDocument(named: "action-switched-to-keep.pdf")
        // Mirrors the row state after `expireConfirmationIfStale` sends a checksum park back to
        // `pending`: hash retained, last_error set to the expiry reason, retries untouched at 0.
        let repository = RecordingRepository(
            item: QueueItem(
                id: 1, filePath: source.path, status: .pending, retries: 0,
                lastError: "Upload not confirmed (the server does not yet show this checksum)",
                nextRetryAt: nil, createdAt: Date().timeIntervalSince1970,
                updatedAt: Date().timeIntervalSince1970, fileSize: 22, skippedReason: nil,
                fileHash: "abc123", taskID: nil,
                uploadAttempted: true
            )
        )
        let client = ReceiptClient(receipt: .unverified("should never be reached"), checksumResults: [true])

        // The action is now `keep` — it no longer requires confirmation — but the row already has
        // a hash from its earlier checksum park and must still be checked before re-uploading.
        await runBatch(repository: repository, client: client, action: .keep)

        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0, "A row with a known-good checksum must never be re-uploaded just because the action changed")
        let queries = await client.checksumQueries
        XCTAssertEqual(queries, ["abc123"])
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .done)
    }

    /// A manual "Retry" from the History view (`QueueRepository.retryItem`) resets `retries` to 0
    /// and `last_error` to nil on any non-`processing` row, including one parked by checksum. A
    /// gate keyed off retry count or a non-nil error would therefore go right back to skipping the
    /// checksum re-check for exactly the row it exists to protect — the row must still be checked
    /// by hash alone.
    func testDuplicateCheckStillRunsAfterManualRetryResetsRetriesAndLastError() async throws {
        let source = try makeDocument(named: "manual-retry-reset.pdf")
        let realHash = try ChecksumUtility.computeSHA256(url: source)
        let repository = RecordingRepository(
            item: QueueItem(
                id: 1, filePath: source.path, status: .pending, retries: 0, lastError: nil,
                nextRetryAt: nil, createdAt: Date().timeIntervalSince1970,
                updatedAt: Date().timeIntervalSince1970, fileSize: 22, skippedReason: nil,
                fileHash: realHash, taskID: nil,
                uploadAttempted: true
            )
        )
        let client = ReceiptClient(receipt: .unverified("should never be reached"), checksumResults: [true])

        await runBatch(repository: repository, client: client, action: .moveToArchive)

        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0, "A manual retry must not defeat the checksum re-check")
        XCTAssertEqual(archivedFilenames(), ["manual-retry-reset.pdf"])
        let update = try XCTUnwrap(repository.statusUpdates.last)
        XCTAssertEqual(update.status, .done)
    }

    // MARK: - Helpers

    private func makeDocument(named name: String) throws -> URL {
        let url = watchDirectory.appendingPathComponent(name)
        try Data("%PDF-1.4 checksum-test".utf8).write(to: url)
        // Past SyncEngine's upload-time freshness guard (minimumUploadQuietPeriod): these tests
        // exercise the engine directly, bypassing FileEventIntake's own quiet period.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path)
        return url
    }

    private func archivedFilenames() -> [String] {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: archiveDirectory.path)) ?? []
        return contents.filter { $0 != ".DS_Store" }.sorted()
    }

    private func queueItem(for url: URL, fileHash: String? = nil, fileSize: Int64 = 22) -> QueueItem {
        QueueItem(
            id: 1, filePath: url.path, status: .pending, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970,
            fileSize: fileSize, skippedReason: nil, fileHash: fileHash, taskID: nil,
            uploadAttempted: fileHash != nil
        )
    }

    private func awaitingItem(
        for url: URL, fileHash: String, updatedAt: Double = Date().timeIntervalSince1970
    ) -> QueueItem {
        QueueItem(
            id: 1, filePath: url.path, status: .awaitingConfirmation, retries: 0, lastError: nil,
            nextRetryAt: nil, createdAt: updatedAt, updatedAt: updatedAt, fileSize: 22, skippedReason: nil,
            fileHash: fileHash, taskID: nil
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
