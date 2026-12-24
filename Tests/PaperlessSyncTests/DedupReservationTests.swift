// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// Regression coverage for `SyncEngine.inFlightUploadHashesByItemID` (the in-batch dedup
/// reservation added to stop two queue rows for byte-identical content, claimed into the same
/// batch, from both uploading — see `FileChurnStressTests.testIdenticalContentAtTwoPathsUploadsOnceAndSkipsTheOther`).
///
/// The reservation itself is sound, but its original form (`markAsDuplicate` on the losing row)
/// wrote a PERMANENT `skipped` row the instant a race was detected — before the winning row's
/// upload had even been attempted, let alone confirmed. If the winner subsequently failed
/// (transient network error exhausting retries, a terminal 4xx, or a parked confirmation coming
/// back FAILURE), the loser was left marked "duplicate" forever for content that was never
/// actually stored anywhere: `fileHashExists` only treats a `done` row as proof of upload (see
/// `DedupCorrectnessTests`), a `skipped` row is never re-queued by rescan unless the file's
/// content itself changes (`QueueRepository.addFilesWithStatusSQL`'s `changed` predicate), and
/// `StatsRepository.pruneHistory` eventually deletes `skipped` rows outright. That is silent,
/// permanent data loss disguised as a successful dedup.
///
/// The fix: a row that loses the in-batch race is deferred back to `pending` (no retry spent,
/// mirroring `freshnessGuardDeferral`'s `deferWithoutRetry`), not permanently skipped. It is
/// re-evaluated on the very next cycle against the ordinary `done`-only dedup rule, so it is only
/// ever marked a duplicate once there is real evidence the content reached the server.
final class DedupReservationTests: XCTestCase {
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
            .appendingPathComponent("dedup-reservation-\(UUID().uuidString)", isDirectory: true)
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

