// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

final class FileScannerTests: XCTestCase {
    var tempDir: URL!

    /// `FileManager.enumerator` resolves `/var` -> `/private/var` on macOS, so a path built via
    /// `tempDir.appendingPathComponent` never string-matches what the scanner actually stores.
    /// `URL.resolvingSymlinksInPath()` does not fix this (it only resolves existing symlink
    /// *components*, not the `/var` -> `/private/var` bind), so resolve via `realpath(3)` instead.
    private func realPath(_ url: URL) -> String {
        var buf = [Int8](repeating: 0, count: Int(PATH_MAX))
        guard realpath(url.path, &buf) != nil else { return url.path }
        let nullTerminatorIndex = buf.firstIndex(of: 0) ?? buf.endIndex
        let bytes = buf[..<nullTerminatorIndex].map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8) ?? url.path
    }

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }
    
    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }
    
    func testRecursiveScanning() async throws {
        // Setup: Nested files
        let subDir = tempDir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        
        let file1 = tempDir.appendingPathComponent("file1.pdf")
        let file2 = subDir.appendingPathComponent("file2.txt")
        try "test".write(to: file1, atomically: true, encoding: .utf8)
        try "test".write(to: file2, atomically: true, encoding: .utf8)
        
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let scanner = FileScanner()
        
        await scanner.scanDirectory(
            path: tempDir,
            exclusions: .none,
            initialStatus: .pending,
            threshold: nil,
            repository: syncRepo
        )
        
        XCTAssertEqual(try syncRepo.count(status: .pending), 2)
    }
    
    /// Item 12: the dropped-events resync must not bypass the debounce — a file mid-copy needs its
    /// normal settle window, not immediate eligibility. Verified through the observable effect of
    /// `bypassDebounce`: with it, a freshly-scanned row is claimable even under a live debounce
    /// window (its `updated_at` was backdated); without it, the same row is not yet claimable.
    func testBypassDebounceControlsImmediateEligibility() async throws {
        let file = tempDir.appendingPathComponent("mid-copy.pdf")
        try "test".write(to: file, atomically: true, encoding: .utf8)

        let debouncedDB = DatabaseManager(path: ":memory:")
        try debouncedDB.open()
        let debouncedRepo = CompositeSyncRepository(dbManager: debouncedDB)
        let scanner = FileScanner()

        await scanner.scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil,
            repository: debouncedRepo, bypassDebounce: false
        )
        XCTAssertTrue(
            try debouncedRepo.claimNextPendingBatch(debounce: 3600, maxRetries: 3, limit: 10).isEmpty,
            "Without bypassing the debounce, a just-scanned row must not be immediately claimable"
        )

        let bypassDB = DatabaseManager(path: ":memory:")
        try bypassDB.open()
        let bypassRepo = CompositeSyncRepository(dbManager: bypassDB)
        await scanner.scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil,
            repository: bypassRepo, bypassDebounce: true
        )
        XCTAssertFalse(
            try bypassRepo.claimNextPendingBatch(debounce: 3600, maxRetries: 3, limit: 10).isEmpty,
            "Bypassing the debounce must make the row immediately claimable, matching a manual scan"
        )
    }

    func testExcludedFolderIsPrunedAndLookalikeFilenameIsKept() async throws {
        let modules = tempDir.appendingPathComponent("node_modules/pkg")
        try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
        try "test".write(to: modules.appendingPathComponent("x.pdf"), atomically: true, encoding: .utf8)
        try "test".write(to: tempDir.appendingPathComponent("Target receipt.pdf"), atomically: true, encoding: .utf8)

        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let rules = ExclusionRules(categories: [.developerFolders])

        await FileScanner().scanDirectory(
            path: tempDir,
            exclusions: ExclusionEvaluator(rules: rules, watchRoots: [tempDir.path]),
            initialStatus: .pending,
            threshold: nil,
            repository: syncRepo
        )

        XCTAssertEqual(try syncRepo.count(status: .pending), 1)
    }

    func testExclusionDuringScanning() async throws {
        let file1 = tempDir.appendingPathComponent("match.pdf")
        let file2 = tempDir.appendingPathComponent("exclude.tmp")
        try "test".write(to: file1, atomically: true, encoding: .utf8)
        try "test".write(to: file2, atomically: true, encoding: .utf8)
        
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let scanner = FileScanner()
        
        await scanner.scanDirectory(
            path: tempDir,
            exclusions: .filenamePattern("*.tmp"),
            initialStatus: .pending,
            threshold: nil,
            repository: syncRepo
        )
        
        XCTAssertEqual(try syncRepo.count(status: .pending), 1)
    }

    /// Item 1: a same-size edit while the app was closed (or across any scan) must still be
    /// detected via mtime, even though `getDoneFilesLookup()` matches on size alone at the SQL
    /// level. `decideFile` is expected to consult the stored mtime too.
    func testSameSizeEditWithDifferentMtimeIsRescanned() async throws {
        let file = tempDir.appendingPathComponent("edited.pdf")
        try "test".write(to: file, atomically: true, encoding: .utf8)

        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let scanner = FileScanner()

        // First scan: file becomes `done` with its current size/mtime recorded.
        await scanner.scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo
        )
        let firstPass = try syncRepo.getHistory(limit: 10)
        let item = try XCTUnwrap(firstPass.first { $0.filePath == realPath(file) })
        try syncRepo.setStatus(id: item.id, status: .done)

        // Overwrite with different content of the same byte length (so size-only dedup wouldn't
        // catch it, and the SHA-256 differs too, so the fileHashExists dedup check doesn't
        // classify it as a duplicate) and bump the mtime forward.
        try "durd".write(to: file, atomically: true, encoding: .utf8)
        let newMtime = Date().addingTimeInterval(120)
        try FileManager.default.setAttributes([.modificationDate: newMtime], ofItemAtPath: file.path)

        await scanner.scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo
        )

        let afterEdit = try syncRepo.getHistory(limit: 10)
        let reQueued = try XCTUnwrap(afterEdit.first { $0.filePath == realPath(file) })
        XCTAssertEqual(reQueued.status, .pending, "Same-size edit with a changed mtime must be re-queued")
    }

    /// Companion case: unchanged size AND unchanged mtime must NOT be re-queued (a Spotlight
    /// reindex or Time Machine pass touching a `done` file's other metadata must be a no-op).
    func testSameSizeSameMtimeIsNotRescanned() async throws {
        let file = tempDir.appendingPathComponent("untouched.pdf")
        try "test".write(to: file, atomically: true, encoding: .utf8)

        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let scanner = FileScanner()

        await scanner.scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo
        )
        let firstPass = try syncRepo.getHistory(limit: 10)
        let item = try XCTUnwrap(firstPass.first { $0.filePath == realPath(file) })
        try syncRepo.setStatus(id: item.id, status: .done)

        await scanner.scanDirectory(
            path: tempDir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: syncRepo
        )

        let afterRescan = try syncRepo.getHistory(limit: 10)
        let unchanged = try XCTUnwrap(afterRescan.first { $0.filePath == realPath(file) })
        XCTAssertEqual(unchanged.status, .done, "Unchanged size and mtime must not be re-queued")
    }
}
