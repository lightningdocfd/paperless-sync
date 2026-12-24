// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

// Split out of SyncEngineTests.swift: upload preview, routing, post-upload actions, SHA256
// hashing, and cancellation behaviour.
    // A slow uploader that sleeps so the task can be cancelled mid-flight.
    final class SlowUploadClient: @unchecked Sendable, PaperlessUploading {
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
        ) async throws -> Bool { false }
        func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState { .unknown }
        func upload(
            filePath: String,
            routing: SyncRoutingDecision,
            uploadConfig: UploadConfig,
            timeout: TimeInterval?,
            progressHandler: (@Sendable (UploadProgress) -> Void)?
        ) async throws -> UploadReceipt {
            // Sleep long enough that the wrapping task can be cancelled.
            try await Task.sleep(for: .seconds(30))
            return UploadReceipt(taskID: nil, confirmation: .confirmed(documentID: nil))
        }
    }

extension SyncEngineTests {
    func testUploadPreviewDetectsMissingFile() async throws {
        let queue = MockQueueRepository()
        let item = QueueItem(
            id: 1,
            filePath: "/tmp/does-not-exist-\(UUID().uuidString).pdf",
            status: .pending,
            retries: 0,
            lastError: nil,
            nextRetryAt: nil,
            createdAt: 0,
            updatedAt: 0,
            fileSize: 10,
            skippedReason: nil,
            fileHash: nil
        )

        let preview = try await UploadPreviewBuilder.build(
            for: item,
            runtimeConfig: makePreviewRuntimeConfig(),
            syncRepo: queue
        )

        XCTAssertEqual(preview.outcome, .likelySkip)
        XCTAssertEqual(preview.outcomeReason, "File is missing and would fail immediately.")
    }

    func testUploadPreviewDetectsOversizedFile() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("paperlesssync-preview-size-\(UUID().uuidString).pdf")
        try Data("test".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let queue = MockQueueRepository()
        let runtimeConfig = makePreviewRuntimeConfig(maxFileSizeBytes: 2)
        let item = QueueItem(
            id: 2,
            filePath: tempFile.path,
            status: .pending,
            retries: 0,
            lastError: nil,
            nextRetryAt: nil,
            createdAt: 0,
            updatedAt: 0,
            fileSize: 4,
            skippedReason: nil,
            fileHash: nil
        )

        let preview = try await UploadPreviewBuilder.build(
            for: item,
            runtimeConfig: runtimeConfig,
            syncRepo: queue
        )

        XCTAssertEqual(preview.outcome, .likelySkip)
        XCTAssertEqual(preview.outcomeReason, "File exceeds the configured upload size limit.")
    }

    func testUploadPreviewIncludesTagsAndCorrespondent() async throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("Invoices")
            .appendingPathComponent("2026")
            .appendingPathComponent("statement.pdf")
        try FileManager.default.createDirectory(at: tempFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("test".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile.deletingLastPathComponent().deletingLastPathComponent()) }

        let queue = MockQueueRepository()
        let runtimeConfig = makePreviewRuntimeConfig(
            watchPaths: [FileManager.default.temporaryDirectory.appendingPathComponent("Invoices").path],
            correspondentMappings: ["Invoices": "Finance Team"]
        )
        let item = QueueItem(
            id: 3,
            filePath: tempFile.path,
            status: .pending,
            retries: 0,
            lastError: nil,
            nextRetryAt: nil,
            createdAt: 0,
            updatedAt: 0,
            fileSize: 4,
            skippedReason: nil,
            fileHash: nil
        )

        let preview = try await UploadPreviewBuilder.build(
            for: item,
            runtimeConfig: runtimeConfig,
            syncRepo: queue
        )

