// SPDX-License-Identifier: GPL-3.0-only
//
//  DatabaseManager+Backup.swift
//  Backup, restore, and the low-level statement/transaction helpers those paths share.
//
//  Split out of DatabaseManager.swift to keep the class body readable.

import Foundation
import SQLite3

/// A restore failed and the previous database could not be moved back; it remains at `rollbackPath`.
struct DatabaseRestoreRollbackIncompleteError: LocalizedError {
    let rollbackPath: String

    var errorDescription: String? {
        "Restore failed and the previous database could not be put back. It was left at \(rollbackPath); "
            + "the restored copy may still be at the live path."
    }
}

extension DatabaseManager {
    public func backupDatabase(to url: URL) throws {
        try queue.sync {
            guard db != nil else { throw DatabaseError.openFailed }
            try rejectLiveDatabaseDestination(url)

            // VACUUM INTO refuses an existing file, so it writes a sibling temp that then replaces the destination.
            let fm = FileManager.default
            let tempURL = url.deletingLastPathComponent()
                .appendingPathComponent(".\(url.lastPathComponent).backup-\(UUID().uuidString)")
            do {
                try Self.vacuumInto(db, path: tempURL.path)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
                if fm.fileExists(atPath: url.path) {
                    _ = try fm.replaceItemAt(url, withItemAt: tempURL, options: .usingNewMetadataOnly)
                } else {
                    try fm.moveItem(at: tempURL, to: url)
                }
            } catch {
                try? fm.removeItem(at: tempURL)
                throw error
            }
        }
    }

    /// Replacing the open database or its -wal/-shm files would lose writes, so those destinations are refused.
    private func rejectLiveDatabaseDestination(_ url: URL) throws {
        func resolved(_ path: String) -> String {
            let fileURL = URL(fileURLWithPath: path)
            return fileURL.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(fileURL.lastPathComponent).path
        }
        let destination = resolved(url.path)
        let live = ["", "-wal", "-shm"].map { resolved(dbPath + $0) }
        let sameName = live.contains(destination)
        let sameFile = Self.isSameFileAsAny(url.path, of: ["", "-wal", "-shm"].map { dbPath + $0 })
        guard !sameName, !sameFile else {
            throw DatabaseError.queryFailed("backup destination is the live database or one of its sidecar files")
        }
    }

    /// True when `path` exists and shares device and inode with any of `others` (hard links, case variants).
    static func isSameFileAsAny(_ path: String, of others: [String]) -> Bool {
        var target = stat()
        guard stat(path, &target) == 0 else { return false }
        return others.contains { other in
            var info = stat()
            return stat(other, &info) == 0 && info.st_dev == target.st_dev && info.st_ino == target.st_ino
        }
    }

