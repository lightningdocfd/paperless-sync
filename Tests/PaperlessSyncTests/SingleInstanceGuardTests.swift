// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

/// Pins the pure decision helper behind the single-instance guard in `PaperlessSyncApp.init()` — a
/// login item plus a manual `open -n` (or `swift run` alongside the installed app) would
/// otherwise run two FSEvents monitors and two `SyncEngine`s against the same SQLite queue and
/// Keychain vault. Tests the decision logic only, not `NSRunningApplication` itself.
struct SingleInstanceGuardTests {
    @Test func nilBundleIDNeverYields() {
        // `swift run` / `swift test` processes have no bundle identifier; the guard must be a
        // no-op there even if (implausibly) other pids were passed in.
        #expect(!PaperlessSyncApp.shouldYieldToRunningInstance(bundleID: nil, others: [999], selfPid: 1))
    }

    @Test func noOtherInstancesRunningDoesNotYield() {
        #expect(!PaperlessSyncApp.shouldYieldToRunningInstance(bundleID: "com.paperlesssync.macos", others: [], selfPid: 42))
    }

    @Test func onlySelfInRunningListDoesNotYield() {
        // `NSRunningApplication.runningApplications(withBundleIdentifier:)` includes the calling
        // process itself; that alone must not count as "another instance."
        #expect(!PaperlessSyncApp.shouldYieldToRunningInstance(bundleID: "com.paperlesssync.macos", others: [42], selfPid: 42))
    }

    @Test func anotherRunningInstanceYields() {
        #expect(PaperlessSyncApp.shouldYieldToRunningInstance(bundleID: "com.paperlesssync.macos", others: [42, 99], selfPid: 42))
    }

    @Test func multipleOtherInstancesStillYields() {
        #expect(PaperlessSyncApp.shouldYieldToRunningInstance(bundleID: "com.paperlesssync.macos", others: [100, 200, 300], selfPid: 42))
    }
}
