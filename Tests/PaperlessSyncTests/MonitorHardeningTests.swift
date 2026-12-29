// SPDX-License-Identifier: GPL-3.0-only
import CoreServices
import Foundation
@testable import PaperlessSyncCore
import XCTest

/// Thread-safe recording repository: tracks `addFile` and removal paths; removals can be slowed.
private final class RecordingMonitorRepo: @unchecked Sendable, SyncRepositoryProtocol {
    private let lock = NSLock()
    private var added: [String] = []
    private var removed: [String] = []
    private var removedDirs: [String] = []
    private var scanned: [String] = []
    var blockRemovals = false
    let notifications = DatabaseNotification()

    var addedPaths: [String] { lock.withLock { added } }
    var removedPaths: [String] { lock.withLock { removed } }
    var removedDirectories: [String] { lock.withLock { removedDirs } }
    var scannedPaths: [String] { lock.withLock { scanned } }

    func addFile(_ path: String, fileSize: Int64, initialStatus: QueueStatus, skippedReason: String?) throws -> Bool {
        lock.withLock { added.append(path) }
        return true
    }
    func deletePendingOrFailed(path: String) throws {
        if blockRemovals { Thread.sleep(forTimeInterval: 1.0) }
        lock.withLock { removed.append(path) }
    }
    func deletePendingOrFailed(underDirectory directory: String) throws {
        lock.withLock { removedDirs.append(directory) }
    }
    func deleteNeverSent(underDirectory directory: String, keeping: [String]) throws {}
    func addFilesWithStatus(_ files: [ScannedFile], bypassDebounce: Bool) throws -> Int {
        lock.withLock { scanned.append(contentsOf: files.map(\.path)) }
        return files.count
    }
    func claimNextPendingBatch(debounce: Double, maxRetries: Int, limit: Int) throws -> [QueueItem] { [] }
    func setStatus(id: Int64, status: QueueStatus, error: String?, nextRetry: Double?, incrementRetry: Bool) throws {}
    func deferWithoutRetry(id: Int64, until: Date, freshFileSize: Int64, freshFileMtime: Double?, clearFileIdentity: Bool) throws {}
    func setSkipped(id: Int64, reason: String) throws {}; func releaseClaims(ids: [Int64], settledFor: Double) throws {}
    func resetAllFailures() throws {}
    func deleteItem(id: Int64) throws {}
    func count(status: QueueStatus?) throws -> Int { 0 }
    func resetAllProcessingItems() {}
    func resetExpiredLeases(leaseTimeout: Double) {}
    func retryItem(id: Int64) throws {}
    func setTerminalFailure(id: Int64, error: String) throws {}
    func fetchAwaitingConfirmation(limit: Int) throws -> [QueueItem] { [] }
    func setAwaitingConfirmation(id: Int64, taskID: String) throws {}
    func setAwaitingConfirmationByChecksum(id: Int64) throws {}
    func setTaskID(id: Int64, taskID: String?) throws {}
    func setDocumentID(id: Int64, documentID: Int?) throws {}
    func setConfirmationPollAfter(id: Int64, date: Date) throws {}
    func getDoneFilesLookup() throws -> [String: DoneFileIdentity] { [:] }
    func getHistory(limit: Int) throws -> [QueueItem] { [] }
    func getStats() throws -> UploadStats {
        // swiftlint:disable:next line_length
        UploadStats(totalUploaded: 0, totalFailed: 0, totalSkipped: 0, totalPending: 0, totalBytes: 0, avgRetries: 0, retryBacklog: 0, oldestPendingAgeSeconds: nil, lastSuccessfulUploadAt: nil)
    }
    func getDailyUploads(days: Int) throws -> [DailyUploadCount] { [] }
    func clearUploadHistory() throws {}
    func deleteUploads(status: QueueStatus) throws {}
    func deleteUploads(ids: [Int64]) throws {}
    func clearAllHashes() throws {}
    func fileHashExists(_ hash: String) throws -> Bool { false }
    func hasAwaitingConfirmation(hash: String, excludingID: Int64) throws -> Bool { false }
    func awaitingConfirmationTwin(hash: String, excludingID: Int64) throws -> (exists: Bool, nextPollAt: Double?) { (false, nil) }
    func setFileHash(id: Int64, hash: String) throws {}
    func pruneHistory(olderThanDays days: Int) throws {}
    func pruneHistory(limit: Int) throws {}
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func bump() { lock.withLock { value += 1 } }
}

