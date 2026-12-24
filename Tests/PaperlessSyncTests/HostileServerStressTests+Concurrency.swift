// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import SQLite3
import XCTest

/// Scenarios (e)-(h) of the hostile-server stress sweep — split out of HostileServerStressTests.swift
/// purely for SwiftLint's file/type length limits; see that file's header comment for context.
extension HostileServerStressTests {
    // MARK: - (e) 401 on the 3rd of 10 concurrent uploads

    /// A single auth failure in the middle of a concurrently-processed batch must not corrupt the
    /// other in-flight rows: each ends in a definite terminal/parked state, and only the row that
    /// actually failed is ever excluded from the post-upload action.
    func testAuthFailureOnOneOfManyConcurrentUploadsLeavesOthersConsistent() async throws {
        let fileCount = 10
        var sources: [URL] = []
        for index in 0..<fileCount {
            let source = try queueDocument(named: "concurrent-\(index).pdf")
            sources.append(source)
        }

        var postResponses = Array(
            repeating: LoopbackTestServer.json("{}"), count: fileCount
        )
        postResponses[2] = LoopbackTestServer.json("{\"detail\":\"Invalid token\"}", status: 401)
        // An auth failure spends no retry, so batch 2 re-tries that row; the token is still bad.
        postResponses.append(LoopbackTestServer.json("{\"detail\":\"Invalid token\"}", status: 401))
        let sequencedPosts = SequencedResponses(postResponses)
        // The checksum lookup lists every file's hash under versions[], as Paperless-ngx 3.x does.
        let versionRows = try sources.enumerated().map { index, source in
            "{\"id\":\(index + 1),\"versions\":[{\"id\":\(index + 1),\"checksum\":\"\(try ChecksumUtility.computeSHA256(url: source))\"}]}"
        }.joined(separator: ",")

        let server = try startServer(routes: [
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                responseProvider: { sequencedPosts.next() }
            ),
            LoopbackRoute(
                method: "GET", pathPrefix: "/api/documents/",
                response: LoopbackTestServer.json("{\"count\":1,\"results\":[\(versionRows)]}")
            )
        ])

