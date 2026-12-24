// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// Backup overwrite, zero-mtime upsert guard, and the off-main failure reset in ConnectionSettings.
final class BackupOverwriteTests: XCTestCase {
    func testBackupToExistingFileSucceedsAndIsValid() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = DatabaseManager(path: dir.appendingPathComponent("live.db").path)
        try db.open()
        defer { db.close() }
        let repo = CompositeSyncRepository(dbManager: db)
        _ = try repo.addFile("/tmp/a.pdf", fileSize: 1)

        let target = dir.appendingPathComponent("backup.db")
        try db.backupDatabase(to: target)
        _ = try repo.addFile("/tmp/b.pdf", fileSize: 1)
        try db.backupDatabase(to: target)

        try DatabaseManager.validateBackupFileForRestore(at: target)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".backup-") }
        XCTAssertTrue(leftovers.isEmpty)
        let perms = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(perms?.intValue, 0o600)
    }
}

final class ZeroMtimeUpsertTests: XCTestCase {
    func testAddFilesWithStatusZeroMtimeDoesNotRequeueDoneRow() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let repo = CompositeSyncRepository(dbManager: db)
        let path = "/tmp/zero-mtime.pdf"
        _ = try repo.addFilesWithStatus([ScannedFile(path: path, size: 10, status: .pending, mtime: 1_000)], bypassDebounce: true)
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setStatus(id: item.id, status: .done)

        _ = try repo.addFilesWithStatus([ScannedFile(path: path, size: 10, status: .pending, mtime: 0)], bypassDebounce: true)
        _ = try repo.addFilesWithStatus([ScannedFile(path: path, size: 10, status: .pending, mtime: 0)], bypassDebounce: true)

        let row = try XCTUnwrap(try repo.getHistory(limit: 10).first { $0.filePath == path })
        XCTAssertEqual(row.status, .done)
    }
}

private final class Gate: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
}

@MainActor
final class PerformRetryOffMainTests: XCTestCase {
    func testPerformRetryReturnsPromptlyAndTriggersAfterReset() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let gate = Gate()
        // Holding the database queue makes resetAllFailures block until the gate opens.
        Thread.detachNewThread {
            try? db.sync { _ in
                gate.started.signal()
                gate.release.wait()
            }
        }
        XCTAssertEqual(gate.started.wait(timeout: .now() + 5), .success)

        let settings = ConnectionSettings(syncRepo: CompositeSyncRepository(dbManager: db))
        let triggered = expectation(description: "sync triggered")
        settings.syncTrigger = { triggered.fulfill() }

        let start = Date()
        settings.performRetry()
        let elapsed = Date().timeIntervalSince(start)
        gate.release.signal()
        XCTAssertLessThan(elapsed, 0.5, "performRetry must not block the main actor on the reset")
        wait(for: [triggered], timeout: 5)
    }
}