/// Records scans; resync scans (`bypassDebounce == false`) can be held open to observe concurrency.
private final class GateScanner: FileScannerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var scans: [(path: String, bypass: Bool)] = []
    private var active = 0
    private var peak = 0
    private var resyncCalls = 0
    private var firstReleased = false
    private var allReleased = false
    private var hold = false

    var recorded: [(path: String, bypass: Bool)] { lock.withLock { scans } }
    var peakConcurrentResyncs: Int { lock.withLock { peak } }
    var resyncCallCount: Int { lock.withLock { resyncCalls } }
    func holdResyncs() { lock.withLock { hold = true } }
    func releaseFirst() { lock.withLock { firstReleased = true } }
    func releaseAll() { lock.withLock { allReleased = true; firstReleased = true } }

    // swiftlint:disable:next function_parameter_count
    func scanDirectory(
        path: URL, exclusions: ExclusionEvaluator, initialStatus: QueueStatus, threshold: Date?,
        repository: any SyncRepositoryProtocol, bypassDebounce: Bool, enableLocalHashDedup: Bool
    ) async {
        let index: Int = lock.withLock {
            scans.append((path.path, bypassDebounce))
            guard !bypassDebounce else { return -1 }
            resyncCalls += 1
            active += 1
            peak = max(peak, active)
            return resyncCalls
        }
        if index > 0 {
            while true {
                let go = lock.withLock { !hold || (index == 1 ? firstReleased : allReleased) }
                if go { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            lock.withLock { active -= 1 }
        }
    }
}

private func waitUntil(timeout: TimeInterval, _ condition: @escaping @Sendable () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return condition()
}

private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("monitor-hardening-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return URL(fileURLWithPath: FileMonitor.canonicalRoots([dir.path])[0], isDirectory: true)
}

// MARK: - Intake

final class IntakeOverflowAndRetryTests: XCTestCase {
    /// An unstable file past the cap must request a rescan instead of vanishing.
    func testUnstableOverflowRequestsResync() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let resyncs = Counter()
        let intake = FileEventIntake(
            syncRepo: RecordingMonitorRepo(), resync: { resyncs.bump() },
            settleDelay: .milliseconds(20), confirmDelay: .milliseconds(20), unstableRetryDelay: .seconds(30),
            minimumQuietPeriod: 3600, maxPendingPaths: 4096, maxUnstablePaths: 2
        )
        for index in 0..<7 {
            let path = dir.appendingPathComponent("f\(index).pdf").path
            try Data("x".utf8).write(to: URL(fileURLWithPath: path))
            intake.submit(path: path, exclusions: .none)
        }
        let requested = await waitUntil(timeout: 5) { resyncs.count >= 1 }
        intake.shutdown()
        XCTAssertTrue(requested, "files dropped from the unstable set must trigger a resync")
    }

    /// A file that is unreadable at the first sample but present at the second is retried, then queued.
    func testFileAppearingBetweenSamplesIsEventuallyQueued() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = RecordingMonitorRepo()
        let intake = FileEventIntake(
            syncRepo: repo, settleDelay: .milliseconds(100), confirmDelay: .milliseconds(500),
            unstableRetryDelay: .milliseconds(200), minimumQuietPeriod: 0
        )
        let path = dir.appendingPathComponent("late.pdf").path
        intake.submit(path: path, exclusions: .none)
        try await Task.sleep(for: .milliseconds(300))
        try Data("hello".utf8).write(to: URL(fileURLWithPath: path))
        let queued = await waitUntil(timeout: 6) { repo.addedPaths.contains(path) }
        intake.shutdown()
        XCTAssertTrue(queued, "a file created between the two samples must still be queued")
    }
}

// MARK: - Filtering and removal

