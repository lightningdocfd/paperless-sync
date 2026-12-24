// SPDX-License-Identifier: GPL-3.0-only
import Combine
import Foundation
import SQLite3
import Synchronization
import Testing

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// A throwaway on-disk database with the queue, stats and cache repositories over it.
private struct RepoEnv {
    let dir: URL
    let db: DatabaseManager
    let notifications = DatabaseNotification()
    let queue: QueueRepository
    let stats: StatsRepository
    let cache: CacheRepository

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("repo-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = DatabaseManager(path: dir.appendingPathComponent("test.db").path)
        try db.open()
        queue = QueueRepository(dbManager: db, notifications: notifications)
        stats = StatsRepository(dbManager: db, notifications: notifications)
        cache = CacheRepository(dbManager: db)
    }

    func cleanUp() {
        db.close()
        try? FileManager.default.removeItem(at: dir)
    }

    /// Adds a pending row and returns its id.
    @discardableResult
    func addRow(_ name: String, size: Int64 = 10) throws -> Int64 {
        _ = try queue.addFile("/nonexistent-hardening/\(name)", fileSize: size)
        return try scalarInt("SELECT id FROM queue WHERE file_path = '/nonexistent-hardening/\(name)'") ?? -1
    }

    func exec(_ sql: String) throws {
        try db.sync { handle in
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw DatabaseError.executionFailed }
        }
    }

    func scalarInt(_ sql: String) throws -> Int64? {
        try db.sync { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    func scalarText(_ sql: String) throws -> String? {
        try db.sync { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return DatabaseManager.columnString(stmt, 0)
        }
    }

    func status(_ id: Int64) throws -> String? { try scalarText("SELECT status FROM queue WHERE id = \(id)") }

    /// Inserts `count` rows with the given status, enough VM work to cross the interrupt interval mid-read.
    func seed(count: Int, status: String, updatedAt: Double = 1) throws {
        try exec("""
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(count))
        INSERT INTO queue (file_path, status, created_at, updated_at, processed_at, file_size, file_mtime)
        SELECT '/nonexistent-hardening/seed-\(status)-' || i, '\(status)', 1, \(updatedAt), \(Date().timeIntervalSince1970), 1, 1 FROM n
        """)
    }

    /// Makes every statement step fail with SQLITE_INTERRUPT until `clearInterrupt()`.
    func interruptEveryStep() throws {
        try db.sync { handle in sqlite3_progress_handler(handle, 20, { _ in 1 }, nil) }
    }

    func clearInterrupt() throws {
        try db.sync { handle in sqlite3_progress_handler(handle, 0, nil, nil) }
    }
}

/// Counts `notifications.send()` calls.
private final class SendCounter: @unchecked Sendable {
    private let count = Mutex(0)
    private var token: AnyCancellable?
    var value: Int { count.withLock { $0 } }

    init(_ notifications: DatabaseNotification) {
        token = notifications.publisher.sink { [weak self] in self?.bump() }
    }

    private func bump() { count.withLock { $0 += 1 } }
}

@Suite(.serialized)
struct QueueStatsRepositoryHardeningTests {
    // MARK: - Partial reads must not look complete

    @Test func partialReadsThrow() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        try env.seed(count: 300, status: "done")
        try env.seed(count: 300, status: "awaiting_confirmation")
        try env.interruptEveryStep()
        #expect(throws: (any Error).self) { _ = try env.stats.getDoneFilesLookup() }
        #expect(throws: (any Error).self) { _ = try env.stats.getHistory(limit: 1000) }
        #expect(throws: (any Error).self) { _ = try env.stats.getDailyUploads(days: 7) }
        #expect(throws: (any Error).self) { _ = try env.queue.fetchAwaitingConfirmation(limit: 1000) }
    }

    @Test func partialPruneCandidateReadThrows() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        try env.seed(count: 300, status: "skipped")
        try env.interruptEveryStep()
        #expect(throws: (any Error).self) { try env.stats.pruneHistory(olderThanDays: 1) }
    }

    // MARK: - Reset helpers surface failure instead of notifying

    @Test func resetAllProcessingItemsFailureDoesNotNotify() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let id = try env.addRow("a.pdf")
        try env.exec("UPDATE queue SET status = 'processing' WHERE id = \(id)")
        let counter = SendCounter(env.notifications)
        try env.exec("PRAGMA query_only = 1")
        env.queue.resetAllProcessingItems()
        #expect(counter.value == 0)
        try env.exec("PRAGMA query_only = 0")
        #expect(try env.status(id) == "processing")
        env.queue.resetAllProcessingItems()
        #expect(try env.status(id) == "pending")
        #expect(counter.value == 1)
    }

    @Test func resetExpiredLeasesFailureDoesNotNotify() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let id = try env.addRow("a.pdf")
        try env.exec("UPDATE queue SET status = 'processing', claimed_at = 1 WHERE id = \(id)")
        let counter = SendCounter(env.notifications)
        try env.exec("PRAGMA query_only = 1")
        env.queue.resetExpiredLeases(leaseTimeout: 1)
        #expect(counter.value == 0)
    }

    // MARK: - Integer conversions never trap

    @Test func extremeIntegersDoNotTrap() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        try env.addRow("a.pdf")
        _ = try env.queue.claimNextPendingBatch(debounce: 0, maxRetries: Int.max, limit: Int.max)
        _ = try env.stats.getHistory(limit: Int.max)
        _ = try env.stats.getDailyUploads(days: Int.max)
        _ = try env.queue.fetchAwaitingConfirmation(limit: Int.max)
        try env.stats.pruneHistory(olderThanDays: Int.max)
        try env.stats.pruneHistory(limit: Int.max)
    }

    @Test func cacheStoresIdsBeyondInt32() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let big = Int(Int32.max) + 5
        try env.cache.replaceRemoteManifest(checksums: ["abc": big])
        #expect(try env.scalarInt("SELECT server_id FROM remote_manifest WHERE checksum = 'abc'") == Int64(big))
        try env.cache.upsertTagCache(tags: ["t": big])
        #expect(try env.scalarInt("SELECT server_id FROM tag_cache WHERE name = 't'") == Int64(big))
    }

    // MARK: - retryItem only revives failed or skipped rows

    @Test func retryItemLeavesDoneAndAwaitingRowsAlone() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let done = try env.addRow("done.pdf")
        try env.exec("UPDATE queue SET status = 'done', document_id = 42 WHERE id = \(done)")
        let parked = try env.addRow("parked.pdf")
        try env.exec("UPDATE queue SET status = 'awaiting_confirmation', task_id = 't1' WHERE id = \(parked)")
        let counter = SendCounter(env.notifications)
        try env.queue.retryItem(id: done)
        try env.queue.retryItem(id: parked)
        #expect(try env.status(done) == "done")
        #expect(try env.scalarInt("SELECT document_id FROM queue WHERE id = \(done)") == 42)
        #expect(try env.status(parked) == "awaiting_confirmation")
        #expect(counter.value == 0)
    }

    @Test func retryItemRevivesFailedAndSkippedRowsAndUnhides() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let failed = try env.addRow("failed.pdf")
        try env.queue.setTerminalFailure(id: failed, error: "boom")
        let skipped = try env.addRow("skipped.pdf")
        try env.queue.setSkipped(id: skipped, reason: "Cancelled")
        try env.exec("UPDATE queue SET hidden = 1 WHERE id IN (\(failed), \(skipped))")
        let counter = SendCounter(env.notifications)
        try env.queue.retryItem(id: failed)
        try env.queue.retryItem(id: skipped)
        for id in [failed, skipped] {
            #expect(try env.status(id) == "pending")
            #expect(try env.scalarInt("SELECT hidden FROM queue WHERE id = \(id)") == 0)
            #expect(try env.scalarText("SELECT skipped_reason FROM queue WHERE id = \(id)") == nil)
        }
        #expect(counter.value == 2)
    }

    // MARK: - Auth-failed rows survive Clear History and Delete

    @Test func clearHistoryKeepsAuthFailedRows() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let auth = try env.addRow("auth.pdf")
        try env.queue.setStatus(id: auth, status: .failed, error: "Auth failed (401)")
        let terminal = try env.addRow("terminal.pdf")
        try env.queue.setTerminalFailure(id: terminal, error: "boom")
        try env.stats.clearUploadHistory()
        #expect(try env.status(auth) == "failed")
        #expect(try env.status(terminal) == nil)
        let claimed = try env.queue.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 10)
        #expect(claimed.map(\.id) == [auth])
    }

    @Test func deleteFailedKeepsAuthFailedRows() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let auth = try env.addRow("auth.pdf")
        try env.queue.setStatus(id: auth, status: .failed, error: "Auth failed (401)")
        let terminal = try env.addRow("terminal.pdf")
        try env.queue.setTerminalFailure(id: terminal, error: "boom")
        try env.stats.deleteUploads(status: .failed)
        #expect(try env.status(auth) == "failed")
        #expect(try env.status(terminal) == nil)
    }

    @Test func deleteByIDKeepsAuthFailedRowVisible() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let auth = try env.addRow("auth.pdf")
        try env.queue.setStatus(id: auth, status: .failed, error: "Auth failed (401)")
        try env.stats.deleteUploads(ids: [auth])
        #expect(try env.status(auth) == "failed")
        #expect(try env.scalarInt("SELECT hidden FROM queue WHERE id = \(auth)") == 0)
    }

    @Test func terminalFailureUnhidesRow() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let id = try env.addRow("hidden.pdf")
        try env.exec("UPDATE queue SET hidden = 1 WHERE id = \(id)")
        try env.queue.setTerminalFailure(id: id, error: "boom")
        #expect(try env.stats.getHistory(limit: 10).map(\.id).contains(id))
    }

    @Test func claimedRowIsNeverHidden() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let id = try env.addRow("auth.pdf")
        try env.queue.setStatus(id: id, status: .failed, error: "Auth failed (401)")
        try env.exec("UPDATE queue SET hidden = 1 WHERE id = \(id)")
        _ = try env.queue.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 10)
        #expect(try env.scalarInt("SELECT hidden FROM queue WHERE id = \(id)") == 0)
    }

    // MARK: - Poll backoff is rejected after a re-queue

    /// Parks a row, then re-queues it the way an edit during confirmation does.
    private func requeuedAfterParking(_ env: RepoEnv) throws -> Int64 {
        let id = try env.addRow("edited.pdf")
        _ = try env.queue.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 10)
        try env.queue.setAwaitingConfirmation(id: id, taskID: "task-new")
        try env.queue.deferWithoutRetry(
            id: id, until: Date(), freshFileSize: 99, freshFileMtime: 5, clearFileIdentity: true
        )
        #expect(try env.status(id) == "pending")
        return id
    }

    @Test func stalePollBackoffIsRejectedAfterRequeue() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let id = try requeuedAfterParking(env)
        let before = try env.scalarInt("SELECT next_retry_at FROM queue WHERE id = \(id)")
        try env.queue.setConfirmationPollAfter(id: id, date: Date().addingTimeInterval(9_999))
        #expect(try env.scalarInt("SELECT next_retry_at FROM queue WHERE id = \(id)") == before)
    }

    @Test func legitimateEngineWritesStillApply() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let id = try env.addRow("ok.pdf")
        _ = try env.queue.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 10)
        try env.stats.setFileHash(id: id, hash: "h1")
        try env.queue.setAwaitingConfirmation(id: id, taskID: "t1")
        try env.queue.setConfirmationPollAfter(id: id, date: Date(timeIntervalSince1970: 5_000))
        #expect(try env.scalarText("SELECT file_hash FROM queue WHERE id = \(id)") == "h1")
        #expect(try env.scalarText("SELECT task_id FROM queue WHERE id = \(id)") == "t1")
        #expect(try env.scalarInt("SELECT next_retry_at FROM queue WHERE id = \(id)") == 5_000)
        try env.queue.setStatus(id: id, status: .done)
        try env.queue.setTaskID(id: id, taskID: nil)
        #expect(try env.scalarText("SELECT task_id FROM queue WHERE id = \(id)") == nil)
    }

    // MARK: - deferWithoutRetry refreshes presentation fields

    @Test func deferWithClearedIdentityUnhidesAndKeepsMtime() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let id = try env.addRow("hidden.pdf")
        try env.exec("UPDATE queue SET status = 'processing', hidden = 1, skipped_reason = 'x', file_mtime = 123 WHERE id = \(id)")
        try env.queue.deferWithoutRetry(id: id, until: Date(), freshFileSize: 20, freshFileMtime: nil, clearFileIdentity: true)
        #expect(try env.stats.getHistory(limit: 10).map(\.id).contains(id))
        #expect(try env.scalarText("SELECT skipped_reason FROM queue WHERE id = \(id)") == nil)
        #expect(try env.scalarInt("SELECT file_mtime FROM queue WHERE id = \(id)") == 123)
    }

    // MARK: - retryBacklog counts work still owed a retry

    @Test func retryBacklogCountsAuthFailedNotTerminal() throws {
        let env = try RepoEnv()
        defer { env.cleanUp() }
        let terminal = try env.addRow("terminal.pdf")
        try env.queue.setTerminalFailure(id: terminal, error: "boom")
        #expect(try env.stats.getStats().retryBacklog == 0)
        let auth = try env.addRow("auth.pdf")
        try env.queue.setStatus(id: auth, status: .failed, error: "Auth failed (401)")
        #expect(try env.stats.getStats().retryBacklog == 1)
        let retrying = try env.addRow("retrying.pdf")
        try env.queue.setStatus(id: retrying, status: .pending, error: "x", nextRetry: 1, incrementRetry: true)
        #expect(try env.stats.getStats().retryBacklog == 2)
    }
}
