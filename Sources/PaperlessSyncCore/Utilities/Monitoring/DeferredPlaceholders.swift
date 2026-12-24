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
    /// Set when an unreadable journal could not be moved aside; nothing is written over it.
    private let isBlocked: Bool
    private var lastPrune = Date.distantPast
    private let isGone: @Sendable (String) -> Bool
    private let journal: PlaceholderJournal?

    /// Above this many entries, adding one first drops the entries of deleted files. No placeholder is refused.
    private let pruneThreshold: Int

    /// `fileURL` nil keeps the set in memory only.
    init(
        fileURL: URL?, pruneThreshold: Int = 10_000,
        isGone: @escaping @Sendable (String) -> Bool = DeferredPlaceholders.isConfirmedDeleted
    ) {
        self.isGone = isGone
        self.pruneThreshold = pruneThreshold
        journal = fileURL.map(PlaceholderJournal.init)
        let stored = journal?.load() ?? PlaceholderJournal.Contents()
        paths = Dictionary(uniqueKeysWithValues: stored.paths.map { ($0, 0) })
        journalLines = stored.lines
        needsRewrite = stored.damaged
        isBlocked = stored.unreadable && !Self.setAside(journal)
    }

    /// Keeps a journal that cannot be read under another name, so a new one can be started.
    private static func setAside(_ journal: PlaceholderJournal?) -> Bool {
        do {
            try journal?.setAside()
            Logger.error("The deferred placeholder list could not be read; set it aside and started a new one", log: .fileMonitor)
            return true
        } catch {
            Logger.error("The deferred placeholder list cannot be read or set aside: \(error.localizedDescription)", log: .fileMonitor)
            return false
        }
    }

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

    /// The generation of the latest deferral of `path`, nil when it is not remembered.
    func generation(of path: String) -> UInt64? {
        lock.withLock { paths[path] }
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
    /// mostly stale. False leaves the changes pending: the write failed, or an unreadable journal is in the way.
    @discardableResult
    func save() -> Bool {
        guard let journal else { return true }
        guard !isBlocked else { return false }
        return saveLock.withLock { write(to: journal) }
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
