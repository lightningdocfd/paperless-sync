// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import os
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Pins the fix for a clean `SIGTERM` (from `pkill`, `launchctl stop`, or a logout-triggered kill)
/// being misreported as a crash on the next launch. `SIGTERM`'s default disposition terminates the
/// process immediately, skipping `applicationShouldTerminate` and the
/// `NSApplication.willTerminateNotification` sink in `PaperlessSyncApp.setupTerminationObserver()`
/// that clears `crashRunningKey` — so the next launch's `checkCrashStatus()` finds it still `true`
/// and shows "Paperless Sync Quit Unexpectedly" for what was actually a clean kill.
///
/// `PaperlessSyncApp.installSIGTERMHandler()` ignores the default disposition and routes the signal
/// through `NSApp.terminate(nil)` instead, the same graceful path Cmd+Q already uses — so the
/// existing shutdown and crash-flag-clearing logic runs unchanged. Actually delivering a real
/// `SIGTERM` to the xctest process would kill the test run itself, so this exercises the testable
/// seams directly: `PaperlessSyncApp.handleSIGTERM(alreadyScheduled:scheduleOnMainRunLoop:terminate:)`
/// and `PaperlessSyncApp.performGracefulTermination(terminate:)`, the exact functions the live
/// `DispatchSourceSignal` event handler invokes, with substitutes in place of the real
/// `NSApp.terminate(nil)`.
///
/// Every test below except the two that specifically pin the dedupe gate passes
/// `alreadyScheduled: { false }` explicitly. `handleSIGTERM`'s *default* `alreadyScheduled` is
/// backed by a process-lifetime `Mutex` (`PaperlessSyncApp.sigtermScheduleGate`) that,
/// by design, never resets once it flips — calling the real default from more than one test would
/// permanently "use up" the one real SIGTERM the production gate ever allows, and every later test
/// in this process would then see spurious dedupe skips.
@MainActor
final class SignalHandlingTests: XCTestCase {
    /// Minimal stand-in for a real `NSApplicationDelegate` — F2's fix defers `terminate()` while
    /// `NSApp.delegate == nil`, so every test that expects `terminate()` to actually run needs a
    /// non-nil delegate assigned, mirroring `@NSApplicationDelegateAdaptor` having finished wiring
    /// up `NSApp.delegate` in production. The dedicated F2 tests below explicitly set
    /// `NSApp.delegate = nil` to exercise the deferred branch instead.
    private final class StubDelegate: NSObject, NSApplicationDelegate {}

    // Strong on purpose: this restores the app's original delegate in tearDown, and
    // `NSApplication.delegate` is itself weak.
    // swiftlint:disable:next weak_delegate
    private var previousDelegate: NSApplicationDelegate?
    // Strong on purpose: `NSApplication.delegate` is `weak`, so this keeps the stub alive for the
    // duration of the test; without it the assignment below deallocates immediately and
    // `NSApp.delegate` stays nil regardless.
    // swiftlint:disable:next weak_delegate
    private var stubDelegate: StubDelegate?

    override func setUp() async throws {
        // `performGracefulTermination` reads `NSApp.modalWindow`, and `NSApp` (the
        // implicitly-unwrapped global) is nil until `NSApplication.shared` has been accessed at
        // least once; a bare XCTest executable never does that on its own.
        let app = NSApplication.shared
        previousDelegate = app.delegate
        let stub = StubDelegate()
        stubDelegate = stub
        app.delegate = stub
        // A bare xctest process never runs PaperlessSyncApp.init(), so the NSMenu tracking observer
        // (normally installed from there) is never registered on its own — install it explicitly
        // so the F1 tests below exercise the real observer, not just static state in isolation.
        // Idempotent, so safe to call from every test's setUp.
        PaperlessSyncApp.installMenuTrackingObserverIfNeeded()
    }

