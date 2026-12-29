// SPDX-License-Identifier: GPL-3.0-only
import Observation
@testable import PaperlessSyncCore
import Synchronization
import XCTest

final class MockWindowCoordinator: WindowCoordinating {
    func openMainWindow(controller: AppController) {}
    func closeMainWindow() {}
}

final class AppControllerLifecycleTests: XCTestCase {
    func testPauseEvaluatorAppliesPriorityOrder() {
        let evaluator = AppPauseStateEvaluator()

        let reason = evaluator.pauseReason(for: AppPauseStateContext(
            startBackgroundWork: true,
            manualPauseRequested: true,
            authPauseActive: true,
            engineStalledActive: true,
            networkPauseReason: .offline,
            pauseOnLowPowerMode: true,
            isLowPowerMode: true,
            pauseOnBattery: true,
            isOnBattery: true,
            hasPermissionError: true
        ))

        XCTAssertEqual(reason, .manual)
    }

    /// Item 15: a distinct .locationPermissionNotDetermined network pause reason must surface as
    /// its own AppPauseReason, not collapse into .restrictedNetwork (the two need different UI
    /// copy — grant Location access vs. switch networks).
    func testPauseEvaluatorMapsLocationPermissionNotDetermined() {
        let evaluator = AppPauseStateEvaluator()

        let reason = evaluator.pauseReason(for: AppPauseStateContext(
            startBackgroundWork: true,
            manualPauseRequested: false,
            authPauseActive: false,
            engineStalledActive: false,
            networkPauseReason: .locationPermissionNotDetermined,
            pauseOnLowPowerMode: false,
            isLowPowerMode: false,
            pauseOnBattery: false,
            isOnBattery: false,
            hasPermissionError: false
        ))

        XCTAssertEqual(reason, .locationPermissionNotDetermined)
    }

    func testPauseEvaluatorFallsBackToPermissionErrorLast() {
        let evaluator = AppPauseStateEvaluator()

        let reason = evaluator.pauseReason(for: AppPauseStateContext(
            startBackgroundWork: true,
            manualPauseRequested: false,
            authPauseActive: false,
            engineStalledActive: false,
            networkPauseReason: nil,
            pauseOnLowPowerMode: false,
            isLowPowerMode: true,
            pauseOnBattery: false,
            isOnBattery: true,
            hasPermissionError: true
        ))

        XCTAssertEqual(reason, .permissionDenied)
    }

    /// The collaborators an `AppController` needs, built once so `makeController` reads as the
    /// wiring it is testing rather than as fixture construction.
    @MainActor
    private struct ControllerFixture {
        let db: DatabaseManager
        let syncRepo: CompositeSyncRepository
        let cacheRepo: CacheRepository
        let connectionSettings: ConnectionSettings
        let syncSettings: SyncSettings
        let network: NetworkMonitor
        let power: PowerMonitor
        let notifications: NotificationManager
        let monitor: FileMonitor

        init(permissionManager: PermissionManager) {
            let db = DatabaseManager(path: ":memory:")
            try? db.open()
            self.db = db
            self.syncRepo = CompositeSyncRepository(dbManager: db)
            self.cacheRepo = CacheRepository(dbManager: db)

            let initialSyncRepo = CompositeSyncRepository(dbManager: DatabaseManager(path: ":memory:"))
            self.connectionSettings = ConnectionSettings(syncRepo: initialSyncRepo)
            self.syncSettings = SyncSettings(permissionManager: permissionManager)
            self.network = NetworkMonitor(
                dependencies: NetworkMonitorDependencies(
                    connectionSettings: connectionSettings, syncSettings: syncSettings
                )
            )
            self.power = PowerMonitor()
            self.notifications = NotificationManager()
            self.monitor = FileMonitor(dependencies: FileMonitorDependencies(
                syncSettings: syncSettings,
                syncRepo: syncRepo,
                permissionManager: permissionManager,
                fileScanner: FileScanner()
            ))
        }

