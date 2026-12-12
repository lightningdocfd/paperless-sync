// SPDX-License-Identifier: GPL-3.0-only
//
//  Round10VerificationTests.swift
//  PaperlessSyncTests
//
//  Follow-up coverage for four commits: ac5fb01 (zero-byte-file skip), ef5cbcf (one
//  auth-failure notification per outage), cd4e0e1 (case-folded metadata cache keys), and
//  3285ec3 (History table Retries column / awaiting-confirmation text). Each test documents a
//  question about those commits, whether the answer is "this holds" or "known, accepted limitation".
//

import Foundation
import XCTest

@testable import PaperlessSync

// MARK: - ac5fb01: empty-file skip ordering and dedup interaction

final class Round10EmptyFileOrderingTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("round10-empty-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func makeIntake(repo: MockQueueRepository, minimumQuietPeriod: TimeInterval) -> FileEventIntake {
        FileEventIntake(
            syncRepo: repo,
            settleDelay: .milliseconds(200),
            confirmDelay: .milliseconds(1000),
            unstableRetryDelay: .seconds(10),
            minimumQuietPeriod: minimumQuietPeriod
        )
    }

    /// Q3: does the 2s quiet period run BEFORE the "empty file" classification, so a file that is
    /// zero bytes only because it is still mid-write is deferred/rescheduled rather than skipped?
    /// Create an empty file, submit it immediately, then fill it well inside the confirm window —
    /// `identityChanged` must catch the size change and reschedule, so "Empty file" is never
    /// recorded for a transient, still-being-written zero-byte state.
    func testTransientEmptyFileDuringWriteIsNeverSkippedAsEmpty() async throws {
        let path = tempDir.appendingPathComponent("transient-empty.pdf").path
        FileManager.default.createFile(atPath: path, contents: Data())
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)

        let repo = MockQueueRepository()
        // minimumQuietPeriod 0 isolates this test to the settle/confirm size-change check —
        // Q3's ordering claim is about that check running before the size==0 classification.
        let intake = makeIntake(repo: repo, minimumQuietPeriod: 0)

        intake.submit(path: path, exclusions: .none)
        // Land inside the settle→confirm window (~200ms to ~1200ms) so both samples never agree on
        // size 0; the wide window keeps a loaded runner from missing it.
        try await Task.sleep(for: .milliseconds(600))
        try Data("final bytes".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)

        try await Task.sleep(for: .milliseconds(1500))

        XCTAssertTrue(
            repo.addFileCalls.isEmpty,
            "A file whose size changed mid-confirm-window must be rescheduled, not queued at all yet"
        )
        intake.shutdown()
    }

    /// Complementary case: a file that settles AND clears the quiet period while still at zero
    /// bytes is a genuinely empty file and must be recorded `.skipped` — this is the behavior
    /// ac5fb01 introduced, pinned here at the `FileEventIntake` level (unit-level, complementing
    /// `FilesystemEdgeCaseStressTests.testZeroByteFile_isSkippedAsEmptyFile_notQueuedForAWriteDoomedToFail`,
    /// which exercises the same policy through `FileScanner`).
    func testGenuinelyEmptyFileSettledPastQuietPeriodIsSkipped() async throws {
        let path = tempDir.appendingPathComponent("really-empty.pdf").path
        FileManager.default.createFile(atPath: path, contents: Data())
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: path
        )

        let repo = MockQueueRepository()
        let intake = makeIntake(repo: repo, minimumQuietPeriod: 0)

        intake.submit(path: path, exclusions: .none)
        for _ in 0..<100 where repo.addFileCalls.isEmpty { try await Task.sleep(for: .milliseconds(100)) }

        XCTAssertEqual(repo.addFileCalls.count, 1)
        XCTAssertEqual(repo.addFileCalls.first?.status, .skipped)
        XCTAssertEqual(repo.addFileCalls.first?.fileSize, 0)
        intake.shutdown()
    }
}

/// Q1/Q2: traces what happens to a `done` row's `file_hash` when a previously-uploaded file is
/// truncated to zero bytes (entering the new "Empty file" skip) and then rewritten with its
/// ORIGINAL content, using `QueueRepository` directly (both upsert paths: `addFile`, the
/// live-FSEvents path, and `addFilesWithStatus`, the batch/startup-rescan path).
final class Round10EmptyFileDedupInteractionTests: XCTestCase {
    var db: DatabaseManager!
    var repo: CompositeSyncRepository!

    override func setUpWithError() throws {
        try super.setUpWithError()
        db = DatabaseManager(path: ":memory:")
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        db = nil
        repo = nil
        try super.tearDownWithError()
    }

