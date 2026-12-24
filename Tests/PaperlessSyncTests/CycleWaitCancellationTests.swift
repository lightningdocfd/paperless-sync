// SPDX-License-Identifier: GPL-3.0-only
import Testing

@testable import PaperlessSyncCore

struct CycleWaitCancellationTests {
    @Test func cancellingWaiterEndsCycleWaitPromptly() async {
        let scheduler = CycleScheduler()
        let waiter = Task { await scheduler.waitForNextCycleSignal(timeout: .seconds(60)) }
        try? await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        waiter.cancel()
        await waiter.value
        #expect(ContinuousClock.now - start < .seconds(5))
    }
}
