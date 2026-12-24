// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

/// Events for an in-flight path are replayed, and an overflow with no drain does not latch the resync.
final class IntakeReplayAndOverflowTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("intake-replay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testEventDuringInFlightAddFileIsReplayed() async throws {
        let path = dir.appendingPathComponent("grow.pdf").path
        FileManager.default.createFile(atPath: path, contents: Data())
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: path)

        let repo = MockQueueRepository()
        let intake = FileEventIntake(
            syncRepo: repo, settleDelay: .seconds(1), confirmDelay: .milliseconds(50),
            unstableRetryDelay: .seconds(10), minimumQuietPeriod: 0)
        intake.submit(path: path, exclusions: .none)
        try await waitUntil { await intake.isInFlight(path) }

        // The path is provably mid-stabilization; the next event must be held for replay, not lost.
        try Data("now has bytes".utf8).write(to: URL(fileURLWithPath: path))
        intake.submit(path: path, exclusions: .none)
        try await waitUntil { await intake.hasPendingReplay(for: path) }

        try await waitUntil(timeout: 10) { repo.addFileCalls.count >= 2 }
        XCTAssertEqual(repo.addFileCalls.count, 2)
        XCTAssertGreaterThan(repo.addFileCalls.last?.fileSize ?? 0, 0)
        intake.shutdown()
    }

    private func waitUntil(timeout: Double = 5, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition not met within \(timeout)s")
    }

    func testOverflowWithNoDrainDoesNotLatchResync() async throws {
        let calls = Mutex1(false)
        let intake = FileEventIntake(syncRepo: MockQueueRepository(), resync: { calls.set() })
        await intake.noteBufferOverflow()
        XCTAssertTrue(calls.value, "the rescan is still requested")
        let latched = await intake.isResyncLatched
        XCTAssertFalse(latched)
        intake.shutdown()
    }
}

private final class Mutex1: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool
    init(_ initial: Bool) { flag = initial }
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
    func takeIfSet() -> Bool { lock.withLock { defer { flag = false }; return flag } }
}
