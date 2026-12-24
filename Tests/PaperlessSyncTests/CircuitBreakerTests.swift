// SPDX-License-Identifier: GPL-3.0-only
import Testing

@testable import PaperlessSyncCore

struct CircuitBreakerTests {
    @Test func initialStateIsNotLockedOut() async {
        let cb = CircuitBreaker()
        #expect(await cb.checkAuthLockout() == nil)
    }

    @Test func fifthAuthFailureTripsLockout() async {
        let cb = CircuitBreaker()

        for _ in 0..<4 {
            let result = await cb.recordAuthFailure()
            #expect(!result.tripped)
        }

        let result = await cb.recordAuthFailure()
        #expect(result.tripped)
        #expect(result.lockoutSeconds == 300)
        #expect(await cb.checkAuthLockout() != nil)
    }

    @Test func globalFailureThresholdTripsAtTwenty() async {
        let cb = CircuitBreaker()
        #expect(await cb.recordGlobalFailures(19) == false)
        #expect(await cb.recordGlobalFailures(1) == true)
    }
}
