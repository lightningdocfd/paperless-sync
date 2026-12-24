// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import SQLite3
import Testing

/// A full queue refuses new paths loudly: the batch throws, the scan reports failure and the state is exposed.
struct QueueCapacityVisibilityTests {
    private func fullRepo(leaving room: Int = 0) throws -> (DatabaseManager, CompositeSyncRepository) {
        let manager = DatabaseManager(path: ":memory:")
        try manager.open()
        let rows = QueueRepository.maxQueueSize - room
        try manager.sync { db in
            let sql = """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows))
            INSERT INTO queue (file_path, status, created_at, updated_at, file_size, file_mtime)
            SELECT '/full/' || i, 'done', 1, 1, 10, 1 FROM n;
            """
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        return (manager, CompositeSyncRepository(dbManager: manager))
    }

    @Test func batchThatDoesNotFitStoresWhatFitsThenThrowsQueueFull() throws {
        let (manager, repo) = try fullRepo(leaving: 1)
        defer { manager.close() }
        let files = (0..<3).map { ScannedFile(path: "/new/\($0).pdf", size: 1, status: .pending, hash: nil) }
        let error = #expect(throws: DatabaseError.self) { try repo.addFilesWithStatus(files) }
        guard case .queueFull(let refused, let refusedPaths)? = error else { Issue.record("got \(String(describing: error))"); return }
        #expect(refused == 2)
        #expect(refusedPaths == ["/new/1.pdf", "/new/2.pdf"], "only the files that did not fit are reported")
        #expect(try repo.count(status: .pending) == 1)
        #expect(repo.notifications.capacity.isFull)
        #expect(repo.notifications.capacity.everRefused)
    }

    @Test func singleFileRefusalIsRecorded() throws {
        let (manager, repo) = try fullRepo()
        defer { manager.close() }
        #expect(throws: DatabaseError.self) { try repo.addFile("/new/one.pdf", fileSize: 1) }
        #expect(repo.notifications.capacity.isFull)
        #expect(repo.notifications.capacity.everRefused)
    }

    @Test func roomClearsTheLiveFlagButNotTheSessionRecord() throws {
        let (manager, repo) = try fullRepo()
        defer { manager.close() }
        #expect(throws: DatabaseError.self) { try repo.addFile("/new/one.pdf", fileSize: 1) }
        try manager.sync { db in #expect(sqlite3_exec(db, "DELETE FROM queue WHERE file_path = '/full/1';", nil, nil, nil) == SQLITE_OK) }
        #expect(try repo.addFile("/new/two.pdf", fileSize: 1))
        #expect(!repo.notifications.capacity.isFull)
        #expect(repo.notifications.capacity.everRefused)
    }

    @Test func warningIsOncePerBurst() {
        let state = QueueCapacityState()
        #expect(state.noteRefusal())
        #expect(!state.noteRefusal())
        state.noteRoom()
        #expect(state.noteRefusal())
    }

    @Test func scanReportsFailureWhenCapacityCutTheBatchShort() async throws {
        let (manager, repo) = try fullRepo()
        defer { manager.close() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("a.pdf"))
        let ok = await FileScanner().scanDirectoryReportingSuccess(
            path: dir, exclusions: .none, initialStatus: .pending, threshold: nil, repository: repo,
            bypassDebounce: true, enableLocalHashDedup: false)
        #expect(!ok)
    }
}

/// Freeing rows (delete or retention) ends the full state and asks the monitor to rescan what was refused.
struct QueueFullTransitionTests {
    private func fullRepo() throws -> (DatabaseManager, CompositeSyncRepository) {
        let manager = DatabaseManager(path: ":memory:")
        try manager.open()
        try manager.sync { db in
            let sql = """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(QueueRepository.maxQueueSize))
            INSERT INTO queue (file_path, status, created_at, updated_at, file_size, file_mtime, terminal)
            SELECT '/tmp/qfull-' || i, CASE WHEN i = 1 THEN 'failed' ELSE 'done' END, 1, 1, 10, 1, 1 FROM n;
            """
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        return (manager, CompositeSyncRepository(dbManager: manager))
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func bump() { lock.withLock { value += 1 } }
    }

    @Test func deletingAFailedRowEndsTheFullStateAndRequestsARescan() throws {
        let (manager, repo) = try fullRepo()
        defer { manager.close() }
        let rescans = Counter()
        repo.notifications.capacity.onRoomFreed = { rescans.bump() }
        #expect(throws: DatabaseError.self) { try repo.addFile("/new/one.pdf", fileSize: 1) }
        #expect(repo.notifications.capacity.isFull)

        try repo.deleteUploads(status: .failed)

        #expect(!repo.notifications.capacity.isFull)
        #expect(rescans.count == 1)
    }

    @Test func aDeleteThatLeavesTheQueueFullKeepsTheFlagAndSkipsTheRescan() throws {
        let (manager, repo) = try fullRepo()
        defer { manager.close() }
        let rescans = Counter()
        repo.notifications.capacity.onRoomFreed = { rescans.bump() }
        #expect(throws: DatabaseError.self) { try repo.addFile("/new/one.pdf", fileSize: 1) }

        try repo.deleteUploads(status: .skipped)

        #expect(repo.notifications.capacity.isFull)
        #expect(rescans.count == 0)
    }

    @Test func retentionPruningEndsTheFullState() throws {
        let (manager, repo) = try fullRepo()
        defer { manager.close() }
        let rescans = Counter()
        repo.notifications.capacity.onRoomFreed = { rescans.bump() }
        #expect(throws: DatabaseError.self) { try repo.addFile("/new/one.pdf", fileSize: 1) }

        try repo.pruneHistory(limit: 10)

        #expect(!repo.notifications.capacity.isFull)
        #expect(rescans.count == 1)
    }
}
