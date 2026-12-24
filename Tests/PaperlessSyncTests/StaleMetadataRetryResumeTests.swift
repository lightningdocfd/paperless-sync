// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Stale-metadata retry inside `PaperlessClient.upload`, and checksum resume for a file whose
/// subfolder was deleted.
final class StaleMetadataRetryResumeTests: XCTestCase {

    private struct TokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("stale-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
        scratch = nil
    }

    private func uploadConfig(url: String) -> UploadConfig {
        UploadConfig(
            paperlessURL: url, apiToken: "test-token", username: "", password: "",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
            folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
            documentTypeRules: [:], postUploadAction: "keep", archiveFolderPath: "", extraHeaders: [:]
        )
    }

    private func makePDF() throws -> URL {
        let url = scratch.appendingPathComponent("doc.pdf")
        try Data("%PDF-1.4 stale".utf8).write(to: url)
        return url
    }

    private func postCount(_ server: LoopbackTestServer) -> Int {
        server.requests(matching: { $0.path.hasPrefix("/api/documents/post_document/") }).count
    }

    private func tagLookupCount(_ server: LoopbackTestServer) -> Int {
        server.requests(matching: { $0.path.hasPrefix("/api/tags/") }).count
    }

    private static let staleBody = #"{"tags":["Invalid pk \"5\" - object does not exist."]}"#

