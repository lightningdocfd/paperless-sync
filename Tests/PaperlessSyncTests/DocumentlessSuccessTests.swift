// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// A consume task can report SUCCESS without a document (split or collated scans), which is no proof
/// the original was stored, so a move or trash action needs the checksum lookup to agree first.
final class DocumentlessSuccessTests: XCTestCase {
    private var root: URL!
    private var watch: URL!
    private var archive: URL!
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!
    private var config: SyncRuntimeConfig!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("documentless-\(UUID().uuidString)", isDirectory: true)
        watch = root.appendingPathComponent("watch", isDirectory: true)
        archive = root.appendingPathComponent("archive", isDirectory: true)
        try FileManager.default.createDirectory(at: watch, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        db = DatabaseManager(path: ":memory:")
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        db.close()
    }

    private func makeEngine(client: R3Client, action: PostUploadAction = .moveToArchive) -> SyncEngine {
        let upload = UploadConfig(
            paperlessURL: "https://example.com", apiToken: "token", username: "", password: "",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
            folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
            documentTypeRules: [:], postUploadAction: action.rawValue,
            archiveFolderPath: archive.path, extraHeaders: [:])
        config = SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 3, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: upload, watchPaths: [watch.path], exclusionRules: ExclusionRules(),
            networkShouldPause: false, maxConcurrentUploads: 1, enableHashDedup: false,
            enableServerSideDedup: false, correspondentMappings: [:], notificationsEnabled: false,
            notificationMode: "both", pauseOnLowPowerMode: false, pauseOnBattery: false,
            isLowPowerMode: false, isOnBattery: false)
        return SyncEngine(
            client: client, syncRepo: repo, cacheRepo: CacheRepository(dbManager: db), isOpenProvider: { true },
            notifier: SilentNotifier(), runtimeConfigProvider: FixedRuntimeConfig(config: config),
            progressReporter: SilentProgressReporter())
    }

    /// A parked row with no stored hash, as left when hash dedup is off.
    private func parkFile() throws -> (URL, Int64) {
        let url = watch.appendingPathComponent("scan.pdf")
        let data = Data("%PDF-1.4 split".utf8)
        try data.write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: url.path)
        _ = try repo.addFile(url.path, fileSize: Int64(data.count))
        let item = try XCTUnwrap(try repo.claimNextPendingBatch(debounce: 0, maxRetries: 3, limit: 1).first)
        try repo.setAwaitingConfirmation(id: item.id, taskID: "t1")
        return (url, item.id)
    }

    private func row(_ id: Int64) throws -> QueueItem {
        try XCTUnwrap(try repo.getHistory(limit: 50).first { $0.id == id })
    }

    private func settle(
        action: PostUploadAction = .moveToArchive, hash: Result<(exists: Bool, documentID: Int?), Error>
    ) async throws -> (URL, QueueItem) {
        let client = R3Client()
        await client.setTaskResult(.success(.success(documentID: nil)))
        await client.setHashResult(hash)
        let engine = makeEngine(client: client, action: action)
        let (url, id) = try parkFile()
        _ = await engine.processAwaitingConfirmations(syncCfg: config, notifMode: .both)
        return (url, try row(id))
    }

    func testUnmatchedChecksumKeepsTheOriginalAndSaysWhy() async throws {
        let (url, done) = try await settle(hash: .success((false, nil)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(done.status, .done)
        XCTAssertNil(done.taskID)
        XCTAssertEqual(done.lastError, SyncEngine.originalKeptReason)
    }

    func testMatchedChecksumRunsTheAction() async throws {
        let (url, done) = try await settle(hash: .success((true, 12)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(done.status, .done)
        XCTAssertEqual(done.documentID, 12)
    }

    func testFailedLookupStaysParked() async throws {
        let (url, parked) = try await settle(hash: .failure(NetworkError.invalidURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(parked.status, .awaitingConfirmation)
        XCTAssertEqual(parked.taskID, "t1")
        XCTAssertEqual(parked.retries, 0)
    }

    func testKeepActionNeedsNoLookup() async throws {
        let (_, done) = try await settle(action: .keep, hash: .failure(NetworkError.invalidURL))
        XCTAssertEqual(done.status, .done)
        XCTAssertNil(done.lastError)
    }

    func testRetryOfAnExpiredRowAlsoKeepsTheOriginal() async throws {
        let client = R3Client()
        await client.setTaskResult(.success(.success(documentID: nil)))
        let engine = makeEngine(client: client)
        let (url, id) = try parkFile()
        try repo.setStatus(id: id, status: .pending, error: nil, nextRetry: nil, incrementRetry: false)
        await engine.runOneBatchForTesting()
        let done = try row(id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(done.status, .done)
        XCTAssertEqual(done.lastError, SyncEngine.originalKeptReason)
        let uploads = await client.uploads
        XCTAssertEqual(uploads, 0)
    }
}
