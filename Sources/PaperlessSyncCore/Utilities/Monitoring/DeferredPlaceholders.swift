// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation
import PaperlessSyncShared

/// Paths skipped as undownloaded cloud placeholders, remembered across launches so a file that
/// downloads while the app is closed is still picked up despite dates older than the last run.
final class DeferredPlaceholders: @unchecked Sendable {
    // SAFETY: the mutable properties are only read or written while holding `lock`.
    private let lock = NSLock()
    /// Held across snapshot and write so an older snapshot cannot replace a newer file.
    private let saveLock = NSLock()
    /// Each remembered path with the generation of its latest deferral.
    private var paths: [String: UInt64]
    private var nextGeneration: UInt64 = 1
    /// Changes not yet in the journal.
    private var unsaved: [PlaceholderJournal.Change] = []
    /// Set when the journal cannot be appended to and must be written whole.
    private var needsRewrite = false
    private var journalLines = 0
    /// Set while the journal exists but cannot be read; nothing is written over it until it has been.
    private var unread = false
    private var firstFailedRead: Date?
    /// How long the journal must stay unreadable before it is set aside.
    private let setAsideAfter: TimeInterval
    /// How often the list became available after startup; a scan that sees this change may have missed entries.
    private var lateReads = 0
    private var lastPrune = Date.distantPast
    private let isGone: @Sendable (String) -> Bool
    private let journal: PlaceholderJournal?

    /// Above this many entries, adding one first drops the entries of deleted files. No placeholder is refused.
    private let pruneThreshold: Int

    /// `fileURL` nil keeps the set in memory only.
    init(
        fileURL: URL?, pruneThreshold: Int = 10_000, setAsideAfter: TimeInterval = 3_600,
        isGone: @escaping @Sendable (String) -> Bool = DeferredPlaceholders.isConfirmedDeleted
    ) {
        self.isGone = isGone
        self.pruneThreshold = pruneThreshold
        self.setAsideAfter = setAsideAfter
        journal = fileURL.map(PlaceholderJournal.init)
        let stored = journal?.load() ?? PlaceholderJournal.Contents()
        paths = Dictionary(uniqueKeysWithValues: stored.paths.map { ($0, 0) })
        journalLines = stored.lines
        needsRewrite = stored.damaged
        unread = stored.unreadable
    }

    /// Reads a journal that could not be read earlier, keeping what changed meanwhile; callers hold `lock`.
    private func loadIfUnread() {
        guard unread, let stored = journal?.load(), !stored.unreadable else { return }
        let removed = Set(PlaceholderJournal.coalesced(unsaved).filter { !$0.added }.map(\.path))
        for path in stored.paths where paths[path] == nil && !removed.contains(path) { paths[path] = 0 }
        journalLines = stored.lines
        needsRewrite = needsRewrite || stored.damaged
        unread = false
        lateReads += 1
    }

    /// Sets a journal that has stayed unreadable aside so syncing can go on; callers hold `lock`. The wait
    /// is in time, not saves, because one launch can save many times within a brief failure.
    private func giveUpIfStillUnreadable() {
        guard unread else { return }
        let since = firstFailedRead ?? Date()
        firstFailedRead = since
        Logger.error("The deferred placeholder list cannot be read", log: .fileMonitor)
        guard Date().timeIntervalSince(since) >= setAsideAfter, (try? journal?.setAside()) != nil else { return }
        Logger.error("Set the unreadable placeholder list aside and started a new one", log: .fileMonitor)
        unread = false
        needsRewrite = true
        lateReads += 1
    }

    /// Compare before and after a scan: a change means entries arrived while it ran.
    var lateReadCount: Int { lock.withLock { lateReads } }

    /// Queues a change for the next save; callers hold `lock`.
    private func note(_ path: String, added: Bool) {
        guard journal != nil else { return }
        unsaved.append(.init(path: path, added: added))
    }

