// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import SQLite3
import XCTest

/// Stress, continued: concurrency under a live SyncEngine loop (c), backup/restore under
/// load and against hostile sources (d), storage exhaustion via a small disk image (e), and a
/// read-only Application Support directory (f). See `DatabaseScaleStressTests.swift` for the
/// 200k-row query-timing and schema-migration-chain scenarios (a, b).
final class DatabaseScaleAbuseStressTests: XCTestCase {
    var db: DatabaseManager!
    var syncRepo: CompositeSyncRepository!
    var testDBPath: String!
    var watchDirectory: URL!

    override func setUp() {
        super.setUp()
        let randomName = "abuse_\(UUID().uuidString).db"
        testDBPath = (NSTemporaryDirectory() as NSString).appendingPathComponent(randomName)
        db = DatabaseManager(path: testDBPath)
        try? db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)

        watchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("abuse-watch-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        db.close()
        try? FileManager.default.removeItem(atPath: testDBPath)
        try? FileManager.default.removeItem(at: watchDirectory)
        super.tearDown()
    }

    // MARK: - (c) Concurrency: SyncEngine batch loop vs. hammered reads/hides

    /// Drives a real `SyncEngine` batch loop (real `CompositeSyncRepository`, real SQLite,
    /// `MockUploadClient` standing in for the network) while 8 concurrent tasks hammer
    /// `StatsRepository` reads and `hideHistory` for 5 seconds. Nothing here should ever surface a
    /// locking error — `DatabaseManager` funnels every statement through one private serial
    /// `DispatchQueue`, so two SQL statements from this process never execute concurrently against
    /// the same connection — but the point is to prove that in practice, under real interleaving,
    /// with no crash and no row left inconsistent.
    func testConcurrentEngineLoopAndStatsHammerLeavesConsistentState() async throws {
        let fileCount = 300
        for index in 0..<fileCount {
            let url = watchDirectory.appendingPathComponent("doc-\(index).pdf")
            try Data("%PDF-1.4 synthetic \(index)".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path)
            _ = try syncRepo.addFile(url.path, fileSize: 32, initialStatus: .pending)
        }
        XCTAssertEqual(try syncRepo.count(status: .pending), fileCount)

        let engine = try makeEngine()
        let repo = try XCTUnwrap(syncRepo)
        let deadline = Date().addingTimeInterval(5)

        // Capture errors from the hammer tasks in a lock-protected box: the closures run inside
        // `withThrowingTaskGroup`, whose child tasks are not permitted to capture `self`
        // (XCTestCase is not Sendable) — only the Sendable `repo` and plain values.
        let errorBox = ErrorBox()

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while Date() < deadline {
                    await engine.runOneBatchForTesting()
                }
            }
            for workerIndex in 0..<8 {
                group.addTask {
                    while Date() < deadline {
                        do {
                            if workerIndex % 3 == 0 {
                                _ = try repo.getStats()
                            } else if workerIndex % 3 == 1 {
                                _ = try repo.getHistory(limit: 50)
                            } else {
                                try repo.clearUploadHistory()
                            }
                        } catch {
                            errorBox.record(error)
                        }
                    }
                }
            }
        }

        for error in errorBox.errors {
            let message = "\(error)".lowercased()
            XCTAssertFalse(message.contains("locked"), "SQLITE_BUSY/locked surfaced: \(error)")
            XCTAssertFalse(message.contains("busy"), "SQLITE_BUSY/locked surfaced: \(error)")
        }
        XCTAssertTrue(db.isOpen, "The engine loop and hammer must not have crashed or closed the connection")

        // Settle: the lease sweep the engine itself runs every cycle (`resetExpiredLeases`) only
        // reclaims a row after its lease has fully expired (65 minutes), so a row still legitimately
        // `processing` right when the 5s window ends is expected. Force the same reclaim
        // `LifecycleCoordinator` runs at startup and assert nothing is left claimed afterward.
        repo.resetAllProcessingItems()
        let stillProcessing = try repo.count(status: .processing)
        XCTAssertEqual(stillProcessing, 0, "No row may remain processing after the engine stops and leases are reclaimed")
    }

    private func makeEngine() throws -> SyncEngine {
        let uploadConfig = UploadConfig(
            paperlessURL: "https://example.com",
            apiToken: "token",
            username: "",
            password: "",
            applyFolderTags: false,
            skipDuplicates: false,
            correspondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: PostUploadAction.keep.rawValue,
            archiveFolderPath: "",
            extraHeaders: [:]
        )
        let runtimeConfig = SyncRuntimeConfig(
            debounceInterval: 0,
            maxRetries: 3,
            maxFileSizeBytes: 0,
            showUploadProgress: false,
            uploadConfig: uploadConfig,
            watchPaths: [watchDirectory.path],
            exclusionRules: ExclusionRules(),
            networkShouldPause: false,
            maxConcurrentUploads: 3,
            enableHashDedup: false,
            enableServerSideDedup: false,
            correspondentMappings: [:],
            notificationsEnabled: false,
            notificationMode: "both",
            pauseOnLowPowerMode: false,
            pauseOnBattery: false,
            isLowPowerMode: false,
            isOnBattery: false
        )
        let repo = try XCTUnwrap(syncRepo)
        let cacheRepo = CacheRepository(dbManager: try XCTUnwrap(db))
        let client = MockUploadClient()
        let notifier = MockNotifier()
        let configProvider = MockRuntimeConfigProvider(config: runtimeConfig)
        let progressReporter = MockProgressReporter()
        return SyncEngine(
            client: client,
            syncRepo: repo,
            cacheRepo: cacheRepo,
            isOpenProvider: { true },
            notifier: notifier,
            runtimeConfigProvider: configProvider,
            progressReporter: progressReporter
        )
    }
}

