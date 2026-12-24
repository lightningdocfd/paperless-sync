// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation
import PaperlessSyncShared

/// Paths skipped as undownloaded cloud placeholders, remembered across launches so a file that
/// downloads while the app is closed is still picked up despite dates older than the last run.
final class DeferredPlaceholders: @unchecked Sendable {
    // SAFETY: `paths` and `dirty` are only read or written while holding `lock`.
    private let lock = NSLock()
    /// Held across snapshot and write so an older snapshot cannot replace a newer file.
    private let saveLock = NSLock()
    /// Each remembered path with the generation of its latest deferral.
    private var paths: [String: UInt64]
    private var nextGeneration: UInt64 = 1
    private var dirty = false
    private var lastPrune = Date.distantPast
    private var overflowed = false
    private let fileURL: URL?

    /// Bounds the remembered set; entries for deleted files are dropped when it fills.
    private let capacity: Int

    /// `fileURL` nil keeps the set in memory only.
    init(fileURL: URL?, capacity: Int = 10_000) {
        self.fileURL = fileURL
        self.capacity = capacity
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([String].self, from: data) {
            paths = Dictionary(uniqueKeysWithValues: Set(stored).map { ($0, 0) })
        } else {
            paths = [:]
        }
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
        let full = lock.withLock { paths.count >= capacity && paths[path] == nil }
        if full { pruneMissing(minimumInterval: 60) }
        lock.withLock {
            guard paths[path] != nil || paths.count < capacity else {
                overflowed = true
                Logger.warning("Deferred placeholder list is full; a new placeholder may be missed", log: .fileMonitor)
                return
            }
            if paths[path] == nil { dirty = true }
            paths[path] = nextGeneration
            nextGeneration += 1
        }
    }

    /// True once if a placeholder was refused because the list was full; reading it clears it.
    func takeOverflow() -> Bool { lock.withLock { defer { overflowed = false }; return overflowed } }

    /// Forgets `path`, or only its deferral of `generation` when one is given; true when it was removed.
    @discardableResult
    func remove(_ path: String, ifGeneration generation: UInt64? = nil) -> Bool {
        lock.withLock {
            guard let current = paths[path], generation == nil || generation == current else { return false }
            paths[path] = nil
            dirty = true
            return true
        }
    }

    /// The generation of the latest deferral of `path`, nil when it is not remembered.
    func generation(of path: String) -> UInt64? { lock.withLock { paths[path] } }

    /// True when `path` is remembered as an undownloaded placeholder.
    func contains(_ path: String) -> Bool { lock.withLock { paths[path] != nil } }

    /// Drops entries whose file is gone while its folder is still reachable, so deleted files cannot fill
    /// the set but an unmounted volume's entries survive. Runs at most once per `minimumInterval`.
    private func pruneMissing(minimumInterval: TimeInterval) {
        let snapshot: Set<String>? = lock.withLock {
            guard Date().timeIntervalSince(lastPrune) >= minimumInterval else { return nil }
            lastPrune = Date()
            return Set(paths.keys)
        }
        guard let snapshot else { return }
        let fileManager = FileManager.default
        let missing = snapshot.filter { Self.isGone($0, fileManager) }
        guard !missing.isEmpty else { return }
        lock.withLock {
            for path in missing { paths[path] = nil }
            dirty = true
        }
    }

    /// True when `path` is confirmed deleted; a path on a `/Volumes` disk that is not mounted, or one that
    /// cannot be examined (permissions, I/O), is unreachable, not gone.
    private static func isGone(_ path: String, _ fileManager: FileManager) -> Bool {
        var info = stat()
        guard lstat(path, &info) != 0, errno == ENOENT || errno == ENOTDIR else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0] == "Volumes" { return fileManager.fileExists(atPath: "/Volumes/" + parts[1]) }
        return true
    }

    /// Writes the set when it changed since the last save; a failed write leaves it pending for the next save
    /// and returns false.
    @discardableResult
    func save() -> Bool {
        saveLock.withLock {
            let snapshot: [String]? = lock.withLock {
                guard dirty, fileURL != nil else { return nil }
                dirty = false
                return paths.keys.sorted()
            }
            guard let snapshot, let fileURL else { return true }
            do {
                try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
                return true
            } catch {
                lock.withLock { dirty = true }
                Logger.error("Failed to save deferred placeholders: \(error.localizedDescription)", log: .fileMonitor)
                return false
            }
        }
    }
}
