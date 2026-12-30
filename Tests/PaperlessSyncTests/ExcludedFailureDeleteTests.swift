// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore

/// An upload that ends in failure after its file was excluded must not lose the exclusion.
final class ExcludedFailureDeleteTests: XCTestCase {
    private var base: URL!
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("excluded-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        db = DatabaseManager(path: base.appendingPathComponent("queue.db").path)
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        try FileManager.default.removeItem(at: base)
    }

    private func excludedThenFailed() throws -> Int64 {
        let id = try excluded()
        try repo.setTerminalFailure(id: id, error: "rejected")
        return id
    }

    /// A late auth failure leaves the row `failed` but not terminal.
    private func excludedThenAuthFailed() throws -> Int64 {
        let id = try excluded()
        try repo.setStatus(id: id, status: .failed, error: "Auth failed")
        return id
    }

    private func excluded() throws -> Int64 {
        _ = try repo.addFile("/tmp/excluded.pdf", fileSize: 8, initialStatus: .skipped, skippedReason: "Duplicate")
        let id = try XCTUnwrap(try repo.getHistoryIncludingHidden(limit: 1).first).id
        XCTAssertEqual(try repo.excludeFromUploads(ids: [id]), 1)
        return id
    }

    private func assertExclusionKeptAndHidden() throws {
        XCTAssertEqual(try repo.getExcludedUploads().count, 1)
        XCTAssertEqual(try repo.getHistory(limit: 10).count, 0)
        XCTAssertEqual(try repo.count(status: .failed), 0)
    }

    func testClearHistoryKeepsTheExclusion() throws {
        _ = try excludedThenFailed()
        try repo.clearUploadHistory()
        try assertExclusionKeptAndHidden()
    }

    func testDeletingFailedUploadsKeepsTheExclusion() throws {
        _ = try excludedThenFailed()
        try repo.deleteUploads(status: .failed)
        try assertExclusionKeptAndHidden()
    }

    func testDeletingTheRowKeepsTheExclusion() throws {
        let id = try excludedThenFailed()
        try repo.deleteUploads(ids: [id])
        try assertExclusionKeptAndHidden()
    }

    func testClearHistoryClearsAnExcludedAuthFailure() throws {
        _ = try excludedThenAuthFailed()
        try repo.clearUploadHistory()
        try assertExclusionKeptAndHidden()
    }

    func testDeletingFailedUploadsClearsAnExcludedAuthFailure() throws {
        _ = try excludedThenAuthFailed()
        try repo.deleteUploads(status: .failed)
        try assertExclusionKeptAndHidden()
    }

    func testDeletingTheRowClearsAnExcludedAuthFailure() throws {
        let id = try excludedThenAuthFailed()
        try repo.deleteUploads(ids: [id])
        try assertExclusionKeptAndHidden()
    }

    func testRetryingAllFailuresLeavesTheExcludedRowAlone() throws {
        _ = try excludedThenFailed()
        try repo.resetAllFailures()
        XCTAssertEqual(try repo.getExcludedUploads().first?.status, .failed)
    }

    func testRemovingTheFileKeepsTheExclusion() throws {
        _ = try excludedThenFailed()
        try repo.deletePendingOrFailed(path: "/tmp/excluded.pdf")
        XCTAssertEqual(try repo.getExcludedUploads().count, 1)
    }

    func testRemovingTheFolderKeepsTheExclusion() throws {
        _ = try excludedThenFailed()
        try repo.deletePendingOrFailed(underDirectory: "/tmp")
        XCTAssertEqual(try repo.getExcludedUploads().count, 1)
    }

    func testDroppingAMissingFileKeepsTheExclusion() throws {
        let id = try excludedThenFailed()
        try repo.deleteItem(id: id)
        XCTAssertEqual(try repo.getExcludedUploads().count, 1)
    }
}
