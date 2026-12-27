// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import os
import PaperlessSyncShared
import Synchronization

/// SIGTERM handling and graceful-termination logic for `PaperlessSyncApp`, split out of
/// `PaperlessSyncApp.swift` to keep that file under the project's `file_length` lint budget. See
/// `PaperlessSyncApp.init()` for why `installSIGTERMHandler()` runs as the very first statement of
/// `init()`, and `PaperlessSyncApp.setupTerminationObserver()` for the normal-shutdown counterpart to
/// `clearCrashRunningFlagForShutdown()`.
extension PaperlessSyncApp {
    // MARK: - SIGTERM Handling

    /// Routes SIGTERM (`pkill`, `launchctl stop`, logout) through `NSApp.terminate(nil)`, the same
    /// graceful path as Cmd+Q, so `applicationShouldTerminate` and the crash-flag clear run.
    /// 
    /// The source lives on a private background queue so it fires while a modal pumps its nested run
    /// loop; only the first SIGTERM schedules a termination (`alreadyScheduled`). Scheduling uses
    /// `CFRunLoopPerformBlock` in `.commonModes`, since `terminate()` from a dispatch/`Task` block
    /// deadlocks. `performGracefulTermination` aborts or cancels any modal, tracking menu or nested
    /// run loop, reschedules in `.defaultMode`, and waits for `NSApp.delegate`.
    /// 
    /// The handler is a top-level `nonisolated` `@Sendable` closure and `installSIGTERMHandler()` is
    /// `nonisolated static`, since a closure inside a `@MainActor` method traps off-main. It is the
    /// first statement of `init()`, so its state lives in static, lock-backed storage.
    nonisolated static func installSIGTERMHandler() {
        signal(SIGTERM, SIG_IGN)
        let queue = DispatchQueue(label: "com.paperlesssync.sigterm")
        // The source is created inside the lock, so it is never shared before the box owns it.
        // `sigtermEventHandler` is a top-level `nonisolated` `@Sendable` closure, and this method is
        // `nonisolated`, so no inline closure inherits main-actor isolation.
        sigtermSourceBox.withLock { box in
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
            source.setEventHandler(handler: sigtermEventHandler)
            source.resume()
            box = source
        }
        installMenuTrackingObserverIfNeeded()
    }

    /// Static, lock-protected storage that keeps the dispatch source alive for the app's lifetime.
    private nonisolated static let sigtermSourceBox = Mutex<(any DispatchSourceSignal)?>(nil)

    /// Top-level `nonisolated` `@Sendable` SIGTERM handler; declared outside any main-actor method
    /// so GCD can run it on the background queue without an executor trap.
    private nonisolated static let sigtermEventHandler: @Sendable () -> Void = {
        handleSIGTERM()
    }

    /// Process-lifetime gate so only the first SIGTERM schedules a termination. Never reset.
    private nonisolated static let sigtermScheduleGate = Mutex(false)

    /// Every `NSMenu` currently tracking, keyed by `ObjectIdentifier` so a submenu ending its own
    /// session does not clear a still-tracking ancestor. `nonisolated(unsafe)` because `NSMenu` is
    /// not `Sendable`; all access is on the main thread (the observers run synchronously on the
    /// posting thread, and the only reader is `@MainActor`).
    private nonisolated(unsafe) static var trackingMenus: [ObjectIdentifier: NSMenu] = [:]

    /// Makes the `NSMenu` tracking observer install idempotent; only touched on main.
    private nonisolated(unsafe) static var menuTrackingObserversInstalled = false

