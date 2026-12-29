// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import PaperlessSyncShared

@MainActor
@Observable
class SyncSettings: SettingsBase, SyncSettingsProtocol {
    enum Keys {
        static let configSchemaVersion = "configSchemaVersion"
        /// Legacy flat pattern list; read for migration only and never written or deleted (rollback path).
        static let excludePatterns = "excludePatterns"
        static let exclusionRules = "exclusionRules"
        /// The switched-off categories that 1.0.3 drops when it saves; it never touches this key.
        static let exclusionRulesNewCategories = "exclusionRules.newCategories"
        /// Copy of an unreadable stored `exclusionRules` blob, taken before the first edit overwrites it.
        static let exclusionRulesUnreadableBackup = "exclusionRules.unreadableBackup"
        static let maxRetries = "maxRetries"
        static let debounceInterval = "debounceInterval"
        static let skipDuplicates = "skipDuplicates"
        static let autoPauseEnabled = "autoPauseEnabled"
        static let allowedNetworkSSID = "allowedNetworkSSID"
        static let maxFileSizeMB = "maxFileSizeMB"
        static let applyFolderTags = "applyFolderTags"
        static let correspondentMappings = "correspondentMappings"
        static let enableHashDedup = "enableHashDedup"
        static let maxConcurrentUploads = "maxConcurrentUploads"
        static let autoClearDays = "autoClearDays"
        static let autoClearCount = "autoClearCount"
        static let lastRunTime = "lastRunTime"
        static let removedWatchRoots = "removedWatchRoots"
        static let watchPathSpellings = "watchPathSpellings"
        static let enableServerSideDedup = "enableServerSideDedup"
        static let postUploadAction = "postUploadAction"
        static let archiveFolderPath = "archiveFolderPath"
        static let folderTagRules = "folderTagRules"
        static let filenameTagRules = "filenameTagRules"
        static let filenameCorrespondentRules = "filenameCorrespondentRules"
        static let documentTypeRules = "documentTypeRules"
        // Must match `FileLogger.enableSupportLoggingKey` — this is the single key that both the
        // "Verbose Logging" toggle and the live-read `FileLogger.isEnabled` check use.
        static let enableSupportLogging = "enableSupportLogging"
    }

    let permissionManager: PermissionManager
    /// Advanced whenever the removed folders change.
    @ObservationIgnored let removedFoldersRevision = RemovedFoldersRevision()
    static let currentConfigSchemaVersion = 1

    /// The accessible watch folders as paths, always derived from the permission manager.
    var watchPaths: [String] { permissionManager.accessibleFolders.map { $0.path } }
    /// Saved folders that cannot be resolved right now; listed for removal, never watched.
    var unavailableWatchPaths: [String] { permissionManager.unavailableFolders }

    var exclusionRules: ExclusionRules {
        didSet {
            Self.backUpUnreadableExclusionRules(in: defaults)
            Self.storeExclusionRules(exclusionRules, in: defaults)
            exclusionDraft.rebase(onto: exclusionRules)
        }
    }

    /// The What to Upload pane's edits that are not applied yet.
    let exclusionDraft: ExclusionDraft

    /// Keeps the first unreadable stored blob under a backup key so an edit cannot destroy it.
    private static func backUpUnreadableExclusionRules(in defaults: UserDefaults) {
        guard defaults.data(forKey: Keys.exclusionRulesUnreadableBackup) == nil,
              let data = defaults.data(forKey: Keys.exclusionRules),
              (try? JSONDecoder().decode(ExclusionRules.self, from: data)) == nil
        else { return }
        defaults.set(data, forKey: Keys.exclusionRulesUnreadableBackup)
    }

    var maxRetries: Int {
        didSet {
            let clamped = max(0, min(20, maxRetries))
            if maxRetries != clamped { maxRetries = clamped; return }
            persist(maxRetries, forKey: Keys.maxRetries)
        }
    }

