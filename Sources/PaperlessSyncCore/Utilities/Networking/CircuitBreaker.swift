// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Manages failure states and lockout logic for the SyncEngine.
/// Extracts circuit-breaking concerns to ensure independent tracking of health.
actor CircuitBreaker {
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    // Auth failure state
    private var consecutiveAuthFailures = 0
    private var authLockoutUntil: Date?
    private let authFailureThreshold = 5
    private let authLockoutDuration: TimeInterval = 300 // 5 minutes

    /// True once the "Auth failed. Sync paused." notification has been shown for the CURRENT
    /// auth outage. Every row that fails auth is left `.failed` with its retry count untouched
    /// (see `SyncEngine+Confirmation.handleAuthFailure`), so without this flag every one of
    /// those rows — and every new file added while the outage continues — notified again,
    /// independent of whether the breaker itself had tripped yet. Cleared by `recordAuthSuccess()`
    /// (a corrected token resumed uploads) and by `reset()` (a connection-settings change, or the
    /// user unpausing), so the next distinct outage still gets its own single notification.
    private var authFailureNotified = false

    // Outage hold: while the server is unreachable, new attempts wait instead of hitting the network.
    private var consecutiveOutages = 0
    private var outageHoldUntil: Date?

    // Global failure state
    private var globalConsecutiveFailures = 0
    private let globalFailureThreshold = 20

    /// Resets auth failure counter upon successful authentication/upload.
    func recordAuthSuccess() {
        consecutiveAuthFailures = 0
        authLockoutUntil = nil
        authFailureNotified = false
    }

    /// Returns `true` exactly once per auth outage: the first call after the outage began (or
    /// after the last `recordAuthSuccess()`/`reset()`) returns `true` and every subsequent call
    /// returns `false` until the outage is cleared. Callers use this to gate the user-facing
    /// "Auth failed. Sync paused." notification without touching retry semantics — `recordAuthFailure`
    /// itself is unaffected and keeps counting toward the lockout threshold.
    func shouldNotifyAuthFailure() -> Bool {
        if authFailureNotified { return false }
        authFailureNotified = true
        return true
    }

    /// Increments auth failures. Returns a tuple indicating if the breaker tripped and for how long.
    func recordAuthFailure() -> (tripped: Bool, lockoutSeconds: Int) {
        let current = now()
        if let until = authLockoutUntil, current >= until {
            authLockoutUntil = nil
            consecutiveAuthFailures = 0
        }
        consecutiveAuthFailures += 1
        if consecutiveAuthFailures >= authFailureThreshold {
            if let until = authLockoutUntil, current < until { return (false, 0) }
            authLockoutUntil = current.addingTimeInterval(authLockoutDuration)
            return (true, Int(authLockoutDuration))
        }
        return (false, 0)
    }

    /// Notes an unreachable server and returns when attempts may resume. The hold grows with each
    /// consecutive outage; calls made while a hold is active (the rest of a batch) do not grow it.
    func recordOutage(backoff: @Sendable (Int) -> TimeInterval = CycleScheduler.calculateBackoff) -> Date {
        let current = now()
        if let until = outageHoldUntil, current < until { return until }
        let until = current.addingTimeInterval(backoff(consecutiveOutages))
        consecutiveOutages += 1
        outageHoldUntil = until
        return until
    }

    /// The end of the active outage hold, or nil when attempts may go to the network.
    func outageHold() -> Date? {
        guard let until = outageHoldUntil, now() < until else { return nil }
        return until
    }

    /// Clears the outage state after the server answered.
    func recordServerReachable() {
        consecutiveOutages = 0
        outageHoldUntil = nil
    }

    /// Resets global failure counter upon a successful batch item.
    func recordGlobalSuccess() {
        globalConsecutiveFailures = 0
    }

    /// Records failures in a batch. Returns true if the global threshold was reached.
    func recordGlobalFailures(_ count: Int) -> Bool {
        globalConsecutiveFailures += count
        if globalConsecutiveFailures >= globalFailureThreshold {
            globalConsecutiveFailures = 0 // Reset counter after tripping
            return true
        }
        return false
    }

    /// Checks if the auth circuit breaker is currently open.
    /// If the lockout period has expired, it automatically resets the auth state.
    func checkAuthLockout() -> Date? {
        if let until = authLockoutUntil {
            if now() < until {
                return until
            } else {
                // Lockout expired, reset state
                authLockoutUntil = nil
                consecutiveAuthFailures = 0
                return nil
            }
        }
        return nil
    }

    /// Fully resets all circuit breaker states.
    func reset() {
        consecutiveAuthFailures = 0
        authLockoutUntil = nil
        globalConsecutiveFailures = 0
        authFailureNotified = false
        recordServerReachable()
    }
}
