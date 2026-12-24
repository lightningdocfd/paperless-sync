// SPDX-License-Identifier: GPL-3.0-only
import Combine
@testable import PaperlessSyncCore
import XCTest

final class LifecycleStressTests: XCTestCase {
    @MainActor
    private func makeController() -> AppController {
        IsolatedRuntime.makeController()
    }
    
    @MainActor
    func testStartupRaceCondition() async throws {
        let controller = makeController()
        defer { controller.shutdown() }

        let readTask = Task { @MainActor in
            let start = Date()
            var iterations = 0
            while Date().timeIntervalSince(start) < 5.0 {
                let paused = controller.uiOrchestrator.isPaused
                let syncing = controller.uiOrchestrator.isSyncing
                _ = controller.uiOrchestrator.pendingCount
                _ = controller.uiOrchestrator.failedCount
                _ = controller.uiOrchestrator.uploadProgress
                _ = controller.generalSettings.showMenuBarBadge
                
                let icon: String = {
                    if paused { return "pause.circle" }
                    if syncing { return "arrow.triangle.2.circlepath" }
                    return "doc.text.viewfinder"
                }()
                
                let text: String = {
                    if paused { return "Paused" }
                    if syncing { return "Syncing..." }
                    return "Idle"
                }()
                
                _ = icon
                _ = text
                
                iterations += 1
                try? await Task.sleep(nanoseconds: 1_000_000) // 1ms sleep to yield
            }
            return iterations
        }
        
        let interactionTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            
            controller.syncNow()
            
            try? await Task.sleep(nanoseconds: 500_000_000)
            controller.togglePause()
            
            try? await Task.sleep(nanoseconds: 500_000_000)
            controller.togglePause()
        }
        
        let readCycles = await readTask.value
        await interactionTask.value

        XCTAssertGreaterThan(readCycles, 100, "the UI read loop must keep running while the controller is toggled")
        let resumeDeadline = Date().addingTimeInterval(5)
        while controller.uiOrchestrator.isPaused, Date() < resumeDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let reason = String(describing: controller.uiOrchestrator.pauseReason)
        XCTAssertFalse(controller.uiOrchestrator.isPaused, "two pause toggles must leave the controller resumed: \(reason)")
        XCTAssertGreaterThanOrEqual(controller.uiOrchestrator.pendingCount, 0)
    }
}