        XCTAssertEqual(preview.outcome, UploadPreview.Outcome.ready)
        XCTAssertEqual(preview.tags, ["Invoices", "2026"])
        XCTAssertEqual(preview.correspondent, "Finance Team")
    }

    func testUploadPreviewDetectsLocalHashDuplicate() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("paperlesssync-preview-hash-\(UUID().uuidString).pdf")
        try Data("test".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let queue = MockQueueRepository()
        let hash = try ChecksumUtility.computeSHA256(path: tempFile.path)
        queue.existingHashes.insert(hash)

        let item = QueueItem(
            id: 4,
            filePath: tempFile.path,
            status: .pending,
            retries: 0,
            lastError: nil,
            nextRetryAt: nil,
            createdAt: 0,
            updatedAt: 0,
            fileSize: 4,
            skippedReason: nil,
            fileHash: nil
        )

        let preview = try await UploadPreviewBuilder.build(
            for: item,
            runtimeConfig: makePreviewRuntimeConfig(enableHashDedup: true),
            syncRepo: queue
        )

        XCTAssertEqual(preview.outcome, .likelySkip)
        XCTAssertEqual(preview.computedHash, hash)
    }

    func testRoutingAddsFolderAndFilenameTagsAndDocumentType() {
        let decision = SyncRouting.decide(
            filePath: "/tmp/Invoices/2026/acme-invoice-final.pdf",
            watchPaths: ["/tmp/Invoices"],
            exclusions: .none,
            applyFolderTags: true,
            rootCorrespondentMappings: [:],
            folderTagRules: ["2026": "yearly, finance"],
            filenameTagRules: ["invoice": "billing"],
            filenameCorrespondentRules: ["acme": "Acme Corp"],
            documentTypeRules: ["invoice": "Invoice"]
        )

        XCTAssertEqual(decision.tags, ["Invoices", "2026", "yearly", "finance", "billing"])
        XCTAssertEqual(decision.correspondent, "Acme Corp")
        XCTAssertEqual(decision.documentType, "Invoice")
    }

    func testPostUploadActionMovesFileToArchive() throws {
        let sourceDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archiveDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        let sourceFile = sourceDirectory.appendingPathComponent("document.pdf")
        try Data("test".utf8).write(to: sourceFile)
        defer {
            try? FileManager.default.removeItem(at: sourceDirectory)
            try? FileManager.default.removeItem(at: archiveDirectory)
        }

        try SyncRouting.applyPostUploadAction(
            rawValue: PostUploadAction.moveToArchive.rawValue,
            archiveFolderPath: archiveDirectory.path,
            sourcePath: sourceFile.path
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveDirectory.appendingPathComponent("document.pdf").path))
    }

    private func makePreviewRuntimeConfig(
        maxFileSizeBytes: Int64 = 0,
        watchPaths: [String] = [],
        correspondentMappings: [String: String] = [:],
        enableHashDedup: Bool = false,
        applyFolderTags: Bool = true
    ) -> SyncRuntimeConfig {
        SyncRuntimeConfig(
            debounceInterval: 0,
            maxRetries: 3,
            maxFileSizeBytes: maxFileSizeBytes,
            showUploadProgress: false,
            uploadConfig: UploadConfig(
                paperlessURL: "https://example.com",
                apiToken: "token",
                username: "",
                password: "",
                applyFolderTags: applyFolderTags,
                skipDuplicates: false,
                correspondentMappings: correspondentMappings,
                folderTagRules: [:],
                filenameTagRules: [:],
                filenameCorrespondentRules: [:],
                documentTypeRules: [:],
                postUploadAction: PostUploadAction.keep.rawValue,
                archiveFolderPath: "",
                extraHeaders: [:]
            ),
            watchPaths: watchPaths,
            exclusionRules: ExclusionRules(),
            networkShouldPause: false,
            maxConcurrentUploads: 1,
            enableHashDedup: enableHashDedup,
            enableServerSideDedup: false,
            correspondentMappings: correspondentMappings,
            notificationsEnabled: false,
            notificationMode: "both",
            pauseOnLowPowerMode: false,
            pauseOnBattery: false,
            isLowPowerMode: false,
            isOnBattery: false
        )
    }

    // MARK: - Phase 7: SHA256 Hashing

    func testComputeSHA256() throws {
        // Create a temp file with known content
        let tempDir = FileManager.default.temporaryDirectory
        let tempFile = tempDir.appendingPathComponent("sha256-test-\(UUID().uuidString).txt")
        try Data("Hello, Paperless Sync!".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let hash = try ChecksumUtility.computeSHA256(path: tempFile.path)
        XCTAssertEqual(hash.count, 64, "SHA256 hash should be 64 hex chars")

        // Same file should produce same hash (deterministic)
        let hash2 = try ChecksumUtility.computeSHA256(path: tempFile.path)
        XCTAssertEqual(hash, hash2, "Same file content should produce same hash")
    }

    func testComputeSHA256DifferentContent() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let file1 = tempDir.appendingPathComponent("sha256-a-\(UUID().uuidString).txt")
        let file2 = tempDir.appendingPathComponent("sha256-b-\(UUID().uuidString).txt")
        try Data("Content A".utf8).write(to: file1)
        try Data("Content B".utf8).write(to: file2)
        defer {
            try? FileManager.default.removeItem(at: file1)
            try? FileManager.default.removeItem(at: file2)
        }

        let hash1 = try ChecksumUtility.computeSHA256(path: file1.path)
        let hash2 = try ChecksumUtility.computeSHA256(path: file2.path)
        XCTAssertNotEqual(hash1, hash2, "Different content should produce different hashes")
    }

    func testComputeSHA256EmptyFile() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let emptyFile = tempDir.appendingPathComponent("sha256-empty-\(UUID().uuidString).txt")
        try Data().write(to: emptyFile)
        defer { try? FileManager.default.removeItem(at: emptyFile) }

        let hash = try ChecksumUtility.computeSHA256(path: emptyFile.path)
        // SHA256 of empty data is a well-known constant
        XCTAssertEqual(hash, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    // MARK: - isSyncing cleared on cancellation

    func testProcessBatchClearsSyncingStateOnCancellation() async throws {
        // Uses a slow-uploading mock so there is time to cancel mid-batch.
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperlesssync-cancel-\(UUID().uuidString).pdf")
        try Data("cancel-test".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let queue = MockQueueRepository()
        queue.items = [makePendingQueueItem(id: 55, path: tempFile.path, fileSize: 11)]

        let reporter = MockProgressReporter()
        let runtimeConfig = makeTestRuntimeConfig(
            watchPaths: [FileManager.default.temporaryDirectory.path],
            showUploadProgress: false
        )

        let engine = SyncEngine(
            client: SlowUploadClient(),
            syncRepo: queue,
            cacheRepo: queue,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: reporter
        )

        let batchTask = Task { await engine.runOneBatchForTesting() }
        // Give the batch time to set isSyncing = true before cancelling.
        try await Task.sleep(for: .milliseconds(50))
        batchTask.cancel()
        await batchTask.value

        let transitions = await reporter.recordedTransitions()
        // setSyncing(true) must have fired at least once, and the final state must be false.
        XCTAssertTrue(transitions.contains(true), "setSyncing(true) must fire when a batch starts")
        XCTAssertEqual(transitions.last, false, "isSyncing must be cleared to false after cancellation")
    }
}
