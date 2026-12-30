// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// Detects a background sync loop that is technically alive (process running, menu bar item
/// there) but has stopped doing anything, and says so.
///
/// It does not know why a cycle has not started, only that none has. Actor-isolated rather than
/// `@MainActor`: it runs on its own background `Task` and everything it needs from the app
/// arrives through `Sendable` closures supplied at `init`, so no `@unchecked Sendable` or manual
/// locking is needed.
actor LivenessWatchdog {
    /// How stale `lastCycleStart()` must be, relative to `now()`, before this fires.
    let staleThreshold: TimeInterval
    /// How often `start()`'s loop calls `checkOnce()`. Tests should call `checkOnce()` directly
    /// instead of waiting on this.
    let tickInterval: TimeInterval

    private let now: @Sendable () -> Date
    /// Total seconds the Mac has spent asleep; only the difference between two readings is used.
    private let timeAsleep: @Sendable () -> TimeInterval
    private var lastTimeAsleep: TimeInterval
    /// The last time a cycle actually began (`SyncEngine.lastCycleStartedAt`), or `nil` if none
    /// ever has.
    private let lastCycleStart: @Sendable () async -> Date?
    /// Whether the engine is expected to be actively cycling right now — i.e. nothing already
    /// visible to the user (safe mode, a manual pause, an offline/lockout/power pause, a closed
    /// database, ...) explains the silence on its own. Checking this is what keeps the watchdog
    /// from firing during a perfectly ordinary, already-explained quiet period.
    private let isSupposedToRun: @Sendable () async -> Bool
    /// Invoked with `true` the moment this trips, and `false` once it observes recovery (either
    /// because a cycle actually started again, or because `isSupposedToRun` turned false in the
    /// meantime — e.g. the user paused manually while stalled).
    private let setStalled: @Sendable (Bool) async -> Void
    /// Invoked once, the moment this trips, to attempt a single automatic restart.
    private let attemptRestart: @Sendable () async -> Void

    /// The moment this watchdog was created, used in place of `lastCycleStart()` when no cycle
    /// has ever started at all — so a fresh app launch gets one full `staleThreshold` of grace
    /// before the watchdog can fire, rather than firing immediately because `nil` compares as
    /// infinitely stale.
    private let createdAt: Date
    /// When `isSupposedToRun` last became true (the creation time until a false is observed), so a
    /// long explained pause earns a full `staleThreshold` of grace once it ends.
    private var supposedToRunSince: Date

    private var loopTask: Task<Void, Never>?
    /// Set by `stop()`; a stopped watchdog never starts a loop or fires a restart.
    private var stopped = false
    /// Tracks whether the last `checkOnce()` considered the loop stalled, so `setStalled` is only
    /// invoked on an actual transition rather than once per tick.
    private(set) var isStalled = false
    private var wasSupposedToRun = true

    init(
        staleThreshold: TimeInterval,
        tickInterval: TimeInterval = 30,
        now: @escaping @Sendable () -> Date = Date.init,
        timeAsleep: @escaping @Sendable () -> TimeInterval = LivenessWatchdog.systemTimeAsleep,
        lastCycleStart: @escaping @Sendable () async -> Date?,
        isSupposedToRun: @escaping @Sendable () async -> Bool,
        setStalled: @escaping @Sendable (Bool) async -> Void,
        attemptRestart: @escaping @Sendable () async -> Void
    ) {
        self.staleThreshold = staleThreshold
        self.tickInterval = tickInterval
        self.now = now
        self.timeAsleep = timeAsleep
        self.lastTimeAsleep = timeAsleep()
        self.lastCycleStart = lastCycleStart
        self.isSupposedToRun = isSupposedToRun
        self.setStalled = setStalled
        self.attemptRestart = attemptRestart
        let created = now()
        self.createdAt = created
        self.supposedToRunSince = created
    }

    /// The monotonic clock counts sleep and the uptime clock does not, so their gap is time asleep.
    static func systemTimeAsleep() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
            - TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
    }

    /// Starts the periodic check loop. Idempotent.
    func start() {
        guard loopTask == nil, !stopped else { return }
        let interval = tickInterval
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.checkOnce()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    /// Stops the loop. Does not clear `isStalled` or notify `setStalled` — a shutting-down app
    /// has nothing left to surface the state to.
    func stop() {
        stopped = true
        loopTask?.cancel()
        loopTask = nil
    }

    /// Runs one liveness check. Exposed directly (rather than only through `start()`'s timer) so
    /// tests can drive it deterministically with an injected clock instead of waiting on real
    /// time.
    func checkOnce() async {
        let supposedToRun = await isSupposedToRun()
        guard !stopped, !Task.isCancelled else { return }
        guard supposedToRun else {
            wasSupposedToRun = false
            await clearStallIfNeeded()
            return
        }
        if !wasSupposedToRun {
            wasSupposedToRun = true
            supposedToRunSince = now()
        }

        let lastStart = await lastCycleStart()
        guard !stopped, !Task.isCancelled else { return }
        // Sampled after the last await, so a sleep while this tick was suspended is counted.
        let asleep = timeAsleep()
        let slept = max(0, asleep - lastTimeAsleep)
        lastTimeAsleep = asleep
        var reference = max(lastStart ?? createdAt, supposedToRunSince)
        if slept > 0 {
            // Move the reference past the sleep, so only silence while awake counts.
            reference = min(reference.addingTimeInterval(slept), now())
            supposedToRunSince = reference
        }
        let elapsed = now().timeIntervalSince(reference)

        guard elapsed >= staleThreshold else {
            await clearStallIfNeeded()
            return
        }

        guard !isStalled else { return }
        isStalled = true
        Logger.error(
            "Liveness watchdog: no sync cycle has started in \(Int(elapsed))s (threshold \(Int(staleThreshold))s) " +
                "— surfacing a stall and attempting one automatic restart",
            log: .sync
        )
        await setStalled(true)
        guard !stopped, !Task.isCancelled else { return }
        await attemptRestart()
    }

    private func clearStallIfNeeded() async {
        guard isStalled else { return }
        isStalled = false
        await setStalled(false)
    }
}
