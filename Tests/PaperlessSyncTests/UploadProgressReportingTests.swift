// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// "Show upload progress" used to do nothing: the transport accepted a progress handler and never
/// called it. These drive the real URLSession upload against a loopback server and check that
/// byte progress reaches the handler, is coalesced, and is delivered to the UI in order.
final class UploadProgressReportingTests: XCTestCase {

    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [UploadProgress] = []

        func append(_ progress: UploadProgress) {
            lock.lock()
            storage.append(progress)
            lock.unlock()
        }

        var values: [UploadProgress] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private actor RecordingReporter: SyncProgressReporting {
        private(set) var progressValues: [UploadProgress?] = []

        func setSyncing(_ isSyncing: Bool) async {}
        func setUploadProgress(_ progress: UploadProgress?) async { progressValues.append(progress) }
        func setAuthPauseActive(_ isActive: Bool) async {}
        func setEngineStalled(_ isStalled: Bool) async {}
    }

    private static let uploadPath = "/api/documents/post_document/"

    private func makeConfig(baseURL: String) -> UploadConfig {
        UploadConfig(
            paperlessURL: baseURL,
            apiToken: "test-token",
            username: "",
            password: "",
            applyFolderTags: false,
            skipDuplicates: false,
            correspondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: "keep",
            archiveFolderPath: ""
        )
    }

    /// A few MB of ASCII behind a PDF header, so the body crosses many socket writes.
    private func makeLargePDF(megabytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperlesssync-progress-\(UUID().uuidString).pdf")
        var data = Data("%PDF-1.4\n".utf8)
        data.append(Data(repeating: UInt8(ascii: "A"), count: megabytes * 1_048_576))
        try data.write(to: url)
        return url
    }

    // MARK: - Transport, end to end

