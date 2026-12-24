// SPDX-License-Identifier: GPL-3.0-only
import CoreServices
import Foundation
import PaperlessSyncShared

extension FileMonitor {
    /// True for a directory event that may have brought files into a watch root.
    nonisolated static func directoryEventNeedsScan(isDirectory: Bool, flags: FSEventStreamEventFlags) -> Bool {
        let relevant = UInt32(kFSEventStreamEventFlagItemCreated) | UInt32(kFSEventStreamEventFlagItemRenamed)
        return isDirectory && (flags & relevant) != 0
    }

    /// True for a metadata-only change (inode or extended attributes) on a path remembered as an undownloaded
    /// cloud placeholder, which a provider may have just downloaded in place.
    nonisolated static func isPlaceholderMetadataChange(
        flags: FSEventStreamEventFlags, path: String, deferred: DeferredPlaceholders = .shared
    ) -> Bool {
        let metadata = UInt32(kFSEventStreamEventFlagItemInodeMetaMod) | UInt32(kFSEventStreamEventFlagItemXattrMod)
        return (flags & metadata) != 0 && deferred.contains(path)
    }

    /// True for a file event that only reports a rename and whose path no longer exists.
    nonisolated static func renamedAwayFile(isFile: Bool, flags: FSEventStreamEventFlags, exists: Bool) -> Bool {
        let renamed = (flags & UInt32(kFSEventStreamEventFlagItemRenamed)) != 0
        let arrived = UInt32(kFSEventStreamEventFlagItemCreated) | UInt32(kFSEventStreamEventFlagItemModified)
        return isFile && renamed && !exists && (flags & arrived) == 0
    }

    /// True for a directory event reporting a rename or removal whose path no longer exists.
    nonisolated static func directoryGone(isDirectory: Bool, flags: FSEventStreamEventFlags, exists: Bool) -> Bool {
        let departed = UInt32(kFSEventStreamEventFlagItemRenamed) | UInt32(kFSEventStreamEventFlagItemRemoved)
        let arrived = UInt32(kFSEventStreamEventFlagItemCreated) | UInt32(kFSEventStreamEventFlagItemModified)
        return isDirectory && (flags & departed) != 0 && !exists && (flags & arrived) == 0
    }

    /// Builds the handler that drops not-yet-started queue rows for a removed file or directory.
    nonisolated static func staleRowRemover(
        _ repo: any SyncRepositoryProtocol, directory: Bool
    ) -> @Sendable (String) -> Void {
        { path in
            staleRowQueue.async {
                removeStaleRows(repo, path: path, directory: directory)
            }
        }
    }

    /// Serial queue for queue-row removals, so a busy database never stalls the FSEvents callback.
    private nonisolated static let staleRowQueue = DispatchQueue(label: "com.paperlesssync.stale-rows", qos: .utility)

    private nonisolated static func removeStaleRows(_ repo: any SyncRepositoryProtocol, path: String, directory: Bool) {
        do {
            if directory {
                try repo.deletePendingOrFailed(underDirectory: path)
            } else {
                try repo.deletePendingOrFailed(path: path)
            }
        } catch {
            Logger.error(
                "Failed to remove stale queue rows for a removed path: \(error.localizedDescription)",
                log: .fileMonitor
            )
        }
    }