        let syncCfg = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(
                paperlessURL: server.baseURLString,
                postUploadAction: PostUploadAction.moveToArchive.rawValue,
                archiveFolderPath: archiveDirectory.path
            ),
            watchPaths: [watchDirectory.path],
            maxRetries: 0,
            maxConcurrentUploads: fileCount
        )
        let engine = makeEngine(client: makeClient(), syncCfg: syncCfg)

        // Batch 1: all ten upload concurrently. Nine get 2xx (no task id -> park by checksum); one
        // gets 401 (-> failed cleanly; an auth failure spends no retry).
        await engine.runOneBatchForTesting()

        let afterUpload = try syncRepo.getHistory(limit: 20)
        XCTAssertEqual(afterUpload.count, fileCount)
        let failedRows = afterUpload.filter { $0.status == .failed }
        let awaitingRows = afterUpload.filter { $0.status == .awaitingConfirmation }
        XCTAssertEqual(failedRows.count, 1, "Exactly one row must have failed on its 401")
        XCTAssertEqual(awaitingRows.count, fileCount - 1, "Every other row must be parked for confirmation")
        XCTAssertEqual(try syncRepo.count(status: .processing), 0, "No row may be left claimed forever")

        // Batch 2: settle the nine parked rows by checksum (the server reports every hash found).
        await engine.runOneBatchForTesting()

        let afterSettle = try syncRepo.getHistory(limit: 20)
        let doneRows = afterSettle.filter { $0.status == .done }
        let stillFailed = afterSettle.filter { $0.status == .failed }
        XCTAssertEqual(doneRows.count, fileCount - 1, "Every row that actually got a 2xx must have completed")
        XCTAssertEqual(stillFailed.count, 1)
        XCTAssertEqual(try syncRepo.count(status: .processing), 0)
        XCTAssertEqual(try syncRepo.count(status: .awaitingConfirmation), 0, "Nothing may be left parked forever")

        XCTAssertEqual(archivedFilenames().count, fileCount - 1, "Nothing may be moved for the row that never got a 2xx")

        let failedFilePath = try XCTUnwrap(stillFailed.first).filePath
        XCTAssertTrue(FileManager.default.fileExists(atPath: failedFilePath), "The 401'd file must never be moved")
    }

    // MARK: - (f) Server-reported duplicate via the consume task

    /// Paperless reports "It is a duplicate of ..." as a task FAILURE. The bytes are safe on the
    /// server already, but this particular upload stored nothing new — the file must be kept, the
    /// row marked skipped, and no retry spent.
    func testServerReportedDuplicateViaTaskIsSkippedAndKeepsFile() async throws {
        let source = try queueDocument(named: "already-there.pdf")

        let taskID = "dddddddd-eeee-ffff-0000-111111111111"
        let server = try startServer(routes: [
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                response: LoopbackTestServer.json("\"\(taskID)\"")
            ),
            LoopbackRoute(
                method: "GET", pathPrefix: "/api/tasks/",
                response: LoopbackTestServer.json(
                    "[{\"task_id\":\"\(taskID)\",\"status\":\"FAILURE\","
                        + "\"result\":\"Not consuming already-there.pdf: It is a duplicate of doc (#12)\"}]"
                )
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
        XCTAssertEqual(try historyItem(id: 1).status, .awaitingConfirmation)

        await engine.runOneBatchForTesting()

        let final = try historyItem(id: 1)
        XCTAssertEqual(final.status, .skipped, "A server-reported duplicate must be skipped, not failed or done")
        XCTAssertEqual(final.retries, 0, "A duplicate verdict is not a failure and must not spend a retry")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "The file must be kept")
        XCTAssertEqual(archivedFilenames(), [], "Nothing may be archived for content the upload itself did not store")
    }

    // MARK: - (g) 302 to a different host on post_document

    /// A redirect that leaves the origin must never be followed with credentials attached — proven
    /// here by a second `LoopbackTestServer` that records every request it receives and must
    /// receive none.
    func testCrossHostRedirectNeverLeaksCredentialsToTheOtherHost() async throws {
        let source = try queueDocument(named: "redirected.pdf")

        // The second server: whatever it is sent, it must never be sent anything at all.
        let secondServer = try startServer(routes: [
            LoopbackRoute(pathPrefix: "/", response: LoopbackTestServer.json("\"should-never-be-called\""))
        ])

        let primaryServer = try startServer(routes: [
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                responseProvider: {
                    "HTTP/1.1 302 Found\r\n"
                        + "Location: http://127.0.0.1:\(secondServer.port)/api/documents/post_document/\r\n"
                        + "Content-Length: 0\r\nConnection: close\r\n\r\n"
                }
            )
        ])

        let syncCfg = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(
                paperlessURL: primaryServer.baseURLString,
                postUploadAction: PostUploadAction.moveToArchive.rawValue,
                archiveFolderPath: archiveDirectory.path
            ),
            watchPaths: [watchDirectory.path],
            maxRetries: 3
        )
        let engine = makeEngine(client: makeClient(), syncCfg: syncCfg)
        await engine.runOneBatchForTesting()

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(archivedFilenames(), [])
        XCTAssertEqual(try syncRepo.count(status: .done), 0)
        XCTAssertTrue(
            secondServer.requests.isEmpty,
            "The redirect must never be followed — credentials/headers must never reach the other host"
        )

        let row = try historyItem(id: 1)
        XCTAssertEqual(row.status, .pending, "A blocked cross-host redirect is an ordinary transient failure")
        XCTAssertEqual(row.retries, 1)
    }

    // MARK: - (h) Process killed mid-batch: a stale claim is reclaimed exactly once

    /// A row claimed (`processing`, `claimed_at` set) by a process that then crashed before
    /// finishing must be reclaimed by a later process opening the same database — and only once
    /// the claim is actually stale. Proven with two rows: one whose claim is old enough to have
    /// been abandoned, and one whose claim is still fresh and must be left alone.
    func testStaleClaimIsReclaimedByAFreshEngineWithoutDoubleUpload() async throws {
        let staleSource = try queueDocument(named: "stale-claim.pdf")
        let freshSource = try queueDocument(named: "fresh-claim.pdf")

        // Simulates the crashed process: claim both rows (marks them `processing`), then never
        // finish either — nothing else touches the queue afterward via this first engine/repo pair.
        let claimed = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 10)
        XCTAssertEqual(claimed.count, 2, "Both rows must have been claimed by the 'crashed' process")
        let staleID = try XCTUnwrap(claimed.first { $0.filePath == staleSource.path }).id
        let freshID = try XCTUnwrap(claimed.first { $0.filePath == freshSource.path }).id

        // Backdate only the stale row's claim past `SyncEngine.processingLeaseTimeout`; leave the
        // other claim fresh, simulating a row a live upload still legitimately holds.
        try backdateClaim(id: staleID, secondsAgo: SyncEngine.processingLeaseTimeout + 300)

        // A fresh process: a brand-new DatabaseManager connection to the same file, exactly like
        // relaunching the app after a crash.
        let db2 = DatabaseManager(path: testDBPath)
        try db2.open()
        defer { db2.close() }
        let syncRepo2 = CompositeSyncRepository(dbManager: db2)
        let cacheRepo2 = CacheRepository(dbManager: db2)

        let server = try startServer(routes: [
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                response: LoopbackTestServer.json("{}")
            )
        ])
        let syncCfg = makeTestRuntimeConfig(
            uploadConfig: makeTestUploadConfig(
                paperlessURL: server.baseURLString,
                postUploadAction: PostUploadAction.keep.rawValue
            ),
            watchPaths: [watchDirectory.path],
            maxRetries: 3
        )
        let engine2 = SyncEngine(
            client: makeClient(),
            syncRepo: syncRepo2,
            cacheRepo: cacheRepo2,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: syncCfg),
            progressReporter: MockProgressReporter()
        )

        await engine2.runOneBatchForTesting()

        let finalStale = try XCTUnwrap(syncRepo.getHistory(limit: 10).first { $0.id == staleID })
        let finalFresh = try XCTUnwrap(syncRepo.getHistory(limit: 10).first { $0.id == freshID })

        XCTAssertEqual(finalStale.status, .done, "The stale claim must have been reclaimed and uploaded")
        XCTAssertEqual(finalFresh.status, .processing, "A claim within the lease window must be left alone")

        let uploads = server.requests(matching: { $0.path.hasPrefix("/api/documents/post_document/") })
        XCTAssertEqual(uploads.count, 1, "The stale row must have been uploaded exactly once, never twice")
        XCTAssertEqual(uploads.first?.body.contains("stale-claim.pdf"), true)
    }
}
