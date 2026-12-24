// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import PaperlessSyncShared

@MainActor
@Observable
class NotificationSettings: SettingsBase, NotificationSettingsProtocol {
    private enum Keys {
        static let notificationsEnabled = "notificationsEnabled"
        static let notificationMode = "notificationMode"
    }

    var notificationsEnabled: Bool {
        didSet { persist(notificationsEnabled, forKey: Keys.notificationsEnabled) }
    }

    var notificationMode: String {
        didSet { persist(notificationMode, forKey: Keys.notificationMode) }
    }

    override init(defaults: UserDefaults = SettingsStore.defaults) {
        self.notificationsEnabled = defaults.object(forKey: Keys.notificationsEnabled) as? Bool ?? true
        self.notificationMode = defaults.string(forKey: Keys.notificationMode) ?? "both"
        super.init(defaults: defaults)
    }
}