    var debounceInterval: Double {
        didSet {
            let clamped = max(0.5, min(300.0, debounceInterval))
            if debounceInterval != clamped { debounceInterval = clamped; return }
            persist(debounceInterval, forKey: Keys.debounceInterval)
        }
    }

    var skipDuplicates: Bool {
        didSet { persist(skipDuplicates, forKey: Keys.skipDuplicates) }
    }

    var applyFolderTags: Bool {
        didSet { persist(applyFolderTags, forKey: Keys.applyFolderTags) }
    }

    var maxFileSizeMB: Int {
        didSet {
            let clamped = max(0, min(10_240, maxFileSizeMB))
            if maxFileSizeMB != clamped { maxFileSizeMB = clamped; return }
            persist(maxFileSizeMB, forKey: Keys.maxFileSizeMB)
        }
    }

    var autoPauseEnabled: Bool {
        didSet { persist(autoPauseEnabled, forKey: Keys.autoPauseEnabled) }
    }

    var allowedNetworkSSID: String {
        didSet { 
            if allowedNetworkSSID.count > 64 {
                allowedNetworkSSID = String(allowedNetworkSSID.prefix(64))
                return
            }
            persist(allowedNetworkSSID, forKey: Keys.allowedNetworkSSID) 
        }
    }

    var correspondentMappings: [String: String] {
        didSet { persist(correspondentMappings, forKey: Keys.correspondentMappings) }
    }

    var enableHashDedup: Bool {
        didSet { persist(enableHashDedup, forKey: Keys.enableHashDedup) }
    }

    var enableServerSideDedup: Bool {
        didSet { persist(enableServerSideDedup, forKey: Keys.enableServerSideDedup) }
    }

    var postUploadAction: String {
        didSet { persist(postUploadAction, forKey: Keys.postUploadAction) }
    }

    var archiveFolderPath: String {
        didSet { persist(archiveFolderPath, forKey: Keys.archiveFolderPath) }
    }

    var folderTagRules: [String: String] {
        didSet { persist(folderTagRules, forKey: Keys.folderTagRules) }
    }

    var filenameTagRules: [String: String] {
        didSet { persist(filenameTagRules, forKey: Keys.filenameTagRules) }
    }

    var filenameCorrespondentRules: [String: String] {
        didSet { persist(filenameCorrespondentRules, forKey: Keys.filenameCorrespondentRules) }
    }

    var documentTypeRules: [String: String] {
        didSet { persist(documentTypeRules, forKey: Keys.documentTypeRules) }
    }

    var maxConcurrentUploads: Int {
        didSet {
            let clamped = max(1, min(10, maxConcurrentUploads))
            if maxConcurrentUploads != clamped { maxConcurrentUploads = clamped; return }
            persist(maxConcurrentUploads, forKey: Keys.maxConcurrentUploads)
        }
    }

    var autoClearDays: Int {
        didSet {
            let clamped = max(0, min(3_650, autoClearDays))
            if autoClearDays != clamped { autoClearDays = clamped; return }
            persist(autoClearDays, forKey: Keys.autoClearDays)
        }
    }

    var autoClearCount: Int {
        didSet {
            let clamped = max(0, min(100_000, autoClearCount))
            if autoClearCount != clamped { autoClearCount = clamped; return }
            persist(autoClearCount, forKey: Keys.autoClearCount)
        }
    }

    var enableSupportLogging: Bool {
        didSet { persist(enableSupportLogging, forKey: Keys.enableSupportLogging) }
    }

    // Not `private(set)`: `updateLastRunTime()` lives in SyncSettings+Rules.swift, and Swift's
    // `private` is file-scoped, so it would not reach the setter from there.
    var lastRunTime: Date {
        didSet { persist(lastRunTime, forKey: Keys.lastRunTime) }
    }

    var maxFileSizeBytes: Int64 {
        maxFileSizeMB > 0 ? Int64(maxFileSizeMB) * 1_048_576 : 0
    }

    var postUploadArchivePathIssue: String? {
        PostUploadPathValidator.validationError(
            actionRawValue: postUploadAction,
            archiveFolderPath: archiveFolderPath,
            watchPaths: watchPaths
        )
    }

