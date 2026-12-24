// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

struct RestoreRollbackAtomicityTests {
    @Test func partialMoveBackLeavesTheRollbackSetWhole() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rollback-atomic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let livePath = dir.appendingPathComponent("paperlesssync.db").path

        let source = DatabaseManager(path: dir.appendingPathComponent("src.db").path)
        try source.open()
        let backup = dir.appendingPathComponent("backup.db")
        try source.backupDatabase(to: backup)
        source.close()

        let manager = DatabaseManager(path: livePath)
        try manager.open()
        manager.quickCheckOverride = { .unavailable(5) }
        var createdWal = false
        manager.fileMoveOverride = { from, to in
            let fm = FileManager.default
            // A -wal sidecar must exist when the set moves aside; fail moving it back.
            if !createdWal, from == livePath {
                createdWal = true
                try fm.moveItem(atPath: from, toPath: to)
                fm.createFile(atPath: livePath + "-wal", contents: Data("w".utf8))
                return
            }
            if from.hasSuffix("-wal"), from.contains("restore-rollback") { throw CocoaError(.fileWriteNoPermission) }
            try fm.moveItem(atPath: from, toPath: to)
        }

        let error = try #require(throws: DatabaseRestoreRollbackIncompleteError.self) {
            try manager.restoreDatabase(from: backup)
        }
        manager.fileMoveOverride = nil
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: error.rollbackPath))
        #expect(fm.fileExists(atPath: error.rollbackPath + "-wal"))
        #expect(!fm.fileExists(atPath: livePath))
        #expect(!fm.fileExists(atPath: livePath + "-wal"))
        #expect(!manager.isOpen)
    }
}
