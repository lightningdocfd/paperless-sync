// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct AppControllerDependencies {
    let monitor: FileMonitor
    let db: DatabaseManager
    let syncRepo: any SyncRepositoryProtocol
    let connectionSettings: ConnectionSettings
    let syncSettings: SyncSettings
    let notificationSettings: NotificationSettings
    let powerSettings: PowerSettings
    let generalSettings: GeneralSettings
    let networkMonitor: NetworkMonitor
    let powerMonitor: PowerMonitor
    let notificationManager: NotificationManager
    let uiOrchestrator: UIOrchestrator
    let makeSyncEngine: @MainActor (SyncStatus) -> SyncEngine
    /// When false, the controller will not start monitoring or the sync loop.
    /// Intended for crash-loop safe mode.
    let startBackgroundWork: Bool
    /// The shared API client, used for History's document preview.
    var paperlessClient: PaperlessClient?
}
