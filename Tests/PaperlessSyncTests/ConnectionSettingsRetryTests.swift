// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSync
import XCTest

/// Every keystroke in a connection settings field used to call `triggerRetry()` synchronously,
/// resetting every queued failure and force-syncing immediately -- including on a half-typed
/// token or URL that was never going to be valid. These tests cover the ~1s debounce, and that
/// `persistAPIToken` skips the write (and therefore the retry) when the token didn't change.
@MainActor
final class ConnectionSettingsRetryTests: XCTestCase {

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
        settings.apiToken = "existing-token"
        // Let the initial change's debounced retry settle before measuring the next one.
        try? await Task.sleep(nanoseconds: 1_100_000_000)

        actor Counter {
            var count = 0
            func increment() { count += 1 }
        }
        let counter = Counter()
        settings.syncTrigger = { Task { await counter.increment() } }

        await settings.persistAPIToken("existing-token")

        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let count = await counter.count
        XCTAssertEqual(count, 0, "persisting the same token must not trigger a retry")
        XCTAssertEqual(settings.apiToken, "existing-token")
    }

    func testPersistAPITokenWritesRefreshedTokenWithoutResettingFailures() async {
        let settings = makeSettings()
        settings.apiToken = "old-token"
        try? await Task.sleep(nanoseconds: 1_100_000_000)

        actor Counter {
            var count = 0
            func increment() { count += 1 }
        }
        let counter = Counter()
        settings.syncTrigger = { Task { await counter.increment() } }

        await settings.persistAPIToken("new-token")

        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let count = await counter.count
        XCTAssertEqual(count, 0, "an automatic token refresh must not reset failed rows")
        XCTAssertEqual(settings.apiToken, "new-token")
    }
}
