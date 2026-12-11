// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSync

/// `SyncSettings.watchPaths` is derived from `permissionManager.accessibleFolders`, so it holds no
/// subscription that could keep a `SyncSettings` alive after its last owner releases it.
@MainActor
final class SyncSettingsTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        let suiteName = "sync-settings-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    func testWatchPathsTrackPermissionManagerAccessibleFolders() throws {
        let permissionManager = PermissionManager()
        let settings = SyncSettings(permissionManager: permissionManager, defaults: try isolatedDefaults())

        XCTAssertTrue(settings.watchPaths.isEmpty)

        permissionManager.accessibleFolders = [URL(fileURLWithPath: "/tmp/watch-a"), URL(fileURLWithPath: "/tmp/watch-b")]

        XCTAssertEqual(Set(settings.watchPaths), Set(["/tmp/watch-a", "/tmp/watch-b"]))
    }

    func testSyncSettingsDoesNotLeakViaThePermissionManagerSubscription() throws {
        let permissionManager = PermissionManager()
        var settings: SyncSettings? = SyncSettings(permissionManager: permissionManager, defaults: try isolatedDefaults())
        weak let weakSettings = settings

        settings = nil

        XCTAssertNil(weakSettings, "SyncSettings must deallocate once its only strong reference is released")
    }

    /// The "After Upload" settings UI writes `postUploadAction`/`archiveFolderPath` directly onto
    /// `SyncSettings`. `DefaultSyncRuntimeConfigProvider.currentSyncRuntimeConfig()` reads those
    /// observable properties fresh on every sync cycle (see `SyncEngineDependencies.swift`), so a
    /// setting change needs no extra propagation wiring — verify it round-trips into the
    /// `UploadConfig` the engine actually uses.
    func testPostUploadActionAndArchiveFolderPathRoundTripIntoUploadConfig() async throws {
        let permissionManager = PermissionManager()
        let settings = SyncSettings(permissionManager: permissionManager, defaults: try isolatedDefaults())
        let tempArchivePath = NSTemporaryDirectory().appending("paperlesssync-archive-\(UUID().uuidString)")

        settings.postUploadAction = PostUploadAction.moveToArchive.rawValue
        settings.archiveFolderPath = tempArchivePath

        XCTAssertEqual(settings.postUploadAction, PostUploadAction.moveToArchive.rawValue)
        XCTAssertEqual(settings.archiveFolderPath, tempArchivePath)

        let initialSyncRepo = CompositeSyncRepository(dbManager: DatabaseManager(path: ":memory:"))
        let connectionSettings = ConnectionSettings(syncRepo: initialSyncRepo)
        let network = NetworkMonitor(
            dependencies: NetworkMonitorDependencies(connectionSettings: connectionSettings, syncSettings: settings)
        )

        let provider = DefaultSyncRuntimeConfigProvider(
            dependencies: SyncRuntimeConfigProviderDependencies(
                connectionSettings: connectionSettings,
                syncSettings: settings,
                notificationSettings: NotificationSettings(),
                powerSettings: PowerSettings(),
                generalSettings: GeneralSettings(),
                networkMonitor: network,
                powerMonitor: PowerMonitor()
            )
        )

        let runtimeConfig = await provider.currentSyncRuntimeConfig()

        XCTAssertEqual(runtimeConfig.uploadConfig.postUploadAction, PostUploadAction.moveToArchive.rawValue)
        XCTAssertEqual(runtimeConfig.uploadConfig.archiveFolderPath, tempArchivePath)
    }
}
