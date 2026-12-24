// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import SQLite3
import Testing

/// Backup destination safety and negative-mtime change detection.
struct BackupAndMtimeHardeningTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func overwrittenBackupIsOwnerOnly() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = DatabaseManager(path: dir.appendingPathComponent("live.db").path)
        try db.open()
        defer { db.close() }
        let target = dir.appendingPathComponent("backup.db")
        try Data("old".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        try db.backupDatabase(to: target)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600)
    }

    @Test(arguments: ["", "-wal", "-shm"])
    func backupToLiveDatabaseFilesIsRefused(suffix: String) throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let live = dir.appendingPathComponent("live.db")
        let db = DatabaseManager(path: live.path)
        try db.open()
        defer { db.close() }
        let destination = URL(fileURLWithPath: live.path + suffix)
        #expect(throws: (any Error).self) { try db.backupDatabase(to: destination) }
        #expect(FileManager.default.fileExists(atPath: live.path))
        _ = try CompositeSyncRepository(dbManager: db).addFile("/tmp/still-writable.pdf", fileSize: 1)
    }

    @Test func negativeMtimeSameSizeEditRequeues() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let repo = CompositeSyncRepository(dbManager: db)
        let path = "/tmp/negative-mtime.pdf"
        _ = try repo.addFilesWithStatus([ScannedFile(path: path, size: 10, status: .pending, mtime: -5000)])
        let item = try #require(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        _ = try repo.addFilesWithStatus([ScannedFile(path: path, size: 10, status: .pending, mtime: -4000)])
        #expect(try repo.count(status: .pending) == 1)
        #expect(try repo.count(status: .done) == 0)
    }
}
