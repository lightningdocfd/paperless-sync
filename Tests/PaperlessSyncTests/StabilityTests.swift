// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSync
import XCTest

/// Rapid monitor start/stop over a registered watch folder must still queue every file exactly once.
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

        let suite = "stability-\(UUID().uuidString)"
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

        for _ in 0..<10 {
            monitor.stopMonitoring()
            monitor.startMonitoring(scanThreshold: Date.distantPast)
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        monitor.stopMonitoring()
        XCTAssertEqual(try queuedCount(syncRepo), 100, "rapid restarts must not duplicate or lose rows")
    }

    private func queuedCount(_ repo: CompositeSyncRepository) throws -> Int {
        try repo.getHistory(limit: 500).filter { $0.filePath.contains("/file_") && $0.filePath.hasSuffix(".txt") }.count
    }
}
