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
        SettingsStore.defaults.removeObject(forKey: "restoreRescanPriorCutoff")
        try? FileManager.default.removeItem(at: scratch)
    }

    func testRestoreQueuesAFileTheBackupDoesNotKnow() async throws {
        try makeFile("watch/lost.pdf")
        let controller = try await watchingController(lastRunTime: Date().addingTimeInterval(60))
        defer { stop(controller) }
        // The folder was watched before the backup, and the cutoff is after the file.
        backdateEnrollment(of: "watch")
        XCTAssertEqual(try queuedCount(controller.db), 0, "the premise: the startup scan skips the file")
        let recorded = Date().addingTimeInterval(-3600)

        try await restore(controller, from: try makeBackup(createdAt: recorded))

        XCTAssertEqual(try queuedCount(controller.db), 1)
        let cutoff = try XCTUnwrap(controller.monitor.lastScanThreshold)
        XCTAssertEqual(cutoff.timeIntervalSince1970, recorded.timeIntervalSince1970 - 300, accuracy: 1)
        XCTAssertEqual(controller.syncSettings.lastRunTime.timeIntervalSince1970, cutoff.timeIntervalSince1970, accuracy: 1)
    }

    func testQuitDuringARestoreKeepsTheCutoffForTheNextLaunch() async throws {
        let controller = try await watchingController(lastRunTime: Date().addingTimeInterval(60))
        defer { stop(controller) }
        let recorded = Date().addingTimeInterval(-3600)
        let backup = try makeBackup(createdAt: recorded)

        forgetUnavailableFolders(controller)

        // The restore finishes after the quit, then the shutdown records the run time.
        await controller.shutdownAndWait()
        try await controller.restoreDatabase(from: backup)
        controller.handleAppTermination()

        XCTAssertEqual(
            controller.syncSettings.lastRunTime.timeIntervalSince1970, recorded.timeIntervalSince1970 - 300, accuracy: 1)
    }

    func testRunTimeAdvancesAgainAfterARestoreRescanOrAFailedRestore() async throws {
        let controller = try await watchingController(lastRunTime: Date().addingTimeInterval(60))
        defer { stop(controller) }
        forgetUnavailableFolders(controller)
        for succeeds in [true, false] {
            let backup = succeeds
                ? try makeBackup(createdAt: Date().addingTimeInterval(-3600))
                : scratch.appendingPathComponent("missing.db")
            do {
                try await restore(controller, from: backup)
                XCTAssertTrue(succeeds)
            } catch {
                XCTAssertFalse(succeeds, "\(error)")
            }
            controller.syncSettings.lastRunTime = .distantPast.addingTimeInterval(1)

            controller.lifecycleCoordinator.recordRunTime()

            XCTAssertEqual(controller.syncSettings.lastRunTime.timeIntervalSinceNow, -5, accuracy: 2, "succeeds: \(succeeds)")
        }
    }

    func testRestoreLeavesFilesSkippedWhenTheirFolderWasAdded() async throws {
        try makeFile("watch/lost.pdf")
        let controller = try await watchingController(lastRunTime: Date().addingTimeInterval(60))
        defer { stop(controller) }

        try await restore(controller, from: try makeBackup(createdAt: Date().addingTimeInterval(-3600)))
        XCTAssertEqual(try queuedCount(controller.db), 0, "the restore rescan")

        controller.monitor.startMonitoring(scanThreshold: controller.sessionThreshold)
        await controller.monitor.waitForScanForTesting()
        XCTAssertEqual(try queuedCount(controller.db), 0, "a later monitor restart")

        let relaunched = IsolatedRuntime.makeControllerKeepingRestoreBound()
        defer { relaunched.shutdown() }
        XCTAssertLessThan(relaunched.sessionThreshold, Date().addingTimeInterval(-3600), "the premise: the cutoff stayed lowered")
        relaunched.monitor.startMonitoring(scanThreshold: relaunched.sessionThreshold)
        await relaunched.monitor.waitForScanForTesting()
        XCTAssertEqual(try queuedCount(relaunched.db), 0, "the next launch")
    }

    func testRescanTheUserAsksForIgnoresTheRestoreBound() async throws {
        try makeFile("watch/lost.pdf")
        let controller = try await watchingController(lastRunTime: Date().addingTimeInterval(60))
        defer { stop(controller) }
        try await restore(controller, from: try makeBackup(createdAt: Date().addingTimeInterval(-3600)))
        XCTAssertEqual(try queuedCount(controller.db), 0, "the premise: the restore rescan leaves the file alone")

        await controller.monitor.forceScan(threshold: Date().addingTimeInterval(-14 * 86_400))

        XCTAssertEqual(try queuedCount(controller.db), 1)
    }

    func testRestoreOnAFirstRunSavesTheEarlierCutoff() async throws {
        SyncSettings(permissionManager: PermissionManager()).lastRunTime = .distantPast
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }
        let recorded = Date().addingTimeInterval(-3600)

        try await controller.restoreDatabase(from: try makeBackup(createdAt: recorded))

        XCTAssertEqual(
            controller.syncSettings.lastRunTime.timeIntervalSince1970, recorded.timeIntervalSince1970 - 300, accuracy: 1)
    }

    func testRestoreOfAnEmptyQueueUsesTheBackupFileDate() async throws {
        SyncSettings(permissionManager: PermissionManager()).lastRunTime = Date()
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }
        let written = Date().addingTimeInterval(-3600)
        let backup = try makeBackup(createdAt: nil)
        try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: backup.path)

        try await controller.restoreDatabase(from: backup)

        XCTAssertEqual(controller.sessionThreshold.timeIntervalSince1970, written.timeIntervalSince1970 - 300, accuracy: 1)
    }

    func testPreviewMarksFilesTheRestoreBoundSkipsAsOlder() async throws {
        try makeFile("watch/lost.pdf")
        let root = FileMonitor.canonicalRoots([scratch.appendingPathComponent("watch").path])[0]
        let now = Date()
        // The restore lowered the cutoff; the folder was added after the file arrived.
        WatchRootEnrollment.noteRestore(lowering: now.addingTimeInterval(7200), roots: [])
        let limits = ExclusionScanLimits(cutoff: now.addingTimeInterval(-86_400))
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let repository = CompositeSyncRepository(dbManager: db)

        let later = await ExclusionTester.candidateFiles(roots: [root], enrolledAt: { _ in now.addingTimeInterval(3600) })
        let path = try XCTUnwrap(later.files.first)
        XCTAssertEqual(ExclusionScanFacts.gather(later, repository: repository, limits: limits).older, [path])

        // An overlapping folder added before the file arrived takes it, whatever the other one decides.
        let inner = root + "/."
        for roots in [[root, inner], [inner, root]] {
            let both = await ExclusionTester.candidateFiles(
                roots: roots, enrolledAt: { now.addingTimeInterval($0 == root ? 3600 : -3600) })
            XCTAssertEqual(both.files.count, 1)
            XCTAssertEqual(ExclusionScanFacts.gather(both, repository: repository, limits: limits).older, [])
        }
    }

    // MARK: - Helpers

    private func makeFile(_ name: String) throws {
        try Data("%PDF-1.4 lost".utf8).write(to: scratch.appendingPathComponent(name))
    }

    /// A controller watching a newly added "watch" folder, with its startup scan finished.
    private func watchingController(lastRunTime: Date) async throws -> AppController {
        SyncSettings(permissionManager: PermissionManager()).lastRunTime = lastRunTime
        let controller = IsolatedRuntime.makeController()
        XCTAssertTrue(controller.syncSettings.addWatchPath(scratch.appendingPathComponent("watch")))
        controller.scheduleMonitorRestart(
            for: WatchConfig(paths: controller.syncSettings.watchPaths, excludes: ExclusionRules().matchingKey))
        for _ in 0..<500 where !controller.monitor.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        await controller.monitor.waitForScanForTesting()
        return controller
    }

    private func stop(_ controller: AppController) {
        for path in controller.syncSettings.watchPaths where path.contains(scratch.lastPathComponent) {
            controller.syncSettings.removeWatchPath(path)
        }
        controller.shutdown()
    }

    private func backdateEnrollment(of folder: String) {
        let root = FileMonitor.canonicalRoots([scratch.appendingPathComponent(folder).path])[0]
        SettingsStore.defaults.set(Date().addingTimeInterval(-86_400), forKey: "watchRootEnrolledAt." + root)
    }

    /// Folders other tests deleted would keep `lastRunTime` from advancing for an unrelated reason.
    private func forgetUnavailableFolders(_ controller: AppController) {
        controller.syncSettings.permissionManager.unavailableFolders = []
    }

    private func restore(_ controller: AppController, from backup: URL) async throws {
        try await controller.restoreDatabase(from: backup)
        await controller.monitor.waitForScanForTesting()
    }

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
