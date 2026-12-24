// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
@testable import PaperlessSyncCore
import XCTest

/// SHA-256 of in-memory bytes, for asserting on what `RecordingUploadClient` captured.
/// `ChecksumUtility` only hashes from disk (by design, for large-file memory efficiency), so this
/// stays local to the test target rather than adding an in-memory overload to app code.
private func sha256Hex(of data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Stress coverage for "file churn during upload": files rewritten, deleted, renamed, or
/// duplicated while the sync pipeline is actively working on them. Complements
/// `NuclearStressTests` (DB contention) and `ChaosTests` (AppController concurrency), which do not
/// exercise real on-disk churn racing `SyncEngine.processItem`.
///
/// Every test drives a real `SyncEngine` against a real, temporary `DatabaseManager` (never the
/// live database — see `IsolatedRuntime`) and a `RecordingUploadClient` that reads the file's
/// bytes off disk at the moment it is "sent", the same way a real transport would, so a race
/// between a rewrite and an in-flight upload is genuinely exercised rather than assumed.
final class FileChurnStressTests: XCTestCase {
    private var db: DatabaseManager!
    private var syncRepo: CompositeSyncRepository!
    private var cacheRepo: CacheRepository!
    private var testDBPath: String!
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        testDBPath = IsolatedRuntime.temporaryDatabasePath()
        db = DatabaseManager(path: testDBPath)
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
        cacheRepo = CacheRepository(dbManager: db)

        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-churn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        db.close()
        try? FileManager.default.removeItem(atPath: testDBPath)
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        syncRepo = nil
        cacheRepo = nil
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func write(_ contents: String, to path: String, mtimeOffset: TimeInterval = 0) throws {
        try FileChurnStressTests.write(contents, to: path, mtimeOffset: mtimeOffset)
    }

    /// Free function (not a `self` method) so it can be captured by a detached `Task` closure
    /// without dragging the non-`Sendable` `XCTestCase` across the concurrency boundary.
    private static func write(_ contents: String, to path: String, mtimeOffset: TimeInterval = 0) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
        if mtimeOffset != 0 {
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(mtimeOffset)], ofItemAtPath: path
            )
        }
    }

    private func makeEngine(
        client: RecordingUploadClient,
        maxRetries: Int = 3,
        maxConcurrentUploads: Int = 1,
        enableHashDedup: Bool = true
    ) -> SyncEngine {
        let runtimeConfig = makeTestRuntimeConfig(
            watchPaths: [tempDir.path],
            maxRetries: maxRetries,
            maxConcurrentUploads: maxConcurrentUploads,
            enableHashDedup: enableHashDedup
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

    private func historyItem(path: String) throws -> QueueItem? {
        try syncRepo.getHistory(limit: 1000).first { $0.filePath == path }
    }

    // MARK: - (a) Rewrite before quiet period elapses

    /// A file is rewritten several times, racing the freshness guard that re-stats right before
    /// hashing (`SyncEngine.performUpload`'s pre/post-upload comparison, and
    /// `freshnessGuardDeferral`'s mtime check). The row must settle on the FINAL content only —
    /// never record `done` against an intermediate, stale version.
    func testRewriteDuringUploadEventuallyUploadsFinalContentOnly() async throws {
        let path = tempDir.appendingPathComponent("rewrite.pdf").path
        try write("version-0", to: path, mtimeOffset: -10)
        _ = try syncRepo.addFile(path, fileSize: 9, initialStatus: .pending)

        let client = RecordingUploadClient()
        await client.setUploadDelay(.milliseconds(120))
        let engine = makeEngine(client: client)

        // Gate the first upload rather than racing fixed sleeps against it. On CI run 34807091453
        // the sleep-based version lost the race: the whole version-0 upload finished before the
        // first rewrite was scheduled, so the row correctly landed `done` on version-0 and the loop
        // below stopped there. Parking `upload(...)` makes "rewritten while in flight" provable:
        // the engine has already hashed version-0 and entered the upload, and every rewrite lands
        // before the mock reads a single byte. Same approach as
        // `testFileDeletedDuringUploadEndsTerminalWithoutRetryStorm`.
        await client.setGateUploads(true)
        let firstBatch = Task { await engine.runOneBatchForTesting() }
        await client.waitForUploadEntered()
        for i in 1...3 {
            try FileChurnStressTests.write("version-\(i)-final", to: path)
        }
        // Later attempts run ungated so the loop below can converge on the final content.
        await client.setGateUploads(false)
        await client.releaseUpload()
        await firstBatch.value

        // Drive cycles until the row lands in a terminal state (done) or we exceed a generous
        // budget. Each cycle either uploads (and gets requeued if content changed mid-flight) or
        // is deferred by the freshness guard; both are bounded, so this converges quickly once the
        // rewrites stop.
        let deadline = Date().addingTimeInterval(6)
        var finalItem: QueueItem?
        while Date() < deadline {
            await engine.runOneBatchForTesting()
            if let item = try historyItem(path: path), item.status == .done {
                finalItem = item
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let item = try XCTUnwrap(finalItem, "The row must eventually reach 'done' once rewrites stop")
        XCTAssertEqual(item.status, .done)

        let finalContent = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(finalContent, "version-3-final")

        let uploads = await client.recordedUploads()
        XCTAssertFalse(uploads.isEmpty)
        // Every recorded byte-read must be a real, self-consistent snapshot (its stored SHA-256
        // matches its stored bytes) — this only guards the test double, not the app.
        for upload in uploads {
            XCTAssertEqual(sha256Hex(of: upload.data), upload.hash)
        }
        // The LAST upload attempt (the one that actually became 'done') must carry the final bytes.
        let lastUpload = try XCTUnwrap(uploads.last)
        XCTAssertEqual(String(data: lastUpload.data, encoding: .utf8), "version-3-final")

        // No 'done' row may exist for a stale intermediate hash: only the final content's hash may
        // ever satisfy fileHashExists.
        let finalHash = sha256Hex(of: Data("version-3-final".utf8))
        XCTAssertTrue(try syncRepo.fileHashExists(finalHash))
        for staleContent in ["version-0", "version-1-final", "version-2-final"] {
            let staleHash = sha256Hex(of: Data(staleContent.utf8))
            XCTAssertFalse(
                try syncRepo.fileHashExists(staleHash),
                "A stale intermediate version must never be recorded as done"
            )
        }
    }

    // MARK: - (b) Delete between claim and upload

    /// The file is deleted while an upload for it is already in flight (after the existence check
    /// that gates `processItem`, during the simulated network call). The row must not crash the
    /// engine, must not retry forever, and must end in a terminal state.
    func testFileDeletedDuringUploadEndsTerminalWithoutRetryStorm() async throws {
        let path = tempDir.appendingPathComponent("deleted.pdf").path
        try write("will-vanish", to: path, mtimeOffset: -10)
        _ = try syncRepo.addFile(path, fileSize: 11, initialStatus: .pending)

        let client = RecordingUploadClient()
        // Gate the mock's upload instead of racing a fixed sleep against it: `upload(...)` parks
        // as soon as it is entered (before it ever opens the file) and only proceeds once the
        // test explicitly releases it. This proves the delete lands strictly while the upload is
        // in flight, rather than assuming a 25ms sleep wins the race against engine/scheduler
        // timing. On CI run 34776156052 the fixed-sleep version raced and lost: under load the
        // whole upload — sleep, read, and completion — finished before the deferred delete task
        // ever got scheduled, so the row landed `done` instead of terminal-failed.
        await client.setGateUploads(true)
        // maxRetries: 0 bounds this to exactly one attempt, so the test does not depend on the
        // real (30s+) exponential backoff to observe a bounded outcome.
        let engine = makeEngine(client: client, maxRetries: 0)

        async let cycle: Void = engine.runOneBatchForTesting()
        // Block until `upload(...)` has actually been entered and is parked waiting to be
        // released — a provable "upload in flight" state, not a guess based on wall-clock timing.
        await client.waitForUploadEntered()
        try? FileManager.default.removeItem(atPath: path)
        await client.releaseUpload()
        await cycle

        // With the delete provably landing before the mock ever reads the file, and maxRetries: 0
        // exhausting the single attempt immediately, `handleUploadError` takes the
        // "max retries exceeded" branch (`item.retries >= maxRetries` is `0 >= 0`) and the row
        // lands `.failed` — never `.skipped`, and never removed (the existence check that removes
        // a row outright runs before the upload attempt, at claim time, when the file still
        // existed). Assert that terminal state precisely rather than accepting either outcome.
        let item = try XCTUnwrap(historyItem(path: path), "A deleted-mid-upload row must remain in history, not vanish")
        XCTAssertEqual(
            item.status, .failed,
            "A file deleted mid-upload (after the existence check, during the network call) must land .failed; got \(item.status)"
        )
        XCTAssertLessThanOrEqual(item.retries, 1, "A bounded maxRetries: 0 config must not let retries grow unbounded")

        // The queue must not still be claiming a terminal row.
        let remaining = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 0, limit: 10)
        XCTAssertTrue(remaining.isEmpty, "A terminal row must not be reclaimed — that would be a retry storm")

        // Running more cycles must not resurrect it or crash.
        await engine.runOneBatchForTesting()
        await engine.runOneBatchForTesting()
        let uploads = await client.recordedUploads()
        XCTAssertEqual(uploads.count, 0, "The delete landed before the mock ever read the file; nothing should be recorded as sent")
    }

    // MARK: - (c) Rename mid-cycle

    /// The file is renamed to a new path within the same watch root while its upload is in
    /// flight. The in-flight upload (which already read the bytes) completes successfully under
    /// the old path; a later intake pass discovers the new path and — with local hash dedup — must
    /// recognise the identical content and skip it rather than uploading it a second time.
    func testRenameMidUploadResultsInExactlyOneSuccessfulUpload() async throws {
        let oldPath = tempDir.appendingPathComponent("old-name.pdf").path
        let newPath = tempDir.appendingPathComponent("new-name.pdf").path
        try write("stable-content", to: oldPath, mtimeOffset: -10)
        _ = try syncRepo.addFile(oldPath, fileSize: 14, initialStatus: .pending)

        let client = RecordingUploadClient()
        await client.setUploadDelay(.milliseconds(100))
        let engine = makeEngine(client: client)

        async let firstCycle: Void = engine.runOneBatchForTesting()
        try await Task.sleep(for: .milliseconds(25))
        try FileManager.default.moveItem(atPath: oldPath, toPath: newPath)
        await firstCycle

        let oldItem = try XCTUnwrap(historyItem(path: oldPath))
        XCTAssertEqual(oldItem.status, .done, "Bytes already read before the rename must still be recorded as delivered")

        // Simulate what FileEventIntake would do once it sees the new path settle: queue it.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: newPath
        )
        _ = try syncRepo.addFile(newPath, fileSize: 14, initialStatus: .pending)
        await engine.runOneBatchForTesting()

        let newItem = try XCTUnwrap(historyItem(path: newPath))
        XCTAssertEqual(newItem.status, .skipped, "Identical content under the renamed path must be locally deduped, not re-uploaded")
        XCTAssertEqual(newItem.skippedReason, "Duplicate (Local SHA256 match)")

        let uploads = await client.recordedUploads()
        XCTAssertEqual(uploads.count, 1, "Exactly one successful upload of the content must occur across the old and new paths")
        XCTAssertEqual(String(data: uploads[0].data, encoding: .utf8), "stable-content")
    }

    // MARK: - (d) Burst of 500 files

    /// 500 files created in a burst, each already past the quiet period at intake time (backdated
    /// mtime), driven through the engine in batches. All 500 must reach `done` exactly once, with
    /// no duplicate `file_hash` among `done` rows (every file has distinct content).
    func testBurstOf500FilesAllUploadExactlyOnceWithNoDuplicateHashes() async throws {
        let count = 500
        var scanned: [ScannedFile] = []
        scanned.reserveCapacity(count)
        let mtime = Date().addingTimeInterval(-10).timeIntervalSince1970

        for i in 0..<count {
            let path = tempDir.appendingPathComponent("burst-\(i).pdf").path
            let contents = "burst-file-contents-\(i)"
            try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: mtime)], ofItemAtPath: path
            )
            scanned.append(ScannedFile(path: path, size: Int64(contents.utf8.count), status: .pending))
        }

        let added = try syncRepo.addFilesWithStatus(scanned, bypassDebounce: true)
        XCTAssertEqual(added, count)

        let client = RecordingUploadClient()
        let engine = makeEngine(client: client, maxConcurrentUploads: 100)

        // Drain the queue in batches of up to 100 (maxConcurrentUploads), rather than looping with
        // sleeps, to keep this fast and deterministic.
        for _ in 0..<((count / 100) + 2) {
            let pendingBefore = try syncRepo.count(status: .pending)
            if pendingBefore == 0 { break }
            await engine.runOneBatchForTesting()
        }

        let doneCount = try syncRepo.count(status: .done)
        XCTAssertEqual(doneCount, count, "All 500 files must reach done")

        let history = try syncRepo.getHistory(limit: count + 10)
        let doneItems = history.filter { $0.status == .done }
        XCTAssertEqual(doneItems.count, count)

        let hashes = doneItems.compactMap(\.fileHash)
        XCTAssertEqual(hashes.count, count, "Every done row must have recorded a hash")
        XCTAssertEqual(
            Set(hashes).count, count,
            "500 distinct file contents must never collapse to fewer distinct hashes (no re-upload recorded as a duplicate new row)"
        )

        let uploads = await client.recordedUploads()
        XCTAssertEqual(uploads.count, count, "Each of the 500 files must be uploaded exactly once")
        XCTAssertEqual(Set(uploads.map(\.path)).count, count, "No path uploaded more than once")
    }

    // MARK: - (e) Same content, two paths

    /// Identical content appears under two different paths at (roughly) the same time. Local
    /// dedup must upload the content once and record the second row `skipped` with the dedup
    /// reason `SyncEngine.checkDeduplicate` actually uses.
    func testIdenticalContentAtTwoPathsUploadsOnceAndSkipsTheOther() async throws {
        let pathA = tempDir.appendingPathComponent("copy-a.pdf").path
        let pathB = tempDir.appendingPathComponent("copy-b.pdf").path
        let contents = "identical-payload"
        try write(contents, to: pathA, mtimeOffset: -10)
        try write(contents, to: pathB, mtimeOffset: -10)

        _ = try syncRepo.addFile(pathA, fileSize: Int64(contents.utf8.count), initialStatus: .pending)
        _ = try syncRepo.addFile(pathB, fileSize: Int64(contents.utf8.count), initialStatus: .pending)

        let client = RecordingUploadClient()
        // A small delay guarantees the race: without it, the first row could finish (and record
        // 'done') before the second even computes its hash, which would make this test pass for a
        // reason unrelated to the concurrent-batch race it exists to cover.
        await client.setUploadDelay(.milliseconds(50))
        let engine = makeEngine(client: client, maxConcurrentUploads: 2)

        await engine.runOneBatchForTesting()

        // Concurrent claims (maxConcurrentUploads: 2) race both rows through `checkDeduplicate`
        // before either reaches `done`. The row that loses the race is deferred back to `pending`
        // without spending a retry rather than permanently marked a duplicate — the winner is
        // still only in flight and could yet fail — so a second batch is needed for the loser to
        // be re-evaluated against the winner's now-`done` row.
        let afterFirstBatch = [try XCTUnwrap(historyItem(path: pathA)), try XCTUnwrap(historyItem(path: pathB))]
        XCTAssertEqual(
            Set(afterFirstBatch.map(\.status)), [.done, .pending],
            "The losing row is deferred, not permanently skipped, while the winner is still only in flight"
        )

        await engine.runOneBatchForTesting()

        let itemA = try XCTUnwrap(historyItem(path: pathA))
        let itemB = try XCTUnwrap(historyItem(path: pathB))
        let statuses = Set([itemA.status, itemB.status])
        XCTAssertEqual(statuses, [.done, .skipped], "One copy uploads, the other is locally deduped")

        let skippedItem = itemA.status == .skipped ? itemA : itemB
        // By the second batch the winner has reached `done`, so the deferred row is now caught by
        // the ordinary done-row check, not the in-flight reservation.
        XCTAssertEqual(skippedItem.skippedReason, "Duplicate (Local SHA256 match)")

        let uploads = await client.recordedUploads()
        XCTAssertEqual(uploads.count, 1, "Identical content at two paths must be uploaded exactly once")
        XCTAssertEqual(String(data: uploads[0].data, encoding: .utf8), contents)
    }
}