    /// Installs the `NSMenu` tracking observers, early and `nonisolated` so no menu opens unwatched
    /// and no closure inherits main-actor isolation. Not `private`: `SignalHandlingTests` calls it
    /// directly because a bare `xctest` process never constructs `PaperlessSyncApp`. Idempotent.
    nonisolated static func installMenuTrackingObserverIfNeeded() {
        guard !menuTrackingObserversInstalled else { return }
        menuTrackingObserversInstalled = true
        // `queue: nil` runs the handler synchronously on the posting (main) thread, so
        // `currentTrackingMenu` is updated before any `performGracefulTermination` check.
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            trackingMenus[ObjectIdentifier(menu)] = menu
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            trackingMenus.removeValue(forKey: ObjectIdentifier(menu))
        }
    }

    /// Graceful-termination logic behind the `DispatchSourceSignal` handler, factored out so tests
    /// can run it without a real signal. `nonisolated`, so it runs on the background sigterm queue.
    /// `alreadyScheduled` is the dedupe seam, `scheduleOnMainRunLoop` the scheduling seam,
    /// `terminate` stands in for `NSApp.terminate(nil)`, and `armDeadlineBackstop` arms the
    /// independent force-exit backstop (tests must stub it, or it exits the test process).
    nonisolated static func handleSIGTERM(
        alreadyScheduled: () -> Bool = {
            sigtermScheduleGate.withLock { hasScheduled in
                defer { hasScheduled = true }
                return hasScheduled
            }
        },
        scheduleOnMainRunLoop: (@escaping @MainActor () -> Void) -> Void = { action in
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { action() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        },
        terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) },
        armDeadlineBackstop: () -> Void = { armGracefulTerminationDeadlineBackstop() }
    ) {
        guard !alreadyScheduled() else {
            Logger.info("Ignoring SIGTERM: a termination was already scheduled by an earlier signal.", log: .general)
            return
        }
        Logger.info("Received SIGTERM; terminating gracefully.", log: .general)
        armDeadlineBackstop()
        scheduleOnMainRunLoop {
            performGracefulTermination(terminate: terminate)
        }
    }

    /// Pure decision helper: should `terminate()` be deferred rather than invoked now?
    /// `delegatePresent: false` defers; `insideNestedRunLoop: true` defers (see `isInsideNestedRunLoop`).
    nonisolated static func shouldDeferTermination(delegatePresent: Bool, insideNestedRunLoop: Bool) -> Bool {
        !delegatePresent || insideNestedRunLoop
    }

    /// Runs on the main run loop (scheduled by `handleSIGTERM`, or called directly by tests).
    /// Re-checks `AppDelegate.isTerminationInFlight` before `terminate()` and defers past a missing
    /// `NSApp.delegate` or any nested run loop. `isInsideNestedRunLoop` asks
    /// `RunLoop.current.currentMode` directly; `trackingMenus` and `NSApp.modalWindow` only choose
    /// what to cancel. Every reschedule decrements `retriesRemaining`, and a wall-clock `deadline`
    /// bounds the loop. Past either bound it never calls `terminate()` inside a nested loop;
    /// `onDeadlineExceeded` clears the crash flag and calls `exit(0)`.
    @MainActor
    static func performGracefulTermination(
        terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) },
        retriesRemaining: Int = 40,
        deadline: SuspendingClock.Instant = .now.advanced(by: .seconds(gracefulTerminationDeadlineSeconds)),
        onDeadlineExceeded: @escaping @MainActor () -> Void = { forceExitAfterGracefulTerminationDeadline() },
        currentRunLoopMode: @escaping @MainActor () -> RunLoop.Mode? = { RunLoop.current.currentMode }
    ) {
        // Checked first: once the deadline has passed, stop trying to be graceful.
        // `SuspendingClock.Instant` rather than `Date`, so wall-clock steps cannot move the deadline.
        guard .now < deadline else {
            Logger.fault("SIGTERM: graceful-termination deadline exceeded; forcing an immediate exit.", log: .general)
            onDeadlineExceeded()
            return
        }

        // Never call terminate() until `NSApp.delegate` exists, or `applicationShouldTerminate` is
        // skipped. `shouldDeferTermination` is the single source of truth for this condition.
        guard !shouldDeferTermination(delegatePresent: NSApp.delegate != nil, insideNestedRunLoop: false) else {
            guard retriesRemaining > 0 else {
                Logger.fault("SIGTERM: NSApp.delegate never appeared after retries; terminating anyway.", log: .general)
                terminate()
                return
            }
            // Wait 50 ms off-main, then hop back via a run-loop block (never a GCD main block: terminate() deadlocks there).
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) {
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
                    MainActor.assumeIsolated {
                        performGracefulTermination(
                            terminate: terminate,
                            retriesRemaining: retriesRemaining - 1,
                            deadline: deadline,
                            onDeadlineExceeded: onDeadlineExceeded,
                            currentRunLoopMode: currentRunLoopMode
                        )
                    }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
            return
        }
        // Checked before the nested-run-loop branch: if a termination is already in flight there is
        // nothing to abort or cancel for this SIGTERM.
        guard !AppDelegate.isTerminationInFlight else {
            Logger.info("Skipping SIGTERM termination: a termination is already in flight.", log: .general)
            return
        }
        let insideNestedRunLoop = isInsideNestedRunLoop(currentMode: currentRunLoopMode())
        guard !shouldDeferTermination(delegatePresent: true, insideNestedRunLoop: insideNestedRunLoop) else {
            cancelBlockingSessionsAndReschedule(
                terminate: terminate,
                retriesRemaining: retriesRemaining,
                deadline: deadline,
                onDeadlineExceeded: onDeadlineExceeded,
                currentRunLoopMode: currentRunLoopMode
            )
            return
        }
        terminate()
    }

    /// The nested-run-loop branch of `performGracefulTermination`, split out for the
    /// `function_body_length` budget.
    @MainActor
    private static func cancelBlockingSessionsAndReschedule(
        terminate: @escaping @MainActor () -> Void,
        retriesRemaining: Int,
        deadline: SuspendingClock.Instant,
        onDeadlineExceeded: @escaping @MainActor () -> Void,
        currentRunLoopMode: @escaping @MainActor () -> RunLoop.Mode?
    ) {
        guard retriesRemaining > 0 else {
            // Never call terminate() here: inside a nested run loop it hangs, so `onDeadlineExceeded`'s exit(0) is the only way out once the budget is spent.
            Logger.fault("SIGTERM: still inside a nested run loop after exhausting retries; forcing exit.", log: .general)
            onDeadlineExceeded()
            return
        }
        if NSApp.modalWindow != nil {
            Logger.info("Modal session active; aborting it before terminating.", log: .general)
            NSApp.abortModal()
        }
        // Cancel every tracking menu: a submenu's `cancelTracking()` does not end its ancestor's session.
        if !trackingMenus.isEmpty {
            Logger.info("Menu tracking active (\(trackingMenus.count) menu(s)); cancelling before terminating.", log: .general)
            for menu in trackingMenus.values {
                menu.cancelTracking()
            }
        }
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
            MainActor.assumeIsolated {
                guard !AppDelegate.isTerminationInFlight else { return }
                // Re-run the full check: another blocking session may have started in the gap.
                performGracefulTermination(
                    terminate: terminate,
                    retriesRemaining: retriesRemaining - 1,
                    deadline: deadline,
                    onDeadlineExceeded: onDeadlineExceeded,
                    currentRunLoopMode: currentRunLoopMode
                )
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// Detects a nested run loop (a modal session, `NSMenu` tracking, or anything AppKit pumps
    /// outside `.default`) from `RunLoop.current.currentMode`. `nil` counts as not nested.
    nonisolated static func isInsideNestedRunLoop(currentMode: RunLoop.Mode?) -> Bool {
        guard let currentMode else { return false }
        return currentMode != .default
    }

}
