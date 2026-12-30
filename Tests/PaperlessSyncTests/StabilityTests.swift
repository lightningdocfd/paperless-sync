// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Rapid monitor start/stop over a registered watch folder must still queue every file exactly once, including files created mid-restart.
@MainActor
final class StabilityTests: XCTestCase {
    private var tempDir: URL?

    override func tearDown() async throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        tempDir = nil
    }

    private func pollUntil(timeout: TimeInterval = 60, _ condition: () throws -> Bool) async rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return try condition()
    }

    func testFileMonitorScanningStress() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stability-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
        for i in 0..<100 {
            try "content \(i)".write(to: dir.appendingPathComponent("file_\(i).txt"), atomically: true, encoding: .utf8)
        }

        let suite = TestDefaults.suiteName("stability")
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let permissionManager = PermissionManager(defaults: defaults)
        permissionManager.accessibleFolders = [dir]
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let monitor = FileMonitor(
            dependencies: FileMonitorDependencies(
                syncSettings: SyncSettings(permissionManager: permissionManager, defaults: defaults),
                syncRepo: syncRepo,
                permissionManager: permissionManager,
                fileScanner: FileScanner()
            )
        )
        var scanFinished = false
        monitor.onScanCompletionChanged = { if $0 { scanFinished = true } }
        defer { monitor.stopMonitoring() }

        monitor.startMonitoring(scanThreshold: Date.distantPast)
        let scanned = await pollUntil { scanFinished }
        XCTAssertTrue(scanned, "the startup scan must report completion")

        let queued = try await pollUntil { try queuedCount(syncRepo) == 100 }
        let reached = try queuedCount(syncRepo)
        XCTAssertTrue(queued, "all 100 files must reach the queue, got \(reached)")

        var newFiles: [URL] = []
        for i in 0..<10 {
            monitor.stopMonitoring()
            let created = dir.appendingPathComponent("new_during_\(i).txt")
            try "during \(i)".write(to: created, atomically: true, encoding: .utf8)
            newFiles.append(created)
            monitor.startMonitoring(scanThreshold: Date.distantPast)
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let after = dir.appendingPathComponent("new_after.txt")
        try "after".write(to: after, atomically: true, encoding: .utf8)
        newFiles.append(after)
        monitor.stopMonitoring()
        monitor.startMonitoring(scanThreshold: Date.distantPast)

        let expected = Set(newFiles.map { $0.resolvingSymlinksInPath().path })
        let allNewQueued = try await pollUntil { try queuedPaths(syncRepo, prefix: "/new_").isSuperset(of: expected) }
        let newQueued = try queuedPaths(syncRepo, prefix: "/new_")
        let missing = expected.subtracting(newQueued)
        XCTAssertTrue(allNewQueued, "files created during and after the restarts must reach the queue; missing \(missing)")
        XCTAssertEqual(newQueued, expected, "exactly the new files, each once")

        // After the final startup scan has finished, a new file must arrive through the live event stream alone.
        await monitor.waitForScanForTesting()
        let live = dir.appendingPathComponent("new_live.txt")
        try "live".write(to: live, atomically: true, encoding: .utf8)
        let liveExpected = live.resolvingSymlinksInPath().path
        let liveQueued = try await pollUntil { try queuedPaths(syncRepo, prefix: "/new_live").contains(liveExpected) }
        XCTAssertTrue(liveQueued, "a file created after the last restart must be delivered by FSEvents")
        monitor.stopMonitoring()
        XCTAssertEqual(try queuedCount(syncRepo), 100, "rapid restarts must not duplicate or lose the original rows")
    }

    private func queuedPaths(_ repo: CompositeSyncRepository, prefix: String) throws -> Set<String> {
        Set(try repo.getHistory(limit: 500).map { URL(fileURLWithPath: $0.filePath).resolvingSymlinksInPath().path }
            .filter { $0.contains(prefix) })
    }

    private func queuedCount(_ repo: CompositeSyncRepository) throws -> Int {
        try repo.getHistory(limit: 500).filter { $0.filePath.contains("/file_") && $0.filePath.hasSuffix(".txt") }.count
    }
}
