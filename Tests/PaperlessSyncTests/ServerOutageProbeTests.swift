// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// The reachability probe reports a server that never answers as unreachable.
final class ServerOutageProbeTests: XCTestCase {
    func testHungServerCancelledByWatchdogIsUnreachable() async throws {
        let (engine, db) = try makeEngine(client: HangingVerifyClient())
        defer { db.close() }
        let probe = await engine.serverUnreachableProbe(Self.uploadConfig(), watchdogTimeout: .milliseconds(100))
        let started = ContinuousClock.now
        let unreachable = await probe()
        XCTAssertTrue(unreachable)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    func testRejectionArrivingAfterWatchdogIsStillReachable() async throws {
        let client = HangingVerifyClient(hangs: false, error: NetworkError.unauthorized, delay: .milliseconds(300))
        let (engine, db) = try makeEngine(client: client)
        defer { db.close() }
        let probe = await engine.serverUnreachableProbe(Self.uploadConfig(), watchdogTimeout: .milliseconds(100))
        let unreachable = await probe()
        XCTAssertFalse(unreachable)
    }

    func testAnsweringServerIsReachable() async throws {
        let (engine, db) = try makeEngine(client: HangingVerifyClient(hangs: false))
        defer { db.close() }
        let probe = await engine.serverUnreachableProbe(Self.uploadConfig(), watchdogTimeout: .milliseconds(100))
        let unreachable = await probe()
        XCTAssertFalse(unreachable)
    }

    func testServerRejectionIsReachable() async throws {
        let (engine, db) = try makeEngine(client: HangingVerifyClient(hangs: false, error: NetworkError.unauthorized))
        defer { db.close() }
        let probe = await engine.serverUnreachableProbe(Self.uploadConfig(), watchdogTimeout: .milliseconds(100))
        let unreachable = await probe()
        XCTAssertFalse(unreachable)
    }

    func testRefusedConnectionIsUnreachable() async throws {
        let (engine, db) = try makeEngine(
            client: HangingVerifyClient(hangs: false, error: URLError(.cannotConnectToHost)))
        defer { db.close() }
        let probe = await engine.serverUnreachableProbe(Self.uploadConfig(), watchdogTimeout: .milliseconds(100))
        let unreachable = await probe()
        XCTAssertTrue(unreachable)
    }

    private func makeEngine(client: any PaperlessUploading) throws -> (SyncEngine, DatabaseManager) {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let engine = SyncEngine(
            client: client, syncRepo: CompositeSyncRepository(dbManager: db),
            cacheRepo: CacheRepository(dbManager: db), isOpenProvider: { true }, notifier: RecordingNotifier(),
            runtimeConfigProvider: FixedRuntimeConfig(config: Self.config()), progressReporter: SilentProgressReporter()
        )
        return (engine, db)
    }

    private static func uploadConfig() -> UploadConfig {
        UploadConfig(
            paperlessURL: "https://example.com", apiToken: "token", username: "", password: "",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:], folderTagRules: [:],
            filenameTagRules: [:], filenameCorrespondentRules: [:], documentTypeRules: [:],
            postUploadAction: PostUploadAction.keep.rawValue, archiveFolderPath: "", extraHeaders: [:]
        )
    }

    private static func config() -> SyncRuntimeConfig {
        SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 2, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: uploadConfig(), watchPaths: [], exclusionRules: ExclusionRules(),
            networkShouldPause: false, maxConcurrentUploads: 1, enableHashDedup: false,
            enableServerSideDedup: false, correspondentMappings: [:], notificationsEnabled: false,
            notificationMode: "both", pauseOnLowPowerMode: false, pauseOnBattery: false,
            isLowPowerMode: false, isOnBattery: false
        )
    }
}

/// `verifyServerIdentity` either hangs until cancelled (throwing `URLError(.cancelled)` like URLSession) or throws `error`.
private struct HangingVerifyClient: PaperlessUploading {
    var hangs = true
    var error: Error?
    var delay: Duration = .zero

    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {
        if hangs {
            do { try await Task.sleep(for: .seconds(60)) } catch { throw URLError(.cancelled) }
        }
        if delay > .zero { await Task.detached { try? await Task.sleep(for: self.delay) }.value }
        if let error { throw error }
    }
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    func fetchRemoteTags(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws -> [String: Int] {
        [:]
    }
    func computeSHA256(url: URL) throws -> String { "" }
    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool { false }
    func findDocumentByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> (exists: Bool, documentID: Int?) { (false, nil) }
    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState { .unknown }
    func upload(
        filePath: String, routing: SyncRoutingDecision, uploadConfig: UploadConfig, timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt { throw URLError(.cannotConnectToHost) }
}
