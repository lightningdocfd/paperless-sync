// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

/// Covers the quiet-period stabilization logic in `FileEventIntake.stabilize`: a file must not
/// only hold a stable size across the confirm window, its mtime must also already be old enough
/// to trust — otherwise a writer that merely pauses between bursts gets queued mid-write. Uses
/// short injected delays so these run in milliseconds instead of seconds.
final class FileEventIntakeStabilityTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-event-intake-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    // Generous relative to the test's own sleeps so a slow CI runner cannot shift a sample across
    // a window boundary: settle ends at ~30ms, confirm ends at ~180ms. unstableRetryDelay is kept
    // well past every test's assertion point, so "rescheduled" and "queued on retry" stay distinct
    // observations instead of a retry racing the assertion.
    private func makeIntake(
        repo: MockQueueRepository,
        minimumQuietPeriod: TimeInterval,
        confirmDelay: Duration = .milliseconds(150)
    ) -> FileEventIntake {
        FileEventIntake(
            syncRepo: repo,
            settleDelay: .milliseconds(30),
            confirmDelay: confirmDelay,
            unstableRetryDelay: .seconds(10),
            minimumQuietPeriod: minimumQuietPeriod
        )
    }

    private func setMtime(_ date: Date, atPath path: String) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }

    /// A file whose size stays the same across the confirm window but whose mtime changes between
    /// the two samples is still an in-flight write (e.g. a truncate-then-rewrite of the same
    /// length) and must be rescheduled rather than queued.
    func testSameSizeButNewMtimeBetweenSamplesIsRescheduledNotQueued() async throws {
        let path = tempDir.appendingPathComponent("same-size.pdf").path
        try Data("hello".utf8).write(to: URL(fileURLWithPath: path))
        try setMtime(Date(), atPath: path)

        let repo = MockQueueRepository()
        // minimumQuietPeriod set to 0 so only the size/mtime-change check is exercised here. A wide
        // confirm window (600ms) keeps the rewrite well clear of both samples: CI failed once with the
        // old 150ms window, most likely because a slow runner took the first sample after the 90ms rewrite.
        let intake = makeIntake(repo: repo, minimumQuietPeriod: 0, confirmDelay: .milliseconds(600))

        intake.submit(path: path, exclusions: .none)
        // Land the rewrite between the initial sample (~30ms) and the confirm sample (~630ms), so
        // both samples see the same size but a bumped mtime.
        try await Task.sleep(for: .milliseconds(300))
        try Data("world".utf8).write(to: URL(fileURLWithPath: path))
        try setMtime(Date(), atPath: path)

        try await Task.sleep(for: .milliseconds(900))

        XCTAssertTrue(repo.addFileCalls.isEmpty, "A file with a changed mtime must not be queued yet")
        intake.shutdown()
    }

    /// Two stable samples aren't enough when the mtime itself is still "now" — the writer may have
    /// simply paused between bursts for longer than confirmDelay.
    func testFileModifiedRightAtConfirmTimeIsRescheduled() async throws {
        let path = tempDir.appendingPathComponent("fresh-mtime.pdf").path
        try Data("stable content".utf8).write(to: URL(fileURLWithPath: path))

        let repo = MockQueueRepository()
        // A generous quiet period (60s) guarantees "now" never clears it during the test.
        let intake = makeIntake(repo: repo, minimumQuietPeriod: 60)

        intake.submit(path: path, exclusions: .none)
        try await Task.sleep(for: .milliseconds(400))

        XCTAssertTrue(repo.addFileCalls.isEmpty, "A file whose mtime is still within the quiet period must not be queued")
        intake.shutdown()
    }

    /// A file whose mtime is already old (untouched for longer than the quiet period) and whose
    /// size is stable across the confirm window is queued normally.
    func testFileUntouchedPastQuietPeriodIsQueued() async throws {
        let path = tempDir.appendingPathComponent("old.pdf").path
        try Data("done writing".utf8).write(to: URL(fileURLWithPath: path))
        try setMtime(Date().addingTimeInterval(-10), atPath: path)

        let repo = MockQueueRepository()
        let intake = makeIntake(repo: repo, minimumQuietPeriod: 2)

        intake.submit(path: path, exclusions: .none)
        try await Task.sleep(for: .milliseconds(400))

        XCTAssertEqual(repo.addFileCalls.count, 1)
        XCTAssertEqual(repo.addFileCalls.first?.path, path)
        intake.shutdown()
    }
}