    private func write(_ contents: String, to path: String, mtimeOffset: TimeInterval = -10) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(mtimeOffset)], ofItemAtPath: path
        )
    }

    private func makeEngine(client: MockUploadClient, maxConcurrentUploads: Int = 2, maxRetries: Int = 3) -> SyncEngine {
        let runtimeConfig = makeTestRuntimeConfig(
            watchPaths: [tempDir.path],
            maxRetries: maxRetries,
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

    private func historyItem(path: String) throws -> QueueItem? {
        try syncRepo.getHistory(limit: 1000).first { $0.filePath == path }
    }

    // MARK: - The core defect: a losing row must not be permanently branded a duplicate

    /// The winning row's upload is rejected with a terminal 4xx (no retry: `handleUploadError`
    /// treats `NetworkError.clientError` as immediately terminal). Content for this hash was
    /// NEVER stored anywhere. The losing row must not be left as a permanent, false "duplicate" —
    /// it must be re-evaluated and itself attempt the upload.
    func testLoserIsReEvaluatedNotPermanentlyDuplicatedWhenWinnerFailsTerminally() async throws {
        let pathA = tempDir.appendingPathComponent("a.pdf").path
        let pathB = tempDir.appendingPathComponent("b.pdf").path
        let contents = "identical-payload-terminal-failure"
        try write(contents, to: pathA)
        try write(contents, to: pathB)
        _ = try syncRepo.addFile(pathA, fileSize: Int64(contents.utf8.count), initialStatus: .pending)
        _ = try syncRepo.addFile(pathB, fileSize: Int64(contents.utf8.count), initialStatus: .pending)

        let client = MockUploadClient()
        await client.setUploadError(NetworkError.clientError(400, "rejected"))
        let engine = makeEngine(client: client)

        // One row reserves the hash and attempts the (failing) upload; the other loses the race
        // and must be deferred, not skipped — this is the core assertion the original
        // `markAsDuplicate`-on-collision code broke: it would mark the loser 'skipped' with a
        // "duplicate" reason BEFORE the winner's outcome (success or failure) was known.
        await engine.runOneBatchForTesting()

        let afterBatch1 = [try XCTUnwrap(historyItem(path: pathA)), try XCTUnwrap(historyItem(path: pathB))]
        // Whether the loser is deferred or re-evaluated within the same batch depends on when the
        // winner releases its reservation; either way no row may be left skipped or in flight.
        let statuses = Set(afterBatch1.map(\.status))
        XCTAssertTrue(statuses.isSubset(of: [.failed, .pending]), "Unexpected statuses: \(statuses)")
        XCTAssertTrue(statuses.contains(.failed), "At least one attempt must have been made and rejected")
        XCTAssertFalse(
            afterBatch1.contains { $0.status == .skipped },
            "No row may be permanently marked a duplicate before the winner's outcome is known"
        )
        XCTAssertFalse(
            afterBatch1.contains { ($0.skippedReason ?? "").lowercased().contains("duplicate") },
            "Content that was never stored anywhere must never be reported as a duplicate"
        )
        let failedRow = try XCTUnwrap(afterBatch1.first { $0.status == .failed })
        XCTAssertEqual(failedRow.lastError, "rejected", "The winner's own rejection reason must be preserved")

        // Note: `handleUploadError`'s `NetworkError.clientError` branch deliberately does not
        // increment `retries` (a 4xx will not succeed on an identical retry), which — pre-existing,
        // independent of this reservation fix — makes a terminally-`failed` clientError row
        // eligible for reclaim again on the very next cycle via `claimNextPendingBatch`'s
        // `status = 'failed' AND retries < maxRetries` branch. For two rows that both always get
        // rejected, that reclaim behavior (not this fix) is what drives further cycles, so this
        // test stops asserting after the one cycle whose outcome this fix actually governs.
        let uploaded = await client.uploadedPaths
        XCTAssertTrue(uploaded.isEmpty, "Every attempt was rejected; nothing was ever actually stored")
    }

    // Note: `handleUploadError`'s `item.retries >= maxRetries` branch (a transient error that
    // eventually exhausts retries, rather than an immediately-terminal 4xx) is not covered here
    // with a second racing-rows test — `CycleScheduler.calculateBackoff` imposes a real 30s+
    // minimum wait between attempts, and there is no deterministic way to force which of two
    // racing rows wins the in-batch hash reservation, so a fast, non-flaky integration test
    // cannot control which row's retries need pre-exhausting. Both branches feed the same
    // terminal `.failed` outcome through the same `defer` release, so
    // `testLoserIsReEvaluatedNotPermanentlyDuplicatedWhenWinnerFailsTerminally` above already
    // demonstrates the fix for the consequence that matters: a loser must never be left as a
    // permanent false duplicate when the winner never actually delivers the content, regardless
    // of which `handleUploadError` branch declares the winner terminal.

    // MARK: - The reservation must still prevent an actual double-upload when the winner succeeds

    func testWinnerSucceedsLoserIsDedupedOnlyAfterDoneRowExists() async throws {
        let pathA = tempDir.appendingPathComponent("a.pdf").path
        let pathB = tempDir.appendingPathComponent("b.pdf").path
        let contents = "identical-payload-success"
        try write(contents, to: pathA)
        try write(contents, to: pathB)
        _ = try syncRepo.addFile(pathA, fileSize: Int64(contents.utf8.count), initialStatus: .pending)
        _ = try syncRepo.addFile(pathB, fileSize: Int64(contents.utf8.count), initialStatus: .pending)

        let client = MockUploadClient()
        let engine = makeEngine(client: client)

        await engine.runOneBatchForTesting()
        let afterBatch1 = [try XCTUnwrap(historyItem(path: pathA)), try XCTUnwrap(historyItem(path: pathB))]
        let statuses1 = Set(afterBatch1.map(\.status))
        XCTAssertTrue(statuses1.contains(.done), "The winner succeeds this batch")
        XCTAssertTrue(
            statuses1.isSubset(of: [.done, .pending, .skipped]) && !statuses1.contains(.failed),
            "The loser is deferred or deduped against the finished row, never failed: \(statuses1)"
        )

        await engine.runOneBatchForTesting()
        let itemA = try XCTUnwrap(historyItem(path: pathA))
        let itemB = try XCTUnwrap(historyItem(path: pathB))
        XCTAssertEqual(Set([itemA.status, itemB.status]), [.done, .skipped])
        let skipped = itemA.status == .skipped ? itemA : itemB
        XCTAssertEqual(
            skipped.skippedReason, "Duplicate (Local SHA256 match)",
            "Once a genuine 'done' row exists, the loser is deduped through the ordinary done-row check"
        )

        let uploaded = await client.uploadedPaths
        XCTAssertEqual(uploaded.count, 1, "Identical content must still be uploaded exactly once")
    }

    // MARK: - No reservation leak across cycles

    /// The reservation is released in `processItem`'s `defer` regardless of outcome, so it must
    /// never survive past the row that created it — in particular, a later cycle must not find a
    /// stale reservation for an id that is no longer in flight.
    func testReservationDoesNotLeakAcrossCycles() async throws {
        let path = tempDir.appendingPathComponent("solo.pdf").path
        try write("solo-content", to: path)
        _ = try syncRepo.addFile(path, fileSize: 12, initialStatus: .pending)

        let client = MockUploadClient()
        let engine = makeEngine(client: client, maxConcurrentUploads: 1)

        await engine.runOneBatchForTesting()
        let item = try XCTUnwrap(historyItem(path: path))
        XCTAssertEqual(item.status, .done)

        // A second, unrelated file with different content must upload normally — if the
        // reservation somehow leaked, an unrelated hash would never collide anyway, but this
        // exercises that the engine is still fully functional (no stuck reservation blocking the
        // upload path) after a prior cycle's row completed.
        let path2 = tempDir.appendingPathComponent("solo2.pdf").path
        try write("different-content", to: path2)
        _ = try syncRepo.addFile(path2, fileSize: 17, initialStatus: .pending)
        await engine.runOneBatchForTesting()
        let item2 = try XCTUnwrap(historyItem(path: path2))
        XCTAssertEqual(item2.status, .done)
    }

    // MARK: - Cross-batch behavior for identical rows is unchanged

    /// Two rows for identical content claimed in DIFFERENT batches (not racing) must behave
    /// exactly as before this commit: the second is deduped by the ordinary `done`-row check,
    /// never touching the in-flight reservation at all.
    func testIdenticalContentAcrossDifferentBatchesUnchanged() async throws {
        let pathA = tempDir.appendingPathComponent("a.pdf").path
        let contents = "identical-payload-cross-batch"
        try write(contents, to: pathA)
        _ = try syncRepo.addFile(pathA, fileSize: Int64(contents.utf8.count), initialStatus: .pending)

        let client = MockUploadClient()
        let engine = makeEngine(client: client, maxConcurrentUploads: 1)
        await engine.runOneBatchForTesting()
        XCTAssertEqual(try XCTUnwrap(historyItem(path: pathA)).status, .done)

        // Only now does row B, with identical content, get added — an entirely separate batch.
        let pathB = tempDir.appendingPathComponent("b.pdf").path
        try write(contents, to: pathB)
        _ = try syncRepo.addFile(pathB, fileSize: Int64(contents.utf8.count), initialStatus: .pending)
        await engine.runOneBatchForTesting()

        let itemB = try XCTUnwrap(historyItem(path: pathB))
        XCTAssertEqual(itemB.status, .skipped)
        XCTAssertEqual(itemB.skippedReason, "Duplicate (Local SHA256 match)")

        let uploaded = await client.uploadedPaths
        XCTAssertEqual(uploaded, [pathA], "Row B never uploads; it is caught by the pre-existing done-row check")
    }
}
