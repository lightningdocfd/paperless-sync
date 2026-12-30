// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// The token and fallback login a client call may need to authenticate or refresh its token.
struct PaperlessCredentials: Sendable {
    let apiToken: String
    let username: String
    let password: String

    init(apiToken: String, username: String = "", password: String = "") {
        self.apiToken = apiToken
        self.username = username
        self.password = password
    }
}

extension UploadConfig {
    var credentials: PaperlessCredentials {
        PaperlessCredentials(apiToken: apiToken, username: username, password: password)
    }
}

protocol PaperlessUploading: Sendable {
    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int]
    func fetchRemoteTags(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int]
    func computeSHA256(url: URL) throws -> String
    
    /// `routing` carries the tags, correspondent, and document type together: they are produced
    /// as one `SyncRoutingDecision` by `SyncRouting.decide` and consumed as one here, so unpacking
    /// them into three parallel arguments only created room for them to be reassembled wrongly.
    func upload(
        filePath: String,
        routing: SyncRoutingDecision,
        uploadConfig: UploadConfig,
        timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt

    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool

    /// Like `checkDocumentExistsByHash`, but also returns the matching document's id when the
    /// server identifies exactly one. A requirement (not only an extension method) so a call
    /// through `any PaperlessUploading` reaches `PaperlessClient`'s implementation.
    func findDocumentByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> (exists: Bool, documentID: Int?)

    /// One non-blocking lookup of a consume task, used to confirm an upload on a later cycle.
    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState
}

protocol NotificationSending: Sendable {
    func notifySuccess(filename: String, mode: NotificationMode, enabled: Bool)
    func notifyFailure(filename: String, error: String, mode: NotificationMode, enabled: Bool)
    func notifyDuplicate(filename: String, mode: NotificationMode, enabled: Bool)
}

struct SyncRuntimeConfig: Sendable {
    let debounceInterval: Double
    let maxRetries: Int
    let maxFileSizeBytes: Int64
    let showUploadProgress: Bool
    let uploadConfig: UploadConfig
    let watchPaths: [String]
    let exclusionRules: ExclusionRules
    let networkShouldPause: Bool
    let maxConcurrentUploads: Int
    let enableHashDedup: Bool
    let enableServerSideDedup: Bool
    let correspondentMappings: [String: String]
    let notificationsEnabled: Bool
    let notificationMode: String
    let pauseOnLowPowerMode: Bool
    let pauseOnBattery: Bool
    let isLowPowerMode: Bool
    let isOnBattery: Bool
    var removedFolders = RemovedFolders()
}

protocol SyncRuntimeConfigProviding: Sendable {
    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig
}

protocol SyncProgressReporting: Sendable {
    func setSyncing(_ isSyncing: Bool) async
    func setUploadProgress(_ progress: UploadProgress?) async
    /// Progress for one concurrent upload; `nil` drops that upload's contribution.
    func setUploadProgress(_ progress: UploadProgress?, source: UUID) async
    func setAuthPauseActive(_ isActive: Bool) async
    func setEngineStalled(_ isStalled: Bool) async
}

struct SyncRuntimeConfigProviderDependencies {
    let connectionSettings: ConnectionSettings
    let syncSettings: SyncSettings
    let notificationSettings: NotificationSettings
    let powerSettings: PowerSettings
    let generalSettings: GeneralSettings
    let networkMonitor: NetworkMonitor
    let powerMonitor: PowerMonitor
}

struct DefaultSyncRuntimeConfigProvider: SyncRuntimeConfigProviding {
    private let dependencies: SyncRuntimeConfigProviderDependencies
    private let urlLogGate = ChangeOnlyLogGate()

    init(dependencies: SyncRuntimeConfigProviderDependencies) {
        self.dependencies = dependencies
    }

    /// Hash dedup runs only while the master "skip duplicates" switch is on.
    static func effectiveHashDedup(skipDuplicates: Bool, enableHashDedup: Bool) -> Bool {
        skipDuplicates && enableHashDedup
    }

