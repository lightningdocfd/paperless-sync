// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Opt-in end-to-end run against a real Paperless-ngx server, through the same code the app uses:
/// `PaperlessClient` → `SyncEngine` → queue → consume-task confirmation → post-upload action.
///
/// Skipped unless `PAPERLESSSYNC_E2E_BASE_URL` is set. Optional:
/// - `PAPERLESSSYNC_E2E_HEADERS` — JSON object of custom request headers, e.g. the header a reverse
///   proxy uses to let API clients past an SSO login (`{"X-Api-Token":"…"}`).
/// - `PAPERLESSSYNC_E2E_TOKEN` — Paperless API token (may be empty when the proxy authenticates).
/// - `PAPERLESSSYNC_E2E_TIMEOUT` — seconds to wait for the server's consume task (default 900; the
///   task queue on a small server can sit behind OCR or LLM-index jobs for many minutes).
///
/// Every document it creates is moved to the server's trash afterwards.
final class LiveServerE2ETests: XCTestCase {

    private struct Environment {
        let baseURL: URL
        let headers: [String: String]
        let token: String
        let timeout: TimeInterval

        static func load() throws -> Environment {
            let env = ProcessInfo.processInfo.environment
            guard let raw = env["PAPERLESSSYNC_E2E_BASE_URL"], let url = URL(string: raw) else {
                throw XCTSkip("PAPERLESSSYNC_E2E_BASE_URL not set; live server test skipped")
            }
            var headers: [String: String] = [:]
            if let json = env["PAPERLESSSYNC_E2E_HEADERS"], let data = json.data(using: .utf8) {
                headers = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
            }
            return Environment(
                baseURL: url,
                headers: headers,
                token: env["PAPERLESSSYNC_E2E_TOKEN"] ?? "",
                timeout: TimeInterval(env["PAPERLESSSYNC_E2E_TIMEOUT"] ?? "") ?? 900
            )
        }
    }

    private struct QueueRow {
        let status: String
        let taskID: String?
        let retries: Int
        let lastError: String?
    }

    private final class NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    private struct SilentNotifier: NotificationSending {
        func notifySuccess(filename: String, mode: NotificationMode, enabled: Bool) {}
        func notifyFailure(filename: String, error: String, mode: NotificationMode, enabled: Bool) {}
        func notifyDuplicate(filename: String, mode: NotificationMode, enabled: Bool) {}
    }

    private struct SilentProgress: SyncProgressReporting {
        func setSyncing(_ isSyncing: Bool) async {}
        func setUploadProgress(_ progress: UploadProgress?) async {}
        func setAuthPauseActive(_ active: Bool) async {}
        func setEngineStalled(_ stalled: Bool) async {}
    }

    private struct FixedConfig: SyncRuntimeConfigProviding {
        let config: SyncRuntimeConfig
        func currentSyncRuntimeConfig() async -> SyncRuntimeConfig { config }
    }

    private var environment: Environment!
    private var watchDirectory: URL!
    private var archiveDirectory: URL!
    private var manager: DatabaseManager!
    private var repository: CompositeSyncRepository!
    private var createdDocumentIDs: [Int] = []

    override func setUpWithError() throws {
        environment = try Environment.load()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("PaperlessSyncE2E-\(UUID().uuidString)")
        watchDirectory = root.appendingPathComponent("watch")
        archiveDirectory = root.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
        manager = DatabaseManager(path: IsolatedRuntime.temporaryDatabasePath())
        try manager.open()
        repository = CompositeSyncRepository(dbManager: manager)
    }

