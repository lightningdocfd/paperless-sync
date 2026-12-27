// SPDX-License-Identifier: GPL-3.0-only
//
//  RestoreMtimeAffinityTests.swift
//  restoreDatabase must reject a backup whose queue.file_mtime cannot hold a full-precision double.

import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

final class RestoreMtimeAffinityTests: XCTestCase {
    private var dir = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("restore-mtime-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeLive() throws -> DatabaseManager {
        let db = DatabaseManager(path: dir.appendingPathComponent("live-\(UUID().uuidString).db").path)
        try db.open()
        _ = try CompositeSyncRepository(dbManager: db).addFile("/tmp/live.pdf", fileSize: 1)
        return db
    }

    /// A real backup of the live schema, with `file_mtime` redeclared as `declared` (or dropped when nil).
    private func makeBackup(mtimeColumn declared: String?) throws -> URL {
        let source = dir.appendingPathComponent("source-\(UUID().uuidString).db")
        let live = try makeLive()
        try live.backupDatabase(to: source)
        live.close()
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        let sql = declared.map {
            """
            CREATE TABLE queue_new (
                id INTEGER PRIMARY KEY AUTOINCREMENT, file_path TEXT NOT NULL UNIQUE,
                status TEXT NOT NULL DEFAULT 'pending', retries INTEGER DEFAULT 0, last_error TEXT,
                next_retry_at REAL, created_at REAL NOT NULL, updated_at REAL NOT NULL, processed_at REAL,
                file_size INTEGER DEFAULT 0, skipped_reason TEXT, file_hash TEXT, claimed_at REAL,
                file_mtime \($0), task_id TEXT, hidden INTEGER NOT NULL DEFAULT 0,
                terminal INTEGER NOT NULL DEFAULT 0, document_id INTEGER,
                upload_attempted INTEGER NOT NULL DEFAULT 0, uploaded_device INTEGER, uploaded_inode INTEGER,
                user_excluded INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO queue_new SELECT * FROM queue;
            DROP TABLE queue;
            ALTER TABLE queue_new RENAME TO queue;
            """
        } ?? "ALTER TABLE queue DROP COLUMN file_mtime;"
        XCTAssertEqual(sqlite3_exec(raw, sql, nil, nil, nil), SQLITE_OK)
        return source
    }

    func testTextMtimeColumnIsRejectedAndLiveDatabaseKept() throws {
        let backup = try makeBackup(mtimeColumn: "TEXT")
        let db = try makeLive()
        defer { db.close() }
        XCTAssertThrowsError(try db.restoreDatabase(from: backup)) { error in
            guard case DatabaseError.restoreSourceInvalid(let message) = error else { return XCTFail("got \(error)") }
            XCTAssertTrue(message.contains("file_mtime"), message)
        }
        XCTAssertTrue(db.isOpen)
    }

    func testRealTextCompoundDeclarationIsRejected() throws {
        let backup = try makeBackup(mtimeColumn: "REAL TEXT")
        let db = try makeLive()
        defer { db.close() }
        XCTAssertThrowsError(try db.restoreDatabase(from: backup))
    }

    func testRealMtimeColumnRestores() throws {
        let backup = try makeBackup(mtimeColumn: "REAL")
        let db = try makeLive()
        defer { db.close() }
        XCTAssertNoThrow(try db.restoreDatabase(from: backup))
    }

    func testBackupWithoutMtimeColumnRestores() throws {
        let backup = try makeBackup(mtimeColumn: nil)
        let db = try makeLive()
        defer { db.close() }
        XCTAssertNoThrow(try db.restoreDatabase(from: backup))
    }

    func testBackupOfLiveDatabaseRestores() throws {
        let db = try makeLive()
        defer { db.close() }
        let backup = dir.appendingPathComponent("real-backup.db")
        try db.backupDatabase(to: backup)
        XCTAssertNoThrow(try db.restoreDatabase(from: backup))
    }
}

extension RestoreMtimeAffinityTests {
    /// A hard link to the live database is the same file and must be refused as a restore source.
    func testRestoreRefusesAHardLinkToTheLiveDatabase() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("restore-hl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let livePath = dir.appendingPathComponent("live.db").path
        let db = DatabaseManager(path: livePath)
        try db.open()
        defer { db.close() }
        let link = dir.appendingPathComponent("link.db")
        try FileManager.default.linkItem(atPath: livePath, toPath: link.path)
        XCTAssertThrowsError(try db.restoreDatabase(from: link)) { error in
            guard case DatabaseError.restoreSourceIsLiveDatabase = error else { return XCTFail("got \(error)") }
        }
    }
}

extension RestoreMtimeAffinityTests {
    /// A combining mark after "TEXT" must not hide the TEXT affinity SQLite assigns.
    func testCombiningMarkDoesNotHideTextAffinity() {
        XCTAssertFalse(DatabaseManager.hasRealAffinityForTesting("REAL TEXT\u{301}"))
        XCTAssertTrue(DatabaseManager.hasRealAffinityForTesting("real"))
    }
}
