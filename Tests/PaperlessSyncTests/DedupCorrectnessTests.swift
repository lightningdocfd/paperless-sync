// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore

/// Regression coverage for the local-deduplication predicate.
///
/// The bug these guard against: `fileHashExists` counted `skipped` rows as proof of upload, and
/// the caller inverted the remote-manifest check. Together they skipped files the server did not
/// have and re-uploaded files it did — a silent backup failure in both directions.
final class DedupCorrectnessTests: XCTestCase {

    private var db: DatabaseManager!
    private var syncRepo: CompositeSyncRepository!
    private var cacheRepo: CacheRepository!

    override func setUpWithError() throws {
        db = DatabaseManager(path: ":memory:")
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
        cacheRepo = CacheRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db.close()
        db = nil
        syncRepo = nil
        cacheRepo = nil
    }

    /// Adds a file, claims it, stamps the hash, and applies `mutate` to set its final state.
    private func makeRow(path: String, hash: String, mutate: (Int64) throws -> Void) throws {
        _ = try syncRepo.addFile(path)
        guard let item = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        else {
            XCTFail("Could not claim queued item for \(path)")
            return
        }
        try syncRepo.setFileHash(id: item.id, hash: hash)
        try mutate(item.id)
    }

    // MARK: - `skipped` is not proof of upload

    /// A file skipped for being oversized was never sent. Treating its hash as "already uploaded"
    /// permanently suppressed every future copy of that content, including after the user raised
    /// the size limit.
    func testSkippedRowIsNotTreatedAsProofOfUpload() throws {
        let hash = "hash-of-oversized-file"
        try makeRow(path: "/tmp/too-big.pdf", hash: hash) { id in
            try self.syncRepo.setSkipped(id: id, reason: "File exceeds size limit")
        }

        XCTAssertFalse(
            try syncRepo.fileHashExists(hash),
            "A skipped file was never uploaded, so its hash must not suppress future uploads"
        )
    }

    func testDoneRowIsProofOfUpload() throws {
        let hash = "hash-of-uploaded-file"
        try makeRow(path: "/tmp/uploaded.pdf", hash: hash) { id in
            try self.syncRepo.setStatus(id: id, status: .done)
        }

        XCTAssertTrue(
            try syncRepo.fileHashExists(hash),
            "A completed upload must suppress re-uploading identical content"
        )
    }

    func testFailedRowIsNotProofOfUpload() throws {
        let hash = "hash-of-failed-file"
        try makeRow(path: "/tmp/failed.pdf", hash: hash) { id in
            try self.syncRepo.setStatus(id: id, status: .failed, error: "boom")
        }

        XCTAssertFalse(
            try syncRepo.fileHashExists(hash),
            "A failed upload must not suppress a retry of identical content"
        )
    }

    // MARK: - Remote manifest semantics

    /// The manifest is positive evidence the server holds the content. Presence means skip;
    /// absence must never on its own mean skip.
    func testRemoteManifestPresenceIsPositiveEvidence() throws {
        try cacheRepo.replaceRemoteManifest(checksums: ["on-server-hash": 1])

        XCTAssertTrue(
            cacheRepo.isChecksumRemote("on-server-hash"),
            "A checksum in the manifest means the server already holds that content"
        )
        XCTAssertFalse(
            cacheRepo.isChecksumRemote("never-seen-hash"),
            "A checksum absent from the manifest is not evidence of anything"
        )
    }

    /// The exact state the old predicate got backwards: server does not have the content, and the
    /// only local row for that hash is a skip. Nothing here justifies suppressing an upload.
    func testNoEvidenceOfUploadMeansNoSuppression() throws {
        let hash = "hash-never-uploaded"
        try makeRow(path: "/tmp/skipped-once.pdf", hash: hash) { id in
            try self.syncRepo.setSkipped(id: id, reason: "Unsupported type")
        }

        XCTAssertFalse(cacheRepo.isChecksumRemote(hash))
        XCTAssertFalse(
            try syncRepo.fileHashExists(hash),
            "With no manifest entry and no completed upload, the file must still be uploadable"
        )
    }
}