    override func tearDown() async throws {
        // Defensive: clears currentTrackingMenu regardless of which test ran, so a test that
        // failed before reaching its own didEndTracking post can't leave menu-tracking state
        // dangling for the next test.
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
        NSApplication.shared.delegate = previousDelegate
        stubDelegate = nil
        // Defensive: the independent backstop's pending-timer state (`backstopTimerBox`) is real,
        // static, process-shared state — several tests below arm/extend it (with a spy schedule,
        // never a real DispatchQueue timer) and a test that doesn't itself reach a `cancel()` call
        // would otherwise leave it non-nil for whichever test runs next, most concretely breaking
        // the "extending with nothing armed is a no-op" assertion.
        PaperlessSyncApp.cancelGracefulTerminationDeadlineBackstop()
    }

    /// Spins the main run loop for up to `seconds`, so any `CFRunLoopPerformBlock(...,
    /// .defaultMode)` a test scheduled (via `performGracefulTermination`'s reschedule path) gets a
    /// chance to run and complete *within this test*, rather than surviving to fire during a later
    /// test's run-loop turn and mutate shared process-lifetime static state unpredictably.
    private func drainMainRunLoop(for seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    func testHandleSIGTERMInvokesGracefulTermination() {
        // The default `scheduleOnMainRunLoop` defers to a later run-loop turn (see
        // `testHandleSIGTERMDefersTerminationToALaterRunLoopTurn` below), so this test supplies a
        // synchronous one to focus purely on "does handleSIGTERM eventually route to `terminate`",
        // independent of timing.
        var terminateCallCount = 0
        PaperlessSyncApp.handleSIGTERM(
            alreadyScheduled: { false },
            scheduleOnMainRunLoop: { $0() },
            terminate: { terminateCallCount += 1 },
            armDeadlineBackstop: {}
        )
        XCTAssertEqual(terminateCallCount, 1, "SIGTERM must trigger exactly one graceful-termination call")
    }

    func testHandleSIGTERMDoesNotTouchCrashCountersDirectly() {
        // handleSIGTERM's job is only to invoke the same graceful path Cmd+Q uses (NSApp.terminate,
        // which drives applicationShouldTerminate and eventually the willTerminateNotification sink
        // that clears crashRunningKey) — it must not itself poke crashRunningKey, or a real crash
        // that happens to deliver SIGTERM along the way (unlikely, but not impossible) would have
        // its crash flag wiped before the next launch can see it.
        SettingsStore.defaults.set(true, forKey: PaperlessSyncApp.crashRunningKey)
        PaperlessSyncApp.handleSIGTERM(alreadyScheduled: { false }, scheduleOnMainRunLoop: { $0() }, terminate: {}, armDeadlineBackstop: {})
        XCTAssertTrue(
            SettingsStore.defaults.bool(forKey: PaperlessSyncApp.crashRunningKey),
            "handleSIGTERM must leave crashRunningKey for the real termination path to clear"
        )
    }

    /// Pins the fix for the SIGTERM deadlock: `kill -TERM` hung the app forever because
    /// `handleSIGTERM` used to call `NSApp.terminate(nil)` *synchronously*, from inside a
    /// `Task { @MainActor in ... }` job queued on the main dispatch queue. `-[NSApplication
    /// terminate:]` pumps a nested run loop while it waits for `AppDelegate.applicationShouldTerminate`'s
    /// `.terminateLater` reply, but that reply is itself queued as a block on the main dispatch
    /// queue — which cannot drain re-entrantly while the SIGTERM handler's own block (calling
    /// `terminate()`) is still on the stack. `sample` showed the main thread parked forever in
    /// `nextEventMatchingMask` under `terminate()`.
    ///
    /// The fix schedules `performGracefulTermination` via `CFRunLoopPerformBlock`, using the default
    /// `scheduleOnMainRunLoop` seam, so the handler's own (background-queue) job always returns
    /// before termination runs. This test exercises the *real* default `scheduleOnMainRunLoop`
    /// (only `alreadyScheduled` and `terminate` are substituted) and asserts the closure has NOT run
    /// synchronously when `handleSIGTERM` returns, then spins the main run loop briefly and asserts
    /// it HAS run — pinning "deferred to a later run-loop turn" rather than "never runs" or "runs
    /// inline".
    func testHandleSIGTERMDefersTerminationToALaterRunLoopTurn() {
        final class Flag: @unchecked Sendable {
            var terminated = false
        }
        let flag = Flag()

        PaperlessSyncApp.handleSIGTERM(alreadyScheduled: { false }, terminate: { flag.terminated = true }, armDeadlineBackstop: {})

        XCTAssertFalse(
            flag.terminated,
            "terminate() must not run synchronously inside handleSIGTERM's own job — "
                + "calling it inline reintroduces the SIGTERM deadlock"
        )

        // Give the scheduled CFRunLoopPerformBlock a turn to run.
        let deadline = Date().addingTimeInterval(1.0)
        while !flag.terminated && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }

        XCTAssertTrue(
            flag.terminated,
            "terminate() must still run once the main run loop gets a turn, just not inline"
        )
    }

