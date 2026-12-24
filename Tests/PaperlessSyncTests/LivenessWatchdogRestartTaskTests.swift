// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import os
@testable import PaperlessSyncCore
import XCTest

/// Adversarial verification pass over commits 285572b / 6ffaeae / a2503a0 (the liveness
/// watchdog), and a regression test for the defect that pass found.
///
/// `LivenessWatchdogTests` drives `checkOnce()` with a fully mocked `attemptRestart` closure —
/// one that returns immediately — so it never exercises what the closure actually does in
/// production. `AppController+Pause.swift.makeLivenessWatchdog()` originally wired it as a bare
/// `await self.syncEngine.start()`, with no `Task { }` around it. `SyncEngine.start()` does not
/// return while the engine keeps cycling — it is the same infinite loop
/// `AppControllerRuntimeCoordinator.startBackgroundTasks()` normally launches into its own
/// detached `Task`. Calling it directly from inside `checkOnce()`, on the watchdog's own actor,
/// meant `checkOnce()` itself never returned once a restart actually succeeded: the watchdog's
/// `while !Task.isCancelled { await self.checkOnce(); ... }` tick loop (`LivenessWatchdog.start()`)
/// has no `Task` boundary around `checkOnce()` either, so the entire tick loop was permanently
/// absorbed by the restarted `SyncEngine.start()` call. In practice that meant: after the very
/// first successful automatic restart, the watchdog could never notice the engine recovering (the
/// "Sync Stalled" pause reason would never clear on its own) and could never fire again on any
/// later, unrelated stall for the rest of the process's life.
///
/// Fixed in `AppController+Pause.swift` by spawning a detached `Task` for the restart, exactly
/// like the coordinator's own path, so `attemptRestart()` returns immediately and the watchdog's
/// own loop stays free to keep ticking.
final class LivenessWatchdogRestartTaskTests: XCTestCase {

