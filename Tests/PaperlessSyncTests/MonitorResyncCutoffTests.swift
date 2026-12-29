// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import XCTest

@MainActor
final class MonitorResyncCutoffTests: XCTestCase {
    /// A rescan after dropped events keeps the startup cutoff: skipped files stay out, newer ones are queued.
    func testResyncHonoursTheStartupCutoff() async throws {
        let created = FileManager.default.temporaryDirectory.appendingPathComponent("resync-cutoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        let dir = URL(fileURLWithPath: FileMonitor.canonicalRoots([created.path])[0])
        defer { try? FileManager.default.removeItem(at: dir) }

        for index in 0..<5 {
            try Data("%PDF-1.4 old \(index)".utf8).write(to: dir.appendingPathComponent("old_\(index).pdf"))
        }
        // Creation and added-to-folder dates cannot be backdated, so the cutoff is taken after the old files exist.
        try await Task.sleep(for: .milliseconds(100))
        let cutoff = Date()

        let suite = "resync-cutoff-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let permissionManager = PermissionManager(defaults: defaults)
        permissionManager.accessibleFolders = [dir]
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let repo = CompositeSyncRepository(dbManager: db)
        let monitor = FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: SyncSettings(permissionManager: permissionManager, defaults: defaults),
            syncRepo: repo, permissionManager: permissionManager, fileScanner: FileScanner()
        ))
        // Long enough for the new file to be written before the rescan walks the folder.
        monitor.resyncDelay = .milliseconds(300)
        defer { monitor.stopMonitoring() }

        monitor.startMonitoring(scanThreshold: cutoff)
        await monitor.waitForScanForTesting()
        XCTAssertEqual(try repo.count(status: .pending), 0, "the startup scan skips existing files")

        monitor.requestResyncAfterDroppedEvents()
        try Data("%PDF-1.4 new".utf8).write(to: dir.appendingPathComponent("new.pdf"))
        let deadline = Date().addingTimeInterval(10)
        while try repo.count(status: .pending) == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        // Lets the rescan finish the folder before counting.
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(try repo.count(status: .pending), 1, "only the file newer than the cutoff is queued")
    }
}
