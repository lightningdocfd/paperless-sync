import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// `queue.upload_attempted` (schema v12): migration, when it is set, and when it is cleared.
final class UploadAttemptedPersistenceTests: XCTestCase {
    private var dbPath = ""
    private var directory = URL(fileURLWithPath: NSTemporaryDirectory())
    private var db: DatabaseManager?

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-attempted-\(UUID().uuidString)", isDirectory: true)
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

    private func row(_ repo: CompositeSyncRepository, _ path: String) throws -> QueueItem {
        try XCTUnwrap(try repo.getHistory(limit: 50).first { $0.filePath == path })
    }

    private func rawExec(_ sql: String) {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, sql)
        sqlite3_close(handle)
    }

    func testFreshRowHasNotAttemptedAnUpload() throws {
        let repo = try openRepo()
        _ = try repo.addFile("/tmp/fresh.pdf", fileSize: 5, initialStatus: .pending, skippedReason: nil)
        XCTAssertFalse(try row(repo, "/tmp/fresh.pdf").uploadAttempted)
    }

    func testMarkUploadAttemptedPersists() throws {
        let repo = try openRepo()
        _ = try repo.addFile("/tmp/a.pdf", fileSize: 5, initialStatus: .pending, skippedReason: nil)
        let id = try row(repo, "/tmp/a.pdf").id
        try repo.markUploadAttempted(id: id, device: nil, inode: nil)
        XCTAssertTrue(try row(repo, "/tmp/a.pdf").uploadAttempted)
    }

    func testParkingMarksTheAttempt() throws {
        let repo = try openRepo()
        _ = try repo.addFile("/tmp/p1.pdf", fileSize: 5, initialStatus: .pending, skippedReason: nil)
        _ = try repo.addFile("/tmp/p2.pdf", fileSize: 5, initialStatus: .pending, skippedReason: nil)
        try repo.setAwaitingConfirmation(id: try row(repo, "/tmp/p1.pdf").id, taskID: "t-1")
        try repo.setAwaitingConfirmationByChecksum(id: try row(repo, "/tmp/p2.pdf").id)
        XCTAssertTrue(try row(repo, "/tmp/p1.pdf").uploadAttempted)
        XCTAssertTrue(try row(repo, "/tmp/p2.pdf").uploadAttempted)
    }

    func testContentChangeUpsertClearsTheAttempt() throws {
        let repo = try openRepo()
        let url = directory.appendingPathComponent("c.pdf")
        try Data(repeating: 0x41, count: 10).write(to: url)
        _ = try repo.addFile(url.path, fileSize: 10, initialStatus: .pending, skippedReason: nil)
        try repo.markUploadAttempted(id: try row(repo, url.path).id, device: nil, inode: nil)
        _ = try repo.addFile(url.path, fileSize: 4096, initialStatus: .pending, skippedReason: nil)
        XCTAssertFalse(try row(repo, url.path).uploadAttempted)
    }

    func testDeferWithClearedIdentityClearsTheAttemptButPlainDeferKeepsIt() throws {
        let repo = try openRepo()
        _ = try repo.addFile("/tmp/d.pdf", fileSize: 5, initialStatus: .pending, skippedReason: nil)
        let id = try row(repo, "/tmp/d.pdf").id
        try repo.markUploadAttempted(id: id, device: nil, inode: nil)
        try repo.deferWithoutRetry(id: id, until: Date(), freshFileSize: 5, freshFileMtime: nil, clearFileIdentity: false)
        XCTAssertTrue(try row(repo, "/tmp/d.pdf").uploadAttempted)
        try repo.deferWithoutRetry(id: id, until: Date(), freshFileSize: 6, freshFileMtime: nil, clearFileIdentity: true)
        XCTAssertFalse(try row(repo, "/tmp/d.pdf").uploadAttempted)
    }

    func testV11DatabaseMigratesMarkingRowsThatWereInFlightOrFailed() throws {
        let seed = DatabaseManager(path: dbPath)
        try seed.open()
        let seedRepo = CompositeSyncRepository(dbManager: seed)
        for name in ["plain", "parked", "retried", "interrupted"] {
            _ = try seedRepo.addFile("/tmp/\(name).pdf", fileSize: 5, initialStatus: .pending, skippedReason: nil)
        }
        seed.close()
        rawExec("""
        UPDATE queue SET status = 'awaiting_confirmation' WHERE file_path = '/tmp/parked.pdf';
        UPDATE queue SET status = 'processing' WHERE file_path = '/tmp/interrupted.pdf';
        UPDATE queue SET retries = 2 WHERE file_path = '/tmp/retried.pdf';
        ALTER TABLE queue DROP COLUMN upload_attempted;
        PRAGMA user_version = 11;
        """)

        let repo = try openRepo()
        XCTAssertFalse(try row(repo, "/tmp/plain.pdf").uploadAttempted)
        XCTAssertTrue(try row(repo, "/tmp/parked.pdf").uploadAttempted)
        XCTAssertTrue(try row(repo, "/tmp/retried.pdf").uploadAttempted)
        XCTAssertFalse(try row(repo, "/tmp/interrupted.pdf").uploadAttempted, "a v11 processing row may not have reached the POST")
        XCTAssertEqual(try XCTUnwrap(db).readSchemaVersion(), DatabaseManager.currentSchemaVersion)
    }

    func testMarkUploadAttemptedStoresTheFileIdentityAndEveryClearPathDropsIt() throws {
        let repo = try openRepo()
        let url = directory.appendingPathComponent("ident.pdf")
        try Data(repeating: 0x41, count: 10).write(to: url)
        _ = try repo.addFile(url.path, fileSize: 10, initialStatus: .pending, skippedReason: nil)
        let id = try row(repo, url.path).id

        try repo.markUploadAttempted(id: id, device: 7, inode: 4242)
        XCTAssertEqual(try row(repo, url.path).uploadedDevice, 7)
        XCTAssertEqual(try row(repo, url.path).uploadedInode, 4242)

        try repo.deferWithoutRetry(id: id, until: Date(), freshFileSize: 10, freshFileMtime: nil, clearFileIdentity: false)
        XCTAssertEqual(try row(repo, url.path).uploadedInode, 4242)
        try repo.deferWithoutRetry(id: id, until: Date(), freshFileSize: 10, freshFileMtime: nil, clearFileIdentity: true)
        XCTAssertNil(try row(repo, url.path).uploadedDevice)
        XCTAssertNil(try row(repo, url.path).uploadedInode)

        try repo.markUploadAttempted(id: id, device: 7, inode: 4242)
        _ = try repo.addFile(url.path, fileSize: 4096, initialStatus: .pending, skippedReason: nil)
        XCTAssertNil(try row(repo, url.path).uploadedInode)

        try repo.markUploadAttempted(id: id, device: 7, inode: 4242)
        try repo.setSkipped(id: id, reason: "x")
        XCTAssertNil(try row(repo, url.path).uploadedInode)
    }

    func testLaterAttemptsKeepTheFirstStoredIdentity() throws {
        let repo = try openRepo()
        _ = try repo.addFile("/tmp/first.pdf", fileSize: 5, initialStatus: .pending, skippedReason: nil)
        let id = try row(repo, "/tmp/first.pdf").id
        try repo.markUploadAttempted(id: id, device: 7, inode: 1)
        try repo.markUploadAttempted(id: id, device: 8, inode: 2)
        XCTAssertEqual(try row(repo, "/tmp/first.pdf").uploadedDevice, 7)
        XCTAssertEqual(try row(repo, "/tmp/first.pdf").uploadedInode, 1)
    }

    func testV12DatabaseMigratesWithNullIdentityColumns() throws {
        let seed = DatabaseManager(path: dbPath)
        try seed.open()
        let seedRepo = CompositeSyncRepository(dbManager: seed)
        _ = try seedRepo.addFile("/tmp/old.pdf", fileSize: 5, initialStatus: .pending, skippedReason: nil)
        seed.close()
        rawExec("""
        ALTER TABLE queue DROP COLUMN uploaded_device;
        ALTER TABLE queue DROP COLUMN uploaded_inode;
        UPDATE queue SET upload_attempted = 1;
        PRAGMA user_version = 12;
        """)

        let repo = try openRepo()
        let old = try row(repo, "/tmp/old.pdf")
        XCTAssertTrue(old.uploadAttempted)
        XCTAssertNil(old.uploadedDevice)
        XCTAssertNil(old.uploadedInode)
        XCTAssertEqual(try XCTUnwrap(db).readSchemaVersion(), DatabaseManager.currentSchemaVersion)
    }
}
