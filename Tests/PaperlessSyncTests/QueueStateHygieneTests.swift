// SPDX-License-Identifier: GPL-3.0-only
//
//  QueueStateHygieneTests.swift
//  Skip/defer state clearing, lease-reset notifications, corruption rename and busy-timeout handling.
//

import Combine
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore

private final class HygieneCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

final class QueueStateHygieneTests: XCTestCase {
    var db: DatabaseManager!
    var repo: CompositeSyncRepository!
    var cancellable: AnyCancellable?
    private let counter = HygieneCounter()

    override func setUpWithError() throws {
        db = DatabaseManager(path: ":memory:")
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
        cancellable = repo.notifications.publisher.sink { [counter] in counter.increment() }
    }

    override func tearDownWithError() throws {
        cancellable = nil
        db.close()
        db = nil
    }

    private func exec(_ sql: String) throws {
        try db.sync { XCTAssertEqual(sqlite3_exec($0, sql, nil, nil, nil), SQLITE_OK, sql) }
    }

    private func text(_ id: Int64, _ column: String) throws -> String? {
        try db.sync { handle in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT \(column) FROM queue WHERE id = \(id)", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) != SQLITE_NULL,
                let raw = sqlite3_column_text(stmt, 0) else { return nil }
            return String(cString: raw)
        }
    }

    private func claimedRow(_ path: String) throws -> Int64 {
        _ = try repo.addFile(path, fileSize: 100)
        return try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first).id
    }

    func testSetSkippedClearsStaleFailureState() throws {
        let id = try claimedRow("/tmp/skip-stale.pdf")
        try repo.setStatus(id: id, status: .failed, error: "old boom", nextRetry: 123, incrementRetry: true)
        try exec("UPDATE queue SET task_id = 't1', document_id = 9 WHERE id = \(id)")
        try repo.setSkipped(id: id, reason: "Empty file")
        XCTAssertNil(try text(id, "last_error"))
        XCTAssertNil(try text(id, "next_retry_at"))
        XCTAssertNil(try text(id, "task_id"))
        XCTAssertNil(try text(id, "document_id"))
        XCTAssertEqual(try text(id, "terminal"), "0")
        XCTAssertEqual(try text(id, "skipped_reason"), "Empty file")
    }

    func testDeferWithClearIdentityResetsRetriesAndError() throws {
        let id = try claimedRow("/tmp/defer-clear.pdf")
        try exec("UPDATE queue SET retries = 2, last_error = 'old content failed' WHERE id = \(id)")
        try repo.deferWithoutRetry(id: id, until: Date(), freshFileSize: 5, freshFileMtime: 1, clearFileIdentity: true)
        XCTAssertEqual(try text(id, "retries"), "0")
        XCTAssertNil(try text(id, "last_error"))
    }

    func testPlainDeferKeepsRetriesAndError() throws {
        let id = try claimedRow("/tmp/defer-plain.pdf")
        try exec("UPDATE queue SET retries = 2, last_error = 'kept' WHERE id = \(id)")
        try repo.deferWithoutRetry(id: id, until: Date(), freshFileSize: 5, freshFileMtime: 1, clearFileIdentity: false)
        XCTAssertEqual(try text(id, "retries"), "2")
        XCTAssertEqual(try text(id, "last_error"), "kept")
    }

    func testResetExpiredLeasesNotifiesOnlyWhenRowsChange() throws {
        let before = counter.value
        repo.resetExpiredLeases(leaseTimeout: 600)
        XCTAssertEqual(counter.value, before, "no expired rows, so no notification")
        let id = try claimedRow("/tmp/lease.pdf")
        try exec("UPDATE queue SET claimed_at = 1 WHERE id = \(id)")
        let mid = counter.value
        repo.resetExpiredLeases(leaseTimeout: 600)
        XCTAssertGreaterThan(counter.value, mid)
        XCTAssertEqual(try text(id, "status"), "pending")
    }

    func testStrandedRetryRowsNotify() throws {
        let id = try claimedRow("/tmp/stranded.pdf")
        try exec("UPDATE queue SET status = 'pending', claimed_at = NULL, retries = 9, next_retry_at = 1 WHERE id = \(id)")
        let before = counter.value
        _ = try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1)
        XCTAssertEqual(try text(id, "status"), "failed")
        XCTAssertGreaterThan(counter.value, before)
    }

    // MARK: - DatabaseManager

    private func tempPath() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("hygiene-\(UUID().uuidString)").path
    }

    func testCustomBusyTimeoutSurvivesOpen() throws {
        let path = tempPath()
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = DatabaseManager(path: path + "/a.db", busyTimeoutMs: 1234)
        try manager.open()
        defer { manager.close() }
        let value = try manager.sync { handle -> Int32 in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "PRAGMA busy_timeout;", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_step(stmt)
            return sqlite3_column_int(stmt, 0)
        }
        XCTAssertEqual(value, 1234)
    }

    func testCorruptRenameFailureFailsOpenAndLeavesFileIntact() throws {
        let dir = tempPath()
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = dir + "/c.db"
        try Data(repeating: 0x41, count: 4096).write(to: URL(fileURLWithPath: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir)
            try? FileManager.default.removeItem(atPath: dir)
        }
        let manager = DatabaseManager(path: file)
        XCTAssertThrowsError(try manager.open())
        XCTAssertFalse(manager.isOpen)
        XCTAssertFalse(manager.wasCorruptedAndReset)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file))
    }

    func testTwoCorruptionsInOneInstantGetDistinctNames() throws {
        let dir = tempPath()
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/c.db"
        for _ in 0..<2 {
            try Data(repeating: 0x41, count: 4096).write(to: URL(fileURLWithPath: file))
            let manager = DatabaseManager(path: file)
            try manager.open()
            XCTAssertTrue(manager.wasCorruptedAndReset)
            manager.close()
            try? FileManager.default.removeItem(atPath: file)
            try? FileManager.default.removeItem(atPath: file + "-wal")
            try? FileManager.default.removeItem(atPath: file + "-shm")
        }
        let moved = try FileManager.default.contentsOfDirectory(atPath: dir).filter {
            $0.contains(".corrupted_") && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm")
        }
        XCTAssertEqual(moved.count, 2)
    }
}
