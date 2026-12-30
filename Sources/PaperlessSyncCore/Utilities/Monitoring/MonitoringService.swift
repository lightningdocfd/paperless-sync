// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// Modes for clearing upload history.
enum HistoryClearMode: Sendable {
    case all, completed, pending, failed, skipped, selected, hashes
}

/// Service layer for history, stats, and logs actions.
/// Offloads persistence and logging work from the UI and AppController.
actor MonitoringService {
    private let syncRepo: any SyncRepositoryProtocol
    private let connectionSettings: ConnectionSettings
    private let syncSettings: SyncSettings
    private let notificationSettings: NotificationSettings
    private let powerSettings: PowerSettings
    private let generalSettings: GeneralSettings
    private let networkMonitor: NetworkMonitor
    private let powerMonitor: PowerMonitor
    
    init(
        syncRepo: any SyncRepositoryProtocol,
        connectionSettings: ConnectionSettings,
        syncSettings: SyncSettings,
        notificationSettings: NotificationSettings,
        powerSettings: PowerSettings,
        generalSettings: GeneralSettings,
        networkMonitor: NetworkMonitor,
        powerMonitor: PowerMonitor
    ) {
        self.syncRepo = syncRepo
        self.connectionSettings = connectionSettings
        self.syncSettings = syncSettings
        self.notificationSettings = notificationSettings
        self.powerSettings = powerSettings
        self.generalSettings = generalSettings
        self.networkMonitor = networkMonitor
        self.powerMonitor = powerMonitor
    }
    
    // MARK: - History Actions
    
    func getHistory(limit: Int = 50) throws -> [QueueItem] {
        try syncRepo.getHistory(limit: limit)
    }
    
    func clearHistory(mode: HistoryClearMode, selectedIds: [Int64] = []) throws {
        switch mode {
        case .all:
            try syncRepo.clearUploadHistory()
        case .completed:
            try syncRepo.deleteUploads(status: .done)
        case .pending:
            try syncRepo.deleteUploads(status: .pending)
        case .failed:
            try syncRepo.deleteUploads(status: .failed)
        case .skipped:
            try syncRepo.deleteUploads(status: .skipped)
        case .selected:
            try syncRepo.deleteUploads(ids: selectedIds)
        case .hashes:
            try syncRepo.clearAllHashes()
        }
    }
    
    func deleteItems(ids: [Int64]) throws {
        try syncRepo.deleteUploads(ids: ids)
    }
    
    func excludeFromUploads(ids: [Int64]) throws -> Int {
        try syncRepo.excludeFromUploads(ids: ids)
    }

    /// Files in a removed watch folder stay excluded, since the next claim would drop them from the queue.
    func allowUploads(ids: [Int64]) async throws -> (changed: Int, inRemovedFolder: Int) {
        let removed = await syncSettings.resolvedRemovedFolders()
        let blocked = Set(try syncRepo.getExcludedUploads()
            .filter { ids.contains($0.id) && $0.taskID?.isEmpty != false && removed.covers($0.filePath) }
            .map(\.id))
        return (try syncRepo.allowUploads(ids: ids.filter { !blocked.contains($0) }), blocked.count)
    }

    func preview(for item: QueueItem) async throws -> UploadPreview {
        let provider = DefaultSyncRuntimeConfigProvider(
            dependencies: SyncRuntimeConfigProviderDependencies(
                connectionSettings: connectionSettings,
                syncSettings: syncSettings,
                notificationSettings: notificationSettings,
                powerSettings: powerSettings,
                generalSettings: generalSettings,
                networkMonitor: networkMonitor,
                powerMonitor: powerMonitor
            )
        )
        let runtimeConfig = await provider.currentSyncRuntimeConfig()
        return try await UploadPreviewBuilder.build(for: item, runtimeConfig: runtimeConfig, syncRepo: syncRepo)
    }
    
    // MARK: - Stats
    
    func getStats() throws -> UploadStats {
        try syncRepo.getStats()
    }
    
    func getDailyUploads(days: Int = 7) throws -> [DailyUploadCount] {
        try syncRepo.getDailyUploads(days: days)
    }

    // MARK: - Logs
    
    func readRecentLogs(limit: Int = 1000) -> [String] {
        Logger.readRecentLogs(limit: limit)
    }
}
