// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore

final class SyncLockoutAndFileDetectionTests: XCTestCase {
    func testAuthFailuresDuringLockoutDoNotRetripOrExtend() async {
        let cb = CircuitBreaker()
        for _ in 0..<4 { _ = await cb.recordAuthFailure() }
        let first = await cb.recordAuthFailure()
        XCTAssertTrue(first.tripped)
        let until = await cb.checkAuthLockout()
        for _ in 0..<3 {
            let again = await cb.recordAuthFailure()
            XCTAssertFalse(again.tripped)
        }
        let after = await cb.checkAuthLockout()
        XCTAssertEqual(until, after)
    }

    func testAddFilesWithStatusBackfillsNullMtimeWithoutRequeue() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let repo = CompositeSyncRepository(dbManager: db)
        let path = "/tmp/r2-backfill.pdf"
        _ = try repo.addFilesWithStatus([ScannedFile(path: path, size: 100, status: .pending)])
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setStatus(id: item.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)
        _ = try db.sync { handle in
            sqlite3_exec(handle, "UPDATE queue SET file_mtime = NULL, updated_at = 1000", nil, nil, nil)
        }
        _ = try repo.addFilesWithStatus([ScannedFile(path: path, size: 100, status: .pending, mtime: 12345)])
        var mtime: Double?
        var updatedAt: Double?
        try db.sync { handle in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            sqlite3_prepare_v2(handle, "SELECT file_mtime, updated_at FROM queue", -1, &stmt, nil)
            if sqlite3_step(stmt) == SQLITE_ROW {
                if sqlite3_column_type(stmt, 0) != SQLITE_NULL { mtime = sqlite3_column_double(stmt, 0) }
                updatedAt = sqlite3_column_double(stmt, 1)
            }
        }
        XCTAssertEqual(mtime, 12345)
        XCTAssertEqual(updatedAt, 1000)
        XCTAssertEqual(try repo.count(status: .done), 1)
    }

    func testScratchRootSymlinkIsReplacedNotFollowed() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScratchRoot-\(UUID().uuidString)", isDirectory: true)
        let target = base.appendingPathComponent("target", isDirectory: true)
        let root = base.appendingPathComponent("PaperlessSyncUploads", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: target)
        let marker = target.appendingPathComponent("keep")
        try Data("x".utf8).write(to: marker)
        PaperlessTransport.uploadScratchDirectoryOverride = root
        defer {
            PaperlessTransport.uploadScratchDirectoryOverride = nil
            try? FileManager.default.removeItem(at: base)
        }

        _ = try PaperlessTransport.ensureUploadScratchDirectoryExists()

        var info = stat()
        XCTAssertEqual(lstat(root.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testMagicBytesTwoByteFilesDetected() throws {
        let transport = PaperlessTransport(tokenStore: NoOp())
        let mz = FileManager.default.temporaryDirectory.appendingPathComponent("r2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: mz) }
        try Data([0x4D, 0x5A]).write(to: mz)
        XCTAssertEqual(try transport.detectMimeTypeFromMagicBytes(url: mz), "application/x-msdownload")
    }

    private struct NoOp: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }
}