    /// Persists next to the queue database in Application Support.
    static let shared: DeferredPlaceholders = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PaperlessSync", isDirectory: true)
            .appendingPathComponent("deferred-placeholders.json")
        return DeferredPlaceholders(fileURL: url)
    }()

    /// Remembers `path` as a placeholder, starting a new generation even if it is already remembered.
    func add(_ path: String) {
        let crowded = lock.withLock { paths.count >= pruneThreshold && paths[path] == nil }
        if crowded { pruneMissing(minimumInterval: 60) }
        lock.withLock {
            if paths[path] == nil { note(path, added: true) }
            paths[path] = nextGeneration
            nextGeneration += 1
        }
    }

    /// Forgets `path`, or only its deferral of `generation` when one is given; true when it was removed.
    @discardableResult
    func remove(_ path: String, ifGeneration generation: UInt64? = nil) -> Bool {
        lock.withLock {
            guard let current = paths[path], generation == nil || generation == current else { return false }
            paths[path] = nil
            note(path, added: false)
            return true
        }
    }

    /// While the journal is unread, records that a queued `path` must not come back when it is read.
    func forgetUnread(_ path: String) {
        lock.withLock { if unread && paths[path] == nil { note(path, added: false) } }
    }

    /// The generation of the latest deferral of `path`, nil when it is not remembered.
    func generation(of path: String) -> UInt64? {
        lock.withLock {
            loadIfUnread()
            return paths[path]
        }
    }

    /// True when `path` is remembered as an undownloaded placeholder.
    func contains(_ path: String) -> Bool { generation(of: path) != nil }

    /// Drops entries whose file is gone while its folder is still reachable, so deleted files cannot pile
    /// up but an unmounted volume's entries survive. Runs at most once per `minimumInterval`.
    private func pruneMissing(minimumInterval: TimeInterval) {
        let snapshot: [String: UInt64]? = lock.withLock {
            guard Date().timeIntervalSince(lastPrune) >= minimumInterval else { return nil }
            lastPrune = Date()
            return paths
        }
        guard let snapshot else { return }
        let missing = snapshot.filter { isGone($0.key) }
        guard !missing.isEmpty else { return }
        lock.withLock {
            // A path deferred again since the snapshot has a newer generation and stays.
            for (path, generation) in missing where paths[path] == generation {
                paths[path] = nil
                note(path, added: false)
            }
        }
    }

    /// True when `path` is confirmed deleted; a path on a `/Volumes` disk that is not mounted, or one that
    /// cannot be examined (permissions, I/O), is unreachable, not gone.
    static let isConfirmedDeleted: @Sendable (String) -> Bool = { path in
        var info = stat()
        guard lstat(path, &info) != 0, errno == ENOENT || errno == ENOTDIR else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0] == "Volumes" { return FileManager.default.fileExists(atPath: "/Volumes/" + parts[1]) }
        return true
    }

    /// Appends the changes since the last save, or rewrites the journal when it is missing, damaged or
    /// mostly stale. False leaves the changes pending: the write failed or the journal is unreadable.
    @discardableResult
    func save() -> Bool {
        guard let journal else { return true }
        return saveLock.withLock {
            let readable = lock.withLock {
                loadIfUnread()
                giveUpIfStillUnreadable()
                return !unread
            }
            return readable && write(to: journal)
        }
    }

    /// Writes what is pending; callers hold `saveLock`.
    private func write(to journal: PlaceholderJournal) -> Bool {
        let missing = !journal.exists
        let (changes, whole): ([PlaceholderJournal.Change], [String]?) = lock.withLock {
            guard needsRewrite || !unsaved.isEmpty else { return ([], nil) }
            let changes = PlaceholderJournal.coalesced(unsaved)
            unsaved = []
            let stale = journalLines + changes.count > 2 * paths.count + 1_000
            guard needsRewrite || missing || stale else {
                journalLines += changes.count
                return (changes, nil)
            }
            needsRewrite = false
            journalLines = paths.count
            return (changes, Array(paths.keys))
        }
        do {
            if let whole { try journal.rewrite(whole) } else if !changes.isEmpty { try journal.append(changes) }
            return true
        } catch {
            lock.withLock { needsRewrite = true }
            Logger.error("Failed to save deferred placeholders: \(error.localizedDescription)", log: .fileMonitor)
            return false
        }
    }
}
