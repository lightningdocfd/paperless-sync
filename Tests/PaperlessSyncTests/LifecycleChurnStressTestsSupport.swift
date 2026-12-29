// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// Fixtures shared by `LifecycleChurnStressTests`: a controllable `PaperlessUploading` double, two
/// `SyncRuntimeConfigProviding` doubles, and the small builders each scenario needs. Split out of
/// the test file itself to stay under SwiftLint's type-body-length budget.

/// One recorded call to `ChurnMockClient.upload`.
struct ChurnMockClientCall: Sendable {
    let filePath: String
    let url: String
    let token: String
}

/// A `PaperlessUploading` double that always accepts the upload (mirrors `postUploadAction ==
/// .keep` with no task id, so `performUpload` records the row `done` immediately — no confirmation
/// parking to wait out). Configurable latency and pause/URL/token observation let one type cover
/// `LifecycleChurnStressTests` scenarios (a)-(c).
actor ChurnMockClient: PaperlessUploading {
    private var delayRangeNanos: ClosedRange<UInt64> = 100_000_000...500_000_000
    private(set) var calls: [ChurnMockClientCall] = []
    private(set) var manifestFetches = 0
    private var manifestHook: (@Sendable () async -> Void)?
    var shouldFail = false

    func setDelayRangeMillis(_ range: ClosedRange<UInt64>) {
        delayRangeNanos = (range.lowerBound * 1_000_000)...(range.upperBound * 1_000_000)
    }

    /// Runs `hook` once, during the next manifest fetch.
    func setManifestHook(_ hook: @escaping @Sendable () async -> Void) {
        manifestHook = hook
    }

    func setShouldFail(_ value: Bool) {
        shouldFail = value
    }

    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {}

    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] {
        manifestFetches += 1
        if let run = manifestHook {
            manifestHook = nil
            await run()
        }
        return [:]
    }

    func fetchRemoteTags(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }

    nonisolated func computeSHA256(url: URL) throws -> String { UUID().uuidString }

    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool { false }

    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState { .unknown }

    func upload(
        filePath: String,
        routing: SyncRoutingDecision,
        uploadConfig: UploadConfig,
        timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt {
        calls.append(ChurnMockClientCall(filePath: filePath, url: uploadConfig.paperlessURL, token: uploadConfig.apiToken))
        let delay = UInt64.random(in: delayRangeNanos)
        try? await Task.sleep(nanoseconds: delay)
        if shouldFail {
            throw NetworkError.serverError(500)
        }
        return UploadReceipt(taskID: nil, confirmation: .confirmed(documentID: nil))
    }
}

/// A `SyncRuntimeConfigProviding` whose `uploadConfig` (server URL + token) can be swapped
/// mid-batch, for scenario (b).
actor MutableConfigProvider: SyncRuntimeConfigProviding {
    var config: SyncRuntimeConfig
    init(config: SyncRuntimeConfig) { self.config = config }
    func update(_ newConfig: SyncRuntimeConfig) { config = newConfig }
    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig { config }
}

/// A `SyncRuntimeConfigProviding` that reads `networkShouldPause` live off a real `NetworkMonitor`
/// on every cycle, for scenario (c).
struct NetworkFlappingConfigProvider: SyncRuntimeConfigProviding {
    let base: SyncRuntimeConfig
    let network: NetworkMonitor

    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig {
        let shouldPause = await MainActor.run { network.shouldPause }
        return SyncRuntimeConfig(
            debounceInterval: base.debounceInterval,
            maxRetries: base.maxRetries,
            maxFileSizeBytes: base.maxFileSizeBytes,
            showUploadProgress: base.showUploadProgress,
            uploadConfig: base.uploadConfig,
            watchPaths: base.watchPaths,
            exclusionRules: base.exclusionRules,
            networkShouldPause: shouldPause,
            maxConcurrentUploads: base.maxConcurrentUploads,
            enableHashDedup: base.enableHashDedup,
            enableServerSideDedup: base.enableServerSideDedup,
            correspondentMappings: base.correspondentMappings,
            notificationsEnabled: base.notificationsEnabled,
            notificationMode: base.notificationMode,
            pauseOnLowPowerMode: base.pauseOnLowPowerMode,
            pauseOnBattery: base.pauseOnBattery,
            isLowPowerMode: base.isLowPowerMode,
            isOnBattery: base.isOnBattery
        )
    }
}

extension LifecycleChurnStressTests {
    func makeUploadConfig(url: String, token: String) -> UploadConfig {
        UploadConfig(
            paperlessURL: url, apiToken: token, username: "", password: "",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
            folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
            documentTypeRules: [:], postUploadAction: PostUploadAction.keep.rawValue,
            archiveFolderPath: "", extraHeaders: [:]
        )
    }

    func makeRuntimeConfig(
        url: String = "https://primary.example.com", token: String = "token-1",
        maxConcurrentUploads: Int = 5, networkShouldPause: Bool = false
    ) -> SyncRuntimeConfig {
        SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 3, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: makeUploadConfig(url: url, token: token),
            watchPaths: [], exclusionRules: ExclusionRules(), networkShouldPause: networkShouldPause,
            maxConcurrentUploads: maxConcurrentUploads, enableHashDedup: false, enableServerSideDedup: false,
            correspondentMappings: [:], notificationsEnabled: false, notificationMode: "both",
            pauseOnLowPowerMode: false, pauseOnBattery: false, isLowPowerMode: false, isOnBattery: false
        )
    }

    /// Creates `count` real temp files with an old-enough mtime that `freshnessGuardDeferral`
    /// never defers them (it requires the file to be at least 2s quiet).
    func makeTempFiles(count: Int, prefix: String = "churn") throws -> [URL] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paperlesssync-churn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for index in 0..<count {
            let url = dir.appendingPathComponent("\(prefix)-\(index).pdf")
            try Data("content-\(index)".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: url.path
            )
            urls.append(url)
        }
        return urls
    }

    func makeEngine(
        client: any PaperlessUploading,
        syncRepo: CompositeSyncRepository,
        cacheRepo: CacheRepository,
        runtimeConfigProvider: any SyncRuntimeConfigProviding
    ) -> SyncEngine {
        SyncEngine(
            client: client, syncRepo: syncRepo, cacheRepo: cacheRepo,
            isOpenProvider: { true }, notifier: MockNotifier(),
            runtimeConfigProvider: runtimeConfigProvider, progressReporter: MockProgressReporter()
        )
    }

    /// Polls `condition` until it's true or `timeout` elapses. Uses `Task.sleep` rather than
    /// `Thread.sleep` so it never blocks a cooperative-pool thread the actors under test need.
    /// The timeout is scaled by `PAPERLESSSYNC_PERF_BUDGET_MULTIPLIER` and floored at 60 s so a loaded
    /// machine does not turn a slow-but-correct run into a failure.
    @MainActor
    func waitUntil(timeout: TimeInterval = 40, condition: () throws -> Bool) async rethrows {
        let deadline = Date().addingTimeInterval(max(timeout, 60) * IsolatedRuntime.perfBudgetMultiplier)
        while Date() < deadline {
            if try condition() { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
