// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared
import Synchronization

/// Counts changes to the removed folders; readable from the database queue, which cannot wait for the main actor.
final class RemovedFoldersRevision: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func advance() { count.withLock { $0 += 1 } }
}

/// The removed watch folders, whose queued files that were never sent must not upload.
struct RemovedFolders: Sendable, Equatable {
    /// Every spelling of each removed folder.
    var roots: [String] = []
    /// Folders still watched or only unavailable, as saved; files beneath them stay queued.
    var keeping: [String] = []
    private var revision: RemovedFoldersRevision?
    private var takenAt = 0

    init(roots: [String] = [], keeping: [String] = [], revision: RemovedFoldersRevision? = nil) {
        (self.roots, self.keeping, self.revision) = (roots, keeping, revision)
        takenAt = revision?.value ?? 0
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.roots == rhs.roots && lhs.keeping == rhs.keeping && lhs.takenAt == rhs.takenAt
    }

    /// Whether folders were added or removed since this snapshot was taken.
    private var isStale: Bool { revision.map { $0.value != takenAt } ?? false }

    /// A snapshot with the kept folders resolved, taken again if the folders change while resolving.
    static func current(_ snapshot: @Sendable () async -> RemovedFolders) async -> RemovedFolders {
        var taken = await snapshot()
        while !taken.roots.isEmpty {
            let resolved = await taken.resolvingKeptFolders()
            let latest = await snapshot()
            if latest == taken { return resolved }
            taken = latest
        }
        return taken
    }

    /// Adds each kept folder's resolved spelling off the caller's actor, since a dead mount can block it.
    /// Call before `covers` or `dropQueuedUploads`.
    func resolvingKeptFolders(
        with resolve: @escaping @Sendable (String) -> String = { WatchRootEnrollment.canonical($0) }
    ) async -> RemovedFolders {
        let folders = self
        return await Task.detached {
            var resolved = folders
            resolved.keeping += folders.keeping.map(resolve)
            return resolved
        }.value
    }

    func covers(_ path: String) -> Bool { matcher()(path) }

    /// `covers` with the folders prepared once. Compares decomposed bytes, since a name's saved and on-disk
    /// normalization can differ.
    private func matcher() -> (String) -> Bool {
        func bytes(_ path: String) -> [UInt8] { Array(path.decomposedStringWithCanonicalMapping.utf8) }
        func prefix(_ folder: String) -> [UInt8] { bytes(folder.hasSuffix("/") ? folder : folder + "/") }
        let (removed, kept) = (roots.map(prefix), keeping.map(prefix))
        return { path in
            let path = bytes(path)
            return removed.contains { path.starts(with: $0) } && !kept.contains { path.starts(with: $0) }
        }
    }

    /// Deletes the queued rows of the removed folders, off the caller's actor; files on disk are not touched.
    /// Returns false if the folders changed since this snapshot, which then deletes nothing.
    @discardableResult
    func dropQueuedUploads(from queue: any SyncRepositoryProtocol) async -> Bool {
        guard !roots.isEmpty else { return true }
        let folders = self
        return await Task.detached {
            let matches = folders.matcher()
            var (checked, stale) = (false, false)
            do {
                try queue.deleteNeverSent { path in
                    // Asked inside the delete's transaction: a folder added back later queues its files after it.
                    if !checked { (checked, stale) = (true, folders.isStale) }
                    return !stale && matches(path)
                }
            } catch {
                Logger.error("Could not cancel a removed folder's queued files: \(error)", log: .database)
            }
            return !stale
        }.value
    }
}