    /// Pins that a custom `scheduleOnMainRunLoop` seam is honored (rather than `handleSIGTERM`
    /// always calling `terminate()` itself) — the deadlock fix depends on scheduling being a real
    /// seam, not incidental behavior of the default closure. The scheduled action is
    /// `performGracefulTermination(terminate:)`, not `terminate` itself, so this asserts on the
    /// *effect* of invoking it (terminate() runs exactly once) rather than closure identity.
    func testHandleSIGTERMInvokesProvidedScheduleWithTerminateClosure() {
        var scheduledActionRan = false
        var terminateCallCount = 0

        PaperlessSyncApp.handleSIGTERM(
            alreadyScheduled: { false },
            scheduleOnMainRunLoop: { action in
                // A synchronous test schedule: run the action immediately so we can assert it
                // eventually calls the `terminate` closure passed through.
                scheduledActionRan = true
                action()
            },
            terminate: { terminateCallCount += 1 },
            armDeadlineBackstop: {}
        )

        XCTAssertTrue(scheduledActionRan, "handleSIGTERM must call the provided scheduleOnMainRunLoop seam")
        XCTAssertEqual(terminateCallCount, 1, "the scheduled action must invoke terminate() exactly once")
    }

    /// Two `kill -TERM` calls close together must not each schedule their own termination. Only
    /// the first SIGTERM may schedule; later ones are logged and ignored. Uses a local gate
    /// (mirroring `PaperlessSyncApp`'s `sigtermScheduleGate`) so dedupe state cannot leak between tests.
    func testHandleSIGTERMSecondCallDoesNotScheduleWhenAlreadyScheduled() {
        let lock = OSAllocatedUnfairLock(initialState: false)
        let gate: () -> Bool = {
            lock.withLock { hasScheduled in
                defer { hasScheduled = true }
                return hasScheduled
            }
        }

        var scheduleCallCount = 0
        for _ in 0..<3 {
            PaperlessSyncApp.handleSIGTERM(
                alreadyScheduled: gate,
                scheduleOnMainRunLoop: { _ in scheduleCallCount += 1 },
                terminate: {},
                armDeadlineBackstop: {}
            )
        }

        XCTAssertEqual(
            scheduleCallCount, 1,
            "only the first SIGTERM may schedule a termination; later ones must be ignored, not scheduled again"
        )
    }

    /// Companion to the dedupe test above: confirms the *first* call still schedules normally even
    /// though later calls on the same gate will be ignored — i.e. the gate itself, not some other
    /// condition, is what distinguishes first-vs-later.
    func testHandleSIGTERMFirstCallStillSchedulesWithAFreshGate() {
        let lock = OSAllocatedUnfairLock(initialState: false)
        let gate: () -> Bool = {
            lock.withLock { hasScheduled in
                defer { hasScheduled = true }
                return hasScheduled
            }
        }

        var terminateCallCount = 0
        PaperlessSyncApp.handleSIGTERM(
            alreadyScheduled: gate,
            scheduleOnMainRunLoop: { $0() },
            terminate: { terminateCallCount += 1 },
            armDeadlineBackstop: {}
        )

        XCTAssertEqual(terminateCallCount, 1, "the first SIGTERM on a fresh gate must still schedule and terminate")
    }