final class EventFilteringAndRemovalTests: XCTestCase {
    func testPackageAncestorIsDetected() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pkg = dir.appendingPathComponent("Note.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        let inside = pkg.appendingPathComponent("a.txt").path
        let plain = dir.appendingPathComponent("b.txt").path
        XCTAssertTrue(FileMonitor.pathIsInsidePackage(inside, watchRoots: [dir.path]))
        XCTAssertFalse(FileMonitor.pathIsInsidePackage(plain, watchRoots: [dir.path]))
    }
    func testEventInsidePackageIsNotQueued() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pkg = dir.appendingPathComponent("Note.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        let inside = pkg.appendingPathComponent("a.txt").path
        let plain = dir.appendingPathComponent("b.txt").path
        try Data("x".utf8).write(to: URL(fileURLWithPath: inside))
        try Data("x".utf8).write(to: URL(fileURLWithPath: plain))
        let repo = RecordingMonitorRepo()
        let intake = FileEventIntake(
            syncRepo: repo, settleDelay: .milliseconds(20), confirmDelay: .milliseconds(20), minimumQuietPeriod: 0
        )
        for path in [inside, plain] {
            FileMonitor.handleFileEventStatic(path: path, exclusions: .none, watchRoots: [dir.path], intake: intake)
        }
        let plainQueued = await waitUntil(timeout: 5) { repo.addedPaths.contains(plain) }
        try await Task.sleep(for: .milliseconds(200))
        intake.shutdown()
        XCTAssertTrue(plainQueued)
        XCTAssertFalse(repo.addedPaths.contains(inside), "files inside a package are never queued by events")
    }

    /// The removal handler must return without waiting for the database.
    func testStaleRowRemoverReturnsWithoutBlocking() async throws {
        let repo = RecordingMonitorRepo()
        repo.blockRemovals = true
        let remove = FileMonitor.staleRowRemover(repo, directory: false)
        let start = Date()
        remove("/watch/gone.pdf")
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.05)
        let done = await waitUntil(timeout: 5) { repo.removedPaths == ["/watch/gone.pdf"] }
        XCTAssertTrue(done, "the removal still runs, off the callback queue")
    }

    func testStreamFlagsWatchTheRoot() {
        XCTAssertNotEqual(FileMonitor.streamCreateFlags & UInt32(kFSEventStreamCreateFlagWatchRoot), 0)
    }

    func testCanonicalRootsResolveSymlinksAndDedupe() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.deletingLastPathComponent().appendingPathComponent("link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        defer { try? FileManager.default.removeItem(at: link) }
        XCTAssertEqual(FileMonitor.canonicalRoots([link.path, dir.path]), [dir.path])
    }
}

// MARK: - Monitor

@MainActor
final class MonitorLifecycleTests: XCTestCase {
    private func makeMonitor(
        scanner: any FileScannerProtocol, repo: any SyncRepositoryProtocol, folders: [URL]
    ) -> FileMonitor {
        let suite = "monitor-hardening-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        defaults.removeObject(forKey: "watchFolderBookmarks")
        let permissionManager = PermissionManager(defaults: defaults)
        permissionManager.accessibleFolders = folders
        let settings = SyncSettings(permissionManager: permissionManager, defaults: defaults)
        return FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: settings, syncRepo: repo, permissionManager: permissionManager, fileScanner: scanner
        ))
    }

    func testStopMonitoringClearsPermissionError() {
        let monitor = makeMonitor(scanner: GateScanner(), repo: RecordingMonitorRepo(), folders: [])
        monitor.hasPermissionError = true
        monitor.startMonitoring()
        XCTAssertFalse(monitor.hasPermissionError)
    }

    /// A finished older resync must not clear the newer one, or a third drop runs a second concurrent scan.
    func testOlderResyncDoesNotClearNewerResyncTask() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scanner = GateScanner()
        scanner.holdResyncs()
        let monitor = makeMonitor(scanner: scanner, repo: RecordingMonitorRepo(), folders: [dir])
        monitor.resyncDelay = .milliseconds(30)
        monitor.startMonitoring()

        monitor.requestResyncAfterDroppedEvents()
        var ok = await waitUntil(timeout: 5) { scanner.resyncCallCount == 1 }
        XCTAssertTrue(ok)
        monitor.stopMonitoring()
        monitor.requestResyncAfterDroppedEvents()
        ok = await waitUntil(timeout: 5) { scanner.resyncCallCount == 2 }
        XCTAssertTrue(ok)

        scanner.releaseFirst()
        try await Task.sleep(for: .milliseconds(200))
        monitor.requestResyncAfterDroppedEvents()
        try await Task.sleep(for: .milliseconds(400))

        let peak = scanner.peakConcurrentResyncs
        let calls = scanner.resyncCallCount
        scanner.releaseAll()
        monitor.stopMonitoring()
        XCTAssertEqual(peak, 2, "only the older and the newer resync were ever concurrent, never a third")
        XCTAssertEqual(calls, 2, "the third drop is coalesced into the running resync")
    }

    /// A symlinked watch root is scanned under its canonical path, matching the paths FSEvents reports.
    func testSymlinkedRootIsScannedByCanonicalPath() async throws {
        let real = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: real) }
        let link = real.deletingLastPathComponent().appendingPathComponent("monitor-hardening-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: link) }

        let scanner = GateScanner()
        let monitor = makeMonitor(scanner: scanner, repo: RecordingMonitorRepo(), folders: [link])
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        _ = await waitUntil(timeout: 5) { !scanner.recorded.isEmpty }
        XCTAssertEqual(scanner.recorded.map(\.path), [real.path])
    }
}

