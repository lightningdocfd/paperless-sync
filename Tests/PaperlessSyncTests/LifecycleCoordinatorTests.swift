// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Tests for LifecycleCoordinator startup/shutdown/sleep maintenance paths.
@MainActor
final class LifecycleCoordinatorTests: XCTestCase {

    // MARK: - Helpers

    private struct CoordinatorFixture {
        let coordinator: LifecycleCoordinator
        let db: DatabaseManager
        let syncRepo: CompositeSyncRepository
    }

    private func makeCoordinator() -> CoordinatorFixture {
        let db = DatabaseManager(path: ":memory:")
        try? db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let permissionManager = PermissionManager()
        let syncSettings = SyncSettings(permissionManager: permissionManager)
        let notificationManager = NotificationManager()

        let coordinator = LifecycleCoordinator(
            dbManager: db,
            syncRepo: syncRepo,
            syncSettings: syncSettings,
            notificationManager: notificationManager
        )
        return CoordinatorFixture(coordinator: coordinator, db: db, syncRepo: syncRepo)
    }

    // MARK: - Startup

    func testPerformStartupMaintenance_completesWithoutThrowing() async {
        let coordinator = makeCoordinator().coordinator
        // Should not throw or crash
        await coordinator.performStartupMaintenance()
    }

    func testPerformStartupMaintenance_resetsStuckItems() async throws {
        let fixture = makeCoordinator()
        let (coordinator, syncRepo) = (fixture.coordinator, fixture.syncRepo)
        // Insert a stuck processing item
        _ = try syncRepo.addFile("/tmp/stuck.pdf", fileSize: 100, initialStatus: .processing)
        await coordinator.performStartupMaintenance()
        // After reset, no items should remain in processing
        let count = try syncRepo.count(status: .processing)
        XCTAssertEqual(count, 0, "Stuck processing items should be reset on startup")
    }

    // MARK: - Shutdown

    func testPerformShutdownMaintenance_completesWithoutThrowing() {
        let coordinator = makeCoordinator().coordinator
        coordinator.performShutdownMaintenance()
    }

    func testPerformShutdownMaintenance_updatesLastRunTime() {
        let db = DatabaseManager(path: ":memory:")
        try? db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let isolatedDefaults = UserDefaults(suiteName: TestDefaults.suiteName("lifecycle")) ?? .standard
        let permissionManager = PermissionManager(defaults: isolatedDefaults)
        let syncSettings = SyncSettings(permissionManager: permissionManager)
        let coordinator = LifecycleCoordinator(
            dbManager: db,
            syncRepo: syncRepo,
            syncSettings: syncSettings,
            notificationManager: NotificationManager()
        )
        let before = Date()
        coordinator.performShutdownMaintenance()
        // lastRunTime is stored with a 5 s safety margin on the SyncSettings instance passed to the coordinator
        XCTAssertGreaterThanOrEqual(syncSettings.lastRunTime, before.addingTimeInterval(-5))
    }

    // MARK: - Sleep

    func testPerformSleepMaintenance_completesWithoutThrowing() {
        let coordinator = makeCoordinator().coordinator
        coordinator.performSleepMaintenance()
    }

    // MARK: - Sequential lifecycle

    func testFullLifecycle_startupThenShutdown_doesNotCrash() async {
        let coordinator = makeCoordinator().coordinator
        await coordinator.performStartupMaintenance()
        coordinator.performShutdownMaintenance()
    }
}
