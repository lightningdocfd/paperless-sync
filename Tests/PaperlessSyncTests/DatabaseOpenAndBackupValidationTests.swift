// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import SQLite3
import Testing

/// Adversarial verification of commits 7ba74d0 (future-schema refusal + backup-restore
/// validation) and 975a404 (`QueueRepository.addFile` no longer swallowing a step failure).
///
/// These tests specifically target the *consequences* the commits claim to have fixed, not just
/// that the guarded operation throws.
struct DatabaseOpenAndBackupValidationTests {

    private func makeEmptyValidDatabase(at path: String, userVersion: Int, withQueueTable: Bool = false) throws {
        var rawDB: OpaquePointer?
        #expect(sqlite3_open(path, &rawDB) == SQLITE_OK)
        defer { sqlite3_close_v2(rawDB) }
        #expect(sqlite3_exec(rawDB, "CREATE TABLE t(x INTEGER);", nil, nil, nil) == SQLITE_OK)
        if withQueueTable {
            let sql = """
            CREATE TABLE queue(id INTEGER PRIMARY KEY, file_path TEXT UNIQUE, status TEXT, next_retry_at REAL,
            created_at REAL, updated_at REAL);
            """
            #expect(sqlite3_exec(rawDB, sql, nil, nil, nil) == SQLITE_OK)
        }
        #expect(sqlite3_exec(rawDB, "PRAGMA user_version = \(userVersion);", nil, nil, nil) == SQLITE_OK)
    }

    // MARK: - (1) openLocked() future-schema refusal must actually leave the manager closed

    /// `openLocked()` calls `refuseIfSchemaVersionIsNewerThanSupported()` *before* the
    /// `do { enableWAL(); try createTables(); try runMigrations() } catch { closeHandle(); ... }`
    /// block that is supposed to guarantee `db == nil` on any failure past the version check.
    /// Because the version-check call sits outside that block, a refused future-schema open
    /// leaves `db` non-nil even though `isOpen` correctly reports false. `sync()` only guards on
    /// `db != nil`, so a caller that ignores the thrown error from `open()` (or races it) can
    /// still successfully run queries against a database this binary just refused to certify.
    @Test func refusedFutureSchemaOpenLeavesNoUsableHandle() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("future-schema-handle-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        try makeEmptyValidDatabase(at: path, userVersion: 99)

        let manager = DatabaseManager(path: path)
        #expect(throws: (any Error).self) {
            try manager.open()
        }
        #expect(!manager.isOpen)

