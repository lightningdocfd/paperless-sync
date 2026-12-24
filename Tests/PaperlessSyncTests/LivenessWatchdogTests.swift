// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import os
import Testing

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Unit tests for `LivenessWatchdog`, the general answer to "silent stalls": a sync
/// loop that is technically alive but has stopped starting cycles, with nothing surfacing that
/// fact. These drive `checkOnce()` directly with an injected clock rather than waiting on the
/// real 30s tick interval or a real multi-minute stale threshold.
struct LivenessWatchdogTests {

    /// A `Date` box the test can move forward on demand, read synchronously (matching
    /// `LivenessWatchdog`'s `now: @Sendable () -> Date` closure type) from whatever thread calls
    /// it. Mirrors the `OSAllocatedUnfairLock`-guarded-state idiom already used elsewhere in this
    /// codebase (e.g. `AppController.awaitWithTimeout`) rather than reaching for `@unchecked
    /// Sendable`.
    private final class FakeClock: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<Date>(initialState: Date(timeIntervalSince1970: 1_000_000))

        var now: Date { lock.withLock { $0 } }

        func advance(by seconds: TimeInterval) {
            lock.withLock { $0 = $0.addingTimeInterval(seconds) }
        }
    }

    /// A lock-guarded value a test can mutate from its own body and read back from inside a
    /// `@Sendable` closure — plain `var` captures are rejected by strict concurrency once a
    /// closure crosses into `checkOnce()`'s actor-isolated context.
    private final class MutableBox<Value: Sendable>: @unchecked Sendable {
        private let lock: OSAllocatedUnfairLock<Value>
        init(_ initial: Value) { lock = OSAllocatedUnfairLock(initialState: initial) }
        var value: Value {
            get { lock.withLock { $0 } }
            set { lock.withLock { $0 = newValue } }
        }
    }

    /// Records every call a watchdog makes to `setStalled`/`attemptRestart`, so assertions can
    /// check both which calls happened and their order/count.
    private actor CallRecorder {
        private(set) var stalledTransitions: [Bool] = []
        private(set) var restartAttempts = 0

        func recordStalled(_ value: Bool) { stalledTransitions.append(value) }
        func recordRestartAttempt() { restartAttempts += 1 }
    }

    private func makeBreadcrumbCapture() -> (url: URL, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("liveness-watchdog-breadcrumbs-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("paperlesssync_crash_trace.log")
        Logger.configureBreadcrumbRecorderForTesting(url: url)
        return (url, directory)
    }

    private func teardownBreadcrumbCapture(_ capture: (url: URL, directory: URL)) {
        Logger.configureBreadcrumbRecorderForTesting(url: Logger.breadcrumbLogURL())
        try? FileManager.default.removeItem(at: capture.directory)
    }

    // MARK: - Fires past the threshold, logs, attempts one restart

    @Test func firesOnceAfterThresholdLogsAndAttemptsRestart() async {
        let capture = makeBreadcrumbCapture()
        defer { teardownBreadcrumbCapture(capture) }

        let clock = FakeClock()
        let recorder = CallRecorder()
        let watchdog = LivenessWatchdog(
            staleThreshold: 100,
            now: { clock.now },
            lastCycleStart: { nil },
            isSupposedToRun: { true },
            setStalled: { value in await recorder.recordStalled(value) },
            attemptRestart: { await recorder.recordRestartAttempt() }
        )

        // Not yet stale: less than the threshold has elapsed since the watchdog was created.
        clock.advance(by: 50)
        await watchdog.checkOnce()
        var stalled = await recorder.stalledTransitions
        #expect(stalled.isEmpty, "must not fire before the threshold elapses")

        // Now past the threshold.
        clock.advance(by: 60)
        await watchdog.checkOnce()
        stalled = await recorder.stalledTransitions
        let restarts = await recorder.restartAttempts
        #expect(stalled == [true])
        #expect(restarts == 1)

        Logger.flushBreadcrumbsForTesting()
        let log = (try? String(contentsOf: capture.url, encoding: .utf8)) ?? ""
        #expect(log.contains("ERROR"), "a stall must log at .error:\n\(log)")
        #expect(log.contains("Liveness watchdog"))

        // Repeated checks while still stalled must not spam another restart attempt.
        clock.advance(by: 10)
        await watchdog.checkOnce()
        await watchdog.checkOnce()
        let restartsAfter = await recorder.restartAttempts
        let stalledAfter = await recorder.stalledTransitions
        #expect(restartsAfter == 1, "must attempt only one automatic restart per stall, not one per tick")
        #expect(stalledAfter == [true], "must not re-announce the same stall on every tick")
    }

    // MARK: - Never fires while explained (paused/safe mode/DB closed)

    @Test func neverFiresWhileNotSupposedToRun() async {
        let clock = FakeClock()
        let recorder = CallRecorder()
        let watchdog = LivenessWatchdog(
            staleThreshold: 10,
            now: { clock.now },
            lastCycleStart: { nil },
            isSupposedToRun: { false },
            setStalled: { value in await recorder.recordStalled(value) },
            attemptRestart: { await recorder.recordRestartAttempt() }
        )

        clock.advance(by: 10_000)
        await watchdog.checkOnce()
        await watchdog.checkOnce()

        let stalled = await recorder.stalledTransitions
        let restarts = await recorder.restartAttempts
        #expect(stalled.isEmpty, "a legitimately paused/safe-mode/closed-DB engine must never be flagged as stalled")
        #expect(restarts == 0)
    }

    // MARK: - Recovers cleanly once cycling resumes

    @Test func clearsStallOnceCyclingResumes() async {
        let clock = FakeClock()
        let recorder = CallRecorder()
        let lastCycle = MutableBox<Date?>(nil)

        let watchdog = LivenessWatchdog(
            staleThreshold: 50,
            now: { clock.now },
            lastCycleStart: { lastCycle.value },
            isSupposedToRun: { true },
            setStalled: { value in await recorder.recordStalled(value) },
            attemptRestart: { await recorder.recordRestartAttempt() }
        )

        clock.advance(by: 60)
        await watchdog.checkOnce()
        var stalled = await recorder.stalledTransitions
        #expect(stalled == [true])

        // A cycle actually starts again (e.g. the watchdog's own automatic restart worked).
        lastCycle.value = clock.now
        await watchdog.checkOnce()
        stalled = await recorder.stalledTransitions
        #expect(stalled == [true, false], "recovery must clear the stall, not leave it stuck")

        // And it must be able to fire again on a second, later stall.
        clock.advance(by: 60)
        await watchdog.checkOnce()
        stalled = await recorder.stalledTransitions
        let restarts = await recorder.restartAttempts
        #expect(stalled == [true, false, true])
        #expect(restarts == 2)
    }

    /// A stall that clears because `isSupposedToRun` turned false (e.g. the user paused manually
    /// while the loop was stuck) must also clear the flag, not just a stall that clears because
    /// cycling resumed.
    @Test func clearsStallWhenNoLongerSupposedToRun() async {
        let clock = FakeClock()
        let recorder = CallRecorder()
        let supposedToRun = MutableBox(true)

        let watchdog = LivenessWatchdog(
            staleThreshold: 50,
            now: { clock.now },
            lastCycleStart: { nil },
            isSupposedToRun: { supposedToRun.value },
            setStalled: { value in await recorder.recordStalled(value) },
            attemptRestart: { await recorder.recordRestartAttempt() }
        )

        clock.advance(by: 60)
        await watchdog.checkOnce()
        var stalled = await recorder.stalledTransitions
        #expect(stalled == [true])

        supposedToRun.value = false
        await watchdog.checkOnce()
        stalled = await recorder.stalledTransitions
        #expect(stalled == [true, false])
    }

    // MARK: - start()/stop() drive checkOnce() on their own without real multi-minute waits

    @Test func startLoopFiresUsingATinyTickInterval() async {
        let clock = FakeClock()
        let recorder = CallRecorder()
        // `now` advances itself on every read past the first, standing in for enough wall-clock
        // time passing between ticks without the test actually waiting minutes.
        let watchdog = LivenessWatchdog(
            staleThreshold: 1,
            tickInterval: 0.05,
            now: {
                clock.advance(by: 1)
                return clock.now
            },
            lastCycleStart: { nil },
            isSupposedToRun: { true },
            setStalled: { value in await recorder.recordStalled(value) },
            attemptRestart: { await recorder.recordRestartAttempt() }
        )

        await watchdog.start()
        try? await Task.sleep(for: .milliseconds(200))
        await watchdog.stop()

        let stalled = await recorder.stalledTransitions
        #expect(stalled.first == true, "the loop itself must reach checkOnce() without a test manually calling it")
    }
}