    private func makeIdleEngine() -> SyncEngine {
        SyncEngine(
            client: MockUploadClient(),
            syncRepo: MockQueueRepository(),
            cacheRepo: MockQueueRepository(),
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig()),
            progressReporter: MockProgressReporter()
        )
    }

    /// Pins the buggy shape directly: an `attemptRestart` that awaits `SyncEngine.start()` with no
    /// `Task { }` wrapper (the pre-fix production wiring) must not be reintroduced, because it
    /// permanently stalls the watchdog's own tick loop the first time it succeeds. This documents
    /// *why* `makeLivenessWatchdog()` wraps the restart in `Task { }` — if that wrapper is ever
    /// removed, this is the failure it reintroduces.
    func testAttemptRestartWithoutATaskWrapperPermanentlyBlocksTheWatchdogActor() async {
        let engine = makeIdleEngine()
        let recorder = CallRecorder()

        let watchdog = LivenessWatchdog(
            staleThreshold: 0.2,
            tickInterval: 0.1,
            lastCycleStart: { await engine.lastCycleStartedAt },
            isSupposedToRun: { true },
            setStalled: { value in await recorder.recordStalled(value) },
            // Deliberately the BUGGY shape (bare await, no Task wrapper) to prove what it breaks.
            attemptRestart: {
                await recorder.recordRestartAttempt()
                await engine.start()
            }
        )

        await watchdog.start()

        // Give the watchdog time to fire at least once and for the restarted engine to actually
        // begin cycling (proving the restart itself worked, and the engine is genuinely healthy).
        try? await Task.sleep(for: .milliseconds(800))

        let restartsAfterFirstFire = await recorder.restartAttempts
        XCTAssertEqual(restartsAfterFirstFire, 1, "watchdog should have fired exactly once so far")

        let isRunning = await engine.isRunning
        XCTAssertTrue(isRunning, "the restart must have actually started the engine")

        // Let real time pass well beyond several more tick intervals AND several more stale
        // thresholds, while the now-healthy engine keeps cycling (MockQueueRepository has nothing
        // to claim, so cycles are cheap and frequent).
        try? await Task.sleep(for: .milliseconds(1500))

        let restartsAfterMoreTime = await recorder.restartAttempts
        let transitionsAfterMoreTime = await recorder.stalledTransitions

        // The unwrapped closure leaves the watchdog's tick loop permanently parked inside
        // SyncEngine.start(), so it never ticks again: it can neither clear the stall it just
        // raised nor fire again later. This assertion documents that broken behavior.
        XCTAssertEqual(
            transitionsAfterMoreTime, [true],
            "documents the bug: with an unwrapped attemptRestart, the watchdog never ticks again " +
                "after its first successful restart, so it can never observe the engine recovering"
        )
        XCTAssertEqual(restartsAfterMoreTime, 1)

        await engine.stop()
        await watchdog.stop()
    }

    /// The fixed shape: `attemptRestart` spawns a detached `Task` for `SyncEngine.start()`,
    /// mirroring `AppController+Pause.swift.makeLivenessWatchdog()` exactly. This is the actual
    /// regression test — the watchdog must keep ticking after a successful restart, notice the
    /// engine recover, clear the stall, and remain able to fire again on a later, unrelated stall.
    func testAttemptRestartWrappedInATaskLetsTheWatchdogKeepTickingAndClearOnRecovery() async {
        let engine = makeIdleEngine()
        let recorder = CallRecorder()

        // `SyncEngine.start()`'s own loop waits 2.0-3.0s (jitter) between an idle cycle finishing
        // and the next one starting (`waitForNextCycleSignal` in `SyncEngine.start()`), and this
        // test drives a REAL engine rather than a fake clock, so the threshold must clear that
        // natural gap comfortably or the watchdog would (correctly, per its own design) treat an
        // ordinary idle gap as a stall and keep re-firing.
        let watchdog = LivenessWatchdog(
            staleThreshold: 3.5,
            tickInterval: 0.25,
            lastCycleStart: { await engine.lastCycleStartedAt },
            isSupposedToRun: { true },
            setStalled: { value in await recorder.recordStalled(value) },
            // The FIXED shape: matches AppController+Pause.swift.makeLivenessWatchdog().
            attemptRestart: {
                await recorder.recordRestartAttempt()
                Task { await engine.start() }
            }
        )

        await watchdog.start()
        try? await Task.sleep(for: .milliseconds(4200))

        var restarts = await recorder.restartAttempts
        let isRunning = await engine.isRunning
        XCTAssertEqual(restarts, 1)
        XCTAssertTrue(isRunning, "the restart must have actually started the engine")

        // Give the watchdog several more ticks to notice the now-healthy engine (its restarted
        // loop begins a cycle almost immediately) and clear the stall on its own.
        try? await Task.sleep(for: .milliseconds(1300))

        var transitions = await recorder.stalledTransitions
        restarts = await recorder.restartAttempts
        XCTAssertEqual(
            transitions, [true, false],
            "the watchdog must notice the engine recovered and clear the stall once its own tick " +
                "loop is free to keep running"
        )
        XCTAssertEqual(restarts, 1, "no second restart while the engine is healthy")

        // And the watchdog must still be alive enough to fire again on a second, later, genuine
        // stall — the ultimate proof its tick loop was never permanently absorbed. Stop the
        // watchdog as soon as that second fire is observed: its second automatic restart also
        // succeeds (this engine has nothing wrong with it beyond the explicit `stop()` below), so
        // left running the watchdog would keep ticking, notice that second recovery too, and
        // append a further `false` — this assertion only needs to prove the SECOND `true` fired.
        await engine.stop()
        try? await Task.sleep(for: .milliseconds(4200))
        await watchdog.stop()

        transitions = await recorder.stalledTransitions
        restarts = await recorder.restartAttempts
        XCTAssertEqual(
            transitions.prefix(3).map { $0 }, [true, false, true],
            "the watchdog must be able to fire again later — proof its tick loop was never " +
                "permanently absorbed by the earlier restart"
        )
        XCTAssertEqual(restarts, 2)
        await engine.stop()
    }

    /// The shutdown-safety half of the same defect: `AppControllerRuntimeCoordinator.performShutdown()`
    /// awaits `livenessWatchdog.stop()` directly, with no timeout, before proceeding to cancel the
    /// sync task and close the database. Even with the unwrapped (buggy) closure, `stop()` must
    /// still make forward progress in bounded time via actor reentrancy — this pins that down so a
    /// future change cannot silently turn a "watchdog stops working" bug into a "quit hangs
    /// forever" bug too.
    func testStopMakesForwardProgressEvenWithAnUnwrappedAttemptRestart() async {
        let engine = makeIdleEngine()
        let recorder = CallRecorder()

        let watchdog = LivenessWatchdog(
            staleThreshold: 0.2,
            tickInterval: 0.1,
            lastCycleStart: { await engine.lastCycleStartedAt },
            isSupposedToRun: { true },
            setStalled: { value in await recorder.recordStalled(value) },
            attemptRestart: {
                await recorder.recordRestartAttempt()
                await engine.start()
            }
        )

        await watchdog.start()
        try? await Task.sleep(for: .milliseconds(500))
        let restarts = await recorder.restartAttempts
        XCTAssertEqual(restarts, 1, "sanity: watchdog must have fired before this test's real assertion")

        let stopCompleted = MutableFlag()
        let stopTask = Task {
            await watchdog.stop()
            await stopCompleted.set(true)
        }

        // Give `stop()` a generous window. `AppControllerRuntimeCoordinator.performShutdown()`
        // has no timeout of its own, so a hang here is a hang on app quit.
        try? await Task.sleep(for: .seconds(3))
        let completed = await stopCompleted.value
        stopTask.cancel()

        XCTAssertTrue(
            completed,
            "LivenessWatchdog.stop() must return in bounded time even after attemptRestart() has " +
                "run — app shutdown (AppControllerRuntimeCoordinator.performShutdown) awaits this " +
                "directly with no timeout of its own"
        )

        await engine.stop()
    }

    // MARK: - Question 1: a legitimately long batch must not look identical to a real stall

    /// `AppController.livenessStaleThreshold` used to be a flat 300s, independent of anything
    /// else in the app — but `SyncEngine.processingLeaseTimeout` (3900s) is this codebase's own
    /// already-accepted ceiling for how long a single claimed item may legitimately take
    /// (comfortably above `PaperlessTransport`'s 3600s `URLSession` resource timeout). A watchdog
    /// threshold below that flagged, as a stall, exactly the upload duration the rest of the app
    /// already treats as normal. This pins the derived relationship so it cannot silently regress
    /// back to an independent, smaller constant.
    @MainActor
    func testLivenessStaleThresholdIsNeverBelowTheAppsOwnProcessingLeaseTimeout() {
        let threshold = AppController.livenessStaleThreshold
        XCTAssertGreaterThanOrEqual(
            threshold, SyncEngine.processingLeaseTimeout,
            "the watchdog must not flag a stall for upload durations the rest of the app (the " +
                "processing-lease timeout, itself derived from PaperlessTransport's own resource " +
                "timeout) already treats as legitimate"
        )
    }

    /// `SyncEngine+Cycle.swift.runUploads` restamps `lastCycleStartedAt` via `markCycleActivity()`
    /// on every item completion, not just once at batch start — the fix for a MULTI-item batch
    /// whose total duration exceeds the threshold even though it keeps making progress. This is
    /// the unit-level pin for that restamping; the derived threshold above additionally covers the
    /// single-huge-file case, where no intermediate completion signal exists at all.
    func testMarkCycleActivityAdvancesLastCycleStartedAt() async throws {
        let engine = makeIdleEngine()
        await engine.markCycleActivity()
        let firstValue = await engine.lastCycleStartedAt
        let first = try XCTUnwrap(firstValue)

        try? await Task.sleep(for: .milliseconds(50))
        await engine.markCycleActivity()
        let secondValue = await engine.lastCycleStartedAt
        let second = try XCTUnwrap(secondValue)

        XCTAssertGreaterThan(
            second, first,
            "each call must restamp forward, the same way a finishing upload item does mid-batch"
        )
    }

    // MARK: - Support

    private actor CallRecorder {
        private(set) var stalledTransitions: [Bool] = []
        private(set) var restartAttempts = 0

        func recordStalled(_ value: Bool) { stalledTransitions.append(value) }
        func recordRestartAttempt() { restartAttempts += 1 }
    }

    private actor MutableFlag {
        private(set) var value = false
        func set(_ newValue: Bool) { value = newValue }
    }
}