    /// A stale-id 400 followed by a good answer: one re-resolved retry succeeds in the same call.
    func testStaleTagIDRetriesOnceAfterReResolvingAndSucceeds() async throws {
        let posts = SequencedResponses([
            LoopbackTestServer.json(Self.staleBody, status: 400),
            LoopbackTestServer.json("\"task-1\"")
        ])
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                method: "GET", pathPrefix: "/api/tags/?name__iexact",
                response: LoopbackTestServer.json(#"{"results":[{"id":5}]}"#)),
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                responseProvider: { posts.next() })
        ])
        server.start()
        defer { server.stop() }

        let client = PaperlessClient(tokenStore: TokenStore())
        let file = try makePDF()
        let routing = SyncRoutingDecision(tags: ["Renamed"], correspondent: nil, documentType: nil)
        _ = try await client.upload(
            filePath: file.path, routing: routing, uploadConfig: uploadConfig(url: server.baseURLString)
        )

        XCTAssertEqual(postCount(server), 2, "exactly one retry after the stale-id rejection")
        XCTAssertEqual(tagLookupCount(server), 2, "the retry must re-resolve the tag by name, not reuse the cache")
    }

    /// A second stale-id 400 surfaces as the client error; there is never a third attempt.
    func testStaleTagIDRetryIsCappedAtOne() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                method: "GET", pathPrefix: "/api/tags/?name__iexact",
                response: LoopbackTestServer.json(#"{"results":[{"id":5}]}"#)),
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                response: LoopbackTestServer.json(Self.staleBody, status: 400))
        ])
        server.start()
        defer { server.stop() }

        let client = PaperlessClient(tokenStore: TokenStore())
        let file = try makePDF()
        let routing = SyncRoutingDecision(tags: ["Renamed"], correspondent: nil, documentType: nil)
        do {
            _ = try await client.upload(
                filePath: file.path, routing: routing, uploadConfig: uploadConfig(url: server.baseURLString)
            )
            XCTFail("a persistent stale-id 400 must still throw")
        } catch NetworkError.clientError {
            // Expected.
        }
        XCTAssertEqual(postCount(server), 2, "one retry only, never a loop")
    }

    /// A 400 that does not name a stale id is not retried.
    func testUnrelatedClientErrorIsNotRetried() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                response: LoopbackTestServer.json(#"{"document":["File type not supported."]}"#, status: 400))
        ])
        server.start()
        defer { server.stop() }

        let client = PaperlessClient(tokenStore: TokenStore())
        let file = try makePDF()
        _ = try? await client.upload(filePath: file.path, uploadConfig: uploadConfig(url: server.baseURLString))
        XCTAssertEqual(postCount(server), 1)
    }

    /// A checksum resume for a file whose subfolder is gone (watch root still present) closes the
    /// row as done instead of re-queuing it every cycle.
    func testChecksumResumeForDeletedSubfolderClosesRowAsDone() async throws {
        let missing = scratch.appendingPathComponent("gone-sub/a.pdf")
        let now = Date().timeIntervalSince1970
        let item = QueueItem(
            id: 1, filePath: missing.path, status: .pending, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: now, updatedAt: now, fileSize: 22, skippedReason: nil, fileHash: "abc123", taskID: nil,
            uploadAttempted: true
        )
        let repository = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [true])
        let engine = SyncEngine(
            client: client, syncRepo: repository, cacheRepo: repository, isOpenProvider: { true },
            notifier: SilentNotifier(),
            runtimeConfigProvider: FixedRuntimeConfig(config: Self.minimalRuntime(root: scratch.path)),
            progressReporter: SilentProgressReporter()
        )

        let result = try await engine.resumeByChecksumIfAny(
            item: item, notify: NotificationTarget(filename: "a.pdf", mode: .both, enabled: false),
            uploadCfg: uploadConfig(url: "https://example.com"), watchPaths: [scratch.path],
            enableHashDedup: false
        )

        guard case .success? = result else { return XCTFail("expected .success, got \(String(describing: result))") }
        XCTAssertEqual(repository.statusUpdates.last?.status, .done)
        XCTAssertTrue(repository.deferrals.isEmpty, "the row must not be re-queued")
    }

    /// A checksum resume whose watch root is unavailable (unmounted volume) keeps the row: it is
    /// never closed as done, because the file may only be offline.
    func testChecksumResumeWithUnavailableWatchRootDoesNotCloseRowAsDone() async throws {
        let offlineRoot = scratch.appendingPathComponent("offline-volume")
        let missing = offlineRoot.appendingPathComponent("a.pdf")
        let now = Date().timeIntervalSince1970
        let item = QueueItem(
            id: 1, filePath: missing.path, status: .pending, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: now, updatedAt: now, fileSize: 22, skippedReason: nil, fileHash: "abc123", taskID: nil,
            uploadAttempted: true
        )
        let repository = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [true])
        let engine = SyncEngine(
            client: client, syncRepo: repository, cacheRepo: repository, isOpenProvider: { true },
            notifier: SilentNotifier(),
            runtimeConfigProvider: FixedRuntimeConfig(config: Self.minimalRuntime(root: offlineRoot.path)),
            progressReporter: SilentProgressReporter()
        )

        let result = try await engine.resumeByChecksumIfAny(
            item: item, notify: NotificationTarget(filename: "a.pdf", mode: .both, enabled: false),
            uploadCfg: uploadConfig(url: "https://example.com"), watchPaths: [offlineRoot.path],
            enableHashDedup: false
        )

        if case .success? = result { XCTFail("an unavailable root must not close the row as done") }
        XCTAssertFalse(
            repository.statusUpdates.contains { $0.status == .done }, "no done write for an offline file"
        )
    }

    /// A fresh pending row carries a hash from intake dedup but has never been POSTed, so a
    /// checksum match on the server says nothing about this row and must not close it.
    func testChecksumResumeIgnoresRowThatNeverAttemptedAnUpload() async throws {
        let file = try makePDF()
        let now = Date().timeIntervalSince1970
        let item = QueueItem(
            id: 1, filePath: file.path, status: .pending, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: now, updatedAt: now, fileSize: 22, skippedReason: nil, fileHash: "abc123", taskID: nil
        )
        let repository = RecordingRepository(item: item)
        let client = ReceiptClient(receipt: .unverified("x"), checksumResults: [true])
        let engine = SyncEngine(
            client: client, syncRepo: repository, cacheRepo: repository, isOpenProvider: { true },
            notifier: SilentNotifier(),
            runtimeConfigProvider: FixedRuntimeConfig(config: Self.minimalRuntime(root: scratch.path)),
            progressReporter: SilentProgressReporter()
        )

        let result = try await engine.resumeByChecksumIfAny(
            item: item, notify: NotificationTarget(filename: "doc.pdf", mode: .both, enabled: false),
            uploadCfg: uploadConfig(url: "https://example.com"), watchPaths: [scratch.path],
            enableHashDedup: true
        )

        XCTAssertNil(result, "no checksum resume for a row that never attempted an upload")
        XCTAssertFalse(repository.statusUpdates.contains { $0.status == .done })
    }

    private static func minimalRuntime(root: String) -> SyncRuntimeConfig {
        SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 3, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: UploadConfig(
                paperlessURL: "https://example.com", apiToken: "t", username: "", password: "",
                applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
                folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
                documentTypeRules: [:], postUploadAction: "keep", archiveFolderPath: "", extraHeaders: [:]
            ),
            watchPaths: [root], exclusionRules: ExclusionRules(), networkShouldPause: false,
            maxConcurrentUploads: 1, enableHashDedup: false, enableServerSideDedup: false,
            correspondentMappings: [:], notificationsEnabled: false, notificationMode: "both",
            pauseOnLowPowerMode: false, pauseOnBattery: false, isLowPowerMode: false, isOnBattery: false
        )
    }
}
