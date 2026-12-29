// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import XCTest

/// The file-type switches where they meet the monitor, the queue and the upload step.
final class UploadTypePipelineTests: XCTestCase {
    private var root: URL!
    private var db: DatabaseManager!
    private var repo: CompositeSyncRepository!

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("upload-types-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: FileMonitor.canonicalRoots([dir.path])[0], isDirectory: true)
        db = DatabaseManager(path: ":memory:")
        try db.open()
        repo = CompositeSyncRepository(dbManager: db)
    }

    override func tearDownWithError() throws {
        db?.close()
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func write(_ name: String, _ contents: String) throws -> String {
        let file = root.appendingPathComponent(name)
        try Data(contents.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: file.path)
        return file.path
    }

    private func evaluator(_ categories: Set<ExclusionCategory>) -> ExclusionEvaluator {
        ExclusionEvaluator(rules: ExclusionRules(categories: categories), watchRoots: [root.path])
    }

    private func scan(_ categories: Set<ExclusionCategory>) async {
        await FileScanner(placeholders: CloudPlaceholderGate(deferred: DeferredPlaceholders(fileURL: nil))).scanDirectory(
            path: root, exclusions: evaluator(categories), initialStatus: .pending, threshold: nil, repository: repo)
    }

    private func makeEngine(_ client: MockUploadClient, rules: ExclusionRules) -> SyncEngine {
        let config = makeTestRuntimeConfig(watchPaths: [root.path], maxConcurrentUploads: 3, exclusionRules: rules)
        return SyncEngine(
            client: client, syncRepo: repo, cacheRepo: CacheRepository(dbManager: db), isOpenProvider: { true },
            notifier: MockNotifier(), runtimeConfigProvider: MockRuntimeConfigProvider(config: config),
            progressReporter: MockProgressReporter())
    }

    private func row(_ path: String) throws -> QueueItem? {
        try repo.getHistory(limit: 100).first { $0.filePath == path }
    }

    func testAScanQueuesOnlyFilesTheAppCanUpload() async throws {
        let names = ["a.pdf": "%PDF-1", "b.md": "# Note", "c.js": "let a", "d.zip": "PK", "Scan 14": "%PDF-1", "tool": "#!/bin/sh"]
        for (name, contents) in names { try write(name, contents) }

        await scan([])

        let queued = Set(try repo.getHistory(limit: 100).map { URL(fileURLWithPath: $0.filePath).lastPathComponent })
        XCTAssertEqual(queued, ["a.pdf", "b.md", "Scan 14"])
    }

    func testAnEventForAnUnsupportedFileIsResolvedWithoutQueueing() async throws {
        let intake = FileEventIntake(
            syncRepo: repo, settleDelay: .milliseconds(20), confirmDelay: .milliseconds(20),
            unstableRetryDelay: .milliseconds(50), minimumQuietPeriod: 0,
            placeholders: CloudPlaceholderGate(deferred: DeferredPlaceholders(fileURL: nil)))
        defer { intake.shutdown() }
        let script = try write("app.js", "let a = 1")
        let pdf = try write("Scan 14", "%PDF-1.7")
        for path in [script, pdf] { intake.submit(path: path, exclusions: evaluator([])) }
        for _ in 0..<160 {
            if try row(pdf) != nil, !intake.hasUncommittedEvents { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(try row(pdf))
        XCTAssertNil(try row(script))
        XCTAssertFalse(intake.hasUncommittedEvents, "a refused file must not be retried forever")
    }

    func testQueuedFilesOfASwitchedOffOrUnsupportedTypeAreSkippedBeforeUpload() async throws {
        let image = try write("a.jpg", "x")
        let script = try write("b.js", "let a")
        let pdf = try write("c.pdf", "%PDF-1.7")
        for path in [image, script, pdf] {
            _ = try repo.addFile(path, fileSize: Int64(try Data(contentsOf: URL(fileURLWithPath: path)).count))
        }
        let client = MockUploadClient()
        let engine = makeEngine(client, rules: ExclusionRules(categories: [.images]))

        await engine.runOneBatchForTesting()

        let uploaded = await client.uploadedPaths
        XCTAssertEqual(uploaded, [pdf])
        XCTAssertEqual(try row(image)?.skippedReason, "Excluded by rule: Images turned off")
        XCTAssertEqual(try row(script)?.skippedReason, "Excluded by rule: Unsupported file type")
        XCTAssertTrue(FileManager.default.fileExists(atPath: image), "a skipped original stays where it is")
    }

    func testSwitchingATypeBackOnRequeuesTheRowsTheRuleSkipped() async throws {
        let path = try write("a.docx", "word")
        await scan([])
        let id = try XCTUnwrap(try row(path)?.id)
        try repo.setSkipped(id: id, reason: ExclusionReason.skippedPrefix + "Word Processing turned off")

        await scan([.wordProcessing])
        XCTAssertEqual(try row(path)?.status, .skipped, "still switched off")
        await scan([])
        XCTAssertEqual(try row(path)?.status, .pending)
        XCTAssertNil(try row(path)?.skippedReason)
    }

    func testARequeuedRowKeepsTheMarkThatItWasAlreadySent() async throws {
        let path = try write("a.docx", "word")
        await scan([])
        let id = try XCTUnwrap(try row(path)?.id)
        try repo.markUploadAttempted(id: id, device: nil, inode: nil)
        try repo.setSkipped(id: id, reason: ExclusionReason.skippedPrefix + "Word Processing turned off")

        await scan([])

        let requeued = try XCTUnwrap(try row(path))
        XCTAssertEqual(requeued.status, .pending)
        XCTAssertTrue(requeued.uploadAttempted)
    }

    func testARequeuedFileTheServerAlreadyHasIsNotSentAgain() async throws {
        let path = try write("a.docx", "word")
        await scan([])
        let id = try XCTUnwrap(try row(path)?.id)
        try repo.setFileHash(id: id, hash: ChecksumUtility.computeSHA256(path: path))
        try repo.markUploadAttempted(id: id, device: nil, inode: nil)
        try repo.setSkipped(id: id, reason: ExclusionReason.skippedPrefix + "Word Processing turned off")
        await scan([])
        let client = MockUploadClient()
        await client.setHashExistsRemotely(true)

        await makeEngine(client, rules: ExclusionRules()).runOneBatchForTesting()

        let checked = await client.recordedLiveHashChecks().count
        let uploaded = await client.uploadedPaths
        XCTAssertGreaterThan(checked, 0, "the server is asked first")
        XCTAssertEqual(uploaded, [])
    }

    func testOtherSkippedRowsAreNotRequeued() async throws {
        let refused = "Paperless Sync can't upload this file: its type is not supported, or its contents are a program."
        for (index, reason) in ["Duplicate", "File size 9MB exceeds 5MB limit", "History Cleared", refused].enumerated() {
            let path = try write("\(index).pdf", "%PDF-\(index)")
            await scan([])
            try repo.setSkipped(id: try XCTUnwrap(try row(path)?.id), reason: reason)
            await scan([])
            XCTAssertEqual(try row(path)?.status, .skipped, reason)
        }
    }

    func testAMarkdownFileAnOlderVersionRefusedIsQueuedAgain() async throws {
        let path = try write("a.md", "# Note")
        await scan([])
        let old = "Unsupported file type: Paperless-ngx rejects 'application/octet-stream'. Please check the file extension."
        try repo.setSkipped(id: try XCTUnwrap(try row(path)?.id), reason: old)
        _ = try repo.addFile(path, fileSize: 6)
        XCTAssertEqual(try row(path)?.status, .pending)
    }

    /// Fails if a new folder is judged by the file-type switches: its name has no known extension.
    @MainActor
    func testAFolderCreatedWhileOtherTypesIsOffIsScanned() async throws {
        let suite = TestDefaults.suiteName("upload-types")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let permissions = PermissionManager(defaults: defaults)
        permissions.accessibleFolders = [root]
        let settings = SyncSettings(permissionManager: permissions, defaults: defaults)
        settings.replaceExclusionRules(ExclusionRules(categories: UploadPreset.pdfOnly.skipped))
        let scanner = PathScanner()
        let monitor = FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: settings, syncRepo: MockQueueRepository(), permissionManager: permissions, fileScanner: scanner))
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        try await Task.sleep(for: .seconds(3)) // The stream's settle time, as in RenamedRootEndToEndTests.

        let folder = root.appendingPathComponent("Invoices", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for _ in 0..<600 {
            if scanner.paths.contains(folder.path) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(scanner.paths.contains(folder.path))
    }
}

/// Records which folders were scanned.
private final class PathScanner: FileScannerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var scanned: [String] = []
    var paths: [String] { lock.withLock { scanned } }

    // swiftlint:disable:next function_parameter_count
    func scanDirectory(
        path: URL, exclusions: ExclusionEvaluator, initialStatus: QueueStatus, threshold: Date?,
        repository: any SyncRepositoryProtocol, bypassDebounce: Bool, enableLocalHashDedup: Bool
    ) async { lock.withLock { scanned.append(path.path) } }
}
