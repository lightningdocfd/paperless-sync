// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

/// Shared main-actor-stall measurement harness, originally written for `UIResponsivenessTests`
/// and reused by `StartupCostStressTests`. Runs an operation while a ping `Task` records main-actor
/// timestamps at a ~3ms cadence, so a genuine stall — including a *synchronous* call that blocks
/// its calling thread waiting on `DatabaseManager`'s own serial queue, which would not show up as
/// "running on a different thread" even though the SQL itself executes elsewhere — widens the gap
/// between two consecutive pings to match.

/// A thread-safe timestamp log the ping task appends to and the measurement reads back.
final class MainActorStallPingLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Date] = []
    func append(_ date: Date) {
        lock.lock(); values.append(date); lock.unlock()
    }
    func snapshot() -> [Date] {
        lock.lock(); defer { lock.unlock() }
        return values
    }
}

/// `maxStallSeconds` alone only catches one big block; a main actor that is *chronically* delayed
/// by many small hops — never one gap big enough to trip that threshold, but the ping task
/// nonetheless starved throughout — would report a small `maxStallSeconds` yet an `avgGapSeconds`
/// well above the ~3ms cadence the ping task asks for. Callers must check both.
struct MainActorStallResult {
    let totalSeconds: TimeInterval
    let maxStallSeconds: TimeInterval
    let avgGapSeconds: TimeInterval
    let longGaps: [StallGap]
}

/// Runs `operation` while a ping `Task` records main-actor timestamps at a ~3ms cadence.
@MainActor
@discardableResult
func measureMainActorStall(
    operation: () async throws -> Void
) async rethrows -> MainActorStallResult {
    let log = MainActorStallPingLog()
    let pingTask = Task { @MainActor in
        while !Task.isCancelled {
            log.append(Date())
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
    }

    let start = Date()
    try await operation()
    let total = Date().timeIntervalSince(start)
    pingTask.cancel()

    // Start and end are stamps too: work before the first suspension delays the first ping.
    let stamps = [start] + log.snapshot() + [Date()]
    var maxGap: TimeInterval = 0
    var gapCount = 0
    var gapSum: TimeInterval = 0
    for index in 1..<stamps.count {
        let gap = stamps[index].timeIntervalSince(stamps[index - 1])
        maxGap = max(maxGap, gap)
        gapSum += gap
        gapCount += 1
    }
    let avgGap = gapCount > 0 ? gapSum / Double(gapCount) : 0
    return MainActorStallResult(
        totalSeconds: total, maxStallSeconds: maxGap, avgGapSeconds: avgGap,
        longGaps: StallGap.over(0.02, in: stamps, since: start)
    )
}