/// Verifies commit 285572b's `.monitoringUnavailable` pause reason (Question 5 of this
/// verification pass): does `streamCreationFailed` clear when the monitor stops, or does it stick
/// until relaunch?
///
/// `FileMonitor.startMonitoring()` calls `stopMonitoring()` first, then returns early — before
/// ever reaching `setupEventStream()`, which is the only place that used to reset
/// `streamCreationFailed` — whenever `watchPaths` is empty or every configured path fails
/// validation (missing, unreadable). Before the fix in `FileMonitor.stopMonitoring()`, a flag set
/// `true` by a genuine FSEventStreamCreate failure stayed `true` forever once the user removed the
/// offending folder or cleared every watch folder: `AppPauseStateEvaluator` kept reporting
/// `.monitoringUnavailable` ("Monitor Error") with no stream creation even being attempted since,
/// and no other test in this suite (`SilentStallTests.testFileMonitorStreamCreationFailureSurfacesAsPauseReason`)
/// ever drove it through a stop to notice.
@MainActor
final class MonitoringUnavailableRecoveryTests: XCTestCase {
    /// `SyncSettings.watchPaths` defaults to empty, which is exactly the "no watch folders
    /// configured" state both tests below need.
    private func makeMonitor() -> FileMonitor {
        let db = DatabaseManager(path: ":memory:")
        try? db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let permissionManager = PermissionManager()
        let syncSettings = SyncSettings(permissionManager: permissionManager)
        return FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: syncSettings,
            syncRepo: syncRepo,
            permissionManager: permissionManager,
            fileScanner: FileScanner()
        ))
    }

    /// `stopMonitoring()` itself must clear a previously-set `streamCreationFailed` — there is no
    /// stream at all once it returns, so "stream creation failed" cannot still describe the
    /// current state.
    func testStopMonitoringClearsAPreviouslySetStreamCreationFailure() {
        let monitor = makeMonitor()
        monitor.streamCreationFailed = true

        monitor.stopMonitoring()

        XCTAssertFalse(
            monitor.streamCreationFailed,
            "stopMonitoring() must clear a stale stream-creation failure, not leave the status menu " +
                "stuck reading Monitor Error with no stream creation even being attempted anymore"
        )
    }

    /// The specific stuck path this verification pass found: a real failure sets the flag, the
    /// user then removes every watch folder (a legitimate, unrelated action), and
    /// `startMonitoring()` returns early on the empty-paths guard without ever reaching
    /// `setupEventStream()`. The flag must still clear.
    func testRemovingAllWatchFoldersAfterAFailureClearsMonitoringUnavailable() {
        let monitor = makeMonitor()
        monitor.streamCreationFailed = true

        // No watch folders configured: startMonitoring() must hit its early-return guard.
        monitor.startMonitoring()

        XCTAssertFalse(
            monitor.streamCreationFailed,
            "removing every watch folder must clear a stale Monitor Error, not leave it stuck " +
                "until the app is relaunched"
        )
    }
}
