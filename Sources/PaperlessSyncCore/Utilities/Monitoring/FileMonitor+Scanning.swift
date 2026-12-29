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
        watchPaths: [String]? = nil, rules: ExclusionRules? = nil
    ) async {
        // Refresh permissions
        self.permissionManager.restoreBookmarks()

        let paths = Self.canonicalRoots(watchPaths ?? syncSettings.watchPaths)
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
                    await scanner.scanDirectory(
                        path: url,
                        exclusions: exclusions,
                        initialStatus: initialStatus,
                        threshold: threshold,
                        repository: repo,
                        bypassDebounce: bypassDebounce,
                        enableLocalHashDedup: hashDedup
                    )
                }
            }
        }

        Logger.info("Force scan completed", log: .fileMonitor)
    }
}
