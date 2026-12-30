// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import OSLog
import PaperlessSyncShared

extension FileMonitor {
    /// Whether scans may skip files whose hash matches a local `done` row.
    var effectiveHashDedup: Bool {
        DefaultSyncRuntimeConfigProvider.effectiveHashDedup(
            skipDuplicates: syncSettings.skipDuplicates, enableHashDedup: syncSettings.enableHashDedup
        )
    }

    /// Manually scans all watch paths for files.
    /// `watchPaths`/`rules` default to the live settings; stream-triggered resyncs pass the captured ones.
    func forceScan(
        initialStatus: QueueStatus = .pending, threshold: Date? = nil, bypassDebounce: Bool = true,
        watchPaths: [String]? = nil, rules: ExclusionRules? = nil, boundedByRestore: Bool = false
    ) async {
        // Refresh permissions
        self.permissionManager.restoreBookmarks()

        // A resync's captured paths can still list a removed folder; scanning it would refill a full queue forever.
        let removed = await syncSettings.resolvedRemovedFolders()
        let paths = Self.canonicalRoots(watchPaths ?? syncSettings.watchPaths).filter { !removed.covers($0 + "/") }
        let exclusions = ExclusionEvaluator(rules: rules ?? syncSettings.exclusionRules, watchRoots: paths)

        Logger.info("Force scan started for \(paths.count) paths", log: .fileMonitor)

        let scanner = fileScanner
        let repo = syncRepo
        let hashDedup = effectiveHashDedup

        await withTaskGroup(of: Void.self) { group in
            for path in paths {
                group.addTask {
                    guard FileManager.default.isReadableFile(atPath: path) else { return }
                    let url = URL(fileURLWithPath: path)
                    // As at startup, a restore does not lower an automatic scan past a folder's enrollment.
                    let cutoff = boundedByRestore ? WatchRootEnrollment.bounded(threshold, root: path) : threshold
                    await scanner.scanDirectory(
                        path: url,
                        exclusions: exclusions,
                        initialStatus: initialStatus,
                        threshold: cutoff,
                        repository: repo,
                        bypassDebounce: bypassDebounce,
                        enableLocalHashDedup: hashDedup
                    )
                }
            }
        }

        // A folder removed during the scan was still queued by it.
        await syncSettings.dropRemovedUploads(from: repo)

        Logger.info("Force scan completed", log: .fileMonitor)
    }

    /// Scans a newly added folder's existing files; the handle outlives the settings window, so removal can stop it.
    @discardableResult
    func uploadExistingFiles(in path: String) -> Task<Void, Never> {
        uploadScans[path]?.cancel()
        let scan = Task { await forceScan(threshold: nil, watchPaths: [path]) }
        uploadScans[path] = scan
        return scan
    }

    /// Stops the folder's upload scan, stops watching it and drops its queued files that were never sent.
    @discardableResult
    func removeWatchFolder(_ path: String) -> Task<Void, Never> {
        uploadScans.removeValue(forKey: path)?.cancel()
        return syncSettings.removeWatchPath(path, queue: syncRepo)
    }
}
