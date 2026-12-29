// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// A Pause that lands after a cycle has started must still keep that cycle from uploading.
final class PauseDuringCycleTests: XCTestCase {

    /// Paused between the loop's pause check and the claim.
    @MainActor
    func testPauseBeforeClaimUploadsNothing() async throws {
        let manifestFetches = try await assertNothingUploads(pausingDuring: .configRead)
        XCTAssertEqual(manifestFetches, 0, "no file is claimed while paused, so nothing asks for the manifest")
    }

    /// Paused while the exclusion rules are re-read, the last wait before uploads start.
    @MainActor
    func testPauseDuringRulesReadUploadsNothing() async throws {
        _ = try await assertNothingUploads(pausingDuring: .rulesRead)
    }

    /// Paused while the server's document list is being fetched, after the files were claimed.
    @MainActor
    func testPauseDuringManifestFetchUploadsNothingAndReleasesFiles() async throws {
        _ = try await assertNothingUploads(pausingDuring: .manifestFetch)
    }

    /// Released files must not wait out the debounce a second time.
    func testReleasedClaimsAreClaimableAtOnce() throws {
        let db = DatabaseManager(path: IsolatedRuntime.temporaryDatabasePath())
        try db.open()
        defer { db.close() }
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let file = ScannedFile(path: "/tmp/pausegap-release.pdf", size: 9, status: .pending, hash: nil)
        _ = try syncRepo.addFilesWithStatus([file], bypassDebounce: true)

        let claimed = try syncRepo.claimNextPendingBatch(debounce: 600, maxRetries: 3, limit: 6)
        try syncRepo.releaseClaims(ids: claimed.map(\.id), settledFor: 600)

        XCTAssertEqual(claimed.count, 1)
        XCTAssertEqual(try syncRepo.claimNextPendingBatch(debounce: 600, maxRetries: 3, limit: 6).count, 1)
    }

    private enum PausePoint { case configRead, manifestFetch, rulesRead }

    @MainActor
    /// Returns how many times the manifest was fetched while paused.
    private func assertNothingUploads(pausingDuring point: PausePoint) async throws -> Int {
        let fixture = LifecycleChurnStressTests()
        let db = DatabaseManager(path: IsolatedRuntime.temporaryDatabasePath())
        try db.open()
        defer { db.close() }
        let syncRepo = CompositeSyncRepository(dbManager: db)
        for file in try fixture.makeTempFiles(count: 6, prefix: "pausegap") {
            _ = try syncRepo.addFile(file.path, fileSize: 9, initialStatus: .pending)
        }
        let client = ChurnMockClient()
        let provider = HookedConfigProvider(config: fixture.makeRuntimeConfig(maxConcurrentUploads: 6))
        let engine = fixture.makeEngine(
            client: client, syncRepo: syncRepo, cacheRepo: CacheRepository(dbManager: db), runtimeConfigProvider: provider
        )
        let pause: @Sendable () async -> Void = { await engine.setPaused(true) }
        switch point {
        case .configRead: await provider.setHook(pause)
        case .manifestFetch: await client.setManifestHook(pause)
        case .rulesRead: await provider.setHook(pause, skippingReads: 1)
        }

        // Each call returns only when its cycle is over, so nothing here depends on timing.
        await engine.runOneBatchForTesting()

        let uploadsWhilePaused = await client.calls.count
        let fetchesWhilePaused = await client.manifestFetches
        XCTAssertEqual(uploadsWhilePaused, 0, "nothing may upload after Pause")
        XCTAssertEqual(try syncRepo.count(status: .pending), 6, "claimed files must go back to pending")

        await engine.setPaused(false)
        await engine.runOneBatchForTesting()

        let calls = await client.calls
        XCTAssertEqual(try syncRepo.count(status: .done), 6)
        XCTAssertEqual(calls.count, 6, "each file uploads exactly once after Resume")
        return fetchesWhilePaused
    }
}

/// Runs `hook` once, during a later config read.
private actor HookedConfigProvider: SyncRuntimeConfigProviding {
    private let config: SyncRuntimeConfig
    private var hook: (@Sendable () async -> Void)?
    init(config: SyncRuntimeConfig) { self.config = config }
    private var readsToSkip = 0
    func setHook(_ value: @escaping @Sendable () async -> Void, skippingReads: Int = 0) {
        hook = value
        readsToSkip = skippingReads
    }
    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig {
        if readsToSkip > 0 {
            readsToSkip -= 1
        } else if let run = hook {
            hook = nil
            await run()
        }
        return config
    }
}
