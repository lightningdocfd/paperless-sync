// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Synchronization
import XCTest

@testable import PaperlessSyncCore

/// Returns `first` once, then `later`: rules applied while a batch waits on the server.
private final class ChangingConfigProvider: SyncRuntimeConfigProviding {
    private let calls = Mutex(0)
    let first: SyncRuntimeConfig
    let later: SyncRuntimeConfig

    init(first: SyncRuntimeConfig, later: SyncRuntimeConfig) {
        self.first = first
        self.later = later
    }

    func currentSyncRuntimeConfig() async -> SyncRuntimeConfig {
        let call = calls.withLock { count in
            count += 1
            return count
        }
        return call == 1 ? first : later
    }
}

final class UploadRulesRegressionTests: XCTestCase {
    private var database: DatabaseManager!
    private var repo: CompositeSyncRepository!
    private var dir: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-rules-\(UUID().uuidString)").resolvingSymlinksInPath()
        dir = base.appendingPathComponent("watched")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        database = DatabaseManager(path: base.appendingPathComponent("queue.db").path)
        try database.open()
        repo = CompositeSyncRepository(dbManager: database)
    }

    override func tearDownWithError() throws {
        database.close()
        try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    }

    private let pdf = [UInt8]("%PDF-1.4 rules test".utf8)
    private let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, 0x4A, 0x46, 0x49, 0x46, 0, 1]
    private let pdfOnly = ExclusionRules(categories: Set(ExclusionCategory.allCases).subtracting([.pdf]))

    private func write(_ bytes: [UInt8], _ name: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: url.path)
        return url.path
    }

    private func evaluator(_ rules: ExclusionRules) -> ExclusionEvaluator {
        ExclusionEvaluator(rules: rules, watchRoots: [dir.path])
    }

    private func row() throws -> QueueItem { try XCTUnwrap(try repo.getHistory(limit: 10).first) }

    // MARK: - The kind sent must be switched on

    func testAFileSentAsAKindThatIsOffIsSkipped() throws {
        let image = try write(jpeg, "scan.pdf")
        XCTAssertEqual(evaluator(pdfOnly).reason(forLocalFile: image), .category(.images))
        XCTAssertNil(evaluator(ExclusionRules()).reason(forLocalFile: image))
        // Text and zip-based names are never second-guessed from contents that say nothing.
        let text = try write([UInt8]("BM notes, PK".utf8), "notes.docx")
        XCTAssertNil(evaluator(ExclusionRules(categories: [.text, .images])).reason(forLocalFile: text))
    }

    func testThePreviewAgreesAboutAMisnamedFile() throws {
        let image = try write(jpeg, "scan.pdf")
        let facts = ExclusionScanFacts.gather(
            ExclusionCandidates(files: [image], newest: [image: Date()]), repository: repo,
            limits: ExclusionScanLimits(cutoff: nil))
        let result = ExclusionTester.compare(
            current: ExclusionRules(), proposed: pdfOnly, files: [image], roots: [dir.path], facts: facts)
        XCTAssertEqual(result.newlyExcluded.map(\.reason), [.category(.images)])
    }

    // MARK: - Older builds

    @MainActor
    func testChoicesAnOlderBuildDropsSurviveARoundTrip() throws {
        let suite = "com.paperlesssync.macos.tests.roundtrip.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func settings() -> SyncSettings { SyncSettings(permissionManager: PermissionManager(), defaults: defaults) }
        let first = settings()
        first.setCategory(.pdf, enabled: true)
        first.setCategory(.otherTypes, enabled: true)
        first.setCategory(.email, enabled: false)
        try saveFromOldBuild(["images", "archives", "audioVideo"], in: defaults)

        let upgraded = settings()
        XCTAssertEqual(upgraded.exclusionRules.categories, [.images, .archives, .audioVideo, .pdf, .otherTypes])

        upgraded.setCategory(.pdf, enabled: false)
        XCTAssertFalse(settings().exclusionRules.categories.contains(.pdf))
        try saveFromOldBuild(["archives", "audioVideo"], in: defaults)
        XCTAssertFalse(settings().exclusionRules.categories.contains(.pdf), "turning PDF back on did not stick")
        XCTAssertTrue(settings().exclusionRules.categories.contains(.otherTypes))
    }

    @MainActor
    func testArchivesAndAudioVideoKeepTheirSwitchesThroughAnOlderBuild() throws {
        let suite = "com.paperlesssync.macos.tests.roundtrip.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func settings() -> SyncSettings { SyncSettings(permissionManager: PermissionManager(), defaults: defaults) }

        let first = settings()
        first.setCategory(.archives, enabled: false)
        first.setCategory(.audioVideo, enabled: false)
        // 1.0.3 knows both, so it writes them back as it found them: absent.
        try saveFromOldBuild(["systemFiles"], in: defaults)
        XCTAssertEqual(settings().exclusionRules.categories, [.systemFiles, .email])

        // Turned off again in 1.0.3, which must win over the newer build's earlier choice.
        try saveFromOldBuild(["systemFiles", "archives"], in: defaults)
        XCTAssertEqual(settings().exclusionRules.categories, [.systemFiles, .archives, .email])
    }

    /// What 1.0.3 writes: only the categories it knows, and no version.
    private func saveFromOldBuild(_ categories: [String], in defaults: UserDefaults) throws {
        let blob: [String: Any] = ["categories": categories, "customRules": [Any]()]
        defaults.set(try JSONSerialization.data(withJSONObject: blob), forKey: SyncSettings.Keys.exclusionRules)
    }

    // MARK: - Rules applied while a batch waits

    func testABatchUsesTheRulesInForceAfterItsWaits() async throws {
        let path = try write(pdf, "a.pdf")
        _ = try repo.addFile(path, fileSize: Int64(pdf.count))
        let client = MockUploadClient()
        let engine = SyncEngine(
            client: client, syncRepo: repo, cacheRepo: CacheRepository(dbManager: database), isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: ChangingConfigProvider(
                first: makeTestRuntimeConfig(watchPaths: [dir.path]),
                later: makeTestRuntimeConfig(watchPaths: [dir.path], exclusionRules: ExclusionRules(categories: [.pdf]))),
            progressReporter: MockProgressReporter())

        await engine.runOneBatchForTesting()

        let uploaded = await client.uploadedPaths
        XCTAssertEqual(uploaded, [])
        XCTAssertEqual(try row().status, .skipped)
    }

    // MARK: - Downloaded cloud files whose kind is off

    func testAScanKeepsTheDeferralOfACloudFileWhoseKindIsOff() async throws {
        // The scanner lists the /private form of the temporary folder, so the deferral is recorded under it.
        let written = try write(pdf, "cloudscan")
        let path = try XCTUnwrap(realpath(written, nil).map { String(cString: $0) })
        let deferred = DeferredPlaceholders(fileURL: nil)
        deferred.add(path)
        let scanner = FileScanner(placeholders: CloudPlaceholderGate(isDataless: { _ in false }, deferred: deferred))
        func scan(_ rules: ExclusionRules) async {
            await scanner.scanDirectory(
                path: dir, exclusions: evaluator(rules), initialStatus: .pending,
                threshold: Date().addingTimeInterval(60), repository: repo)
        }

        await scan(ExclusionRules(categories: [.pdf]))
        XCTAssertTrue(deferred.contains(path))

        await scan(ExclusionRules())
        XCTAssertEqual(try row().status, .pending, "turning PDF on must pick the file up despite the cutoff")
        XCTAssertFalse(deferred.contains(path))
    }

    func testAnEventKeepsTheDeferralOfACloudFileWhoseKindIsOff() async throws {
        let path = try write(pdf, "cloudevent")
        let deferred = DeferredPlaceholders(fileURL: nil)
        deferred.add(path)
        let intake = FileEventIntake(
            syncRepo: repo, settleDelay: .milliseconds(20), confirmDelay: .milliseconds(20),
            unstableRetryDelay: .milliseconds(50), minimumQuietPeriod: 0,
            placeholders: CloudPlaceholderGate(isDataless: { _ in false }, deferred: deferred))

        intake.submit(path: path, exclusions: evaluator(ExclusionRules(categories: [.pdf])))
        let deadline = Date().addingTimeInterval(8)
        while intake.hasUncommittedEvents, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }

        XCTAssertFalse(intake.hasUncommittedEvents)
        XCTAssertTrue(deferred.contains(path))
    }

    // MARK: - Preview of a retrying file

    func testThePreviewDoesNotCountARetryingFileAsOldAndUnqueued() throws {
        let path = try write(pdf, "retry.pdf")
        _ = try repo.addFile(path, fileSize: Int64(pdf.count))
        try repo.markUploadAttempted(id: row().id, device: nil, inode: nil)
        try repo.setStatus(id: row().id, status: .pending, error: "HTTP 500", nextRetry: nil, incrementRetry: true)
        let facts = ExclusionScanFacts.gather(
            ExclusionCandidates(files: [path], newest: [path: .distantPast]), repository: repo,
            limits: ExclusionScanLimits(cutoff: Date()))
        XCTAssertFalse(facts.older.contains(path))
    }

    // MARK: - Content detection

    func testATIFFWithAnUnusualExtensionIsUploadable() {
        let header: [UInt8] = [0x49, 0x49, 0x2A, 0, 8, 0, 0, 0, 0, 0, 0, 0]
        XCTAssertEqual(UploadTypeDetector.verdict(header: header, pathExtension: "scanblob"), .supported(mimeType: "image/tiff"))
        for raw in ["dng", "cr2", "nef", "arw", "orf", "rw2", "pef"] {
            XCTAssertEqual(UploadTypeDetector.verdict(header: header, pathExtension: raw), .unsupported, raw)
        }
    }

    func testAWindowsExecutableNamedAsTextIsRefused() {
        let program: [UInt8] = [0x4D, 0x5A, 0x90, 0, 3, 0, 0, 0, 4, 0, 0, 0]
        for ext in ["csv", "txt", "md"] {
            XCTAssertEqual(
                UploadTypeDetector.verdict(header: program, pathExtension: ext), .executable(label: "Windows Executable"), ext)
        }
        XCTAssertEqual(
            UploadTypeDetector.verdict(header: Array("MZ Code,Name".utf8), pathExtension: "csv"), .supported(mimeType: "text/csv"))
    }

    // MARK: - Reopened legacy rows

    func testAReopenedRuleSkipWithNoStoredTimeCountsAsAdded() throws {
        let path = dir.appendingPathComponent("legacy.pdf").path
        _ = try repo.addFilesWithStatus([ScannedFile(
            path: path, size: 5, status: .skipped, hash: nil, mtime: nil,
            skippedReason: ExclusionReason.skippedPrefix + "PDF turned off")], bypassDebounce: true)
        let added = try repo.addFilesWithStatus(
            [ScannedFile(path: path, size: 5, status: .pending, hash: nil, mtime: 100, skippedReason: nil)], bypassDebounce: true)
        XCTAssertEqual(try row().status, .pending)
        XCTAssertEqual(added, 1)
    }

    func testAnEventThatReopensARuleSkipWithNoStoredTimeReportsAChange() throws {
        let path = try write(pdf, "legacy.pdf")
        _ = try repo.addFilesWithStatus([ScannedFile(
            path: path, size: Int64(pdf.count), status: .skipped, hash: nil, mtime: nil,
            skippedReason: ExclusionReason.skippedPrefix + "PDF turned off")], bypassDebounce: true)
        XCTAssertTrue(try repo.addFile(path, fileSize: Int64(pdf.count)))
    }
}
