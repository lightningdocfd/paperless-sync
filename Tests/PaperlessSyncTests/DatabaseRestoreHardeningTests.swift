// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import SQLite3
import Testing

struct DatabaseRestoreHardeningTests {
    private struct Sandbox {
        let dir: URL
        var livePath: String { dir.appendingPathComponent("paperlesssync.db").path }

        init() throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("db-hardening-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: dir) }
    }

    private func exec(_ manager: DatabaseManager, _ sql: String) throws {
        try manager.sync { handle in
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw DatabaseError.executionFailed }
        }
    }

    private func rowCount(_ manager: DatabaseManager) throws -> Int {
        try manager.sync { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM queue;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed
            }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw DatabaseError.executionFailed }
            return Int(sqlite3_column_int(stmt, 0))
        }
    }

    private func insertRow(_ manager: DatabaseManager, path: String) throws {
        try exec(manager, "INSERT INTO queue (file_path, status, created_at, updated_at) VALUES ('\(path)', 'pending', 1, 1);")
    }

    private func makeBackup(in sandbox: Sandbox, name: String, rows: Int) throws -> URL {
        let source = DatabaseManager(path: sandbox.dir.appendingPathComponent("src-\(name).db").path)
        try source.open()
        for index in 0..<rows { try insertRow(source, path: "/\(name)/\(index)") }
        let url = sandbox.dir.appendingPathComponent("backup-\(name).db")
        try source.backupDatabase(to: url)
        source.close()
        return url
    }

    private func preRestoreFiles(_ sandbox: Sandbox) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: sandbox.dir.path)
            .filter { $0.hasPrefix("paperlesssync.db.pre-restore-") && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
            .sorted()
    }

    private func mode(_ path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return Int(try #require(attributes[.posixPermissions] as? NSNumber).int16Value)
    }

    // MARK: - Rollback

    @Test func failedFirstMoveKeepsTheLiveDatabase() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let backup = try makeBackup(in: sandbox, name: "a", rows: 1)
        let manager = DatabaseManager(path: sandbox.livePath)
        try manager.open()
        try insertRow(manager, path: "/live/1")
        try insertRow(manager, path: "/live/2")

        manager.fileMoveOverride = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        #expect(throws: (any Error).self) { try manager.restoreDatabase(from: backup) }
        manager.fileMoveOverride = nil

        #expect(manager.isOpen)
        #expect(try rowCount(manager) == 2)
    }

    @Test func failedMoveBackKeepsRollbackFilesAndOpensNoEmptyDatabase() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let backup = try makeBackup(in: sandbox, name: "a", rows: 1)
        let manager = DatabaseManager(path: sandbox.livePath)
        try manager.open()
        try insertRow(manager, path: "/live/1")
        let livePath = sandbox.livePath
        manager.fileMoveOverride = { from, to in
            if to == livePath { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(atPath: from, toPath: to)
        }

        let error = try #require(throws: DatabaseRestoreRollbackIncompleteError.self) {
            try manager.restoreDatabase(from: backup)
        }
        manager.fileMoveOverride = nil
        #expect(FileManager.default.fileExists(atPath: error.rollbackPath))
        #expect(!FileManager.default.fileExists(atPath: livePath))
        #expect(!manager.isOpen)

        let kept = DatabaseManager(path: error.rollbackPath)
        try kept.open()
        #expect(try rowCount(kept) == 1)
        kept.close()
    }

    @Test func failedReopenAfterRollbackIsReported() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let backup = try makeBackup(in: sandbox, name: "a", rows: 1)
        let manager = DatabaseManager(path: sandbox.livePath)
        try manager.open()
        manager.quickCheckOverride = { .unavailable(5) }

        let error = try #require(throws: DatabaseError.self) { try manager.restoreDatabase(from: backup) }
        guard case .queryFailed(let message) = error else {
            Issue.record("expected queryFailed, got \(error)")
            return
        }
        #expect(message.contains("could not be reopened"))
        #expect(!manager.isOpen)
    }

    // MARK: - Pre-restore copy

    @Test func successfulRestoreKeepsThePreviousDatabase() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let backup = try makeBackup(in: sandbox, name: "a", rows: 1)
        let manager = DatabaseManager(path: sandbox.livePath)
        try manager.open()
        try insertRow(manager, path: "/live/1")
        try insertRow(manager, path: "/live/2")

        try manager.restoreDatabase(from: backup)
        #expect(try rowCount(manager) == 1)

        let kept = try preRestoreFiles(sandbox)
        #expect(kept.count == 1)
        let old = DatabaseManager(path: sandbox.dir.appendingPathComponent(try #require(kept.first)).path)
        try old.open()
        #expect(try rowCount(old) == 2)
        old.close()
    }

    @Test func oldPreRestoreCopiesArePruned() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let backup = try makeBackup(in: sandbox, name: "a", rows: 1)
        let manager = DatabaseManager(path: sandbox.livePath)
        try manager.open()
        for _ in 0..<5 { try manager.restoreDatabase(from: backup) }
        #expect(try preRestoreFiles(sandbox).count == DatabaseManager.preRestoreCopiesToKeep)
    }

    // MARK: - Permissions

    @Test func freshAndRestoredDatabasesAreOwnerOnly() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let backup = try makeBackup(in: sandbox, name: "a", rows: 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: backup.path)
        let manager = DatabaseManager(path: sandbox.livePath)
        try manager.open()
        #expect(try mode(sandbox.livePath) & 0o077 == 0)

        try manager.restoreDatabase(from: backup)
        #expect(try mode(sandbox.livePath) & 0o077 == 0)
    }

    // MARK: - Pragmas

    @Test func openFailsWhenWALIsNotEnabled() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let manager = DatabaseManager(path: sandbox.livePath)
        manager.pragmaResultOverride = { $0.contains("journal_mode") ? "delete" : nil }
        #expect(throws: (any Error).self) { try manager.open() }
        #expect(!manager.isOpen)
        #expect(throws: (any Error).self) { try manager.sync { _ in 1 } }
    }

    @Test func openFailsWhenSecureDeleteIsNotEnabled() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let manager = DatabaseManager(path: sandbox.livePath)
        manager.pragmaResultOverride = { $0.contains("secure_delete") ? "0" : nil }
        #expect(throws: (any Error).self) { try manager.open() }
        #expect(!manager.isOpen)
    }

    // MARK: - Column repair

    @Test func currentVersionBackupMissingLaterColumnsIsRepairedOnRestore() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let backup = sandbox.dir.appendingPathComponent("v11-missing-columns.db")
        var raw: OpaquePointer?
        #expect(sqlite3_open(backup.path, &raw) == SQLITE_OK)
        let sql = """
        CREATE TABLE queue(id INTEGER PRIMARY KEY, file_path TEXT NOT NULL UNIQUE, status TEXT NOT NULL DEFAULT 'pending',
        retries INTEGER DEFAULT 0, last_error TEXT, next_retry_at REAL, created_at REAL NOT NULL, updated_at REAL NOT NULL,
        processed_at REAL, file_size INTEGER DEFAULT 0, skipped_reason TEXT, file_hash TEXT, claimed_at REAL, file_mtime REAL);
        INSERT INTO queue (file_path, status, created_at, updated_at) VALUES ('/x', 'pending', 1, 1);
        PRAGMA user_version = 11;
        """
        #expect(sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close_v2(raw)

        let manager = DatabaseManager(path: sandbox.livePath)
        try manager.open()
        try manager.restoreDatabase(from: backup)
        try exec(manager, "SELECT hidden, terminal, document_id, task_id, file_hash, claimed_at, file_mtime FROM queue;")
        #expect(try rowCount(manager) == 1)
    }
}
