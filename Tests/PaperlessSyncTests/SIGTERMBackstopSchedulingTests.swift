// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import XCTest

@testable import PaperlessSyncCore

/// Pins `armGracefulTerminationDeadlineBackstop`'s scheduling: the 10s clock must not start at
/// SIGTERM arrival and stay fixed, since it could fire mid-flush during a shutdown still within
/// `AppController.shutdownAndWait`'s own timeout. The timer is extended once shutdown starts.
///
/// These tests exercise the real `arm`/`extend`/`cancel` functions with a recording double
/// standing in for `DispatchQueue`, so timing decisions are verified without real waits or
/// the real `exit(0)`.
@MainActor
final class SIGTERMBackstopSchedulingTests: XCTestCase {
    override func tearDown() async throws {
        // Defensive: `backstopTimerBox` is real, static, process-shared state. A test that arms or
        // extends it (with a spy schedule, never a real DispatchQueue timer) but doesn't itself
        // reach a `cancel()` call would otherwise leave it non-nil for whichever test runs next.
        PaperlessSyncApp.cancelGracefulTerminationDeadlineBackstop()
    }

    /// Spy conforming to `PaperlessSyncApp.GracefulTerminationBackstopTimer` — records whether/how many
    /// times it was cancelled, without touching any real `DispatchWorkItem`.
    private final class SpyBackstopTimer: PaperlessSyncApp.GracefulTerminationBackstopTimer, @unchecked Sendable {
        private(set) var cancelCallCount = 0
        func cancel() { cancelCallCount += 1 }
    }

    /// One recorded call to `RecordingSchedule.schedule` — a small struct instead of a 3-member
    /// tuple purely to stay under the project's `large_tuple` lint budget.
    private struct RecordedScheduleCall {
        let delay: TimeInterval
        let action: () -> Void
        let timer: SpyBackstopTimer
    }

    /// Records every `(delay, action)` pair a call scheduled, and hands back a fresh `SpyBackstopTimer`
    /// each time — never touches a real `DispatchQueue`, so timing assertions are immediate and
    /// deterministic (no multi-second waits), and the recorded `action` is never invoked in these
    /// tests, so the real `exit(0)` never runs.
    private final class RecordingSchedule: @unchecked Sendable {
        private(set) var calls: [RecordedScheduleCall] = []
        func schedule(_ delay: TimeInterval, _ action: @escaping () -> Void) -> any PaperlessSyncApp.GracefulTerminationBackstopTimer {
            let timer = SpyBackstopTimer()
            calls.append(RecordedScheduleCall(delay: delay, action: action, timer: timer))
            return timer
        }
    }

    /// Same idea as `RecordingSchedule`, but with lock-protected storage — used only by the
    /// concurrency stress test below, which genuinely calls `schedule` from more than one thread at
    /// once (unlike every other test in this file, which is single-threaded).
    private final class LockedRecordingSchedule: @unchecked Sendable {
        private let lock = NSLock()
        private var recordedDelays: [TimeInterval] = []
        func delays() -> [TimeInterval] { lock.withLock { recordedDelays } }
        func schedule(_ delay: TimeInterval, _ action: @escaping () -> Void) -> any PaperlessSyncApp.GracefulTerminationBackstopTimer {
            lock.withLock { recordedDelays.append(delay) }
            return SpyBackstopTimer()
        }
    }

    /// Pins that `armGracefulTerminationDeadlineBackstop()` schedules with
    /// `gracefulTerminationDeadlineSeconds` (the pre-terminate budget, clocked from SIGTERM
    /// arrival) — this alone is what bounds the "terminate() never reached" case (repeated modals
    /// that never let go), independent of anything shutdown-related.
    func testArmGracefulTerminationDeadlineBackstopSchedulesThePreTerminateBudget() {
        let recorder = RecordingSchedule()
        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: {}, schedule: recorder.schedule)

