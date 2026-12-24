// SPDX-License-Identifier: GPL-3.0-only
import Testing

@testable import PaperlessSyncCore

struct RetryPolicyTests {
    @Test(arguments: [
        (0, 0, true), (0, 1, true),
        (3, 0, false), (3, 2, false), (3, 3, true), (3, 4, true),
        (10, 3, false), (10, 10, true)
    ])
    func terminalWhenRetriesReachMax(maxRetries: Int, retries: Int, expected: Bool) {
        #expect(RetryPolicy(maxRetries: maxRetries).isTerminal(retries: retries) == expected)
    }

    @Test func negativeMaxRetriesClampsToZero() {
        #expect(RetryPolicy(maxRetries: -5).maxRetries == 0)
    }

    @Test func maxRetriesAllowsNPlusOneAttempts() {
        let policy = RetryPolicy(maxRetries: 2)
        // Attempts 1..3 run with retries 0..2; only the third failure is final.
        let finals = (0...2).map { policy.isTerminal(retries: $0) }
        #expect(finals == [false, false, true])
    }
}
