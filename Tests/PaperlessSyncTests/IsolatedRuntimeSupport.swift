// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Builds live runtimes for the stress and menu tests without touching the user's own database.
///
/// `PaperlessSyncRuntime.makeLive()` defaults to the real `Application Support/PaperlessSync/paperlesssync.db`.
/// Tests that queued synthetic paths through it were writing into the installed app's queue, which
/// then spent every sync cycle failing to upload files that never existed — enough failures to trip
/// the app's own failure handling. Every live runtime a test builds goes through here instead.
enum IsolatedRuntime {

    /// `StatusMenuManager` creates a real `NSStatusBar.system` status item, which requires a live
    /// WindowServer session. On a hosted CI runner without one, touching it aborts the process
    /// with SIGABRT inside `CGSConnectionByID` rather than raising a catchable Swift error, so the
    /// only option is to skip before constructing `StatusMenuManager` at all. Runs (and stays
    /// enabled) on a real Mac with a logged-in session.
    static func skipIfNoWindowServer() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["CI"] != nil,
            "StatusMenuManager needs a WindowServer session that this CI runner does not provide"
        )
    }

    /// Scales a wall-clock performance budget for hosted CI hardware, which is markedly slower
    /// and noisier than a developer Mac. Set by `PAPERLESSSYNC_PERF_BUDGET_MULTIPLIER` in the CI
    /// workflows; defaults to 1 (no change) everywhere else, so the budget stays tight locally.
    static var perfBudgetMultiplier: Double {
        guard
            let raw = ProcessInfo.processInfo.environment["PAPERLESSSYNC_PERF_BUDGET_MULTIPLIER"],
            let value = Double(raw), value > 0
        else { return 1 }
        return value
    }

    /// One directory per process, under the system temporary directory so it is reaped for us.
    /// Nothing deletes it mid-run: several test classes share it, and a live runtime can still hold
    /// its database open when an individual class finishes.
    private static let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("PaperlessSyncTests-\(UUID().uuidString)")

    static func temporaryDatabasePath() -> String {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("\(UUID().uuidString).db").path
    }

    /// Every `PaperlessSyncRuntime` ever handed out by `makeController()`, kept alive for the rest of
    /// the test process. `SyncEngine`'s `isOpenProvider` closure captures the runtime `[weak
    /// self]` (harmless in the real app, where `PaperlessSyncApp` holds `runtime` as a `let` property
    /// for its entire lifetime — see `PaperlessSyncApp.swift`). Without something else retaining it,
    /// the local `runtime` below goes out of scope the moment this function returns, so
    /// `isOpenProvider()` silently and permanently returns `false` and `SyncEngine.start()`'s
    /// `guard isOpenProvider() else { return }` bails out before ever setting `isRunning = true`
    /// — the engine's automatic background cycle loop never runs a single iteration, with no
    /// error surfaced anywhere (`db.isOpen`, checked independently through `controller.db`, still
    /// reads `true`, so this is easy to miss). `SoakTests` is the first test to actually let the
    /// automatic loop run unattended for an extended period rather than driving cycles directly
    /// via `runOneBatchForTesting()`/`processBatch(cycleID:)`, which is what surfaced this.
    @MainActor
    private static var retainedRuntimes: [PaperlessSyncRuntime] = []

    @MainActor
    static func makeController() -> AppController {
        // A restore in an earlier test must not bound this one's scans.
        SettingsStore.defaults.removeObject(forKey: "restoreRescanPriorCutoff")
        return makeControllerKeepingRestoreBound()
    }

    /// A second launch: the restore bound an earlier controller saved stays in the defaults.
    @MainActor
    static func makeControllerKeepingRestoreBound() -> AppController {
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: temporaryDatabasePath())
        retainedRuntimes.append(runtime)
        return AppController(dependencies: runtime.makeAppControllerDependencies())
    }

    /// The preferences domain a test may write to. Never `UserDefaults.standard`.
    static var defaults: UserDefaults { SettingsStore.defaults }

    /// The Keychain a test may write to. Never the service holding the user's real credentials.
    static var keychain: KeychainManager { .standard }
}

/// Guards the `UserDefaults` and Keychain isolation.
///
/// A test process must not read or write the user's own preferences domain, and must not touch the
/// Keychain service holding their live Paperless credentials — `ConnectionVaultStorageTests` deletes
/// and rewrites the vault item, which would destroy a real token and password. `SettingsStore`
/// redirects both stores for a test process; if that redirection is ever removed or bypassed, these
/// tests fail here rather than silently in the user's own data.
final class SettingsStoreIsolationTests: XCTestCase {

    func testTheTestProcessIsDetectedAsATestProcess() {
        XCTAssertTrue(
            SettingsStore.isRunningTests,
            "Test-process detection is what redirects both stores; without it every isolation below is void"
        )
    }