// MARK: - Scan completion signal

/// Scanner whose startup scan can be held open and made to fail.
private final class SignalScanner: FileScannerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var released = true
    private var outcome = true
    func hold() { lock.withLock { released = false } }
    func release() { lock.withLock { released = true } }
    func setOutcome(_ value: Bool) { lock.withLock { outcome = value } }

    // swiftlint:disable:next function_parameter_count
    func scanDirectory(
        path: URL, exclusions: ExclusionEvaluator, initialStatus: QueueStatus, threshold: Date?,
        repository: any SyncRepositoryProtocol, bypassDebounce: Bool, enableLocalHashDedup: Bool
    ) async {
        _ = await scanDirectoryReportingSuccess(
            path: path, exclusions: exclusions, initialStatus: initialStatus, threshold: threshold,
            repository: repository, bypassDebounce: bypassDebounce, enableLocalHashDedup: enableLocalHashDedup)
    }

    // swiftlint:disable:next function_parameter_count
    func scanDirectoryReportingSuccess(
        path: URL, exclusions: ExclusionEvaluator, initialStatus: QueueStatus, threshold: Date?,
        repository: any SyncRepositoryProtocol, bypassDebounce: Bool, enableLocalHashDedup: Bool
    ) async -> Bool {
        while !lock.withLock({ released }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return lock.withLock { outcome }
    }
}

private final class SignalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Bool] = []
    var values: [Bool] { lock.withLock { items } }
    func append(_ value: Bool) { lock.withLock { items.append(value) } }
}

private func isolatedDefaults(_ prefix: String) -> UserDefaults {
    let suite = "\(prefix)-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite) ?? .standard
    defaults.removePersistentDomain(forName: suite)
    defaults.removeObject(forKey: "watchFolderBookmarks")
    return defaults
}