    // Long by construction: each of the ~23 persisted settings is seeded from `defaults` on its own line.
    init(permissionManager: PermissionManager, defaults: UserDefaults = SettingsStore.defaults) {
        self.permissionManager = permissionManager

        let migratedPostUploadAction = Self.normalizedPostUploadAction(
            defaults.string(forKey: Keys.postUploadAction) ?? "keep"
        )
        let migratedArchiveFolderPath = Self.normalizedArchiveFolderPath(
            defaults.string(forKey: Keys.archiveFolderPath) ?? ""
        )

        let loadedExclusions = Self.loadExclusionRules(from: defaults)
        self.exclusionRules = loadedExclusions.rules
        self.exclusionDraft = ExclusionDraft(loadedExclusions.rules)
        self.maxRetries = defaults.object(forKey: Keys.maxRetries) as? Int ?? 3
        self.debounceInterval = defaults.object(forKey: Keys.debounceInterval) as? Double ?? 5.0
        self.skipDuplicates = defaults.object(forKey: Keys.skipDuplicates) as? Bool ?? true
        self.applyFolderTags = defaults.object(forKey: Keys.applyFolderTags) as? Bool ?? true
        self.maxConcurrentUploads = defaults.object(forKey: Keys.maxConcurrentUploads) as? Int ?? 3
        self.autoClearDays = defaults.object(forKey: Keys.autoClearDays) as? Int ?? 30
        self.autoClearCount = defaults.object(forKey: Keys.autoClearCount) as? Int ?? 0
        self.lastRunTime = defaults.object(forKey: Keys.lastRunTime) as? Date ?? Date.distantPast
        self.autoPauseEnabled = defaults.object(forKey: Keys.autoPauseEnabled) as? Bool ?? false
        self.allowedNetworkSSID = defaults.string(forKey: Keys.allowedNetworkSSID) ?? ""
        self.maxFileSizeMB = defaults.object(forKey: Keys.maxFileSizeMB) as? Int ?? 0
        self.correspondentMappings = Self.normalizedMapping(
                defaults.dictionary(forKey: Keys.correspondentMappings) as? [String: String] ?? [:]
            )
        self.enableHashDedup = defaults.object(forKey: Keys.enableHashDedup) as? Bool ?? true
        self.enableServerSideDedup = defaults.object(forKey: Keys.enableServerSideDedup) as? Bool ?? false
        self.postUploadAction = migratedPostUploadAction
        self.archiveFolderPath = migratedArchiveFolderPath
        self.folderTagRules = Self.normalizedMapping(
                defaults.dictionary(forKey: Keys.folderTagRules) as? [String: String] ?? [:]
            )
        self.filenameTagRules = Self.normalizedMapping(
                defaults.dictionary(forKey: Keys.filenameTagRules) as? [String: String] ?? [:]
            )
        self.filenameCorrespondentRules = Self.normalizedMapping(
                defaults.dictionary(forKey: Keys.filenameCorrespondentRules) as? [String: String] ?? [:]
            )
        self.documentTypeRules = Self.normalizedMapping(
                defaults.dictionary(forKey: Keys.documentTypeRules) as? [String: String] ?? [:]
            )
        self.enableSupportLogging = defaults.object(forKey: Keys.enableSupportLogging) as? Bool ?? false

        super.init(defaults: defaults)

        clampLoadedValuesToSafeRanges()
        if loadedExclusions.needsWrite { Self.storeExclusionRules(exclusionRules, in: defaults) }

        Self.persistNormalizedConfigIfNeeded(
            defaults: defaults,
            config: NormalizedConfig(
                postUploadAction: migratedPostUploadAction,
                archiveFolderPath: migratedArchiveFolderPath,
                correspondentMappings: correspondentMappings,
                folderTagRules: folderTagRules,
                filenameTagRules: filenameTagRules,
                filenameCorrespondentRules: filenameCorrespondentRules,
                documentTypeRules: documentTypeRules
            )
        )
    }

}