        func makeSyncEngine(status: SyncStatus) -> SyncEngine {
            SyncEngine(
                client: PaperlessClient(tokenStore: connectionSettings),
                syncRepo: syncRepo,
                cacheRepo: cacheRepo,
                isOpenProvider: { [db] in db.isOpen },
                notifier: notifications,
                runtimeConfigProvider: DefaultSyncRuntimeConfigProvider(
                    dependencies: SyncRuntimeConfigProviderDependencies(
                        connectionSettings: connectionSettings,
                        syncSettings: syncSettings,
                        notificationSettings: NotificationSettings(),
                        powerSettings: PowerSettings(),
                        generalSettings: GeneralSettings(),
                        networkMonitor: network,
                        powerMonitor: power
                    )
                ),
                progressReporter: AppControllerProgressReporter(
                    dependencies: SyncProgressReporterDependencies(status: status)
                )
            )
        }
    }

    @MainActor
    private func makeController(
        startBackgroundWork: Bool = true, permissionManager: PermissionManager = PermissionManager()
    ) -> AppController {
        let fixture = ControllerFixture(permissionManager: permissionManager)
        let uiOrchestrator = UIOrchestrator(windowCoordinator: MockWindowCoordinator())

        return AppController(
            dependencies: AppControllerDependencies(
                monitor: fixture.monitor,
                db: fixture.db,
                syncRepo: fixture.syncRepo,
                connectionSettings: fixture.connectionSettings,
                syncSettings: fixture.syncSettings,
                notificationSettings: NotificationSettings(),
                powerSettings: PowerSettings(),
                generalSettings: GeneralSettings(),
                networkMonitor: fixture.network,
                powerMonitor: fixture.power,
                notificationManager: fixture.notifications,
                uiOrchestrator: uiOrchestrator,
                makeSyncEngine: { status in fixture.makeSyncEngine(status: status) },
                startBackgroundWork: startBackgroundWork
            )
        )
    }

    @MainActor
    func testSafeModeStartsPausedWithExplicitReason() {
        let controller = makeController(startBackgroundWork: false)
        defer { controller.shutdown() }

        XCTAssertTrue(controller.isSafeModeEnabled)
        XCTAssertTrue(controller.uiOrchestrator.isPaused)
        XCTAssertEqual(controller.uiOrchestrator.pauseReason, .safeMode)
    }

