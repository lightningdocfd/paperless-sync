// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import XCTest

@testable import PaperlessSyncCore

/// `applicationShouldTerminate` could spawn a second `Task` and
/// call `NSApp.reply(toApplicationShouldTerminate:)` twice if termination were requested again
/// while the first reply was still outstanding (a second Quit action, say). AppKit documents a
/// stray second reply as misuse. `AppDelegate` now guards with `isTerminationInFlight` so only
/// one shutdown/reply sequence ever runs per outstanding request.
@MainActor
final class AppDelegateTerminationTests: XCTestCase {

    /// Counts how many times `shutdownAndWait` actually runs, standing in for "how many times
    /// would NSApp.reply(toApplicationShouldTerminate:) have fired".
    private final class CountingController: AppController {
        var shutdownAndWaitCallCount = 0

        override func shutdownAndWait(timeout: Duration = .seconds(10)) async -> Bool {
            shutdownAndWaitCallCount += 1
            return await super.shutdownAndWait(timeout: timeout)
        }
    }

    func testRepeatedTerminateRequestsOnlyRunShutdownOnce() async {
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: IsolatedRuntime.temporaryDatabasePath())
        let controller = CountingController(dependencies: runtime.makeAppControllerDependencies())
        defer { controller.shutdown() }

        let delegate = AppDelegate()
        let previousProvider = AppDelegate.controllerProvider
        AppDelegate.controllerProvider = { controller }
        defer { AppDelegate.controllerProvider = previousProvider }

        // `NSApp` (the implicitly-unwrapped global) is nil until `NSApplication.shared` has been
        // accessed at least once; a bare XCTest executable never does that on its own.
        let app = NSApplication.shared
        let firstReply = delegate.applicationShouldTerminate(app)
        let secondReply = delegate.applicationShouldTerminate(app)

        XCTAssertEqual(firstReply, .terminateLater)
        XCTAssertEqual(secondReply, .terminateLater, "a second request while one is outstanding must not report terminateNow")

        for _ in 0..<50 {
            if controller.shutdownAndWaitCallCount > 0 { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(controller.shutdownAndWaitCallCount, 1, "the second, overlapping request must not start its own shutdown")
    }

    /// Pins `AppDelegate.isTerminationInFlight`, the static seam `PaperlessSyncApp.performGracefulTermination`
    /// reads to decide whether a scheduled SIGTERM termination should call `terminate()` again. Once
    /// `applicationShouldTerminate` has replied `.terminateLater` and started its shutdown `Task`,
    /// `isTerminationInFlight` must read back `true` through the static accessor — not just on the
    /// `AppDelegate` instance itself — until that `Task` finishes and clears it. This is what lets a
    /// SIGTERM racing an already-pending termination (a second SIGTERM, or one racing a manual Quit)
    /// be recognized and skip a redundant `terminate()` call.
    func testIsTerminationInFlightReflectsPendingTermination() async {
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: IsolatedRuntime.temporaryDatabasePath())
        let controller = AppController(dependencies: runtime.makeAppControllerDependencies())
        defer { controller.shutdown() }

        let delegate = AppDelegate()
        let previousProvider = AppDelegate.controllerProvider
        AppDelegate.controllerProvider = { controller }
        defer { AppDelegate.controllerProvider = previousProvider }

        let app = NSApplication.shared

        XCTAssertFalse(
            AppDelegate.isTerminationInFlight,
            "must read false before any termination has been requested"
        )

        let reply = delegate.applicationShouldTerminate(app)
        XCTAssertEqual(reply, .terminateLater)

        XCTAssertTrue(
            AppDelegate.isTerminationInFlight,
            "must read true immediately once applicationShouldTerminate has replied .terminateLater"
        )

        // The reply Task clears the flag once controller.shutdownAndWait() finishes.
        for _ in 0..<50 {
            if !AppDelegate.isTerminationInFlight { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertFalse(
            AppDelegate.isTerminationInFlight,
            "must read false again once the pending termination's shutdown/reply has completed"
        )
    }

    /// Pins the other half of the gap-1 fix: `PaperlessSyncApp.performGracefulTermination` must not call
    /// `terminate()` while `AppDelegate.isTerminationInFlight` is `true` — this is what stops a
    /// SIGTERM racing a manual Quit's still-pending `.terminateLater` reply from starting a second,
    /// overlapping shutdown/reply sequence.
    func testPerformGracefulTerminationSkipsTerminateWhileInFlight() {
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: IsolatedRuntime.temporaryDatabasePath())
        let controller = AppController(dependencies: runtime.makeAppControllerDependencies())
        defer { controller.shutdown() }

        let delegate = AppDelegate()
        let previousProvider = AppDelegate.controllerProvider
        AppDelegate.controllerProvider = { controller }
        defer { AppDelegate.controllerProvider = previousProvider }

        let app = NSApplication.shared
        _ = delegate.applicationShouldTerminate(app)
        XCTAssertTrue(AppDelegate.isTerminationInFlight, "precondition: a termination must already be in flight")

        var terminateCallCount = 0
        PaperlessSyncApp.performGracefulTermination(terminate: { terminateCallCount += 1 })

        XCTAssertEqual(
            terminateCallCount, 0,
            "must not call terminate() again while a termination is already in flight"
        )
    }
}
