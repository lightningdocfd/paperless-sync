// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct EngineStartupManifestTests {
    private func makeEngine(db: DatabaseManager, provider: any SyncRuntimeConfigProviding) -> (SyncEngine, CacheRepository) {
        let cache = CacheRepository(dbManager: db)
        let engine = SyncEngine(
            client: MockUploadClient(), syncRepo: CompositeSyncRepository(dbManager: db), cacheRepo: cache,
            isOpenProvider: { [db] in db.isOpen }, notifier: MockNotifier(),
            runtimeConfigProvider: provider, progressReporter: MockProgressReporter())
        return (engine, cache)
    }

    @Test func manifestSourceIsReadOnceTheDatabaseIsOpen() async throws {
        let db = DatabaseManager(path: IsolatedRuntime.temporaryDatabasePath())
        let (engine, cache) = makeEngine(db: db, provider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig()))
        try db.open()
        try cache.replaceRemoteManifest(checksums: ["abc": 1], sourceURL: ManifestSource.identifier(for: "https://old.example.com"))

        let loop = Task { await engine.start() }
        try await Task.sleep(for: .milliseconds(300))
        await engine.shutdown()
        await loop.value

        #expect(await engine.lastSnapshotURL == ManifestSource.identifier(for: "https://old.example.com"))
        #expect(cache.isChecksumRemote("abc"))
    }

    @Test func manifestWithoutASourceIsClearedAtStart() async throws {
        let db = DatabaseManager(path: IsolatedRuntime.temporaryDatabasePath())
        let (engine, cache) = makeEngine(db: db, provider: MockRuntimeConfigProvider(config: makeTestRuntimeConfig()))
        try db.open()
        try cache.replaceRemoteManifest(checksums: ["abc": 1])

        let loop = Task { await engine.start() }
        try await Task.sleep(for: .milliseconds(300))
        await engine.shutdown()
        await loop.value

        #expect(cache.isChecksumRemote("abc") == false)
    }
}