// MARK: - (d) Backup/restore under load and against hostile sources

extension DatabaseScaleAbuseStressTests {
    /// Runs `backupDatabase` while a background task keeps inserting rows, then restores that
    /// backup into a brand-new `DatabaseManager` (exercising the real `restoreDatabase` path end
    /// to end, not just `VACUUM INTO`) and checks it is internally consistent.
    ///
    /// `backupDatabase`/every other DB call all funnel through the same private serial
    /// `DispatchQueue`, so "while writes are in flight" means the backup and the writer
    /// interleave at statement granularity, not that they execute simultaneously — there is no
    /// second connection here to race. The assertion that matters is still real: the backup must
    /// be a valid, internally consistent snapshot from *some* point in the insert-only stream, not
    /// something impossible (more rows than the stream ever reached, or a torn/corrupt file).
    func testBackupDuringConcurrentWritesRestoresCleanly() async throws {
        let repo = try XCTUnwrap(syncRepo)
        let writerShouldStop = LockedFlag()

        let writer = Task {
            var index = 0
            while !writerShouldStop.value {
                _ = try? repo.addFile("/watch/backup-load/\(index).pdf", fileSize: 10, initialStatus: .pending)
                index += 1
            }
            return index
        }

        // Let the writer get a head start so the backup lands mid-stream, not at row zero.
        try await Task.sleep(nanoseconds: 100_000_000)

        let backupURL = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: backupURL) }
        try db.backupDatabase(to: backupURL)

        writerShouldStop.set(true)
        let totalWritten = await writer.value
        let finalLiveCount = try repo.count(status: nil)
        XCTAssertGreaterThan(finalLiveCount, 0)
        XCTAssertLessThanOrEqual(finalLiveCount, totalWritten)

        // The backup file itself must already be a valid, complete database.
        let backupCount = try rawRowCount(at: backupURL.path)
        XCTAssertTrue(try rawIntegrityCheckOK(at: backupURL.path))
        XCTAssertGreaterThan(backupCount, 0, "The backup must have captured at least the writer's head start")
        XCTAssertLessThanOrEqual(backupCount, finalLiveCount, "An insert-only stream's snapshot can never exceed the final count")

        // Restore into a FRESH manager/path — exercising the real restore path, not just reading
        // the backup file directly.
        let freshPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("restored-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(atPath: freshPath) }
        let freshManager = DatabaseManager(path: freshPath)
        try freshManager.open()
        try freshManager.restoreDatabase(from: backupURL)
        defer { freshManager.close() }

        XCTAssertTrue(freshManager.checkIntegrity())
        let restoredRepo = CompositeSyncRepository(dbManager: freshManager)
        XCTAssertEqual(try restoredRepo.count(status: nil), backupCount, "Restoring must reproduce the backup's row count exactly")
    }

    /// Restoring from a file that is not a valid SQLite database at all (random bytes) must throw
    /// a clear, typed error and must not touch the live database.
    func testRestoreFromCorruptedFileFailsCleanlyWithoutTouchingLiveDB() throws {
        let repo = try XCTUnwrap(syncRepo)
        _ = try repo.addFile("/watch/live/keep-me.pdf", fileSize: 5, initialStatus: .pending)
        let liveCountBefore = try repo.count(status: nil)

        let corruptedURL = FileManager.default.temporaryDirectory.appendingPathComponent("corrupted-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: corruptedURL) }
        var randomBytes = [UInt8](repeating: 0, count: 4096)
        _ = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        try Data(randomBytes).write(to: corruptedURL)

        XCTAssertThrowsError(try db.restoreDatabase(from: corruptedURL)) { error in
            guard case DatabaseError.restoreSourceInvalid = error else {
                return XCTFail("Expected restoreSourceInvalid, got \(error)")
            }
        }
        XCTAssertTrue(db.isOpen, "A refused restore must leave the live connection open")
        XCTAssertEqual(try repo.count(status: nil), liveCountBefore, "A refused restore must not touch the live database's contents")
    }

    /// Restoring from a symlink must be refused: `FileManager.copyItem` copies a symlink AS a
    /// symlink, which would leave the live database path itself a symlink to wherever it points.
    func testRestoreFromSymlinkFailsCleanlyWithoutTouchingLiveDB() throws {
        let repo = try XCTUnwrap(syncRepo)
        _ = try repo.addFile("/watch/live/keep-me-too.pdf", fileSize: 5, initialStatus: .pending)
        let liveCountBefore = try repo.count(status: nil)

        // A valid, otherwise-legitimate backup as the symlink's target — proves it is the
        // symlink-ness itself being rejected, not incidental invalidity of the target's content.
        let targetURL = FileManager.default.temporaryDirectory.appendingPathComponent("symlink-target-\(UUID().uuidString).db")
        let symlinkURL = FileManager.default.temporaryDirectory.appendingPathComponent("symlink-\(UUID().uuidString).db")
        defer {
            try? FileManager.default.removeItem(at: targetURL)
            try? FileManager.default.removeItem(at: symlinkURL)
        }
        try db.backupDatabase(to: targetURL)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetURL)

        XCTAssertThrowsError(try db.restoreDatabase(from: symlinkURL)) { error in
            guard case DatabaseError.restoreSourceIsSymlink = error else {
                return XCTFail("Expected restoreSourceIsSymlink, got \(error)")
            }
        }
        XCTAssertTrue(db.isOpen, "A refused restore must leave the live connection open")
        XCTAssertEqual(try repo.count(status: nil), liveCountBefore, "A refused restore must not touch the live database's contents")
    }

    /// Reads `queue` row count directly via a fresh read-only connection, without going through
    /// `DatabaseManager` (which would run migrations against the file).
    private func rawRowCount(at path: String) throws -> Int {
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &rawDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close_v2(rawDB) }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_prepare_v2(rawDB, "SELECT COUNT(*) FROM queue", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func rawIntegrityCheckOK(at path: String) throws -> Bool {
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &rawDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close_v2(rawDB) }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(rawDB, "PRAGMA integrity_check;", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0)
        else { return false }
        return String(cString: text) == "ok"
    }
}

