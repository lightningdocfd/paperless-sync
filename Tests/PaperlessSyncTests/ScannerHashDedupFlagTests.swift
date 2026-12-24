// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

/// The scanner's local-hash skip must follow the dedup settings and record why it skipped.
final class ScannerHashDedupFlagTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("scan-dedup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Seeds a done row whose hash matches the content, then scans an identical file.
    private func scanIdentical(flag: Bool) async throws -> QueueItem {
        let original = dir.appendingPathComponent("original.pdf")
        try "same content".write(to: original, atomically: true, encoding: .utf8)
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let repo = CompositeSyncRepository(dbManager: db)
        _ = try repo.addFile(original.path, fileSize: 12, initialStatus: .pending, skippedReason: nil)
        let claimed = try XCTUnwrap(
            try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setFileHash(id: claimed.id, hash: try ChecksumUtility.computeSHA256(path: original.path))
        try repo.setStatus(id: claimed.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)

        let copyDir = dir.appendingPathComponent("copy")
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)
        let copy = copyDir.appendingPathComponent("copy.pdf")
        try "same content".write(to: copy, atomically: true, encoding: .utf8)
        await FileScanner().scanDirectory(
            path: copyDir, exclusions: .none, initialStatus: .pending, threshold: nil,
            repository: repo, bypassDebounce: true, enableLocalHashDedup: flag)
        return try XCTUnwrap(try repo.getHistory(limit: 10).first { $0.filePath.hasSuffix("copy.pdf") })
    }

    func testFlagOffQueuesDuplicateAsPending() async throws {
        let item = try await scanIdentical(flag: false)
        XCTAssertEqual(item.status, .pending)
        XCTAssertNil(item.fileHash)
    }

    func testFlagOnSkipsDuplicateWithReason() async throws {
        let item = try await scanIdentical(flag: true)
        XCTAssertEqual(item.status, .skipped)
        XCTAssertEqual(item.skippedReason, DuplicateReason.localHash)
    }
}
