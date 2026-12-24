// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// A client whose task verdicts and mid-flight file edits are scripted by the test.
private actor OutcomeScriptClient: PaperlessUploading {
    private var taskStates: [PaperlessTaskState]
    private(set) var uploadCount = 0
    private let receipt: UploadReceipt
    private let uploadError: Error?
    private nonisolated let afterHash: (@Sendable () -> Void)?

    init(
        taskStates: [PaperlessTaskState] = [],
        receipt: UploadReceipt = .unverified("not polled", taskID: "task-1"),
        uploadError: Error? = nil,
        afterHash: (@Sendable () -> Void)? = nil
    ) {
        self.taskStates = taskStates
        self.receipt = receipt
        self.uploadError = uploadError
        self.afterHash = afterHash
    }

    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState {
        taskStates.isEmpty ? .unknown : taskStates.removeFirst()
    }

    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {}
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    func fetchRemoteTags(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }

    nonisolated func computeSHA256(url: URL) throws -> String {
        let hash = try ChecksumUtility.computeSHA256(url: url)
        afterHash?()
        return hash
    }

    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool { false }

    func upload(
        filePath: String, routing: SyncRoutingDecision, uploadConfig: UploadConfig,
        timeout: TimeInterval?, progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt {
        uploadCount += 1
        if let uploadError { throw uploadError }
        return receipt
    }
}

private struct UnsupportedTypeError: LocalizedError {
    var errorDescription: String? { "Unsupported file type" }
}

final class ConfirmationAndDuplicateOutcomeTests: XCTestCase {
    private var db: DatabaseManager!
    private var syncRepo: CompositeSyncRepository!
    private var cacheRepo: CacheRepository!
    private var dbPath: String!
    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dbPath = IsolatedRuntime.temporaryDatabasePath()
        db = DatabaseManager(path: dbPath)
        try db.open()
        syncRepo = CompositeSyncRepository(dbManager: db)
        cacheRepo = CacheRepository(dbManager: db)
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("confirm-outcome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        db.close()
        try? FileManager.default.removeItem(atPath: dbPath)
        try? FileManager.default.removeItem(at: dir)
        db = nil
        syncRepo = nil
        cacheRepo = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func write(_ name: String, _ text: String, age: TimeInterval = -10) throws -> String {
        let path = dir.appendingPathComponent(name).path
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(age)], ofItemAtPath: path
        )
        return path
    }

    private func makeEngine(_ client: OutcomeScriptClient, action: PostUploadAction = .keep, hashDedup: Bool = false) -> SyncEngine {
        let upload = makeTestUploadConfig(postUploadAction: action.rawValue)
        let config = makeTestRuntimeConfig(
            uploadConfig: upload, watchPaths: [dir.path], maxRetries: 3, enableHashDedup: hashDedup
        )
        return SyncEngine(
            client: client, syncRepo: syncRepo, cacheRepo: cacheRepo, isOpenProvider: { true },
            notifier: MockNotifier(), runtimeConfigProvider: MockRuntimeConfigProvider(config: config),
            progressReporter: MockProgressReporter()
        )
    }

    private func row(_ path: String) throws -> QueueItem {
        try XCTUnwrap(syncRepo.getHistory(limit: 100).first { $0.filePath == path })
    }

    private func queueRow(path: String, text: String) throws -> QueueItem {
        _ = try syncRepo.addFile(path, fileSize: Int64(text.utf8.count), initialStatus: .pending)
        return try row(path)
    }

    private func parked(path: String, text: String, taskID: String? = "task-1") throws -> QueueItem {
        let item = try queueRow(path: path, text: text)
        if let taskID { try syncRepo.setAwaitingConfirmation(id: item.id, taskID: taskID) }
        return try row(path)
    }

    private func exec(_ sql: String) throws {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
    }

    private func taskJSON(taskID: String, body: String) -> Data {
        Data("[{\"task_id\":\"\(taskID)\",\"status\":\"FAILURE\",\(body)}]".utf8)
    }

    // MARK: - Task id comparison

    func testTaskStateMatchesAcrossCaseAndDashes() {
        let id = "abcdef12-3456-7890-abcd-ef1234567890"
        let json = "[{\"task_id\":\"\(id.uppercased())\",\"status\":\"SUCCESS\",\"result_data\":{\"document_id\":4}}]"
        XCTAssertEqual(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: id), .success(documentID: 4))
        let stripped = id.replacingOccurrences(of: "-", with: "")
        XCTAssertEqual(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: stripped), .success(documentID: 4))
    }

    func testTaskStateStillRejectsADifferentTask() {
        let json = "[{\"task_id\":\"abcdef12-3456-7890-abcd-ef1234567890\",\"status\":\"SUCCESS\"}]"
        let other = "00000000-3456-7890-abcd-ef1234567890"
        XCTAssertEqual(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: other), .unknown)
    }

    // MARK: - Duplicate verdict is structured

    func testDuplicateOfVerdictIsFlaggedAndOtherFailuresAreNot() {
        let dup = PaperlessTransport.parseTaskState(
            from: taskJSON(taskID: "t", body: "\"result_data\":{\"duplicate_of\":12}"), taskID: "t")
        XCTAssertTrue(dup.isDuplicateVerdict)
        let key = PaperlessTransport.parseTaskState(
            from: taskJSON(
                taskID: "t",
                body: "\"result_data\":{\"error_message\":\"duplicate key value violates unique constraint\"}"),
            taskID: "t")
        XCTAssertFalse(key.isDuplicateVerdict)
    }

    func testDatabaseErrorMentioningDuplicateRequeuesWithARetry() async throws {
        let path = try write("a.pdf", "alpha")
        let item = try parked(path: path, text: "alpha")
        let failure = PaperlessTransport.parseTaskState(
            from: taskJSON(
                taskID: "task-1",
                body: "\"result_data\":{\"error_message\":\"duplicate key value violates unique constraint\"}"),
            taskID: "task-1")
        let engine = makeEngine(OutcomeScriptClient(taskStates: [failure]))
        await engine.runOneBatchForTesting()
        let after = try row(path)
        XCTAssertEqual(after.id, item.id)
        XCTAssertEqual(after.status, .pending)
        XCTAssertEqual(after.retries, 1)
    }

    func testRealDuplicateVerdictSkipsAndKeepsTheFile() async throws {
        let path = try write("b.pdf", "bravo")
        _ = try parked(path: path, text: "bravo")
        let failure = PaperlessTransport.parseTaskState(
            from: taskJSON(taskID: "task-1", body: "\"result_data\":{\"duplicate_of\":12}"), taskID: "task-1")
        await makeEngine(OutcomeScriptClient(taskStates: [failure])).runOneBatchForTesting()
        let after = try row(path)
        XCTAssertEqual(after.status, .skipped)
        XCTAssertEqual(after.retries, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    // MARK: - Edit while parked, then a duplicate verdict

    func testEditWhileParkedThenDuplicateVerdictRequeuesInsteadOfSkipping() async throws {
        let path = try write("c.pdf", "charlie")
        _ = try parked(path: path, text: "charlie")
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("-edited".utf8))
        try handle.close()
        let failure = PaperlessTransport.parseTaskState(
            from: taskJSON(taskID: "task-1", body: "\"result_data\":{\"duplicate_of\":12}"), taskID: "task-1")
        await makeEngine(OutcomeScriptClient(taskStates: [failure]), action: .trash).runOneBatchForTesting()
        let after = try row(path)
        XCTAssertEqual(after.status, .pending, "the new content must still be uploaded")
        XCTAssertNil(after.taskID)
        XCTAssertEqual(after.fileSize, Int64("charlie-edited".utf8.count))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    // MARK: - Confirmed upload whose file cannot be read

    func testConfirmedSuccessWithDeletedSubfolderRecordsDoneWithDocumentID() async throws {
        let path = dir.appendingPathComponent("gone-sub", isDirectory: true).appendingPathComponent("d.pdf").path
        _ = try queueRow(path: path, text: "delta")
        let item = try row(path)
        try syncRepo.setAwaitingConfirmation(id: item.id, taskID: "task-1")
        await makeEngine(OutcomeScriptClient(taskStates: [.success(documentID: 9)]), action: .trash).runOneBatchForTesting()
        let after = try row(path)
        XCTAssertEqual(after.status, .done)
        XCTAssertEqual(after.documentID, 9)
    }

    func testConfirmedSuccessWithMissingWatchRootStaysParkedWithTheTaskID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("absent-root-\(UUID().uuidString)")
        let path = root.appendingPathComponent("d.pdf").path
        _ = try queueRow(path: path, text: "delta")
        let item = try row(path)
        try syncRepo.setAwaitingConfirmation(id: item.id, taskID: "task-1")
        let upload = makeTestUploadConfig(postUploadAction: PostUploadAction.trash.rawValue)
        let config = makeTestRuntimeConfig(uploadConfig: upload, watchPaths: [root.path], maxRetries: 3)
        let engine = SyncEngine(
            client: OutcomeScriptClient(taskStates: [.success(documentID: 9)]), syncRepo: syncRepo, cacheRepo: cacheRepo,
            isOpenProvider: { true }, notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: config), progressReporter: MockProgressReporter()
        )
        await engine.runOneBatchForTesting()
        let after = try row(path)
        XCTAssertEqual(after.status, .awaitingConfirmation)
        XCTAssertEqual(after.taskID, "task-1")
    }

    // MARK: - Every duplicate wording is recognised

    func testDuplicateWordingsInAnyFieldAreDuplicateVerdicts() {
        let bodies = [
            "\"result\":\"Not consuming x.pdf: It is a duplicate.\"",
            "\"result\":\"x.pdf: Not consuming x.pdf: It is a duplicate of y.pdf (#3)\"",
            "\"result\":\"Duplicate document detected\"",
            "\"result_data\":{\"error_message\":\"Not consuming x.pdf: It is a duplicate.\"}",
            "\"result_data\":{\"reason\":\"It is a duplicate of y.pdf\"}",
            "\"result_data\":{\"error_message\":\"Duplicate\"}",
            "\"duplicate_documents\":[3]"
        ]
        for body in bodies {
            let state = PaperlessTransport.parseTaskState(from: taskJSON(taskID: "t", body: body), taskID: "t")
            XCTAssertTrue(state.isDuplicateVerdict, "not recognised: \(body)")
        }
    }

    func testNonDuplicateFailuresWithSimilarWordsAreNotDuplicateVerdicts() {
        let bodies = [
            "\"result\":\"duplicate key value violates unique constraint\"",
            "\"result_data\":{\"reason\":\"duplicate key value violates unique constraint\"}",
            "\"result\":\"Error while consuming document\""
        ]
        for body in bodies {
            let state = PaperlessTransport.parseTaskState(from: taskJSON(taskID: "t", body: body), taskID: "t")
            XCTAssertFalse(state.isDuplicateVerdict, "wrongly a duplicate: \(body)")
        }
    }

    // MARK: - Hash window and swallowed writes

    func testFileHashWriteFailureFailsTheItemWithoutUploading() async throws {
        let path = try write("e.pdf", "echo")
        _ = try queueRow(path: path, text: "echo")
        try exec("CREATE TRIGGER block_hash BEFORE UPDATE OF file_hash ON queue BEGIN SELECT RAISE(ABORT, 'blocked'); END;")
        let client = OutcomeScriptClient(receipt: .unverified("x", taskID: nil))
        await makeEngine(client, hashDedup: true).runOneBatchForTesting()
        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0)
        let after = try row(path)
        XCTAssertNotEqual(after.status, .done)
        XCTAssertNotEqual(after.status, .skipped)
    }

    func testEditDuringHashingStoresNoHashAndDefersTheUpload() async throws {
        let path = try write("f.pdf", "foxtrot")
        _ = try queueRow(path: path, text: "foxtrot")
        let client = OutcomeScriptClient(
            receipt: .unverified("x", taskID: nil),
            afterHash: {
                guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) else { return }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data("-more".utf8))
                try? handle.close()
            }
        )
        await makeEngine(client, hashDedup: true).runOneBatchForTesting()
        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0)
        let after = try row(path)
        XCTAssertEqual(after.status, .pending)
        XCTAssertNil(after.fileHash, "a hash of the old bytes must not be recorded")
        XCTAssertEqual(after.fileSize, Int64("foxtrot-more".utf8.count))
    }

    func testStaleRowIdentityIsRefreshedBeforeUpload() async throws {
        let path = try write("g.pdf", "golf")
        _ = try queueRow(path: path, text: "golf")
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("-grown".utf8))
        try handle.close()
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: path
        )
        let client = OutcomeScriptClient(receipt: .unverified("x", taskID: nil))
        await makeEngine(client, action: .trash).runOneBatchForTesting()
        let uploads = await client.uploadCount
        XCTAssertEqual(uploads, 0, "the row identity no longer matches the file, so nothing is sent yet")
        let after = try row(path)
        XCTAssertEqual(after.status, .pending)
        XCTAssertEqual(after.fileSize, Int64("golf-grown".utf8.count))
    }

    func testFailedSkipWriteForUnsupportedTypeIsReportedAsFailure() async throws {
        let path = try write("h.bin", "hotel")
        let item = try queueRow(path: path, text: "hotel")
        try exec(
            "CREATE TRIGGER block_skip BEFORE UPDATE ON queue WHEN NEW.status = 'skipped' "
                + "BEGIN SELECT RAISE(ABORT, 'blocked'); END;")
        let engine = makeEngine(OutcomeScriptClient())
        let result = await engine.handleUploadError(
            UnsupportedTypeError(), item: item,
            notify: NotificationTarget(filename: "h.bin", mode: .both, enabled: false), maxRetries: 3
        )
        guard case .failed = result else {
            XCTFail("a skip that could not be recorded must not be reported as skipped, got \(result)")
            return
        }
    }

    // MARK: - Per-cycle URL log

    func testChangeOnlyLogGateAdmitsEachValueOnce() {
        let gate = ChangeOnlyLogGate()
        var admitted = 0
        for _ in 0..<50 where gate.shouldLog("https://a.example") { admitted += 1 }
        XCTAssertEqual(admitted, 1)
        XCTAssertTrue(gate.shouldLog("https://b.example"))
        XCTAssertTrue(gate.shouldLog("https://a.example"))
    }
}
