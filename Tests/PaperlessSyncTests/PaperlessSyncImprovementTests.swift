// SPDX-License-Identifier: GPL-3.0-only
import SQLite3
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

final class PaperlessSyncImprovementTests: XCTestCase {
    
    // MARK: - Task 2: DB Recovery Tests
    
    func testDatabaseCorruptionRecovery() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }
        
        let dbPath = tempDir.appendingPathComponent("test.db").path
        
        // 1. Create a valid DB and add some data
        var db: DatabaseManager? = DatabaseManager(path: dbPath)
        try db?.open()
        if let db = db {
            let syncRepo = CompositeSyncRepository(dbManager: db)
            _ = try syncRepo.addFile("/tmp/test1.pdf", fileSize: 0, initialStatus: .pending)
        }
        db?.close()
        db = nil
        
        // 2. Corrupt the DB file by writing junk to it
        let junk = Data(repeating: 0x41, count: 1024)
        try junk.write(to: URL(fileURLWithPath: dbPath))
        
        // 3. Re-open the DB. It should detect corruption and reset.
        db = DatabaseManager(path: dbPath)
        try db?.open()
        
        XCTAssertTrue(db?.wasCorruptedAndReset ?? false, "DB should report it was corrupted and reset")
        XCTAssertTrue(db?.isOpen ?? false, "DB should be open after reset")
        
        // 4. Verify original file was renamed to .corrupted_...
        let contents = try fm.contentsOfDirectory(atPath: tempDir.path)
        let corruptedFiles = contents.filter { $0.contains(".corrupted_") }
        XCTAssertFalse(corruptedFiles.isEmpty, "Corrupted DB file should have been preserved with a timestamped name")
        
        // 5. Verify the new DB is empty
        if let db = db {
            let syncRepo = CompositeSyncRepository(dbManager: db)
            let count = try syncRepo.count(status: .pending)
            XCTAssertEqual(count, 0, "New DB should be empty after reset")
        }
        
        db?.close()
    }

    /// Item 14: the -wal/-shm sidecars of a corrupted database must move alongside it, not stay
    /// behind under the original name — otherwise SQLite replays their frames into the fresh
    /// database created right after, working the corruption straight back in.
    func testDatabaseCorruptionRecoveryMovesWALAndSHMSidecars() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("test.db").path
        try Data(repeating: 0x41, count: 1024).write(to: URL(fileURLWithPath: dbPath))
        // Sidecars a WAL-mode database would have left behind alongside the corrupted file.
        try Data("wal-frames".utf8).write(to: URL(fileURLWithPath: dbPath + "-wal"))
        try Data("shm-index".utf8).write(to: URL(fileURLWithPath: dbPath + "-shm"))

        let db = DatabaseManager(path: dbPath)
        try db.open()
        defer { db.close() }

        XCTAssertTrue(db.wasCorruptedAndReset)
        // The fresh database enables WAL mode on open, which legitimately creates its own new,
        // empty -wal/-shm pair — so the assertion is on CONTENT, not existence: the old sidecar
        // bytes must not still be sitting under the original name.
        let walAfter = try? Data(contentsOf: URL(fileURLWithPath: dbPath + "-wal"))
        XCTAssertNotEqual(walAfter, Data("wal-frames".utf8), "The old -wal content must not survive under the new name")
        let shmAfter = try? Data(contentsOf: URL(fileURLWithPath: dbPath + "-shm"))
        XCTAssertNotEqual(shmAfter, Data("shm-index".utf8), "The old -shm content must not survive under the new name")

        let contents = try fm.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(contents.contains { $0.contains(".corrupted_") && $0.hasSuffix("-wal") })
        XCTAssertTrue(contents.contains { $0.contains(".corrupted_") && $0.hasSuffix("-shm") })
    }

    /// Item 14: `idx_file_hash` must be created AFTER the migration that adds `file_hash` to a
    /// database old enough not to have the column — creating the index any earlier throws "no such
    /// column: file_hash" against a table `CREATE TABLE IF NOT EXISTS` left untouched.
    func testOpeningAPreFileHashDatabaseSucceedsAndBuildsTheIndex() throws {
        let fm = FileManager.default
        let dbPath = fm.temporaryDirectory.appendingPathComponent("legacy-\(UUID().uuidString).db").path
        defer { try? fm.removeItem(atPath: dbPath) }

        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &raw), SQLITE_OK)
        let createSQL = """
        CREATE TABLE queue (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            file_path TEXT NOT NULL UNIQUE,
            status TEXT NOT NULL DEFAULT 'pending',
            retries INTEGER DEFAULT 0,
            last_error TEXT,
            next_retry_at REAL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            processed_at REAL
        );
        """
        XCTAssertEqual(sqlite3_exec(raw, createSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(raw)

        let db = DatabaseManager(path: dbPath)
        try db.open()
        defer { db.close() }

        XCTAssertTrue(db.isOpen)
        let queueColumns = try db.getColumnNames(table: "queue")
        XCTAssertTrue(queueColumns.contains("file_hash"))

        let indexExists = try db.sync { handle -> Bool in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(
                handle, "SELECT 1 FROM sqlite_master WHERE type='index' AND name='idx_file_hash'", -1, &stmt, nil
            ) == SQLITE_OK else { return false }
            return sqlite3_step(stmt) == SQLITE_ROW
        }
        XCTAssertTrue(indexExists, "idx_file_hash must exist once the migration has added file_hash")
    }

    /// Item 14: restoring a database must not leave the REPLACED database's -wal/-shm sidecars
    /// behind under the new database's name — SQLite would replay their old frames into the just
    /// restored file on next open, reintroducing exactly what the restore was meant to discard.
    func testRestoreDatabaseRemovesTheReplacedDatabasesSidecars() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("live.db").path
        let db = DatabaseManager(path: dbPath)
        try db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        _ = try syncRepo.addFile("/tmp/pre-restore.pdf", fileSize: 0, initialStatus: .pending)

        // A sidecar the live (soon to be replaced) database left behind.
        try Data("stale-wal-frames".utf8).write(to: URL(fileURLWithPath: dbPath + "-wal"))

        let backupURL = tempDir.appendingPathComponent("backup.db")
        try db.backupDatabase(to: backupURL)

        try db.restoreDatabase(from: backupURL)
        defer { db.close() }

        // The restored database also enables WAL mode on open, legitimately creating its own new
        // -wal — the assertion is that the OLD content is gone, not that no file exists there.
        let walAfter = try? Data(contentsOf: URL(fileURLWithPath: dbPath + "-wal"))
        XCTAssertNotEqual(
            walAfter, Data("stale-wal-frames".utf8),
            "The replaced database's -wal content must not survive to be replayed into the restored file"
        )
        XCTAssertTrue(db.isOpen)
    }

    /// `restoreDatabase` must run close-copy-open as a single atomic unit on the db queue: a
    /// concurrent `dbManager.sync {}` (as the running SyncEngine issues every cycle) must either
    /// complete entirely before the restore starts or entirely after it finishes, never see the
    /// handle mid-swap and throw `openFailed`.
    func testRestoreDatabaseIsAtomicUnderConcurrentQueries() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("live.db").path
        let db = DatabaseManager(path: dbPath)
        try db.open()
        defer { db.close() }

        let backupURL = tempDir.appendingPathComponent("backup.db")
        try db.backupDatabase(to: backupURL)

        final class FailureBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _errors: [Error] = []
            func record(_ error: Error) {
                lock.lock()
                _errors.append(error)
                lock.unlock()
            }
            var errors: [Error] {
                lock.lock()
                defer { lock.unlock() }
                return _errors
            }
        }
        let failures = FailureBox()

        let iterations = 300
        DispatchQueue.concurrentPerform(iterations: iterations) { index in
            if index == iterations / 2 {
                do {
                    try db.restoreDatabase(from: backupURL)
                } catch {
                    failures.record(error)
                }
            } else {
                do {
                    _ = try db.sync { handle -> Int in
                        var stmt: OpaquePointer?
                        defer { sqlite3_finalize(stmt) }
                        guard sqlite3_prepare_v2(handle, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else {
                            return 0
                        }
                        sqlite3_step(stmt)
                        return 0
                    }
                } catch {
                    failures.record(error)
                }
            }
        }

        XCTAssertTrue(
            failures.errors.isEmpty,
            "Concurrent queries must never observe the database mid-restore: \(failures.errors)"
        )
        XCTAssertTrue(db.isOpen)
    }

    // MARK: - Task 3: File Monitor Permission Tests
    
    @MainActor
    func testFileMonitorPermissionError() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }
        
        let permissionManager = PermissionManager()
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let syncSettings = SyncSettings(permissionManager: permissionManager)
        let fileScanner = FileScanner()
        
        let monitor = FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: syncSettings, 
            syncRepo: syncRepo, 
            permissionManager: permissionManager,
            fileScanner: fileScanner
        ))
        
        // Case 1: All paths valid
        let validPath = tempDir.path
        _ = syncSettings.addWatchPath(URL(fileURLWithPath: validPath))
        
        // Ensure Combine update propagates
        try await Task.sleep(nanoseconds: 100_000_000) // 100ms
        
        monitor.startMonitoring()
        XCTAssertFalse(monitor.hasPermissionError, "Should not have permission error for valid path")
        monitor.stopMonitoring()
        
        // Case 2: Path exists but we'll mock its readability check
        syncSettings.removeWatchPath(validPath, queue: syncRepo)
        
        let unreadableDir = tempDir.appendingPathComponent("unreadable")
        try fm.createDirectory(at: unreadableDir, withIntermediateDirectories: true)
        
        // Add it while it is still readable so it gets added to the config
        _ = syncSettings.addWatchPath(unreadableDir)
        // Unresolvable bookmarks are kept by design, so remove it or every later test inherits it.
        defer { syncSettings.removeWatchPath(unreadableDir.path, queue: syncRepo) }
        try await Task.sleep(nanoseconds: 100_000_000) // 100ms
        
        // NOW make it unreadable
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableDir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadableDir.path) }
        
        monitor.startMonitoring()
        
        XCTAssertTrue(monitor.hasPermissionError, "Should detect permission error for unreadable directory")
        monitor.stopMonitoring()
    }
}

extension PaperlessSyncImprovementTests {
    /// Restoring "from" the live database file must be refused up front: the swap deletes the
    /// live file before copying, so accepting it would destroy the only copy.
    func testRestoreDatabaseRefusesTheLiveDatabaseAsSource() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-self-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("live.db").path
        let db = DatabaseManager(path: dbPath)
        try db.open()
        defer { db.close() }
        let syncRepo = CompositeSyncRepository(dbManager: db)
        _ = try syncRepo.addFile("/tmp/keep-me.pdf", fileSize: 0, initialStatus: .pending)

        XCTAssertThrowsError(try db.restoreDatabase(from: URL(fileURLWithPath: dbPath))) { error in
            guard case DatabaseError.restoreSourceIsLiveDatabase = error else {
                return XCTFail("Expected restoreSourceIsLiveDatabase, got \(error)")
            }
        }
        XCTAssertTrue(db.isOpen)
        XCTAssertEqual(try syncRepo.count(status: .pending), 1, "Live data must be untouched")
    }
}
