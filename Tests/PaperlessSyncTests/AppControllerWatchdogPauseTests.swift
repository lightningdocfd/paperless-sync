// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

@MainActor
final class AppControllerWatchdogPauseTests: XCTestCase {
    /// The watchdog's own stall sets `.engineStalled`; "supposed to run" must still see through it.
    func testWatchdogStallDoesNotCountAsAnExplanationForSilence() {
        let controller = IsolatedRuntime.makeController()
        XCTAssertNil(controller.pauseReasonIgnoringWatchdog(), "precondition: nothing else pauses the app")

        controller.setWatchdogStalled(true)
        XCTAssertEqual(controller.uiOrchestrator.pauseReason, .engineStalled)
        XCTAssertNil(controller.pauseReasonIgnoringWatchdog(), "own stall must not read as an explained pause")

        controller.manualPauseRequested = true
        controller.refreshPauseState()
        XCTAssertEqual(controller.pauseReasonIgnoringWatchdog(), .manual, "a real pause still explains silence")
        controller.manualPauseRequested = false
        controller.setWatchdogStalled(false)
    }
}
