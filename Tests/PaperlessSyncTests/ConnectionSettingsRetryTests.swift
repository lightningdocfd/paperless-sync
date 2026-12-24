// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Every keystroke in a connection settings field used to call `triggerRetry()` synchronously,
/// resetting every queued failure and force-syncing immediately -- including on a half-typed
/// token or URL that was never going to be valid. These tests cover the ~1s debounce, and that
/// `persistAPIToken` skips the write (and therefore the retry) when the token didn't change.
@MainActor
final class ConnectionSettingsRetryTests: XCTestCase {

    /// Counts retries; `waitForCount` returns once the initial debounced retry has landed.
    private actor RetryCounter {
        var count = 0
        func increment() { count += 1 }

        func waitForCount(_ target: Int) async -> Int {
            for _ in 0..<150 where count < target { try? await Task.sleep(nanoseconds: 100_000_000) }
            return count
        }
    }

    private func makeSettings() -> ConnectionSettings {
        let syncRepo = MockQueueRepository()
        return ConnectionSettings(syncRepo: syncRepo)
    }

    func testRapidChangesOnlyTriggerOneRetryAfterTheDebounceWindow() async {
        let settings = makeSettings()
        actor Counter {
            var count = 0
            func increment() { count += 1 }
        }
        let counter = Counter()
        settings.syncTrigger = { Task { await counter.increment() } }

        // Simulate several keystrokes in quick succession.
        settings.apiToken = "t"
        settings.apiToken = "to"
        settings.apiToken = "tok"
        settings.apiToken = "toke"
        settings.apiToken = "token"

        // Before the debounce window elapses, nothing should have fired yet.
        try? await Task.sleep(nanoseconds: 300_000_000)
        var count = await counter.count
        XCTAssertEqual(count, 0, "a settled value shouldn't retry before the debounce window elapses")

        try? await Task.sleep(nanoseconds: 1_000_000_000)
        count = await counter.count
        XCTAssertEqual(count, 1, "five rapid changes must coalesce into exactly one retry")
    }

    func testPersistAPITokenSkipsWriteWhenTokenIsUnchanged() async {
        let settings = makeSettings()
        let counter = RetryCounter()
        settings.syncTrigger = { Task { await counter.increment() } }
        settings.apiToken = "existing-token"
        let baseline = await counter.waitForCount(1)

        await settings.persistAPIToken("existing-token")

        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let count = await counter.count - baseline
        XCTAssertEqual(count, 0, "persisting the same token must not trigger a retry")
        XCTAssertEqual(settings.apiToken, "existing-token")
    }

    func testPersistAPITokenWritesRefreshedTokenWithoutResettingFailures() async {
        let settings = makeSettings()
        let counter = RetryCounter()
        settings.syncTrigger = { Task { await counter.increment() } }
        settings.apiToken = "old-token"
        let baseline = await counter.waitForCount(1)

        await settings.persistAPIToken("new-token")

        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let count = await counter.count - baseline
        XCTAssertEqual(count, 0, "an automatic token refresh must not reset failed rows")
        XCTAssertEqual(settings.apiToken, "new-token")
    }
}
