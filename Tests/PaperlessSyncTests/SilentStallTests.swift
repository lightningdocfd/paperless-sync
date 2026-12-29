// SPDX-License-Identifier: GPL-3.0-only
import Combine
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// "Silent stalls": anything that leaves the app looking alive (menu bar item present,
/// status reading something like "Idle") while the background sync loop has stopped doing
/// anything.
///
/// This file provokes each silent-stall path reachable from a test and asserts both that
/// something is logged at `.error`/`.fault` and that the state `StatusMenuManager` reads
/// (`uiOrchestrator.pauseReason`) stops looking healthy.
final class SilentStallTests: XCTestCase {

    // MARK: - Breadcrumb capture

    /// Redirects the process-wide breadcrumb recorder to a private temp file for the duration of
    /// one test, mirroring the pattern `ReleaseHardeningTests.testDiagnosticsExportIncludesBreadcrumbTail`
    /// and `BreadcrumbRecorderTests` use — never touch the real
    /// `Application Support/PaperlessSync/paperlesssync_crash_trace.log` the installed app owns, and
    /// never leave the singleton pointed away from it for tests that run later in this process.
    private final class BreadcrumbCapture {
        let url: URL
        private let directory: URL

        init() {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("silent-stall-breadcrumbs-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            url = directory.appendingPathComponent("paperlesssync_crash_trace.log")
            Logger.configureBreadcrumbRecorderForTesting(url: url)
        }

        /// Flushes pending writes and returns everything recorded so far.
        func contents() -> String {
            Logger.flushBreadcrumbsForTesting()
            return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        }

        func tearDown() {
            Logger.configureBreadcrumbRecorderForTesting(url: Logger.breadcrumbLogURL())
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private var breadcrumbs: BreadcrumbCapture!

    override func setUp() {
        super.setUp()
        breadcrumbs = BreadcrumbCapture()
    }

    override func tearDown() {
        breadcrumbs.tearDown()
        breadcrumbs = nil
        super.tearDown()
    }

    // MARK: - 1. SyncEngine.start() with a closed database

    /// Before this round, `SyncEngine.start()`'s `isOpenProvider()` guard logged a `.fault` and
    /// returned, but nothing else ever learned the loop never began: `isRunning` just stayed
    /// `false` forever with no published signal anywhere. This is exactly the shape of bug the
    /// soak test found (commit 861d56c) — a test-harness instance of it, but the app itself had
    /// no way to surface "the background loop never started" either.
    func testStartWithClosedDatabaseLogsFaultAndSurfacesStall() async {
        let queue = MockQueueRepository()
        let reporter = MockProgressReporter()
        let engine = SyncEngine(
            client: MockUploadClient(),
            syncRepo: queue,
            cacheRepo: queue,
            isOpenProvider: { false },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig()),
            progressReporter: reporter
        )

        await engine.start()

        let isRunning = await engine.isRunning
        XCTAssertFalse(isRunning, "start() must not report itself running when it never entered the loop")

        // (a) something was logged at .fault
        let log = breadcrumbs.contents()
        XCTAssertTrue(log.contains("FAULT"), "a closed-database start() must log at .fault, not silently return:\n\(log)")
        XCTAssertTrue(log.contains("cannot start"), "log line should say why it refused to start:\n\(log)")

        // (b) the published state is not "healthy"
        let stalledTransitions = await reporter.recordedEngineStalledTransitions()
        XCTAssertEqual(
            stalledTransitions, [true],
            "a start() that bails before the loop begins must surface as stalled, the same way a " +
                "tripped circuit breaker already does — otherwise the status menu keeps reading whatever " +
                "it last read, looking idle and healthy, forever"
        )
    }

    /// A successful `start()` must clear any stall a previous failed attempt left set — otherwise
    /// fixing the underlying problem (e.g. the database reopening) leaves the UI stuck reporting
    /// a stall that no longer exists.
    func testSuccessfulStartClearsAPreviouslySurfacedStall() async {
        let queue = MockQueueRepository()
        let reporter = MockProgressReporter()
        let engine = SyncEngine(
            client: MockUploadClient(),
            syncRepo: queue,
            cacheRepo: queue,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig()),
            progressReporter: reporter
        )

        let task = Task { await engine.start() }
        try? await Task.sleep(for: .milliseconds(150))
        await engine.stop()
        _ = await task.value

        let transitions = await reporter.recordedEngineStalledTransitions()
        XCTAssertEqual(transitions, [false], "a database that was always open must never be reported as stalled")
    }

