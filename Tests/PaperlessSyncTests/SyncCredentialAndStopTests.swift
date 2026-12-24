// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import os
import Testing

@testable import PaperlessSyncCore

/// Credentials reach every client lookup, and `SyncEngine.stop()` waits for the batch body.
struct SyncCredentialAndStopTests {
    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    @Test func findDocumentByHashRefreshesExpiredTokenWithCredentials() async throws {
        let lookups = SequencedResponses([
            LoopbackTestServer.json(#"{"detail":"Invalid token."}"#, status: 401),
            LoopbackTestServer.json(#"{"count":1,"results":[{"id":42,"versions":[{"id":42,"checksum":"abc"}]}]}"#)
        ])
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"token":"fresh"}"#)),
            LoopbackRoute(method: "GET", pathPrefix: "/api/documents/", responseProvider: { lookups.next() })
        ])
        server.start()
        defer { server.stop() }

        let client: any PaperlessUploading = PaperlessClient(tokenStore: NoOpTokenStore())
        let base = try #require(URL(string: server.baseURLString))
        let found = try await client.findDocumentByHash(
            hash: "abc", baseURL: base, credentials: PaperlessCredentials(apiToken: "stale", username: "u", password: "p"),
            extraHeaders: [:]
        )

        #expect(found.exists)
        #expect(found.documentID == 42)
        let auth = server.requests(matching: { $0.path.hasPrefix("/api/documents/") }).map { $0.header("Authorization") }
        #expect(auth == ["Token stale", "Token fresh"])
    }

    @Test func stopWaitsForTheRunningBatchBody() async {
        let provider = GateProvider(config: makeTestRuntimeConfig())
        let engine = makeEngine(provider)
        let loop = Task { await engine.start() }
        #expect(await waitFor { await provider.entries == 1 })

        let releaser = Task {
            try? await Task.sleep(for: .milliseconds(200))
            await provider.release()
        }
        await engine.stop()
        let gateWasReleased = await provider.isReleased
        await releaser.value
        #expect(gateWasReleased, "stop() returned while the batch body was still gated")
        #expect(await engine.isRunning == false)
        loop.cancel()
        await loop.value
    }

    @Test func stopDoesNotWaitOnALoopStartedAfterIt() async {
        for round in 0..<3 {
            let provider = GateProvider(config: makeTestRuntimeConfig())
            let engine = makeEngine(provider)
            let first = Task { await engine.start() }
            #expect(await waitFor { await provider.entries == 1 })

            let stopTask = Task { await engine.stop() }
            let second = Task { await engine.start() }
            for _ in 0..<(round % 5) { await Task.yield() }
            await provider.release()

            let stopFinished = await withTaskGroup(of: Bool.self) { group in
                group.addTask { await stopTask.value; return true }
                group.addTask { try? await Task.sleep(for: .seconds(12)); return false }
                let finished = await group.next() ?? false
                group.cancelAll()
                return finished
            }
            #expect(stopFinished, "round \(round): stop() must return once the old body exits")
            first.cancel()
            second.cancel()
            await engine.stop()
            if !stopFinished { return }
        }
    }

    @Test func stopCalledFromInsideTheLoopDoesNotDeadlock() async {
        let box = EngineBox()
        let provider = GateProvider(config: makeTestRuntimeConfig(), onEntry: { await box.engine?.stop() })
        await provider.release()
        let engine = makeEngine(provider)
        await box.set(engine)
        let loop = Task { await engine.start() }
        #expect(await waitFor { await provider.entries >= 1 })
        #expect(await waitFor { await engine.isRunning == false })
        loop.cancel()
        await loop.value
    }

    @Test func lateStartAfterShutdownDoesNotRunUntilRearmed() async {
        let provider = GateProvider(config: makeTestRuntimeConfig())
        await provider.release()
        let engine = makeEngine(provider)
        await engine.shutdown()

        let late = Task { await engine.start() }
        try? await Task.sleep(for: .milliseconds(300))
        #expect(await provider.entries == 0, "a start() after shutdown must not run a batch")
        #expect(await engine.isRunning == false)
        late.cancel()
        await late.value

        await engine.rearm()
        let loop = Task { await engine.start() }
        #expect(await waitFor { await provider.entries >= 1 })
        #expect(await engine.isRunning)
        await engine.shutdown()
        loop.cancel()
        await loop.value
    }

    @Test func stopWithNoLoopReturnsImmediately() async {
        let engine = makeEngine(GateProvider(config: makeTestRuntimeConfig()))
        await engine.stop()
        #expect(await engine.isRunning == false)
    }

    // MARK: - Helpers

    private func makeEngine(_ provider: any SyncRuntimeConfigProviding) -> SyncEngine {
        let queue = MockQueueRepository()
        return SyncEngine(
            client: MockUploadClient(), syncRepo: queue, cacheRepo: queue, isOpenProvider: { true },
            notifier: MockNotifier(), runtimeConfigProvider: provider, progressReporter: MockProgressReporter()
        )
    }

    private func waitFor(_ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

private actor EngineBox {
    private(set) var engine: SyncEngine?
    func set(_ engine: SyncEngine) { self.engine = engine }
}

/// Config provider that parks callers until released and can run a hook on entry.
private actor GateProvider: SyncRuntimeConfigProviding {
    let config: SyncRuntimeConfig
    private let onEntry: (@Sendable () async -> Void)?
    private(set) var entries = 0
    private(set) var isReleased = false
    private var gated = true
    private var parked: [CheckedContinuation<Void, Never>] = []

    init(config: SyncRuntimeConfig, onEntry: (@Sendable () async -> Void)? = nil) {
        self.config = config
        self.onEntry = onEntry
    }

    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig {
        entries += 1
        await onEntry?()
        if gated { await withCheckedContinuation { parked.append($0) } }
        return config
    }

    func release() {
        gated = false
        isReleased = true
        parked.forEach { $0.resume() }
        parked = []
    }
}
