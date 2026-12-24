// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import SQLite3
import Testing

/// Restore snapshots WAL contents, backup refuses aliases of the live database, and restore requires next_retry_at.
struct DatabaseBackupRestoreSafetyTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dba-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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

    @Test func restoreKeepsRowsThatExistOnlyInTheSourceWal() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let srcDir = dir.appendingPathComponent("src")
        let copyDir = dir.appendingPathComponent("copy")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)

        let seed = DatabaseManager(path: srcDir.appendingPathComponent("s.db").path)
        try seed.open()
        seed.close()

        // Hold a connection open with checkpointing off so the new rows live only in the -wal.
        var raw: OpaquePointer?
        #expect(sqlite3_open(srcDir.appendingPathComponent("s.db").path, &raw) == SQLITE_OK)
        defer { sqlite3_close_v2(raw) }
        let sql = """
        PRAGMA wal_autocheckpoint=0;
        INSERT INTO queue(file_path, status, created_at, updated_at) VALUES ('/w1.pdf','done',1,1);
        INSERT INTO queue(file_path, status, created_at, updated_at) VALUES ('/w2.pdf','done',1,1);
        """
        #expect(sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK)
        for suffix in ["", "-wal"] {
            try FileManager.default.copyItem(
                at: URL(fileURLWithPath: srcDir.appendingPathComponent("s.db").path + suffix),
                to: URL(fileURLWithPath: copyDir.appendingPathComponent("s.db").path + suffix))
        }

        let live = DatabaseManager(path: dir.appendingPathComponent("live.db").path)
        try live.open()
        defer { live.close() }
        try live.restoreDatabase(from: copyDir.appendingPathComponent("s.db"))
        #expect(try queueCount(live) == 2)
    }

    @Test func backupToHardLinkOfLiveDatabaseIsRefused() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let livePath = dir.appendingPathComponent("live.db").path
        let db = DatabaseManager(path: livePath)
        try db.open()
        defer { db.close() }
        let alias = dir.appendingPathComponent("alias.db").path
        #expect(link(livePath, alias) == 0)
        let before = try Data(contentsOf: URL(fileURLWithPath: livePath))
        #expect(throws: (any Error).self) { try db.backupDatabase(to: URL(fileURLWithPath: alias)) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: livePath)) == before)
    }

    @Test func backupToCaseVariantOfLiveDatabaseIsRefused() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let livePath = dir.appendingPathComponent("paperlesssync.db").path
        let db = DatabaseManager(path: livePath)
        try db.open()
        defer { db.close() }
        let variant = dir.appendingPathComponent("PAPERLESSSYNC.DB").path
        guard FileManager.default.fileExists(atPath: variant) else { return }
        #expect(throws: (any Error).self) { try db.backupDatabase(to: URL(fileURLWithPath: variant)) }
        _ = try CompositeSyncRepository(dbManager: db).addFile("/tmp/still-writable.pdf", fileSize: 1)
    }

    @Test func restoreSourceWithoutNextRetryAtIsRejected() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("old.db")
        var raw: OpaquePointer?
        #expect(sqlite3_open(url.path, &raw) == SQLITE_OK)
        let sql = """
        CREATE TABLE queue(id INTEGER PRIMARY KEY, file_path TEXT, status TEXT, created_at REAL, updated_at REAL);
        INSERT INTO queue(file_path, status, created_at, updated_at) VALUES ('/a.pdf','done',1,1);
        PRAGMA user_version = 1;
        """
        #expect(sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close_v2(raw)
        let error = #expect(throws: DatabaseError.self) { try DatabaseManager.validateBackupFileForRestore(at: url) }
        guard case .restoreSourceInvalid(let reason)? = error else { Issue.record("got \(String(describing: error))"); return }
        #expect(reason.contains("next_retry_at"))
    }
}
