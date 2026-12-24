// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    private var stallClears = 0
    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if opened { lock.unlock(); c.resume() } else { continuation = c; lock.unlock() }
        }
    }
    func open() {
        lock.lock(); opened = true; let c = continuation; continuation = nil; lock.unlock()
        c?.resume()
    }
    func noteStallClear() { lock.lock(); stallClears += 1; lock.unlock() }
    var stallClearCount: Int { lock.lock(); defer { lock.unlock() }; return stallClears }
}

struct PauseResumeRaceTests {
    @MainActor @Test func monitorRestartIsIgnoredAfterShutdown() {
        let controller = IsolatedRuntime.makeController()
        controller.shutdown()
        controller.scheduleMonitorRestart(for: WatchConfig(paths: ["/tmp/a"], excludes: ExclusionRules().matchingKey))
        #expect(controller.monitorRestartTask == nil)
    }

    @Test func resumeSupersededByNewerPauseKeepsPausedAndSkipsStallClear() async {
        let manager = PauseManager()
        let gate = Gate()
        let resume = Task {
            await manager.setPaused(
                false,
                circuitBreakerReset: { await gate.wait() },
                progressReporterReset: {},
                stallClear: { gate.noteStallClear() }
            )
        }
        try? await Task.sleep(for: .milliseconds(50))
        let stallApplied = await manager.setPaused(true, circuitBreakerReset: {}, progressReporterReset: {})
        gate.open()
        let resumeApplied = await resume.value
        #expect(stallApplied)
        #expect(!resumeApplied)
        #expect(await manager.isPaused)
        #expect(gate.stallClearCount == 0)
    }

    @Test func uncontestedResumeClearsStallAndUnpauses() async {
        let manager = PauseManager()
        await manager.setPaused(true, circuitBreakerReset: {}, progressReporterReset: {})
        let gate = Gate()
        let applied = await manager.setPaused(
            false, circuitBreakerReset: {}, progressReporterReset: {}, stallClear: { gate.noteStallClear() })
        #expect(applied)
        #expect(!(await manager.isPaused))
        #expect(gate.stallClearCount == 1)
    }
}
