// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Covers `PaperlessTransport.purgeStaleUploadScratch` and confirms `writeMultipartBody` writes
/// into the scratch directory it sweeps, so a crash mid-upload does not leave a copy of the
/// document in TMPDIR forever. The confirmation
/// flow this scratch directory feeds.
final class UploadScratchPurgeTests: XCTestCase {

    /// Minimal token store — the transport requires one but these tests never hit the network.
    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    private var testDirectory: URL!

    override func setUp() {
        super.setUp()
        testDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UploadScratchPurgeTests-\(UUID().uuidString)", isDirectory: true)
        PaperlessTransport.uploadScratchDirectoryOverride = testDirectory
    }

    override func tearDown() {
        PaperlessTransport.uploadScratchDirectoryOverride = nil
        if let testDirectory {
            try? FileManager.default.removeItem(at: testDirectory)
        }
        testDirectory = nil
        super.tearDown()
    }

    /// Sets a file's modification date without touching its content.
    private func setModificationDate(_ date: Date, at url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    // MARK: (a) Old file is removed

    func testPurge_removesFileOlderThanThreshold() throws {
        _ = try PaperlessTransport.ensureUploadScratchDirectoryExists()
        let staleFile = testDirectory.appendingPathComponent("stale-upload")
        try Data("stale".utf8).write(to: staleFile)
        try setModificationDate(Date().addingTimeInterval(-7200), at: staleFile)

        PaperlessTransport.purgeStaleUploadScratch(olderThan: 3600, now: Date())

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: staleFile.path),
            "A file older than the threshold should be removed"
        )
    }

    // MARK: (b) Fresh file is kept

    func testPurge_keepsFileNewerThanThreshold() throws {
        _ = try PaperlessTransport.ensureUploadScratchDirectoryExists()
        let freshFile = testDirectory.appendingPathComponent("fresh-upload")
        try Data("fresh".utf8).write(to: freshFile)
        try setModificationDate(Date().addingTimeInterval(-60), at: freshFile)

        PaperlessTransport.purgeStaleUploadScratch(olderThan: 3600, now: Date())

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: freshFile.path),
            "A recently written file should be kept"
        )
    }

    // MARK: (c) Subdirectory and symlink to outside file are left alone

    func testPurge_leavesSubdirectoriesAndSymlinksAlone() throws {
        _ = try PaperlessTransport.ensureUploadScratchDirectoryExists()

        let subdirectory = testDirectory.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: true)
        let nestedOldFile = subdirectory.appendingPathComponent("nested-old-file")
        try Data("nested".utf8).write(to: nestedOldFile)
        try setModificationDate(Date().addingTimeInterval(-7200), at: nestedOldFile)

        let outsideTarget = FileManager.default.temporaryDirectory
            .appendingPathComponent("UploadScratchPurgeTests-outside-\(UUID().uuidString)")
        try Data("outside-target".utf8).write(to: outsideTarget)
        defer { try? FileManager.default.removeItem(at: outsideTarget) }

        let symlink = testDirectory.appendingPathComponent("link-to-outside")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outsideTarget)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-7200)],
            ofItemAtPath: symlink.path
        )

        PaperlessTransport.purgeStaleUploadScratch(olderThan: 3600, now: Date())

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: subdirectory.path),
            "The subdirectory itself should not be removed"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: nestedOldFile.path),
            "Nested contents should not be swept — only the scratch directory's direct entries are considered"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: outsideTarget.path),
            "The symlink's target outside the scratch directory must survive the purge"
        )
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: symlink.path),
            outsideTarget.path,
            "The symlink itself should be left in place, never followed or deleted"
        )
    }

    // MARK: (c2) Loose permissions on a pre-existing directory are tightened

    func testEnsureUploadScratchDirectoryExists_tightensPermissionsOnAPreExistingDirectory() throws {
        // Simulate the directory already existing with looser permissions than 0700 — an older
        // app version, or anything else that happened to create it first. Document bytes land
        // here between being read off disk and handed to URLSession, so this must not be left
        // world-readable/writable forever just because the directory already existed.
        try FileManager.default.createDirectory(
            at: testDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755]
        )
        let before = try FileManager.default.attributesOfItem(atPath: testDirectory.path)[.posixPermissions] as? Int
        XCTAssertEqual(before, 0o755, "Test setup sanity check")

        _ = try PaperlessTransport.ensureUploadScratchDirectoryExists()

        let after = try FileManager.default.attributesOfItem(atPath: testDirectory.path)[.posixPermissions] as? Int
        XCTAssertEqual(after, 0o700, "An already-existing scratch directory must have its permissions tightened")
    }

    // MARK: (d) writeMultipartBody writes inside the scratch directory

    func testWriteMultipartBody_writesIntoScratchDirectory() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())

        let sourceFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("UploadScratchPurgeTests-source-\(UUID().uuidString).txt")
        try Data("document body".utf8).write(to: sourceFile)
        defer { try? FileManager.default.removeItem(at: sourceFile) }

        let fields = PaperlessTransport.MultipartFields(tagIDs: [], correspondentID: nil, documentTypeID: nil)
        let bodyFileURL = try await transport.writeMultipartBody(
            fileURL: sourceFile,
            fields: fields,
            boundary: "Boundary-\(UUID().uuidString)"
        )
        defer { try? FileManager.default.removeItem(at: bodyFileURL) }

        XCTAssertEqual(
            bodyFileURL.deletingLastPathComponent().standardizedFileURL,
            testDirectory.standardizedFileURL,
            "The multipart body should be written inside the upload scratch directory"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: bodyFileURL.path))
    }
}
