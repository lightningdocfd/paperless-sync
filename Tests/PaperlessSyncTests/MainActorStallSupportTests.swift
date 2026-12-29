// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

/// The stall probe must see main-thread work done before the operation first suspends.
final class MainActorStallSupportTests: XCTestCase {

    @MainActor
    func testFullySynchronousOperationCountsAsAStall() async {
        let result = await measureMainActorStall { usleep(200_000) }
        XCTAssertGreaterThanOrEqual(result.maxStallSeconds, 0.2)
    }

    @MainActor
    func testSynchronousWorkBeforeTheFirstSuspensionCountsAsAStall() async throws {
        let result = try await measureMainActorStall {
            usleep(200_000)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThanOrEqual(result.maxStallSeconds, 0.2)
    }
}
