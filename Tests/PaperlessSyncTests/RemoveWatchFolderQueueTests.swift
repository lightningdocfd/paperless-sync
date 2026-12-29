// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

@MainActor
final class RemoveWatchFolderQueueTests: XCTestCase {
    private let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("remove-watch-\(UUID().uuidString).db")
    private var repo: CompositeSyncRepository!

    override func setUp() async throws {
        let db = DatabaseManager(path: dbURL.path)
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDown() async throws {
        repo = nil
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: dbURL.path + suffix) }
    }

    private func makeSettings(watching paths: [String]) throws -> SyncSettings {
        let suite = "remove-watch-folder-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let permissionManager = PermissionManager()
        permissionManager.accessibleFolders = paths.map { URL(fileURLWithPath: $0) }
        return SyncSettings(permissionManager: permissionManager, defaults: defaults)
    }

    private func add(_ path: String) throws {
        _ = try repo.addFile(path, fileSize: 1, initialStatus: .pending, skippedReason: nil)
    }

    private func row(_ path: String) throws -> QueueItem {
        try XCTUnwrap(repo.getHistoryIncludingHidden(limit: 100).first { $0.filePath == path })
    }

    private func remainingPaths() throws -> Set<String> {
        Set(try repo.getHistoryIncludingHidden(limit: 100).map(\.filePath))
    }

    func testRemovingAFolderDropsOnlyItsNeverSentFiles() throws {
        let root = "/nonexistent-ps/docs"
        let settings = try makeSettings(watching: [root, root + "/kept"])
        for name in ["pending", "failed", "sent", "task", "excluded"] { try add("\(root)/\(name).pdf") }
        try add(root + "/kept/a.pdf")
        try add("/nonexistent-ps/docs-other/a.pdf")

        try repo.setTerminalFailure(id: row(root + "/failed.pdf").id, error: "rejected")
        try repo.markUploadAttempted(id: row(root + "/sent.pdf").id, device: nil, inode: nil)
        try repo.setTaskID(id: row(root + "/task.pdf").id, taskID: "task-1")
        let excluded = try row(root + "/excluded.pdf").id
        try repo.setSkipped(id: excluded, reason: "Empty file")
        XCTAssertEqual(try repo.excludeFromUploads(ids: [excluded]), 1)
        // An engine write already under way can leave a flagged row pending.
        try repo.setStatus(id: excluded, status: .pending, error: nil, nextRetry: nil, incrementRetry: false)

        settings.removeWatchPath(root, queue: repo)

        XCTAssertEqual(try remainingPaths(), [
            root + "/sent.pdf", root + "/task.pdf", root + "/excluded.pdf",
            root + "/kept/a.pdf", "/nonexistent-ps/docs-other/a.pdf"
        ])
    }

    func testLateCleanupLeavesAFolderThatIsWatchedAgain() throws {
        let root = "/nonexistent-ps/again"
        let settings = try makeSettings(watching: [root])
        try add(root + "/a.pdf")

        settings.cancelQueuedUploads(under: root, queue: repo)

        XCTAssertEqual(try remainingPaths(), [root + "/a.pdf"])
    }
}
