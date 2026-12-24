// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Dispatch
import os
import PaperlessSyncShared
import Synchronization

/// The independent SIGTERM graceful-termination deadline backstop — split out of
/// `PaperlessSyncApp+SIGTERM.swift` to keep that file under the project's `file_length` lint budget.
/// See `PaperlessSyncApp.handleSIGTERM` and `PaperlessSyncApp.performGracefulTermination` for the rest of
/// the mechanism this backstop guards.
extension PaperlessSyncApp {
    /// Budget in seconds for the whole graceful-termination reschedule loop, independent of
    /// `retriesRemaining`; covers a real shutdown while `kill -TERM` never appears to hang.
    nonisolated static let gracefulTerminationDeadlineSeconds: TimeInterval = 10

    /// Mirrors `AppController.defaultShutdownAndWaitTimeoutSeconds` — the independent backstop's
    /// shutdown-phase window (see `extendDeadlineBackstopForShutdown()`) is derived from this named
    /// constant, not a duplicated literal, so the two can never silently drift apart.
    nonisolated static let shutdownAndWaitTimeoutSeconds: TimeInterval = AppController.defaultShutdownAndWaitTimeoutSeconds

    /// Slack added on top of `shutdownAndWaitTimeoutSeconds` for the shutdown-phase backstop window
    /// — covers the small, genuinely-unavoidable gap between `shutdownAndWait` internally deciding
    /// it has timed out and the reply/cleanup that follows actually completing.
    nonisolated static let backstopShutdownPhaseMarginSeconds: TimeInterval = 2

    /// Exits directly after the graceful-termination budget is spent, since `NSApp.terminate(nil)`
    /// in a nested run loop would hang; runs the same crash-flag clear as a normal shutdown.
    @MainActor
    static func forceExitAfterGracefulTerminationDeadline() {
        clearCrashRunningFlagForShutdown()
        exit(0)
    }

    /// Cancellable-timer seam for the SIGTERM backstop so tests can check arm/extend/cancel
    /// decisions without real waits. `DispatchWorkItem` is the production conformance.
    protocol GracefulTerminationBackstopTimer: Sendable {
        func cancel()
    }

    /// Scheduling seam: `(delay, action) -> cancellable timer`. `delay` is a duration, so it
    /// carries no wall-clock hazard when handed to `DispatchQueue.asyncAfter`.
    typealias BackstopSchedule = @Sendable (TimeInterval, @escaping () -> Void) -> any GracefulTerminationBackstopTimer

