// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
import XCTest

@testable import PaperlessSyncCore

private func makeTestEngine(
    queue: MockQueueRepository = MockQueueRepository(),
    client: any PaperlessUploading = MockUploadClient(),
    config: SyncRuntimeConfig = makeTestRuntimeConfig(),
    reporter: MockProgressReporter = MockProgressReporter()
) -> SyncEngine {
    SyncEngine(
        client: client, syncRepo: queue, cacheRepo: queue, isOpenProvider: { true },
        notifier: MockNotifier(), runtimeConfigProvider: MockRuntimeConfigProvider(config: config),
        progressReporter: reporter
    )
}

private func waitUntilTrue(_ timeout: TimeInterval = 5, _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// Breaker-trip pause recovery, the cycle wakeup, and the stale force-sync flag.
struct BreakerPauseAndCycleTests {
    private func trip(_ engine: SyncEngine) async {
        await engine.recordCycleOutcome(
            failedCount: 25, successCount: 0, syncCfg: makeTestRuntimeConfig(), notifMode: .both)
    }

    @Test func connectionEditClearsABreakerTripPause() async {
        let reporter = MockProgressReporter()
        let engine = makeTestEngine(reporter: reporter)
        await trip(engine)
        #expect(await engine.pauseManager.isPaused)

        await engine.resetCircuitBreaker()

        #expect(await engine.pauseManager.isPaused == false)
        #expect(await reporter.recordedEngineStalledTransitions().last == false)
    }

    @Test func connectionEditLeavesAManualPauseInPlace() async {
        let engine = makeTestEngine()
        await engine.setPaused(true)
        await trip(engine)

        await engine.resetCircuitBreaker()

        #expect(await engine.pauseManager.isPaused)
    }

    @Test func forceSyncClearsABreakerTripPause() async {
        let engine = makeTestEngine()
        await trip(engine)
        await engine.forceSync()
        #expect(await engine.pauseManager.isPaused == false)
    }

    @Test func forceSyncDoesNotOverrideAManualPause() async {
        let engine = makeTestEngine()
        await engine.setPaused(true)
        await engine.forceSync()
        #expect(await engine.pauseManager.isPaused)
        #expect(await engine.forceNextSync == false)
    }

    @Test func manualResumeStillClearsABreakerTripPause() async {
        let engine = makeTestEngine()
        await trip(engine)
        await engine.setPaused(false)
        #expect(await engine.pauseManager.isPaused == false)
    }

    @Test func triggerWhileNoWaiterIsNotLost() async {
        let scheduler = CycleScheduler()
        await scheduler.triggerSync()
        let start = ContinuousClock.now
        await scheduler.waitForNextCycleSignal(timeout: .seconds(5))
        #expect(ContinuousClock.now - start < .milliseconds(500))
    }

    @Test func aTriggerIsConsumedByExactlyOneWait() async {
        let scheduler = CycleScheduler()
        await scheduler.triggerSync()
        await scheduler.waitForNextCycleSignal(timeout: .seconds(5))
        let start = ContinuousClock.now
        await scheduler.waitForNextCycleSignal(timeout: .milliseconds(300))
        #expect(ContinuousClock.now - start >= .milliseconds(250))
    }

    @Test func forceSyncDoesNotSurviveAPauseResumeCycle() async {
        let config = makeTestRuntimeConfig(pauseOnBattery: true, isOnBattery: true)
        let engine = makeTestEngine(config: config)
        await engine.forceSync()
        await engine.setPaused(true)
        await engine.setPaused(false)

        await engine.runOneBatchForTesting()

        #expect(await engine.pauseManager.isPausedByPower, "the stale force flag must not bypass the battery gate")
    }
}

/// Session bookkeeping and shutdown timing on a live (isolated) runtime.
@MainActor
final class SessionLifecycleTests: XCTestCase {
    private func makeRuntimeController(startBackgroundWork: Bool) -> (PaperlessSyncRuntime, AppController) {
        IsolatedRuntime.defaults.removeObject(forKey: "watchFolderBookmarks")
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: IsolatedRuntime.temporaryDatabasePath())
        let controller = AppController(
            dependencies: runtime.makeAppControllerDependencies(startBackgroundWork: startBackgroundWork))
        return (runtime, controller)
    }

    func testSafeModeSessionDoesNotAdvanceLastRunTime() async {
        let (runtime, controller) = makeRuntimeController(startBackgroundWork: false)
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        runtime.syncSettings.lastRunTime = old

        await controller.shutdownAndWait(timeout: .seconds(5))

        XCTAssertEqual(runtime.syncSettings.lastRunTime, old)
    }

    func testQuitBeforeTheScanCompletesDoesNotAdvanceLastRunTime() async {
        let (runtime, controller) = makeRuntimeController(startBackgroundWork: true)
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        runtime.syncSettings.lastRunTime = old

        await controller.shutdownAndWait(timeout: .seconds(5))

        XCTAssertEqual(runtime.syncSettings.lastRunTime, old)
    }

    private func makeLifecycle() -> (LifecycleCoordinator, SyncSettings) {
        let db = DatabaseManager(path: ":memory:")
        try? db.open()
        let defaults = UserDefaults(suiteName: TestDefaults.suiteName("b2")) ?? .standard
        let settings = SyncSettings(permissionManager: PermissionManager(defaults: defaults))
        let lifecycle = LifecycleCoordinator(
            dbManager: db, syncRepo: CompositeSyncRepository(dbManager: db), syncSettings: settings,
            notificationManager: NotificationManager())
        return (lifecycle, settings)
    }

    func testCompletedScanLetsLastRunTimeAdvance() {
        let (lifecycle, settings) = makeLifecycle()
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        settings.lastRunTime = old
        lifecycle.sessionScannedAllRoots = false

        lifecycle.recordRunTime()
        XCTAssertEqual(settings.lastRunTime, old)

        lifecycle.sessionScannedAllRoots = true
        lifecycle.recordRunTime()
        XCTAssertGreaterThan(settings.lastRunTime, old)
    }

    func testCleanScanRecordsLastRunTimeWithSafetyMarginBeforeQuit() {
        let (lifecycle, settings) = makeLifecycle()
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        settings.lastRunTime = old
        lifecycle.sessionScannedAllRoots = true

        let quit = Date()
        lifecycle.recordRunTime()
        let after = Date()

        XCTAssertGreaterThan(settings.lastRunTime, old)
        XCTAssertGreaterThanOrEqual(settings.lastRunTime, quit.addingTimeInterval(-5))
        XCTAssertLessThanOrEqual(settings.lastRunTime, after.addingTimeInterval(-5), "quit-latency events must stay inside the next scan")
    }

    func testUncommittedMonitorEventsHoldLastRunTimeAtSessionStart() async throws {
        let (lifecycle, settings) = makeLifecycle()
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        settings.lastRunTime = old
        lifecycle.hasUncommittedMonitorEvents = { true }
        try await Task.sleep(for: .milliseconds(100))
        let quit = Date()

        lifecycle.recordRunTime()

        XCTAssertGreaterThan(settings.lastRunTime, old, "the clean scan still covers everything before the session")
        XCTAssertLessThan(settings.lastRunTime, quit.addingTimeInterval(-0.05), "discarded events must stay inside the next scan")
    }

    func testQueueRefusalKeepsLastRunTime() {
        let db = DatabaseManager(path: ":memory:")
        try? db.open()
        let repo = CompositeSyncRepository(dbManager: db)
        let defaults = UserDefaults(suiteName: TestDefaults.suiteName("b2")) ?? .standard
        let settings = SyncSettings(permissionManager: PermissionManager(defaults: defaults))
        let lifecycle = LifecycleCoordinator(
            dbManager: db, syncRepo: repo, syncSettings: settings, notificationManager: NotificationManager())
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        settings.lastRunTime = old
        _ = repo.notifications.capacity.noteRefusal()

        lifecycle.recordRunTime()

        XCTAssertEqual(settings.lastRunTime, old, "files the full queue refused must stay inside the next scan")
    }

    func testClosedDatabaseSessionDoesNotAdvanceLastRunTime() async {
        let missing = NSTemporaryDirectory() + "no-such-dir-\(UUID().uuidString)/paperlesssync.db"
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: missing)
        let controller = AppController(dependencies: runtime.makeAppControllerDependencies())
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        runtime.syncSettings.lastRunTime = old

        await controller.shutdownAndWait(timeout: .seconds(5))

        XCTAssertEqual(runtime.syncSettings.lastRunTime, old)
    }

    func testShutdownTimeoutIsIndependentOfABusyDatabaseQueue() async throws {
        let (_, controller) = makeRuntimeController(startBackgroundWork: false)
        let db = controller.db
        let held = expectation(description: "queue held")
        // A plain dispatch thread, so the blocked queue never occupies a cooperative-pool thread
        // (a 3-core runner would otherwise starve the shutdown timeout's own timer).
        DispatchQueue.global().async {
            db.queue.sync {
                held.fulfill()
                Thread.sleep(forTimeInterval: 6)
            }
        }
        await fulfillment(of: [held], timeout: 5)

        let start = ContinuousClock.now
        let finished = await controller.shutdownAndWait(timeout: .seconds(1))
        let elapsed = ContinuousClock.now - start

        XCTAssertFalse(finished)
        XCTAssertLessThan(elapsed, .milliseconds(4500))
        try await Task.sleep(for: .seconds(6))
    }
}

