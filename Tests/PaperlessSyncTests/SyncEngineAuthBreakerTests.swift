// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Client double whose upload can throw or run a hook, and whose task poll can throw.
actor ScriptedClient: PaperlessUploading {
    private let uploadError: Error?
    private let taskStateError: Error?
    private let duringUpload: (@Sendable () -> Void)?
    private(set) var uploadCount = 0
    private(set) var taskStateQueries = 0

    init(uploadError: Error? = nil, taskStateError: Error? = nil, duringUpload: (@Sendable () -> Void)? = nil) {
        self.uploadError = uploadError
        self.taskStateError = taskStateError
        self.duringUpload = duringUpload
    }

    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {}
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] {
        [:]
    }
    func fetchRemoteTags(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws -> [String: Int] {
        [:]
    }
    nonisolated func computeSHA256(url: URL) throws -> String { try ChecksumUtility.computeSHA256(url: url) }
    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool {
        false
    }
    func findDocumentByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> (exists: Bool, documentID: Int?) { (false, nil) }
    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState {
        taskStateQueries += 1
        if let taskStateError { throw taskStateError }
        return .incomplete
    }
    func upload(
        filePath: String, routing: SyncRoutingDecision, uploadConfig: UploadConfig, timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt {
        uploadCount += 1
        duringUpload?()
        if let uploadError { throw uploadError }
        return UploadReceipt(taskID: "t-1", confirmation: .confirmed(documentID: 1))
    }
}

/// Regression coverage for the auth-breaker, confirmation-auth, mid-upload-edit and snapshot fixes.
final class SyncEngineAuthBreakerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("review-fixes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeDoc(_ name: String = "doc.pdf") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("%PDF-1.4 review".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path)
        return url
    }

    private func item(_ url: URL, status: QueueStatus = .pending, taskID: String? = nil, hash: String? = nil) -> QueueItem {
        QueueItem(
            id: 1, filePath: url.path, status: status, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970,
            fileSize: 15, skippedReason: nil, fileHash: hash, taskID: taskID
        )
    }

    private func engine(
        client: any PaperlessUploading, repo: RecordingRepository, breaker: CircuitBreaker = CircuitBreaker(),
        notifier: NotificationSending = SilentNotifier(), reporter: any SyncProgressReporting,
        url: String = "https://example.com"
    ) -> SyncEngine {
        let cfg = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(paperlessURL: url), watchPaths: [dir.path],
            notificationsEnabled: true
        )
        return SyncEngine(
            client: client, syncRepo: repo, cacheRepo: repo, isOpenProvider: { true }, notifier: notifier,
            runtimeConfigProvider: FixedRuntimeConfig(config: cfg), progressReporter: reporter,
            circuitBreaker: breaker
        )
    }

    // MARK: M1

    func testRepeatedAuthFailedCyclesNeverStallTheEngine() async throws {
        let repo = RecordingRepository(item: item(try makeDoc()))
        let reporter = MockProgressReporter()
        let eng = engine(client: ScriptedClient(uploadError: NetworkError.unauthorized), repo: repo, reporter: reporter)

        for _ in 0..<30 { await eng.runOneBatchForTesting() }

        let stalled = await reporter.recordedEngineStalledTransitions()
        XCTAssertFalse(stalled.contains(true), "A bad token must stay on the auth-lockout path, not the global breaker")
        XCTAssertTrue(repo.statusUpdates.allSatisfy { $0.status == .failed })
    }

    func testNonAuthFailuresStillTripTheGlobalBreaker() async throws {
        let repo = RecordingRepository(item: item(try makeDoc()))
        let reporter = MockProgressReporter()
        let eng = engine(client: ScriptedClient(uploadError: NetworkError.serverError(500)), repo: repo, reporter: reporter)

        for _ in 0..<25 { await eng.runOneBatchForTesting() }

        let stalled = await reporter.recordedEngineStalledTransitions()
        XCTAssertTrue(stalled.contains(true), "Ordinary failures must still reach the global breaker")
    }

    // MARK: H3

    func testSettlePollUnauthorizedTripsAuthBreakerWithoutSpendingRetry() async throws {
        let doc = try makeDoc()
        let repo = RecordingRepository(item: item(doc))
        repo.claimsPending = false
        repo.seedAwaiting([item(doc, status: .awaitingConfirmation, taskID: "task-1")])
        let breaker = CircuitBreaker()
        let notifier = RecordingNotifier()
        let eng = engine(
            client: ScriptedClient(taskStateError: NetworkError.unauthorized), repo: repo, breaker: breaker,
            notifier: notifier, reporter: MockProgressReporter()
        )

        for _ in 0..<5 { await eng.runOneBatchForTesting() }

        let lockout = await breaker.checkAuthLockout()
        XCTAssertNotNil(lockout, "Five dead-token polls must trip the auth breaker")
        XCTAssertEqual(notifier.failureMessages, ["Auth failed. Sync paused."])
        XCTAssertFalse(repo.statusUpdates.contains { $0.incrementRetry }, "An auth poll error must not spend a retry")
        XCTAssertFalse(repo.statusUpdates.contains { $0.status == .failed }, "The parked row must not be failed")
    }

    func testRetryRePollUnauthorizedIsAnAuthFailureNotAReParkOrUpload() async throws {
        let doc = try makeDoc()
        let repo = RecordingRepository(item: item(doc, taskID: "task-2"))
        let client = ScriptedClient(taskStateError: NetworkError.forbidden)
        let notifier = RecordingNotifier()
        let eng = engine(client: client, repo: repo, notifier: notifier, reporter: MockProgressReporter())

        await eng.runOneBatchForTesting()

        let update = try XCTUnwrap(repo.statusUpdates.last)
        XCTAssertEqual(update.status, .failed)
        XCTAssertTrue(update.note?.hasPrefix(RetryPolicy.authFailureErrorPrefix) == true)
        XCTAssertFalse(update.incrementRetry)
        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0, "Never re-upload bytes the server may already hold")
        XCTAssertEqual(notifier.failureCount, 1)
    }

    // MARK: H2

    func testFileEditedDuringUploadIsRequeuedWithFreshIdentity() async throws {
        let doc = try makeDoc()
        let path = doc.path
        let client = ScriptedClient(duringUpload: {
            try? Data("%PDF-1.4 review plus more content".utf8).write(to: URL(fileURLWithPath: path))
        })
        let repo = RecordingRepository(item: item(doc, hash: "stale-hash"))
        let eng = engine(client: client, repo: repo, reporter: MockProgressReporter())

        await eng.runOneBatchForTesting()

        let deferral = try XCTUnwrap(repo.deferrals.last, "A mid-upload edit must go through deferWithoutRetry")
        XCTAssertTrue(deferral.clearFileIdentity, "Stale hash and task id must be cleared")
        XCTAssertEqual(deferral.freshFileSize, Int64("%PDF-1.4 review plus more content".utf8.count))
        XCTAssertNotNil(deferral.freshFileMtime)
        XCTAssertFalse(repo.statusUpdates.contains { $0.incrementRetry }, "No retry may be spent")
        XCTAssertFalse(repo.statusUpdates.contains { $0.status == .done })
    }

    // MARK: M2

    func testInvalidURLThrowsAndKeepsSnapshotStale() async throws {
        for bad in ["", "ftp://example.com"] {
            let eng = engine(
                client: ScriptedClient(), repo: RecordingRepository(item: item(try makeDoc())),
                reporter: MockProgressReporter(), url: bad
            )
            let cfg = makeTestRuntimeConfig(uploadConfig: makeTestUploadConfig(paperlessURL: bad))

            do {
                try await eng.refreshSnapshot(uploadCfg: cfg.uploadConfig)
                XCTFail("refreshSnapshot must throw for '\(bad)'")
            } catch {}

            await eng.refreshSnapshotIfStale(syncCfg: cfg)
            let stale = await eng.snapshotNeedsRefresh
            XCTAssertTrue(stale, "A failed refresh must not mark the snapshot fresh ('\(bad)')")
        }
    }
}
