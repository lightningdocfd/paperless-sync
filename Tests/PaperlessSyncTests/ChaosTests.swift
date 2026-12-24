// SPDX-License-Identifier: GPL-3.0-only
import Observation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

final class ChaosTests: XCTestCase {
    /// Static so the non-isolated test bodies can hop to the main actor without sending `self`
    /// (an `XCTestCase` is not `Sendable`) across the isolation boundary.
    @MainActor
    private static func makeController() -> AppController {
        IsolatedRuntime.makeController()
    }

    @MainActor
    private func makeController() -> AppController {
        ChaosTests.makeController()
    }

    func testAppControllerConcurrency() async {
        let controller = await MainActor.run { ChaosTests.makeController() }
        defer {
            Task { @MainActor in
                controller.shutdown()
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<50 {
                group.addTask {
                    _ = await controller.uiOrchestrator.pendingCount
                }
            }
        }
    }
    
    @MainActor
    func testNotificationFlood() async {
        let controller = makeController()
        defer { controller.shutdown() }
        
        let orchestrator = controller.uiOrchestrator
        var tokens: [ObservationToken] = []
        for _ in 0..<50 {
            tokens.append(observeChanges({ orchestrator.pendingCount }, onChange: { _ in }))
            tokens.append(observeChanges({ orchestrator.isSyncing }, onChange: { _ in }))
        }
        defer { tokens.forEach { $0.cancel() } }
        
        for i in 0..<1000 {
            controller.uiOrchestrator.pendingCount = i
            controller.uiOrchestrator.isSyncing.toggle()
            
            if i % 100 == 0 {
                await Task.yield()
            }
        }
    }
    
    @MainActor
    func testAppControllerRefreshStress() async {
        let controller = makeController()
        defer { controller.shutdown() }

        for _ in 0..<100 {
            controller.refreshState()
            await Task.yield()
        }
    }
    
    func testDatabaseUIContention() async {
        let controller = await MainActor.run { ChaosTests.makeController() }
        let syncRepo = await MainActor.run { controller.syncRepo }
        defer {
            Task { @MainActor in
                controller.shutdown()
            }
        }
        
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 0..<500 {
                    _ = try? syncRepo.addFile(
                        "/path/to/chaos/\(i)", fileSize: 0, initialStatus: .pending, skippedReason: nil
                    )
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            }
            
            // Hops to the main actor per iteration rather than isolating the whole child task, so
            // the refreshes still interleave with the concurrent writer above.
            group.addTask {
                for _ in 0..<500 {
                    await MainActor.run { controller.refreshState() }
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            }
        }
    }
}
