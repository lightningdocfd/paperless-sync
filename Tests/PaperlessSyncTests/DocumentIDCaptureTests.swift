// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSync

/// The engine records the Paperless document id on every confirmation route, and the production
/// `PaperlessClient` returns it when reached through `any PaperlessUploading`.
final class DocumentIDCaptureTests: XCTestCase {
    private var watchDirectory = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        watchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("docid-capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: watchDirectory)
    }

    func testDirectConfirmedReceiptRecordsDocumentID() async throws {
        let item = try makeItem(named: "direct.pdf", status: .pending)
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: UploadReceipt(taskID: nil, confirmation: .confirmed(documentID: 77)))
        await runBatch(repo, client)
        XCTAssertEqual(repo.documentIDs[item.id], 77)
        XCTAssertEqual(repo.statusUpdates.last?.status, .done)
    }

    func testTaskSuccessRecordsDocumentID() async throws {
        let item = try makeItem(named: "poll.pdf", status: .awaitingConfirmation, taskID: "task-1")
        let repo = RecordingRepository(item: item)
        repo.claimsPending = false
        repo.seedAwaiting([item])
        let client = ReceiptClient(receipt: .unverified("x", taskID: "task-1"), taskStates: [.success(documentID: 123)])
        await runBatch(repo, client)
        XCTAssertEqual(repo.documentIDs[item.id], 123)
        XCTAssertEqual(repo.statusUpdates.last?.status, .done)
    }

    func testChecksumConfirmationRecordsDocumentID() async throws {
        let item = try makeItem(named: "checksum.pdf", status: .awaitingConfirmation, hash: "abc")
        let repo = RecordingRepository(item: item)
        repo.claimsPending = false
        repo.seedAwaiting([item])
        let client = ReceiptClient(
            receipt: .unverified("x"), checksumResults: [true], checksumDocumentIDs: [314]
        )
        await runBatch(repo, client)
        XCTAssertEqual(repo.documentIDs[item.id], 314)
    }

    func testRetryPrePollOfStoredTaskRecordsDocumentID() async throws {
        let item = try makeItem(named: "resume.pdf", status: .pending, taskID: "task-r")
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x", taskID: "task-r"), taskStates: [.success(documentID: 456)])
        await runBatch(repo, client)
        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0)
        XCTAssertEqual(repo.documentIDs[item.id], 456)
    }

    func testRetryChecksumPathRecordsDocumentID() async throws {
        let item = try makeItem(named: "retry-checksum.pdf", status: .pending, hash: "def")
        let repo = RecordingRepository(item: item)
        let client = ReceiptClient(
            receipt: .unverified("x"), checksumResults: [true], checksumDocumentIDs: [808]
        )
        await runBatch(repo, client)
        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0, "an already-stored checksum must not be re-uploaded")
        XCTAssertEqual(repo.documentIDs[item.id], 808)
    }

    func testFailedTaskRecordsNoDocumentID() async throws {
        let item = try makeItem(named: "fail.pdf", status: .awaitingConfirmation, taskID: "task-f")
        let repo = RecordingRepository(item: item)
        repo.claimsPending = false
        repo.seedAwaiting([item])
        let client = ReceiptClient(
            receipt: .unverified("x", taskID: "task-f"), taskStates: [.failure(message: "boom")]
        )
        await runBatch(repo, client)
        XCTAssertTrue(repo.documentIDs.isEmpty)
    }

    // MARK: - Production dispatch through the protocol

    /// The ID must come back through `any PaperlessUploading`, not only on the concrete client.
    func testFindDocumentByHashReachesPaperlessClientThroughTheProtocol() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                pathPrefix: "/api/documents/",
                response: LoopbackTestServer.json("{\"count\":1,\"results\":[{\"id\":99,\"checksum\":\"DEADBEEF\"}]}")
            )
        ])
        server.start()
        defer { server.stop() }
        let base = try XCTUnwrap(URL(string: server.baseURLString))

        let uploading: any PaperlessUploading = PaperlessClient(tokenStore: InMemoryTokenStoreForDocID())
        let found = try await uploading.findDocumentByHash(
            hash: "deadbeef", baseURL: base, credentials: PaperlessCredentials(apiToken: "t"), extraHeaders: [:]
        )
        XCTAssertTrue(found.exists)
        XCTAssertEqual(found.documentID, 99)
    }

    func testRowsWithoutChecksumFieldsYieldIDOnlyForASingleMatch() async throws {
        let single = try await lookup(body: "{\"count\":1,\"results\":[{\"id\":5}]}")
        XCTAssertEqual(single.documentID, 5)
        XCTAssertTrue(single.exists)

        let several = try await lookup(body: "{\"count\":2,\"results\":[{\"id\":5},{\"id\":6}]}")
        XCTAssertTrue(several.exists)
        XCTAssertNil(several.documentID, "never guess among several candidates")

        let none = try await lookup(body: "{\"count\":0,\"results\":[]}")
        XCTAssertFalse(none.exists)
        XCTAssertNil(none.documentID)
    }

    func testDefaultFindDocumentByHashFallsBackToExistenceOnly() async throws {
        let client = ChecksumOnlyClient()
        let base = try XCTUnwrap(URL(string: "https://example.com"))
        let found = try await (client as any PaperlessUploading).findDocumentByHash(
            hash: "h", baseURL: base, credentials: PaperlessCredentials(apiToken: "t"), extraHeaders: [:]
        )
        XCTAssertTrue(found.exists)
        XCTAssertNil(found.documentID)
    }

    private func lookup(body: String) async throws -> (exists: Bool, documentID: Int?) {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(pathPrefix: "/api/documents/", response: LoopbackTestServer.json(body))
        ])
        server.start()
        defer { server.stop() }
        let base = try XCTUnwrap(URL(string: server.baseURLString))
        let uploading: any PaperlessUploading = PaperlessClient(tokenStore: InMemoryTokenStoreForDocID())
        return try await uploading.findDocumentByHash(
            hash: "deadbeef", baseURL: base, credentials: PaperlessCredentials(apiToken: "t"), extraHeaders: [:]
        )
    }

    // MARK: - Helpers

    private func makeItem(
        named name: String, status: QueueStatus, taskID: String? = nil, hash: String? = nil
    ) throws -> QueueItem {
        let url = watchDirectory.appendingPathComponent(name)
        try Data("pdf-bytes-\(name)".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path
        )
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970
        let now = Date().timeIntervalSince1970
        return QueueItem(
            id: 9, filePath: url.path, status: status, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: now, updatedAt: now, fileSize: size, skippedReason: nil, fileHash: hash,
            taskID: taskID, fileMtime: mtime
        )
    }

    private func runBatch(_ repository: RecordingRepository, _ client: ReceiptClient) async {
        let uploadConfig = UploadConfig(
            paperlessURL: "https://example.com", apiToken: "token", username: "", password: "",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
            folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
            documentTypeRules: [:], postUploadAction: PostUploadAction.keep.rawValue,
            archiveFolderPath: "", extraHeaders: [:]
        )
        let runtimeConfig = SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 3, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: uploadConfig, watchPaths: [watchDirectory.path], exclusionRules: ExclusionRules(),
            networkShouldPause: false, maxConcurrentUploads: 1, enableHashDedup: false,
            enableServerSideDedup: false, correspondentMappings: [:], notificationsEnabled: false,
            notificationMode: "both", pauseOnLowPowerMode: false, pauseOnBattery: false,
            isLowPowerMode: false, isOnBattery: false
        )
        let engine = SyncEngine(
            client: client, syncRepo: repository, cacheRepo: repository, isOpenProvider: { true },
            notifier: SilentNotifier(), runtimeConfigProvider: FixedRuntimeConfig(config: runtimeConfig),
            progressReporter: SilentProgressReporter()
        )
        await engine.runOneBatchForTesting()
    }
}

/// A double that implements only `checkDocumentExistsByHash`, to exercise the protocol default.
private actor ChecksumOnlyClient: PaperlessUploading {
    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {}
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    func fetchRemoteTags(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    nonisolated func computeSHA256(url: URL) throws -> String { "" }
    func upload(
        filePath: String, routing: SyncRoutingDecision, uploadConfig: UploadConfig,
        timeout: TimeInterval?, progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt { .unverified("unused") }
    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool { true }
    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState { .unknown }
}

private final class InMemoryTokenStoreForDocID: APITokenPersisting, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    var persistedToken: String? {
        get { lock.withLock { token } }
        set { lock.withLock { token = newValue } }
    }
    func persistAPIToken(_ token: String) async { lock.withLock { self.token = token } }
}
