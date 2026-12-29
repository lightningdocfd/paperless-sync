// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// The removed watch folders, whose queued files that were never sent must not upload.
struct RemovedFolders: Sendable, Equatable {
    /// Every spelling of each removed folder.
    var roots: [String] = []
    /// Folders still watched or only unavailable, as saved; files beneath them stay queued.
    var keeping: [String] = []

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
        let (roots, saved) = (roots, keeping)
        return await Task.detached {
            RemovedFolders(roots: roots, keeping: saved + saved.map(resolve))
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

    /// Deletes the queued rows of the removed folders; files on disk are not touched.
    func dropQueuedUploads(from queue: any SyncRepositoryProtocol) {
        guard !roots.isEmpty else { return }
        do {
            try queue.deleteNeverSent(where: matcher())
        } catch {
            Logger.error("Could not cancel a removed folder's queued files: \(error)", log: .database)
        }
    }
}
