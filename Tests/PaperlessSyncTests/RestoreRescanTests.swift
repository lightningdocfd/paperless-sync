// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// A restored backup has no rows for files recorded after it was made, so the restore rescans for them.
@MainActor
final class RestoreRescanTests: XCTestCase {
    private var scratch: URL!
    private var savedLastRunTime = Date.distantPast

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-rescan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch.appendingPathComponent("watch"), withIntermediateDirectories: true)
        savedLastRunTime = SyncSettings(permissionManager: PermissionManager()).lastRunTime
    }

    override func tearDown() async throws {
        SyncSettings(permissionManager: PermissionManager()).lastRunTime = savedLastRunTime
        try? FileManager.default.removeItem(at: scratch)
    }

    func testRestoreQueuesAFileTheBackupDoesNotKnow() async throws {
        let file = scratch.appendingPathComponent("watch/lost.pdf")
        try Data("%PDF-1.4 lost".utf8).write(to: file)
        // The cutoff is after the file, so only the restore can bring it back.
        let settings = SyncSettings(permissionManager: PermissionManager())
        settings.lastRunTime = Date().addingTimeInterval(60)
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }
        XCTAssertTrue(controller.syncSettings.addWatchPath(scratch.appendingPathComponent("watch")))
        defer { controller.syncSettings.watchPaths.forEach { path in
            if path.contains(scratch.lastPathComponent) { controller.syncSettings.removeWatchPath(path) }
        } }
        controller.scheduleMonitorRestart(
            for: WatchConfig(paths: controller.syncSettings.watchPaths, excludes: ExclusionRules().matchingKey))
        for _ in 0..<500 where !controller.monitor.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        await controller.monitor.waitForScanForTesting()
        XCTAssertEqual(try queuedCount(controller.db), 0, "the premise: the startup scan skips the file")
        let recorded = Date().addingTimeInterval(-3600)
        let backup = try makeBackup(createdAt: recorded)

        try await controller.restoreDatabase(from: backup)
        await controller.monitor.waitForScanForTesting()

        XCTAssertEqual(try queuedCount(controller.db), 1)
        let cutoff = try XCTUnwrap(controller.monitor.lastScanThreshold)
        XCTAssertEqual(cutoff.timeIntervalSince1970, recorded.timeIntervalSince1970 - 300, accuracy: 1)
        XCTAssertEqual(controller.syncSettings.lastRunTime.timeIntervalSince1970, cutoff.timeIntervalSince1970, accuracy: 1)
    }

    func testRestoreOfAnEmptyQueueKeepsTheSessionCutoff() async throws {
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }
        let cutoff = controller.sessionThreshold

        try await controller.restoreDatabase(from: try makeBackup(createdAt: nil))

        XCTAssertEqual(controller.sessionThreshold, cutoff)
    }

    // MARK: - Helpers

    private func queuedCount(_ manager: DatabaseManager) throws -> Int {
        try manager.sync { handle in
            var stmt: OpaquePointer?
            let sql = "SELECT COUNT(*) FROM queue WHERE file_path LIKE '%/watch/lost.pdf';"
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw DatabaseError.executionFailed }
            return Int(sqlite3_column_int(stmt, 0))
        }
    }

    private func makeBackup(createdAt: Date?) throws -> URL {
        let source = DatabaseManager(path: scratch.appendingPathComponent("source-\(UUID().uuidString).db").path)
        try source.open()
        if let createdAt {
            try source.sync { handle in
                let sql = """
                    INSERT INTO queue (file_path, status, created_at, updated_at)
                    VALUES ('/backup/old', 'done', \(createdAt.timeIntervalSince1970), 1);
                    """
                guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw DatabaseError.executionFailed }
            }
        }
        let url = scratch.appendingPathComponent("backup-\(UUID().uuidString).db")
        try source.backupDatabase(to: url)
        source.close()
        return url
    }
}
