// SPDX-License-Identifier: GPL-3.0-only
//
//  FilesystemEdgeCaseStressTests.swift
//  PaperlessSyncTests
//
//  Stress coverage for the intake boundary: everything between "a byte sequence sits on
//  disk" and "a row lands in the queue with an intact multipart body". Part 1 covers filename
//  edge cases in the multipart body builder (a) and file-size edge cases (b). Part 2
//  (`FilesystemEdgeCaseStressTests2.swift`) covers symlinks/hard links, package bundles, missing
//  roots, and post-upload move edge cases (c-f).
//
//  Exercises FileScanner, FileEventIntake, and PaperlessTransport's multipart body builder
//  directly, against real files in a scratch directory and a real in-memory SQLite queue
//  (`CompositeSyncRepository` / `DatabaseManager(path: ":memory:")`) — no live DB, server, or
//  credentials. Follows the fixtures already established in `SyncEngineTestSupport.swift`,
//  `DedupReservationTests.swift`, and `StartupScanTests.swift`.
//

import Darwin
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

// MARK: - Shared token store (file-private, mirrors PaperlessTransportTests.NoOpTokenStore)

private struct NoOpTokenStoreForFSEdgeCases: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}

final class FilesystemEdgeCaseStressTests: XCTestCase {
    var db: DatabaseManager!
    var syncRepo: CompositeSyncRepository!
    var cacheRepo: CacheRepository!
    var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        db = DatabaseManager(path: ":memory:")
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
        cacheRepo = CacheRepository(dbManager: db)

        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-edge-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        db.close()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        db = nil
        syncRepo = nil
        cacheRepo = nil
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    /// Writes `contents` to `path` and backdates the mtime so scanner/intake quiet-period checks
    /// treat it as settled.
    private func write(_ contents: String, to url: URL, mtimeOffset: TimeInterval = -30) throws {
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(mtimeOffset)], ofItemAtPath: url.path
        )
    }

    private func historyEntries() throws -> [QueueItem] {
        try syncRepo.getHistory(limit: 10_000)
    }

    private func historyEntry(forPathSuffix suffix: String) throws -> QueueItem? {
        try historyEntries().first { $0.filePath.hasSuffix(suffix) }
    }

    private func makeTransport() -> PaperlessTransport {
        PaperlessTransport(tokenStore: NoOpTokenStoreForFSEdgeCases())
    }

    private func makeEngine(client: MockUploadClient, watchPaths: [String], maxConcurrentUploads: Int = 2) -> SyncEngine {
        let runtimeConfig = makeTestRuntimeConfig(
            watchPaths: watchPaths,
            maxConcurrentUploads: maxConcurrentUploads,
            enableHashDedup: true
        )
        return SyncEngine(
            client: client,
            syncRepo: syncRepo,
            cacheRepo: cacheRepo,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: MockProgressReporter()
        )
    }

    /// Reads the raw bytes of a written multipart body file back as a UTF-8 string so header lines
    /// can be inspected directly.
    private func rawBody(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return String(bytes: data, encoding: .utf8) ?? ""
    }

    // MARK: - (a) Filenames: multipart body integrity and no header injection

    /// A filename at the edge of common filesystem limits (255 bytes) must produce a body with
    /// exactly one `Content-Disposition: form-data; name="document"` part and the file's own bytes
    /// wrapped once between two boundary markers — nothing is lost or truncated.
    func testMultipart_255ByteFilename_producesIntactSingleDocumentPart() async throws {
        let longStem = String(repeating: "a", count: 251) // + ".pdf" = 255 bytes
        let fileURL = tempDir.appendingPathComponent("\(longStem).pdf")
        try write("%PDF-1.4 test", to: fileURL)
        XCTAssertEqual(fileURL.lastPathComponent.utf8.count, 255)

        let transport = makeTransport()
        let boundary = "Boundary-\(UUID().uuidString)"
        let bodyURL = try await transport.writeMultipartBody(
            fileURL: fileURL, fields: .init(tagIDs: [], correspondentID: nil, documentTypeID: nil), boundary: boundary
        )
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        let body = try rawBody(at: bodyURL)
        XCTAssertEqual(
            body.components(separatedBy: "Content-Disposition: form-data; name=\"document\"").count - 1, 1,
            "Exactly one document part must be present"
        )
        XCTAssertTrue(body.contains("filename=\"\(longStem).pdf\"\r\n"), "The full 255-byte filename must survive intact")
        XCTAssertTrue(body.contains("%PDF-1.4 test"), "File bytes must be present in the body")
    }

    /// NFC (precomposed) and NFD (decomposed) spellings of "café" are different byte sequences for
    /// the *filename*, but when the bytes on disk are identical, the in-batch dedup reservation
    /// (`SyncEngine.checkDeduplicate` / `inFlightUploadHashesByItemID`) must still ensure only one
    /// of the two rows actually uploads — the byte-identical content is never sent twice just
    /// because it arrived under two different names.
    func testNFCAndNFDFilenamesWithIdenticalContent_uploadOnlyOnce() async throws {
        let nfc = "café.pdf".precomposedStringWithCanonicalMapping
        let nfd = "café.pdf".decomposedStringWithCanonicalMapping
        // Swift's `String ==` compares by canonical Unicode equivalence, so NFC and NFD spellings
        // of the same grapheme cluster compare EQUAL even though their underlying bytes differ —
        // exactly the property a byte-oriented filesystem does not have. Compare the raw UTF-8
        // bytes instead, which is what actually determines whether these are two different paths.
        XCTAssertNotEqual(
            Array(nfc.utf8), Array(nfd.utf8),
            "Precondition: the two spellings must actually differ byte-for-byte"
        )

        let contents = "identical-bytes-nfc-nfd"
        let urlA = tempDir.appendingPathComponent(nfc)
        let urlB = tempDir.appendingPathComponent(nfd)
        try write(contents, to: urlA)
        try write(contents, to: urlB)

        _ = try syncRepo.addFile(urlA.path, fileSize: Int64(contents.utf8.count), initialStatus: .pending)
        _ = try syncRepo.addFile(urlB.path, fileSize: Int64(contents.utf8.count), initialStatus: .pending)

        let client = MockUploadClient()
        let engine = makeEngine(client: client, watchPaths: [tempDir.path])
        await engine.runOneBatchForTesting()

        let uploadedCount = await client.uploadedPaths.count
        XCTAssertEqual(uploadedCount, 1, "Byte-identical content under two Unicode-normalization-different names must upload once")

        let rows = try historyEntries().filter { $0.filePath == urlA.path || $0.filePath == urlB.path }
        XCTAssertFalse(rows.contains { $0.status == .skipped }, "The losing row must be deferred, not permanently marked a duplicate")
    }

    func testMultipart_EmojiFilename_intactBody() async throws {
        try await assertFilenameSurvivesMultipartIntact("📄report🔥.pdf")
    }

    func testMultipart_TrailingSpaceFilename_intactBody() async throws {
        try await assertFilenameSurvivesMultipartIntact("trailing-space .pdf")
    }

    func testMultipart_SemicolonFilename_intactBody() async throws {
        try await assertFilenameSurvivesMultipartIntact("semi;colon.pdf")
    }

    func testMultipart_PercentEncodedTraversalLikeFilename_intactAndNotDecoded() async throws {
        // The literal characters "%2e%2e" in a filename must never be percent-decoded by the
        // upload path — it is just an unusual filename, not a traversal sequence, since it never
        // touches a path-construction API after this point.
        try await assertFilenameSurvivesMultipartIntact("%2e%2e-report.pdf")
    }

    /// A quote in the filename must be neutralised (not merely escaped with a backslash the
    /// server might not honour), so the `Content-Disposition` header's own quoted string cannot be
    /// terminated early by attacker-controlled content.
    func testMultipart_QuoteInFilename_neutralizedNotInjected() async throws {
        let fileURL = tempDir.appendingPathComponent("evil\"name.pdf")
        try write("payload", to: fileURL)

        let transport = makeTransport()
        let boundary = "Boundary-\(UUID().uuidString)"
        let bodyURL = try await transport.writeMultipartBody(
            fileURL: fileURL, fields: .init(tagIDs: [], correspondentID: nil, documentTypeID: nil), boundary: boundary
        )
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        let body = try rawBody(at: bodyURL)
        XCTAssertFalse(body.contains("evil\"name.pdf"), "The raw quote must not reach the header unescaped")
        XCTAssertTrue(body.contains("evil_name.pdf"), "The quote must be neutralised to a safe character")
        // Exactly one Content-Disposition line for the document part — a smuggled quote closing
        // the filename="" attribute early would let injected text be parsed as a second header.
        let dispositionLines = body.components(separatedBy: "\r\n").filter { $0.hasPrefix("Content-Disposition:") }
        XCTAssertEqual(dispositionLines.count, 1, "Exactly one Content-Disposition header must be present; got: \(dispositionLines)")
    }

    /// CRLF in the filename is the classic multipart/HTTP header-injection vector: unescaped, it
    /// would let a crafted filename terminate the `Content-Disposition` header and inject an
    /// attacker-controlled extra header or an entirely new multipart part.
    func testMultipart_CRLFInFilename_neverInjectsExtraPart() async throws {
        // Build the file directly with a literal CR/LF byte sequence in the name — Data(contents)
        // rather than String(format:) so no shell or Finder layer can normalise it away first.
        let maliciousStem = "evil\r\nContent-Disposition: form-data; name=\"injected\"\r\n\r\ninjected-value"
        let fileURL = tempDir.appendingPathComponent(maliciousStem + ".pdf")
        // APFS filenames cannot contain "/" or NUL but CR/LF are legal bytes in a component; if
        // file creation itself fails on this host, the injection vector is moot — skip rather than
        // fail the suite on an environment-specific filesystem restriction.
        do {
            try write("payload", to: fileURL)
        } catch {
            throw XCTSkip("This filesystem rejected a filename containing raw CR/LF: \(error)")
        }

        let transport = makeTransport()
        let boundary = "Boundary-\(UUID().uuidString)"
        let bodyURL = try await transport.writeMultipartBody(
            fileURL: fileURL, fields: .init(tagIDs: [], correspondentID: nil, documentTypeID: nil), boundary: boundary
        )
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        let body = try rawBody(at: bodyURL)
        XCTAssertFalse(body.contains("name=\"injected\""), "An injected form field must never appear in the body")
        let dispositionLines = body.components(separatedBy: "\r\n").filter { $0.hasPrefix("Content-Disposition:") }
        XCTAssertEqual(dispositionLines.count, 1, "CRLF injection must not create a second header/part; got: \(dispositionLines)")
        // Count boundary occurrences: opening + closing only — no smuggled extra part boundary.
        let boundaryOccurrences = body.components(separatedBy: "--\(boundary)").count - 1
        XCTAssertEqual(boundaryOccurrences, 2, "Exactly one opening and one closing boundary marker must be present")
    }

    /// A filename that itself contains a string shaped like a multipart boundary must not let the
    /// server (or any strict multipart parser) split the body in the wrong place — Paperless Sync's own
    /// boundary is a fresh UUID per upload, so a filename cannot forge a matching delimiter, but the
    /// body must still contain exactly one instance of the *real* boundary before/after the part.
    func testMultipart_BoundaryLikeFilename_doesNotFragmentBody() async throws {
        let fileURL = tempDir.appendingPathComponent("--Boundary-fake-9999--.pdf")
        try write("payload", to: fileURL)

        let transport = makeTransport()
        let boundary = "Boundary-\(UUID().uuidString)"
        let bodyURL = try await transport.writeMultipartBody(
            fileURL: fileURL, fields: .init(tagIDs: [], correspondentID: nil, documentTypeID: nil), boundary: boundary
        )
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        let body = try rawBody(at: bodyURL)
        let boundaryOccurrences = body.components(separatedBy: "--\(boundary)").count - 1
        XCTAssertEqual(boundaryOccurrences, 2, "A filename that merely looks like a boundary must not add extra delimiters")
        XCTAssertTrue(body.contains("filename=\"--Boundary-fake-9999--.pdf\""), "The filename itself is preserved verbatim")
    }

    private func assertFilenameSurvivesMultipartIntact(_ name: String) async throws {
        let fileURL = tempDir.appendingPathComponent(name)
        try write("payload", to: fileURL)

        let transport = makeTransport()
        let boundary = "Boundary-\(UUID().uuidString)"
        let bodyURL = try await transport.writeMultipartBody(
            fileURL: fileURL, fields: .init(tagIDs: [], correspondentID: nil, documentTypeID: nil), boundary: boundary
        )
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        let body = try rawBody(at: bodyURL)
        XCTAssertTrue(body.contains("filename=\"\(name)\"\r\n"), "Filename '\(name)' must survive intact in the header")
        XCTAssertTrue(body.contains("payload"), "File contents must be present")
        let dispositionLines = body.components(separatedBy: "\r\n").filter { $0.hasPrefix("Content-Disposition:") }
        XCTAssertEqual(dispositionLines.count, 1)
    }

    // MARK: - (b) Sizes: zero-byte, huge sparse, and growing files

    /// Paperless-ngx rejects an empty upload with a 4xx, which (since the terminal-4xx fix in
    /// c90b0d3) turns into an immediate `failed` row and a failure notification rather than a
    /// harmless retry loop. Queuing a zero-byte file as `.pending` therefore guarantees a doomed
    /// upload attempt and a spurious alert for every empty file a watch folder ever sees. Policy is
    /// to skip it at intake instead — `.skipped` with reason "Empty file" — mirroring the
    /// existing known-duplicate-hash skip, and to re-evaluate automatically once the file grows
    /// past zero bytes (see `testZeroByteFile_isRequeuedOncePreviouslyEmptyFileGrows` below).
    func testZeroByteFile_isSkippedAsEmptyFile_notQueuedForAWriteDoomedToFail() async throws {
        let fileURL = tempDir.appendingPathComponent("empty.pdf")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data())
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: fileURL.path
        )

        await FileScanner().scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true
        )

        let entry = try historyEntry(forPathSuffix: "empty.pdf")
        XCTAssertEqual(entry?.status, .skipped, "A zero-byte file must be skipped, not queued for a doomed upload")
        XCTAssertEqual(entry?.skippedReason, "Empty file")
        XCTAssertEqual(entry?.fileSize, 0)
    }

    /// The empty-file skip must not be permanent: once content is written to an empty
    /// file, the next scan must re-queue it as `.pending` via the same "content changed" upsert
    /// path that un-skips a known-duplicate-hash row, with the "Empty file" reason cleared.
    func testZeroByteFile_isRequeuedOncePreviouslyEmptyFileGrows() async throws {
        let fileURL = tempDir.appendingPathComponent("grows.pdf")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data())
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: fileURL.path
        )

        await FileScanner().scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true
        )
        let skipped = try historyEntry(forPathSuffix: "grows.pdf")
        XCTAssertEqual(skipped?.status, .skipped)
        XCTAssertEqual(skipped?.skippedReason, "Empty file")

        try Data("now has content".utf8).write(to: fileURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: fileURL.path
        )

        await FileScanner().scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true
        )
        let grown = try historyEntry(forPathSuffix: "grows.pdf")
        XCTAssertEqual(grown?.status, .pending, "A previously-empty file that grows must be re-queued for upload")
        XCTAssertNil(grown?.skippedReason, "The stale 'Empty file' reason must be cleared once the file has content")
        XCTAssertEqual(grown?.fileSize, Int64("now has content".utf8.count))
    }

    /// A 300 MB sparse file must stream through `writeMultipartBody`'s 256 KB chunked copy without
    /// the process's resident memory ballooning anywhere near the file size — this is the
    /// large-upload path the body builder exists to protect. Peak RSS is measured but only logged,
    /// per instructions, since `mach_task_basic_info` sampling around a single call is noisy.
    func testSparseFile300MB_streamsWithoutHoldingWholeFileInMemory() async throws {
        let fileURL = tempDir.appendingPathComponent("sparse-300mb.pdf")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data("%PDF-1.4\n".utf8))
        let handle = try FileHandle(forWritingTo: fileURL)
        let size: UInt64 = 300 * 1024 * 1024
        try handle.truncate(atOffset: size)
        try handle.close()

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((attrs[.size] as? UInt64) ?? 0, size)

        let before = residentMemoryBytes()
        let transport = makeTransport()
        let boundary = "Boundary-\(UUID().uuidString)"
        let bodyURL = try await transport.writeMultipartBody(
            fileURL: fileURL, fields: .init(tagIDs: [], correspondentID: nil, documentTypeID: nil), boundary: boundary
        )
        let after = residentMemoryBytes()
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        let bodyAttrs = try FileManager.default.attributesOfItem(atPath: bodyURL.path)
        let bodySize = (bodyAttrs[.size] as? UInt64) ?? 0
        XCTAssertGreaterThanOrEqual(bodySize, size, "The written body must contain the full file")

        if let before, let after {
            let delta = after > before ? after - before : 0
            let twiceFileSize = size * 2
            Logger.info(
                "Sparse-upload RSS delta: \(delta) bytes (file size \(size), 2x threshold \(twiceFileSize))",
                log: .general
            )
            // Best-effort assertion only — RSS sampling around a single async call is unreliable in
            // CI (ASan, sanitizers, and background GC can distort a single sample), so this is
            // logged rather than a hard failure per the task's instructions, but a wildly blown
            // budget (>2x file size) is still surfaced.
            if delta > twiceFileSize {
                XCTFail("Peak memory delta \(delta) exceeded 2x the 300MB file size — possible whole-file buffering regression")
            }
        } else {
            Logger.info("mach_task_basic_info unavailable in this environment; skipping memory assertion", log: .general)
        }
    }

    /// A file growing from 0 to 10MB in 1MB steps must be recorded exactly once by
    /// `FileEventIntake`, and only once its size has stopped changing — at the final size, not any
    /// intermediate one. Uses short debounce windows (rather than the 500ms/200ms/2s production
    /// defaults) so the test does not need to run for the full quiet period plus growth duration.
    func testGrowingFile_recordedExactlyOnceAtFinalSize() async throws {
        let mockRepo = MockQueueRepository()
        // `minimumQuietPeriod` must stay comfortably LARGER than the gap between growth steps —
        // otherwise a stabilization pass sampled between two writes can find size/mtime unchanged
        // across its own short settle+confirm window and conclude (wrongly) that the file, which
        // is still actively growing, has gone quiet. 1200ms of required quiet time against 150ms
        // between 1MB chunks keeps every mid-growth sample "too recent" to record even when a loaded
        // runner stretches a sleep several-fold.
        let growthStepInterval = Duration.milliseconds(150)
        let intake = FileEventIntake(
            syncRepo: mockRepo,
            settleDelay: .milliseconds(20),
            confirmDelay: .milliseconds(20),
            unstableRetryDelay: .milliseconds(100),
            minimumQuietPeriod: 1.2
        )

        let fileURL = tempDir.appendingPathComponent("growing.pdf")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data())
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }

        let oneMB = Data(repeating: 0x41, count: 1024 * 1024)
        var totalBytes: UInt64 = 0
        for _ in 0..<10 {
            handle.write(oneMB)
            totalBytes += UInt64(oneMB.count)
            intake.submit(path: fileURL.path, exclusions: .none)
            try await Task.sleep(for: growthStepInterval)
        }

        // Give the intake time to converge on the final, stable size once growth has stopped: at
        // least one full quiet period plus a couple of retry cycles of margin.
        try await Task.sleep(for: .milliseconds(3500))

        let calls = mockRepo.addFileCalls.filter { $0.path == fileURL.path }
        XCTAssertEqual(calls.count, 1, "A growing file must be recorded exactly once, not once per growth step; got \(calls.count)")
        XCTAssertEqual(calls.first?.fileSize, Int64(totalBytes), "The recorded size must be the FINAL size, not an intermediate one")
    }

    // MARK: - Memory measurement helper

    /// Best-effort current resident memory size via `mach_task_basic_info`. Returns nil when the
    /// call fails rather than throwing, since a sandboxed or restricted CI environment may not
    /// permit this Mach call at all.
    private func residentMemoryBytes() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result: kern_return_t = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { reboundPointer in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), reboundPointer, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return info.resident_size
    }
}
