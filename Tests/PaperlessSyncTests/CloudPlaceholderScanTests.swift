// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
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
        await scan(root, gate: first, threshold: cutoff)
        XCTAssertFalse(try isQueued("later.pdf"))
        XCTAssertGreaterThan(try Data(contentsOf: stateFile).count, 2, "The deferral must be saved for the next launch")

        let second = CloudPlaceholderGate(isDataless: { _ in false }, deferred: DeferredPlaceholders(fileURL: stateFile))
        await scan(root, gate: second, threshold: cutoff)
        XCTAssertTrue(try isQueued("later.pdf"), "A former placeholder must bypass the date cutoff")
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

    func testDatalessFlagIsRecognised() {
        XCTAssertTrue(FileMaterialization.isDataless(flags: 0x4000_0000))
        XCTAssertTrue(FileMaterialization.isDataless(flags: 0x4000_0020))
        XCTAssertFalse(FileMaterialization.isDataless(flags: 0x20))
        XCTAssertFalse(FileMaterialization.isDatalessAtPath(tempDir.path), "An ordinary folder is not a placeholder")
    }
}