        // The real observable contract: once open() has thrown, sync() must throw too — a
        // refused database must not remain queryable.
        let error = try #require(throws: (any Error).self) {
            try manager.sync { _ in 1 }
        }
        guard case DatabaseError.openFailed = error else {
            Issue.record("Expected sync() on a refused database to throw openFailed, got \(error)")
            return
        }
    }

    /// A genuinely corrupted database must still be distinguished from a future-schema one: the
    /// corruption-recovery path (rename aside, create a fresh empty db) must fire for corruption,
    /// while a valid but newer-schema file must be refused untouched rather than "recovered" from.
    @Test func corruptDatabaseIsRecoveredWhileFutureSchemaIsRefusedNotRecovered() throws {
        let corruptPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("corrupt-\(UUID().uuidString).db").path
        defer {
            try? FileManager.default.removeItem(atPath: corruptPath)
            let fm = FileManager.default
            if let contents = try? fm.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path) {
                for name in contents where name.hasPrefix((corruptPath as NSString).lastPathComponent + ".corrupted_") {
                    try? fm.removeItem(atPath: FileManager.default.temporaryDirectory.appendingPathComponent(name).path)
                }
            }
        }
        try Data("not a real sqlite file".utf8).write(to: URL(fileURLWithPath: corruptPath))

        let corruptManager = DatabaseManager(path: corruptPath)
        try corruptManager.open()
        #expect(corruptManager.isOpen, "A corrupted db must be recovered into a fresh, open database")
        #expect(corruptManager.wasCorruptedAndReset)
        corruptManager.close()

        let futurePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("future-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: futurePath) }
        try makeEmptyValidDatabase(at: futurePath, userVersion: 99)

        let futureManager = DatabaseManager(path: futurePath)
        #expect(throws: (any Error).self) {
            try futureManager.open()
        }
        #expect(!futureManager.isOpen)
        #expect(!futureManager.wasCorruptedAndReset, "A future-schema database must never be treated as corrupted")
    }

    // MARK: - (3) QueueRepository.addFile: step failure vs. legitimate no-op

    /// `addFile`'s upsert is deliberately skipped by its own `WHERE queue.status NOT IN
    /// ('processing', 'awaiting_confirmation')` guard while a row is in flight — that is a benign
    /// no-op (zero rows matched, not a step failure) and must keep returning `false` without
    /// throwing, exactly as `DatabaseError.executionFailed` must NOT fire for it.
    @Test func addFileNoOpUpsertForInFlightRowStillReturnsFalseWithoutThrowing() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let syncRepo = CompositeSyncRepository(dbManager: db)

        #expect(try syncRepo.addFile("/tmp/inflight.pdf", fileSize: 100))
        let claimed = try syncRepo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first
        let id = try #require(claimed).id
        #expect(try #require(claimed).status == .processing)

        // The row is now `processing`, so the upsert's WHERE guard excludes it: this must be a
        // silent no-op (`false`, no throw), not `DatabaseError.executionFailed`.
        #expect(!(try syncRepo.addFile("/tmp/inflight.pdf", fileSize: 100)))

        // Sanity: the row is unaffected by the no-op.
        try syncRepo.setStatus(id: id, status: .done)
        let history = try syncRepo.getHistory()
        #expect(history.first?.status == .done)
    }

    /// `FileEventIntake` is the production, FSEvents-driven caller of `addFile` and discards its
    /// return value (`_ = try syncRepo.addFile(...)`). A thrown step failure must be catchable
    /// per-event (this reproduces `FileEventIntake`'s do/catch call shape) rather than crashing
    /// or reaching a non-throwing context, and one failing event must not prevent the loop from
    /// continuing to the next event.
    @Test func addFileThrowsOnStepFailureAndIsCatchablePerEvent() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let syncRepo = CompositeSyncRepository(dbManager: db)

        // Force a genuine sqlite3_step failure (not a benign no-op) by flipping the connection
        // read-only at the SQLite level: any subsequent write statement fails at step time with
        // SQLITE_READONLY, exactly like SQLITE_FULL would from a full disk — the scenario the fix
        // targets — without depending on actually filling the disk.
        try db.sync { rawDB in
            #expect(sqlite3_exec(rawDB, "PRAGMA query_only = ON;", nil, nil, nil) == SQLITE_OK)
        }

        // Simulate a batch of independent events the way FileEventIntake processes them: each
        // failure must be independently catchable (mirroring `do { _ = try addFile(...) } catch`)
        // and must not prevent the loop from reaching the next event.
        var caughtErrors = 0
        let paths = ["/tmp/a.pdf", "/tmp/b.pdf", "/tmp/c.pdf"]
        for path in paths {
            do {
                _ = try syncRepo.addFile(path, fileSize: 1)
                Issue.record("Expected addFile to throw on a step failure for \(path)")
            } catch DatabaseError.executionFailed {
                caughtErrors += 1
            } catch DatabaseError.queryFailed {
                // BEGIN IMMEDIATE takes the write lock up front, so a read-only connection fails at begin.
                caughtErrors += 1
            } catch {
                Issue.record("Expected executionFailed or queryFailed, got \(error)")
            }
        }
        #expect(caughtErrors == paths.count, "Every event's step failure must be independently catchable")

        // Restore write access and confirm the repository is usable again afterward — a step
        // failure must not poison the connection or the caller for subsequent, healthy calls.
        try db.sync { rawDB in
            #expect(sqlite3_exec(rawDB, "PRAGMA query_only = OFF;", nil, nil, nil) == SQLITE_OK)
        }
        #expect(try syncRepo.addFile("/tmp/recovered.pdf", fileSize: 1))
    }

    // MARK: - (2) Backup/restore validation

    /// `validateBackupFileForRestore` must open the candidate source read-only: validation itself
    /// must never be able to mutate the user's backup file on disk, and must not leave `-wal`/
    /// `-shm` sidecars next to it.
    @Test func validateBackupFileForRestoreDoesNotLeaveSidecarsOrMutateSource() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backupPath = dir.appendingPathComponent("backup.db").path
        try makeEmptyValidDatabase(at: backupPath, userVersion: DatabaseManager.currentSchemaVersion, withQueueTable: true)

        let before = try Data(contentsOf: URL(fileURLWithPath: backupPath))
        try DatabaseManager.validateBackupFileForRestore(at: URL(fileURLWithPath: backupPath))
        let after = try Data(contentsOf: URL(fileURLWithPath: backupPath))
        #expect(before == after, "Validating a restore source must never mutate it")

        let siblings = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(siblings == ["backup.db"], "Validation must not leave -wal/-shm sidecars next to the backup file")
    }

    /// A backup produced by `DatabaseManager`'s own `VACUUM INTO` must always pass
    /// `validateBackupFileForRestore` — the new integrity_check requirement must not reject the
    /// app's own well-formed output.
    @Test func ownVacuumIntoBackupPassesValidation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let livePath = dir.appendingPathComponent("live.db").path
        let db = DatabaseManager(path: livePath)
        try db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        _ = try syncRepo.addFile("/tmp/x.pdf", fileSize: 1)

        let backupURL = dir.appendingPathComponent("out.db")
        try db.backupDatabase(to: backupURL)
        db.close()

        #expect(throws: Never.self) {
            try DatabaseManager.validateBackupFileForRestore(at: backupURL)
        }
    }

    /// A symlinked restore source must be rejected before any file-level operation touches it.
    @Test func validateBackupFileForRestoreRejectsSymlink() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let realPath = dir.appendingPathComponent("real.db").path
        try makeEmptyValidDatabase(at: realPath, userVersion: DatabaseManager.currentSchemaVersion)
        let linkPath = dir.appendingPathComponent("link.db")
        try FileManager.default.createSymbolicLink(atPath: linkPath.path, withDestinationPath: realPath)

        let error = try #require(throws: (any Error).self) {
            try DatabaseManager.validateBackupFileForRestore(at: linkPath)
        }
        guard case DatabaseError.restoreSourceIsSymlink = error else {
            Issue.record("Expected restoreSourceIsSymlink, got \(error)")
            return
        }
    }

    /// A truncated/non-SQLite file must fail validation via the new integrity check rather than
    /// silently sailing through as the pre-fix code did.
    @Test func validateBackupFileForRestoreRejectsCorruptFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let junkPath = dir.appendingPathComponent("junk.db")
        try Data("definitely not sqlite".utf8).write(to: junkPath)

        #expect(throws: (any Error).self) {
            try DatabaseManager.validateBackupFileForRestore(at: junkPath)
        }
    }
}