@MainActor
final class ScanCompletionSignalTests: XCTestCase {
    private func makeMonitor(scanner: SignalScanner, folders: [URL]) -> (FileMonitor, SignalLog) {
        let defaults = isolatedDefaults("scan-signal")
        let permissionManager = PermissionManager(defaults: defaults)
        permissionManager.accessibleFolders = folders
        let monitor = FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: SyncSettings(permissionManager: permissionManager, defaults: defaults),
            syncRepo: RecordingMonitorRepo(), permissionManager: permissionManager, fileScanner: scanner))
        let log = SignalLog()
        monitor.onScanCompletionChanged = { log.append($0) }
        return (monitor, log)
    }

    func testSignalIsFalseWhileScanRunsAndTrueOnlyWhenItFinishes() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scanner = SignalScanner()
        scanner.hold()
        let (monitor, log) = makeMonitor(scanner: scanner, folders: [dir])
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(log.values, [false], "a scan still running must not count as complete")
        scanner.release()
        let done = await waitUntil(timeout: 5) { log.values.last == true }
        XCTAssertTrue(done)
    }

    func testFailedScanNeverSignalsCompletion() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scanner = SignalScanner()
        scanner.setOutcome(false)
        let (monitor, log) = makeMonitor(scanner: scanner, folders: [dir])
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(log.values, [false])
    }

    func testCancelledScanNeverSignalsCompletion() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scanner = SignalScanner()
        scanner.hold()
        let (monitor, log) = makeMonitor(scanner: scanner, folders: [dir])
        monitor.startMonitoring()
        try await Task.sleep(for: .milliseconds(100))
        monitor.stopMonitoring()
        scanner.release()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(log.values.contains(true))
    }

    func testMissingRootKeepsScanIncomplete() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gone = dir.appendingPathComponent("unmounted", isDirectory: true)
        let (monitor, log) = makeMonitor(scanner: SignalScanner(), folders: [dir, gone])
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(log.values.contains(true), "a root that could not be scanned must block completion")
    }

    func testCleanScanOfEveryRootSignalsCompletion() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (monitor, log) = makeMonitor(scanner: SignalScanner(), folders: [dir])
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        let done = await waitUntil(timeout: 5) { log.values.last == true }
        XCTAssertTrue(done)
    }

    func testRealScannerReportsFailure() async throws {
        let missing = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
        let failed = await FileScanner().scanDirectoryReportingSuccess(
            path: missing, exclusions: .none, initialStatus: .pending, threshold: nil,
            repository: RecordingMonitorRepo(), bypassDebounce: true, enableLocalHashDedup: false)
        XCTAssertFalse(failed)
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fine = await FileScanner().scanDirectoryReportingSuccess(
            path: dir, exclusions: .none, initialStatus: .pending, threshold: nil,
            repository: RecordingMonitorRepo(), bypassDebounce: true, enableLocalHashDedup: false)
        XCTAssertTrue(fine)
    }

    func testMonitorSignalReachesTheLifecycleCoordinator() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let defaults = isolatedDefaults("scan-wire")
        let permissionManager = PermissionManager(defaults: defaults)
        let settings = SyncSettings(permissionManager: permissionManager, defaults: defaults)
        let lifecycle = LifecycleCoordinator(
            dbManager: db, syncRepo: CompositeSyncRepository(dbManager: db), syncSettings: settings,
            notificationManager: NotificationManager())
        let monitor = FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: settings, syncRepo: RecordingMonitorRepo(), permissionManager: permissionManager,
            fileScanner: SignalScanner()))
        let engine = SyncEngine(
            client: MockUploadClient(), syncRepo: MockQueueRepository(), cacheRepo: MockQueueRepository(),
            isOpenProvider: { true }, notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig()),
            progressReporter: MockProgressReporter())
        _ = AppControllerRuntimeCoordinator(
            startBackgroundWork: true, monitor: monitor, syncEngine: engine,
            uiOrchestrator: UIOrchestrator(windowCoordinator: MockWindowCoordinator()),
            lifecycleCoordinator: lifecycle, syncSettings: settings)
        XCTAssertFalse(lifecycle.sessionScannedAllRoots)
        monitor.startMonitoring()
        XCTAssertTrue(lifecycle.sessionScannedAllRoots, "no watch folders is a complete scan")
        monitor.onScanCompletionChanged?(false)
        XCTAssertFalse(lifecycle.sessionScannedAllRoots)
    }

    func testUnfinishedFirstRunStillRecordsItsStart() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let defaults = isolatedDefaults("scan-first")
        let settings = SyncSettings(permissionManager: PermissionManager(defaults: defaults), defaults: defaults)
        let lifecycle = LifecycleCoordinator(
            dbManager: db, syncRepo: CompositeSyncRepository(dbManager: db), syncSettings: settings,
            notificationManager: NotificationManager())
        XCTAssertEqual(settings.lastRunTime, .distantPast)
        lifecycle.sessionScannedAllRoots = false
        lifecycle.recordRunTime()
        XCTAssertNotEqual(settings.lastRunTime, .distantPast, "the next launch must not skip files added while closed")

        let old = Date(timeIntervalSince1970: 1_700_000_000)
        settings.lastRunTime = old
        lifecycle.recordRunTime()
        XCTAssertEqual(settings.lastRunTime, old, "an unfinished scan never advances an existing lastRunTime")
    }
}

// MARK: - Packages, canonical roots and removed roots