    /// True when an ancestor directory below the watch root is a package (`.rtfd`, `.app`, `.pages`),
    /// matching the scanner's `.skipsPackageDescendants`.
    nonisolated static func pathIsInsidePackage(_ path: String, watchRoots: [String] = []) -> Bool {
        let components = URL(fileURLWithPath: path).pathComponents
        let best = watchRoots
            .map { URL(fileURLWithPath: $0).pathComponents }
            .filter { $0.count < components.count && Array(components.prefix($0.count)) == $0 }
            .max { $0.count < $1.count }
        let start = best?.count ?? 1
        guard components.count - 1 > start else { return false }
        for end in start..<(components.count - 1) {
            let url = URL(fileURLWithPath: NSString.path(withComponents: Array(components.prefix(end + 1))))
            if (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true { return true }
        }
        return false
    }

    /// File-level events, CF types, no deferral, and root-change notices so a renamed or removed watch root triggers a rescan.
    nonisolated static let streamCreateFlags: FSEventStreamCreateFlags =
        UInt32(kFSEventStreamCreateFlagFileEvents) |
        UInt32(kFSEventStreamCreateFlagUseCFTypes) |
        UInt32(kFSEventStreamCreateFlagNoDefer) |
        UInt32(kFSEventStreamCreateFlagWatchRoot)

    /// `realpath` form (`/private/var/...`, as FSEvents reports it); unresolvable paths are returned unchanged.
    private nonisolated static func realPath(_ path: String) -> String {
        guard let resolved = Darwin.realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Symlink-resolved, de-duplicated roots, so scan rows and FSEvents rows share one path form.
    nonisolated static func canonicalRoots(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.map { realPath($0) }.filter { seen.insert($0).inserted }
    }

    /// True when `path` is a package directory itself or sits inside one below the watch root.
    nonisolated static func isPackageOrInsideOne(_ path: String, watchRoots: [String]) -> Bool {
        if (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]).isPackage) == true { return true }
        return pathIsInsidePackage(path, watchRoots: watchRoots)
    }

    /// True for a RootChanged notice about a watch root that no longer exists at its path.
    nonisolated static func watchRootWentAway(flags: FSEventStreamEventFlags, exists: Bool) -> Bool {
        (flags & UInt32(kFSEventStreamEventFlagRootChanged)) != 0 && !exists
    }

    /// Scans each directory once, honouring the debounce so a half-copied tree is not claimed.
    nonisolated static func scanSubtrees(
        _ dirs: Set<String>, scanner: any FileScannerProtocol, exclusions: ExclusionEvaluator,
        repository: any SyncRepositoryProtocol, enableLocalHashDedup: Bool, watchRoots: [String] = []
    ) async {
        await withTaskGroup(of: Void.self) { group in
            for dir in dirs {
                group.addTask {
                    guard !Task.isCancelled else { return }
                    guard FileManager.default.isReadableFile(atPath: dir) else { return }
                    guard !isPackageOrInsideOne(dir, watchRoots: watchRoots) else { return }
                    await scanner.scanDirectory(
                        path: URL(fileURLWithPath: dir), exclusions: exclusions, initialStatus: .pending,
                        threshold: nil, repository: repository, bypassDebounce: false,
                        enableLocalHashDedup: enableLocalHashDedup
                    )
                }
            }
        }
    }

    /// Handle a single file event — static to avoid actor isolation.
    nonisolated static func handleFileEventStatic(
        path: String, exclusions: ExclusionEvaluator, watchRoots: [String], intake: FileEventIntake
    ) {
        // Path length validation
        if path.utf8.count > 1024 {
             Logger.error("Skipping file with excessively long path (>1024 bytes)", log: .fileMonitor)
             return
        }

        // Hidden file/directory exclusion.
        if pathHasHiddenComponent(path, watchRoots: watchRoots) { return }

        if pathIsSymbolicLink(path) { return }

        if pathIsInsidePackage(path, watchRoots: watchRoots) { return }

        if exclusions.shouldExclude(path: path) {
            return
        }

        // Check readability
        if !FileManager.default.isReadableFile(atPath: path) {
            // A file that vanished (ENOENT) is routine churn; only a real permission failure is an error.
            if Darwin.access(path, R_OK) != 0, errno == ENOENT {
                Logger.debug("File vanished before read: \(Logger.maskPath(path))", log: .fileMonitor)
            } else {
                Logger.error("Cannot read file: \(Logger.maskPath(path))", log: .fileMonitor)
            }
            return
        }

        // Hand off to the actor-backed intake through its fixed-capacity buffer.
        // This is a synchronous, allocation-light yield — never a Task per event.
        intake.submit(path: path, exclusions: exclusions)
    }
}
