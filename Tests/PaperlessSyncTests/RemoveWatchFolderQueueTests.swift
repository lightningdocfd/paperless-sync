// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

@MainActor
final class RemoveWatchFolderQueueTests: XCTestCase {
    private let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("remove-watch-\(UUID().uuidString).db")
    private var repo: CompositeSyncRepository!

    override func setUp() async throws {
        let db = DatabaseManager(path: dbURL.path)
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDown() async throws {
        repo = nil
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: dbURL.path + suffix) }
    }

    private func makeSettings(watching paths: [String]) throws -> SyncSettings {
        let suite = "remove-watch-folder-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let permissionManager = PermissionManager()
        permissionManager.accessibleFolders = paths.map { URL(fileURLWithPath: $0) }
        return SyncSettings(permissionManager: permissionManager, defaults: defaults)
    }

    private func add(_ path: String) throws {
        _ = try repo.addFile(path, fileSize: 1, initialStatus: .pending, skippedReason: nil)
    }

    private func row(_ path: String) throws -> QueueItem {
        try XCTUnwrap(repo.getHistoryIncludingHidden(limit: 100).first { $0.filePath == path })
    }

    private func remainingPaths() throws -> Set<String> {
        Set(try repo.getHistoryIncludingHidden(limit: 100).map(\.filePath))
    }

    func testRemovingAFolderDropsOnlyItsNeverSentFiles() throws {
        let root = "/nonexistent-ps/docs"
        let settings = try makeSettings(watching: [root, root + "/kept"])
        for name in ["pending", "failed", "sent", "task", "excluded"] { try add("\(root)/\(name).pdf") }
        try add(root + "/kept/a.pdf")
        try add("/nonexistent-ps/docs-other/a.pdf")

        try repo.setTerminalFailure(id: row(root + "/failed.pdf").id, error: "rejected")
        try repo.markUploadAttempted(id: row(root + "/sent.pdf").id, device: nil, inode: nil)
        try repo.setTaskID(id: row(root + "/task.pdf").id, taskID: "task-1")
        let excluded = try row(root + "/excluded.pdf").id
        try repo.setSkipped(id: excluded, reason: "Empty file")
        XCTAssertEqual(try repo.excludeFromUploads(ids: [excluded]), 1)
        // An engine write already under way can leave a flagged row pending.
        try repo.setStatus(id: excluded, status: .pending, error: nil, nextRetry: nil, incrementRetry: false)

        settings.removeWatchPath(root, queue: repo)

        XCTAssertEqual(try remainingPaths(), [
            root + "/sent.pdf", root + "/task.pdf", root + "/excluded.pdf",
            root + "/kept/a.pdf", "/nonexistent-ps/docs-other/a.pdf"
        ])
    }

    func testAddingARemovedFolderAgainStopsDroppingItsFiles() throws {
        let folder = try makeFolder()
        let settings = try makeSettings(watching: [folder.path])
        settings.removeWatchPath(folder.path, queue: repo)
        XCTAssertFalse(settings.removedFolders.roots.isEmpty)

        XCTAssertTrue(settings.addWatchPath(folder))
        defer { settings.permissionManager.removeBookmark(for: folder.path) }

        XCTAssertTrue(settings.removedFolders.roots.isEmpty)
    }

    func testAnUnavailableFolderBehindASymlinkIsMatchedByItsResolvedPath() throws {
        let base = try makeFolder()
        let real = base.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        let resolved = WatchRootEnrollment.canonical(real.path)
        let settings = try makeSettings(watching: [])
        try add(resolved + "/gone/a.pdf")

        settings.removeWatchPath(alias.path + "/gone", queue: repo)

        XCTAssertEqual(try remainingPaths(), [])
    }

    func testRemovalDuringARescanLeavesNothingQueued() async throws {
        let folder = try makeFolder()
        let settings = try makeSettings(watching: [folder.path])
        let scanner = GatedScanner()
        let monitor = makeMonitor(settings, scanner: scanner)

        let scan = Task { await monitor.forceScan(watchPaths: [folder.path]) }
        await scanner.waitUntilScanning()
        monitor.removeWatchFolder(folder.path)
        scanner.release()
        await scan.value

        XCTAssertEqual(try remainingPaths(), [])
    }

    func testRemovalDuringTheMonitorScanLeavesNothingQueued() async throws {
        let folder = try makeFolder()
        let settings = try makeSettings(watching: [folder.path])
        let scanner = GatedScanner()
        let monitor = makeMonitor(settings, scanner: scanner)
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }

        await scanner.waitUntilScanning()
        monitor.removeWatchFolder(folder.path)
        scanner.release()
        await monitor.waitForScanForTesting()

        XCTAssertEqual(try remainingPaths(), [])
    }

    func testRemovalCancelsTheUploadExistingFilesScan() async throws {
        let folder = try makeFolder()
        let settings = try makeSettings(watching: [folder.path])
        let scanner = GatedScanner()
        let monitor = makeMonitor(settings, scanner: scanner)

        let scan = monitor.uploadExistingFiles(in: folder.path)
        await scanner.waitUntilScanning()
        monitor.removeWatchFolder(folder.path)

        XCTAssertTrue(scan.isCancelled)
        scanner.release()
        await scan.value
        XCTAssertEqual(try remainingPaths(), [])
    }

    func testAClaimedFileOfARemovedFolderIsNotUploaded() async throws {
        let folder = try makeFolder()
        let file = folder.appendingPathComponent("a.pdf")
        try Data("test".utf8).write(to: file)
        let settings = try makeSettings(watching: [folder.path])
        try add(file.path)
        let items = try repo.claimNextPendingBatch(debounce: -1, maxRetries: 3, limit: 10)
        XCTAssertEqual(items.count, 1)
        settings.removeWatchPath(folder.path, queue: repo)
        XCTAssertEqual(try remainingPaths(), [file.path])
        let uploader = MockUploadClient()
        let engine = makeEngine(settings, client: uploader)

        _ = await engine.runUploads(
            items: items, syncCfg: makeTestRuntimeConfig(watchPaths: [folder.path]), notifMode: .both)

        let uploaded = await uploader.uploadedPaths
        XCTAssertEqual(uploaded, [])
        XCTAssertEqual(try remainingPaths(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testAReleasedClaimIsDroppedBeforeTheNextClaim() async throws {
        let root = "/nonexistent-ps/released"
        let settings = try makeSettings(watching: [root])
        try add(root + "/a.pdf")
        let items = try repo.claimNextPendingBatch(debounce: -1, maxRetries: 3, limit: 10)
        settings.removeWatchPath(root, queue: repo)
        try repo.releaseClaims(ids: items.map(\.id), settledFor: 60)
        let engine = makeEngine(settings, client: MockUploadClient())
        let config = await SettingsConfigProvider(settings: settings).currentSyncRuntimeConfig()

        let claimed = try await engine.claimBatchUnlessPaused(syncCfg: config)

        XCTAssertEqual(claimed.count, 0)
        XCTAssertEqual(try remainingPaths(), [])
    }

    func testAStaleCycleConfigDoesNotDropAFolderAddedBack() async throws {
        let folder = try makeFolder()
        let settings = try makeSettings(watching: [folder.path])
        settings.removeWatchPath(folder.path, queue: repo)
        let stale = await SettingsConfigProvider(settings: settings).currentSyncRuntimeConfig()
        XCTAssertTrue(settings.addWatchPath(folder))
        defer { settings.permissionManager.removeBookmark(for: folder.path) }
        try add(folder.path + "/a.pdf")
        let engine = makeEngine(settings, client: MockUploadClient())

        _ = try await engine.claimBatchUnlessPaused(syncCfg: stale)

        XCTAssertEqual(try remainingPaths(), [folder.path + "/a.pdf"])
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remove-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func makeMonitor(_ settings: SyncSettings, scanner: GatedScanner) -> FileMonitor {
        FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: settings, syncRepo: repo, permissionManager: settings.permissionManager,
            fileScanner: scanner))
    }

    private func makeEngine(_ settings: SyncSettings, client: MockUploadClient) -> SyncEngine {
        SyncEngine(
            client: client, syncRepo: repo, cacheRepo: MockQueueRepository(), isOpenProvider: { true },
            notifier: MockNotifier(), runtimeConfigProvider: SettingsConfigProvider(settings: settings),
            progressReporter: MockProgressReporter())
    }
}

/// Serves a test configuration carrying the settings' current removed folders.
private struct SettingsConfigProvider: SyncRuntimeConfigProviding {
    let settings: SyncSettings

    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig {
        var config = makeTestRuntimeConfig()
        config.removedFolders = await settings.removedFolders
        return config
    }
}

/// Holds each scan until released, then queues one file under the scanned folder, ignoring cancellation.
private final class GatedScanner: FileScannerProtocol {
    private let started = AsyncStream<Void>.makeStream()
    private let gate = AsyncStream<Void>.makeStream()

    func waitUntilScanning() async {
        for await _ in started.stream { return }
    }

    func release() { gate.continuation.finish() }

    // swiftlint:disable:next function_parameter_count
    func scanDirectory(
        path: URL, exclusions: ExclusionEvaluator, initialStatus: QueueStatus, threshold: Date?,
        repository: any SyncRepositoryProtocol, bypassDebounce: Bool, enableLocalHashDedup: Bool
    ) async {
        started.continuation.yield()
        // A detached wait, so cancelling the scan does not end it early.
        let stream = gate.stream
        await Task.detached { for await _ in stream {} }.value
        _ = try? repository.addFile(
            path.path + "/late.pdf", fileSize: 1, initialStatus: .pending, skippedReason: nil)
    }
}
