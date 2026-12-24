import Foundation
import XCTest

@testable import PaperlessSyncCore

/// The cached manifest records a hash of its server, never the configured URL (which can carry credentials).
final class ManifestSourceMarkerTests: XCTestCase {
    private func openCache() throws -> (DatabaseManager, CacheRepository) {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        return (db, CacheRepository(dbManager: db))
    }

    private func makeEngine(cache: CacheRepository, db: DatabaseManager) -> SyncEngine {
        SyncEngine(
            client: ReceiptClient(receipt: .unverified("x")), syncRepo: CompositeSyncRepository(dbManager: db),
            cacheRepo: cache, isOpenProvider: { true }, notifier: SilentNotifier(),
            runtimeConfigProvider: FixedRuntimeConfig(config: Self.config(url: "https://paperless.example.com")),
            progressReporter: SilentProgressReporter()
        )
    }

    private static func config(url: String) -> SyncRuntimeConfig {
        SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 3, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: UploadConfig(
                paperlessURL: url, apiToken: "t", username: "", password: "",
                applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:], folderTagRules: [:],
                filenameTagRules: [:], filenameCorrespondentRules: [:], documentTypeRules: [:],
                postUploadAction: "keep", archiveFolderPath: "", extraHeaders: [:]
            ),
            watchPaths: [], exclusionRules: ExclusionRules(), networkShouldPause: false, maxConcurrentUploads: 1,
            enableHashDedup: false, enableServerSideDedup: false, correspondentMappings: [:],
            notificationsEnabled: false, notificationMode: "both", pauseOnLowPowerMode: false,
            pauseOnBattery: false, isLowPowerMode: false, isOnBattery: false
        )
    }

    func testIdentifierIsAStableHashWithoutCredentialsQueryOrCase() {
        let plain = ManifestSource.identifier(for: "https://paperless.example.com/")
        let noisy = ManifestSource.identifier(for: " HTTPS://alice:secret@Paperless.Example.com/?token=abc#frag")
        XCTAssertEqual(plain, noisy)
        XCTAssertEqual(plain.count, 64)
        XCTAssertTrue(plain.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        XCTAssertNotEqual(plain, ManifestSource.identifier(for: "https://paperless.example.com:8443/"))
        XCTAssertNotEqual(plain, ManifestSource.identifier(for: "https://paperless.example.com/sub"))
        XCTAssertNotEqual(plain, ManifestSource.identifier(for: "http://paperless.example.com/"))
        XCTAssertFalse(plain.contains("secret"))
    }

    func testPathCaseAndPercentEncodingAreKept() {
        XCTAssertNotEqual(
            ManifestSource.identifier(for: "https://h.example/Paperless"), ManifestSource.identifier(for: "https://h.example/paperless"))
        XCTAssertNotEqual(
            ManifestSource.identifier(for: "https://h.example/a%2Fb"), ManifestSource.identifier(for: "https://h.example/a/b"))
        XCTAssertEqual(
            ManifestSource.identifier(for: "HTTPS://H.Example/Sub/"), ManifestSource.identifier(for: "https://h.example/Sub"))
    }

    func testIdentifierRecognisesItselfButNotARawURL() {
        XCTAssertTrue(ManifestSource.isIdentifier(ManifestSource.identifier(for: "https://a.example")))
        XCTAssertFalse(ManifestSource.isIdentifier("https://alice:secret@a.example"))
    }

    func testSnapshotRefreshStoresTheHashNotTheURL() async throws {
        let (db, cache) = try openCache()
        defer { db.close() }
        let engine = makeEngine(cache: cache, db: db)
        let raw = "https://alice:secret@paperless.example.com/"
        let upload = Self.config(url: raw).uploadConfig

        try await engine.refreshSnapshot(uploadCfg: upload)

        let stored = try XCTUnwrap(cache.remoteManifestSourceURL())
        XCTAssertEqual(stored, ManifestSource.identifier(for: raw))
        XCTAssertFalse(stored.contains("secret"))
        XCTAssertFalse(stored.contains("paperless"))
    }

    func testLegacyRawMarkerIsPurgedAtStartup() async throws {
        let (db, cache) = try openCache()
        defer { db.close() }
        try cache.replaceRemoteManifest(checksums: ["abc": 1], sourceURL: "https://alice:secret@paperless.example.com/")

        let engine = makeEngine(cache: cache, db: db)

        XCTAssertNil(cache.remoteManifestSourceURL(), "the raw marker must be overwritten, not kept")
        XCTAssertFalse(cache.isChecksumRemote("abc"), "a manifest of unknown origin must not drive dedup")
        let loaded = await engine.lastSnapshotURL
        XCTAssertNil(loaded)
    }

    func testHashedMarkerIsAdoptedAtStartup() async throws {
        let (db, cache) = try openCache()
        defer { db.close() }
        let marker = ManifestSource.identifier(for: "https://paperless.example.com")
        try cache.replaceRemoteManifest(checksums: ["abc": 1], sourceURL: marker)

        let engine = makeEngine(cache: cache, db: db)

        let loaded = await engine.lastSnapshotURL
        XCTAssertEqual(loaded, marker)
        XCTAssertTrue(cache.isChecksumRemote("abc"))
    }
}
