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
