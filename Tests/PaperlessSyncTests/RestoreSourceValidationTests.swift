// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import SQLite3
import Testing

/// Restore sources are rejected when they are the live database, lack the unique path index, or leave files beside the user's backup.
struct RestoreSourceValidationTests {
    private func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("restore-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func exec(_ path: String, _ sql: String) {
        var raw: OpaquePointer?
        #expect(sqlite3_open(path, &raw) == SQLITE_OK)
        #expect(sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close_v2(raw)
    }

    private func schema(unique: Bool) -> String {
        """
        CREATE TABLE queue(id INTEGER PRIMARY KEY, file_path TEXT\(unique ? " UNIQUE" : ""), status TEXT, next_retry_at REAL,
        created_at REAL, updated_at REAL);
        INSERT INTO queue(file_path, status, created_at, updated_at) VALUES ('/a.pdf', 'done', 1, 1);
        PRAGMA user_version = \(DatabaseManager.currentSchemaVersion);
        """
    }

    @Test func queueWithoutUniqueFilePathIsRejected() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bad = dir.appendingPathComponent("bad.db")
        exec(bad.path, schema(unique: false))
        #expect(throws: DatabaseError.self) { try DatabaseManager.validateBackupFileForRestore(at: bad) }
        let good = dir.appendingPathComponent("good.db")
        exec(good.path, schema(unique: true))
        #expect(throws: Never.self) { try DatabaseManager.validateBackupFileForRestore(at: good) }
    }

    @Test func expressionIndexOnFilePathDoesNotCountAsUnique() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bad = dir.appendingPathComponent("expr.db")
        exec(bad.path, schema(unique: false) + "CREATE UNIQUE INDEX idx_expr ON queue(file_path, lower(status));")
        #expect(throws: DatabaseError.self) { try DatabaseManager.validateBackupFileForRestore(at: bad) }
    }

    @Test func hardLinkToTheLiveDatabaseIsRefused() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = DatabaseManager(path: dir.appendingPathComponent("live.db").path)
        try manager.open()
        defer { manager.close() }
        let link = dir.appendingPathComponent("link.db")
        try FileManager.default.linkItem(atPath: dir.appendingPathComponent("live.db").path, toPath: link.path)
        let error = #expect(throws: DatabaseError.self) { try manager.restoreDatabase(from: link) }
        guard case .restoreSourceIsLiveDatabase? = error else { Issue.record("got \(String(describing: error))"); return }
    }

    @Test func validationLeavesNoSharedMemoryFileBesideASourceWithAWal() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origin = dir.appendingPathComponent("origin.db").path
        var raw: OpaquePointer?
        #expect(sqlite3_open(origin, &raw) == SQLITE_OK)
        let sql = "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;" + schema(unique: true)
        #expect(sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK)
        let backupDir = dir.appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let source = backupDir.appendingPathComponent("b.db")
        try FileManager.default.copyItem(atPath: origin, toPath: source.path)
        try FileManager.default.copyItem(atPath: origin + "-wal", toPath: source.path + "-wal")
        sqlite3_close_v2(raw)

        try DatabaseManager.validateBackupFileForRestore(at: source)

        #expect(try FileManager.default.contentsOfDirectory(atPath: backupDir.path).sorted() == ["b.db", "b.db-wal"])
    }

    @Test func stagedRestoreCopyIsOwnerOnly() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = DatabaseManager(path: dir.appendingPathComponent("src.db").path)
        try src.open()
        let backup = dir.appendingPathComponent("backup.db")
        try src.backupDatabase(to: backup)
        src.close()
        let livePath = dir.appendingPathComponent("live.db").path
        let manager = DatabaseManager(path: livePath)
        try manager.open()
        defer { manager.close() }
        var stagedMode: Int?
        manager.fileMoveOverride = { from, to in
            if from.contains("restore-staged") {
                stagedMode = (try FileManager.default.attributesOfItem(atPath: from)[.posixPermissions] as? NSNumber)?.intValue
            }
            try FileManager.default.moveItem(atPath: from, toPath: to)
        }
        try manager.restoreDatabase(from: backup)
        manager.fileMoveOverride = nil
        #expect(stagedMode == 0o600)
    }
}