    /// Server-side dedup runs only while the master "skip duplicates" switch is on.
    static func effectiveServerSideDedup(skipDuplicates: Bool, enableServerSideDedup: Bool) -> Bool {
        skipDuplicates && enableServerSideDedup
    }

    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig {
        await MainActor.run {
            let conn = dependencies.connectionSettings
            let sync = dependencies.syncSettings
            let notif = dependencies.notificationSettings
            let powerCfg = dependencies.powerSettings
            let general = dependencies.generalSettings
            let network = dependencies.networkMonitor
            let power = dependencies.powerMonitor

            let context = PaperlessServerContext.resolveActive(connectionSettings: conn, networkMonitor: network)

            let urlDescription = "\(SyncEngine.safePaperlessURLForLogs(context.paperlessURL)) "
                + "(Secondary Override: \(context.isSecondaryOverride))"
            if urlLogGate.shouldLog(urlDescription) {
                Logger.info("Syncing using URL: \(urlDescription)", log: .sync)
            }

            let uploadConfig = UploadConfig(
                paperlessURL: context.paperlessURL,
                apiToken: context.apiToken,
                username: context.username,
                password: context.password,
                applyFolderTags: sync.applyFolderTags,
                skipDuplicates: sync.skipDuplicates,
                correspondentMappings: sync.correspondentMappings,
                folderTagRules: sync.folderTagRules,
                filenameTagRules: sync.filenameTagRules,
                filenameCorrespondentRules: sync.filenameCorrespondentRules,
                documentTypeRules: sync.documentTypeRules,
                postUploadAction: sync.postUploadAction,
                archiveFolderPath: sync.archiveFolderPath,
                extraHeaders: context.extraHeaders
            )

            return SyncRuntimeConfig(
                debounceInterval: sync.debounceInterval,
                maxRetries: sync.maxRetries,
                maxFileSizeBytes: sync.maxFileSizeBytes,
                showUploadProgress: general.showUploadProgress,
                uploadConfig: uploadConfig,
                watchPaths: sync.watchPaths,
                exclusionRules: sync.exclusionRules,
                networkShouldPause: network.shouldPause,
                maxConcurrentUploads: sync.maxConcurrentUploads,
                enableHashDedup: Self.effectiveHashDedup(
                    skipDuplicates: sync.skipDuplicates, enableHashDedup: sync.enableHashDedup),
                enableServerSideDedup: Self.effectiveServerSideDedup(
                    skipDuplicates: sync.skipDuplicates, enableServerSideDedup: sync.enableServerSideDedup),
                correspondentMappings: sync.correspondentMappings,
                notificationsEnabled: notif.notificationsEnabled,
                notificationMode: notif.notificationMode,
                pauseOnLowPowerMode: powerCfg.pauseOnLowPowerMode,
                pauseOnBattery: powerCfg.pauseOnBattery,
                isLowPowerMode: power.isLowPowerMode,
                isOnBattery: power.isOnBattery,
                removedFolders: sync.removedFolders
            )
        }
    }
}
struct SyncProgressReporterDependencies {
    let status: SyncStatus
}

extension SyncProgressReporting {
    func setUploadProgress(_ progress: UploadProgress?, source: UUID) async {
        await setUploadProgress(progress)
    }
}

struct AppControllerProgressReporter: SyncProgressReporting {
    private let dependencies: SyncProgressReporterDependencies

    init(dependencies: SyncProgressReporterDependencies) {
        self.dependencies = dependencies
    }

    func setSyncing(_ isSyncing: Bool) async {
        await MainActor.run {
            dependencies.status.isSyncing = isSyncing
        }
    }

    func setUploadProgress(_ progress: UploadProgress?) async {
        await MainActor.run {
            dependencies.status.uploadProgress = progress
        }
    }

    func setAuthPauseActive(_ isActive: Bool) async {
        await MainActor.run {
            dependencies.status.authPauseActive = isActive
        }
    }

    func setEngineStalled(_ isStalled: Bool) async {
        await MainActor.run {
            dependencies.status.engineStalled = isStalled
        }
    }
}

extension NotificationManager: NotificationSending {}
extension PaperlessUploading {
    /// Default for doubles that only implement `checkDocumentExistsByHash`: no document id.
    func findDocumentByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> (exists: Bool, documentID: Int?) {
        let exists = try await checkDocumentExistsByHash(
            hash: hash, baseURL: baseURL, credentials: credentials, extraHeaders: extraHeaders)
        return (exists, nil)
    }
}

extension PaperlessClient: PaperlessUploading {}

extension SyncEngine {
    /// What the post-upload action needs: the configured action and the roots it must stay inside.
    struct PostUploadContext {
        let uploadCfg: UploadConfig
        let watchPaths: [String]
        /// Set when the original must stay where it is; recorded on the row instead of running the action.
        var keepReason: String?
    }

    /// Which flavour of success a row is closed out as.
    enum CloseOutMode {
        /// A parked or retried row: its stored task id is cleared and the action runs.
        case confirmedRow
        /// A confirmed row whose file is gone: its task id is cleared and no action runs.
        case confirmedFileGone
        /// A direct upload receipt; the action is skipped when the file vanished after the `.done` write.
        case directUpload

        var clearsTaskID: Bool {
            if case .directUpload = self { return false }
            return true
        }
    }
}

/// Reasons shared by the scanner and the engine so one duplicate verdict reads the same everywhere.
enum DuplicateReason {
    static let localHash = "Duplicate (Local SHA256 match)"
}

/// Admits a value only when it differs from the last one admitted.
final class ChangeOnlyLogGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last: String?

    func shouldLog(_ value: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if last == value { return false }
        last = value
        return true
    }
}
