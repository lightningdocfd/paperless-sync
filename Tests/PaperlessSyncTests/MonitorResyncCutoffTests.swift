// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import SQLite3
import XCTest

@MainActor
final class MonitorResyncCutoffTests: XCTestCase {
    private struct Fixture {
        let monitor: FileMonitor
        let repo: CompositeSyncRepository
        let settings: SyncSettings
        let permissions: PermissionManager
        let cutoff: Date
    }

    private var dir = URL(fileURLWithPath: "/")
    private var suite = ""

    /// A watch folder of old files, a monitor over an in-memory queue, and a cutoff later than every file.
    private func fixture(maxRows: Int = 0) async throws -> Fixture {
        let created = FileManager.default.temporaryDirectory.appendingPathComponent("resync-cutoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        let dir = URL(fileURLWithPath: FileMonitor.canonicalRoots([created.path])[0])
        self.dir = dir
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let chosen = dir.appendingPathComponent("chosen")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        for index in 0..<5 {
            try Data("%PDF-1.4 old \(index)".utf8).write(to: dir.appendingPathComponent("old_\(index).pdf"))
        }
        for index in 0..<3 {
            try Data("%PDF-1.4 chosen \(index)".utf8).write(to: chosen.appendingPathComponent("chosen_\(index).pdf"))
        }
        // Creation and added-to-folder dates cannot be backdated, so the cutoff is taken after the old files exist.
        try await Task.sleep(for: .milliseconds(100))
        let cutoff = Date()

        suite = TestDefaults.suiteName("resync-cutoff")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { [suite] in UserDefaults.standard.removePersistentDomain(forName: suite) }
        let permissionManager = PermissionManager(defaults: defaults)
        permissionManager.accessibleFolders = [dir]
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        if maxRows > 0 {
            try db.sync { handle in
                let sql = """
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(maxRows))
                INSERT INTO queue (file_path, status, created_at, updated_at, file_size, file_mtime, terminal)
                SELECT '/tmp/qfull-' || i, 'failed', 1, 1, 10, 1, 1 FROM n;
                """
                XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
            }
        }
        let repo = CompositeSyncRepository(dbManager: db)
        let settings = SyncSettings(permissionManager: permissionManager, defaults: defaults)
        let monitor = FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: settings, syncRepo: repo, permissionManager: permissionManager, fileScanner: FileScanner()
        ))
        monitor.resyncDelay = .milliseconds(300)
        return Fixture(monitor: monitor, repo: repo, settings: settings, permissions: permissionManager, cutoff: cutoff)
    }

    /// Requests a rescan, adds a new file before it walks the folder, and waits for it to finish.
    private func resync(_ monitor: FileMonitor, _ repo: CompositeSyncRepository, adding name: String) async throws {
        let before = try repo.count(status: .pending)
        monitor.requestResyncAfterDroppedEvents()
        try Data("%PDF-1.4 new".utf8).write(to: dir.appendingPathComponent(name))
        let deadline = Date().addingTimeInterval(10)
        while try repo.count(status: .pending) == before, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        // Lets the rescan finish the folder before counting.
        try await Task.sleep(for: .seconds(1))
    }

    /// A rescan after dropped events keeps the startup cutoff: skipped files stay out, newer ones are queued.
    func testResyncHonoursTheStartupCutoff() async throws {
        let made = try await fixture()
        let (monitor, repo, cutoff) = (made.monitor, made.repo, made.cutoff)
        defer { monitor.stopMonitoring() }

        monitor.startMonitoring(scanThreshold: cutoff)
        await monitor.waitForScanForTesting()
        XCTAssertEqual(try repo.count(status: .pending), 0, "the startup scan skips existing files")

        try await resync(monitor, repo, adding: "new.pdf")
        XCTAssertEqual(try repo.count(status: .pending), 1, "only the file newer than the cutoff is queued")
    }

    /// Old files the user chose to upload that a full queue refused are queued once room frees; skipped ones stay out.
    func testRoomFreedRescanQueuesRefusedFilesButNotSkippedOnes() async throws {
        let made = try await fixture(maxRows: QueueRepository.maxQueueSize)
        let (monitor, repo, cutoff) = (made.monitor, made.repo, made.cutoff)
        defer { monitor.stopMonitoring() }
        let chosen = dir.appendingPathComponent("chosen")
        monitor.startMonitoring(scanThreshold: cutoff)
        await monitor.waitForScanForTesting()
        // The user chooses to upload the old files in one folder and leaves the others skipped.
        await monitor.forceScan(threshold: nil, watchPaths: [chosen.path])
        XCTAssertEqual(try repo.count(status: .pending), 0, "the full queue refuses the chosen files")

        repo.notifications.capacity.onRoomFreed = { [weak monitor] in
            Task { @MainActor in monitor?.requestResyncAfterDroppedEvents() }
        }
        try repo.deleteUploads(status: .failed)
        let deadline = Date().addingTimeInterval(10)
        while try repo.count(status: .pending) < 3, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(try repo.count(status: .pending), 3, "the refused files are queued, the skipped ones are not")
        XCTAssertFalse(
            repo.notifications.capacity.wasRefused(chosen.appendingPathComponent("chosen_0.pdf").path),
            "a recorded path is forgotten")
    }

    /// A refused path that a live event later stores is no longer owed an upload.
    func testAddFileForgetsARefusedPathItStores() async throws {
        let made = try await fixture(maxRows: QueueRepository.maxQueueSize)
        let repo = made.repo
        let path = dir.appendingPathComponent("old_0.pdf").path
        XCTAssertThrowsError(try repo.addFile(path))
        XCTAssertTrue(repo.notifications.capacity.wasRefused(path))

        try repo.deleteUploads(status: .failed)
        XCTAssertTrue(try repo.addFile(path))
        XCTAssertFalse(repo.notifications.capacity.wasRefused(path))
    }

    /// The What to Upload preview does not call a refused file skipped: it matches what the next scan queues.
    func testPreviewMatchesTheScanForRefusedFiles() async throws {
        let made = try await fixture(maxRows: QueueRepository.maxQueueSize)
        let (monitor, repo, cutoff) = (made.monitor, made.repo, made.cutoff)
        let chosen = dir.appendingPathComponent("chosen")
        await monitor.forceScan(watchPaths: [chosen.path])
        // The scan restores bookmarks, of which the test has none.
        made.permissions.accessibleFolders = [dir]

        let skipped = (0..<5).map { dir.appendingPathComponent("old_\($0).pdf").path }
        let refused = (0..<3).map { chosen.appendingPathComponent("chosen_\($0).pdf").path }
        var candidates = ExclusionCandidates()
        for path in skipped + refused {
            XCTAssertTrue(candidates.add(path, newest: cutoff.addingTimeInterval(-60), limit: 100))
        }
        let facts = ExclusionScanFacts.gather(candidates, repository: repo, limits: ExclusionScanLimits(cutoff: cutoff))
        XCTAssertEqual(facts.older, Set(skipped))

        try repo.deleteUploads(status: .failed)
        await monitor.forceScan(threshold: cutoff, watchPaths: [dir.path])
        XCTAssertEqual(Set(try repo.getQueuedFileStates().keys), Set(candidates.files).subtracting(facts.older))
    }

    /// Removing a watch folder forgets what the queue refused beneath it, and only that.
    func testRemovingAWatchFolderForgetsItsRefusedFiles() async throws {
        let made = try await fixture(maxRows: QueueRepository.maxQueueSize)
        let (monitor, repo, settings, cutoff) = (made.monitor, made.repo, made.settings, made.cutoff)
        defer { monitor.stopMonitoring() }
        await monitor.forceScan(watchPaths: [dir.path])
        // The scan restores bookmarks, of which the test has none.
        made.permissions.accessibleFolders = [dir]
        let refused = dir.appendingPathComponent("old_0.pdf").path
        XCTAssertTrue(repo.notifications.capacity.wasRefused(refused))

        monitor.startMonitoring(scanThreshold: cutoff)
        XCTAssertTrue(repo.notifications.capacity.wasRefused(refused), "a restart keeps a watched folder's paths")

        settings.removeWatchPath(dir.path, queue: repo)
        monitor.startMonitoring(scanThreshold: cutoff)
        XCTAssertFalse(repo.notifications.capacity.wasRefused(refused))
    }

    /// An unmounted watch folder keeps its refused files; removing it forgets them.
    func testAnUnavailableWatchFolderKeepsItsRefusedFiles() async throws {
        let made = try await fixture(maxRows: QueueRepository.maxQueueSize)
        let (monitor, repo, cutoff) = (made.monitor, made.repo, made.cutoff)
        defer { monitor.stopMonitoring() }
        await monitor.forceScan(watchPaths: [dir.path])
        let refused = dir.appendingPathComponent("old_0.pdf").path

        made.permissions.accessibleFolders = []
        made.permissions.unavailableFolders = [dir.path]
        monitor.startMonitoring(scanThreshold: cutoff)
        XCTAssertTrue(repo.notifications.capacity.wasRefused(refused))

        made.settings.removeWatchPath(dir.path, queue: made.repo)
        monitor.startMonitoring(scanThreshold: cutoff)
        XCTAssertFalse(repo.notifications.capacity.wasRefused(refused))
    }

    /// A rescan after the last watch folder is removed walks nothing.
    func testRescanAfterRemovingTheLastWatchFolderQueuesNothing() async throws {
        let made = try await fixture()
        let (monitor, repo, cutoff) = (made.monitor, made.repo, made.cutoff)
        defer { monitor.stopMonitoring() }
        monitor.startMonitoring(scanThreshold: cutoff)
        await monitor.waitForScanForTesting()

        made.settings.removeWatchPath(dir.path, queue: made.repo)
        monitor.startMonitoring(scanThreshold: cutoff)
        monitor.requestResyncAfterDroppedEvents()
        try Data("%PDF-1.4 new".utf8).write(to: dir.appendingPathComponent("new.pdf"))
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(try repo.count(status: .pending), 0)
    }
}