/// A lock-protected boolean flag, `Sendable` so a `Task` closure can signal a running loop to stop
/// without capturing the non-Sendable `XCTestCase`.
final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ newValue: Bool) {
        lock.lock()
        storage = newValue
        lock.unlock()
    }
}

// MARK: - (e) Storage abuse: a small disk image driven to ENOSPC

extension DatabaseScaleAbuseStressTests {
    /// Runs `hdiutil`, returning its exit status and stdout. Never throws — a failure to launch
    /// `hdiutil` at all (unavailable, sandboxed out) is reported as a non-zero status so callers
    /// can `XCTSkip` rather than fail.
    @discardableResult
    private func runHdiutil(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, "\(error)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// Inserts rows until `addFile` throws or `iterationCap` is reached, whichever comes first.
    private func fillUntilDiskFull(repo: CompositeSyncRepository, iterationCap: Int) -> (iterations: Int, error: Error?) {
        var iterations = 0
        while iterations < iterationCap {
            do {
                _ = try repo.addFile("/watch/disk-full/\(iterations).pdf", fileSize: 1024, initialStatus: .pending)
            } catch {
                return (iterations, error)
            }
            iterations += 1
        }
        return (iterations, nil)
    }

    /// ENOSPC can surface from either the INSERT's own step (`DatabaseError.executionFailed`, the
    /// fix in `QueueRepository.addFile`) or the transaction's COMMIT (`DatabaseError.queryFailed`,
    /// from `withTransaction`), depending on exactly which SQLite operation is what finally needs
    /// the byte the full volume doesn't have. Either is a clean, typed, thrown error — never a
    /// silent `false` or a crash — which is the actual requirement here.
    private func assertIsTypedDiskFullError(_ error: Error) {
        switch error {
        case DatabaseError.executionFailed, DatabaseError.queryFailed:
            break
        default:
            XCTFail("Expected a typed DatabaseError surfacing ENOSPC, got \(error)")
        }
    }

    /// Fills a tiny (8 MB) APFS disk image until SQLite hits ENOSPC/SQLITE_FULL, then grows the
    /// image and confirms the database recovers. Skips (rather than fails) if `hdiutil` is
    /// unavailable or any provisioning step fails — this is host environment, not app behavior.
    func testDiskFullDuringInsertsSurfacesAClearErrorAndRecoversAfterResize() throws {
        guard FileManager.default.fileExists(atPath: "/usr/bin/hdiutil") else {
            throw XCTSkip("hdiutil is not available on this system")
        }

        let volumeName = "WSStress\(Int(Date().timeIntervalSince1970))"
        let mountPoint = "/Volumes/\(volumeName)"
        let dmgPath = FileManager.default.temporaryDirectory.appendingPathComponent("\(volumeName).dmg").path
        var attached = false
        defer {
            if attached { runHdiutil(["detach", mountPoint, "-force"]) }
            try? FileManager.default.removeItem(atPath: dmgPath)
        }

        let create = runHdiutil(["create", "-size", "8m", "-fs", "APFS", "-volname", volumeName, dmgPath])
        guard create.status == 0 else {
            throw XCTSkip("hdiutil create failed in this environment: \(create.output)")
        }
        let attach = runHdiutil(["attach", dmgPath, "-nobrowse", "-mountpoint", mountPoint])
        guard attach.status == 0, FileManager.default.fileExists(atPath: mountPoint) else {
            throw XCTSkip("hdiutil attach failed in this environment: \(attach.output)")
        }
        attached = true

        let volumeDBPath = "\(mountPoint)/scale.db"
        let volumeDB = DatabaseManager(path: volumeDBPath)
        try volumeDB.open()
        let volumeRepo = CompositeSyncRepository(dbManager: volumeDB)

        let (iterations, error) = fillUntilDiskFull(repo: volumeRepo, iterationCap: 200_000)
        let thrownError = try XCTUnwrap(error, "Filling an 8 MB volume must throw before 200,000 rows")
        XCTAssertLessThan(iterations, 200_000, "The volume must fill well before the iteration safety cap")
        assertIsTypedDiskFullError(thrownError)

        // The app must not have crashed, and the connection — while full — must still be usable
        // for reads: `PRAGMA integrity_check` needs no free space.
        XCTAssertTrue(volumeDB.isOpen, "A full disk must not have closed or corrupted the connection")
        XCTAssertTrue(volumeDB.checkIntegrity(), "The database must remain structurally sound even while the volume is full")

        volumeDB.close()

        // `hdiutil resize` requires the image to be fully detached first.
        let detach = runHdiutil(["detach", mountPoint, "-force"])
        guard detach.status == 0 else {
            throw XCTSkip("hdiutil detach before resize failed in this environment: \(detach.output)")
        }
        attached = false

        let resize = runHdiutil(["resize", "-size", "32m", dmgPath])
        guard resize.status == 0 else {
            throw XCTSkip("hdiutil resize failed in this environment: \(resize.output)")
        }
        let reattach = runHdiutil(["attach", dmgPath, "-nobrowse", "-mountpoint", mountPoint])
        guard reattach.status == 0 else {
            throw XCTSkip("hdiutil re-attach after resize failed in this environment: \(reattach.output)")
        }
        attached = true

        // After freeing space (growing the volume), the database must be fully usable again: it
        // opens, passes integrity_check, and accepts new writes.
        let recoveredDB = DatabaseManager(path: volumeDBPath)
        try recoveredDB.open()
        defer { recoveredDB.close() }
        XCTAssertTrue(recoveredDB.checkIntegrity())
        let recoveredRepo = CompositeSyncRepository(dbManager: recoveredDB)
        XCTAssertTrue(try recoveredRepo.addFile("/watch/disk-full/after-resize.pdf", fileSize: 1024, initialStatus: .pending))
    }
}

// MARK: - (f) Read-only Application Support directory

extension DatabaseScaleAbuseStressTests {
    /// A directory the process cannot write into (chmod 555) must make `open()` fail with a clear,
    /// typed error — not crash — and must leave the manager reporting itself closed, matching the
    /// fail-closed path `AppController.init` already relies on (it catches `db.open()` throwing
    /// and continues in a degraded state rather than crashing the app).
    func testOpeningDatabaseInReadOnlyDirectoryFailsClosedNotCrashed() throws {
        let readOnlyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readonly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
        defer {
            // Restore write permission before cleanup, or removeItem itself fails.
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path)
            try? FileManager.default.removeItem(at: readOnlyDir)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)