    private func makeTempFile(size: Int) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("round10-\(UUID().uuidString).pdf")
        try Data(repeating: 0x41, count: size).write(to: url)
        return url.path
    }

    /// Q2: an `awaiting_confirmation` row must not be touched by a same-path `addFile` upsert
    /// (e.g. a stray FSEvents re-notify while the consume task is still being polled) — the
    /// `WHERE queue.status NOT IN ('processing', 'awaiting_confirmation')` guard on `upsertFileSQL`
    /// must leave `task_id` intact.
    func testAwaitingConfirmationRowKeepsTaskIdAcrossATruncationEvent() throws {
        let path = try makeTempFile(size: 100)
        _ = try repo.addFile(path, fileSize: 100, initialStatus: .pending)
        guard let row = try repo.getHistory(limit: 10).first(where: { $0.filePath == path }) else {
            return XCTFail("Row not found")
        }
        try repo.setAwaitingConfirmation(id: row.id, taskID: "task-123")

        // Truncate the file on disk and replay the same event `FileEventIntake` would emit.
        try Data().write(to: URL(fileURLWithPath: path))
        _ = try repo.addFile(path, fileSize: 0, initialStatus: .skipped, skippedReason: "Empty file")

        let after = try XCTUnwrap(try repo.getHistory(limit: 10).first(where: { $0.filePath == path }))
        XCTAssertEqual(after.status, .awaitingConfirmation, "An awaiting_confirmation row must not be reclassified")
        XCTAssertEqual(after.taskID, "task-123", "task_id must survive an event against a row that is awaiting confirmation")
    }

    /// Q1: documents the known, accepted limitation this surfaced — it is NOT a regression
    /// introduced by ac5fb01 (the same `file_hash = CASE WHEN changed THEN NULL ELSE ...` clause
    /// in `upsertFileSQL` predates it and already nulled the hash on any size change), but the new
    /// "Empty file" skip makes the transient-zero-bytes window more common (skips are silent,
    /// where the pre-ac5fb01 behavior surfaced as a `failed` row/notification). A `done` row
    /// truncated to zero bytes loses its `file_hash` (the intake paths never carry a hash to
    /// persist — only a hashing pass right before upload does), so if it is then rewritten with
    /// its ORIGINAL content, `fileHashExists` — which only trusts `status = 'done'` rows — finds
    /// no match for the row itself and the content re-uploads. In practice this is commonly
    /// masked by `CacheRepository.isChecksumRemote`'s server-side manifest cache (unaffected by
    /// local truncation) when server-side dedup is enabled; it is a real gap only when local-hash
    /// dedup is the sole defense. Pinned here rather than "fixed" because the only correct fix
    /// (compare a freshly-computed hash at intake against the row's own prior hash before
    /// discarding it) needs eager hashing on every FSEvents callback, a deliberate performance
    /// tradeoff this codebase avoids elsewhere (hashing happens once, lazily, just before upload).
    func testTruncatingADoneRowToEmptyThenRestoringOriginalContentLosesLocalHashDedup() throws {
        let path = try makeTempFile(size: 200)
        _ = try repo.addFile(path, fileSize: 200, initialStatus: .pending)
        let row = try XCTUnwrap(try repo.getHistory(limit: 10).first(where: { $0.filePath == path }))
        try repo.setStatus(id: row.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        try repo.setFileHash(id: row.id, hash: "original-content-hash")
        XCTAssertTrue(try repo.fileHashExists("original-content-hash"), "Sanity: the done row proves the hash")

        // Truncate to zero bytes and quiet-settle past the window, as `FileEventIntake` would.
        try Data().write(to: URL(fileURLWithPath: path))
        _ = try repo.addFile(path, fileSize: 0, initialStatus: .skipped, skippedReason: "Empty file")

        let skipped = try XCTUnwrap(try repo.getHistory(limit: 10).first(where: { $0.filePath == path }))
        XCTAssertEqual(skipped.status, .skipped)
        XCTAssertEqual(skipped.skippedReason, "Empty file")
        XCTAssertFalse(
            try repo.fileHashExists("original-content-hash"),
            "Known limitation: truncating a done row to empty clears its hash, so local dedup for that " +
                "content is lost until server-side checksum dedup (isChecksumRemote) or a re-upload covers it"
        )

        // Restore the ORIGINAL content (same bytes, same hash) — as far as intake is concerned
        // this looks like any other content-changed event.
        try Data(repeating: 0x41, count: 200).write(to: URL(fileURLWithPath: path))
        _ = try repo.addFile(path, fileSize: 200, initialStatus: .pending, skippedReason: nil)

        let restored = try XCTUnwrap(try repo.getHistory(limit: 10).first(where: { $0.filePath == path }))
        XCTAssertEqual(restored.status, .pending, "Content-changed upsert must re-queue the restored file")
        XCTAssertNil(restored.skippedReason, "The stale 'Empty file' reason must be cleared")
        XCTAssertNil(restored.fileHash, "No local hash survives to short-circuit a genuine content re-check at upload time")
    }
}
