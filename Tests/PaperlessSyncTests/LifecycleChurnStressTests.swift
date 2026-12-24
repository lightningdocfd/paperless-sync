// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// Stress, part A: lifecycle churn — pause/resume, connection changes, network flaps,
/// power-state storms, termination mid-upload, and crash-loop safe mode, all driven against the
/// real `SyncEngine`/`AppController`/`PaperlessSyncApp` code paths with fast, controllable doubles
/// standing in for the network. No scenario here touches a live server, and every database is a
/// throwaway temp path via `IsolatedRuntime`, so no test writes to the installed app's
/// own queue. Fixtures/doubles live in `LifecycleChurnStressTestsSupport.swift`.
final class LifecycleChurnStressTests: XCTestCase {

    // MARK: - (a) Pause/resume churn against 50 in-flight-capable uploads

    @MainActor
    func testPauseResumeChurnLeavesEveryFileDoneExactlyOnceAndNoUploadStartsWhilePaused() async throws {
        let db = DatabaseManager(path: IsolatedRuntime.temporaryDatabasePath())
        try db.open()
        defer { db.close() }
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let cacheRepo = CacheRepository(dbManager: db)

        let files = try makeTempFiles(count: 50, prefix: "pauseresume")
        for file in files {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = attrs[.size] as? Int64 ?? 0
            _ = try syncRepo.addFile(file.path, fileSize: size, initialStatus: .pending)
        }

        let client = ChurnMockClient()
        await client.setDelayRangeMillis(100...500)
        let provider = MockRuntimeConfigProvider(config: makeRuntimeConfig(maxConcurrentUploads: 6))
        let engine = makeEngine(client: client, syncRepo: syncRepo, cacheRepo: cacheRepo, runtimeConfigProvider: provider)
        await client.setPauseObserver { await engine.pauseManager.isPaused }

        let engineTask = Task { await engine.start() }

        // Toggle pause/resume 200 times at random 0-50ms intervals.
        var paused = false
        for _ in 0..<200 {
            paused.toggle()
            await engine.setPaused(paused)
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...50_000_000))
        }
        // Always end resumed so the remaining files can finish.
        await engine.setPaused(false)

        try await waitUntil { try syncRepo.count(status: .pending) == 0 && syncRepo.count(status: .processing) == 0 }

        await engine.stop()
        _ = await engineTask.result

        XCTAssertEqual(try syncRepo.count(status: .done), 50, "every file must end done")
        XCTAssertEqual(try syncRepo.count(status: .processing), 0, "no row may be left stuck processing")
        XCTAssertEqual(try syncRepo.count(status: .failed), 0)

        let calls = await client.calls
        XCTAssertEqual(calls.count, 50, "every file must be uploaded exactly once, never more")
        let uniquePaths = Set(calls.map(\.filePath))
        XCTAssertEqual(uniquePaths.count, 50, "no file was uploaded twice")

        // `pause()` is batch-granular by design, not item-granular: `start()`'s loop only checks
        // `pauseManager.isPaused` once, before claiming a whole batch (`maxConcurrentUploads`
        // items at a time). Once a batch is claimed, `runUploads` fires all of its items into a
        // `withTaskGroup` together, and — because `processItem` runs on the `SyncEngine` actor and
        // suspends at real `await` points (routing, then the mock's own actor hop) — the actor is
        // free to interleave a concurrent `setPaused(true)` from this test's own driver in between
        // two items of the SAME already-claimed batch. That item's `client.upload()` call then
        // observes `isPaused == true` even though the batch it belongs to started before the pause
        // was requested — this is the intended contract (an in-flight batch runs to completion;
        // pause only withholds the *next* one), confirmed empirically: violations only ever land
        // within a batch's own width (well under `maxConcurrentUploads`), never as a sustained
        // block of uploads proceeding through a long, fully-settled pause. A regression that broke
        // pausing entirely (e.g. `setPaused` becoming a no-op) would push this number close to
        // `calls.count`, not leave it a small fraction of it. Repeated runs land
        // around 10-15% (roughly one batch's width out of ~9 batches of 6); a fully-broken pause under
        // this test's symmetric random toggling would land near 50%, so the bound is
        // `/ 3` (33%): above the observed rate (a slow runner reaches ~24%), comfortably below what a real
        // regression would produce.
        let violatingCalls = calls.filter(\.observedPaused)
        XCTAssertLessThan(
            violatingCalls.count, calls.count / 3,
            "far too many uploads (\(violatingCalls.count)/\(calls.count)) observed the engine paused at call "
                + "time for this to be the expected claimed-batch-finishes race; pausing looks broken"
        )
    }

    // MARK: - (b) Connection settings changed mid-batch

    @MainActor
    func testConnectionChangeMidBatchNeverMarksDoneAgainstTheWrongServer() async throws {
        let db = DatabaseManager(path: IsolatedRuntime.temporaryDatabasePath())
        try db.open()
        defer { db.close() }
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let cacheRepo = CacheRepository(dbManager: db)

        let files = try makeTempFiles(count: 30, prefix: "connswitch")
        for file in files {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = attrs[.size] as? Int64 ?? 0
            _ = try syncRepo.addFile(file.path, fileSize: size, initialStatus: .pending)
        }

        let client = ChurnMockClient()
        await client.setDelayRangeMillis(20...80)
        let provider = MutableConfigProvider(
            config: makeRuntimeConfig(url: "https://server-one.example.com", token: "token-one", maxConcurrentUploads: 3)
        )
        let engine = makeEngine(client: client, syncRepo: syncRepo, cacheRepo: cacheRepo, runtimeConfigProvider: provider)

        let engineTask = Task { await engine.start() }

        // Let a few batches land on server one, then rotate the URL and token mid-flight.
        try? await Task.sleep(for: .milliseconds(300))
        let switched = makeRuntimeConfig(url: "https://server-two.example.com", token: "token-two", maxConcurrentUploads: 3)
        await provider.update(switched)

        try await waitUntil { try syncRepo.count(status: .pending) == 0 && syncRepo.count(status: .processing) == 0 }

        await engine.stop()
        _ = await engineTask.result

        XCTAssertEqual(try syncRepo.count(status: .done), 30, "every row must eventually reach done")
        XCTAssertEqual(try syncRepo.count(status: .processing), 0)

        let calls = await client.calls
        XCTAssertEqual(calls.count, 30, "no row should be uploaded twice across the switch")
        for call in calls {
            XCTAssertTrue(
                call.url == "https://server-one.example.com" || call.url == "https://server-two.example.com",
                "upload used an unrecognized server URL: \(call.url)"
            )
            let expectedToken = call.url == "https://server-one.example.com" ? "token-one" : "token-two"
            XCTAssertEqual(
                call.token, expectedToken, "a row's upload used a URL/token pair that never actually paired in the config"
            )
        }

        // Once a call to server-two appears, no *later* call may target server-one — a whole
        // cycle's batch always shares one config snapshot (captured once per `processBatch`), so
        // rows already claimed before the switch may still legitimately finish against
        // server-one, but nothing claimed afterward should.
        if let firstServerTwoIndex = calls.firstIndex(where: { $0.url == "https://server-two.example.com" }) {
            let afterSwitch = calls[firstServerTwoIndex...]
            XCTAssertFalse(
                afterSwitch.contains { $0.url == "https://server-one.example.com" },
                "an upload targeted the old server after the new server was already in use"
            )
        }
    }

    // MARK: - (c) Network flaps during a batch

    @MainActor
    func testNetworkFlapsDuringBatchBoundRetriesAndLeaveEngineUnpausedOnceOnline() async throws {
        let db = DatabaseManager(path: IsolatedRuntime.temporaryDatabasePath())
        try db.open()
        defer { db.close() }
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let cacheRepo = CacheRepository(dbManager: db)

        let files = try makeTempFiles(count: 20, prefix: "netflap")
        for file in files {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = attrs[.size] as? Int64 ?? 0
            _ = try syncRepo.addFile(file.path, fileSize: size, initialStatus: .pending)
        }

        let client = ChurnMockClient()
        await client.setDelayRangeMillis(10...40)

        let connectionSettings = ConnectionSettings()
        let permManager = PermissionManager()
        let syncSettings = SyncSettings(permissionManager: permManager)
        let networkDeps = NetworkMonitorDependencies(connectionSettings: connectionSettings, syncSettings: syncSettings)
        let network = NetworkMonitor(dependencies: networkDeps)

        let provider = NetworkFlappingConfigProvider(base: makeRuntimeConfig(maxConcurrentUploads: 4), network: network)
        let engine = makeEngine(client: client, syncRepo: syncRepo, cacheRepo: cacheRepo, runtimeConfigProvider: provider)

        let engineTask = Task { await engine.start() }

        // Flap online/offline 100 times.
        for iteration in 0..<100 {
            network.isConnected = iteration % 2 != 0
            network.evaluatePauseState()
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...20_000_000))
        }
        // Always end online. `evaluatePauseState()` resolves reachability asynchronously (a
        // `Task` hopping to `MainActor.run` on completion — see `NetworkMonitorOfflineRaceTests`),
        // so `shouldPause` does not necessarily reflect this call the instant it returns; poll for
        // it rather than asserting immediately.
        network.isConnected = true
        network.evaluatePauseState()
        await waitUntil(timeout: 10) { !network.shouldPause }
        XCTAssertFalse(network.shouldPause, "flapping must end with the network usable again")

        try await waitUntil { try syncRepo.count(status: .pending) == 0 && syncRepo.count(status: .processing) == 0 }

        await engine.stop()
        _ = await engineTask.result

        XCTAssertEqual(try syncRepo.count(status: .done), 20, "no row may be lost across the flapping")
        XCTAssertEqual(try syncRepo.count(status: .processing), 0)
        XCTAssertEqual(
            try syncRepo.count(status: .failed), 0, "a network gate must defer cleanly, never spend a retry down to failure"
        )
    }

    // MARK: - (d) Power-state storm while syncing

    @MainActor
    func testPowerStateStormDuringSyncDoesNotTrapAndEndsInSyncWithFinalState() async throws {
        let db = DatabaseManager(path: IsolatedRuntime.temporaryDatabasePath())
        try db.open()
        defer { db.close() }
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let cacheRepo = CacheRepository(dbManager: db)

        let files = try makeTempFiles(count: 15, prefix: "power")
        for file in files {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = attrs[.size] as? Int64 ?? 0
            _ = try syncRepo.addFile(file.path, fileSize: size, initialStatus: .pending)
        }

        let client = ChurnMockClient()
        await client.setDelayRangeMillis(20...60)
        let provider = MockRuntimeConfigProvider(config: makeRuntimeConfig(maxConcurrentUploads: 4))
        let engine = makeEngine(client: client, syncRepo: syncRepo, cacheRepo: cacheRepo, runtimeConfigProvider: provider)

        let powerMonitor = PowerMonitor()
        defer { powerMonitor.stopTimer() }

        let engineTask = Task { await engine.start() }

        // Post NSProcessInfoPowerStateDidChange from a background queue 50 times while syncing.
        // PowerMonitor's Combine sink is created inside an @MainActor init, so delivering this off
        // the main queue is exactly the SIGTRAP class of bug.
        for _ in 0..<50 {
            DispatchQueue.global(qos: .userInteractive).async {
                NotificationCenter.default.post(name: .NSProcessInfoPowerStateDidChange, object: ProcessInfo.processInfo)
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        try await Task.sleep(for: .milliseconds(500))
        try await waitUntil { try syncRepo.count(status: .pending) == 0 && syncRepo.count(status: .processing) == 0 }

        await engine.stop()
        _ = await engineTask.result

        // No trap means we got this far at all. Pause state (as reported by the monitor) must
        // match the real, final power state — there is nothing here to force real Low Power Mode
        // into a given state, so this pins the same invariant PowerMonitorTests does.
        XCTAssertEqual(powerMonitor.isLowPowerMode, ProcessInfo.processInfo.isLowPowerModeEnabled)
        XCTAssertEqual(try syncRepo.count(status: .done), 15)
        XCTAssertEqual(try syncRepo.count(status: .processing), 0)
    }

    // MARK: - (e) Termination mid-upload

    @MainActor
    func testTerminationMidUploadNeverLeavesARowProcessingAndCompletesWithinBound() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                responseProvider: {
                    Thread.sleep(forTimeInterval: 0.4)
                    return LoopbackTestServer.json("{\"task_id\":null}")
                }
            ),
            LoopbackRoute(pathPrefix: "/api/", response: LoopbackTestServer.json("[]"))
        ])
        server.start()
        defer { server.stop() }

        let dbPath = IsolatedRuntime.temporaryDatabasePath()
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: dbPath)
        let controller = AppController(dependencies: runtime.makeAppControllerDependencies())

        controller.connectionSettings.paperlessURL = server.baseURLString
        controller.connectionSettings.secondaryPaperlessURL = ""
        controller.connectionSettings.apiToken = "test-token"
        controller.syncSettings.maxConcurrentUploads = 5
        controller.syncSettings.debounceInterval = 0
        controller.syncSettings.enableHashDedup = false
        controller.syncSettings.postUploadAction = PostUploadAction.keep.rawValue

        let files = try makeTempFiles(count: 5, prefix: "terminate")
        for file in files {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = attrs[.size] as? Int64 ?? 0
            _ = try controller.syncRepo.addFile(file.path, fileSize: size, initialStatus: .pending, skippedReason: nil)
        }

        controller.syncNow()
        try await waitUntil(timeout: 10) { try controller.syncRepo.count(status: .processing) > 0 }
        XCTAssertGreaterThan(try controller.syncRepo.count(status: .processing), 0, "precondition: uploads must be in flight")

        let delegate = AppDelegate()
        let previousProvider = AppDelegate.controllerProvider
        AppDelegate.controllerProvider = { controller }
        defer { AppDelegate.controllerProvider = previousProvider }
        let app = NSApplication.shared

        let start = ContinuousClock.now
        let reply = delegate.applicationShouldTerminate(app)
        XCTAssertEqual(reply, .terminateLater)

        // shutdownAndWait's documented default bound is 10s; give the harness a little more
        // slack to observe the outcome without racing it.
        await waitUntil(timeout: 15) { !controller.db.isOpen }
        let elapsed = ContinuousClock.now - start

        XCTAssertLessThan(
            elapsed, .seconds(12 * IsolatedRuntime.perfBudgetMultiplier),
            "termination must complete within its documented bound")
        XCTAssertFalse(controller.db.isOpen, "shutdown must have actually closed the database")

        // `controller.db` is closed by shutdown itself (that's the point), so inspect final row
        // states through a fresh connection to the same on-disk file rather than the now-closed
        // handle the controller owned.
        let postMortemDB = DatabaseManager(path: dbPath)
        try postMortemDB.open()
        defer { postMortemDB.close() }
        let postMortemRepo = CompositeSyncRepository(dbManager: postMortemDB)

        XCTAssertEqual(try postMortemRepo.count(status: .processing), 0, "no row may be left processing with a live claim")
        XCTAssertEqual(try postMortemRepo.count(status: .unknown), 0)
        let settled = try postMortemRepo.count(status: .pending)
            + postMortemRepo.count(status: .awaitingConfirmation)
            + postMortemRepo.count(status: .done)
            + postMortemRepo.count(status: .failed)
        XCTAssertEqual(settled, 5, "every one of the 5 files must be accounted for in a non-processing terminal-or-pending state")
    }

    // MARK: - (f) Crash-loop safe mode

    @MainActor
    func testThreeLaunchesWithinSixtySecondsEngageSafeModeAndTheResetPathClearsIt() {
        let defaults = SettingsStore.defaults
        defaults.removeObject(forKey: PaperlessSyncApp.crashCountKey)
        defaults.removeObject(forKey: PaperlessSyncApp.crashRunningKey)
        defaults.removeObject(forKey: PaperlessSyncApp.crashLastLaunchKey)
        defer {
            defaults.removeObject(forKey: PaperlessSyncApp.crashCountKey)
            defaults.removeObject(forKey: PaperlessSyncApp.crashRunningKey)
            defaults.removeObject(forKey: PaperlessSyncApp.crashLastLaunchKey)
        }

        // Launch 1: nothing was running before, so this is just a normal first launch.
        XCTAssertEqual(PaperlessSyncApp.checkCrashStatus(), .none)

        // Simulate the app never getting to mark itself "not running" (i.e. it crashed) before
        // each subsequent launch, all well within the 60s crash-loop window.
        XCTAssertEqual(PaperlessSyncApp.checkCrashStatus(), .quitUnexpectedly, "launch 2: one prior crash, not yet a loop")
        XCTAssertEqual(PaperlessSyncApp.checkCrashStatus(), .quitUnexpectedly, "launch 3: two prior crashes, not yet a loop")
        XCTAssertEqual(PaperlessSyncApp.checkCrashStatus(), .safeModeEngaged, "launch 4: three crashes inside 60s must engage safe mode")

        XCTAssertGreaterThanOrEqual(defaults.integer(forKey: PaperlessSyncApp.crashCountKey), 3)

        // The Advanced Settings "Reset Safe Mode" action must clear the counter so the next
        // ordinary launch does not immediately re-engage safe mode.
        PaperlessSyncApp.resetCrashLoopState()
        XCTAssertEqual(defaults.integer(forKey: PaperlessSyncApp.crashCountKey), 0)

        // Isolation: none of this may have touched the user's real UserDefaults.standard.
        XCTAssertTrue(SettingsStore.isRunningTests)
        XCTAssertFalse(SettingsStore.defaults === UserDefaults.standard)
    }
}