    func testDefaultsAreNotTheStandardDomain() {
        XCTAssertFalse(
            SettingsStore.defaults === UserDefaults.standard,
            "A test must never persist into the user's own preferences domain"
        )
        // `UserDefaults(suiteName:)` hands back a fresh object each call and `==` is identity, so
        // the suite is identified by where a write lands rather than by comparing instances.
        let probeKey = "isolationProbe-\(UUID().uuidString)"
        SettingsStore.defaults.set(true, forKey: probeKey)
        defer { SettingsStore.defaults.removeObject(forKey: probeKey) }
        XCTAssertEqual(
            UserDefaults(suiteName: SettingsStore.testDefaultsSuiteName)?.bool(forKey: probeKey), true,
            "Settings should be backed by the dedicated test suite"
        )
        XCTAssertNil(
            UserDefaults.standard.object(forKey: probeKey),
            "A test write must not be visible in the user's own preferences domain"
        )
    }

    func testKeychainServiceIsNotTheProductionService() {
        XCTAssertNotEqual(
            KeychainManager.standard.service, SettingsStore.productionKeychainService,
            "A test must never operate on the Keychain service holding the user's real credentials"
        )
        XCTAssertEqual(KeychainManager.standard.service, SettingsStore.testKeychainService)
    }

    /// The vault key is the same *account* name in both services — isolation comes from the service,
    /// so a test writing "connectionVault" must land in the test service, not the production one.
    func testVaultWritesLandInTheTestKeychainService() throws {
        let key = "isolationProbe-\(UUID().uuidString)"
        try KeychainManager.standard.save(key: key, value: "probe")
        defer { KeychainManager.standard.delete(key: key) }

        XCTAssertEqual(KeychainManager.standard.read(key: key), "probe")
        XCTAssertNil(
            KeychainManager(service: SettingsStore.productionKeychainService).read(key: key),
            "A value written by a test must not be visible in the production Keychain service"
        )
    }

    @MainActor
    func testSettingsObjectsAreNotBackedByStandardDefaults() {
        let settings: [SettingsBase] = [
            GeneralSettings(),
            NotificationSettings(),
            PowerSettings(),
            SyncSettings(permissionManager: PermissionManager()),
            ConnectionSettings(syncRepo: nil)
        ]
        for object in settings {
            XCTAssertFalse(
                object.defaults === UserDefaults.standard,
                "\(type(of: object)) built in a test is writing to the user's own preferences"
            )
        }
    }

    /// The injected overrides must actually be honoured, so a test that wants a throwaway domain of
    /// its own is not silently sharing the process-wide suite.
    @MainActor
    func testInjectedOverridesAreHonoured() {
        let suite = UserDefaults(suiteName: "com.paperlesssync.macos.tests.injected")
        defer { UserDefaults().removePersistentDomain(forName: "com.paperlesssync.macos.tests.injected") }
        XCTAssertTrue(GeneralSettings(defaults: suite ?? .standard).defaults === suite)
        XCTAssertEqual(KeychainManager(service: "com.paperlesssync.macos.tests.injected").service,
                       "com.paperlesssync.macos.tests.injected")
    }
}

/// Guards the isolation itself: if `makeLive` ever stops honouring the override, these tests fail
/// here rather than silently in the user's queue.
final class IsolatedRuntimeSupportTests: XCTestCase {

    @MainActor
    func testMakeLiveHonoursTheDatabasePathOverride() {
        let path = IsolatedRuntime.temporaryDatabasePath()
        XCTAssertEqual(PaperlessSyncRuntime.makeLive(databasePath: path).db.dbPath, path)
    }

    @MainActor
    func testIsolatedRuntimeNeverUsesTheApplicationSupportDatabase() {
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: IsolatedRuntime.temporaryDatabasePath())
        XCTAssertFalse(
            runtime.db.dbPath.contains("Application Support"),
            "A test runtime must never open the database the installed app uses"
        )
    }
}

/// A database that cannot be opened must reach the user, not only the log.
final class DatabaseOpenFailureSurfaceTests: XCTestCase {

    @MainActor
    func testFailedDatabaseOpenIsSurfaced() async {
        let missingDir = NSTemporaryDirectory() + "no-such-dir-\(UUID().uuidString)/paperlesssync.db"
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: missingDir)
        let controller = AppController(dependencies: runtime.makeAppControllerDependencies())
        XCTAssertFalse(controller.db.isOpen)
        XCTAssertTrue(controller.uiOrchestrator.dbOpenFailed)
        XCTAssertFalse(controller.uiOrchestrator.wasDbReset)
    }

    @MainActor
    func testReopenedDatabaseClearsTheFlag() {
        let controller = IsolatedRuntime.makeController()
        controller.uiOrchestrator.dbOpenFailed = true
        controller.databaseDidReopen()
        XCTAssertFalse(controller.uiOrchestrator.dbOpenFailed)
    }

    @MainActor
    func testStillClosedDatabaseKeepsTheFlag() {
        let missingDir = NSTemporaryDirectory() + "no-such-dir-\(UUID().uuidString)/paperlesssync.db"
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: missingDir)
        let controller = AppController(dependencies: runtime.makeAppControllerDependencies())
        controller.databaseDidReopen()
        XCTAssertTrue(controller.uiOrchestrator.dbOpenFailed)
    }

    @MainActor
    func testHealthyDatabaseDoesNotRaiseTheFlag() {
        let controller = IsolatedRuntime.makeController()
        XCTAssertTrue(controller.db.isOpen)
        XCTAssertFalse(controller.uiOrchestrator.dbOpenFailed)
    }
}
