// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore

/// Regression coverage for the "archive folder must not sit inside a watched folder" rule.
///
/// An archive inside the watched tree causes every moved file to be re-detected by FSEvents and
/// re-queued. With hash dedup disabled that becomes an unbounded loop of renamed copies on disk
/// and duplicate documents on the server, so the containment check has to survive the ordinary
/// ways two macOS paths can name the same directory.
final class PostUploadContainmentTests: XCTestCase {

    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("containment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        tempRoot = nil
    }

    private func containmentError(archive: String, watch: [String]) -> String? {
        PostUploadPathValidator.validationError(
            actionRawValue: PostUploadAction.moveToArchive.rawValue,
            archiveFolderPath: archive,
            watchPaths: watch
        )
    }

    // MARK: - Baseline

    func testArchiveDirectlyInsideWatchedFolderIsRejected() throws {
        let watch = tempRoot.appendingPathComponent("Scans", isDirectory: true)
        let archive = watch.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        XCTAssertNotNil(
            containmentError(archive: archive.path, watch: [watch.path]),
            "An archive nested in the watched folder must be rejected"
        )
    }

    func testArchiveOutsideWatchedFolderIsAccepted() throws {
        let watch = tempRoot.appendingPathComponent("Scans", isDirectory: true)
        let archive = tempRoot.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: watch, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        XCTAssertNil(
            containmentError(archive: archive.path, watch: [watch.path]),
            "A sibling archive folder is a valid configuration and must not be rejected"
        )
    }

    // MARK: - Bypasses the old byte-exact comparison allowed through

    /// The default APFS volume is case-insensitive, so `scans` and `Scans` are one directory.
    func testCaseDifferingArchivePathIsStillDetectedAsInside() throws {
        let watch = tempRoot.appendingPathComponent("Scans", isDirectory: true)
        let archive = watch.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        let lowercasedArchive = tempRoot
            .appendingPathComponent("scans", isDirectory: true)
            .appendingPathComponent("Archive", isDirectory: true)

        XCTAssertNotNil(
            containmentError(archive: lowercasedArchive.path, watch: [watch.path]),
            "Case differences must not let an archive hide inside a watched folder"
        )
    }

    /// The leaf-only symlink check cannot see an *intermediate* symlink: `attributesOfItem` on
    /// `<link>/Done` traverses the link and reports a plain directory.
    func testArchiveReachedThroughSymlinkedParentIsDetectedAsInside() throws {
        let watch = tempRoot.appendingPathComponent("Scans", isDirectory: true)
        let realArchive = watch.appendingPathComponent("Done", isDirectory: true)
        try FileManager.default.createDirectory(at: realArchive, withIntermediateDirectories: true)

        let link = tempRoot.appendingPathComponent("ArchiveLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: watch)

        let archiveViaLink = link.appendingPathComponent("Done", isDirectory: true)

        XCTAssertNotNil(
            containmentError(archive: archiveViaLink.path, watch: [watch.path]),
            "A symlinked parent must not let an archive hide inside a watched folder"
        )
    }

    /// The watch path itself may be the symlinked one.
    func testSymlinkedWatchPathStillContainsArchive() throws {
        let realWatch = tempRoot.appendingPathComponent("RealScans", isDirectory: true)
        let archive = realWatch.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        let watchLink = tempRoot.appendingPathComponent("ScansLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: watchLink, withDestinationURL: realWatch)

        XCTAssertNotNil(
            containmentError(archive: archive.path, watch: [watchLink.path]),
            "A symlinked watch path must still contain its real subdirectories"
        )
    }

    /// A sibling whose name merely starts with the watch folder's name is not inside it.
    func testSiblingWithSharedNamePrefixIsNotTreatedAsInside() throws {
        let watch = tempRoot.appendingPathComponent("Scans", isDirectory: true)
        let archive = tempRoot.appendingPathComponent("ScansArchive", isDirectory: true)
        try FileManager.default.createDirectory(at: watch, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)

        XCTAssertNil(
            containmentError(archive: archive.path, watch: [watch.path]),
            "'ScansArchive' is a sibling of 'Scans', not a child — the prefix match must be path-aware"
        )
    }
}
