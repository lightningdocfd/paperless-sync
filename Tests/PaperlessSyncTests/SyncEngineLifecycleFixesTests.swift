// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import os
@testable import PaperlessSyncCore
import XCTest

/// Cache stand-in that records manifest writes and answers dedup from its current contents.
private final class ManifestCache: @unchecked Sendable, CacheRepositoryProtocol {
    private let lock = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    var checksums: Set<String> { lock.withLock { $0 } }
    func replaceRemoteManifest(checksums: [String: Int]) throws { lock.withLock { $0 = Set(checksums.keys) } }
    func isChecksumRemote(_ checksum: String) -> Bool { lock.withLock { $0.contains(checksum) } }
    func upsertTagCache(tags: [String: Int]) throws {}
}

/// Runtime-config provider that counts concurrent callers and parks them until released.
private actor GatedConfigProvider: SyncRuntimeConfigProviding {
    let config: SyncRuntimeConfig
    private(set) var entries = 0
    private(set) var concurrent = 0
    private(set) var maxConcurrent = 0
    private var gated = true
    private var parked: [CheckedContinuation<Void, Never>] = []

    init(config: SyncRuntimeConfig) { self.config = config }

    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig {
        entries += 1
        concurrent += 1
        maxConcurrent = max(maxConcurrent, concurrent)
        if gated { await withCheckedContinuation { parked.append($0) } }
        concurrent -= 1
        return config
    }

    func release() {
        gated = false
        parked.forEach { $0.resume() }
        parked = []
    }
}

final class SyncEngineLifecycleFixesTests: XCTestCase {
    private func makeEngine(
        queue: MockQueueRepository = MockQueueRepository(),
        cache: (any CacheRepositoryProtocol)? = nil,
        client: MockUploadClient = MockUploadClient(),
        provider: any SyncRuntimeConfigProviding
    ) -> SyncEngine {
        SyncEngine(
            client: client, syncRepo: queue, cacheRepo: cache ?? queue,
            isOpenProvider: { true }, notifier: MockNotifier(),
            runtimeConfigProvider: provider, progressReporter: MockProgressReporter()
        )
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    // MARK: C1

    func testCancelledStartLeavesTheEngineRestartable() async {
        let provider = GatedConfigProvider(config: makeTestRuntimeConfig())
        let engine = makeEngine(provider: provider)

        let first = Task { await engine.start() }
        let entered = await waitUntil { await provider.entries == 1 }
        XCTAssertTrue(entered)
        first.cancel()
        await provider.release()
        await first.value

        let isRunning = await engine.isRunning
        XCTAssertFalse(isRunning, "a loop that exits on cancellation must clear isRunning")

        let second = Task { await engine.start() }
        let restarted = await waitUntil { await engine.isRunning }
        XCTAssertTrue(restarted, "start() after a cancelled loop must not be refused")
        await engine.stop()
        second.cancel()
        await second.value
    }

    func testStopThenImmediateStartNeverRunsTwoLoopsConcurrently() async {
        let provider = GatedConfigProvider(config: makeTestRuntimeConfig())
        let engine = makeEngine(provider: provider)

        let first = Task { await engine.start() }
        let entered = await waitUntil { await provider.entries == 1 }
        XCTAssertTrue(entered)

        let stopTask = Task { await engine.stop() }
        try? await Task.sleep(for: .milliseconds(50))
        let second = Task { await engine.start() }
        // Give a (buggy) second loop every chance to enter processBatch while the first is parked.
        try? await Task.sleep(for: .milliseconds(300))
        let entriesWhileFirstParked = await provider.entries
        let maxWhileParked = await provider.maxConcurrent
        XCTAssertEqual(entriesWhileFirstParked, 1, "the successor must wait for the stopped loop to finish")
        XCTAssertEqual(maxWhileParked, 1)
        await provider.release()
        await stopTask.value
        let resumed = await waitUntil { await provider.entries >= 2 }
        XCTAssertTrue(resumed, "the successor loop must run once the old one has exited")
        let maxOverall = await provider.maxConcurrent
        XCTAssertEqual(maxOverall, 1)
        let isRunning = await engine.isRunning
        XCTAssertTrue(isRunning)

        await engine.stop()
        first.cancel()
        second.cancel()
    }

    // MARK: H4

    func testServerSwitchWithFailingRefreshDropsTheOldServersChecksums() async throws {
        let cache = ManifestCache()
        let client = MockUploadClient()
        let provider = GatedConfigProvider(config: makeTestRuntimeConfig())
        let engine = makeEngine(cache: cache, client: client, provider: provider)

        let primary = makeTestRuntimeConfig(uploadConfig: makeTestUploadConfig(paperlessURL: "https://primary.example.com"))
        await engine.refreshSnapshotIfStale(syncCfg: primary)
        try cache.replaceRemoteManifest(checksums: ["old-server-hash": 1])
        XCTAssertTrue(cache.isChecksumRemote("old-server-hash"))

        await client.setManifestError(URLError(.cannotConnectToHost))
        let secondary = makeTestRuntimeConfig(uploadConfig: makeTestUploadConfig(paperlessURL: "https://secondary.example.com"))
        await engine.refreshSnapshotIfStale(syncCfg: secondary)

        XCTAssertFalse(
            cache.isChecksumRemote("old-server-hash"),
            "a failed refresh after a server switch must not leave the previous server's checksums in place"
        )

        // The retry on the next cycle must still fetch, even though the URL no longer differs.
        await client.setManifestError(nil)
        await engine.refreshSnapshotIfStale(syncCfg: secondary)
        let calls = await client.fetchRemoteManifestCalls.map(\.absoluteString)
        XCTAssertEqual(calls.last, "https://secondary.example.com")
        XCTAssertEqual(calls.count, 3)
    }
}