    /// Pins gap 1's manual-Quit-race half, and the in-flight re-check inside
    /// `performGracefulTermination` that gap 2's fix relies on: a termination already in flight
    /// (`AppDelegate.isTerminationInFlight`) must suppress a second call to `terminate()`, whether
    /// that second call is a second SIGTERM or one racing a manual Quit. `AppDelegateTerminationTests`
    /// covers the equivalent scenario end-to-end through a real `AppDelegate`; this test pins the
    /// `performGracefulTermination` seam directly with `AppDelegate.isTerminationInFlight` false (no
    /// live `AppDelegate` has been constructed in this test), confirming the "not in flight" branch
    /// calls through to `terminate()` normally so the guard above is proven to be a real gate and not
    /// a function that simply never calls `terminate()`.
    func testPerformGracefulTerminationCallsTerminateWhenNotInFlight() {
        var terminateCallCount = 0
        PaperlessSyncApp.performGracefulTermination(terminate: { terminateCallCount += 1 })
        XCTAssertEqual(terminateCallCount, 1, "performGracefulTermination must call terminate() when nothing is in flight")
    }

    // MARK: - Nil delegate

    /// Pins `shouldDeferTermination`'s pure decision table directly — the single source of truth
    /// `performGracefulTermination` consults for both the F2 (nil delegate) and nested-run-loop
    /// gaps. No live `NSApp`, delegate, modal, or menu required.
    func testShouldDeferTerminationDecisionTable() {
        XCTAssertFalse(
            PaperlessSyncApp.shouldDeferTermination(delegatePresent: true, insideNestedRunLoop: false),
            "clear: delegate present, not nested -> must not defer"
        )
        XCTAssertTrue(
            PaperlessSyncApp.shouldDeferTermination(delegatePresent: false, insideNestedRunLoop: false),
            "F2: no delegate yet -> must defer even when not nested"
        )
        XCTAssertTrue(
            PaperlessSyncApp.shouldDeferTermination(delegatePresent: true, insideNestedRunLoop: true),
            "inside a nested run loop (modal, menu tracking, or otherwise) -> must defer"
        )
        XCTAssertTrue(
            PaperlessSyncApp.shouldDeferTermination(delegatePresent: false, insideNestedRunLoop: true),
            "every blocking condition at once -> must defer"
        )
    }

    /// Pins `isInsideNestedRunLoop`'s decision table: `nil` (not inside any
    /// `RunLoop.run(mode:)` callout, as in a direct unit-test call) is treated the same as `.default`.
    func testIsInsideNestedRunLoopDecisionTable() {
        XCTAssertFalse(PaperlessSyncApp.isInsideNestedRunLoop(currentMode: nil), "nil (not in any run-loop callout) -> not nested")
        XCTAssertFalse(PaperlessSyncApp.isInsideNestedRunLoop(currentMode: .default), "the default mode -> not nested")
        XCTAssertTrue(PaperlessSyncApp.isInsideNestedRunLoop(currentMode: .modalPanel), "AppKit's modal-session mode -> nested")
        XCTAssertTrue(PaperlessSyncApp.isInsideNestedRunLoop(currentMode: .eventTracking), "AppKit's tracking-loop mode -> nested")
        XCTAssertTrue(
            PaperlessSyncApp.isInsideNestedRunLoop(currentMode: RunLoop.Mode("com.paperlesssync.someOtherNestedMode")),
            "any mode other than .default -> nested, regardless of which specific mode"
        )
    }

