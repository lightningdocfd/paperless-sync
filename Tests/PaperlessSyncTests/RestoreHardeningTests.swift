// SPDX-License-Identifier: GPL-3.0-only
//
//  RestoreHardeningTests.swift
//  restoreDatabase must reject non-Paperless Sync sources and leave the live database intact on any failure.

import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

final class RestoreHardeningTests: XCTestCase {
    private var dir = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("restore-hardening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeLive(files: [String]) throws -> (DatabaseManager, CompositeSyncRepository) {
        let db = DatabaseManager(path: dir.appendingPathComponent("live.db").path)
        try db.open()
        let repo = CompositeSyncRepository(dbManager: db)
        for file in files { _ = try repo.addFile(file, fileSize: 1) }
        return (db, repo)
    }

    private func queueCount(_ db: DatabaseManager) throws -> Int {
        try db.sync { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM queue;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed
            }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw DatabaseError.stepFailed(0) }
            return Int(sqlite3_column_int(stmt, 0))
        }
    }

    private func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".restore-") }
    }

    func testEmptyFileIsRejectedAndLiveDatabaseUntouched() throws {
        let (db, _) = try makeLive(files: ["/tmp/a.pdf", "/tmp/b.pdf"])
        defer { db.close() }
        let empty = dir.appendingPathComponent("empty.db")
        FileManager.default.createFile(atPath: empty.path, contents: Data())

        XCTAssertThrowsError(try db.restoreDatabase(from: empty)) { error in
            guard case DatabaseError.restoreSourceInvalid = error else { return XCTFail("got \(error)") }
        }
        XCTAssertTrue(db.isOpen)
        XCTAssertEqual(try queueCount(db), 2)
        XCTAssertEqual(try leftovers(), [])
    }

    func testForeignSQLiteFileIsRejectedAndLiveDatabaseUntouched() throws {
        let (db, _) = try makeLive(files: ["/tmp/a.pdf"])
        defer { db.close() }
        let foreign = dir.appendingPathComponent("foreign.db")
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(foreign.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "CREATE TABLE notes(x TEXT); INSERT INTO notes VALUES('hi');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)

        XCTAssertThrowsError(try db.restoreDatabase(from: foreign)) { error in
            guard case DatabaseError.restoreSourceInvalid = error else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(try queueCount(db), 1)
    }

    func testQueueTableMissingRequiredColumnsIsRejected() throws {
        let (db, _) = try makeLive(files: ["/tmp/a.pdf"])
        defer { db.close() }
        let odd = dir.appendingPathComponent("odd.db")
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(odd.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "CREATE TABLE queue(id INTEGER PRIMARY KEY, name TEXT);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)

        XCTAssertThrowsError(try db.restoreDatabase(from: odd)) { error in
            guard case DatabaseError.restoreSourceInvalid = error else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(try queueCount(db), 1)
    }

    func testStagingFailureLeavesLiveDatabaseReadableWithItsRows() throws {
        let (db, _) = try makeLive(files: ["/tmp/a.pdf", "/tmp/b.pdf", "/tmp/c.pdf"])
        defer { db.close() }
        let backupDir = dir.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let backup = backupDir.appendingPathComponent("b.db")
        try db.backupDatabase(to: backup)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        XCTAssertThrowsError(try db.restoreDatabase(from: backup))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)

        XCTAssertTrue(db.isOpen)
        XCTAssertEqual(try queueCount(db), 3)
        XCTAssertEqual(try leftovers(), [])
    }

    func testFailureAfterSwapRollsBackToOriginalRows() throws {
        let (db, repo) = try makeLive(files: ["/tmp/a.pdf", "/tmp/b.pdf", "/tmp/c.pdf"])
        defer { db.close() }
        let other = DatabaseManager(path: dir.appendingPathComponent("other.db").path)
        try other.open()
        _ = try CompositeSyncRepository(dbManager: other).addFile("/tmp/z.pdf", fileSize: 1)
        let backup = dir.appendingPathComponent("backup.db")
        try other.backupDatabase(to: backup)
        other.close()
        _ = repo

        // The first open (of the restored file) fails; the rollback reopen of the original succeeds.
        let calls = CallCounter()
        db.quickCheckOverride = { calls.next() == 1 ? .unavailable(SQLITE_IOERR) : .ok }
        XCTAssertThrowsError(try db.restoreDatabase(from: backup))
        db.quickCheckOverride = nil

        XCTAssertTrue(db.isOpen)
        XCTAssertEqual(try queueCount(db), 3)
        XCTAssertEqual(try leftovers(), [])
    }

    func testRestoredFileThatOpenTimeCheckCallsCorruptRollsBack() throws {
        let (db, _) = try makeLive(files: ["/tmp/a.pdf", "/tmp/b.pdf"])
        defer { db.close() }
        let backup = dir.appendingPathComponent("backup.db")
        try db.backupDatabase(to: backup)

        let calls = CallCounter()
        db.quickCheckOverride = { calls.next() == 1 ? .corrupt : .ok }
        XCTAssertThrowsError(try db.restoreDatabase(from: backup))
        db.quickCheckOverride = nil

        XCTAssertTrue(db.isOpen)
        XCTAssertFalse(db.wasCorruptedAndReset)
        XCTAssertEqual(try queueCount(db), 2)
    }

    func testValidBackupRestoresRowsAndCleansUp() throws {
        let (db, repo) = try makeLive(files: ["/tmp/a.pdf", "/tmp/b.pdf"])
        defer { db.close() }
        let backup = dir.appendingPathComponent("backup.db")
        try db.backupDatabase(to: backup)
        _ = try repo.addFile("/tmp/later.pdf", fileSize: 1)
        XCTAssertEqual(try queueCount(db), 3)

        try db.restoreDatabase(from: backup)

        XCTAssertTrue(db.isOpen)
        XCTAssertEqual(try queueCount(db), 2)
        XCTAssertEqual(try leftovers(), [])
    }

    func testOlderSchemaBackupWithBaseQueueColumnsStillRestoresAndMigrates() throws {
        let (db, _) = try makeLive(files: ["/tmp/a.pdf"])
        defer { db.close() }
        let old = dir.appendingPathComponent("old.db")
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(old.path, &raw), SQLITE_OK)
        let sql = """
        CREATE TABLE queue(id INTEGER PRIMARY KEY AUTOINCREMENT, file_path TEXT NOT NULL UNIQUE,
          status TEXT NOT NULL DEFAULT 'pending', retries INTEGER DEFAULT 0, last_error TEXT, next_retry_at REAL,
          created_at REAL NOT NULL, updated_at REAL NOT NULL, processed_at REAL);
        INSERT INTO queue(file_path, created_at, updated_at) VALUES('/tmp/o1.pdf',1,1),('/tmp/o2.pdf',1,1);
        PRAGMA user_version = 3;
        """
        XCTAssertEqual(sqlite3_exec(raw, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)

        try db.restoreDatabase(from: old)

        XCTAssertTrue(db.isOpen)
        XCTAssertEqual(try queueCount(db), 2)
        XCTAssertEqual(try db.readSchemaVersion(), DatabaseManager.currentSchemaVersion)
    }

    func testTransactionTakesTheWriteLockUpFront() throws {
        let (db, _) = try makeLive(files: [])
        defer { db.close() }
        var otherResult: Int32 = -1
        try db.sync { _ in
            try db.withTransaction(name: "probe") {
                var other: OpaquePointer?
                sqlite3_open(db.dbPath, &other)
                sqlite3_busy_timeout(other, 0)
                otherResult = sqlite3_exec(other, "INSERT INTO queue(file_path,created_at,updated_at) VALUES('/x',1,1);", nil, nil, nil)
                sqlite3_close(other)
            }
        }
        XCTAssertEqual(otherResult, SQLITE_BUSY)
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return count
    }
}