// MARK: - Test double

/// A record of one "wire" upload: the bytes as read from disk at the moment of the call (mirroring
/// what a real HTTP transport streams), and their SHA-256.
struct RecordedUpload: Sendable {
    let path: String
    let data: Data
    let hash: String
}

/// An upload client that actually reads the file's bytes off disk when `upload` is called —
/// unlike `MockUploadClient`, which only records the path — so a test can assert on exactly what
/// content reached "the server" when the file was rewritten, deleted, or renamed mid-flight.
/// Supports an artificial delay to open a window for a concurrent on-disk mutation to race it.
actor RecordingUploadClient: PaperlessUploading {
    /// When the delay runs relative to reading the file's bytes. `.readThenDelay` models a
    /// transport that opens/reads the file up front and spends the delay transmitting it — a
    /// rewrite or rename that lands during the delay is invisible to what was actually sent (only
    /// `SyncEngine`'s own pre/post-attribute check can catch it). `.delayThenRead` models a
    /// transport that only opens the file once it actually starts sending — a delete or rename
    /// that lands during the delay makes the read itself fail, the same way a real deleted file
    /// would.
    enum ReadTiming: Sendable { case readThenDelay, delayThenRead }

    private var uploadDelay: Duration = .zero
    private var readTiming: ReadTiming = .readThenDelay
    private var uploads: [RecordedUpload] = []
    private var nextDocumentID = 1

    func setUploadDelay(_ delay: Duration, readTiming: ReadTiming = .readThenDelay) {
        uploadDelay = delay
        self.readTiming = readTiming
    }

    // MARK: - Deterministic in-flight gating
    //
    // `setUploadDelay`'s artificial delay only opens a *probabilistic* window for a concurrent
    // on-disk mutation to race it — a test still has to sleep some fixed duration and hope it
    // lands inside that window, which is exactly what flaked under CI load (see
    // `testFileDeletedDuringUploadEndsTerminalWithoutRetryStorm`). Gating instead makes "the
    // upload is in flight" a provable state: `upload(...)` suspends the instant it is entered,
    // signalling any caller parked in `waitForUploadEntered()`, and does not proceed to read the
    // file until the test calls `releaseUpload()`. Both sides are actor-isolated methods with no
    // `await` before their flag check, so there is no window for the signal to be set before the
    // waiter starts waiting (or vice versa) — ordering is enforced by actor isolation, not timing.
    private var gateUploads = false
    private var uploadEnteredFlag = false
    private var uploadEnteredContinuation: CheckedContinuation<Void, Never>?
    private var releaseAllowed = false
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func setGateUploads(_ gated: Bool) {
        gateUploads = gated
    }

    /// Suspends until an `upload(...)` call has been entered and is parked waiting for
    /// `releaseUpload()`. Only meaningful when `setGateUploads(true)` was called first.
    func waitForUploadEntered() async {
        if uploadEnteredFlag { return }
        await withCheckedContinuation { continuation in
            uploadEnteredContinuation = continuation
        }
    }

    /// Resumes an `upload(...)` call parked by `setGateUploads(true)`.
    func releaseUpload() {
        releaseAllowed = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    private func signalUploadEntered() {
        uploadEnteredFlag = true
        uploadEnteredContinuation?.resume()
        uploadEnteredContinuation = nil
    }

    private func waitForRelease() async {
        if releaseAllowed { return }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func recordedUploads() -> [RecordedUpload] {
        uploads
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

    nonisolated func computeSHA256(url: URL) throws -> String {
        try ChecksumUtility.computeSHA256(url: url)
    }

    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool {
        false
    }

    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState { .unknown }

    func upload(
        filePath: String,
        routing: SyncRoutingDecision,
        uploadConfig: UploadConfig,
        timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt {
        func readBytes() throws -> Data {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)) else {
                throw NSError(
                    domain: NSCocoaErrorDomain, code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "The file couldn't be opened because there is no such file."]
                )
            }
            return data
        }

        if gateUploads {
            signalUploadEntered()
            await waitForRelease()
        }

        let data: Data
        if readTiming == .delayThenRead {
            if uploadDelay > .zero { try await Task.sleep(for: uploadDelay) }
            data = try readBytes()
        } else {
            data = try readBytes()
            if uploadDelay > .zero { try await Task.sleep(for: uploadDelay) }
        }

        let hash = sha256Hex(of: data)
        uploads.append(RecordedUpload(path: filePath, data: data, hash: hash))
        progressHandler?(UploadProgress(
            filename: URL(fileURLWithPath: filePath).lastPathComponent,
            bytesSent: Int64(data.count), totalBytes: Int64(data.count)
        ))

        let documentID = nextDocumentID
        nextDocumentID += 1
        return UploadReceipt(taskID: "recording-task-\(documentID)", confirmation: .confirmed(documentID: documentID))
    }
}
