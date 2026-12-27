// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation

/// The files found in the watch folders, each listed once even when watch folders overlap.
struct ExclusionCandidates: Sendable {
    var files: [String] = []
    /// For each file, the latest of the dates a scan compares with its cutoff.
    var newest: [String: Date] = [:]
    var truncated = false

    /// False when the limit is reached and `path` is new.
    mutating func add(_ path: String, newest date: Date, limit: Int) -> Bool {
        if let seen = newest[path] {
            newest[path] = max(seen, date)
            return true
        }
        guard files.count < limit else {
            truncated = true
            return false
        }
        files.append(path)
        newest[path] = date
        return true
    }
}

/// What the scan that follows Apply, and the upload step after it, check besides the rules.
struct ExclusionScanLimits: Sendable {
    /// Files older than this wait for a scan the user starts; nil means no cutoff.
    var cutoff: Date?
    /// 0 means unlimited.
    var maxFileSizeBytes: Int64 = 0
}

/// What a scan learned about the files besides their paths.
struct ExclusionScanFacts: Sendable {
    /// The type of each file whose name does not tell it.
    var probes: [String: FileTypeProbe] = [:]
    /// Files the server already has or is confirming, unchanged since.
    var uploaded: Set<String> = []
    /// Files waiting in the queue that were never sent.
    var queued: Set<String> = []
    /// Files that would not upload even when the rules allow them, with the reason.
    var blocked: [String: String] = [:]
    /// Files older than the cutoff that are not in the queue.
    var older: Set<String> = []
    /// True when the queue could not be read, so uploaded files count as new.
    var lookupFailed = false

    /// Reads the first bytes of the files whose names do not tell their type, and looks up what the queue holds.
    static func gather(
        _ candidates: ExclusionCandidates, repository: any SyncRepositoryProtocol, limits: ExclusionScanLimits
    ) -> ExclusionScanFacts {
        var facts = ExclusionScanFacts()
        var rows: [String: QueuedFileState] = [:]
        do { rows = try repository.getQueuedFileStates() } catch { facts.lookupFailed = true }
        for path in candidates.files {
            if Task.isCancelled { return facts }
            autoreleasepool {
                facts.record(path, row: rows[path], newest: candidates.newest[path] ?? .distantFuture, limits: limits)
            }
        }
        return facts
    }

    private mutating func record(_ path: String, row: QueuedFileState?, newest: Date, limits: ExclusionScanLimits) {
        var info = stat()
        guard lstat(path, &info) == 0 else { blocked[path] = "Not readable"; return }
        let size = Int64(info.st_size)
        let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000

        if UploadType.category(forFilename: (path as NSString).lastPathComponent) == nil {
            probes[path] = FileTypeProbe.probe(path: path)
        }
        if let row, row.isWaiting { queued.insert(path) }
        if let row, row.matches(size: size, mtime: mtime) {
            if row.isUploaded { uploaded.insert(path); return }
            if size > 0, let reason = row.closedReason { blocked[path] = reason; return }
        }
        if FileMaterialization.isDataless(flags: info.st_flags) {
            blocked[path] = "Not downloaded from the cloud yet"
        } else if size == 0 {
            blocked[path] = "Empty"
        } else if limits.maxFileSizeBytes > 0, size > limits.maxFileSizeBytes {
            blocked[path] = "Over the size limit"
        }
        // A downloaded file that was a placeholder before keeps its old dates; the scan accepts it all the same.
        if let cutoff = limits.cutoff, newest < cutoff, row?.isWaiting != true, !DeferredPlaceholders.shared.contains(path) {
            older.insert(path)
        }
    }

    func probe(_ path: String) -> FileTypeProbe {
        if let probe = probes[path] { return probe }
        return UploadType.category(forFilename: (path as NSString).lastPathComponent).map { .type($0) } ?? .unreadable
    }
}
