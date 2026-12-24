// SPDX-License-Identifier: GPL-3.0-only
//
//  StartupScanTests.swift
//  PaperlessSyncTests
//
//  Created for verification of startup upload fix.
//

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

@MainActor
final class StartupScanTests: XCTestCase {
    var db: DatabaseManager!
    var syncRepo: CompositeSyncRepository!
    var fileScanner: FileScanner!
    var tempDir: URL!
    
    override func setUp() async throws {
        db = DatabaseManager(path: ":memory:")
        try? db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
        fileScanner = FileScanner()

        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        db.close()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testLastRunTimePersistence() throws {
        let permissionManager = PermissionManager()
        let syncSettings = SyncSettings(permissionManager: permissionManager)
        let oldTime = syncSettings.lastRunTime

        syncSettings.updateLastRunTime()
        let newTime = syncSettings.lastRunTime

        XCTAssertNotEqual(oldTime, newTime)
        XCTAssertTrue(newTime > oldTime)

        let stored = try XCTUnwrap(SettingsStore.defaults.object(forKey: "lastRunTime") as? Date)
        XCTAssertEqual(stored.timeIntervalSince1970, newTime.timeIntervalSince1970, accuracy: 0.1)
    }

    private func historyEntries() throws -> [QueueItem] {
        try syncRepo.getHistory(limit: 1000)
    }

    private func historyEntries(named filename: String) throws -> [QueueItem] {
        try historyEntries().filter { $0.filePath.hasSuffix("/" + filename) }
    }

    func testStartupScanSkipsFilesOlderThanThreshold() async throws {
        let oldFile = tempDir.appendingPathComponent("imported_old.txt")
        try "old content".write(to: oldFile, atomically: true, encoding: .utf8)
        let oldDate = Date().addingTimeInterval(-100)
        try FileManager.default.setAttributes(
            [.creationDate: oldDate, .modificationDate: oldDate],
            ofItemAtPath: oldFile.path
        )
        // `.addedToDirectoryDateKey` reflects when the item actually landed in this directory and
        // cannot be rolled back via `setAttributes` (it is Spotlight-tracked, not a settable file
        // attribute), so the threshold must be placed safely after the file's real creation time
        // rather than trying to fake it into the past — the fix under test deliberately treats a
        // just-added, old-mtime file as new (see FileScanner.decideFile).
        let threshold = Date().addingTimeInterval(100)

        await fileScanner.scanDirectory(
            path: tempDir,
            exclusions: .none,
            initialStatus: .pending,
            threshold: threshold,
            repository: syncRepo
        )

        let importedEntries = try historyEntries(named: "imported_old.txt")
        XCTAssertEqual(importedEntries.count, 0, "Files older than threshold should not be enqueued")
    }

    func testStartupScanIncludesRecentFilesAtOrAboveThreshold() async throws {
        let threshold = Date()

        let recentFile = tempDir.appendingPathComponent("imported_recent.txt")
        try "fresh content".write(to: recentFile, atomically: true, encoding: .utf8)
        let recentDate = threshold.addingTimeInterval(1)
        try FileManager.default.setAttributes(
            [.creationDate: recentDate, .modificationDate: recentDate],
            ofItemAtPath: recentFile.path
        )

        await fileScanner.scanDirectory(
            path: tempDir,
            exclusions: .none,
            initialStatus: .pending,
            threshold: threshold,
            repository: syncRepo
        )

        let importedEntries = try historyEntries(named: "imported_recent.txt")
        XCTAssertEqual(importedEntries.count, 1, "Files newer than threshold should be discovered")
    }
}
