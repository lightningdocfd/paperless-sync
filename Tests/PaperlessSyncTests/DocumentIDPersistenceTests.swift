// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// `queue.document_id` (schema v11): migration, when it is cleared, and that Clear History keeps it.
final class DocumentIDPersistenceTests: XCTestCase {
    private var dbPath = ""
    private var directory = URL(fileURLWithPath: NSTemporaryDirectory())
    private var db: DatabaseManager?

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("docid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        dbPath = directory.appendingPathComponent("test.db").path
    }

    override func tearDownWithError() throws {
        db?.close()
        db = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func openRepo() throws -> CompositeSyncRepository {
        let manager = DatabaseManager(path: dbPath)
        try manager.open()
        db = manager
        return CompositeSyncRepository(dbManager: manager)
    }

    private func makeFile(_ name: String, bytes: Int) throws -> String {
        let url = directory.appendingPathComponent(name)
        try Data(repeating: 0x41, count: bytes).write(to: url)
        return url.path
    }

    /// A `done` row carrying a document id, ready for the clearing tests.
    private func doneRowWithDocumentID(_ repo: CompositeSyncRepository, path: String, size: Int64 = 10) throws -> Int64 {
        _ = try repo.addFile(path, fileSize: size, initialStatus: .done, skippedReason: nil)
        let row = try XCTUnwrap(try repo.getHistory(limit: 10).first { $0.filePath == path })
        try repo.setDocumentID(id: row.id, documentID: 42)
        XCTAssertEqual(try documentID(repo, row.id), 42)
        return row.id
    }

    private func documentID(_ repo: CompositeSyncRepository, _ id: Int64) throws -> Int? {
        try repo.getHistory(limit: 100).first { $0.id == id }?.documentID
    }

    // MARK: - Migration

    func testV10DatabaseMigratesToV11KeepingRowsWithNullDocumentID() throws {
        let seed = DatabaseManager(path: dbPath)
        try seed.open()
        let seedRepo = CompositeSyncRepository(dbManager: seed)
        _ = try seedRepo.addFile("/tmp/legacy-a.pdf", fileSize: 42, initialStatus: .done, skippedReason: nil)
        _ = try seedRepo.addFile("/tmp/legacy-b.pdf", fileSize: 7, initialStatus: .pending, skippedReason: nil)
        seed.close()

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "ALTER TABLE queue DROP COLUMN document_id;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "PRAGMA user_version = 10;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let repo = try openRepo()
        let rows = try repo.getHistory(limit: 10)
        XCTAssertEqual(Set(rows.map(\.filePath)), ["/tmp/legacy-a.pdf", "/tmp/legacy-b.pdf"])
        XCTAssertTrue(rows.allSatisfy { $0.documentID == nil })
        XCTAssertEqual(try schemaVersion(), DatabaseManager.currentSchemaVersion)
        XCTAssertGreaterThanOrEqual(DatabaseManager.currentSchemaVersion, 11)

        let id = try XCTUnwrap(rows.first { $0.filePath == "/tmp/legacy-a.pdf" }).id
        try repo.setDocumentID(id: id, documentID: 5)
        XCTAssertEqual(try documentID(repo, id), 5)
    }

    func testNewerOnDiskVersionStillFailsClosed() throws {
        let seed = DatabaseManager(path: dbPath)
        try seed.open()
        seed.close()
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &handle), SQLITE_OK)
        let newer = DatabaseManager.currentSchemaVersion + 1
        XCTAssertEqual(sqlite3_exec(handle, "PRAGMA user_version = \(newer);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let reopened = DatabaseManager(path: dbPath)
        XCTAssertThrowsError(try reopened.open())
    }

    private func schemaVersion() throws -> Int {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(handle, "PRAGMA user_version;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : -1
    }

    // MARK: - Persistence and clearing

    func testSetDocumentIDRoundTripsAndDoneRewriteKeepsIt() throws {
        let repo = try openRepo()
        let id = try doneRowWithDocumentID(repo, path: "/tmp/keep.pdf")
        // The post-upload-action error write is a second `.done` write; it must not drop the id.
        try repo.setStatus(id: id, status: .done, error: "Post-upload action failed", nextRetry: nil, incrementRetry: false)
        XCTAssertEqual(try documentID(repo, id), 42)
        try repo.setDocumentID(id: id, documentID: nil)
        XCTAssertNil(try documentID(repo, id))
    }

    func testContentChangeUpsertClearsDocumentID() throws {
        let repo = try openRepo()
        let path = try makeFile("changed.pdf", bytes: 10)
        let id = try doneRowWithDocumentID(repo, path: path, size: 10)
        _ = try repo.addFile(path, fileSize: 2048, initialStatus: .pending, skippedReason: nil)
        XCTAssertNil(try documentID(repo, id))
    }

    func testUnchangedUpsertKeepsDocumentID() throws {
        let repo = try openRepo()
        let path = try makeFile("same.pdf", bytes: 10)
        let id = try doneRowWithDocumentID(repo, path: path, size: 10)
        _ = try repo.addFile(path, fileSize: 10, initialStatus: .pending, skippedReason: nil)
        XCTAssertEqual(try documentID(repo, id), 42)
    }

    func testRetryResetAndNonDoneStatusWritesClearDocumentID() throws {
        let repo = try openRepo()
        let a = try doneRowWithDocumentID(repo, path: "/tmp/a.pdf")
        try repo.setTerminalFailure(id: a, error: "nope")
        try forceDocumentID(42, rowID: a)
        try repo.retryItem(id: a)
        XCTAssertNil(try documentID(repo, a))

        let b = try doneRowWithDocumentID(repo, path: "/tmp/b.pdf")
        try repo.setStatus(id: b, status: .failed, error: "x", nextRetry: nil, incrementRetry: true)
        XCTAssertNil(try documentID(repo, b))

        let c = try doneRowWithDocumentID(repo, path: "/tmp/c.pdf")
        try repo.setSkipped(id: c, reason: "dup")
        XCTAssertNil(try documentID(repo, c))

        let d = try doneRowWithDocumentID(repo, path: "/tmp/d.pdf")
        try repo.setTerminalFailure(id: d, error: "nope")
        XCTAssertNil(try documentID(repo, d))

        let e = try doneRowWithDocumentID(repo, path: "/tmp/e.pdf")
        try repo.setAwaitingConfirmation(id: e, taskID: "t")
        XCTAssertNil(try documentID(repo, e))
    }

    func testResetAllFailuresClearsDocumentIDOnPendingAndFailedRows() throws {
        let repo = try openRepo()
        let id = try doneRowWithDocumentID(repo, path: "/tmp/f.pdf")
        try repo.setStatus(id: id, status: .failed, error: "x", nextRetry: nil, incrementRetry: true)
        try forceDocumentID(9, rowID: id)
        XCTAssertEqual(try documentID(repo, id), 9)
        try repo.resetAllFailures()
        XCTAssertNil(try documentID(repo, id))
    }

    /// The late id write after `.done` must not land on a row an edit has since re-queued.
    func testSetDocumentIDIgnoresRowNoLongerDone() throws {
        let repo = try openRepo()
        let path = try makeFile("raced.pdf", bytes: 10)
        _ = try repo.addFile(path, fileSize: 10, initialStatus: .done, skippedReason: nil)
        let id = try XCTUnwrap(try repo.getHistory(limit: 10).first { $0.filePath == path }).id
        try repo.setStatus(id: id, status: .pending, error: nil, nextRetry: nil, incrementRetry: false)
        try repo.setDocumentID(id: id, documentID: 77)
        XCTAssertNil(try documentID(repo, id))
    }

    /// Writes document_id directly, bypassing the done-only guard, to seed non-done rows.
    private func forceDocumentID(_ value: Int, rowID: Int64) throws {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_exec(handle, "UPDATE queue SET document_id = \(value) WHERE id = \(rowID);", nil, nil, nil), SQLITE_OK)
    }

    func testDeferWithoutRetryClearsDocumentIDOnlyWhenIdentityCleared() throws {
        let repo = try openRepo()
        let id = try doneRowWithDocumentID(repo, path: "/tmp/defer.pdf")
        try repo.deferWithoutRetry(id: id, until: Date(), freshFileSize: 10, freshFileMtime: nil, clearFileIdentity: false)
        XCTAssertEqual(try documentID(repo, id), 42)
        try repo.deferWithoutRetry(id: id, until: Date(), freshFileSize: 11, freshFileMtime: nil, clearFileIdentity: true)
        XCTAssertNil(try documentID(repo, id))
    }

    func testClearHistoryKeepsDocumentID() throws {
        let repo = try openRepo()
        let id = try doneRowWithDocumentID(repo, path: "/tmp/hidden.pdf")
        try repo.clearUploadHistory()
        XCTAssertTrue(try repo.getHistory(limit: 10).isEmpty, "the row must be hidden")
        let stored = try db?.sync { handle -> Int64 in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT document_id FROM queue WHERE id = \(id) AND hidden = 1", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : -1
        }
        XCTAssertEqual(stored, 42)
    }
}
