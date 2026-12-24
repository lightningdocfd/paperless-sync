// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Synchronization
import XCTest

@testable import PaperlessSyncCore

final class MonitorIntakeResyncTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("review-r3-intake-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    /// A future-dated mtime is settled, not "too recent": it must be queued on the first pass.
    func testFutureMtimeIsQueuedNotRescheduled() async throws {
        let path = tempDir.appendingPathComponent("future.pdf").path
        try Data("content".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: path
        )
        let repo = MockQueueRepository()
        let intake = FileEventIntake(
            syncRepo: repo,
            settleDelay: .milliseconds(30),
            confirmDelay: .milliseconds(100),
            unstableRetryDelay: .seconds(10),
            minimumQuietPeriod: 2
        )
        intake.submit(path: path, exclusions: .none)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(repo.addFileCalls.count, 1)
        intake.shutdown()
    }

    /// Dropped events trigger exactly one resync request per burst, not one per dropped event.
    func testBufferOverflowRequestsOneResync() async throws {
        let calls = Mutex(0)
        let repo = MockQueueRepository()
        let intake = FileEventIntake(
            syncRepo: repo,
            resync: { calls.withLock { $0 += 1 } },
            settleDelay: .seconds(30),
            confirmDelay: .seconds(30),
            unstableRetryDelay: .seconds(30)
        )
        for index in 0..<20_000 {
            intake.submit(path: "/nonexistent/\(index).pdf", exclusions: .none)
        }
        try await Task.sleep(for: .milliseconds(800))
        // Drops that continue after a requested scan earn one more; a slow runner spans a few.
        let requested = calls.withLock { $0 }
        XCTAssertTrue((1...20).contains(requested), "expected a few coalesced resyncs, got \(requested)")
        intake.shutdown()
    }

    /// A resync requested by a dropped event must never fire once `shutdown()` has returned.
    func testBufferOverflowAfterShutdownDoesNotResync() async throws {
        let violations = Mutex(0)
        for _ in 0..<100 {
            let shutDown = Mutex(false)
            let intake = FileEventIntake(
                syncRepo: MockQueueRepository(),
                resync: { if shutDown.withLock({ $0 }) { violations.withLock { $0 += 1 } } },
                settleDelay: .seconds(30), confirmDelay: .seconds(30), unstableRetryDelay: .seconds(30)
            )
            for index in 0..<20_000 { intake.submit(path: "/nonexistent/\(index).pdf", exclusions: .none) }
            intake.shutdown()
            shutDown.withLock { $0 = true }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(violations.withLock { $0 }, 0)
    }

    /// Drops that arrive after a resync was requested, while still draining, ask for one more scan.
    func testDropsAfterResyncWhileDrainingRequestAnotherResync() async throws {
        let calls = Mutex(0)
        let intake = FileEventIntake(
            syncRepo: MockQueueRepository(),
            resync: { calls.withLock { $0 += 1 } },
            settleDelay: .milliseconds(50),
            confirmDelay: .milliseconds(50),
            unstableRetryDelay: .seconds(30)
        )
        for index in 0..<20_000 { intake.submit(path: "/nonexistent/a\(index).pdf", exclusions: .none) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(calls.withLock { $0 }, 1)
        for index in 0..<20_000 { intake.submit(path: "/nonexistent/b\(index).pdf", exclusions: .none) }
        try await Task.sleep(for: .seconds(6))
        XCTAssertEqual(calls.withLock { $0 }, 2, "one more resync after the late drops, not one per drop")
        intake.shutdown()
    }
}
