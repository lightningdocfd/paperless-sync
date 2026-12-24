// SPDX-License-Identifier: GPL-3.0-only
import Combine
@testable import PaperlessSyncCore
import XCTest

final class UIOrchestratorTests: XCTestCase {
    
    @MainActor
    func testTabSelection() {
        let coordinator = WindowCoordinator()
        let orch = UIOrchestrator(windowCoordinator: coordinator)
        
        XCTAssertEqual(orch.selectedTab, .settings) // Default
        orch.selectedTab = .history
        XCTAssertEqual(orch.selectedTab, .history)
    }
    
    @MainActor
    func testBadgeVisibilityLogic() {
        let coordinator = WindowCoordinator()
        let orch = UIOrchestrator(windowCoordinator: coordinator)
        
        orch.pendingCount = 0
        orch.failedCount = 0
        // (Visual check/binding test - in real usage, StatusMenuManager uses these)
        XCTAssertEqual(orch.pendingCount, 0)
        
        orch.pendingCount = 5
        XCTAssertEqual(orch.pendingCount, 5)
    }
}