    // MARK: - 2. Engine restart after stop() (shutdown, then start() again)

    /// `AppController.shutdown()` cancels the sync `Task` and calls `SyncEngine.stop()`. If a
    /// later `start()` (the watchdog's own automatic-restart path, or a future re-launch flow)
    /// could not actually resume cycling, that would itself be a silent stall no amount of
    /// logging at the original `stop()` site would catch. This is a regression guard that
    /// restart genuinely works, not a bug found — it exists so a future change to `CycleScheduler`
    /// or `stop()`'s cancellation can't quietly break the watchdog's one-shot restart attempt.
    func testEngineResumesCyclingAfterStopThenStart() async {
        let queue = MockQueueRepository()
        let reporter = MockProgressReporter()
        let engine = SyncEngine(
            client: MockUploadClient(),
            syncRepo: queue,
            cacheRepo: queue,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig()),
            progressReporter: reporter
        )

        let firstRun = Task { await engine.start() }
        try? await Task.sleep(for: .milliseconds(150))
        let firstCycleStart = await engine.lastCycleStartedAt
        XCTAssertNotNil(firstCycleStart, "engine should have completed at least one cycle")

        await engine.stop()
        _ = await firstRun.value
        let runningAfterStop = await engine.isRunning
        XCTAssertFalse(runningAfterStop)

        let secondRun = Task { await engine.start() }
        try? await Task.sleep(for: .milliseconds(150))
        let runningAfterRestart = await engine.isRunning
        XCTAssertTrue(runningAfterRestart, "start() after stop() must resume the loop, not silently no-op")

        await engine.stop()
        _ = await secondRun.value
    }

    // MARK: - 3. Safe mode engaged

    /// Unlike the other scenarios here, safe mode is NOT a silent stall: `startBackgroundWork ==
    /// false` both logs at `.fault` (`AppControllerRuntimeCoordinator.startBackgroundTasks()`)
    /// AND is wired directly into `AppPauseStateEvaluator` as `.safeMode`, unconditionally, ahead
    /// of every other reason. This test documents and locks in that it stays that way.
    @MainActor
    func testSafeModeLogsFaultAndSurfacesAsPauseReason() {
        let fixture = SilentStallControllerFixture()
        let controller = fixture.makeController(startBackgroundWork: false)
        defer { controller.shutdown() }

        XCTAssertEqual(controller.uiOrchestrator.pauseReason, .safeMode)
        XCTAssertTrue(controller.uiOrchestrator.isPaused)

        let log = breadcrumbs.contents()
        XCTAssertTrue(log.contains("FAULT"), "safe mode must still log at .fault so it shows up in diagnostics:\n\(log)")
        XCTAssertTrue(log.contains("Safe mode active"))
    }

    // MARK: - 4. FSEvents stream creation failure

