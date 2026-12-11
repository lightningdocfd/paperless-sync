// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSync
import XCTest

final class StabilityTests: XCTestCase {
    @MainActor
    func testFileMonitorScanningStress() async throws {
        let permissionManager = PermissionManager()
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }

        let syncRepo = CompositeSyncRepository(dbManager: db)
        let syncSettings = SyncSettings(permissionManager: permissionManager)
        let fileScanner = FileScanner()

        let monitor = FileMonitor(
            dependencies: FileMonitorDependencies(
                syncSettings: syncSettings,
                syncRepo: syncRepo,
                permissionManager: permissionManager,
                fileScanner: fileScanner
            )
        )
        monitor.stopMonitoring()
        
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        
        // Create 100 files
        for i in 0..<100 {
            let file = tempDir.appendingPathComponent("file_\(i).txt")
            try "content".write(to: file, atomically: true, encoding: .utf8)
        }
        
        // Rapid start/stop
        for _ in 0..<10 {
             monitor.startMonitoring(scanThreshold: Date.distantPast)
             try await Task.sleep(nanoseconds: 50_000_000) // 50ms
             monitor.stopMonitoring()
        }
        
        // Allow time for tasks to cancel
        try await Task.sleep(nanoseconds: 500_000_000)
    }
}