/// Upload stub that parks until cancelled, recording the cancellation.
private actor ParkedUploadClient: PaperlessUploading {
    private(set) var entered = false
    private(set) var cancelled = false

    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {}
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    func fetchRemoteTags(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    nonisolated func computeSHA256(url: URL) throws -> String { try ChecksumUtility.computeSHA256(url: url) }
    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool { false }
    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState { .unknown }
    func upload(
        filePath: String, routing: SyncRoutingDecision, uploadConfig: UploadConfig, timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt {
        entered = true
        do { try await Task.sleep(for: .seconds(60)) } catch {
            cancelled = true
            throw error
        }
        return UploadReceipt(taskID: "t", confirmation: .confirmed(documentID: 1))
    }
}

struct WatchdogRestartAndReplaceTests {
    @Test func watchdogRestartIsRefusedWhileALoopIsRunning() async {
        let engine = makeTestEngine()
        let loop = Task { await engine.start() }
        #expect(await waitUntilTrue { await engine.isRunning })

        #expect(await engine.restartFromWatchdog() == false)
        #expect(await engine.restartBlockedReason() != nil)

        await engine.stop()
        loop.cancel()
        await loop.value
    }

    @Test func stopCancelsAWatchdogStartedLoopMidUpload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("b2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: file)
        let queue = MockQueueRepository()
        queue.items = [makePendingQueueItem(path: file.path)]
        let client = ParkedUploadClient()
        let engine = makeTestEngine(queue: queue, client: client)

        #expect(await engine.restartFromWatchdog())
        #expect(await waitUntilTrue { await client.entered })

        await engine.stop()

        #expect(await waitUntilTrue(2) { await client.cancelled }, "shutdown must cancel the watchdog-started loop's upload")
    }

    @Test func databaseReplacedDropsSnapshotState() async {
        let engine = makeTestEngine()
        await engine.markSnapshotFreshForTesting()
        #expect(await engine.snapshotNeedsRefresh == false)

        await engine.databaseReplaced()

        #expect(await engine.snapshotNeedsRefresh)
        #expect(await engine.lastSnapshotURL == nil)
    }

    @Test func databaseReplacedReturnsProcessingRowsToPendingAndClearsManifest() async throws {
        let db = DatabaseManager(path: IsolatedRuntime.temporaryDatabasePath())
        try db.open()
        let repo = CompositeSyncRepository(dbManager: db)
        let cache = CacheRepository(dbManager: db)
        _ = try repo.addFile("/tmp/b2-a.pdf", fileSize: 4, initialStatus: .pending, skippedReason: nil)
        let claimed = try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 5)
        #expect(claimed.count == 1)
        let engine = SyncEngine(
            client: MockUploadClient(), syncRepo: repo, cacheRepo: cache, isOpenProvider: { true },
            notifier: MockNotifier(), runtimeConfigProvider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig()),
            progressReporter: MockProgressReporter())
        try cache.replaceRemoteManifest(checksums: ["abc": 1])
        #expect(cache.isChecksumRemote("abc"))

        await engine.databaseReplaced()

        #expect(try repo.count(status: .processing) == 0)
        #expect(try repo.count(status: .pending) == 1)
        #expect(cache.isChecksumRemote("abc") == false)
    }

    @Test func databaseReplacedIsRefusedWhileAnUploadIsInFlight() async {
        let engine = makeTestEngine()
        await engine.markSnapshotFreshForTesting()
        await engine.addActiveUploadForTesting(7)

        await engine.databaseReplaced()

        #expect(await engine.snapshotNeedsRefresh == false, "state must be left alone when uploads are still in flight")
    }

    @Test func restartedEngineKeepsTheBreakerStallVisible() async {
        let reporter = MockProgressReporter()
        let engine = makeTestEngine(reporter: reporter)
        await engine.recordCycleOutcome(
            failedCount: 25, successCount: 0, syncCfg: makeTestRuntimeConfig(), notifMode: .both)
        await engine.stop()

        let loop = Task { await engine.start() }
        #expect(await waitUntilTrue { await engine.isRunning })

        #expect(await reporter.recordedEngineStalledTransitions().last == true)
        await engine.stop()
        loop.cancel()
        await loop.value
    }
}

@MainActor
final class StartupOrderingTests: XCTestCase {
    func testEngineStartDoesNotWaitForStartupHousekeeping() async throws {
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: IsolatedRuntime.temporaryDatabasePath())
        let lifecycle = LifecycleCoordinator(
            dbManager: runtime.db, syncRepo: runtime.syncRepo, syncSettings: runtime.syncSettings,
            notificationManager: runtime.notificationManager)
        let engine = makeTestEngine()
        let coordinator = AppControllerRuntimeCoordinator(
            startBackgroundWork: true, monitor: runtime.monitor, syncEngine: engine,
            uiOrchestrator: runtime.uiOrchestrator, lifecycleCoordinator: lifecycle,
            syncSettings: runtime.syncSettings)
        coordinator.startupHousekeeping = { try? await Task.sleep(for: .seconds(8)) }

        let task = coordinator.startBackgroundTasks(livenessWatchdog: nil)
        defer { task?.cancel() }

        let started = await waitUntilTrue(4) { await engine.isRunning }
        XCTAssertTrue(started, "the engine must start while housekeeping is still running")
        await engine.stop()
    }
}
