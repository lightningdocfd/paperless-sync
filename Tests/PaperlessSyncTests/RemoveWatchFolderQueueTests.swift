// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import os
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
        // A path as the suite name keeps the plist out of ~/Library/Preferences.
        let suite = try makeFolder().appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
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

    func testRemovingAFolderDropsOnlyItsNeverSentFiles() async throws {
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

        await settings.removeWatchPath(root, queue: repo).value

        XCTAssertEqual(try remainingPaths(), [
            root + "/sent.pdf", root + "/task.pdf", root + "/excluded.pdf",
            root + "/kept/a.pdf", "/nonexistent-ps/docs-other/a.pdf"
        ])
    }

    func testAddingARemovedFolderAgainStopsDroppingItsFiles() async throws {
        let folder = try makeFolder()
        let settings = try makeSettings(watching: [folder.path])
        await settings.removeWatchPath(folder.path, queue: repo).value
        XCTAssertFalse(settings.removedFolders.roots.isEmpty)

        XCTAssertTrue(settings.addWatchPath(folder))
        defer { settings.permissionManager.removeBookmark(for: folder.path) }

        XCTAssertTrue(settings.removedFolders.roots.isEmpty)
    }

    func testAnUnavailableFolderBehindASymlinkIsMatchedByItsResolvedPath() async throws {
        let base = try makeFolder()
        let real = base.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        let resolved = WatchRootEnrollment.canonical(real.path)
        let settings = try makeSettings(watching: [])
        try add(resolved + "/gone/a.pdf")

        await settings.removeWatchPath(alias.path + "/gone", queue: repo).value

        XCTAssertEqual(try remainingPaths(), [])
    }

    func testRemovalDuringARescanLeavesNothingQueued() async throws {
        let folder = try makeFolder()
        let settings = try makeSettings(watching: [folder.path])
        let scanner = GatedScanner()
        let monitor = makeMonitor(settings, scanner: scanner)

        let scan = Task { await monitor.forceScan(watchPaths: [folder.path]) }
        await scanner.waitUntilScanning()
        let removal = monitor.removeWatchFolder(folder.path)
        // The removal's own drop finishes first, so only the post-scan drop can clear late rows.
        await removal.value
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
        let removal = monitor.removeWatchFolder(folder.path)
        // The removal's own drop finishes first, so only the post-scan drop can clear late rows.
        await removal.value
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
        let removal = monitor.removeWatchFolder(folder.path)

        XCTAssertTrue(scan.isCancelled)
        scanner.release()
        await scan.value
        await removal.value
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
        await settings.removeWatchPath(folder.path, queue: repo).value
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
        await settings.removeWatchPath(root, queue: repo).value
        try repo.releaseClaims(ids: items.map(\.id), settledFor: 60)
        let engine = makeEngine(settings, client: MockUploadClient())
        let config = await SettingsConfigProvider(settings: settings).currentSyncRuntimeConfig()

        try await runCycle(engine, config: config)

        XCTAssertEqual(try remainingPaths(), [])
    }

    func testAStaleCycleConfigDoesNotDropAFolderAddedBack() async throws {
        let folder = try makeFolder()
        let settings = try makeSettings(watching: [folder.path])
        await settings.removeWatchPath(folder.path, queue: repo).value
        let stale = await SettingsConfigProvider(settings: settings).currentSyncRuntimeConfig()
        XCTAssertTrue(settings.addWatchPath(folder))
        defer { settings.permissionManager.removeBookmark(for: folder.path) }
        try Data("test".utf8).write(to: folder.appendingPathComponent("a.pdf"))
        try add(folder.path + "/a.pdf")
        let engine = makeEngine(settings, client: MockUploadClient())

        try await runCycle(engine, config: stale)

        XCTAssertEqual(try remainingPaths(), [folder.path + "/a.pdf"])
    }

    func testAFolderRemovedDuringTheDuplicateLookupIsNotUploaded() async throws {
        let folder = try makeFolder()
        let file = folder.appendingPathComponent("a.pdf")
        try Data("test".utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: file.path)
        let settings = try makeSettings(watching: [folder.path])
        try add(file.path)
        let items = try repo.claimNextPendingBatch(debounce: -1, maxRetries: 3, limit: 10)
        let uploader = MockUploadClient()
        let repo: CompositeSyncRepository = repo
        await uploader.setOnHashCheck { await settings.removeWatchPath(folder.path, queue: repo).value }
        let engine = makeEngine(settings, client: uploader)

        _ = await engine.runUploads(
            items: items,
            syncCfg: makeTestRuntimeConfig(
                watchPaths: [folder.path], enableHashDedup: true, enableServerSideDedup: true),
            notifMode: .both)

        let lookups = await uploader.liveHashChecks.count
        let uploaded = await uploader.uploadedPaths
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(uploaded, [])
        XCTAssertEqual(try remainingPaths(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testAllowingAnExcludedFileOfARemovedFolderKeepsItExcluded() async throws {
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }
        let path = "/nonexistent-ps/allow/a.pdf"
        _ = try controller.syncRepo.addFile(path, fileSize: 1, initialStatus: .skipped, skippedReason: "Empty file")
        let id = try XCTUnwrap(try controller.syncRepo.getHistory(limit: 10).first { $0.filePath == path }).id
        _ = try await controller.monitoringService.excludeFromUploads(ids: [id])
        await controller.syncSettings.removeWatchPath("/nonexistent-ps/allow", queue: controller.syncRepo).value

        let result = try await controller.monitoringService.allowUploads(ids: [id])

        XCTAssertEqual(result.changed, 0)
        XCTAssertEqual(result.inRemovedFolder, 1)
        XCTAssertEqual(try controller.syncRepo.getExcludedUploads().map(\.id), [id])
    }

    /// One claim and its uploads, as a sync cycle runs them.
    private func runCycle(_ engine: SyncEngine, config: SyncRuntimeConfig) async throws {
        // Lets a released or just-added row pass the debounce.
        try await Task.sleep(for: .milliseconds(20))
        let items = try await engine.claimBatchUnlessPaused(syncCfg: config)
        _ = await engine.runUploads(items: items, syncCfg: config, notifMode: .both)
    }

    func testReadingRemovedFoldersResolvesNoKeptFolder() async throws {
        let (alias, real) = try makeAliasedFolder()
        let settings = try makeSettings(watching: [alias.path])
        await settings.removeWatchPath("/nonexistent-ps/gone", queue: repo).value

        // Other suites' saved folders may be listed too.
        let keeping = settings.removedFolders.keeping
        XCTAssertTrue(keeping.contains(alias.path))
        XCTAssertFalse(keeping.contains(real.path))
    }

    func testKeptFoldersAreResolvedOffTheMainThread() async {
        let folders = RemovedFolders(roots: ["/a"], keeping: ["/a/b"])

        let resolved = await folders.resolvingKeptFolders { pthread_main_np() == 0 ? $0 + "-off-main" : $0 }

        XCTAssertEqual(resolved.keeping, ["/a/b", "/a/b-off-main"])
    }

    func testAKeptFolderWatchedThroughASymlinkKeepsItsFilesAtTheNextClaim() async throws {
        let (alias, real) = try makeAliasedFolder()
        let settings = try makeSettings(watching: [alias.path])
        let file = real.path + "/a.pdf"
        await settings.removeWatchPath(real.deletingLastPathComponent().path, queue: repo).value
        try Data("test".utf8).write(to: URL(fileURLWithPath: file))
        try add(file)
        let engine = makeEngine(settings, client: MockUploadClient())

        try await runCycle(engine, config: makeTestRuntimeConfig())

        XCTAssertEqual(try remainingPaths(), [file])
    }

    func testAFolderChangeWhileResolvingTakesANewSnapshot() async {
        let calls = Counter()

        let folders = await RemovedFolders.current {
            await calls.next() == 1 ? RemovedFolders(roots: ["/a"]) : RemovedFolders()
        }

        XCTAssertEqual(folders, RemovedFolders())
    }

    func testAFolderWithAPrecomposedNameOnDiskLeavesTheQueue() async throws {
        let base = URL(fileURLWithPath: WatchRootEnrollment.canonical(try makeFolder().path))
        // POSIX keeps the precomposed bytes; Foundation would decompose them.
        let folder = base.path + "/caf\u{E9}"
        XCTAssertEqual(mkdir(folder, 0o755), 0)
        try Data("%PDF-1.4 test".utf8).write(to: base.appendingPathComponent("caf\u{E9}/a.pdf"))
        let settings = try makeSettings(watching: [])
        XCTAssertTrue(settings.addWatchPath(URL(fileURLWithPath: folder)))
        let saved = URL(fileURLWithPath: folder).path
        defer { settings.permissionManager.removeBookmark(for: saved) }
        let monitor = makeMonitor(settings, scanner: FileScanner())
        await monitor.uploadExistingFiles(in: saved).value
        XCTAssertEqual(try remainingPaths().count, 1)

        await monitor.removeWatchFolder(saved).value

        XCTAssertEqual(try remainingPaths(), [])
    }

    func testAKeptFolderKeepsItsFilesWhateverTheNamesNormalization() async throws {
        let root = "/nonexistent-ps/nfc"
        let settings = try makeSettings(watching: [root + "/cafe\u{301}"])
        try add(root + "/caf\u{E9}/a.pdf")
        try add(root + "/b.pdf")

        await settings.removeWatchPath(root, queue: repo).value

        XCTAssertEqual(try remainingPaths().map { Array($0.utf8) }, [Array((root + "/caf\u{E9}/a.pdf").utf8)])
    }

    /// A folder and a symlink to it, the folder given by its resolved path.
    private func makeAliasedFolder() throws -> (alias: URL, real: URL) {
        let base = URL(fileURLWithPath: WatchRootEnrollment.canonical(try makeFolder().path))
        let real = base.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        return (alias, real)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remove-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func makeMonitor(_ settings: SyncSettings, scanner: any FileScannerProtocol) -> FileMonitor {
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

extension RemoveWatchFolderQueueTests {
    func testAFolderAddedThroughASymlinkedParentLeavesTheQueueAfterTheLinkBreaks() async throws {
        let (alias, real) = try makeAliasedInbox()
        let settings = try makeSettings(watching: [])
        XCTAssertTrue(settings.addWatchPath(alias))
        let saved = URL(fileURLWithPath: alias.path).path
        defer { settings.permissionManager.removeBookmark(for: saved) }
        try add(real.path + "/a.pdf")
        try FileManager.default.removeItem(at: alias.deletingLastPathComponent())

        await settings.removeWatchPath(saved, queue: repo).value

        XCTAssertEqual(try remainingPaths(), [])
    }

    func testAFolderWatchedBeforeItsResolvedPathWasRecordedIsRecordedWhenMonitoringStarts() async throws {
        let (alias, real) = try makeAliasedInbox()
        let settings = try makeSettings(watching: [alias.path])
        let monitor = makeMonitor(settings, scanner: FileScanner())
        monitor.startMonitoring()
        await monitor.waitForScanForTesting()
        monitor.stopMonitoring()
        try add(real.path + "/a.pdf")
        try FileManager.default.removeItem(at: alias.deletingLastPathComponent())

        await monitor.removeWatchFolder(alias.path).value

        XCTAssertEqual(try remainingPaths(), [])
    }

    func testAKeptFolderBehindABrokenLinkKeepsItsFiles() async throws {
        let (alias, real) = try makeAliasedInbox()
        let settings = try makeSettings(watching: [])
        XCTAssertTrue(settings.addWatchPath(alias))
        let saved = URL(fileURLWithPath: alias.path).path
        defer { settings.permissionManager.removeBookmark(for: saved) }
        try add(real.path + "/a.pdf")
        try FileManager.default.removeItem(at: alias.deletingLastPathComponent())

        await settings.removeWatchPath(real.deletingLastPathComponent().path, queue: repo).value

        XCTAssertEqual(try remainingPaths(), [real.path + "/a.pdf"])
    }

    /// An `Inbox` reached through a symlinked parent, and the same folder by its resolved path.
    private func makeAliasedInbox() throws -> (alias: URL, real: URL) {
        let (parent, target) = try makeAliasedFolder()
        let real = target.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        return (parent.appendingPathComponent("Inbox"), real)
    }
}

extension RemoveWatchFolderQueueTests {
    func testRemovalDropsQueuedFilesOffTheMainThread() async throws {
        let settings = try makeSettings(watching: ["/nonexistent-ps/thread"])
        let spy = MockQueueRepository()

        await settings.removeWatchPath("/nonexistent-ps/thread", queue: spy).value

        XCTAssertEqual(spy.neverSentDeletesOnMainThread, [false])
    }

    func testASnapshotTakenBeforeAFolderWasAddedBackDropsNothing() async throws {
        let folder = try makeFolder()
        let settings = try makeSettings(watching: [folder.path])
        await settings.removeWatchPath(folder.path, queue: repo).value
        let stale = settings.removedFolders
        XCTAssertTrue(settings.addWatchPath(folder))
        defer { settings.permissionManager.removeBookmark(for: folder.path) }
        try add(folder.path + "/a.pdf")

        let dropped = await stale.dropQueuedUploads(from: repo)

        XCTAssertFalse(dropped)
        XCTAssertEqual(try remainingPaths(), [folder.path + "/a.pdf"])
    }

    func testAResyncAfterRemovingTheLastFolderScansNothing() async throws {
        try await assertNoResyncScan { monitor, folder in
            await monitor.removeWatchFolder(folder).value
            monitor.startMonitoring()
        }
    }

    func testAResyncWhileMonitoringIsStoppedSkipsARemovedFolder() async throws {
        try await assertNoResyncScan { monitor, folder in
            monitor.stopMonitoring()
            await monitor.removeWatchFolder(folder).value
        }
    }

    func testARestartWithNoFoldersForgetsTheOldOnes() async throws {
        // Dropped without a removal record, so only the restart can forget it.
        try await assertNoResyncScan { monitor, folder in
            monitor.permissionManager.removeBookmark(for: folder)
            monitor.startMonitoring()
        }
    }

    /// Starts monitoring one folder, runs `change`, then checks that a resync scans nothing more.
    private func assertNoResyncScan(
        after change: (FileMonitor, String) async -> Void, line: UInt = #line
    ) async throws {
        let folder = try makeFolder()
        let settings = try makeSettings(watching: [folder.path])
        let scanner = CountingScanner()
        let monitor = makeMonitor(settings, scanner: scanner)
        monitor.resyncDelay = .zero
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        await monitor.waitForScanForTesting()
        XCTAssertEqual(scanner.scans, 1, line: line)

        await change(monitor, folder.path)
        monitor.requestResyncAfterDroppedEvents()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(scanner.scans, 1, line: line)
    }
}

private final class CountingScanner: FileScannerProtocol {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var scans: Int { count.withLock { $0 } }

    // swiftlint:disable:next function_parameter_count
    func scanDirectory(
        path: URL, exclusions: ExclusionEvaluator, initialStatus: QueueStatus, threshold: Date?,
        repository: any SyncRepositoryProtocol, bypassDebounce: Bool, enableLocalHashDedup: Bool
    ) async {
        count.withLock { $0 += 1 }
    }
}

private actor Counter {
    private var count = 0

    func next() -> Int {
        count += 1
        return count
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
