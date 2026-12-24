// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// Paths skipped as undownloaded cloud placeholders, remembered across launches so a file that
/// downloads while the app is closed is still picked up despite dates older than the last run.
final class DeferredPlaceholders: @unchecked Sendable {
    // SAFETY: `paths` and `dirty` are only read or written while holding `lock`.
    private let lock = NSLock()
    private var paths: Set<String>
    private var dirty = false
    private let fileURL: URL?

    /// Bounds the remembered set; stale entries for deleted files are harmless but never pruned.
    static let capacity = 10_000

    /// `fileURL` nil keeps the set in memory only.
    init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([String].self, from: data) {
            paths = Set(stored)
        } else {
            paths = []
        }
    }

    /// Persists next to the queue database in Application Support.
    static let shared: DeferredPlaceholders = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PaperlessSync", isDirectory: true)
            .appendingPathComponent("deferred-placeholders.json")
        return DeferredPlaceholders(fileURL: url)
    }()

    func add(_ path: String) {
        lock.withLock {
            guard paths.count < Self.capacity, paths.insert(path).inserted else { return }
            dirty = true
        }
    }

    /// Forgets `path`; true when it was remembered.
    @discardableResult
    func remove(_ path: String) -> Bool {
        lock.withLock {
            guard paths.remove(path) != nil else { return false }
            dirty = true
            return true
        }
    }

    /// Writes the set when it changed since the last save.
    func save() {
        let snapshot: [String]? = lock.withLock {
            guard dirty, fileURL != nil else { return nil }
            dirty = false
            return paths.sorted()
        }
        guard let snapshot, let fileURL, let data = try? JSONEncoder().encode(snapshot) else { return }
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Logger.error("Failed to save deferred placeholders: \(error.localizedDescription)", log: .fileMonitor)
        }
    }
}
