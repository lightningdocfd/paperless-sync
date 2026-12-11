// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct SettingsDependencies {
    let connectionSettings: ConnectionSettings
    let syncSettings: SyncSettings
    let notificationSettings: NotificationSettings
    let powerSettings: PowerSettings
    let generalSettings: GeneralSettings
    let power: PowerMonitor
    let fileMonitor: FileMonitor
    let db: DatabaseManager
    let controller: AppController
}
