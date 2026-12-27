// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Decides whether the manual rescan controls are usable.
enum RescanControlPolicy {
    /// Enabled when any folder is watched or a remembered one is unavailable (it may be mounted by now).
    static func isEnabled(watchPaths: [String], unavailableFolders: [String], isScanning: Bool) -> Bool {
        !isScanning && !(watchPaths.isEmpty && unavailableFolders.isEmpty)
    }
}

/// Folder readability computed off the main actor so a view body never touches the disk.
enum FolderReadability {
    static func snapshot(of paths: [String]) -> [String: Bool] {
        var result: [String: Bool] = [:]
        for path in paths { result[path] = FileManager.default.isReadableFile(atPath: path) }
        return result
    }
}

/// The result of a bounded count of existing files in a newly added folder.
struct ExistingFileCount: Equatable, Sendable {
    let count: Int
    let isCapped: Bool

    /// "1,234" or "10,000+" when the cap was reached.
    var displayText: String {
        let text = count.formatted(.number.grouping(.automatic))
        return isCapped ? "\(text)+" : text
    }
}

enum ExistingFilesPolicy {
    static let displayCap = 10_000

    /// The monitor's scan threshold; a first run (no recorded run) treats every existing file as old.
    static func threshold(lastRunTime: Date, now: Date = Date()) -> Date {
        lastRunTime == .distantPast ? now : lastRunTime
    }

    /// Counts the regular, non-empty, non-excluded files the startup scan would skip as older than `threshold`.
    static func countSkippedFiles(
        in root: String, exclusions: ExclusionEvaluator, olderThan threshold: Date,
        foldersSince: Date = .distantPast, cap: Int = displayCap, isCancelled: () -> Bool = { Task.isCancelled }
    ) -> ExistingFileCount {
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey,
            .creationDateKey, .contentModificationDateKey, .addedToDirectoryDateKey
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return ExistingFileCount(count: 0, isCapped: false) }
        var count = 0
        var folders = FolderArrivals(since: foldersSince)
        while let url = enumerator.nextObject() as? URL {
            if isCancelled() { break }
            folders.visit(level: enumerator.level)
            guard let res = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if res.isDirectory == true {
                if exclusions.shouldPruneDirectory(path: url.path) {
                    enumerator.skipDescendants()
                } else {
                    folders.enter(level: enumerator.level, added: res.addedToDirectoryDate)
                }
                continue
            }
            guard res.isRegularFile == true, res.isSymbolicLink != true, (res.fileSize ?? 0) > 0 else { continue }
            let newest = [
                res.contentModificationDate, res.creationDate, res.addedToDirectoryDate,
                folders.arrival(above: enumerator.level)
            ]
                .compactMap { $0 }.max() ?? .distantPast
            // The rules come last because they can open the file.
            guard newest < threshold, exclusions.reason(forLocalFile: url.path) == nil else { continue }
            count += 1
            if count >= cap { return ExistingFileCount(count: cap, isCapped: true) }
        }
        return ExistingFileCount(count: count, isCapped: false)
    }
}

/// One-shot gate so an explicit folder add prompts at most once per path.
struct ExistingFilesPromptGate {
    private var prompted: Set<String> = []

    /// True once for a path with existing files; false for an empty count or a repeat.
    mutating func shouldPrompt(path: String, count: ExistingFileCount) -> Bool {
        guard count.count > 0, !prompted.contains(path) else { return false }
        prompted.insert(path)
        return true
    }
}

/// A pending "Upload N existing files?" question.
struct ExistingFilesPrompt: Identifiable, Equatable {
    let path: String
    let count: ExistingFileCount
    var id: String { path }
    var folderName: String { URL(fileURLWithPath: path).lastPathComponent }
    var title: String { "Upload \(count.displayText) existing files from \(folderName)?" }
}

/// Sequential "Upload N existing files?" prompts, one per added folder, each shown at most once per path.
struct ExistingFilesPromptQueue {
    private var gate = ExistingFilesPromptGate()
    private var pending: [ExistingFilesPrompt] = []

    /// The prompt currently shown, if any.
    var current: ExistingFilesPrompt? { pending.first }

    /// Queues a prompt for a path with existing files; repeats and empty counts are ignored.
    mutating func offer(path: String, count: ExistingFileCount) {
        guard gate.shouldPrompt(path: path, count: count) else { return }
        pending.append(ExistingFilesPrompt(path: path, count: count))
    }

    /// Drops the prompt on screen so the next one appears.
    mutating func dismissCurrent() {
        if !pending.isEmpty { pending.removeFirst() }
    }

    /// Drops any queued prompt for a folder that is no longer watched.
    mutating func remove(path: String) {
        pending.removeAll { $0.path == path }
    }

    /// True when the prompt on screen still refers to a watched folder.
    func isStillWatched(watchPaths: [String]) -> Bool {
        current.map { watchPaths.contains($0.path) } ?? false
    }
}
