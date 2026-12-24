// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

@MainActor
protocol ConnectionSettingsProtocol: Observable {
    var paperlessURL: String { get set }
    var secondaryPaperlessURL: String { get set }
    var useSecondaryURL: Bool { get set }
    var secondaryHeaders: [String: String] { get set }
    var primaryHeaders: [String: String] { get set }
    var username: String { get set }
    var apiToken: String { get set }
    var password: String { get set }
}

// MARK: - SyncSettingsProtocol Sub-protocols

/// Paths and folder locations used during sync.
@MainActor
protocol SyncPathsProtocol: Observable {
    var watchPaths: [String] { get }
    var archiveFolderPath: String { get set }
}

/// Exclusion and classification rules applied to synced files.
@MainActor
protocol SyncRulesProtocol: Observable {
    var exclusionRules: ExclusionRules { get set }
    var correspondentMappings: [String: String] { get set }
    var folderTagRules: [String: String] { get set }
    var filenameTagRules: [String: String] { get set }
    var filenameCorrespondentRules: [String: String] { get set }
    var documentTypeRules: [String: String] { get set }
}

/// Duplicate-detection settings.
@MainActor
protocol SyncDedupProtocol: Observable {
    var skipDuplicates: Bool { get set }
    var enableHashDedup: Bool { get set }
    var enableServerSideDedup: Bool { get set }
}

// MARK: - SyncSettingsProtocol

@MainActor
protocol SyncSettingsProtocol: SyncPathsProtocol, SyncRulesProtocol, SyncDedupProtocol {
    var maxRetries: Int { get set }
    var debounceInterval: Double { get set }
    var maxFileSizeMB: Int { get set }
    var autoPauseEnabled: Bool { get set }
    var allowedNetworkSSID: String { get set }
    var postUploadAction: String { get set }
    var maxConcurrentUploads: Int { get set }
}

@MainActor
protocol PowerSettingsProtocol: Observable {
    var pauseOnLowPowerMode: Bool { get set }
    var pauseOnBattery: Bool { get set }
}

@MainActor
protocol NotificationSettingsProtocol: Observable {
    var notificationsEnabled: Bool { get set }
    var notificationMode: String { get set }
}