    /// Pins the nil-delegate guard end to end through `performGracefulTermination`: with
    /// `NSApp.delegate == nil`, `terminate()` must not run on the first pass, only once a delegate
    /// exists, since terminating without one skips `applicationShouldTerminate` and `shutdownAndWait`.
    func testPerformGracefulTerminationDefersWhileDelegateIsNil() {
        let app = NSApplication.shared
        app.delegate = nil // overrides the StubDelegate installed by setUp() for this one test

        var terminateCallCount = 0
        var deadlineExceededCallCount = 0
        PaperlessSyncApp.performGracefulTermination(
            terminate: { terminateCallCount += 1 },
            retriesRemaining: 1,
            onDeadlineExceeded: { deadlineExceededCallCount += 1 }
        )

        XCTAssertEqual(
            terminateCallCount, 0,
            "must not call terminate() while NSApp.delegate is nil — applicationShouldTerminate would be unreachable"
        )

        // Drain the one CFRunLoopPerformBlock retry this scheduled before the test ends: a
        // `.defaultMode` block left pending would otherwise fire during a *later* test's run-loop
        // turn (XCTest spins the main run loop between async test methods) and mutate shared
        // process-lifetime static state at an unpredictable time. Restoring the delegate first so
        // the drained retry actually completes (terminates) instead of rescheduling again.
        app.delegate = stubDelegate
        drainMainRunLoop(for: 0.3)
        XCTAssertEqual(deadlineExceededCallCount, 0, "the delegate appeared before the deadline -- must not force-exit")
    }

    /// Companion to the above: once `retriesRemaining` is exhausted and the delegate still never
    /// appeared, `performGracefulTermination` must terminate anyway rather than silently give up
    /// and leave the process unkillable forever. `retriesRemaining: 0` exercises that terminal case
    /// synchronously, with no run loop spinning required. (This branch calls `terminate()` directly
    /// rather than `onDeadlineExceeded()` because a nil delegate is an early-boot condition, not
    /// evidence of being stuck inside a nested run loop — unlike the nested-run-loop branch's own
    /// exhaustion case below, calling `terminate()` here is safe.)
    func testPerformGracefulTerminationTerminatesAnywayWhenDelegateNeverAppearsAndRetriesExhausted() {
        let app = NSApplication.shared
        app.delegate = nil

        var terminateCallCount = 0
        PaperlessSyncApp.performGracefulTermination(terminate: { terminateCallCount += 1 }, retriesRemaining: 0)

        XCTAssertEqual(
            terminateCallCount, 1,
            "once retries are exhausted with no delegate, terminate() must still run rather than hang forever"
        )
    }

    // MARK: - Nested run loop

    /// Spy `NSMenu` used to prove `performGracefulTermination` actually calls `cancelTracking()` on
    /// a tracked menu, not just that it skips `terminate()`.
    private final class TrackingMenuSpy: NSMenu {
        private(set) var cancelTrackingCallCount = 0
        override func cancelTracking() {
            cancelTrackingCallCount += 1
            super.cancelTracking()
        }
    }

    /// Pins the nested-run-loop defer path end-to-end: while `currentRunLoopMode` reports a nested
    /// mode (simulating a real modal or menu-tracking loop, which a bare xctest process cannot
    /// actually enter), `performGracefulTermination` must not call `terminate()` directly, and must
    /// `cancelTracking()` every menu the `NSMenu.didBeginTrackingNotification` observer picked up —
    /// proving the observer wiring and the cancellation action both work, not just the decision.
    func testPerformGracefulTerminationDefersAndCancelsTrackingMenusWhileInsideNestedRunLoop() {
        let menu = TrackingMenuSpy()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        defer { NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu) }

        var terminateCallCount = 0
        var deadlineExceededCallCount = 0
        PaperlessSyncApp.performGracefulTermination(
            terminate: { terminateCallCount += 1 },
            retriesRemaining: 1,
            onDeadlineExceeded: { deadlineExceededCallCount += 1 },
            currentRunLoopMode: { .eventTracking }
        )

        XCTAssertEqual(terminateCallCount, 0, "must not call terminate() directly while inside a nested run loop")
        XCTAssertGreaterThanOrEqual(menu.cancelTrackingCallCount, 1, "the tracked menu must be sent cancelTracking()")