    override func tearDown() async throws {
        for id in createdDocumentIDs {
            await trashDocument(id: id)
        }
        createdDocumentIDs = []
        // A DELETE or task lookup can fail transiently (a resolver briefly handing back a public
        // address behind a bot challenge, say), so also sweep by the fixture's title prefix.
        // Guard on `environment` first: when `setUpWithError` throws `XCTSkip` (no
        // PAPERLESSSYNC_E2E_BASE_URL set), tearDown still runs but `environment` was never assigned,
        // and force-unwrapping it here would crash the whole `swift test` process rather than
        // just skip this one test.
        if environment != nil {
            await trashLeftoverTestDocuments()
        }
        manager?.close()
        if let root = watchDirectory?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - Tests

    func testConnectionTestSucceedsThroughProxyHeaders() async throws {
        let message = try await testPaperlessConnection(
            url: environment.baseURL, token: environment.token, extraHeaders: environment.headers
        )
        XCTAssertTrue(message.hasPrefix("Connected"), "Unexpected connection-test result: \(message)")
    }

    func testMoveToArchiveWaitsForServerConfirmationThenMovesTheFile() async throws {
        let file = try writeUniquePDF(named: "paperlesssync-e2e-\(UUID().uuidString.prefix(8)).pdf")
        let engine = try makeEngine(action: .moveToArchive)
        _ = try repository.addFile(file.path, fileSize: fileSize(file), initialStatus: .pending)

        // First cycle: bytes accepted, row parked on the consume task, original untouched.
        let parked = try await runUntilAccepted(engine: engine, file: file)
        XCTAssertEqual(parked.status, QueueStatus.awaitingConfirmation.rawValue, "row: \(parked)")
        let taskID = try XCTUnwrap(parked.taskID, "server returned no task id")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "file must stay until confirmed")

        // Later cycles: poll once per cycle until the server's verdict arrives.
        let final = try await runUntilSettled(engine: engine, file: file)
        if let documentID = await documentID(forTask: taskID) { createdDocumentIDs.append(documentID) }

        XCTAssertEqual(final.status, QueueStatus.done.rawValue, "row: \(final)")
        XCTAssertNil(final.taskID, "task id is cleared once the row is settled")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "original should have been moved")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: archiveDirectory.appendingPathComponent(file.lastPathComponent).path),
            "archived copy missing"
        )
    }

    func testDuplicateVerdictKeepsTheFileAndSkipsTheRow() async throws {
        // Upload once so the server holds the content, then queue an identical copy.
        let original = try writeUniquePDF(named: "paperlesssync-e2e-dup-\(UUID().uuidString.prefix(8)).pdf")
        let bytes = try Data(contentsOf: original)
        let engine = try makeEngine(action: .trash)
        _ = try repository.addFile(original.path, fileSize: fileSize(original), initialStatus: .pending)
        let firstAccepted = try await runUntilAccepted(engine: engine, file: original)
        let firstTask = try XCTUnwrap(firstAccepted.taskID)
        let first = try await runUntilSettled(engine: engine, file: original)
        if let documentID = await documentID(forTask: firstTask) { createdDocumentIDs.append(documentID) }
        XCTAssertEqual(first.status, QueueStatus.done.rawValue, "first upload should settle: \(first)")

        let copy = watchDirectory.appendingPathComponent("copy-\(original.lastPathComponent)")
        try bytes.write(to: copy)
        try settleModificationDate(of: copy)
        _ = try repository.addFile(copy.path, fileSize: fileSize(copy), initialStatus: .pending)
        let secondTask = try await runUntilAccepted(engine: engine, file: copy).taskID
        let settled = try await runUntilSettled(engine: engine, file: copy)

        // Paperless ≥ 3 only rejects duplicates when `PAPERLESS_CONSUMER_DELETE_DUPLICATES` is on;
        // otherwise it stores the copy as a new document. Both verdicts are handled, and in
        // neither case may the local file be removed unless the server actually holds the bytes.
        switch settled.status {
        case QueueStatus.skipped.rawValue:
            XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path), "a rejected duplicate must never be trashed")
        case QueueStatus.done.rawValue:
            if let documentID = await documentID(forTask: try XCTUnwrap(secondTask)) {
                createdDocumentIDs.append(documentID)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "server stored the copy; trash expected")
        default:
            XCTFail("duplicate upload neither skipped nor done: \(settled)")
        }
    }

    // MARK: - Helpers

    private func makeEngine(action: PostUploadAction) throws -> SyncEngine {
        let repository = try XCTUnwrap(repository)
        let uploadConfig = UploadConfig(
            paperlessURL: environment.baseURL.absoluteString,
            apiToken: environment.token,
            username: "", password: "",
            applyFolderTags: false, skipDuplicates: true,
            correspondentMappings: [:], folderTagRules: [:], filenameTagRules: [:],
            filenameCorrespondentRules: [:], documentTypeRules: [:],
            postUploadAction: action.rawValue,
            archiveFolderPath: archiveDirectory.path,
            extraHeaders: environment.headers
        )
        let config = SyncRuntimeConfig(
            debounceInterval: 0, maxRetries: 3, maxFileSizeBytes: 0, showUploadProgress: false,
            uploadConfig: uploadConfig, watchPaths: [watchDirectory.path], exclusionRules: ExclusionRules(),
            networkShouldPause: false, maxConcurrentUploads: 1,
            enableHashDedup: false, enableServerSideDedup: false, correspondentMappings: [:],
            notificationsEnabled: false, notificationMode: "both",
            pauseOnLowPowerMode: false, pauseOnBattery: false, isLowPowerMode: false, isOnBattery: false
        )
        return SyncEngine(
            client: PaperlessClient(tokenStore: NoOpTokenStore()),
            syncRepo: repository, cacheRepo: CacheRepository(dbManager: try XCTUnwrap(manager)),
            isOpenProvider: { true },
            notifier: SilentNotifier(),
            runtimeConfigProvider: FixedConfig(config: config),
            progressReporter: SilentProgress()
        )
    }

    /// Cycles the engine until the server has accepted the bytes (the row carries a task id or has
    /// already settled). A first cycle can legitimately defer the row instead of uploading it: the
    /// 2 s quiet period (`SyncEngine.freshnessGuardDeferral`) treats a just-written fixture as a
    /// file still being copied, and reading the task id after only one batch raced that guard.
    private func runUntilAccepted(engine: SyncEngine, file: URL) async throws -> QueueRow {
        let deadline = Date().addingTimeInterval(60)
        var current = try row(for: file)
        while Date() < deadline {
            await engine.runOneBatchForTesting()
            current = try row(for: file)
            let settled: Set<String> = [QueueStatus.done.rawValue, QueueStatus.skipped.rawValue, QueueStatus.failed.rawValue]
            if current.taskID != nil || settled.contains(current.status) { return current }
            try await Task.sleep(for: .seconds(3))
        }
        XCTFail("Row for \(file.lastPathComponent) was never accepted by the server: \(current)")
        return current
    }

    /// Backdates the fixture so the engine's quiet-period guard sees a file that finished writing.
    private func settleModificationDate(of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: url.path)
    }

    /// Cycles the engine until the row leaves `awaiting_confirmation`/`pending`/`processing`.
    private func runUntilSettled(engine: SyncEngine, file: URL) async throws -> QueueRow {
        let deadline = Date().addingTimeInterval(environment.timeout)
        var current = try row(for: file)
        while Date() < deadline {
            let settled: Set<String> = [QueueStatus.done.rawValue, QueueStatus.skipped.rawValue, QueueStatus.failed.rawValue]
            if settled.contains(current.status) { return current }
            try await Task.sleep(for: .seconds(5))
            await engine.runOneBatchForTesting()
            current = try row(for: file)
        }
        XCTFail("Row for \(file.lastPathComponent) never settled within \(environment.timeout)s: \(current)")
        return current
    }

    private func row(for file: URL) throws -> QueueRow {
        try manager.sync { db in
            var stmt: OpaquePointer?
            let sql = "SELECT status, task_id, retries, last_error FROM queue WHERE file_path = ?"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw DatabaseError.prepareFailed }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, file.path, -1, DatabaseManager.SQLITE_TRANSIENT_PTR)
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw DatabaseError.executionFailed }
            func text(_ column: Int32) -> String? {
                sqlite3_column_text(stmt, column).map { String(cString: $0) }
            }
            return QueueRow(
                status: text(0) ?? "", taskID: text(1), retries: Int(sqlite3_column_int(stmt, 2)), lastError: text(3)
            )
        }
    }

    private func writeUniquePDF(named name: String) throws -> URL {
        let marker = "Paperless Sync E2E \(UUID().uuidString) \(Date().timeIntervalSince1970)"
        let stream = "BT /F1 14 Tf 72 720 Td (\(marker)) Tj ET"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R "
                + "/Resources << /Font << /F1 5 0 R >> >> >>",
            "<< /Length \(stream.utf8.count) >>stream\n\(stream)\nendstream",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
        ]
        var out = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(out.utf8.count)
            out += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = out.utf8.count
        out += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { out += String(format: "%010d 00000 n \n", offset) }
        out += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        let url = watchDirectory.appendingPathComponent(name)
        try Data(out.utf8).write(to: url)
        try settleModificationDate(of: url)
        return url
    }

    private func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64) ?? 0
    }

    // MARK: - Direct API helpers (cleanup and document lookup)

    private func request(_ path: String, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: environment.baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !environment.token.isEmpty {
            request.setValue("Token \(environment.token)", forHTTPHeaderField: "Authorization")
        }
        for (key, value) in environment.headers { request.setValue(value, forHTTPHeaderField: key) }
        return request
    }

    private func documentID(forTask taskID: String) async -> Int? {
        var components = URLComponents(url: environment.baseURL.appendingPathComponent("api/tasks/"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "task_id", value: taskID)]
        guard let url = components?.url else { return nil }
        var req = request("api/tasks/")
        req.url = url
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              case .success(let documentID) = PaperlessTransport.parseTaskState(from: data, taskID: taskID)
        else { return nil }
        return documentID
    }

    private func trashDocument(id: Int) async {
        _ = try? await URLSession.shared.data(for: request("api/documents/\(id)/", method: "DELETE"))
    }

    /// Every fixture title starts with `paperlesssync-e2e-` or `copy-paperlesssync-e2e-`; nothing else on
    /// the server does, so trashing whatever still carries the prefix only ever removes our own
    /// leftovers.
    private func trashLeftoverTestDocuments() async {
        for prefix in ["paperlesssync-e2e-", "copy-paperlesssync-e2e-"] {
            var components = URLComponents(
                url: environment.baseURL.appendingPathComponent("api/documents/"), resolvingAgainstBaseURL: false
            )
            components?.queryItems = [
                URLQueryItem(name: "title__istartswith", value: prefix),
                URLQueryItem(name: "fields", value: "id,title"),
                URLQueryItem(name: "page_size", value: "100")
            ]
            guard let url = components?.url else { continue }
            var req = request("api/documents/")
            req.url = url
            guard let (data, _) = try? await URLSession.shared.data(for: req),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = object["results"] as? [[String: Any]]
            else { continue }
            for row in results {
                guard let id = row["id"] as? Int, let title = row["title"] as? String, title.hasPrefix(prefix) else { continue }
                await trashDocument(id: id)
            }
        }
    }
}