    /// Real scheduler: runs `action` on a background queue after `delay` seconds; tests substitute
    /// a recording double. Wraps `DispatchWorkItem` because Swift disallows a retroactive `Sendable`.
    nonisolated static let defaultBackstopSchedule: BackstopSchedule = { delay, action in
        let item = DispatchWorkItem(block: action)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: item)
        return DispatchWorkItemBackstopTimer(item)
    }

    /// Backstop state, all under one lock. `timer` is a best-effort cancel only; `generation`
    /// makes cancellation correct. `shutdownStartedAt` is a `SuspendingClock.Instant`.
    private struct BackstopState {
        var generation: UInt64 = 0
        var isArmed = false
        var timer: (any GracefulTerminationBackstopTimer)?
        var shutdownStartedAt: SuspendingClock.Instant?
    }
    private nonisolated static let backstopState = Mutex<BackstopState>(BackstopState())

    /// Arms the independent force-exit deadline. A late SIGTERM during an in-flight shutdown gets
    /// the same shutdown-relative deadline `extendDeadlineBackstopForShutdown()` would set; otherwise
    /// it gets the flat window plus the shutdown budget and margin. Cancellation is by `generation`
    /// checked in `fireBackstopIfCurrent`, and the clock is `SuspendingClock` so the delay matches
    /// Dispatch's uptime timer and ignores wall-clock steps. `action`, `schedule` and `now` are
    /// injectable so tests need no real waits or `exit(0)`.
    nonisolated static func armGracefulTerminationDeadlineBackstop(
        action: @escaping () -> Void = { forceExitViaBackstop() },
        schedule: BackstopSchedule = defaultBackstopSchedule,
        now: SuspendingClock.Instant = .now
    ) {
        // Read (shutdownStartedAt), decide (the delay) and bump (generation) in one critical section.
        let (generation, delay): (UInt64, TimeInterval) = backstopState.withLock { state in
            let delay = backstopArmDelay(now: now, shutdownStartedAt: state.shutdownStartedAt)
            state.timer?.cancel()
            state.generation += 1
            state.isArmed = true
            return (state.generation, delay.backstopTimeInterval)
        }
        // Scheduling (and any real work `schedule` does) happens outside the lock -- and must,
        // since the scheduled action re-acquires this same lock when it eventually runs.
        let timer = schedule(delay) { fireBackstopIfCurrent(generation: generation, action: action) }
        backstopState.withLock { $0.timer = timer }
    }

    /// Pure delay decision. With `shutdownStartedAt` known, the deadline is that instant plus the
    /// shutdown budget and margin, never earlier than `now` plus the margin. Otherwise the flat window.
    nonisolated static func backstopArmDelay(now: SuspendingClock.Instant, shutdownStartedAt: SuspendingClock.Instant?) -> Duration {
        guard let shutdownStartedAt else {
            return .seconds(gracefulTerminationDeadlineSeconds + shutdownAndWaitTimeoutSeconds + backstopShutdownPhaseMarginSeconds)
        }
        let viaShutdownStart = shutdownStartedAt.advanced(by: .seconds(shutdownAndWaitTimeoutSeconds + backstopShutdownPhaseMarginSeconds))
        let earliestAllowed = now.advanced(by: .seconds(backstopShutdownPhaseMarginSeconds))
        return max(viaShutdownStart, earliestAllowed) - now
    }

    /// Called once `shutdownAndWait` starts. Records the shutdown-start instant even when nothing is
    /// armed, and re-arms an armed backstop to a fresh shutdown budget plus margin from this call.
    nonisolated static func extendDeadlineBackstopForShutdown(
        action: @escaping () -> Void = { forceExitViaBackstop() },
        schedule: BackstopSchedule = defaultBackstopSchedule,
        now: SuspendingClock.Instant = .now
    ) {
        let generation: UInt64? = backstopState.withLock { state in
            state.shutdownStartedAt = now
            // No backstop currently armed -> this shutdown didn't originate from (or race) a
            // SIGTERM; a plain manual Quit has no backstop to extend, and must not gain one here.
            guard state.isArmed else { return nil }
            state.timer?.cancel()
            state.generation += 1
            return state.generation
        }
        guard let generation else { return }
        let delay = shutdownAndWaitTimeoutSeconds + backstopShutdownPhaseMarginSeconds
        let timer = schedule(delay) { fireBackstopIfCurrent(generation: generation, action: action) }
        backstopState.withLock { $0.timer = timer }
    }

    /// Disarms the backstop after `shutdownAndWait` returns, or on the nil-`controllerProvider`
    /// `.terminateNow` branch, and clears the recorded shutdown-start instant. No-op if not armed.
    nonisolated static func cancelGracefulTerminationDeadlineBackstop() {
        backstopState.withLock { state in
            state.timer?.cancel()
            state.generation += 1
            state.isArmed = false
            state.timer = nil
            state.shutdownStartedAt = nil
        }
    }

    /// Fires `action` only if `generation` is current and the backstop is still armed, checked and
    /// un-armed atomically under the lock. `action` runs outside the lock.
    nonisolated static func fireBackstopIfCurrent(generation: UInt64, action: () -> Void) {
        let shouldFire = backstopState.withLock { state -> Bool in
            guard state.isArmed, state.generation == generation else { return false }
            state.isArmed = false
            return true
        }
        guard shouldFire else { return }
        action()
    }

    /// The real backstop action (the production default for `armGracefulTerminationDeadlineBackstop()`
    /// and `extendDeadlineBackstopForShutdown()`): the same crash-flag clear a normal shutdown's
    /// `willTerminate` sink performs, then an unconditional, immediate exit — never `NSApp.terminate`,
    /// since by the time this runs, `terminate()`'s own path has already been given its full budget
    /// (or was never reached at all).
    private nonisolated static func forceExitViaBackstop() {
        Logger.fault("SIGTERM: independent deadline backstop fired; forcing exit regardless of run-loop state.", log: .general)
        clearCrashRunningFlagForShutdown()
        exit(0)
    }

    /// Clears `crashRunningKey` so the next launch does not misreport a clean-but-forced exit as a
    /// crash. Shared by `setupTerminationObserver()`'s normal-shutdown sink,
    /// `forceExitAfterGracefulTerminationDeadline()`'s deadline-exceeded path, and
    /// `forceExitViaBackstop()`'s independent backstop, so none of the three can ever disagree about
    /// what "the app shut down cleanly" means. `nonisolated`: the independent backstop calls this
    /// from a background queue with no `MainActor` hop, and `UserDefaults` is itself thread-safe.
    nonisolated static func clearCrashRunningFlagForShutdown() {
        SettingsStore.defaults.set(false, forKey: crashRunningKey)
    }

}

/// Wraps a `DispatchWorkItem` to conform to `PaperlessSyncApp.GracefulTerminationBackstopTimer`
/// without needing a retroactive `Sendable` conformance on `DispatchWorkItem` itself, which lives
/// in a different module. `DispatchWorkItem.cancel()` is itself thread-safe (that is the whole
/// point of the type), so `@unchecked Sendable` here is safe.
final class DispatchWorkItemBackstopTimer: PaperlessSyncApp.GracefulTerminationBackstopTimer, @unchecked Sendable {
    private let workItem: DispatchWorkItem
    init(_ workItem: DispatchWorkItem) {
        self.workItem = workItem
    }
    func cancel() {
        workItem.cancel()
    }
}

extension Duration {
    /// Converts to a plain `TimeInterval` (seconds) for the one place this mechanism still needs
    /// one: handing a *duration* (not an absolute timestamp) to `DispatchQueue.asyncAfter(deadline:
    /// .now() + delay)` — see `PaperlessSyncApp.BackstopSchedule`'s doc comment for why that's safe.
    fileprivate var backstopTimeInterval: TimeInterval {
        TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