    func testUploadReportsIncreasingByteProgressEndingAtTotal() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                method: "POST", pathPrefix: Self.uploadPath,
                response: LoopbackTestServer.json("\"task-uuid-progress\"")
            )
        ])
        // ~64 reads of 64 KB at 15 ms each: about a second on the wire, like a slow LAN upload.
        server.setBodyReadDelay(microsecondsPerChunk: 15_000)
        server.start()
        defer { server.stop() }

        let fileURL = try makeLargePDF(megabytes: 4)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let log = ProgressLog()
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        _ = try await transport.upload(
            filePath: fileURL.path, tagIDs: [], correspondentID: nil, documentTypeID: nil,
            config: makeConfig(baseURL: server.baseURLString),
            progressHandler: { log.append($0) }
        )

        let values = log.values
        XCTAssertGreaterThanOrEqual(values.count, 2, "a 4 MB body must report more than just completion")
        XCTAssertLessThanOrEqual(values.count, 101, "progress must be coalesced to at most ~1% steps")

        let upload = try XCTUnwrap(server.requests(matching: { $0.path.hasPrefix(Self.uploadPath) }).first)
        let contentLength = try XCTUnwrap(upload.header("Content-Length").flatMap { Int64($0) })
        for (previous, next) in zip(values, values.dropFirst()) {
            XCTAssertGreaterThan(next.bytesSent, previous.bytesSent, "bytesSent must strictly increase")
        }
        XCTAssertTrue(values.allSatisfy { $0.totalBytes == contentLength }, "totalBytes is the multipart body size")
        XCTAssertTrue(values.allSatisfy { $0.filename == fileURL.lastPathComponent })
        let last = try XCTUnwrap(values.last)
        XCTAssertEqual(last.bytesSent, last.totalBytes, "the final report must be the whole body")
    }

    /// The progress delegate is a task delegate layered over `PinningSessionDelegate`. It must not
    /// shadow the session delegate's redirect policy: a cross-origin 307 still must not replay the
    /// upload body to the other host.
    func testUploadWithProgressStillRefusesCrossOriginRedirect() async throws {
        let elsewhere = try LoopbackTestServer(routes: [
            LoopbackRoute(pathPrefix: "/", response: LoopbackTestServer.json("\"task-uuid-elsewhere\""))
        ])
        elsewhere.start()
        defer { elsewhere.stop() }

        let redirect = "HTTP/1.1 307 Temporary Redirect\r\n"
            + "Location: http://127.0.0.1:\(elsewhere.port)\(Self.uploadPath)\r\n"
            + "Content-Length: 0\r\nConnection: close\r\n\r\n"
        let origin = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: Self.uploadPath, response: redirect)
        ])
        origin.start()
        defer { origin.stop() }

        let fileURL = try makeLargePDF(megabytes: 1)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        do {
            _ = try await transport.upload(
                filePath: fileURL.path, tagIDs: [], correspondentID: nil, documentTypeID: nil,
                config: makeConfig(baseURL: origin.baseURLString),
                progressHandler: { _ in }
            )
            XCTFail("a refused redirect must not look like a successful upload")
        } catch NetworkError.badRequest {
            // expected: the 307 comes back unfollowed and is rejected as a redirect
        }
        XCTAssertTrue(elsewhere.requests.isEmpty, "the upload body must never reach the redirect target")
    }

    // MARK: - Coalescing

    func testCoalescerReportsAtMostEveryPercentAndFinalOnce() {
        var coalescer = UploadProgressCoalescer()
        var reported: [Int64] = []
        for sent in stride(from: Int64(1), through: 10_000, by: 1) {
            if let report = coalescer.progress(bytesSent: sent, totalBytes: 10_000) {
                reported.append(report.bytesSent)
            }
        }
        XCTAssertEqual(reported.count, 100)
        XCTAssertEqual(reported.first, 100)
        XCTAssertEqual(reported.last, 10_000)
        XCTAssertNil(coalescer.progress(bytesSent: 10_000, totalBytes: 10_000), "final is reported once")
    }

    func testCoalescerClampsOvershootAndIgnoresUnknownTotal() {
        var coalescer = UploadProgressCoalescer()
        XCTAssertNil(coalescer.progress(bytesSent: 50, totalBytes: 0))
        XCTAssertNil(coalescer.progress(bytesSent: 50, totalBytes: -1))
        let report = coalescer.progress(bytesSent: 150, totalBytes: 100)
        XCTAssertEqual(report?.bytesSent, 100)
        XCTAssertEqual(report?.totalBytes, 100)
    }

    // MARK: - Engine-side delivery

    /// Every value that reaches the reporter arrives in order, the last yielded value is always
    /// delivered, and nothing is delivered after `finish()` returns — so the engine's following
    /// `setUploadProgress(nil)` can never be overwritten by a straggler.
    func testForwarderDeliversInOrderAndDrainsBeforeFinishReturns() async {
        let reporter = RecordingReporter()
        let forwarder = UploadProgressForwarder(reporter: reporter)
        for sent in Int64(1)...500 {
            forwarder.handler(UploadProgress(filename: "f.pdf", bytesSent: sent, totalBytes: 500))
        }
        await forwarder.finish()

        let delivered = await reporter.progressValues
        let bytes = delivered.compactMap { $0?.bytesSent }
        XCTAssertEqual(bytes.last, 500)
        XCTAssertEqual(bytes, bytes.sorted())
        XCTAssertEqual(Set(bytes).count, bytes.count)
        XCTAssertEqual(delivered.count, bytes.count + 1, "only the clear that finish() sends is nil")
        XCTAssertNil(delivered.last.flatMap { $0 }, "the clear must be the last value the reporter saw")

        forwarder.handler(UploadProgress(filename: "f.pdf", bytesSent: 999, totalBytes: 999))
        await Task.yield()
        let afterFinish = await reporter.progressValues
        XCTAssertEqual(afterFinish.count, delivered.count, "a finished forwarder must deliver nothing more")
    }
}
