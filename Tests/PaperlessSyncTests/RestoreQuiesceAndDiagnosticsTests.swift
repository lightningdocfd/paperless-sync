// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// The in-app restore path (quiesce, swap, reopen), the database-unavailable banner text, and the
/// diagnostics export's off-main reads, snapshot wiring and exclusion-rule summary.
/// A client whose confirmation poll suspends until the test releases it.
private actor GatedPollClient: PaperlessUploading {
    private(set) var pollEntered = false
    private var gate: CheckedContinuation<Void, Never>?

    func release() { gate?.resume(); gate = nil }

    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState {
        pollEntered = true
        await withCheckedContinuation { gate = $0 }
        return .success(documentID: 9)
    }

    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {}
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    func fetchRemoteTags(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] { [:] }
    nonisolated func computeSHA256(url: URL) throws -> String { try ChecksumUtility.computeSHA256(url: url) }
    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool { false }
    func upload(
        filePath: String, routing: SyncRoutingDecision, uploadConfig: UploadConfig,
        timeout: TimeInterval?, progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> UploadReceipt { .unverified("unused", taskID: "task-1") }
}

@MainActor
final class RestoreQuiesceAndDiagnosticsTests: XCTestCase {
    private static var retained: [PaperlessSyncRuntime] = []

    private var scratch: URL!

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-quiesce-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: - Helpers

    private func exec(_ manager: DatabaseManager, _ sql: String) throws {
        try manager.sync { handle in
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw DatabaseError.executionFailed }
        }
    }

    private func status(_ manager: DatabaseManager, path: String) throws -> String? {
        try manager.sync { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT status FROM queue WHERE file_path = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
            return String(cString: text)
        }
    }

    private func insert(_ manager: DatabaseManager, path: String, status: String) throws {
        try exec(manager, "INSERT INTO queue (file_path, status, created_at, updated_at) VALUES ('\(path)', '\(status)', 1, 1);")
    }

    private func makeBackup(path: String, status: String) throws -> URL {
        let source = DatabaseManager(path: scratch.appendingPathComponent("src-\(UUID().uuidString).db").path)
        try source.open()
        try insert(source, path: path, status: status)
        let url = scratch.appendingPathComponent("backup-\(UUID().uuidString).db")
        try source.backupDatabase(to: url)
        source.close()
        return url
    }

    // MARK: - Restore quiesces the engine

    func testRestoreReplacesRowsAndReturnsRestoredProcessingRowsToPending() async throws {
        let controller = IsolatedRuntime.makeController()
        try insert(controller.db, path: "/live/1", status: "pending")
        let backup = try makeBackup(path: "/backup/1", status: "processing")

        try await controller.restoreDatabase(from: backup)

        XCTAssertNil(try status(controller.db, path: "/live/1"))
        XCTAssertEqual(try status(controller.db, path: "/backup/1"), "pending")
        XCTAssertFalse(controller.uiOrchestrator.dbOpenFailed)
    }

    func testRestoreRefusesWhileAnUploadIsStillInFlightAndLeavesTheDatabaseAlone() async throws {
        let controller = IsolatedRuntime.makeController()
        try insert(controller.db, path: "/live/1", status: "pending")
        let backup = try makeBackup(path: "/backup/1", status: "pending")
        await controller.syncEngine.addActiveUploadForTesting(5)

        do {
            try await controller.restoreDatabase(from: backup)
            XCTFail("restore must not run under an in-flight upload")
        } catch {
            XCTAssertTrue(error is RestoreQuiesceError)
        }
        XCTAssertEqual(try status(controller.db, path: "/live/1"), "pending")
        XCTAssertNil(try status(controller.db, path: "/backup/1"))
    }

    func testFailedRestoreWithAClosedDatabaseRaisesTheBannerWithTheCause() async throws {
        let controller = IsolatedRuntime.makeController()
        let garbage = scratch.appendingPathComponent("garbage.db")
        try Data("not a database".utf8).write(to: garbage)
        controller.db.close()

        do {
            try await controller.restoreDatabase(from: garbage)
            XCTFail("restore of a garbage file must fail")
        } catch {}

        XCTAssertTrue(controller.uiOrchestrator.dbOpenFailed)
        XCTAssertFalse(controller.dbOpenFailureMessage.isEmpty)
        XCTAssertTrue(controller.dbOpenFailureMessage.contains("Restore"))
    }

    func testFailedRestoreWithAnOpenDatabaseRaisesNoBanner() async throws {
        let controller = IsolatedRuntime.makeController()
        let garbage = scratch.appendingPathComponent("garbage.db")
        try Data("not a database".utf8).write(to: garbage)

        do {
            try await controller.restoreDatabase(from: garbage)
            XCTFail("restore of a garbage file must fail")
        } catch {}

        XCTAssertFalse(controller.uiOrchestrator.dbOpenFailed)
    }

    // MARK: - Engine loop

    func testRestoreWaitsForACycleBlockedInConfirmationPollingBeforeSwapping() async throws {
        let client = GatedPollClient()
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: IsolatedRuntime.temporaryDatabasePath())
        Self.retained.append(runtime)
        let base = runtime.makeAppControllerDependencies()
        let watched = scratch.appendingPathComponent("watched")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        let file = watched.appendingPathComponent("a.pdf")
        try Data("alpha".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: file.path)
        let engineRepo = base.syncRepo
        let engineCache = runtime.cacheRepo
        let engineDB = base.db
        let dependencies = AppControllerDependencies(
            monitor: base.monitor, db: base.db, syncRepo: base.syncRepo,
            connectionSettings: base.connectionSettings, syncSettings: base.syncSettings,
            notificationSettings: base.notificationSettings, powerSettings: base.powerSettings,
            generalSettings: base.generalSettings, networkMonitor: base.networkMonitor,
            powerMonitor: base.powerMonitor, notificationManager: base.notificationManager,
            uiOrchestrator: base.uiOrchestrator,
            makeSyncEngine: { _ in
                SyncEngine(
                    client: client, syncRepo: engineRepo, cacheRepo: engineCache,
                    isOpenProvider: { engineDB.isOpen }, notifier: MockNotifier(),
                    runtimeConfigProvider: MockRuntimeConfigProvider(
                        config: makeTestRuntimeConfig(watchPaths: [watched.path], maxRetries: 3)),
                    progressReporter: MockProgressReporter())
            },
            startBackgroundWork: true, paperlessClient: nil)
        let controller = AppController(dependencies: dependencies)
        let item = try { () throws -> Int64 in
            _ = try controller.syncRepo.addFile(file.path, fileSize: 5, initialStatus: .pending, skippedReason: nil)
            return try XCTUnwrap(controller.syncRepo.getHistory(limit: 10).first).id
        }()
        try controller.syncRepo.setAwaitingConfirmation(id: item, taskID: "task-1")
        let backup = try makeBackup(path: "/backup/1", status: "pending")

        try await Task.sleep(for: .milliseconds(300))
        await controller.syncEngine.triggerSync()
        for _ in 0..<100 where await !client.pollEntered { try await Task.sleep(for: .milliseconds(50)) }
        let entered = await client.pollEntered
        XCTAssertTrue(entered, "the cycle never reached the confirmation poll")

        let restore = Task { @MainActor in try await controller.restoreDatabase(from: backup) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(try status(controller.db, path: file.path), "the file was swapped while a cycle was still running")
        await client.release()
        try await restore.value

        // The restarted engine may already have claimed the restored row.
        let restored = try status(controller.db, path: "/backup/1")
        XCTAssertTrue(["pending", "processing"].contains(restored ?? ""), "unexpected status \(restored ?? "nil")")
        XCTAssertNil(try status(controller.db, path: file.path))
    }

    func testRestoreUnderAnAutomaticPauseLeavesTheEngineRunningAndAManualPauseInPlace() async throws {
        let controller = IsolatedRuntime.makeController()
        let backup = try makeBackup(path: "/backup/1", status: "pending")
        controller.setAuthPauseActive(true)
        try await controller.restoreDatabase(from: backup)
        controller.setAuthPauseActive(false)
        let pausedAfterAutomatic = await controller.syncEngine.pauseManager.isPaused
        XCTAssertFalse(pausedAfterAutomatic)

        controller.pause()
        await controller.waitForPendingPauseStateChanges()
        try await controller.restoreDatabase(from: try makeBackup(path: "/backup/2", status: "pending"))
        let pausedAfterManual = await controller.syncEngine.pauseManager.isPaused
        XCTAssertTrue(pausedAfterManual)
    }

    // MARK: - Banner text

    func testOpenFailureBannerNamesTheUnderlyingError() throws {
        let blocker = scratch.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: blocker.appendingPathComponent("paperlesssync.db").path)
        Self.retained.append(runtime)
        let controller = AppController(dependencies: runtime.makeAppControllerDependencies())

        XCTAssertTrue(controller.uiOrchestrator.dbOpenFailed)
        let detail = try XCTUnwrap(controller.dbOpenFailureDetail)
        XCTAssertFalse(detail.isEmpty)
        XCTAssertTrue(controller.dbOpenFailureMessage.contains(detail))
        XCTAssertTrue(controller.dbOpenFailureMessage.contains("Restore"))
    }

    func testStalledWordingDiffersWhenTheDatabaseIsClosed() {
        let controller = IsolatedRuntime.makeController()
        let open = controller.detailText(for: .engineStalled)
        controller.db.close()
        let closed = controller.detailText(for: .engineStalled)
        XCTAssertNotEqual(open, closed)
        XCTAssertFalse(closed.contains("repeated failures"))
    }

    // MARK: - Diagnostics

    func testDiagnosticsSnapshotReflectsTheSecondaryReachability() {
        let controller = IsolatedRuntime.makeController()
        controller.networkMonitor.isSecondaryReachable = true
        XCTAssertTrue(controller.diagnosticsSnapshot().secondaryReachable)
        controller.networkMonitor.isSecondaryReachable = false
        XCTAssertFalse(controller.diagnosticsSnapshot().secondaryReachable)
    }

    func testExclusionRuleSummaryNeverContainsTheRuleText() {
        for kind in CustomExclusionKind.allCases {
            let summary = DiagnosticsExporter.exclusionRuleSummary(CustomExclusionRule(kind: kind, value: "ClientAcme"))
            XCTAssertFalse(summary.contains("ClientAcme"), "\(kind) leaked its value: \(summary)")
            XCTAssertTrue(summary.contains(kind.rawValue))
        }
    }

    func testExportReadsTheDatabaseWithoutBlockingTheMainActor() async throws {
        let controller = IsolatedRuntime.makeController()
        let repo = controller.syncRepo
        let db = controller.db
        let settings = DiagnosticsSettingsSources(
            connection: controller.connectionSettings, sync: controller.syncSettings,
            notification: controller.notificationSettings, power: controller.powerSettings)
        let snapshot = controller.diagnosticsSnapshot()
        let url = scratch.appendingPathComponent("diag.json")

        // Hold the database queue so the export's reads cannot finish until released.
        let released = DispatchSemaphore(value: 0)
        let held = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? db.sync { _ in held.signal(); released.wait() }
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { held.wait(); continuation.resume() }
        }

        let exportTask = Task { @MainActor in
            try await DiagnosticsExporter.exportOffMain(to: url, settings: settings, db: repo, appSnapshot: snapshot)
        }
        // Reaching this point while the export is blocked on the database proves the main actor is free.
        try await Task.sleep(for: .milliseconds(150))
        let exportFinishedEarly = FileManager.default.fileExists(atPath: url.path)
        released.signal()
        try await exportTask.value

        XCTAssertFalse(exportFinishedEarly)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
