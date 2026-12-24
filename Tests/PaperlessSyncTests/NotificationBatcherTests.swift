// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

/// Exercises `NotificationBatcher` directly rather than through `NotificationManager`: `center`
/// resolves to nil under XCTest (see the `NSClassFromString("XCTest")` guard in
/// `NotificationManager`), so `send(...)` always no-ops and real delivery can't be observed. The
/// batcher's `deliveries` log records what it *decided* to deliver, independent of whether the
/// underlying `send` call actually reaches `UNUserNotificationCenter`.
struct NotificationBatcherTests {
    /// A steady trickle arriving faster than the debounce must not suppress delivery forever —
    /// the hard cap forces a flush even while new items keep resetting the debounce timer.
    @Test func steadyLoadStillFlushesByTheCap() async throws {
        let debounce = Duration.milliseconds(100)
        let cap = Duration.milliseconds(300)
        let batcher = NotificationBatcher(debounce: debounce, cap: cap)
        let manager = NotificationManager()

        // Items every 0.4x debounce (40ms), for 3x cap (900ms) — long enough that, without a
        // cap, the debounce timer would keep being cancelled and restarted and nothing would
        // ever flush.
        let itemInterval: UInt64 = 40_000_000
        let totalDuration: UInt64 = 900_000_000
        let iterations = Int(totalDuration / itemInterval)

        for index in 0..<iterations {
            await batcher.enqueueSuccess(filename: "file-\(index).pdf", manager: manager)
            try await Task.sleep(nanoseconds: itemInterval)
        }

        // Let the final in-flight debounce/cap window resolve.
        try await Task.sleep(for: .milliseconds(400))

        let deliveries = await batcher.deliveries
        let successDeliveries = deliveries.filter { $0.kind == "success" }

        // Over 900ms with a 300ms cap, the cap must have forced multiple flushes — not just one
        // flush at the very end once items stopped arriving.
        #expect(successDeliveries.count >= 2)

        let totalDelivered = successDeliveries.reduce(0) { $0 + $1.filenames.count }
        #expect(totalDelivered == iterations)
    }

    /// `flushPendingBatches()` must deliver a batch that hasn't hit its debounce or cap yet —
    /// otherwise a batch open at shutdown is simply lost.
    @Test func flushPendingBatchesDeliversImmediately() async {
        let batcher = NotificationBatcher(debounce: .seconds(3), cap: .seconds(15))
        let manager = NotificationManager()

        await batcher.enqueueSuccess(filename: "pending.pdf", manager: manager)
        await batcher.enqueueDuplicate(filename: "pending-dup.pdf", manager: manager)

        // Nothing should have flushed yet — the debounce is 3s and we haven't waited.
        var deliveries = await batcher.deliveries
        #expect(deliveries.isEmpty)

        await batcher.flushAll(manager: manager)

        deliveries = await batcher.deliveries
        #expect(deliveries.contains { $0.kind == "success" && $0.filenames == ["pending.pdf"] })
        #expect(deliveries.contains { $0.kind == "duplicate" && $0.filenames == ["pending-dup.pdf"] })
    }

    @Test func flushAllIsANoOpWhenNothingIsPending() async {
        let batcher = NotificationBatcher(debounce: .seconds(3), cap: .seconds(15))
        let manager = NotificationManager()

        await batcher.flushAll(manager: manager)

        let deliveries = await batcher.deliveries
        #expect(deliveries.isEmpty)
    }

    /// The first failure in a new window must be delivered immediately (so an outage is
    /// surfaced at once); subsequent failures within the same debounce window coalesce into one
    /// summary instead of one pop-up per file.
    @Test func firstFailureImmediateSubsequentFailuresCoalesced() async throws {
        let debounce = Duration.milliseconds(80)
        let cap = Duration.milliseconds(500)
        let batcher = NotificationBatcher(debounce: debounce, cap: cap)
        let manager = NotificationManager()

        await batcher.enqueueFailure(filename: "a.pdf", error: "network error", manager: manager)

        var deliveries = await batcher.deliveries
        try #require(deliveries.count == 1)
        #expect(deliveries[0].kind == "failure-immediate")
        #expect(deliveries[0].filenames == ["a.pdf"])

        await batcher.enqueueFailure(filename: "b.pdf", error: "network error", manager: manager)
        await batcher.enqueueFailure(filename: "c.pdf", error: "network error", manager: manager)

        // Still just the one immediate delivery — b.pdf/c.pdf are debouncing.
        deliveries = await batcher.deliveries
        #expect(deliveries.count == 1)

        deliveries = await waitForDeliveries(batcher, atLeast: 2)
        try #require(deliveries.count == 2)
        #expect(deliveries[1].kind == "failure-batch")
        #expect(deliveries[1].filenames == ["b.pdf", "c.pdf"])
    }

    /// After a failure window closes, the next failure must again be delivered immediately —
    /// it's a new outage signal, not a continuation of the old batch.
    @Test func failureAfterWindowClosesIsImmediateAgain() async throws {
        let debounce = Duration.milliseconds(60)
        let batcher = NotificationBatcher(debounce: debounce, cap: .seconds(15))
        let manager = NotificationManager()

        await batcher.enqueueFailure(filename: "first.pdf", error: "err", manager: manager)
        // The debounce timer runs on the shared cooperative pool, so under load it can fire late;
        // wait until the window is observably closed instead of assuming a fixed sleep was enough.
        let deadline = ContinuousClock.now + .seconds(30 * IsolatedRuntime.perfBudgetMultiplier)
        while await batcher.failureWindowIsOpen, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await !batcher.failureWindowIsOpen)

        var deliveries = await batcher.deliveries
        try #require(deliveries.count == 1)
        #expect(deliveries[0].kind == "failure-immediate")

        await batcher.enqueueFailure(filename: "second.pdf", error: "err", manager: manager)

        deliveries = await batcher.deliveries
        try #require(deliveries.count == 2)
        #expect(deliveries[1].kind == "failure-immediate")
        #expect(deliveries[1].filenames == ["second.pdf"])
    }

    /// A failure window kept open by a steady trickle of new failures must still flush by the
    /// cap, the same guarantee as success/duplicate batches.
    @Test func failureWindowStillFlushesByTheCap() async throws {
        let debounce = Duration.milliseconds(100)
        let cap = Duration.milliseconds(250)
        let batcher = NotificationBatcher(debounce: debounce, cap: cap)
        let manager = NotificationManager()

        await batcher.enqueueFailure(filename: "first.pdf", error: "err", manager: manager)

        // Keep the window alive with arrivals faster than the debounce, well past the cap.
        for index in 0..<15 {
            try await Task.sleep(nanoseconds: 40_000_000)
            await batcher.enqueueFailure(filename: "more-\(index).pdf", error: "err", manager: manager)
        }

        let deliveries = await batcher.deliveries
        #expect(deliveries.count >= 3, "expected the immediate first failure plus at least one cap-forced batch flush")
    }

    /// Polls the batcher's delivery log until it holds `count` entries or `timeout` passes.
    private func waitForDeliveries(
        _ batcher: NotificationBatcher, atLeast count: Int, timeout: Duration = .seconds(3)
    ) async -> [(kind: String, filenames: [String])] {
        let deadline = ContinuousClock.now + timeout
        var deliveries = await batcher.deliveries
        while deliveries.count < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            deliveries = await batcher.deliveries
        }
        return deliveries
    }
}
