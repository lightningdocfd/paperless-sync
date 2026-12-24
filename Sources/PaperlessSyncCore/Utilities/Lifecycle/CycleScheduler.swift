// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Manages cycle-delay scheduling and retry backoff logic for the sync engine.
/// Handles timing between sync cycles and exponential backoff for retries.
/// Thread-safe via actor isolation.
actor CycleScheduler {
    private var cycleDelayTask: Task<Void, Never>?
    private var cycleDelayGeneration = 0
    /// A trigger that arrived while nothing was waiting; the next wait returns immediately.
    private var triggerPending = false

    /// Waits for the next cycle signal with a given timeout.
    /// Cancels any previous cycle delay and creates a new one.
    func waitForNextCycleSignal(timeout: Duration) async {
        if triggerPending {
            triggerPending = false
            return
        }
        cycleDelayTask?.cancel()
        cycleDelayGeneration += 1
        let generation = cycleDelayGeneration

        let delayTask = Task<Void, Never> {
            try? await Task.sleep(for: timeout)
        }

        cycleDelayTask = delayTask
        await withTaskCancellationHandler {
            await delayTask.value
        } onCancel: {
            delayTask.cancel()
        }

        if cycleDelayGeneration == generation {
            cycleDelayTask = nil
        }
    }

    /// Triggers the next sync cycle by cancelling the current delay.
    func triggerSync() {
        if let cycleDelayTask {
            cycleDelayTask.cancel()
        } else {
            triggerPending = true
        }
    }

    /// Cancels any pending cycle delay task (e.g., on shutdown).
    func cancelDelay() {
        triggerPending = false
        cycleDelayTask?.cancel()
        cycleDelayTask = nil
    }

    /// Calculates exponential backoff with jitter for individual item retries.
    /// - Parameter retries: Current retry count for the item.
    /// - Returns: TimeInterval to wait before the next attempt.
    static func calculateBackoff(retries: Int) -> TimeInterval {
        let jitter = Double.random(in: 0.8...1.2)
        // 2^retries * 30 seconds * jitter, capped at 30 minutes
        return min(pow(2.0, Double(retries)) * 30 * jitter, 1800)
    }
}