        XCTAssertEqual(recorder.calls.count, 1, "arming must schedule exactly one timer")
        // With no shutdown known to be in flight yet, arm must cover both
        // "terminate() never reached" AND "an as-yet-unknown shutdown may already be running" at
        // once -- the flat pre-terminate budget alone is no longer enough. See
        // testBackstopArmDelayDecisionTable for the full decision-table coverage of this.
        XCTAssertEqual(
            recorder.calls.first?.delay,
            PaperlessSyncApp.gracefulTerminationDeadlineSeconds + PaperlessSyncApp.shutdownAndWaitTimeoutSeconds
                + PaperlessSyncApp.backstopShutdownPhaseMarginSeconds,
            "with no shutdown known to be in flight, arm must use the combined worst-case window"
        )
    }

    /// The core fix: `extendDeadlineBackstopForShutdown()` must cancel the original (SIGTERM-arrival-
    /// clocked) timer and arm a *fresh* one sized to `shutdownAndWaitTimeoutSeconds +
    /// backstopShutdownPhaseMarginSeconds` — a full, independent window starting from *this* call,
    /// not "whatever remains" of the original budget. This is what guarantees the backstop can
    /// never fire while `shutdownAndWait` is still within its own timeout: by construction,
    /// `shutdownAndWaitTimeoutSeconds` always fits inside a window of that same size plus margin,
    /// measured from the same starting point.
    func testExtendDeadlineBackstopForShutdownCancelsTheOriginalAndArmsAFullShutdownWindow() {
        let recorder = RecordingSchedule()
        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: {}, schedule: recorder.schedule)
        let original = recorder.calls[0].timer

        PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: {}, schedule: recorder.schedule)

        XCTAssertEqual(original.cancelCallCount, 1, "the original pre-terminate timer must be cancelled when shutdown actually starts")
        XCTAssertEqual(recorder.calls.count, 2, "extending must schedule a second, fresh timer")
        XCTAssertEqual(
            recorder.calls[1].delay,
            PaperlessSyncApp.shutdownAndWaitTimeoutSeconds + PaperlessSyncApp.backstopShutdownPhaseMarginSeconds,
            "the shutdown-phase window must be shutdownAndWaitTimeoutSeconds + margin, not the "
                + "original pre-terminate budget and not shrunk by however long the defer laps took"
        )
    }

    /// Guards against a completely separate hazard: a plain manual Quit (Cmd+Q, no SIGTERM
    /// involved at all) must not spuriously gain a background force-exit timer just because
    /// `applicationShouldTerminate` calls `extendDeadlineBackstopForShutdown()` unconditionally.
    /// With nothing armed (`armGracefulTerminationDeadlineBackstop()` never called), extending must
    /// be a pure no-op.
    func testExtendDeadlineBackstopForShutdownIsANoOpWhenNothingIsArmed() {
        let recorder = RecordingSchedule()
        PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: {}, schedule: recorder.schedule)
        XCTAssertEqual(recorder.calls.count, 0, "extending with nothing armed must not schedule anything")
    }

    /// `cancelGracefulTerminationDeadlineBackstop()` — called once `shutdownAndWait` actually
    /// returns, before `NSApp.reply` — must cancel whichever timer is currently pending (the
    /// extended shutdown-phase one, in the normal case) so a clean, on-time exit never races a
    /// stale force-exit.
    func testCancelGracefulTerminationDeadlineBackstopCancelsTheCurrentTimer() {
        let recorder = RecordingSchedule()
        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: {}, schedule: recorder.schedule)
        PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: {}, schedule: recorder.schedule)
        let extended = recorder.calls[1].timer

        PaperlessSyncApp.cancelGracefulTerminationDeadlineBackstop()

        XCTAssertEqual(extended.cancelCallCount, 1, "the currently-pending (extended) timer must be cancelled")
        XCTAssertEqual(recorder.calls.count, 2, "cancelling must not schedule anything new")
    }

    /// Companion: once cancelled, a later `extendDeadlineBackstopForShutdown()` call (nothing left
    /// to extend) must again be a no-op — proves `cancelGracefulTerminationDeadlineBackstop()`
    /// actually clears the pending-timer state rather than merely cancelling the `DispatchWorkItem`
    /// while leaving a stale reference behind.
    func testExtendIsANoOpAfterCancel() {
        let recorder = RecordingSchedule()
        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: {}, schedule: recorder.schedule)
        PaperlessSyncApp.cancelGracefulTerminationDeadlineBackstop()

        PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: {}, schedule: recorder.schedule)

        XCTAssertEqual(recorder.calls.count, 1, "with the backstop already cancelled, extend must not arm a new one")
    }

    /// Pins "does fire when terminate is never reached": `armGracefulTerminationDeadlineBackstop()`
    /// wires the given `action` straight through to the scheduler — proving the scheduling
    /// mechanism itself correctly connects "budget exhausted" to "the force-exit action runs",
    /// without ever invoking the real default (which would clear the crash flag and call `exit(0)`,
    /// killing the test process). The real default's `exit(0)` is verified empirically by the
    /// standalone harness (`repeatedModals`), not here.
    func testArmedActionRunsWhenTheSchedulerInvokesIt() {
        let recorder = RecordingSchedule()
        var actionRunCount = 0
        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: { actionRunCount += 1 }, schedule: recorder.schedule)

        XCTAssertEqual(actionRunCount, 0, "the action must not run synchronously at arm time")
        recorder.calls[0].action()
        XCTAssertEqual(actionRunCount, 1, "invoking the scheduled action (simulating the deadline firing) must run it")
    }

    // MARK: - Cancel race and already-in-flight shutdown

    /// Pins that `DispatchWorkItem.cancel()` cannot stop an action that has
    /// already started running (reproduced 20/20 with a standalone harness) — so cancellation
    /// safety must not depend on it. This simulates exactly that: the original scheduled action is
    /// invoked *directly*, as if `cancel()` had failed to stop it, *after* `extend()` superseded it.
    /// `fireBackstopIfCurrent`'s generation check must still prevent it from actually firing.
    func testStaleActionFromBeforeExtendDoesNotFireEvenIfInvokedDirectly() {
        let recorder = RecordingSchedule()
        var actionRunCount = 0
        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: { actionRunCount += 1 }, schedule: recorder.schedule)
        let staleAction = recorder.calls[0].action

        PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: {}, schedule: recorder.schedule)
        staleAction()

        XCTAssertEqual(
            actionRunCount, 0,
            "an action superseded by extend() must not fire, even invoked directly, bypassing DispatchWorkItem.cancel()"
        )
    }

    /// Companion: the same guarantee after `cancel()`, not just `extend()`.
    func testStaleActionFromBeforeCancelDoesNotFireEvenIfInvokedDirectly() {
        let recorder = RecordingSchedule()
        var actionRunCount = 0
        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: { actionRunCount += 1 }, schedule: recorder.schedule)
        let staleAction = recorder.calls[0].action

        PaperlessSyncApp.cancelGracefulTerminationDeadlineBackstop()
        staleAction()

        XCTAssertEqual(
            actionRunCount, 0,
            "an action superseded by cancel() must not fire, even invoked directly, bypassing DispatchWorkItem.cancel()"
        )
    }

    /// Companion: the *current* generation's action must still fire normally after a stale one from
    /// an earlier generation was suppressed — proves the guard is generation-specific, not a global
    /// "never fire again" latch.
    func testCurrentGenerationActionStillFiresAfterAStaleOneWasSuppressed() {
        let recorder = RecordingSchedule()
        var staleActionRunCount = 0
        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: { staleActionRunCount += 1 }, schedule: recorder.schedule)
        let staleAction = recorder.calls[0].action

        var currentActionRunCount = 0
        PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: { currentActionRunCount += 1 }, schedule: recorder.schedule)
        let currentAction = recorder.calls[1].action

        staleAction()
        currentAction()

        XCTAssertEqual(staleActionRunCount, 0, "the superseded generation's action must not fire")
        XCTAssertEqual(currentActionRunCount, 1, "the current generation's action must still fire normally")
    }

    /// Pins the pure decision function: with no shutdown known to be in flight,
    /// the combined worst-case window; with one known, a deadline relative to when it *started*
    /// (never earlier than `now + margin`, so an already-very-late SIGTERM still gets a sane
    /// minimum rather than a negative/zero delay).
    func testBackstopArmDelayDecisionTable() {
        // SuspendingClock.Instant, not Date, so wall-clock steps cannot affect the delay.
        let now = SuspendingClock.now

        XCTAssertEqual(
            PaperlessSyncApp.backstopArmDelay(now: now, shutdownStartedAt: nil),
            .seconds(
                PaperlessSyncApp.gracefulTerminationDeadlineSeconds + PaperlessSyncApp.shutdownAndWaitTimeoutSeconds
                    + PaperlessSyncApp.backstopShutdownPhaseMarginSeconds
            ),
            "no shutdown known yet -> the combined worst-case window"
        )

        let recentShutdownStart = now.advanced(by: .seconds(-3))
        XCTAssertEqual(
            PaperlessSyncApp.backstopArmDelay(now: now, shutdownStartedAt: recentShutdownStart),
            .seconds(PaperlessSyncApp.shutdownAndWaitTimeoutSeconds + PaperlessSyncApp.backstopShutdownPhaseMarginSeconds - 3),
            "a shutdown known to have started 3s ago -> deadline relative to THAT start, not to now"
        )

        let veryOldShutdownStart = now.advanced(by: .seconds(-1000))
        XCTAssertEqual(
            PaperlessSyncApp.backstopArmDelay(now: now, shutdownStartedAt: veryOldShutdownStart),
            .seconds(PaperlessSyncApp.backstopShutdownPhaseMarginSeconds),
            "a shutdown so old its own timeout+margin already elapsed -> a sane minimum, never a negative/zero delay"
        )
    }

    /// `backstopArmDelay` takes no wall-clock input: its result depends only on the two
    /// `SuspendingClock.Instant` values passed in. Calling it twice with the same instants, with real
    /// time elapsing between the calls, must yield identical results.
    func testBackstopArmDelayIsUnaffectedByWallClockBetweenCalls() {
        let now = SuspendingClock.now
        let shutdownStartedAt = now.advanced(by: .seconds(-4))

        let firstResult = PaperlessSyncApp.backstopArmDelay(now: now, shutdownStartedAt: shutdownStartedAt)
        Thread.sleep(forTimeInterval: 0.05) // real (wall-clock) time elapses here
        let secondResult = PaperlessSyncApp.backstopArmDelay(now: now, shutdownStartedAt: shutdownStartedAt)

        XCTAssertEqual(
            firstResult, secondResult,
            "the same SuspendingClock.Instant inputs must always produce the same delay, "
                + "regardless of when the function is called or what the wall clock does in between"
        )
    }

    /// Pins the shutdown-relative deadline end-to-end through the real `arm`/`extend` functions (the actual seams
    /// `handleSIGTERM` and `AppDelegate.applicationShouldTerminate` call): a SIGTERM arriving after
    /// a shutdown has already legitimately started (a manual Quit that began before the SIGTERM,
    /// recorded via `extend`'s unconditional `shutdownStartedAtBox` write) must get a deadline
    /// relative to when that shutdown actually began — not a flat window from its own late arrival.
    func testArmAfterShutdownAlreadyStartedUsesAShutdownRelativeDeadline() {
        let recorder = RecordingSchedule()
        let shutdownStart = SuspendingClock.now.advanced(by: .seconds(-2))

        // Simulates AppDelegate.applicationShouldTerminate having already run for a manual Quit,
        // with nothing armed yet (no SIGTERM has occurred) -- a no-op for scheduling, but it must
        // still record that a shutdown is in flight.
        PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: {}, schedule: recorder.schedule, now: shutdownStart)
        XCTAssertEqual(recorder.calls.count, 0, "precondition: nothing was armed, so extend() must not have scheduled anything")

        // The SIGTERM arrives 2s after that shutdown started.
        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(
            action: {}, schedule: recorder.schedule, now: shutdownStart.advanced(by: .seconds(2))
        )

        guard let armedDelay = recorder.calls.first?.delay else {
            XCTFail("arm() must have scheduled a timer")
            return
        }
        XCTAssertEqual(
            armedDelay,
            PaperlessSyncApp.shutdownAndWaitTimeoutSeconds + PaperlessSyncApp.backstopShutdownPhaseMarginSeconds - 2,
            accuracy: 0.001,
            "must be relative to when shutdown actually started (2s ago), not a flat window from SIGTERM's own late arrival"
        )
    }

    /// Every delay either `arm` or `extend` schedules while racing many times stays at or above
    /// `shutdownAndWaitTimeoutSeconds + backstopShutdownPhaseMarginSeconds`. This is a floor
    /// invariant only; `testArmAlwaysUsesTheMostRecentlyRecordedShutdownStart` targets the
    /// cross-lock read the single-lock design closes.
    func testConcurrentArmExtendCallsEachIndividuallyProduceAFlooredDelay() {
        let minimumRequired = PaperlessSyncApp.shutdownAndWaitTimeoutSeconds + PaperlessSyncApp.backstopShutdownPhaseMarginSeconds

        for _ in 0..<50 {
            let recorder = LockedRecordingSchedule()
            let shutdownStart = SuspendingClock.now
            let group = DispatchGroup()

            group.enter()
            DispatchQueue.global().async {
                PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: {}, schedule: recorder.schedule, now: shutdownStart)
                group.leave()
            }
            group.enter()
            DispatchQueue.global().async {
                PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: {}, schedule: recorder.schedule, now: shutdownStart)
                group.leave()
            }
            group.wait()

            for delay in recorder.delays() {
                XCTAssertGreaterThanOrEqual(
                    delay, minimumRequired - 0.01,
                    "every scheduled delay must be at least shutdownAndWaitTimeoutSeconds + margin, "
                        + "regardless of arm/extend ordering -- a torn read would under-bound this"
                )
            }
            PaperlessSyncApp.cancelGracefulTerminationDeadlineBackstop()
        }
    }

    /// **Targets the cross-lock read failure mode**, deterministically (single-threaded, via the
    /// `now:` seam) rather than by racing threads. Before the fix, `backstopState` and the shutdown-
    /// start instant lived under two SEPARATE locks: `arm`'s read of the shutdown-start and its own
    /// generation bump were two different critical sections, so a concurrent `extend` could run
    /// (fully, correctly) in the gap between them. Reconstructed and forced with semaphores against
    /// that old two-lock model in a scratch harness (`sigterm-repro/v10/old_two_lock_race.swift`,
    /// not committed): with a prior `arm` already in flight and a 1000s-stale shutdown-start value
    /// still sitting in the (separate) box at the moment a racing `arm`'s read ran, its delay floored
    /// to just `backstopShutdownPhaseMarginSeconds` (2s) — and because its own (separate) generation
    /// bump ran *after* a concurrent `extend`'s full, correct bump-and-schedule (delay 12s), arm's
    /// stale, under-bounded timer silently became the one actually armed. Confirmed 3/3.
    ///
    /// A genuine race requires real concurrent interleaving to force that exact ordering, which
    /// (by design) the fix makes impossible to reproduce against the *current* code — there is no
    /// longer a gap between the read and the bump for anything to land in. What a deterministic,
    /// single-threaded test on the fixed code CAN still prove is the invariant that removes the
    /// stale-read opportunity in the first place: after `extend` records a shutdown-start instant,
    /// `arm` can only ever see that value (the single, most recently recorded one) — never one
    /// cached from an earlier call, the way the old, separately-locked box could return under a race.
    func testArmAlwaysUsesTheMostRecentlyRecordedShutdownStart() {
        let recorder = RecordingSchedule()
        // Matches the scratch harness's staleness (1000s) so the "if this were stale" delay this
        // test's failure message describes lines up exactly with what was empirically observed.
        let staleShutdownStart = SuspendingClock.now.advanced(by: .seconds(-1000))
        let freshShutdownStart = SuspendingClock.now

        // Simulates an earlier extend() call (nothing armed yet, so purely a bookkeeping write)
        // whose recorded instant is immediately superseded by a second, fresh one -- exactly the
        // "old, stale value" vs. "new, correct value" the race in the scratch harness pit against
        // each other, but committed here as two sequential, deterministic calls.
        PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: {}, schedule: recorder.schedule, now: staleShutdownStart)
        PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: {}, schedule: recorder.schedule, now: freshShutdownStart)
        XCTAssertEqual(recorder.calls.count, 0, "precondition: nothing armed yet, neither extend() call should have scheduled anything")

        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: {}, schedule: recorder.schedule, now: freshShutdownStart)

        guard let armedDelay = recorder.calls.first?.delay else {
            XCTFail("arm() must have scheduled a timer")
            return
        }
        let expected = PaperlessSyncApp.shutdownAndWaitTimeoutSeconds + PaperlessSyncApp.backstopShutdownPhaseMarginSeconds
        XCTAssertEqual(
            armedDelay, expected, accuracy: 0.001,
            "arm() must use the freshest recorded shutdown start -- if it read the earlier, "
                + "1000s-stale one instead (the exact failure mode reproduced against the old "
                + "two-lock model), this would floor to just backstopShutdownPhaseMarginSeconds"
        )
    }

    // MARK: - Nil-provider branch

    /// Pins that `AppDelegate.applicationShouldTerminate`'s nil-`controllerProvider`
    /// `.terminateNow` branch must cancel any backstop that happened to be armed. Proven
    /// behaviorally (the real `cancelGracefulTerminationDeadlineBackstop()` has no test seam of its
    /// own to inspect state directly): if cancel ran, the backstop is no longer armed, so a later
    /// `extend()` call must be a no-op (nothing new scheduled).
    @MainActor
    func testNilControllerProviderBranchCancelsAnArmedBackstop() {
        let recorder = RecordingSchedule()
        PaperlessSyncApp.armGracefulTerminationDeadlineBackstop(action: {}, schedule: recorder.schedule)
        XCTAssertEqual(recorder.calls.count, 1, "precondition: a backstop is armed")

        let previousProvider = AppDelegate.controllerProvider
        AppDelegate.controllerProvider = nil
        defer { AppDelegate.controllerProvider = previousProvider }

        let delegate = AppDelegate()
        let app = NSApplication.shared
        let reply = delegate.applicationShouldTerminate(app)

        XCTAssertEqual(reply, .terminateNow, "with no controllerProvider, applicationShouldTerminate must reply terminateNow")

        PaperlessSyncApp.extendDeadlineBackstopForShutdown(action: {}, schedule: recorder.schedule)
        XCTAssertEqual(
            recorder.calls.count, 1,
            "the nil-provider branch must have cancelled the armed backstop, so this later extend() has nothing to extend"
        )
    }
}
