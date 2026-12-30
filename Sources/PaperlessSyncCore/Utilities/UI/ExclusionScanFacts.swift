// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation

/// The files found in the watch folders, each listed once even when watch folders overlap.
struct ExclusionCandidates: Sendable {
    var files: [String] = []
    /// For each file, the latest date a scan compares with its cutoff; distantPast when a restore bound rules it out.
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
    /// What each file is sent as.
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

    /// Looks up what the queue holds, and reads the first bytes of each file it does not already decide.
    static func gather(
        _ candidates: ExclusionCandidates, repository: any SyncRepositoryProtocol, limits: ExclusionScanLimits
    ) -> ExclusionScanFacts {
        var facts = ExclusionScanFacts()
        var rows: [String: QueuedFileState] = [:]
        do { rows = try repository.getQueuedFileStates() } catch { facts.lookupFailed = true }
        for path in candidates.files {
            if Task.isCancelled { return facts }
            autoreleasepool {
                facts.record(
                    path, row: rows[path], newest: candidates.newest[path] ?? .distantFuture, limits: limits,
                    capacity: repository.notifications.capacity)
            }
        }
        return facts
    }

    private mutating func record(
        _ path: String, row: QueuedFileState?, newest: Date, limits: ExclusionScanLimits, capacity: QueueCapacityState
    ) {
        var info = stat()
        guard lstat(path, &info) == 0 else { blocked[path] = "Not readable"; return }
        let size = Int64(info.st_size)
        let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000

        // These two are decided by the queue alone, so the file is not opened: that is slow on a network volume.
        if row?.isUserExcluded == true { blocked[path] = "Excluded in History"; return }
        let unchanged = row?.matches(size: size, mtime: mtime) == true
        if unchanged, row?.isUploaded == true { uploaded.insert(path); return }

        probes[path] = FileTypeProbe.probe(path: path)
        if let row, row.isWaiting { queued.insert(path) }
        if unchanged, size > 0, let reason = row?.closedReason { blocked[path] = reason; return }
        if let reason = Self.blocker(path, info: info, maxFileSizeBytes: limits.maxFileSizeBytes) { blocked[path] = reason }
        // The scan takes a file already owed an upload, a former placeholder or one a full queue refused, whatever its dates.
        let isOwed = DeferredPlaceholders.shared.contains(path) || capacity.wasRefused(path)
        if let cutoff = limits.cutoff, newest < cutoff, row?.isClaimable != true, !isOwed {
            older.insert(path)
        }
    }

    /// Why a scan would leave this file where it is whatever the rules say; nil when it would take it.
    private static func blocker(_ path: String, info: stat, maxFileSizeBytes: Int64) -> String? {
        if access(path, R_OK) != 0 { return "Not readable" }
        if FileMaterialization.isDataless(flags: info.st_flags) { return "Not downloaded from the cloud yet" }
        if info.st_size == 0 { return "Empty" }
        if maxFileSizeBytes > 0, Int64(info.st_size) > maxFileSizeBytes { return "Over the size limit" }
        return nil
    }

    func probe(_ path: String) -> FileTypeProbe {
        if let probe = probes[path] { return probe }
        return UploadType.category(forFilename: (path as NSString).lastPathComponent).map { .type($0) } ?? .unreadable
    }
}
