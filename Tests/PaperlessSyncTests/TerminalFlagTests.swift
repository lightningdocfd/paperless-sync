// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// `queue.terminal` is the single persisted verdict that a failed row is final: no later change
/// to `maxRetries` may revive it, and every writer that moves a row out of `failed` must clear it.
final class TerminalFlagTests: XCTestCase {
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!

    override func setUpWithError() throws {
        db = DatabaseManager(path: ":memory:")
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        db = nil
        repo = nil
    }

    private func claim(maxRetries: Int, limit: Int = 50) throws -> [QueueItem] {
        try repo.claimNextPendingBatch(debounce: 0, maxRetries: maxRetries, limit: limit)
    }

    private func scalar(_ sql: String) throws -> Int {
        try db.sync { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : -1
        }
    }

    private func terminalFlag(_ id: Int64) throws -> Int { try scalar("SELECT terminal FROM queue WHERE id = \(id)") }

    private func row(_ id: Int64) throws -> QueueItem {
        try XCTUnwrap(try repo.getHistory(limit: 100).first { $0.id == id })
    }

    /// Queues, claims and terminally fails one row, returning its id.
    private func makeTerminal(_ path: String, retries: Int = 0) throws -> Int64 {
        _ = try repo.addFile(path, fileSize: 1)
        let item = try XCTUnwrap(try claim(maxRetries: 3, limit: 1).first)
        for _ in 0..<retries {
            try repo.setStatus(id: item.id, status: .processing, error: nil, nextRetry: nil, incrementRetry: true)
        }
        try repo.setTerminalFailure(id: item.id, error: "400 rejected")
        return item.id
    }

    func testRaisingMaxRetriesDoesNotReclaimTerminalRows() throws {
        let id = try makeTerminal("/tmp/rejected.pdf")
        XCTAssertEqual(try terminalFlag(id), 1)
        XCTAssertTrue(try claim(maxRetries: 3).isEmpty)
        XCTAssertTrue(try claim(maxRetries: 10).isEmpty, "raising maxRetries must not revive a terminal row")
        XCTAssertEqual(try row(id).status, .failed)
    }

    func testTerminalFailureKeepsTrueRetryCount() throws {
        let id = try makeTerminal("/tmp/count.pdf", retries: 2)
        XCTAssertEqual(try row(id).retries, 2)
    }

    func testLoweringMaxRetriesNeitherResurrectsNorStrandsRows() throws {
        let terminal = try makeTerminal("/tmp/t.pdf")
        _ = try repo.addFile("/tmp/retrying.pdf", fileSize: 1)
        let retrying = try XCTUnwrap(try claim(maxRetries: 5, limit: 1).first)
        try repo.setStatus(
            id: retrying.id, status: .pending, error: "boom",
            nextRetry: Date().timeIntervalSince1970 - 1, incrementRetry: true)

        // maxRetries drops to 0: the pending row (retries 1) is closed out, not left stranded.
        XCTAssertTrue(try claim(maxRetries: 0).isEmpty)
        XCTAssertEqual(try row(retrying.id).status, .failed)
        XCTAssertEqual(try terminalFlag(retrying.id), 1)
        XCTAssertEqual(try row(terminal).status, .failed)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM queue WHERE status = 'pending'"), 0)
        XCTAssertTrue(try claim(maxRetries: 10).isEmpty, "neither row may come back after raising it again")
    }

    func testUserRetryClearsTerminalAndIsClaimable() throws {
        let id = try makeTerminal("/tmp/retry-me.pdf", retries: 2)
        try repo.retryItem(id: id)
        XCTAssertEqual(try terminalFlag(id), 0)
        XCTAssertEqual(try row(id).retries, 0)
        XCTAssertEqual(try claim(maxRetries: 3).map(\.id), [id])
    }

    func testAuthFailureSpendsNoRetryAndStaysReclaimable() throws {
        _ = try repo.addFile("/tmp/auth.pdf", fileSize: 1)
        let item = try XCTUnwrap(try claim(maxRetries: 0, limit: 1).first)
        try repo.setStatus(
            id: item.id, status: .failed, error: "Auth failed: 401", nextRetry: nil, incrementRetry: false)
        XCTAssertEqual(try row(item.id).retries, 0)
        XCTAssertEqual(try terminalFlag(item.id), 0)
        XCTAssertEqual(try claim(maxRetries: 0).map(\.id), [item.id], "auth failures are retried by design")
    }

    func testContentChangeOnTerminalRowRequeuesIt() throws {
        let id = try makeTerminal("/tmp/edited.pdf")
        _ = try repo.addFile("/tmp/edited.pdf", fileSize: 99)
        XCTAssertEqual(try row(id).status, .pending)
        XCTAssertEqual(try terminalFlag(id), 0)
        XCTAssertEqual(try claim(maxRetries: 3).map(\.id), [id])
    }

    func testUnchangedTouchKeepsTerminalRow() throws {
        let id = try makeTerminal("/tmp/same.pdf")
        _ = try repo.addFile("/tmp/same.pdf", fileSize: 1)
        XCTAssertEqual(try row(id).status, .failed)
        XCTAssertEqual(try terminalFlag(id), 1)
    }

    /// Every writer that moves a row out of `failed` must clear `terminal`; a writer that forgets
    /// leaves `terminal = 1` on a non-failed row and fails here.
    func testEveryWriterLeavingFailedClearsTerminal() throws {
        let writers: [(String, (Int64) throws -> Void)] = [
            ("retryItem", { try self.repo.retryItem(id: $0) }),
            ("resetAllFailures", { _ in try self.repo.resetAllFailures() }),
            ("setStatus pending", { try self.repo.setStatus(id: $0, status: .pending, error: nil, nextRetry: nil, incrementRetry: false) }),
            ("setStatus done", { try self.repo.setStatus(id: $0, status: .done, error: nil, nextRetry: nil, incrementRetry: false) }),
            ("setStatus failed", { try self.repo.setStatus(id: $0, status: .failed, error: "x", nextRetry: nil, incrementRetry: false) }),
            ("setSkipped", { try self.repo.setSkipped(id: $0, reason: "r") }),
            ("deferWithoutRetry", {
                try self.repo.deferWithoutRetry(
                    id: $0, until: Date(), freshFileSize: 1, freshFileMtime: nil, clearFileIdentity: false)
            }),
            ("setAwaitingConfirmation", { try self.repo.setAwaitingConfirmation(id: $0, taskID: "t") }),
            ("setAwaitingConfirmationByChecksum", { try self.repo.setAwaitingConfirmationByChecksum(id: $0) })
        ]
        for (index, (name, write)) in writers.enumerated() {
            let id = try makeTerminal("/tmp/writer-\(index).pdf")
            try write(id)
            let violations = try scalar("SELECT COUNT(*) FROM queue WHERE terminal = 1 AND status != 'failed'")
            XCTAssertEqual(violations, 0, "\(name) left terminal = 1 on a non-failed row")
            try repo.deleteUploads(ids: [id])
        }
    }
}
