// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Manages pause/resume state for the sync engine.
/// Encapsulates pause-state logic including power-saving pauses and user-initiated pauses.
/// Thread-safe via actor isolation.
actor PauseManager {
    private var _isPaused = false
    private var _isPausedByPower = false
    private var _isPausedByBreaker = false
    private var generation = 0

    // Pause state is observed through `AppController`/`UIOrchestrator`; this actor publishes no
    // events.

    var isPaused: Bool { _isPaused || _isPausedByBreaker }
    var isPausedByBreaker: Bool { _isPausedByBreaker }
    var isPausedByPower: Bool { _isPausedByPower }

    /// Sets the pause state (user-initiated); returns false when a newer call superseded this one.
    /// A resume runs its resets first and flips the state last, and skips the stall clear and the
    /// state change if a newer pause arrived while it awaited.
    @discardableResult
    func setPaused(
        _ paused: Bool,
        circuitBreakerReset: @escaping @Sendable () async -> Void,
        progressReporterReset: @escaping @Sendable () async -> Void,
        stallClear: (@Sendable () async -> Void)? = nil
    ) async -> Bool {
        generation += 1
        let myGeneration = generation
        guard !paused else {
            _isPaused = true
            return true
        }
        await circuitBreakerReset()
        await progressReporterReset()
        guard myGeneration == generation else { return false }
        await stallClear?()
        guard myGeneration == generation else { return false }
        _isPaused = false
        _isPausedByBreaker = false
        return true
    }

    /// Sets or clears the pause a tripped circuit breaker imposes; independent of a manual pause.
    func setPausedByBreaker(_ paused: Bool) {
        _isPausedByBreaker = paused
    }

    /// Sets pause state due to power conditions.
    func setPausedByPower(_ paused: Bool) {
        _isPausedByPower = paused
    }
}
