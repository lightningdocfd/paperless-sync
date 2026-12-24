// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation
@testable import PaperlessSyncCore
import XCTest

@MainActor
final class VolumeMountRetrierTests: XCTestCase {
    private final class Counter {
        var restores = 0
        var hasUnavailable = true
    }

    private func make(_ center: NotificationCenter, _ counter: Counter) -> VolumeMountRetrier {
        VolumeMountRetrier(
            center: center, delay: .milliseconds(20),
            hasUnavailable: { counter.hasUnavailable }, restore: { counter.restores += 1 })
    }

    private func waitFor(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testMountBurstReResolvesOnceAfterTheDebounce() async throws {
        let center = NotificationCenter()
        let counter = Counter()
        let retrier = make(center, counter)
        retrier.start()
        defer { retrier.stop() }
        for _ in 0..<3 { center.post(name: NSWorkspace.didMountNotification, object: nil) }
        let fired = await waitFor { counter.restores >= 1 }
        XCTAssertTrue(fired)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(counter.restores, 1, "a burst of mounts is one re-resolve")
    }

    func testNoUnavailableFoldersMeansNoReResolve() async throws {
        let center = NotificationCenter()
        let counter = Counter()
        counter.hasUnavailable = false
        let retrier = make(center, counter)
        retrier.start()
        defer { retrier.stop() }
        center.post(name: NSWorkspace.didMountNotification, object: nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(counter.restores, 0)
    }

    func testStopRemovesTheObserverAndCancelsAPendingRetry() async throws {
        let center = NotificationCenter()
        let counter = Counter()
        let retrier = make(center, counter)
        retrier.start()
        center.post(name: NSWorkspace.didMountNotification, object: nil)
        retrier.stop()
        center.post(name: NSWorkspace.didMountNotification, object: nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(counter.restores, 0)
    }
}