        // The injected currentRunLoopMode always reports "still nested", so the one scheduled retry
        // (retriesRemaining: 1 -> 0) must hit the exhaustion branch and force-exit rather than loop
        // forever or fall back to terminate() while still (simulated) nested.
        drainMainRunLoop(for: 0.3)
        XCTAssertEqual(deadlineExceededCallCount, 1, "retries exhausted while still nested -> must force-exit exactly once")
        XCTAssertEqual(terminateCallCount, 0, "still must never call terminate() directly while (simulated) nested, even at exhaustion")
    }

    /// Pins the *nested-menu* gap itself: a submenu's `didEndTrackingNotification` must remove only
    /// that submenu from the tracked set, never an unrelated ancestor menu that is genuinely still
    /// tracking. Before the fix, a single `currentTrackingMenu` scalar collapsed to `nil` the
    /// instant the submenu's `didEnd` fired — even with the outer menu's `didBegin` still active —
    /// which made `performGracefulTermination` see "nothing tracking" and call `terminate()`
    /// directly. This test drives the exact sequence a real nested menu produces (outer begins,
    /// inner begins, inner ends while outer is still up) and asserts the outer menu is still
    /// cancelled and `terminate()` still does not run directly.
    func testPerformGracefulTerminationStillDefersWhenASubmenuEndsButItsAncestorIsStillTracking() {
        let outer = TrackingMenuSpy()
        let inner = TrackingMenuSpy()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: outer)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: inner)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: inner)
        defer { NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: outer) }

        var terminateCallCount = 0
        var deadlineExceededCallCount = 0
        PaperlessSyncApp.performGracefulTermination(
            terminate: { terminateCallCount += 1 },
            retriesRemaining: 1,
            onDeadlineExceeded: { deadlineExceededCallCount += 1 },
            currentRunLoopMode: { .eventTracking }
        )

        XCTAssertEqual(
            terminateCallCount, 0,
            "the outer menu's tracking session is still active -- must not call terminate() just because the inner submenu ended"
        )
        XCTAssertEqual(inner.cancelTrackingCallCount, 0, "the inner submenu already ended on its own; cancelTracking() need not be re-sent")
        XCTAssertGreaterThanOrEqual(outer.cancelTrackingCallCount, 1, "the outer menu, still genuinely tracking, must be cancelled")

        drainMainRunLoop(for: 0.3)
        XCTAssertEqual(deadlineExceededCallCount, 1, "retries exhausted while still (simulated) nested -> must force-exit exactly once")
    }

    /// Companion: once tracking genuinely ends (no injected nested mode), a subsequent call
    /// proceeds normally — confirms the observer's `didEndTrackingNotification` side actually
    /// clears the tracked state, not just that `didBeginTracking` sets it.
    func testPerformGracefulTerminationProceedsAfterMenuTrackingEnds() {
        let menu = NSMenu()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)

        var terminateCallCount = 0
        PaperlessSyncApp.performGracefulTermination(terminate: { terminateCallCount += 1 })

        XCTAssertEqual(terminateCallCount, 1, "once menu tracking has ended, terminate() must run normally")
    }

    // MARK: - Bounded reschedule

    /// Pins the fix for the unbounded-reschedule gap: unlike the pre-fix version, the nested-run-
    /// loop branch now decrements `retriesRemaining` on every reschedule, exactly like the
    /// nil-delegate branch already did. With `currentRunLoopMode` fixed to always report "nested"
    /// (simulating a target that keeps a modal or menu open indefinitely, or reopens one
    /// immediately after each cancellation), a small `retriesRemaining` budget must still be
    /// exhausted and force-exit within a bounded number of reschedules — not loop forever.
    func testPerformGracefulTerminationExhaustsBudgetRatherThanLoopingForeverWhileAlwaysNested() {
        let menu = TrackingMenuSpy()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        defer { NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu) }

        var deadlineExceededCallCount = 0
        PaperlessSyncApp.performGracefulTermination(
            terminate: { XCTFail("must never call terminate() while always reporting nested") },
            retriesRemaining: 3,
            onDeadlineExceeded: { deadlineExceededCallCount += 1 },
            currentRunLoopMode: { .eventTracking }
        )

        drainMainRunLoop(for: 0.5)
        XCTAssertEqual(
            deadlineExceededCallCount, 1,
            "a small, always-nested retry budget must exhaust and force-exit exactly once, not loop forever"
        )
        XCTAssertGreaterThanOrEqual(menu.cancelTrackingCallCount, 1, "cancelTracking() must still have been attempted along the way")
    }

    /// Pins the independent wall-clock `deadline` parameter: even with a generous `retriesRemaining`
    /// budget still available, an already-past `deadline` must force-exit on the very first call —
    /// the deadline is checked before any other branch, so this also proves it isn't bypassed by a
    /// nil delegate or a nested run loop.
    func testPerformGracefulTerminationForcesExitImmediatelyWhenDeadlineAlreadyExceeded() {
        var terminateCallCount = 0
        var deadlineExceededCallCount = 0
        PaperlessSyncApp.performGracefulTermination(
            terminate: { terminateCallCount += 1 },
            retriesRemaining: 40,
            deadline: .now.advanced(by: .seconds(-1)),
            onDeadlineExceeded: { deadlineExceededCallCount += 1 }
        )

        XCTAssertEqual(deadlineExceededCallCount, 1, "an already-past deadline must force-exit synchronously on the first call")
        XCTAssertEqual(terminateCallCount, 0, "must not call terminate() once the deadline has already passed")
    }

    /// Companion: a deadline that has *not* yet passed must not force-exit just because it exists —
    /// confirms the deadline check is a real comparison, not something that always fires.
    func testPerformGracefulTerminationDoesNotForceExitBeforeDeadline() {
        var terminateCallCount = 0
        var deadlineExceededCallCount = 0
        PaperlessSyncApp.performGracefulTermination(
            terminate: { terminateCallCount += 1 },
            deadline: .now.advanced(by: .seconds(60)),
            onDeadlineExceeded: { deadlineExceededCallCount += 1 }
        )

        XCTAssertEqual(terminateCallCount, 1, "a future deadline, delegate present, nothing nested -> must terminate normally")
        XCTAssertEqual(deadlineExceededCallCount, 0)
    }

    // MARK: - Independent deadline backstop

    /// Pins that `handleSIGTERM` must arm the independent, run-loop-
    /// mode-agnostic backstop exactly once on the path that actually schedules a termination — this
    /// is what catches a target that keeps the main run loop out of `.defaultMode` forever (a fresh
    /// modal or menu opened immediately after each cancellation), which starves
    /// `performGracefulTermination`'s own in-function `deadline` check of ever running again. Every
    /// other test in this file passes `armDeadlineBackstop: {}` specifically to avoid scheduling a
    /// real background `exit(0)`; this test is the one place that seam's *call count* is the point.
    func testHandleSIGTERMArmsTheIndependentDeadlineBackstopExactlyOnceWhenScheduling() {
        var armCallCount = 0
        PaperlessSyncApp.handleSIGTERM(
            alreadyScheduled: { false },
            scheduleOnMainRunLoop: { _ in },
            terminate: {},
            armDeadlineBackstop: { armCallCount += 1 }
        )
        XCTAssertEqual(armCallCount, 1, "the backstop must be armed on the scheduling path")
    }

    /// Companion: a later, deduped SIGTERM (already scheduled) must NOT arm a second backstop —
    /// only the first SIGTERM's backstop should ever be live, matching `sigtermScheduleGate`'s own
    /// "only the first schedules" contract. A second background `exit(0)` timer would be harmless
    /// on its own (idempotent effect), but arming it unconditionally would defeat the dedupe gate's
    /// purpose of scoping "one termination attempt" to a single SIGTERM.
    func testHandleSIGTERMDoesNotArmTheBackstopWhenAlreadyScheduled() {
        var armCallCount = 0
        PaperlessSyncApp.handleSIGTERM(
            alreadyScheduled: { true },
            scheduleOnMainRunLoop: { _ in XCTFail("must not schedule when already scheduled") },
            terminate: {},
            armDeadlineBackstop: { armCallCount += 1 }
        )
        XCTAssertEqual(armCallCount, 0, "a deduped SIGTERM must not arm a second backstop")
    }

}
