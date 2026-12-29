// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// The removed watch folders, whose queued files that were never sent must not upload.
struct RemovedFolders: Sendable {
    /// Every spelling of each removed folder.
    var roots: [String] = []
    /// Folders still watched or only unavailable; files beneath them stay queued.
    var keeping: [String] = []

    func covers(_ path: String) -> Bool {
        func isUnder(_ root: String) -> Bool { path.hasPrefix(root.hasSuffix("/") ? root : root + "/") }
        return roots.contains(where: isUnder) && !keeping.contains(where: isUnder)
    }

    /// Deletes the queued rows of the removed folders; files on disk are not touched.
    func dropQueuedUploads(from queue: any SyncRepositoryProtocol) {
        do {
            for root in roots { try queue.deleteNeverSent(underDirectory: root, keeping: keeping) }
        } catch {
            Logger.error("Could not cancel a removed folder's queued files: \(error)", log: .database)
        }
    }
}
