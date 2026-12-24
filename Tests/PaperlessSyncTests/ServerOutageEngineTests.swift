// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// An outage re-queues the row with backoff and no retry spent; genuine failures still spend retries.
final class ServerOutageEngineTests: XCTestCase {
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!
    private let notify = NotificationTarget(filename: "a.pdf", mode: .both, enabled: false)

    override func setUpWithError() throws {
        db = DatabaseManager(path: ":memory:")
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        db = nil
    }

    func testManyMoreOutagesThanMaxRetriesLeaveRowPendingNotTerminal() async throws {
        let engine = makeEngine()
        let id = try claimRow()
        for _ in 0..<5 {
            let result = await fail(engine, id, URLError(.cannotConnectToHost), maxRetries: 2)
            guard case .skipped = result else { return XCTFail("Outage must not count as a failure: \(result)") }
        }
        let item = try XCTUnwrap(try row(id))
        XCTAssertEqual(item.status, .pending)
        XCTAssertEqual(item.retries, 0)
        XCTAssertEqual(item.lastError, ServerOutage.lastError)
        XCTAssertGreaterThan(item.nextRetryAt ?? 0, Date().timeIntervalSince1970)
    }

    func testTimeoutWithServerAnsweringSpendsRetriesUntilTerminal() async throws {
        let engine = makeEngine()
        let id = try claimRow()
        let first = await fail(engine, id, URLError(.timedOut), maxRetries: 1, unreachable: false)
        guard case .failed = first else { return XCTFail("Server answered: a timeout is a failure: \(first)") }
        XCTAssertEqual(try XCTUnwrap(try row(id)).retries, 1)
        _ = await fail(engine, id, URLError(.networkConnectionLost), maxRetries: 1, unreachable: false)
        XCTAssertEqual(try XCTUnwrap(try row(id)).status, .failed)
    }

    func testTimeoutWithServerDownIsAnOutageAndSpendsNoRetry() async throws {
        let engine = makeEngine()
        let id = try claimRow()
        let result = await fail(engine, id, URLError(.timedOut), maxRetries: 1, unreachable: true)
        guard case .skipped = result else { return XCTFail("Server down: outage expected: \(result)") }
        XCTAssertEqual(try XCTUnwrap(try row(id)).retries, 0)
    }

    func testBadGatewayIsAnOutageButInternalServerErrorSpendsARetry() async throws {
        let engine = makeEngine()
        let id = try claimRow()
        _ = await fail(engine, id, NetworkError.serverError(503), maxRetries: 2)
        XCTAssertEqual(try XCTUnwrap(try row(id)).retries, 0)
        let result = await fail(engine, id, NetworkError.serverError(500), maxRetries: 2)
        guard case .failed = result else { return XCTFail("500 must stay a failure: \(result)") }
        XCTAssertEqual(try XCTUnwrap(try row(id)).retries, 1)
    }

    func testRejectionAfterOutagesStillFailsAndSpentRetriesStillTerminate() async throws {
        let engine = makeEngine()
        let rejected = try claimRow()
        for _ in 0..<4 { _ = await fail(engine, rejected, URLError(.timedOut), maxRetries: 1, unreachable: true) }
        _ = await fail(engine, rejected, NetworkError.clientError(400, "bad"), maxRetries: 1)
        XCTAssertEqual(try XCTUnwrap(try row(rejected)).status, .failed)

        let spent = try claimRow()
        _ = await fail(engine, spent, NetworkError.serverError(500), maxRetries: 1)
        XCTAssertEqual(try XCTUnwrap(try row(spent)).status, .pending)
        XCTAssertEqual(try XCTUnwrap(try row(spent)).retries, 1)
        _ = await fail(engine, spent, NetworkError.serverError(500), maxRetries: 1)
        XCTAssertEqual(try XCTUnwrap(try row(spent)).status, .failed)
    }

    func testRowsHeldByAnOutageNeverReachTheNetwork() async throws {
        let client = CountingOutageClient()
        let engine = makeEngine(client: client)
        let first = try claimRow()
        _ = await fail(engine, first, URLError(.cannotFindHost), maxRetries: 2)
        let second = try claimRow()
        let result = await engine.processItem(
            try XCTUnwrap(try row(second)), maxFileSizeBytes: 0, maxRetries: 2, showProgress: false,
            uploadCfg: Self.uploadConfig(), watchPaths: [],
            exclusions: ExclusionEvaluator(rules: ExclusionRules(), watchRoots: []),
            enableHashDedup: false, enableServerSideDedup: false, correspondentMappings: [:],
            notificationsEnabled: false, notifMode: .both
        )
        guard case .skipped = result else { return XCTFail("Held row must be skipped: \(result)") }
        let held = try XCTUnwrap(try row(second))
        XCTAssertEqual(held.status, .pending)
        XCTAssertEqual(held.retries, 0)
        let uploads = await client.uploads
        XCTAssertEqual(uploads, 0)
    }

    // MARK: - Harness

    private func fail(
        _ engine: SyncEngine, _ id: Int64, _ error: Error, maxRetries: Int, unreachable: Bool = false
    ) async -> SyncEngine.SyncItemResult {
        guard let item = try? row(id) else { return .failed("missing row") }
        return await engine.handleUploadError(
            error, item: item, notify: notify, maxRetries: maxRetries, unreachableProbe: { unreachable })
    }

    private func claimRow() throws -> Int64 {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("outage-\(UUID().uuidString).pdf").path
        _ = try repo.addFile(path, fileSize: 10)
        let claimed = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 10, limit: 1).first)
        return claimed.id
    }

    private func row(_ id: Int64) throws -> QueueItem? {
        try repo.getHistory(limit: 100).first { $0.id == id }
    }

    private func makeEngine(client: any PaperlessUploading = CountingOutageClient()) -> SyncEngine {
        SyncEngine(
            client: client, syncRepo: repo, cacheRepo: CacheRepository(dbManager: db),
            isOpenProvider: { true }, notifier: RecordingNotifier(),
            runtimeConfigProvider: FixedRuntimeConfig(config: Self.config()), progressReporter: SilentProgressReporter()
        )
    }

    private static func uploadConfig() -> UploadConfig {
        UploadConfig(
            paperlessURL: "https://example.com", apiToken: "token", username: "", password: "",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:], folderTagRules: [:],
            filenameTagRules: [:], filenameCorrespondentRules: [:], documentTypeRules: [:],
            postUploadAction: PostUploadAction.keep.rawValue, archiveFolderPath: "", extraHeaders: [:]
        )
    }

    private static func config() -> SyncRuntimeConfig {
        SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 2, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: uploadConfig(), watchPaths: [], exclusionRules: ExclusionRules(),
            networkShouldPause: false, maxConcurrentUploads: 1, enableHashDedup: false,
            enableServerSideDedup: false, correspondentMappings: [:], notificationsEnabled: false,
            notificationMode: "both", pauseOnLowPowerMode: false, pauseOnBattery: false,
            isLowPowerMode: false, isOnBattery: false
        )
    }
}

/// Counts upload attempts; every upload reports the server unreachable.
private actor CountingOutageClient: PaperlessUploading {
    private(set) var uploads = 0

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
        uploads += 1
        throw URLError(.cannotConnectToHost)
    }
}