    /// `FileMonitor.setupEventStream()` already logs `.error` when `FSEventStreamCreate` itself
    /// fails (an OS-level failure that is not practically forceable from a test — it does not
    /// fail for any watch path a test can construct). What it did NOT do before this round: tell
    /// anyone. `isRunning` went `false` and nothing else changed, so `AppPauseStateEvaluator`
    /// never saw it — the status menu kept reading "Idle" while new files silently stopped being
    /// discovered. This test drives the same `streamCreationFailed` flag the real failure branch
    /// now sets, and proves the wiring from that flag through to a non-nil pause reason.
    @MainActor
    func testFileMonitorStreamCreationFailureSurfacesAsPauseReason() {
        let fixture = SilentStallControllerFixture()
        // Not safe mode: `.safeMode` outranks every other reason in the evaluator, which would
        // mask the very signal this test is checking.
        let controller = fixture.makeController(startBackgroundWork: true)
        defer { controller.shutdown() }

        XCTAssertNil(controller.uiOrchestrator.pauseReason, "sanity: nothing else is pausing this controller")

        fixture.monitor.streamCreationFailed = true
        // AppController observes `monitor.streamCreationFailed` and refreshes one main-actor hop later.
        let refreshed = expectation(description: "pause state refreshed")
        DispatchQueue.main.async { refreshed.fulfill() }
        wait(for: [refreshed], timeout: 2)

        XCTAssertEqual(
            controller.uiOrchestrator.pauseReason, .monitoringUnavailable,
            "a failed FSEvents stream must stop the status menu from reading as healthy"
        )
        XCTAssertTrue(controller.uiOrchestrator.isPaused)

        fixture.monitor.streamCreationFailed = false
        let recovered = expectation(description: "pause state refreshed again")
        DispatchQueue.main.async { recovered.fulfill() }
        wait(for: [recovered], timeout: 2)
        XCTAssertNil(controller.uiOrchestrator.pauseReason, "recovery must clear the reason, not leave it stuck")
    }

    /// The engine keeps cycling under these two display-only reasons, so the watchdog must stay on.
    @MainActor
    func testWatchdogStillExpectsCyclesUnderDisplayOnlyPauseReasons() {
        let fixture = SilentStallControllerFixture()
        let controller = fixture.makeController(startBackgroundWork: true)
        defer { controller.shutdown() }

        fixture.monitor.streamCreationFailed = true
        XCTAssertEqual(controller.pauseReasonIgnoringWatchdog(), .monitoringUnavailable)
        XCTAssertTrue(controller.isSyncLoopExpected())

        fixture.monitor.hasPermissionError = true
        XCTAssertEqual(controller.pauseReasonIgnoringWatchdog(), .permissionDenied)
        XCTAssertTrue(controller.isSyncLoopExpected())

        controller.pause()
        XCTAssertFalse(controller.isSyncLoopExpected())
    }

    /// Unit-level companion to the wiring test above: `AppPauseStateEvaluator` is a pure function,
    /// so this pins down the priority/behavior directly without going through Combine plumbing.
    func testEvaluatorMapsMonitoringUnavailableWhenNothingElseExplainsSilence() {
        let evaluator = AppPauseStateEvaluator()
        var context = AppPauseStateContext(
            startBackgroundWork: true,
            manualPauseRequested: false,
            authPauseActive: false,
            engineStalledActive: false,
            networkPauseReason: nil,
            pauseOnLowPowerMode: false,
            isLowPowerMode: false,
            pauseOnBattery: false,
            isOnBattery: false,
            hasPermissionError: false
        )
        context.monitoringUnavailable = true

        XCTAssertEqual(evaluator.pauseReason(for: context), .monitoringUnavailable)
    }

    // MARK: - 5. Pause always has a matching resume (network/power flap)

