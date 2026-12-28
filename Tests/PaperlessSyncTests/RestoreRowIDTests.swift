// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Row ids belong to one database file: after a restore the same id can name a different upload, so
/// nothing History held from before may still be usable.
@MainActor
final class RestoreRowIDTests: XCTestCase {
    private var scratch: URL!

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-row-id-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    func testSelectionMadeBeforeARestoreCannotActOnTheRestoredRowWithTheSameID() async throws {
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }
        try insertFailed(controller.db, path: "/live/a")
        let backup = try makeBackup(path: "/backup/b")
        let selected = try rowID(controller.db, path: "/live/a")
        controller.uiOrchestrator.historySelection = [selected]

        try await controller.restoreDatabase(from: backup)

        XCTAssertEqual(try rowID(controller.db, path: "/backup/b"), selected, "the premise: the id is reused")
        let held = Array(controller.uiOrchestrator.historySelection)
        let changed = try await controller.monitoringService.excludeFromUploads(ids: held)
        XCTAssertEqual(changed, 0, "a selection of /live/a must not exclude /backup/b")
    }

    func testNoRowFromTheReplacedDatabaseStaysListedWhileTheFileIsSwapped() async throws {
        let controller = IsolatedRuntime.makeController()
        defer { controller.shutdown() }
        try insertFailed(controller.db, path: "/live/a")
        let backup = try makeBackup(path: "/backup/b")
        controller.refreshState()
        for _ in 0..<500 where controller.recentUploads.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(controller.recentUploads.map(\.filePath), ["/live/a"])

        let entered = expectation(description: "the restore is swapping files")
        let release = DispatchSemaphore(value: 0)
        Self.holdSwap(controller.db, entered: entered, release: release)
        let restore = Task { try await controller.restoreDatabase(from: backup) }
        await fulfillment(of: [entered], timeout: 10)

        XCTAssertEqual(controller.recentUploads.map(\.filePath), [])

        release.signal()
        try await restore.value
    }

    // MARK: - Helpers

    /// Nonisolated so the override is not inferred main-actor: the database queue calls it.
    private nonisolated static func holdSwap(
        _ manager: DatabaseManager, entered: XCTestExpectation, release: DispatchSemaphore
    ) {
        manager.fileMoveOverride = { from, to in
            if from.contains(".restore-staged-") {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 20)
            }
            try FileManager.default.moveItem(atPath: from, toPath: to)
        }
    }

    private func insertFailed(_ manager: DatabaseManager, path: String) throws {
        try manager.sync { handle in
            let sql = """
                INSERT INTO queue (file_path, status, terminal, created_at, updated_at)
                VALUES ('\(path)', 'failed', 1, 1, 1);
                """
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw DatabaseError.executionFailed }
        }
    }

    private func rowID(_ manager: DatabaseManager, path: String) throws -> Int64 {
        try manager.sync { handle in
            var stmt: OpaquePointer?
            let sql = "SELECT id FROM queue WHERE file_path = '\(path)';"
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw DatabaseError.executionFailed }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    private func makeBackup(path: String) throws -> URL {
        let source = DatabaseManager(path: scratch.appendingPathComponent("source.db").path)
        try source.open()
        try insertFailed(source, path: path)
        let url = scratch.appendingPathComponent("backup.db")
        try source.backupDatabase(to: url)
        source.close()
        return url
    }
}
