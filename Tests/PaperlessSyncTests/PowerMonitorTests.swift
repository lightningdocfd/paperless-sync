// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

/// Regression coverage for the power-state notification crash.
///
/// `NSProcessInfoPowerStateDidChange` is posted from a background dispatch queue.
/// `PowerMonitor.init` is `@MainActor`, so its Combine sink closure inherits main-actor
/// isolation; delivering it off the main queue made Swift 6's executor check trap in
/// `_dispatch_assert_queue_fail` (SIGTRAP) the first time the power state changed.
@MainActor
final class PowerMonitorTests: XCTestCase {

    /// Posting the power-state notification from a background queue must not trap.
    func testBackgroundPowerStateNotificationDoesNotTrap() async throws {
        let monitor = PowerMonitor()
        defer { monitor.stopTimer() }

        for _ in 0..<10 {
            DispatchQueue.global(qos: .userInteractive).async {
                NotificationCenter.default.post(
                    name: .NSProcessInfoPowerStateDidChange,
                    object: ProcessInfo.processInfo
                )
            }
        }

        // Let the background posts drain through the publisher and back onto main.
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(monitor.isLowPowerMode, ProcessInfo.processInfo.isLowPowerModeEnabled)
    }
}