    /// `AppPauseStateEvaluator` is a pure function recomputed fresh on every `refreshPauseState()`
    /// call, from live inputs — there is no separate boolean that a "pause" sets and a "resume"
    /// must remember to clear. That design is what rules out "paused with no matching resume": as
    /// soon as the input (e.g. `networkPauseReason`) goes back to `nil`, the very next evaluation
    /// reflects it automatically. This test locks in that property directly.
    func testNetworkFlapClearsAutomaticallyWithNoSeparateResumeStep() {
        let evaluator = AppPauseStateEvaluator()
        let offline = AppPauseStateContext(
            startBackgroundWork: true, manualPauseRequested: false, authPauseActive: false,
            engineStalledActive: false, networkPauseReason: .offline, pauseOnLowPowerMode: false,
            isLowPowerMode: false, pauseOnBattery: false, isOnBattery: false, hasPermissionError: false
        )
        XCTAssertEqual(evaluator.pauseReason(for: offline), .networkOffline)

        var backOnline = offline
        backOnline = AppPauseStateContext(
            startBackgroundWork: true, manualPauseRequested: false, authPauseActive: false,
            engineStalledActive: false, networkPauseReason: nil, pauseOnLowPowerMode: false,
            isLowPowerMode: false, pauseOnBattery: false, isOnBattery: false, hasPermissionError: false
        )
        XCTAssertNil(evaluator.pauseReason(for: backOnline), "the network coming back must clear the pause with no extra step")
    }

    // MARK: - 6. A connection-settings change never leaves a second engine running

    /// A runtime rebuilt after a connection-settings change does not start a second engine:
    /// `AppController.syncEngine` is a `let` built once in `init`, and a settings change only calls
    /// `resetCircuitBreaker()` + `triggerSync()` on it (`PaperlessSyncRuntime.wireSyncTrigger`). This
    /// test locks in that identity.
    @MainActor
    func testConnectionSettingsChangeNeverReplacesTheSyncEngine() {
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }

        let engineBefore = controller.syncEngine
        controller.connectionSettings.syncTrigger?()
        controller.connectionSettings.apiToken = "rotated-\(UUID().uuidString)"
        controller.connectionSettings.syncTrigger?()

        XCTAssertTrue(
            engineBefore === controller.syncEngine,
            "a settings change must never construct (or strand) a second SyncEngine"
        )
    }

    // MARK: - Fixture

    /// Minimal, self-contained equivalent of `AppControllerLifecycleTests.ControllerFixture` (which
    /// is `private` to that file). Builds an in-memory database and the mocks a controller needs,
    /// without a live FSEvents monitor or network stack.
    @MainActor
    private struct SilentStallControllerFixture {
        let db: DatabaseManager
        let syncRepo: CompositeSyncRepository
        let cacheRepo: CacheRepository
        let connectionSettings: ConnectionSettings
        let syncSettings: SyncSettings
        let network: NetworkMonitor
        let power: PowerMonitor
        let notifications: NotificationManager
        let monitor: FileMonitor

        init() {
            let db = DatabaseManager(path: ":memory:")
            try? db.open()
            self.db = db
            self.syncRepo = CompositeSyncRepository(dbManager: db)
            self.cacheRepo = CacheRepository(dbManager: db)

            let permissionManager = PermissionManager()
            self.connectionSettings = ConnectionSettings(syncRepo: syncRepo)
            self.syncSettings = SyncSettings(permissionManager: permissionManager)
            self.network = NetworkMonitor(
                dependencies: NetworkMonitorDependencies(connectionSettings: connectionSettings, syncSettings: syncSettings)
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

        func makeController(startBackgroundWork: Bool) -> AppController {
            AppController(
                dependencies: AppControllerDependencies(
                    monitor: monitor,
                    db: db,
                    syncRepo: syncRepo,
                    connectionSettings: connectionSettings,
                    syncSettings: syncSettings,
                    notificationSettings: NotificationSettings(),
                    powerSettings: PowerSettings(),
                    generalSettings: GeneralSettings(),
                    networkMonitor: network,
                    powerMonitor: power,
                    notificationManager: notifications,
                    uiOrchestrator: UIOrchestrator(windowCoordinator: SilentStallMockWindowCoordinator()),
                    makeSyncEngine: { status in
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
                    },
                    startBackgroundWork: startBackgroundWork
                )
            )
        }
    }
}

private final class SilentStallMockWindowCoordinator: WindowCoordinating {
    func openMainWindow(controller: AppController) {}
    func closeMainWindow() {}
}
