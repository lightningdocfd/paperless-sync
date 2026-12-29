// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import os
import Testing

@testable import PaperlessSyncCore

/// Covers the watchdog's own-stall feedback loop and the grace window after an explained pause.
struct LivenessWatchdogGraceTests {
    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock: OSAllocatedUnfairLock<Value>
        init(_ initial: Value) { lock = OSAllocatedUnfairLock(initialState: initial) }
        var value: Value {
            get { lock.withLock { $0 } }
            set { lock.withLock { $0 = newValue } }
        }
        func advance(_ seconds: TimeInterval) where Value == Date {
            lock.withLock { $0 = $0.addingTimeInterval(seconds) }
        }
    }

    private actor Recorder {
        private(set) var transitions: [Bool] = []
        private(set) var restarts = 0
        func stalled(_ value: Bool) { transitions.append(value) }
        func restart() { restarts += 1 }
    }

    /// Models the app: its own stall feeds back into "supposed to run" unless the closure ignores it.
    @Test func ownStallDoesNotMakeItSelfClearAndRetrip() async {
        let clock = Box(Date(timeIntervalSince1970: 1_000_000))
        let ownStall = Box(false)
        let recorder = Recorder()
        let watchdog = LivenessWatchdog(
            staleThreshold: 100,
            now: { clock.value },
            lastCycleStart: { nil },
            // Mirrors AppController: the watchdog's own stall is excluded from the explanation.
            isSupposedToRun: { true },
            setStalled: { value in
                ownStall.value = value
                await recorder.stalled(value)
            },
            attemptRestart: { await recorder.restart() }
        )

        clock.advance(120)
        for _ in 0..<5 {
            await watchdog.checkOnce()
            clock.advance(30)
        }
        #expect(await recorder.transitions == [true], "a persistent wedge must stay stalled, not flap")
        #expect(await recorder.restarts == 1)
    }

    @Test func gracePeriodAfterLongPauseBeforeFirstStall() async {
        let clock = Box(Date(timeIntervalSince1970: 1_000_000))
        let supposed = Box(true)
        let lastCycle = Box<Date?>(clock.value)
        let recorder = Recorder()
        let watchdog = LivenessWatchdog(
            staleThreshold: 100,
            now: { clock.value },
            lastCycleStart: { lastCycle.value },
            isSupposedToRun: { supposed.value },
            setStalled: { value in await recorder.stalled(value) },
            attemptRestart: { await recorder.restart() }
        )

        supposed.value = false
        clock.advance(10_000)
        await watchdog.checkOnce()

        // Pause ends: lastCycleStart is hours old, but a full threshold of grace applies.
        supposed.value = true
        await watchdog.checkOnce()
        clock.advance(60)
        await watchdog.checkOnce()
        #expect(await recorder.transitions.isEmpty, "must not stall inside the grace window")

        clock.advance(45)
        await watchdog.checkOnce()
        #expect(await recorder.transitions == [true], "a loop still silent a full threshold after resuming must stall")
    }

    @Test func timeAsleepDoesNotCountAsSilence() async {
        let clock = Box(Date(timeIntervalSince1970: 1_000_000))
        let asleep = Box<TimeInterval>(0)
        let recorder = Recorder()
        let watchdog = LivenessWatchdog(
            staleThreshold: 100,
            now: { clock.value },
            timeAsleep: { asleep.value },
            lastCycleStart: { nil },
            isSupposedToRun: { true },
            setStalled: { value in await recorder.stalled(value) },
            attemptRestart: { await recorder.restart() }
        )

        clock.advance(60)
        await watchdog.checkOnce()
        clock.advance(10_000)
        asleep.value = 10_000
        await watchdog.checkOnce()
        #expect(await recorder.transitions.isEmpty, "sleep must not count as stall time")

        // 60s awake before the sleep plus 45s after it is past the threshold.
        clock.advance(45)
        await watchdog.checkOnce()
        #expect(await recorder.transitions == [true], "awake silence on both sides of a sleep must add up")

        // Sleeping again must not clear a real stall.
        clock.advance(10_000)
        asleep.value = 20_000
        await watchdog.checkOnce()
        #expect(await recorder.transitions == [true])
        #expect(await recorder.restarts == 1)
    }

    /// The Mac can sleep while a tick is suspended at either await.
    @Test(arguments: [true, false])
    func sleepDuringASuspendedTickDoesNotCountAsSilence(sleepsInLastCycleStart: Bool) async {
        let clock = Box(Date(timeIntervalSince1970: 1_000_000))
        let asleep = Box<TimeInterval>(0)
        let recorder = Recorder()
        let sleepOnce: @Sendable () -> Void = {
            guard asleep.value == 0 else { return }
            clock.advance(10_000)
            asleep.value = 10_000
        }
        let watchdog = LivenessWatchdog(
            staleThreshold: 100,
            now: { clock.value },
            timeAsleep: { asleep.value },
            lastCycleStart: {
                if sleepsInLastCycleStart { sleepOnce() }
                return nil
            },
            isSupposedToRun: {
                if !sleepsInLastCycleStart { sleepOnce() }
                return true
            },
            setStalled: { value in await recorder.stalled(value) },
            attemptRestart: { await recorder.restart() }
        )

        clock.advance(60)
        await watchdog.checkOnce()
        #expect(await recorder.transitions.isEmpty, "sleep in mid-tick must not count as stall time")
        #expect(await recorder.restarts == 0)

        // The sleep is counted once: 60s awake before it plus 45s after it trips the watchdog.
        clock.advance(45)
        await watchdog.checkOnce()
        #expect(await recorder.transitions == [true])
    }
}
