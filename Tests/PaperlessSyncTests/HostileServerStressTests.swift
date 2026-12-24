// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import SQLite3
import XCTest

/// Stress coverage: hostile server and network behaviour, as opposed to `ChaosTests`
/// (AppController concurrency) and `FileChurnStressTests` (on-disk churn). Every test drives a
/// real `SyncEngine` against a real, temporary `DatabaseManager` (never the live database — see
/// `IsolatedRuntime`) and a real `PaperlessClient`/`PaperlessTransport` talking to a real
/// `LoopbackTestServer`, so the actual HTTP/URLSession/redirect-handling code is exercised rather
/// than a mock standing in for it. `PostUploadConfirmationGateTests`, `DeferredConfirmationTests`,
/// `ChecksumConfirmationTests`, `SyncEngineCircuitBreakerResetTests`, and `InterceptedPageTests`
/// already cover the confirmation state machine and the transport's response classification in
/// isolation with test doubles; this file is deliberately end-to-end on top of them and does not
/// re-derive their unit-level coverage.
final class HostileServerStressTests: XCTestCase {
    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    var db: DatabaseManager!
    var syncRepo: CompositeSyncRepository!
    var cacheRepo: CacheRepository!
    var testDBPath: String!
    var watchDirectory: URL!
    var archiveDirectory: URL!
    var servers: [LoopbackTestServer] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        testDBPath = IsolatedRuntime.temporaryDatabasePath()
        db = DatabaseManager(path: testDBPath)
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
        cacheRepo = CacheRepository(dbManager: db)

        watchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostile-watch-\(UUID().uuidString)", isDirectory: true)
        archiveDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostile-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for server in servers { server.stop() }
        servers = []
        db.close()
        try? FileManager.default.removeItem(atPath: testDBPath)
        try? FileManager.default.removeItem(at: watchDirectory)
        try? FileManager.default.removeItem(at: archiveDirectory)
        db = nil
        syncRepo = nil
        cacheRepo = nil
        try super.tearDownWithError()
    }

    // MARK: - Harness

    func startServer(routes: [LoopbackRoute]) throws -> LoopbackTestServer {
        let server = try LoopbackTestServer(routes: routes)
        server.start()
        servers.append(server)
        return server
    }

    /// A document old enough to clear `SyncEngine`'s 2s upload-time freshness guard.
    @discardableResult
    func makeDocument(named name: String, in directory: URL? = nil, contents: String = "%PDF-1.4 hostile-test") throws -> URL {
        let url = (directory ?? watchDirectory).appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path
        )
        return url
    }

    /// Writes a document and queues it with its REAL on-disk size. `fileMatchesUploadedIdentity`
    /// (the destructive-action guard checked before every move/trash) compares the row's stored
    /// `file_size` against a fresh `stat` of the file, so a queued row whose stored size does not
    /// match the bytes actually on disk is treated as "edited since queued" and re-queued instead
    /// of completing — every test below needs the real size, not a guessed constant.
    @discardableResult
    func queueDocument(
        named name: String, contents: String = "%PDF-1.4 hostile-test", in directory: URL? = nil
    ) throws -> URL {
        let url = try makeDocument(named: name, in: directory, contents: contents)
        let size = Int64(try Data(contentsOf: url).count)
        _ = try syncRepo.addFile(url.path, fileSize: size, initialStatus: .pending)
        return url
    }

    func archivedFilenames() -> [String] {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: archiveDirectory.path)) ?? []
        return contents.filter { $0 != ".DS_Store" }.sorted()
    }

    func makeEngine(
        client: any PaperlessUploading,
        syncCfg: SyncRuntimeConfig
    ) -> SyncEngine {
        SyncEngine(
            client: client,
            syncRepo: syncRepo,
            cacheRepo: cacheRepo,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: syncCfg),
            progressReporter: MockProgressReporter()
        )
    }

    func makeClient() -> PaperlessClient {
        PaperlessClient(tokenStore: NoOpTokenStore())
    }

    func historyItem(id: Int64) throws -> QueueItem {
        try XCTUnwrap(syncRepo.getHistory(limit: 200).first { $0.id == id })
    }

    /// Clears any pending/failed backoff so the next `claimNextPendingBatch` can reclaim
    /// immediately, without the test waiting out `CycleScheduler.calculateBackoff`'s real seconds.
    func clearBackoff() throws {
        try db.sync { rawDB in
            _ = sqlite3_exec(rawDB, "UPDATE queue SET next_retry_at = NULL WHERE status IN ('pending', 'failed')", nil, nil, nil)
        }
    }

    /// Rewrites `claimed_at` directly, to simulate a claim made a long time ago (by a process that
    /// then crashed) without the test actually waiting out the real lease timeout.
    func backdateClaim(id: Int64, secondsAgo: Double) throws {
        try db.sync { rawDB in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(rawDB, "UPDATE queue SET claimed_at = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970 - secondsAgo)
            sqlite3_bind_int64(stmt, 2, id)
            sqlite3_step(stmt)
        }
    }

    /// A copy of `item` with `updatedAt` pushed back by `updatedSecondsAgo` relative to `now`, so a
    /// confirmation-backoff test can exercise `expireConfirmationIfStale`'s elapsed-time tiers
    /// without the test actually waiting out real wall-clock seconds.
    func agedCopy(of item: QueueItem, updatedSecondsAgo: Double, now: Double) -> QueueItem {
        QueueItem(
            id: item.id, filePath: item.filePath, status: item.status, retries: item.retries,
            lastError: item.lastError, nextRetryAt: item.nextRetryAt, createdAt: item.createdAt,
            updatedAt: now - updatedSecondsAgo, fileSize: item.fileSize, skippedReason: item.skippedReason,
            fileHash: item.fileHash, taskID: item.taskID, fileMtime: item.fileMtime
        )
    }

    /// Calls `SyncEngine.settleConfirmation` directly `count` times for `item`, bypassing the
    /// `fetchAwaitingConfirmation` poll-backoff gate — the same technique `DeferredConfirmationTests`
    /// and `ChecksumConfirmationTests` use, letting a test script many polls without waiting out the
    /// real backoff delay between them.
    func pollManyTimes(
        _ engine: SyncEngine, item: QueueItem, syncCfg: SyncRuntimeConfig, count: Int
    ) async {
        for _ in 0..<count {
            _ = await engine.settleConfirmation(item: item, syncCfg: syncCfg, notifMode: .both)
        }
    }

    // MARK: - (a) 2xx upload response whose body is an HTML page, not a task UUID

    /// A 2xx from `post_document` that returns an SSO/proxy login page instead of JSON must never
    /// be treated as an accepted upload: nothing may be archived/trashed, and no `done` row may be
    /// recorded, on the strength of a page that never named a document at all.
    func testHTMLLoginPageOn2xxLeavesFileInPlaceAndDoesNotRecordDone() async throws {
        let source = try queueDocument(named: "html-login.pdf")

        let server = try startServer(routes: [
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                response: LoopbackTestServer.html("<html><body>Please sign in</body></html>", status: 200)
            )
        ])

        let syncCfg = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(
                paperlessURL: server.baseURLString,
                postUploadAction: PostUploadAction.moveToArchive.rawValue,
                archiveFolderPath: archiveDirectory.path
            ),
            watchPaths: [watchDirectory.path],
            maxRetries: 3
        )
        let engine = makeEngine(client: makeClient(), syncCfg: syncCfg)
        await engine.runOneBatchForTesting()

        XCTAssertEqual(
            server.requests(matching: { $0.path.hasPrefix("/api/documents/post_document/") }).count, 1,
            "Sanity check: the upload must actually have reached the HTML-serving route"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "An HTML 2xx must never authorise moving the original")
        XCTAssertEqual(archivedFilenames(), [], "Nothing may be archived without a real JSON accept")
        XCTAssertEqual(try syncRepo.count(status: .done), 0, "No done row may be recorded for an HTML response")

        // `validateUploadResponse` throws before a `UploadReceipt` is ever constructed, so the
        // row never even reaches the park-for-confirmation logic — it rejoins the ordinary
        // upload-retry path instead, the same as any other transient network failure.
        let row = try XCTUnwrap(syncRepo.getHistory(limit: 10).first)
        XCTAssertNil(row.taskID, "An HTML response carries no task id to park on")
        XCTAssertEqual(row.status, .pending, "Must rejoin the ordinary retry path, not be parked or closed out")
        XCTAssertEqual(row.retries, 1, "The rejected HTML response must count as one retry")
    }

    // MARK: - (b) /api/tasks/ answers [], {}, PENDING x50, then SUCCESS

    /// A consume task poll that answers "nothing here" (`[]`), then "no matching row" (`{}`), then
    /// "still running" fifty times, then finally succeeds must: never spend a retry along the way
    /// (none of those verdicts are a real failure signal), grow its own poll backoff as the wait
    /// lengthens, and move the file exactly once at the end.
    func testTaskPollSequenceNeverSpendsRetriesAndBackoffGrows() async throws {
        let source = try queueDocument(named: "slow-consume.pdf")

        let taskID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let pendingRow = "[{\"task_id\":\"\(taskID)\",\"status\":\"PENDING\"}]"
        let successRow = "[{\"task_id\":\"\(taskID)\",\"status\":\"SUCCESS\",\"result_data\":{\"document_id\":42}}]"
        var sequence: [String] = ["[]", "{}"]
        sequence.append(contentsOf: Array(repeating: pendingRow, count: 50))
        sequence.append(successRow)
        let responses = SequencedResponses(sequence.map { LoopbackTestServer.json($0) })

        let server = try startServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/documents/post_document/", response: LoopbackTestServer.json("\"\(taskID)\"")),
            LoopbackRoute(method: "GET", pathPrefix: "/api/tasks/", responseProvider: { responses.next() })
        ])
        let syncCfg = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(
                paperlessURL: server.baseURLString, postUploadAction: PostUploadAction.moveToArchive.rawValue,
                archiveFolderPath: archiveDirectory.path
            ),
            watchPaths: [watchDirectory.path], maxRetries: 3
        )
        let engine = makeEngine(client: makeClient(), syncCfg: syncCfg)

        // Upload and park.
        await engine.runOneBatchForTesting()
        let parked = try historyItem(id: 1)
        XCTAssertEqual(parked.status, .awaitingConfirmation)
        XCTAssertEqual(parked.taskID, taskID)

        let now = Date().timeIntervalSince1970

        // Tier A: "[]" and "{}" — both .unknown — polled with (simulated) ~0s elapsed.
        await pollManyTimes(engine, item: parked, syncCfg: syncCfg, count: 2)
        let afterA = try historyItem(id: 1)
        XCTAssertEqual(afterA.retries, 0, "Neither [] nor {} is a real failure signal; no retry may be spent")
        let backoffA = try XCTUnwrap(afterA.nextRetryAt)
        XCTAssertEqual(backoffA - now, 5, accuracy: 3, "Backoff at ~0s elapsed must be the 5s floor")

        // Tier B: 48 of the 50 PENDING rows, simulated at 40s elapsed — the 15s rung.
        let agedAt40s = agedCopy(of: parked, updatedSecondsAgo: 40, now: now)
        await pollManyTimes(engine, item: agedAt40s, syncCfg: syncCfg, count: 48)
        let afterB = try historyItem(id: 1)
        XCTAssertEqual(afterB.retries, 0, "Still-running polls must never spend a retry")
        let backoffB = try XCTUnwrap(afterB.nextRetryAt)
        XCTAssertEqual(backoffB - now, 15, accuracy: 3, "Backoff at ~40s elapsed must be the 15s rung")

        // Tier C: the last 2 PENDING rows, simulated at 150s elapsed — the 60s ceiling.
        let agedAt150s = agedCopy(of: parked, updatedSecondsAgo: 150, now: now)
        await pollManyTimes(engine, item: agedAt150s, syncCfg: syncCfg, count: 2)
        let afterC = try historyItem(id: 1)
        XCTAssertEqual(afterC.retries, 0, "Still-running polls must never spend a retry, even near the timeout")
        let backoffC = try XCTUnwrap(afterC.nextRetryAt)
        XCTAssertEqual(backoffC - now, 60, accuracy: 3, "Backoff must grow to (and cap at) 60s")
        XCTAssertGreaterThan(backoffC, backoffB, "Backoff must have grown from tier B to tier C")
        XCTAssertGreaterThan(backoffB, backoffA, "Backoff must have grown from tier A to tier B")

        // Finally: SUCCESS. Exactly one move, no retries ever spent, silence used up in `sequence`.
        _ = await engine.settleConfirmation(item: parked, syncCfg: syncCfg, notifMode: .both)
        let final = try historyItem(id: 1)
        XCTAssertEqual(final.status, .done)
        XCTAssertEqual(final.retries, 0, "Retries must never have been spent across the whole sequence")
        XCTAssertEqual(archivedFilenames(), ["slow-consume.pdf"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))

        let polls = server.requests(matching: { $0.path.hasPrefix("/api/tasks/") })
        XCTAssertEqual(polls.count, sequence.count, "Every scripted poll answer must actually have been consumed")
    }

    // MARK: - (c) /api/tasks/ answers 500 for 20 polls, then SUCCESS

    /// A poll that itself fails (a 500, not a task verdict) tells the app nothing about the
    /// upload, so it must never cost a retry — however many times it happens — and the file must
    /// still move once the server recovers and reports success.
    func testRepeatedPollErrorsNeverSpendRetriesAndEventuallySucceed() async throws {
        let source = try queueDocument(named: "flaky-poll.pdf")

        let taskID = "11111111-2222-3333-4444-555555555555"
        let successRow = "[{\"task_id\":\"\(taskID)\",\"status\":\"SUCCESS\",\"result_data\":{\"document_id\":9}}]"
        var sequence = Array(repeating: LoopbackTestServer.json("{\"detail\":\"server error\"}", status: 500), count: 20)
        sequence.append(LoopbackTestServer.json(successRow))
        let responses = SequencedResponses(sequence)

        let server = try startServer(routes: [
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                response: LoopbackTestServer.json("\"\(taskID)\"")
            ),
            LoopbackRoute(method: "GET", pathPrefix: "/api/tasks/", responseProvider: { responses.next() })
        ])

        let syncCfg = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(
                paperlessURL: server.baseURLString,
                postUploadAction: PostUploadAction.moveToArchive.rawValue,
                archiveFolderPath: archiveDirectory.path
            ),
            watchPaths: [watchDirectory.path],
            maxRetries: 3
        )
        let engine = makeEngine(client: makeClient(), syncCfg: syncCfg)

        await engine.runOneBatchForTesting()
        let parked = try historyItem(id: 1)
        XCTAssertEqual(parked.status, .awaitingConfirmation)

        for _ in 0..<21 {
            _ = await engine.settleConfirmation(item: parked, syncCfg: syncCfg, notifMode: .both)
        }

        let final = try historyItem(id: 1)
        XCTAssertEqual(final.status, .done, "The upload must still complete once the server recovers")
        XCTAssertEqual(final.retries, 0, "20 poll errors must never have spent a retry")
        XCTAssertEqual(archivedFilenames(), ["flaky-poll.pdf"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path), "The confirmed upload must still move the original")
        XCTAssertEqual(server.requests(matching: { $0.path.hasPrefix("/api/tasks/") }).count, 21)
    }

    // MARK: - (d) Connection dropped mid-upload-body, three times, then succeeds

    /// A server (proxy, or the Celery worker's WSGI front end) that drops the TCP connection
    /// partway through the request body must surface as an ordinary retryable failure — never a
    /// silent success and never a duplicate upload once the server does accept the bytes.
    func testConnectionDroppedMidBodyRetriesThenSucceedsWithoutDoubleUpload() async throws {
        let source = try queueDocument(named: "dropped.pdf", contents: String(repeating: "%PDF-1.4 filler ", count: 200))

        let taskID = "99999999-8888-7777-6666-555555555555"
        let server = try startServer(routes: [
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                response: LoopbackTestServer.json("\"\(taskID)\"")
            ),
            LoopbackRoute(
                method: "GET", pathPrefix: "/api/tasks/",
                response: LoopbackTestServer.json(
                    "[{\"task_id\":\"\(taskID)\",\"status\":\"SUCCESS\",\"result_data\":{\"document_id\":3}}]"
                )
            )
        ])
        server.armPartialBodyDrops(count: 3, pathPrefix: "/api/documents/post_document/")

        let syncCfg = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(
                paperlessURL: server.baseURLString,
                postUploadAction: PostUploadAction.moveToArchive.rawValue,
                archiveFolderPath: archiveDirectory.path
            ),
            watchPaths: [watchDirectory.path],
            maxRetries: 6
        )
        let engine = makeEngine(client: makeClient(), syncCfg: syncCfg)

        // Three dropped attempts, each retried without waiting out the real backoff.
        for _ in 0..<3 {
            await engine.runOneBatchForTesting()
            try clearBackoff()
        }
        let afterDrops = try historyItem(id: 1)
        XCTAssertEqual(afterDrops.status, .pending, "A dropped connection is an ordinary transient failure")
        XCTAssertEqual(afterDrops.retries, 3, "Each of the three drops must have counted as one retry")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(archivedFilenames(), [])

        // Fourth attempt: the connection survives, and the row parks for confirmation.
        await engine.runOneBatchForTesting()
        let parked = try historyItem(id: 1)
        XCTAssertEqual(parked.status, .awaitingConfirmation)
        XCTAssertEqual(parked.taskID, taskID)

        // Settle the confirmation and finish the move.
        await engine.runOneBatchForTesting()
        let final = try historyItem(id: 1)
        XCTAssertEqual(final.status, .done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(archivedFilenames(), ["dropped.pdf"])

        let completeUploads = server.requests(matching: { $0.path.hasPrefix("/api/documents/post_document/") })
        XCTAssertEqual(completeUploads.count, 1, "Exactly one document upload body must have been fully received")
    }

}
