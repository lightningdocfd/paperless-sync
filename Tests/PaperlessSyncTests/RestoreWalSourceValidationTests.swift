// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import SQLite3
import Testing

/// A restore source in WAL mode (a plain copy of the live database file) has no `-wal`/`-shm` beside it.
struct RestoreWalSourceValidationTests {
    private func makeWalDatabaseWithoutSidecars(in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("copy.db")
        var rawDB: OpaquePointer?
        #expect(sqlite3_open(url.path, &rawDB) == SQLITE_OK)
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE queue(id INTEGER PRIMARY KEY, file_path TEXT UNIQUE, status TEXT, next_retry_at REAL,
        created_at REAL, updated_at REAL);
        INSERT INTO queue(file_path, status, created_at, updated_at) VALUES ('/a.pdf', 'done', 1, 1);
        PRAGMA user_version = \(DatabaseManager.currentSchemaVersion);
        """
        #expect(sqlite3_exec(rawDB, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close_v2(rawDB)
        try? FileManager.default.removeItem(atPath: url.path + "-wal")
        try? FileManager.default.removeItem(atPath: url.path + "-shm")
        return url
    }

    @Test func walModeSourceWithoutSidecarsPassesValidationAndIsLeftUntouched() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeWalDatabaseWithoutSidecars(in: dir)
        let before = try Data(contentsOf: source)

        try DatabaseManager.validateBackupFileForRestore(at: source)

        #expect(try Data(contentsOf: source) == before, "Validation must not modify the source")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["copy.db"])
    }
}