final class PackageAndRootTests: XCTestCase {
    func testDirectoryScanSkipsPackageContents() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pkg = dir.appendingPathComponent("Note.rtfd", isDirectory: true)
        let plain = dir.appendingPathComponent("Folder", isDirectory: true)
        for folder in [pkg, plain] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("a.txt"))
        }
        let repo = RecordingMonitorRepo()
        await FileMonitor.scanSubtrees(
            [pkg.path, plain.path], scanner: FileScanner(), exclusions: .none, repository: repo,
            enableLocalHashDedup: false, watchRoots: [dir.path])
        XCTAssertEqual(repo.scannedPaths, [plain.appendingPathComponent("a.txt").path])
    }

    private func makeLink(to real: URL) throws -> URL {
        let link = real.deletingLastPathComponent().appendingPathComponent("monitor-hardening-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        return link
    }

    func testExclusionRulesFollowCanonicalRoots() throws {
        let real = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: real) }
        let link = try makeLink(to: real)
        defer { try? FileManager.default.removeItem(at: link) }
        try FileManager.default.createDirectory(at: real.appendingPathComponent("skipme"), withIntermediateDirectories: true)

        var rules = ExclusionRules()
        rules.customRules = [CustomExclusionRule(kind: .specificFolder, value: link.appendingPathComponent("skipme").path)]
        let evaluator = ExclusionEvaluator(rules: rules, watchRoots: [link.path])
        let canonicalFile = real.appendingPathComponent("skipme/a.pdf").path
        XCTAssertTrue(evaluator.shouldExclude(path: canonicalFile), "a rule written through the symlink covers canonical paths")
    }

    func testRowsUnderACanonicalRootAreJudgedAgainstTheConfiguredLink() async throws {
        let real = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: real) }
        let link = try makeLink(to: real)
        defer { try? FileManager.default.removeItem(at: link) }
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let repo = CompositeSyncRepository(dbManager: db)
        let gone = real.appendingPathComponent("vanished/a.pdf").path
        _ = try repo.addFile(gone, fileSize: 8, initialStatus: .pending, skippedReason: nil)
        let item = try XCTUnwrap(try repo.getHistory(limit: 10).first { $0.filePath == gone })
        let engine = SyncEngine(
            client: MockUploadClient(), syncRepo: MockQueueRepository(), cacheRepo: MockQueueRepository(),
            isOpenProvider: { true }, notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig()),
            progressReporter: MockProgressReporter())
        let deleted = await engine.missingFileIsDeleted(item, watchPaths: [link.path])
        XCTAssertTrue(deleted, "a vanished subfolder under a symlinked root counts as deleted")
    }

    func testRootChangedNoticeForAMissingRootDropsItsRows() {
        let changed = UInt32(kFSEventStreamEventFlagRootChanged)
        XCTAssertTrue(FileMonitor.watchRootWentAway(flags: changed, exists: false))
        XCTAssertFalse(FileMonitor.watchRootWentAway(flags: changed, exists: true))
        XCTAssertFalse(FileMonitor.watchRootWentAway(flags: UInt32(kFSEventStreamEventFlagItemCreated), exists: false))
    }
}

/// End-to-end: a real FSEvents stream over private temp roots, polled with generous timeouts.
@MainActor
final class RenamedRootEndToEndTests: XCTestCase {
    func testRenamingAWatchRootClearsItsRowsAndRescansTheRest() async throws {
        let parent = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let rootA = parent.appendingPathComponent("A", isDirectory: true)
        let rootB = parent.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let defaults = isolatedDefaults("renamed-root")
        let permissionManager = PermissionManager(defaults: defaults)
        permissionManager.accessibleFolders = [rootA, rootB]
        let scanner = GateScanner()
        let repo = RecordingMonitorRepo()
        let monitor = FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: SyncSettings(permissionManager: permissionManager, defaults: defaults),
            syncRepo: repo, permissionManager: permissionManager, fileScanner: scanner))
        monitor.resyncDelay = .milliseconds(50)
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        try await Task.sleep(for: .seconds(3))

        try FileManager.default.moveItem(at: rootA, to: parent.appendingPathComponent("A-renamed"))
        let cleared = await waitUntil(timeout: 30) { repo.removedDirectories.contains(rootA.path) }
        XCTAssertTrue(cleared, "rows under the renamed root must be dropped")
        let rescanned = await waitUntil(timeout: 30) { scanner.resyncCallCount >= 1 }
        XCTAssertTrue(rescanned, "a renamed watch root must trigger a resync")
    }
}
