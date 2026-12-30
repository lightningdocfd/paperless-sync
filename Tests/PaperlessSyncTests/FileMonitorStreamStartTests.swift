// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import XCTest

@MainActor
final class FileMonitorStreamStartTests: XCTestCase {
    private func makeMonitor(folder: URL) -> FileMonitor {
        let suite = TestDefaults.suiteName("stream-start")
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let permissions = PermissionManager(defaults: defaults)
        permissions.accessibleFolders = [folder]
        let dbManager = DatabaseManager(path: ":memory:")
        try? dbManager.open()
        return FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: SyncSettings(permissionManager: permissions, defaults: defaults),
            syncRepo: CompositeSyncRepository(dbManager: dbManager), permissionManager: permissions,
            fileScanner: FileScanner()))
    }

    func testFailedStreamStartLeavesMonitorStoppedAndFlagged() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let monitor = makeMonitor(folder: dir)
        monitor.streamStarter = { _ in false }
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        XCTAssertFalse(monitor.isRunning)
        XCTAssertTrue(monitor.streamCreationFailed)
    }

    func testSuccessfulStreamStartRuns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let monitor = makeMonitor(folder: dir)
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        XCTAssertTrue(monitor.isRunning)
        XCTAssertFalse(monitor.streamCreationFailed)
    }
}