    private static func vacuumInto(_ db: OpaquePointer?, path: String) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "VACUUM INTO ?", -1, &stmt, nil) == SQLITE_OK else {
            Logger.error("Backup failed: could not prepare VACUUM INTO", log: .database)
            throw DatabaseError.prepareFailed
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT_PTR) == SQLITE_OK else {
            throw DatabaseError.bindFailed
        }

        let step = sqlite3_step(stmt)
        guard step == SQLITE_DONE else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            Logger.error("Backup failed: VACUUM INTO returned \(step) — \(message)", log: .database)
            throw DatabaseError.stepFailed(step)
        }
    }

    public func restoreDatabase(from sourceUrl: URL) throws {
        try Self.validateBackupFileForRestore(at: sourceUrl)
        // A restore from the live database itself would replace it with a copy of itself via the swap below.
        let liveFile = URL(fileURLWithPath: dbPath).standardizedFileURL.resolvingSymlinksInPath().path
        let sourceFile = sourceUrl.standardizedFileURL.resolvingSymlinksInPath().path
        guard sourceFile != liveFile else { throw DatabaseError.restoreSourceIsLiveDatabase }

        let fm = FileManager.default
        let token = UUID().uuidString
        let stagedPath = dbPath + ".restore-staged-" + token
        let rollbackPath = dbPath + ".restore-rollback-" + token
        let sidecars = ["-wal", "-shm"]

        // The source is copied once into the live directory; every later check reads this private
        // copy, so the source changing after validation cannot slip through. Nothing live is touched yet.
        try stageCopy(of: sourceUrl, atPath: stagedPath)
        defer { try? fm.removeItem(atPath: stagedPath) }

        // Close, swap and reopen run as one queue.sync so a concurrent `dbManager.sync {}` cannot see the closed handle.
        try queue.sync {
            try Self.validateBackupFileForRestore(at: URL(fileURLWithPath: stagedPath))

            let wasResetBefore = status.withLock { $0.wasCorruptedAndReset }
            closeHandle()
            status.withLock { $0.isOpen = false }

            // The live file and its sidecars move aside as a rollback set; stale -wal frames must
            // not be replayed into the restored file, so the set is only ever moved back whole.
            var movedAside: [String] = []
            var stagedInstalled = false
            let move: (String, String) throws -> Void = { from, to in
                if let override = self.fileMoveOverride { try override(from, to) } else { try fm.moveItem(atPath: from, toPath: to) }
            }
            // Only paths the staged file replaced are removed; a live file that never moved aside is left alone.
            func rollBack() throws {
                closeHandle()
                status.withLock { $0.isOpen = false }
                if stagedInstalled {
                    for suffix in [""] + sidecars { try? fm.removeItem(atPath: dbPath + suffix) }
                }
                try moveBack(movedAside, rollbackPath: rollbackPath, using: move)
                status.withLock { $0.wasCorruptedAndReset = wasResetBefore }
                do {
                    try openLocked()
                } catch {
                    Logger.error("Rollback could not reopen the previous database: \(error.localizedDescription)", log: .database)
                    throw DatabaseError.queryFailed(
                        "restore failed and the previous database could not be reopened: \(error.localizedDescription)"
                    )
                }
            }

            do {
                for suffix in [""] + sidecars where fm.fileExists(atPath: dbPath + suffix) {
                    try move(dbPath + suffix, rollbackPath + suffix)
                    movedAside.append(suffix)
                }
                try move(stagedPath, dbPath)
                stagedInstalled = true
                restrictPermissions(atPath: dbPath)
                status.withLock { $0.wasCorruptedAndReset = false }
                try openLocked()
                // openLocked renames an unreadable file aside and starts an empty one; that is a failed restore.
                if status.withLock({ $0.wasCorruptedAndReset }) {
                    throw DatabaseError.restoreSourceInvalid("restored file failed the open-time integrity check")
                }
            } catch {
                Logger.error("Restore failed; rolling back to the previous database: \(error.localizedDescription)", log: .database)
                try rollBack()
                throw error
            }

            keepReplacedDatabase(rollbackPath: rollbackPath, suffixes: movedAside)
        }
    }

    /// Moves the rollback set back over the live paths all-or-nothing; a failure re-parks what already moved and throws.
    private func moveBack(_ suffixes: [String], rollbackPath: String, using move: (String, String) throws -> Void) throws {
        var movedBack: [String] = []
        for suffix in suffixes {
            do {
                try move(rollbackPath + suffix, dbPath + suffix)
                movedBack.append(suffix)
            } catch {
                // Opening now would create an empty database beside the real one; keep the set whole instead.
                Logger.error("Rollback could not move a file back: \(error.localizedDescription)", log: .database)
                for done in movedBack.reversed() {
                    do { try move(dbPath + done, rollbackPath + done) } catch {
                        Logger.error("Rollback could not re-park a file: \(error.localizedDescription)", log: .database)
                    }
                }
                throw DatabaseRestoreRollbackIncompleteError(rollbackPath: rollbackPath)
            }
        }
    }

    /// Writes a consistent snapshot of the source (including rows only present in an adjacent -wal) to `stagedPath`.
    private func stageCopy(of sourceUrl: URL, atPath stagedPath: String) throws {
        do {
            let (handle, _) = try Self.openForValidation(sourceUrl)
            defer { sqlite3_close_v2(handle) }
            try Self.vacuumInto(handle, path: stagedPath)
        } catch {
            try? FileManager.default.removeItem(atPath: stagedPath)
            throw error
        }
    }

    /// Renames the replaced database set to `<db>.pre-restore-<ms>` and prunes all but the newest few.
    private func keepReplacedDatabase(rollbackPath: String, suffixes: [String]) {
        let fm = FileManager.default
        var stamp = Int(Date().timeIntervalSince1970 * 1000)
        while fm.fileExists(atPath: "\(dbPath).pre-restore-\(stamp)") { stamp += 1 }
        for suffix in suffixes {
            do {
                try fm.moveItem(atPath: rollbackPath + suffix, toPath: "\(dbPath).pre-restore-\(stamp)\(suffix)")
            } catch {
                Logger.error("Could not keep the replaced database: \(error.localizedDescription)", log: .database)
                try? fm.removeItem(atPath: rollbackPath + suffix)
            }
        }
        let dir = URL(fileURLWithPath: dbPath).deletingLastPathComponent().path
        let prefix = URL(fileURLWithPath: dbPath).lastPathComponent + ".pre-restore-"
        let names = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        let stamps = Set(names.filter { $0.hasPrefix(prefix) }.compactMap { name -> Int? in
            Int(name.dropFirst(prefix.count).prefix { $0.isNumber })
        })
        for old in stamps.sorted().dropLast(Self.preRestoreCopiesToKeep) {
            for suffix in [""] + ["-wal", "-shm"] {
                try? fm.removeItem(atPath: "\(dbPath).pre-restore-\(old)\(suffix)")
            }
        }
    }

    /// Opens `sourceUrl` read-only and reads its schema version. A WAL-mode copy without its -wal/-shm
    /// cannot be opened read-only normally, so the second attempt opens it immutable.
    private static func openForValidation(_ sourceUrl: URL) throws -> (OpaquePointer?, Int) {
        let immutableURI = sourceUrl.standardizedFileURL.absoluteString + "?immutable=1"
        let attempts: [(target: String, flags: Int32)] = [
            (sourceUrl.path, SQLITE_OPEN_READONLY),
            (immutableURI, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
        ]
        var opened = false
        for attempt in attempts {
            var handle: OpaquePointer?
            guard sqlite3_open_v2(attempt.target, &handle, attempt.flags, nil) == SQLITE_OK else {
                sqlite3_close_v2(handle)
                continue
            }
            opened = true
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if sqlite3_prepare_v2(handle, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK,
               sqlite3_step(stmt) == SQLITE_ROW {
                return (handle, Int(sqlite3_column_int(stmt, 0)))
            }
            sqlite3_close_v2(handle)
        }
        throw DatabaseError.restoreSourceInvalid(opened ? "could not read schema version" : "could not open as a database")
    }

    /// Validates a restore source before `restoreDatabase` swaps it in. Every failure throws: an
    /// empty file, random bytes, a foreign SQLite database without the queue table, a future
    /// schema, or a failed integrity check must never reach the live database path.
    static func validateBackupFileForRestore(at sourceUrl: URL) throws {
        // A symlink source must be rejected outright: copying one copies the link, not the bytes,
        // leaving the live database path a symlink to a location this validation never inspected.
        let attributes = try? FileManager.default.attributesOfItem(atPath: sourceUrl.path)
        if (attributes?[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw DatabaseError.restoreSourceIsSymlink
        }
        // SQLite treats a zero-byte file as a valid empty database, which would wipe the queue.
        if let size = (attributes?[.size] as? NSNumber)?.int64Value, size == 0 {
            throw DatabaseError.restoreSourceInvalid("file is empty")
        }

        let (validationDB, version) = try openForValidation(sourceUrl)
        defer { sqlite3_close_v2(validationDB) }
        if version > currentSchemaVersion {
            throw DatabaseError.migrationFailed(version, "Future schema")
        }

        // `user_version` succeeds on non-SQLite bytes (the header is read lazily); integrity_check walks every page.
        var integrityStmt: OpaquePointer?
        guard sqlite3_prepare_v2(validationDB, "PRAGMA integrity_check;", -1, &integrityStmt, nil) == SQLITE_OK,
              sqlite3_step(integrityStmt) == SQLITE_ROW,
              let resultText = sqlite3_column_text(integrityStmt, 0),
              String(cString: resultText) == "ok"
        else {
            sqlite3_finalize(integrityStmt)
            throw DatabaseError.restoreSourceInvalid("failed integrity check")
        }
        sqlite3_finalize(integrityStmt)

        // Columns every schema version has (createTables indexes next_retry_at before migrations run); later ones are added by migration when the backup is opened.
        let columns = try queueColumns(in: validationDB)
        let missing = ["file_path", "status", "next_retry_at", "created_at", "updated_at"].filter { !columns.contains($0) }
        guard !columns.isEmpty else {
            throw DatabaseError.restoreSourceInvalid("not a Paperless Sync database (no queue table)")
        }
        guard missing.isEmpty else {
            throw DatabaseError.restoreSourceInvalid("queue table is missing columns: \(missing.joined(separator: ", "))")
        }
    }

    /// Column names of the `queue` table, empty when the table does not exist.
    private static func queueColumns(in handle: OpaquePointer?) throws -> Set<String> {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(queue);", -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            throw DatabaseError.restoreSourceInvalid("could not inspect the queue table")
        }
        defer { sqlite3_finalize(stmt) }
        var names = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let text = sqlite3_column_text(stmt, 1) { names.insert(String(cString: text)) }
        }
        return names
    }

    func execute(sql: String, operation: String) throws {
        guard db != nil else { throw DatabaseError.openFailed }
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        guard result == SQLITE_OK else {
            throw DatabaseError.queryFailed("\(operation): \(lastErrorMessage())")
        }
    }

    public func withTransaction<T>(name: String, _ body: () throws -> T) throws -> T {
        try execute(sql: "BEGIN IMMEDIATE;", operation: "begin transaction for \(name)")
        do {
            let result = try body()
            try execute(sql: "COMMIT;", operation: "commit transaction for \(name)")
            return result
        } catch {
            do {
                try execute(sql: "ROLLBACK;", operation: "rollback transaction for \(name)")
            } catch {
                Logger.error("Failed to rollback SQLite transaction for \(name): \(error.localizedDescription)", log: .database)
            }
            throw error
        }
    }

    func lastErrorMessage() -> String {
        guard let db, let message = sqlite3_errmsg(db) else {
            return "Unknown SQLite error"
        }
        return String(cString: message)
    }
}