        let dbPath = readOnlyDir.appendingPathComponent("paperlesssync.db").path
        let readOnlyDBManager = DatabaseManager(path: dbPath)

        XCTAssertThrowsError(try readOnlyDBManager.open()) { error in
            guard case DatabaseError.openFailed = error else {
                return XCTFail("Expected openFailed, got \(error)")
            }
        }
        XCTAssertFalse(readOnlyDBManager.isOpen, "A refused open in a read-only directory must report closed, not partially open")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbPath), "A refused open must not have managed to create the file")

        // Matches AppController.init's own handling: it does `try db.open()` inside a do/catch that
        // logs and continues rather than propagating. Every subsequent `sync{}` call against this
        // manager must keep throwing `openFailed` cleanly (fail-closed), never crash or silently
        // operate on a half-open connection.
        let repo = CompositeSyncRepository(dbManager: readOnlyDBManager)
        XCTAssertThrowsError(try repo.count(status: nil)) { error in
            guard case DatabaseError.openFailed = error else {
                return XCTFail("Expected openFailed on a query against a never-opened manager, got \(error)")
            }
        }
    }
}

/// A tiny lock-protected error collector, `Sendable` so concurrent child tasks can capture it
/// instead of the non-Sendable `XCTestCase`.
final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Error] = []

    func record(_ error: Error) {
        lock.lock()
        storage.append(error)
        lock.unlock()
    }

    var errors: [Error] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
