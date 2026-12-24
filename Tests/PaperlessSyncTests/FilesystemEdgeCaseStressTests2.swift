// SPDX-License-Identifier: GPL-3.0-only
//
//  FilesystemEdgeCaseStressTests2.swift
//  PaperlessSyncTests
//
//  Stress coverage for the intake boundary, part 2: symlinks and hard links (c), package
//  bundles (d), missing/unreadable/replaced watch roots (e), and post-upload move edge cases (f).
//  See `FilesystemEdgeCaseStressTests.swift` (part 1) for filename and file-size edge cases, and
//  for the general approach (real files, real in-memory SQLite queue, no live DB/server).
//

import Foundation
import XCTest

@testable import PaperlessSyncCore

final class FilesystemEdgeCaseStressTests2: XCTestCase {
    var db: DatabaseManager!
    var syncRepo: CompositeSyncRepository!
    var cacheRepo: CacheRepository!
    var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        db = DatabaseManager(path: ":memory:")
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
        cacheRepo = CacheRepository(dbManager: db)

        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-edge2-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        db.close()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        db = nil
        syncRepo = nil
        cacheRepo = nil
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func write(_ contents: String, to url: URL, mtimeOffset: TimeInterval = -30) throws {
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(mtimeOffset)], ofItemAtPath: url.path
        )
    }

    private func historyEntries() throws -> [QueueItem] {
        try syncRepo.getHistory(limit: 10_000)
    }

    private func historyEntry(forPathSuffix suffix: String) throws -> QueueItem? {
        try historyEntries().first { $0.filePath.hasSuffix(suffix) }
    }

    private func makeEngine(client: MockUploadClient, watchPaths: [String], maxConcurrentUploads: Int = 2) -> SyncEngine {
        let runtimeConfig = makeTestRuntimeConfig(
            watchPaths: watchPaths,
            maxConcurrentUploads: maxConcurrentUploads,
            enableHashDedup: true
        )
        return SyncEngine(
            client: client,
            syncRepo: syncRepo,
            cacheRepo: cacheRepo,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: runtimeConfig),
            progressReporter: MockProgressReporter()
        )
    }

    // MARK: - (c) Symlinks and hard links

    /// A symlink pointing outside the watch root must never be scanned as if it were a real file
    /// inside the root — `FileScanner.decideFile` excludes anything where `isSymbolicLink == true`.
    func testSymlinkToFileOutsideWatchRoot_isNeverScanned() async throws {
        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-edge2-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outsideDir) }

        let outsideFile = outsideDir.appendingPathComponent("secret.pdf")
        try write("outside-content", to: outsideFile)

        let symlinkURL = tempDir.appendingPathComponent("link-to-secret.pdf")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideFile)

        await FileScanner().scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true
        )

        let entries = try historyEntries()
        XCTAssertTrue(entries.isEmpty, "A symlink to a file outside the watch root must never be queued")
    }

    /// A cloud placeholder must not be hashed or queued (reading it would download it); a local
    /// file beside it is still found.
    func testCloudPlaceholder_isNotScannedButLocalFileIs() async throws {
        let placeholder = tempDir.appendingPathComponent("evicted.pdf")
        let local = tempDir.appendingPathComponent("local.pdf")
        try write("placeholder-content", to: placeholder)
        try write("local-content", to: local)

        await FileScanner(isDataless: { $0.hasSuffix("/evicted.pdf") }).scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo,
            bypassDebounce: true, enableLocalHashDedup: true
        )

        XCTAssertNil(try historyEntry(forPathSuffix: "evicted.pdf"), "A placeholder must not be queued")
        XCTAssertNotNil(try historyEntry(forPathSuffix: "local.pdf"), "A downloaded file must still be queued")
    }

    func testDatalessFlagIsRecognised() {
        XCTAssertTrue(FileMaterialization.isDataless(flags: 0x4000_0000))
        XCTAssertTrue(FileMaterialization.isDataless(flags: 0x4000_0020))
        XCTAssertFalse(FileMaterialization.isDataless(flags: 0x20))
        XCTAssertFalse(FileMaterialization.isDatalessAtPath(tempDir.path), "An ordinary folder is not a placeholder")
    }

    /// A directory symlink that loops back to its own parent must not hang the scan. macOS's
    /// `FileManager` directory enumerator reports symlinks as entries but does not descend into
    /// them, so this is primarily a regression guard with a hard timeout as the safety net.
    func testSymlinkLoopDirectory_doesNotHangTheScan() async throws {
        let loopDir = tempDir.appendingPathComponent("loop", isDirectory: true)
        try FileManager.default.createDirectory(at: loopDir, withIntermediateDirectories: true)
        let loopLinkURL = loopDir.appendingPathComponent("back-to-parent")
        try FileManager.default.createSymbolicLink(at: loopLinkURL, withDestinationURL: tempDir)

        let realFile = loopDir.appendingPathComponent("real.pdf")
        try write("loop-content", to: realFile)

        let expectation = XCTestExpectation(description: "scan completes despite the symlink loop")
        let scanRoot = try XCTUnwrap(tempDir)
        let repository = try XCTUnwrap(syncRepo)
        Task {
            await FileScanner().scanDirectory(
                path: scanRoot, exclusions: .none, initialStatus: .pending, threshold: nil, repository: repository, bypassDebounce: true
            )
            expectation.fulfill()
        }
        await fulfillment(of: [expectation], timeout: 15)

        let entry = try historyEntry(forPathSuffix: "real.pdf")
        XCTAssertNotNil(entry, "The real file inside the loop directory must still be found")
    }

    /// A hard link to a file whose content was already uploaded (a `done` row exists for its hash)
    /// must be deduped by content hash at scan time — `FileScanner.decideFile` marks it `.skipped`
    /// rather than re-queuing it as pending.
    func testHardLinkToAlreadyUploadedFile_isDedupedByHash() async throws {
        let originalURL = tempDir.appendingPathComponent("original.pdf")
        try write("hard-link-content", to: originalURL)
        let hash = try ChecksumUtility.computeSHA256(path: originalURL.path)

        // Simulate the original having already been uploaded: a 'done' row carrying this hash.
        _ = try syncRepo.addFile(originalURL.path, fileSize: Int64("hard-link-content".utf8.count), initialStatus: .pending)
        let claimed = try XCTUnwrap(syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try syncRepo.setFileHash(id: claimed.id, hash: hash)
        try syncRepo.setStatus(id: claimed.id, status: .done, error: nil, nextRetry: nil, incrementRetry: false)

        let hardLinkURL = tempDir.appendingPathComponent("hardlink.pdf")
        try FileManager.default.linkItem(at: originalURL, to: hardLinkURL)

        await FileScanner().scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true,
            enableLocalHashDedup: true
        )

        let hardLinkEntry = try historyEntry(forPathSuffix: "hardlink.pdf")
        XCTAssertEqual(hardLinkEntry?.status, .skipped, "A hard link to already-uploaded content must be deduped, not re-uploaded")
    }

    // MARK: - (d) Package bundles

    /// `.rtfd` is a package (directory) bundle; `FileScanner`'s enumerator is built with
    /// `.skipsPackageDescendants`, so its internal files (`TXT.rtf`, images) must never be queued
    /// as loose documents.
    func testRTFDPackageBundle_internalsAreNotScannedAsLooseFiles() async throws {
        let bundleURL = tempDir.appendingPathComponent("Note.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try write("{\\rtf1 body}", to: bundleURL.appendingPathComponent("TXT.rtf"))

        await FileScanner().scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true
        )

        let entries = try historyEntries()
        XCTAssertTrue(entries.isEmpty, "Nothing inside a .rtfd package must be scanned as a loose file; found: \(entries.map(\.filePath))")
    }

    /// `.app` bundles are the canonical macOS package type; their `Contents/` internals (Info.plist,
    /// executables) must never be queued.
    func testAppPackageBundle_internalsAreNotScannedAsLooseFiles() async throws {
        let bundleURL = tempDir.appendingPathComponent("Tiny.app", isDirectory: true)
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
        try write("<plist/>", to: contentsURL.appendingPathComponent("Info.plist"))

        await FileScanner().scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true
        )

        let entries = try historyEntries()
        XCTAssertTrue(entries.isEmpty, "Nothing inside a .app package must be scanned as a loose file; found: \(entries.map(\.filePath))")
    }

    // MARK: - (e) Missing roots, unreadable files, and file/directory swaps

    /// A queued row whose underlying file disappears before processing must be removed outright
    /// (no retry storm) — `SyncEngine.processItem` already special-cases this via
    /// `FileManager.default.fileExists`; this pins the behavior down for the watch-root-removed
    /// scenario specifically.
    func testFileDeletedBeforeProcessing_rowIsRemovedNotRetried() async throws {
        let fileURL = tempDir.appendingPathComponent("vanishing.pdf")
        try write("will-vanish", to: fileURL)
        _ = try syncRepo.addFile(fileURL.path, fileSize: Int64("will-vanish".utf8.count), initialStatus: .pending)

        // Simulate the watch root being removed out from under the queued row.
        try FileManager.default.removeItem(at: fileURL)

        let client = MockUploadClient()
        let engine = makeEngine(client: client, watchPaths: [tempDir.path])
        await engine.runOneBatchForTesting()

        let entry = try historyEntry(forPathSuffix: "vanishing.pdf")
        XCTAssertNil(entry, "A row whose file vanished must be deleted outright, not left to retry forever")
        let uploadCount = await client.uploadedPaths.count
        XCTAssertEqual(uploadCount, 0)
    }

    /// A watch root that reappears (recreated) after being removed must scan cleanly again — no
    /// crash, no stale state from the deletion.
    func testWatchRootRemovedThenRecreated_scansCleanlyAfterward() async throws {
        let watchRoot = tempDir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: watchRoot, withIntermediateDirectories: true)
        try write("before-removal", to: watchRoot.appendingPathComponent("a.pdf"))

        await FileScanner().scanDirectory(
            path: watchRoot, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true
        )
        XCTAssertNotNil(try historyEntry(forPathSuffix: "a.pdf"))

        try FileManager.default.removeItem(at: watchRoot)
        try FileManager.default.createDirectory(at: watchRoot, withIntermediateDirectories: true)
        try write("after-recreation", to: watchRoot.appendingPathComponent("b.pdf"))

        // Scanning a recreated root must not crash even though a stale 'pending' row still exists
        // in the queue for the now-gone a.pdf.
        await FileScanner().scanDirectory(
            path: watchRoot, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true
        )
        let bEntry = try historyEntry(forPathSuffix: "b.pdf")
        XCTAssertEqual(bEntry?.status, .pending, "The recreated root's new file must be picked up")
    }

    /// A file with permissions revoked (chmod 000) must never be queued by the scanner —
    /// `FileScanner.decideFile` checks `FileManager.default.isReadableFile(atPath:)` before adding.
    func testUnreadableFile_isNotQueuedByScanner() async throws {
        let fileURL = tempDir.appendingPathComponent("locked.pdf")
        try write("locked-content", to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path) }

        // chmod 000 does not stop the file's owner from reading it when running as root (common in
        // some CI containers); if this process can still read it, the precondition for this test
        // does not hold on this host.
        guard !FileManager.default.isReadableFile(atPath: fileURL.path) else {
            throw XCTSkip("Running with privileges that bypass chmod 000 on this host")
        }

        await FileScanner().scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true
        )

        let entry = try historyEntry(forPathSuffix: "locked.pdf")
        XCTAssertNil(entry, "An unreadable file must not be queued")
    }

    /// A path that used to be a file and is now a directory of the same name must not crash the
    /// scanner — `decideFile`'s `isRegularFile` guard simply excludes it.
    func testFileReplacedByDirectoryOfSameName_doesNotCrashScan() async throws {
        let path = tempDir.appendingPathComponent("shapeshifter.pdf")
        try write("was-a-file", to: path)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        try write("now-a-directory-child", to: path.appendingPathComponent("child.pdf"))

        await FileScanner().scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo, bypassDebounce: true
        )

        // No crash is the primary assertion; the child inside the new directory should still be
        // found as an ordinary file.
        let childEntry = try historyEntry(forPathSuffix: "child.pdf")
        XCTAssertNotNil(childEntry)
        let shapeshifterAsFileEntry = try historyEntries().first { $0.filePath == path.path }
        XCTAssertNil(shapeshifterAsFileEntry, "The directory itself must never be queued as if it were a document")
    }

    // MARK: - (f) Post-upload move edge cases

    /// Moving to an archive folder that already has a same-named file must not silently overwrite
    /// or lose either file: `SyncRouting.applyPostUploadAction` retries with a disambiguated name on
    /// collision (`NSFileWriteFileExistsError`).
    func testMoveToArchive_nameCollision_bothFilesSurviveWithNoDataLoss() async throws {
        let archiveDir = tempDir.appendingPathComponent("archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try write("existing-archived-content", to: archiveDir.appendingPathComponent("report.pdf"))

        let sourceURL = tempDir.appendingPathComponent("report.pdf")
        try write("new-source-content", to: sourceURL)

        try SyncRouting.applyPostUploadAction(
            rawValue: PostUploadAction.moveToArchive.rawValue,
            archiveFolderPath: archiveDir.path,
            sourcePath: sourceURL.path
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path), "The original must be gone after a successful move")

        let archiveContents = try FileManager.default.contentsOfDirectory(at: archiveDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(archiveContents.count, 2, "Both the pre-existing and the newly moved file must be present, not overwritten")

        let existingContent = try String(contentsOf: archiveDir.appendingPathComponent("report.pdf"), encoding: .utf8)
        XCTAssertEqual(existingContent, "existing-archived-content", "The pre-existing archived file must be untouched")

        let movedFileURL = try XCTUnwrap(archiveContents.first { $0.lastPathComponent != "report.pdf" })
        let movedContent = try String(contentsOf: movedFileURL, encoding: .utf8)
        XCTAssertEqual(movedContent, "new-source-content", "The newly moved file's content must survive under its disambiguated name")
    }

    /// A configured archive destination equal to, or nested inside, a watch root must be rejected
    /// at validation time — `PostUploadPathValidator.validationError` is the guard that prevents an
    /// archived file from being immediately re-detected by FSEvents and re-queued forever.
    func testArchiveDestinationEqualToOrInsideWatchRoot_isRejectedByValidator() throws {
        let watchRoot = tempDir.path

        let errorForRootItself = PostUploadPathValidator.validationError(
            actionRawValue: PostUploadAction.moveToArchive.rawValue,
            archiveFolderPath: watchRoot,
            watchPaths: [watchRoot]
        )
        XCTAssertNotNil(errorForRootItself, "Archiving directly into the watch root itself must be rejected")

        let nestedArchive = tempDir.appendingPathComponent("Archive").path
        let errorForNested = PostUploadPathValidator.validationError(
            actionRawValue: PostUploadAction.moveToArchive.rawValue,
            archiveFolderPath: nestedArchive,
            watchPaths: [watchRoot]
        )
        XCTAssertNotNil(errorForNested, "Archiving into a subfolder of the watch root must be rejected")

        let outsideArchive = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-edge2-outside-archive-\(UUID().uuidString)").path
        let errorForOutside = PostUploadPathValidator.validationError(
            actionRawValue: PostUploadAction.moveToArchive.rawValue,
            archiveFolderPath: outsideArchive,
            watchPaths: [watchRoot]
        )
        XCTAssertNil(errorForOutside, "An archive folder genuinely outside every watch root must validate cleanly")
    }

    /// A destination on a different volume than the source cannot use a simple rename — this
    /// exercises that `FileManager.moveItem` (used by `applyPostUploadAction`) copies-then-deletes
    /// across volumes rather than losing data, using an actual mounted volume under /Volumes when
    /// one is available and writable.
    func testMoveToArchive_crossVolume_noDataLoss() throws {
        let volumes = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []
        guard let externalVolume = volumes.first(where: { $0 != "Macintosh HD" }) else {
            throw XCTSkip("No secondary /Volumes mount available on this host")
        }
        let archiveDir = URL(fileURLWithPath: "/Volumes/\(externalVolume)")
            .appendingPathComponent("paperlesssync-cross-volume-test-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        } catch {
            throw XCTSkip("Secondary volume is not writable by this test process: \(error)")
        }
        defer { try? FileManager.default.removeItem(at: archiveDir) }

        let sourceURL = tempDir.appendingPathComponent("cross-volume.pdf")
        try write("cross-volume-content", to: sourceURL)

        try SyncRouting.applyPostUploadAction(
            rawValue: PostUploadAction.moveToArchive.rawValue,
            archiveFolderPath: archiveDir.path,
            sourcePath: sourceURL.path
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path), "Original must be gone only once the copy landed")
        let movedContent = try String(contentsOf: archiveDir.appendingPathComponent("cross-volume.pdf"), encoding: .utf8)
        XCTAssertEqual(movedContent, "cross-volume-content", "Content must survive a cross-volume move intact")
    }
}
