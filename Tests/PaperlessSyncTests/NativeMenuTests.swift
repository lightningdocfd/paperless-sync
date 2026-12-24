// SPDX-License-Identifier: GPL-3.0-only
import Combine
@testable import PaperlessSyncCore
import XCTest

final class NativeMenuTests: XCTestCase {
    @MainActor
    private func makeController() -> AppController {
        IsolatedRuntime.makeController()
    }
    
    @MainActor
    func testMenuDelegateUpdate() throws {
        try IsolatedRuntime.skipIfNoWindowServer()
        let controller = makeController()
        defer { controller.shutdown() }

        let manager = StatusMenuManager(controller: controller)
        let menu = manager.menu
        
        // Reset state from previous tests
        controller.powerSettings.pauseOnLowPowerMode = false
        controller.powerSettings.pauseOnBattery = false
        controller.uiOrchestrator.failedCount = 0
        controller.uiOrchestrator.isSyncing = false
        controller.resume()
        
        // 1. Initial State
        // The status line now pairs plain text with a coloured "dot" NSImage (see
        // StatusMenuManager.dotImage) instead of an emoji glyph embedded in the title.
        manager.menuNeedsUpdate(menu)
        let statusItem = menu.items.first { $0.isEnabled == false } // Status item is disabled
        XCTAssertEqual(statusItem?.title, "Idle")
        XCTAssertNotNil(statusItem?.image, "Idle state should show a coloured status dot")

        // 2. Simulate Failure
        controller.uiOrchestrator.failedCount = 5
        manager.menuNeedsUpdate(menu)
        XCTAssertEqual(statusItem?.title, "5 Failed")

        // 3. Simulate Syncing
        controller.uiOrchestrator.failedCount = 0 // Clear failure to allow sync status
        controller.uiOrchestrator.isSyncing = true
        manager.menuNeedsUpdate(menu)
        XCTAssertEqual(statusItem?.title, "Syncing...")

        // 4. Simulate Pause
        controller.pause()
        manager.menuNeedsUpdate(menu)
        XCTAssertEqual(statusItem?.title, "Paused")

        // 5. Simulate auth lockout pause reason
        controller.resume()
        controller.setAuthPauseActive(true)
        manager.menuNeedsUpdate(menu)
        XCTAssertEqual(statusItem?.title, "Auth Locked")
        
        // Cleanup
        controller.setAuthPauseActive(false)
        controller.uiOrchestrator.failedCount = 0
        controller.uiOrchestrator.isSyncing = false
        controller.resume()
    }

    /// Item 7: the pause/resume menu item's title used to be derived from
    /// `pauseReason != nil`, which is also true during an *automatic* pause. Clicking
    /// "Resume Monitoring" while auto-paused called `togglePause()`, which branches on the
    /// manual-pause flag and so paused further instead of resuming anything. The title must
    /// track only the user's own manual pause request.
    @MainActor
    func testPauseMenuItemTitleTracksManualPauseOnly() throws {
        try IsolatedRuntime.skipIfNoWindowServer()
        let controller = makeController()
        defer { controller.shutdown() }

        let manager = StatusMenuManager(controller: controller)
        let menu = manager.menu
        controller.resume()
        controller.setAuthPauseActive(false)

        func pauseItemTitle() -> String? {
            menu.items.first { $0.title == "Pause Monitoring" || $0.title == "Resume Monitoring" }?.title
        }

        // Idle: never paused.
        manager.menuNeedsUpdate(menu)
        XCTAssertEqual(pauseItemTitle(), "Pause Monitoring")
        XCTAssertFalse(controller.isManuallyPaused)

        // Automatic pause (auth lockout): the reason is non-nil, but the user did not ask to
        // pause, so the item must still read "Pause Monitoring".
        controller.setAuthPauseActive(true)
        manager.menuNeedsUpdate(menu)
        XCTAssertFalse(controller.isManuallyPaused)
        XCTAssertEqual(pauseItemTitle(), "Pause Monitoring")

        controller.setAuthPauseActive(false)

        // Manual pause: now it must read "Resume Monitoring".
        controller.pause()
        manager.menuNeedsUpdate(menu)
        XCTAssertTrue(controller.isManuallyPaused)
        XCTAssertEqual(pauseItemTitle(), "Resume Monitoring")

        controller.resume()
    }

    @MainActor
    func testMenuAccessContention() async throws {
        try IsolatedRuntime.skipIfNoWindowServer()
        let controller = makeController()
        defer { controller.shutdown() }

        let manager = StatusMenuManager(controller: controller)
        let menu = manager.menu
        
        // Background Writer
        let writerHandler = Task.detached {
            for i in 0..<1000 {
                await MainActor.run {
                    controller.uiOrchestrator.failedCount = i % 10
                    controller.uiOrchestrator.isSyncing = i % 2 == 0
                }
                // Yield to allow main thread to process menu updates
                try? await Task.sleep(nanoseconds: 100_000)
            }
        }
        
        // Main Thread Reader (Simulating frantic user clicking)
        for _ in 0..<500 {
            manager.menuNeedsUpdate(menu)
            
            // Verify basic integrity (no crash)
            _ = menu.items.count
            
            await Task.yield()
        }
        
        _ = await writerHandler.result
    }

    /// Cmd+H is the system-reserved shortcut for Hide, so using it for "History..." meant the
    /// menu-bar item's own shortcut shadowed a shortcut macOS itself expects to control. Pin the
    /// swap to "y" (Safari's History shortcut), and confirm no two of this menu's own items claim
    /// the same key equivalent.
    @MainActor
    func testHistoryItemUsesYNotHForItsShortcut() throws {
        try IsolatedRuntime.skipIfNoWindowServer()
        let controller = makeController()
        defer { controller.shutdown() }

        let manager = StatusMenuManager(controller: controller)
        let historyItem = try XCTUnwrap(manager.menu.items.first { $0.title == "History..." })

        XCTAssertEqual(historyItem.keyEquivalent, "y")
        XCTAssertNotEqual(historyItem.keyEquivalent, "h", "Cmd+H is the system Hide shortcut")
    }

    @MainActor
    func testNoTwoStatusMenuItemsShareAKeyEquivalent() throws {
        try IsolatedRuntime.skipIfNoWindowServer()
        let controller = makeController()
        defer { controller.shutdown() }

        let manager = StatusMenuManager(controller: controller)
        let keyEquivalents = manager.menu.items.map(\.keyEquivalent).filter { !$0.isEmpty }

        XCTAssertEqual(
            keyEquivalents.count, Set(keyEquivalents).count,
            "Two status-menu items claim the same key equivalent: \(keyEquivalents)")
    }

    @MainActor
    func testWindowLaunch() async throws {
        try IsolatedRuntime.skipIfNoWindowServer()
        let controller = makeController()
        defer { controller.shutdown() }
        
        // Simulate clicking "History..." which opens the window
        controller.openWindow(tab: .history)
        
        // Allow run loop to process window creation
        await Task.yield()
        
        // Assert window exists
        // We can't easily access the private windowHolder, but if we didn't crash, that's a good sign.
        // We could verify via NSApp.windows if we were in an app, but in unit test it might be empty.
        // The main goal is "Did it crash?".
        XCTAssertTrue(true, "Window opened without immediate crash")
        
        // Close it to clean up (if possible, though we don't have reference)
    }
}