    @MainActor
    func testShutdownRemovesLifecycleObserversAndClosesDatabase() async {
        let controller = makeController()

        controller.shutdown()

        for _ in 0..<50 {
            if !controller.db.isOpen { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertFalse(controller.db.isOpen)
    }

    @MainActor
    func testShutdownCancelsPendingMonitorRestart() {
        let controller = makeController()
        controller.scheduleMonitorRestart(for: WatchConfig(paths: ["/tmp/a"], excludes: ExclusionRules().matchingKey))
        let pending = controller.monitorRestartTask

        controller.shutdown()

        XCTAssertEqual(pending?.isCancelled, true, "a restart queued before quit must not start FSEvents during teardown")
    }

    @MainActor
    func testSyncSettingsPersistAndClampAfterInit() {
        let suite = "com.paperlesssync.macos.tests.persist-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SyncSettings(permissionManager: PermissionManager(), defaults: defaults)

        settings.maxRetries = 7
        settings.skipDuplicates = false
        settings.maxRetries = 99

        XCTAssertEqual(defaults.integer(forKey: SyncSettings.Keys.maxRetries), 20)
        XCTAssertEqual(defaults.object(forKey: SyncSettings.Keys.skipDuplicates) as? Bool, false)
    }

    @MainActor
    func testAuthPauseReasonOverridesDisplayedState() {
        let controller = makeController()
        defer { controller.shutdown() }

        controller.powerSettings.pauseOnLowPowerMode = false
        controller.powerSettings.pauseOnBattery = false
        controller.setAuthPauseActive(true)
        XCTAssertTrue(controller.uiOrchestrator.isPaused)
        XCTAssertEqual(controller.uiOrchestrator.pauseReason, .authLockout)

        controller.setAuthPauseActive(false)
        XCTAssertFalse(controller.uiOrchestrator.isPaused)
        XCTAssertNil(controller.uiOrchestrator.pauseReason)
    }

    @MainActor
    func testWorkspaceSleepHandlerIsSafeToInvoke() {
        let controller = makeController()
        defer { controller.shutdown() }

        controller.handleWorkspaceSleep()
    }

    func testDatabaseManagerTransactionalHelpersPreserveBatchWrites() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let cacheRepo = CacheRepository(dbManager: db)

        let added = try syncRepo.addFilesWithStatus([
            ScannedFile(path: "/tmp/a.pdf", size: 100, status: .pending, hash: "hash-a"),
            ScannedFile(path: "/tmp/b.pdf", size: 200, status: .pending, hash: "hash-b")
        ])

        XCTAssertEqual(added, 2)
        XCTAssertEqual(try syncRepo.count(status: .pending), 2)

        try cacheRepo.replaceRemoteManifest(checksums: ["sum-a": 10, "sum-b": 11])
        XCTAssertTrue(cacheRepo.isChecksumRemote("sum-a"))
    }

    /// Item 2: views read `controller.uiOrchestrator.<property>`, so a view body that reads
    /// `pauseReason` through the controller must be invalidated when the orchestrator mutates it.
    @MainActor
    func testUIOrchestratorChangesInvalidateViewsReadingThroughController() {
        let controller = makeController()
        defer { controller.shutdown() }

        let fired = Mutex(false)
        withObservationTracking {
            _ = controller.uiOrchestrator.pauseReason
        } onChange: {
            fired.withLock { $0 = true }
        }

        controller.uiOrchestrator.pauseReason = .manual

        XCTAssertTrue(fired.withLock { $0 }, "mutating uiOrchestrator must invalidate a view reading it through AppController")
    }

    /// Paperless Sync is not sandboxed, so the permission-denied
    /// pause reason must not mention sandbox access.
    func testPermissionDeniedDetailTextDoesNotMentionSandbox() {
        XCTAssertFalse(AppPauseReason.permissionDenied.detailText.localizedCaseInsensitiveContains("sandbox"))
    }

    /// Item 6: `refreshState()` used to run its four synchronous DatabaseManager reads inline
    /// inside a `Task {}` that inherited @MainActor isolation from its @MainActor call site,
    /// blocking the main thread on the DB queue. It now hops off-main via `Task.detached` for
    /// the reads and only touches `self`/`uiOrchestrator` for the final assignment. This pins
    /// the end-to-end behavior: counts by status must still reach `uiOrchestrator` correctly.
    @MainActor
    func testRefreshStatePopulatesCountsByStatus() async throws {
        let controller = makeController()
        defer { controller.shutdown() }

        _ = try controller.syncRepo.addFilesWithStatus([
            ScannedFile(path: "/tmp/pending-a.pdf", size: 10, status: .pending, hash: "hash-pending-a"),
            ScannedFile(path: "/tmp/pending-b.pdf", size: 10, status: .pending, hash: "hash-pending-b"),
            ScannedFile(path: "/tmp/failed-a.pdf", size: 10, status: .failed, hash: "hash-failed-a"),
            ScannedFile(path: "/tmp/awaiting-a.pdf", size: 10, status: .awaitingConfirmation, hash: "hash-awaiting-a")
        ], bypassDebounce: true)

        controller.refreshState()

        for _ in 0..<50 {
            if controller.uiOrchestrator.pendingCount == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(controller.uiOrchestrator.pendingCount, 2)
        XCTAssertEqual(controller.uiOrchestrator.failedCount, 1)
        XCTAssertEqual(controller.uiOrchestrator.awaitingConfirmationCount, 1)
    }

    /// Item 8: `pause()` and `resume()` used to each spawn an independent unstructured `Task`
    /// with no ordering guarantee between them, so a rapid pause -> resume could land as
    /// resume -> pause. Calling them back-to-back many times must always leave the sync
    /// engine's pause state matching the last call, never the second-to-last.
    @MainActor
    func testPauseThenResumeAlwaysEndsUpResumed() async {
        // Background work is disabled so the sync engine's own cycle loop (which can call
        // setPaused(true) on repeated stalls, against fake unreachable dependencies here) cannot
        // interfere with what this test is isolating: ordering between explicit pause()/resume().
        let controller = makeController(startBackgroundWork: false)
        defer { controller.shutdown() }

        for _ in 0..<100 {
            controller.pause()
            controller.resume()
        }
        await controller.waitForPendingPauseStateChanges()

        let isPaused = await controller.syncEngine.pauseManager.isPaused
        XCTAssertFalse(isPaused, "pause() immediately followed by resume() must end up resumed")
    }

    @MainActor
    func testResumeThenPauseAlwaysEndsUpPaused() async {
        let controller = makeController(startBackgroundWork: false)
        defer { controller.shutdown() }

        for _ in 0..<100 {
            controller.resume()
            controller.pause()
        }
        await controller.waitForPendingPauseStateChanges()

        let isPaused = await controller.syncEngine.pauseManager.isPaused
        XCTAssertTrue(isPaused, "resume() immediately followed by pause() must end up paused")
    }

    /// Item 3: `applicationShouldTerminate` awaits `shutdownAndWait()` before replying, so the
    /// database must actually be closed by the time it returns (not merely "shutdown started").
    @MainActor
    func testShutdownAndWaitClosesDatabaseBeforeReturning() async {
        let controller = makeController()

        let completedInTime = await controller.shutdownAndWait(timeout: .seconds(5))

        XCTAssertTrue(completedInTime)
        XCTAssertFalse(controller.db.isOpen)
    }

    /// A second, concurrent caller (there is normally only one, but the guard in `shutdown()`
    /// means a caller other than the first must still observe completion) should also see the
    /// database closed rather than returning early because `shutdown()` no-op'd.
    @MainActor
    func testShutdownAndWaitAfterShutdownAlreadyInFlightStillWaits() async {
        let controller = makeController()
        controller.shutdown()

        let completedInTime = await controller.shutdownAndWait(timeout: .seconds(5))

        XCTAssertTrue(completedInTime)
        XCTAssertFalse(controller.db.isOpen)
    }

    /// `withTaskGroup` cannot return until every child finishes, and
    /// `await task.value` has no cancellation checkpoint — so racing a hung shutdown task inside
    /// a task group did not actually bound anything; the group, and therefore the caller, still
    /// blocked forever. `awaitWithTimeout` must return once the timeout elapses even though the
    /// raced task never completes (this stub never resumes its continuation, by construction).
    @MainActor
    func testAwaitWithTimeoutReturnsFalseWhenTaskNeverCompletes() async {
        // A long sleep stands in for a hung shutdown — far longer than the timeout below, and
        // cleanly cancellable at the end of the test (unlike a deliberately-never-resumed
        // continuation, which would trip the Swift runtime's leaked-continuation diagnostic).
        let hungTask = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(3600))
        }
        defer { hungTask.cancel() }

        let start = ContinuousClock.now
        let completedInTime = await AppController.awaitWithTimeout(hungTask, timeout: .milliseconds(200))
        let elapsed = ContinuousClock.now - start

        XCTAssertFalse(completedInTime, "a task that never completes must not be reported as finished in time")
        XCTAssertLessThan(elapsed, .seconds(2), "must return promptly at the timeout, not block on the hung task")
    }
}

extension AppControllerLifecycleTests {
    /// Removing an unavailable folder leaves the watch paths unchanged, yet must still restart the monitor.
    @MainActor
    func testRemovingAnUnavailableWatchFolderRestartsTheMonitor() async throws {
        let suite = "com.paperlesssync.macos.tests.unavailable-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let permissionManager = PermissionManager(defaults: defaults)
        let controller = makeController(permissionManager: permissionManager)
        defer { controller.shutdown() }
        let folder = "/Volumes/unmounted-\(UUID().uuidString)"
        let refused = folder + "/old.pdf"
        let capacity = controller.syncRepo.notifications.capacity

        permissionManager.unavailableFolders = [folder]
        capacity.remember(refused: [refused])
        // Lets the debounced restart for the unavailable folder run.
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(capacity.wasRefused(refused), "an unavailable folder keeps its refused files")

        controller.syncSettings.removeWatchPath(folder)
        let deadline = Date().addingTimeInterval(5)
        while capacity.wasRefused(refused), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(capacity.wasRefused(refused))
    }
}
