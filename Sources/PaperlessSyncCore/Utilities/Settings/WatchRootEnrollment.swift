// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// When each watch folder was first watched. A subfolder that arrived before then was already part of
/// the folder, so its arrival does not make its files new.
enum WatchRootEnrollment {
    private static func key(_ root: String) -> String {
        "watchRootEnrolledAt." + canonical(root)
    }

    /// The resolved spelling of `root`; a folder that has since moved is resolved through the nearest
    /// ancestor that still exists, so an alias higher up resolves the same way it did before.
    private static func canonical(_ root: String) -> String {
        if FileManager.default.fileExists(atPath: root) { return FileMonitor.canonicalRoots([root]).first ?? root }
        let url = URL(fileURLWithPath: root)
        let parent = url.deletingLastPathComponent().path
        guard parent != root else { return root }
        return (canonical(parent) as NSString).appendingPathComponent(url.lastPathComponent)
    }

    /// When `root` was first watched. A folder watched before enrollment was recorded takes the last
    /// run's time, so whatever has arrived since then still counts.
    static func date(for root: String, defaults: UserDefaults = SettingsStore.defaults) -> Date {
        let key = key(root)
        if let recorded = defaults.object(forKey: key) as? Date { return recorded }
        let date = defaults.object(forKey: SyncSettings.Keys.lastRunTime) as? Date ?? Date()
        defaults.set(date, forKey: key)
        return date
    }

    private static let priorCutoffKey = "restoreRescanPriorCutoff"

    /// Remembers the cutoff a restore is about to lower, after recording each root's enrollment while `lastRunTime` is intact.
    /// Returns a closure that forgets it again, for a restore that fails.
    @discardableResult
    static func noteRestore(
        lowering cutoff: Date, roots: [String], defaults: UserDefaults = SettingsStore.defaults
    ) -> () -> Void {
        for root in roots { _ = date(for: root, defaults: defaults) }
        let noted = defaults.object(forKey: priorCutoffKey) as? Date
        defaults.set(max(noted ?? .distantPast, cutoff), forKey: priorCutoffKey)
        return { defaults.set(noted, forKey: priorCutoffKey) }
    }

    /// `cutoff` for a root first watched at `enrolled`: a restore lowers it no further back than that enrollment.
    static func bounded(_ cutoff: Date, enrolled: Date, defaults: UserDefaults = SettingsStore.defaults) -> Date {
        guard let prior = defaults.object(forKey: priorCutoffKey) as? Date else { return cutoff }
        return max(cutoff, min(prior, enrolled))
    }

    /// The bounded cutoff for a scan of `root`; nil stays nil, and records no enrollment.
    static func bounded(_ cutoff: Date?, root: String) -> Date? {
        cutoff.map { bounded($0, enrolled: date(for: root)) }
    }

    /// Records that `root` is being watched from now, unless it already is.
    static func enroll(_ root: String, defaults: UserDefaults = SettingsStore.defaults) {
        let key = key(root)
        if defaults.object(forKey: key) == nil { defaults.set(Date(), forKey: key) }
    }

    /// Carries the enrollment of a watch folder that was renamed or moved over to its new path.
    static func move(from old: String, to new: String, defaults: UserDefaults = SettingsStore.defaults) {
        let oldKey = key(old)
        let newKey = key(new)
        guard oldKey != newKey, let recorded = defaults.object(forKey: oldKey) as? Date else { return }
        if defaults.object(forKey: newKey) == nil { defaults.set(recorded, forKey: newKey) }
        defaults.removeObject(forKey: oldKey)
    }

    /// Forgets a folder that is no longer watched, so adding it again enrolls it afresh.
    static func forget(_ root: String, defaults: UserDefaults = SettingsStore.defaults) {
        defaults.removeObject(forKey: key(root))
    }
}
