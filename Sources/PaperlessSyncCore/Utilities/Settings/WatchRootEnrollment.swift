// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// When each watch folder was first watched. A subfolder that arrived before then was already part of
/// the folder, so its arrival does not make its files new.
enum WatchRootEnrollment {
    private static func key(_ root: String) -> String {
        "watchRootEnrolledAt." + (FileMonitor.canonicalRoots([root]).first ?? root)
    }

    /// The first time `root` was asked about, which is recorded then.
    static func date(for root: String, defaults: UserDefaults = SettingsStore.defaults) -> Date {
        let key = key(root)
        if let recorded = defaults.object(forKey: key) as? Date { return recorded }
        let now = Date()
        defaults.set(now, forKey: key)
        return now
    }

    /// Forgets a folder that is no longer watched, so adding it again enrolls it afresh.
    static func forget(_ root: String, defaults: UserDefaults = SettingsStore.defaults) {
        defaults.removeObject(forKey: key(root))
    }
}
