// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import Testing

@testable import PaperlessSyncCore

/// A transient failure of the startup integrity check must never be mistaken for corruption.
struct DatabaseOpenSafetyTests {
    private func tempPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("open-safety-\(UUID().uuidString).db").path
    }

    private func corruptedSiblings(of path: String) -> [String] {
        let dir = (path as NSString).deletingLastPathComponent
        let base = (path as NSString).lastPathComponent
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.filter { $0.hasPrefix(base + ".corrupted_") }
    }

    private func cleanup(_ path: String) {
        let dir = (path as NSString).deletingLastPathComponent
        for name in corruptedSiblings(of: path) {
            try? FileManager.default.removeItem(atPath: dir + "/" + name)
        }
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
    }

    @Test func lockedDatabaseIsNotRenamedAsCorrupt() throws {
        let path = tempPath()
        defer { cleanup(path) }
        let seed = DatabaseManager(path: path)
        try seed.open()
        try seed.execute(sql: "PRAGMA journal_mode=DELETE;", operation: "rollback journal")
        try seed.execute(
            sql: "INSERT INTO queue (file_path, status, retries, created_at, updated_at, file_size) VALUES ('/a', 'done', 0, 1, 1, 1);",
            operation: "seed")
        seed.close()

        var locker: OpaquePointer?
        #expect(sqlite3_open(path, &locker) == SQLITE_OK)
        defer { sqlite3_close(locker) }
        #expect(sqlite3_exec(locker, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK)

        let manager = DatabaseManager(path: path, busyTimeoutMs: 50)
        #expect(throws: (any Error).self) { try manager.open() }
        #expect(!manager.isOpen)
        #expect(!manager.wasCorruptedAndReset)
        #expect(corruptedSiblings(of: path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: path))

        sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil)
        let retry = DatabaseManager(path: path)
        try retry.open()
        #expect(!retry.wasCorruptedAndReset)
        let count = try retry.sync { handle -> Int32 in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM queue;", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            sqlite3_step(stmt)
            return sqlite3_column_int(stmt, 0)
        }
        #expect(count == 1)
        retry.close()
    }

    private func seededLockedDatabase(_ path: String) throws -> OpaquePointer? {
        let seed = DatabaseManager(path: path)
        try seed.open()
        try seed.execute(sql: "PRAGMA journal_mode=DELETE;", operation: "rollback journal")
        seed.close()
        var locker: OpaquePointer?
        #expect(sqlite3_open(path, &locker) == SQLITE_OK)
        #expect(sqlite3_exec(locker, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK)
        return locker
    }

    @Test func lockReleasedWithinRetryWindowOpensWithoutRename() throws {
        let path = tempPath()
        defer { cleanup(path) }
        let locker = try seededLockedDatabase(path)
        nonisolated(unsafe) let handle = locker
        // Released early in a ~1.6 s retry window (250 ms timeout per attempt) so a loaded machine still fits.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            sqlite3_close(handle)
        }

        let manager = DatabaseManager(path: path, busyTimeoutMs: 250)
        try manager.open()
        #expect(manager.isOpen)
        #expect(!manager.wasCorruptedAndReset)
        #expect(corruptedSiblings(of: path).isEmpty)
        manager.close()
    }

    @Test func lockHeldThroughoutRetriesThenThrowsWithoutRename() throws {
        let path = tempPath()
        defer { cleanup(path) }
        let locker = try seededLockedDatabase(path)
        defer { sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil); sqlite3_close(locker) }

        let manager = DatabaseManager(path: path, busyTimeoutMs: 50)
        let started = Date()
        #expect(throws: (any Error).self) { try manager.open() }
        #expect(Date().timeIntervalSince(started) < 4)
        #expect(!manager.isOpen)
        #expect(corruptedSiblings(of: path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func nonBusyUnavailableFailureDoesNotRetry() throws {
        let path = tempPath()
        defer { cleanup(path) }
        let manager = DatabaseManager(path: path)
        let calls = LockedCounter()
        manager.quickCheckOverride = {
            calls.increment()
            return .unavailable(SQLITE_IOERR)
        }
        #expect(throws: (any Error).self) { try manager.open() }
        #expect(calls.value == 1)
        #expect(corruptedSiblings(of: path).isEmpty)
    }

    @Test func busyUnavailableFailureRetriesAllAttempts() throws {
        let path = tempPath()
        defer { cleanup(path) }
        let manager = DatabaseManager(path: path)
        let calls = LockedCounter()
        manager.quickCheckOverride = {
            calls.increment()
            return .unavailable(SQLITE_BUSY)
        }
        #expect(throws: (any Error).self) { try manager.open() }
        #expect(calls.value == DatabaseManager.quickCheckRetryDelays.count + 1)
    }

    @Test func heldLockWithDefaultBusyTimeoutFailsFast() throws {
        let path = tempPath()
        defer { cleanup(path) }
        let locker = try seededLockedDatabase(path)
        defer { sqlite3_exec(locker, "ROLLBACK;", nil, nil, nil); sqlite3_close(locker) }

        let manager = DatabaseManager(path: path)
        let started = Date()
        #expect(throws: (any Error).self) { try manager.open() }
        #expect(Date().timeIntervalSince(started) < 3 * min(IsolatedRuntime.perfBudgetMultiplier, 3))
        #expect(corruptedSiblings(of: path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func lockReleasedMidWindowWithDefaultBusyTimeoutOpens() throws {
        let path = tempPath()
        defer { cleanup(path) }
        let locker = try seededLockedDatabase(path)
        nonisolated(unsafe) let handle = locker
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            sqlite3_close(handle)
        }
        let manager = DatabaseManager(path: path)
        try manager.open()
        #expect(manager.isOpen)
        #expect(!manager.wasCorruptedAndReset)
        manager.close()
    }

    @Test func garbageFileIsStillResetAsCorrupt() throws {
        let path = tempPath()
        defer { cleanup(path) }
        try Data("not a real sqlite file, definitely long enough to be a header".utf8)
            .write(to: URL(fileURLWithPath: path))
        let manager = DatabaseManager(path: path)
        try manager.open()
        #expect(manager.wasCorruptedAndReset)
        #expect(corruptedSiblings(of: path).count == 1)
        manager.close()
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
