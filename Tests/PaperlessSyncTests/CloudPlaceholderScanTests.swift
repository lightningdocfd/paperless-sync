// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import SQLite3
import XCTest

final class CloudPlaceholderScanTests: XCTestCase {
    private var tempDir: URL!
    private var database: DatabaseManager!
    private var syncRepo: CompositeSyncRepository!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("placeholder-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        database = DatabaseManager(path: tempDir.appendingPathComponent("test.db").path)
        try database.open()
        syncRepo = CompositeSyncRepository(dbManager: database)
    }

    override func tearDownWithError() throws {
        database?.close()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func scan(
        _ root: URL, gate: CloudPlaceholderGate, threshold: Date? = nil
    ) async {
        await FileScanner(placeholders: gate).scanDirectory(
            path: root, exclusions: .none, initialStatus: .pending, threshold: threshold,
            repository: syncRepo, bypassDebounce: true, enableLocalHashDedup: false
        )
    }

    private func isQueued(_ suffix: String) throws -> Bool {
        try syncRepo.getHistory(limit: 10_000).contains { $0.filePath.hasSuffix(suffix) }
    }

    func testPlaceholderIsNotScannedButLocalFileIs() async throws {
        let root = tempDir.appendingPathComponent("watch", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appendingPathComponent("evicted.pdf"))
        try Data("b".utf8).write(to: root.appendingPathComponent("local.pdf"))

        await scan(root, gate: CloudPlaceholderGate(
            isDataless: { $0.hasSuffix("/evicted.pdf") }, deferred: DeferredPlaceholders(fileURL: nil)
        ))

        XCTAssertFalse(try isQueued("evicted.pdf"), "A placeholder must not be queued")
        XCTAssertTrue(try isQueued("local.pdf"), "A downloaded file must still be queued")
    }

    /// A placeholder that downloads while the app is closed keeps its dates; the next launch must
    /// still queue it even though the date cutoff would reject it.
    func testPlaceholderDownloadedWhileClosedBypassesTheDateCutoff() async throws {
        let root = tempDir.appendingPathComponent("watch", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("c".utf8).write(to: root.appendingPathComponent("later.pdf"))
        let stateFile = tempDir.appendingPathComponent("deferred.json")
        let cutoff = Date(timeIntervalSinceNow: 3600)

        let first = CloudPlaceholderGate(isDataless: { _ in true }, deferred: DeferredPlaceholders(fileURL: stateFile))
        await scan(root, gate: first, threshold: Date(timeIntervalSinceNow: -3600))
        XCTAssertFalse(try isQueued("later.pdf"))
        XCTAssertGreaterThan(try Data(contentsOf: stateFile).count, 2, "The deferral must be saved for the next launch")

        let second = CloudPlaceholderGate(isDataless: { _ in false }, deferred: DeferredPlaceholders(fileURL: stateFile))
        await scan(root, gate: second, threshold: cutoff)
        XCTAssertTrue(try isQueued("later.pdf"), "A former placeholder must bypass the date cutoff")
    }

    /// A placeholder older than the cutoff is one the user skipped, so downloading it must not queue it.
    func testSkippedOldPlaceholderIsNeitherRememberedNorQueued() async throws {
        let root = tempDir.appendingPathComponent("watch", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("f".utf8).write(to: root.appendingPathComponent("old.pdf"))
        let store = DeferredPlaceholders(fileURL: nil)
        let cutoff = Date(timeIntervalSinceNow: 3600)

        await scan(root, gate: CloudPlaceholderGate(isDataless: { _ in true }, deferred: store), threshold: cutoff)
        XCTAssertFalse(store.contains(Self.realPath(root.appendingPathComponent("old.pdf").path)))
        await scan(root, gate: CloudPlaceholderGate(isDataless: { _ in false }, deferred: store), threshold: cutoff)
        XCTAssertFalse(try isQueued("old.pdf"))
    }

    func testOrdinaryFileStillRespectsTheDateCutoff() async throws {
        let root = tempDir.appendingPathComponent("watch", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("d".utf8).write(to: root.appendingPathComponent("plain.pdf"))
        await scan(
            root, gate: CloudPlaceholderGate(isDataless: { _ in false }, deferred: DeferredPlaceholders(fileURL: nil)),
            threshold: Date(timeIntervalSinceNow: 3600)
        )
        XCTAssertFalse(try isQueued("plain.pdf"), "The cutoff still applies to ordinary files")
    }

    func testDeferralIsForgottenOnlyAfterTheQueueAcceptsTheFile() async throws {
        let root = tempDir.appendingPathComponent("watch", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("held.pdf")
        try Data("e".utf8).write(to: file)
        let store = DeferredPlaceholders(fileURL: nil)
        // The scanner records the deferral itself, in its own path spelling.
        await scan(root, gate: CloudPlaceholderGate(isDataless: { _ in true }, deferred: store))
        let held = Self.realPath(file.path)
        XCTAssertTrue(store.contains(held), "The scan must remember the placeholder")
        let local = CloudPlaceholderGate(isDataless: { _ in false }, deferred: store)

        database.close()
        let complete = await FileScanner(placeholders: local).scanDirectoryReportingSuccess(
            path: root, exclusions: .none, initialStatus: .pending, threshold: nil,
            repository: syncRepo, bypassDebounce: true, enableLocalHashDedup: false
        )
        XCTAssertFalse(complete, "A rejected queue write is an incomplete scan")
        XCTAssertTrue(store.contains(held), "The deferral must outlive a failed queue write")

        try database.open()
        await scan(root, gate: local)
        XCTAssertTrue(try isQueued("held.pdf"))
        XCTAssertFalse(store.contains(held), "The deferral is forgotten once the file is queued")
    }

    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A full queue stores what fits: those files lose their deferral, and the refused ones keep it.
    func testPartiallyAcceptedBatchClearsOnlyTheAcceptedDeferrals() async throws {
        let root = tempDir.appendingPathComponent("watch", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let names = ["a.pdf", "b.pdf"]
        for name in names { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        let store = DeferredPlaceholders(fileURL: nil)
        await scan(root, gate: CloudPlaceholderGate(isDataless: { _ in true }, deferred: store))
        let held = names.map { Self.realPath(root.appendingPathComponent($0).path) }
        XCTAssertTrue(held.allSatisfy(store.contains))

        let rows = QueueRepository.maxQueueSize - 1
        try database.sync { db in
            let sql = """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows))
            INSERT INTO queue (file_path, status, created_at, updated_at, file_size, file_mtime)
            SELECT '/full/' || i, 'done', 1, 1, 10, 1 FROM n;
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        let complete = await FileScanner(placeholders: CloudPlaceholderGate(isDataless: { _ in false }, deferred: store))
            .scanDirectoryReportingSuccess(
                path: root, exclusions: .none, initialStatus: .pending, threshold: nil,
                repository: syncRepo, bypassDebounce: true, enableLocalHashDedup: false
            )
        XCTAssertFalse(complete, "A refused file means the scan is incomplete")
        let stillHeld = held.filter(store.contains)
        XCTAssertEqual(stillHeld.count, 1, "Only the refused file keeps its deferral")
        let queued = try syncRepo.getHistory(limit: 10).map(\.filePath).filter { $0.contains("/watch/") }
        XCTAssertEqual(queued.count, 1)
        XCTAssertFalse(stillHeld.contains(queued[0]), "The accepted file's deferral is cleared")
    }

    func testFailedDeferralSaveMakesTheScanIncomplete() async throws {
        let root = tempDir.appendingPathComponent("watch", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: root.appendingPathComponent("one.pdf"))
        let unwritable = DeferredPlaceholders(fileURL: tempDir.appendingPathComponent("missing/state.json"))
        let complete = await FileScanner(placeholders: CloudPlaceholderGate(isDataless: { _ in true }, deferred: unwritable))
            .scanDirectoryReportingSuccess(
                path: root, exclusions: .none, initialStatus: .pending, threshold: nil,
                repository: syncRepo, bypassDebounce: true, enableLocalHashDedup: false
            )
        XCTAssertFalse(complete, "Deferrals that are not on disk mean incomplete coverage")
    }

    func testDatalessFlagIsRecognised() {
        XCTAssertTrue(FileMaterialization.isDataless(flags: 0x4000_0000))
        XCTAssertTrue(FileMaterialization.isDataless(flags: 0x4000_0020))
        XCTAssertFalse(FileMaterialization.isDataless(flags: 0x20))
        XCTAssertFalse(FileMaterialization.isDatalessAtPath(tempDir.path), "An ordinary folder is not a placeholder")
    }
}
