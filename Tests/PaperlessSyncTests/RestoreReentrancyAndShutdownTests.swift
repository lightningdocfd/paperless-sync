// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest

@testable import PaperlessSyncCore

/// Restore must refuse a second concurrent restore, never rearm a shut-down engine, and leave the first engine start to the startup task.
@MainActor
final class RestoreReentrancyAndShutdownTests: XCTestCase {
    private var scratch: URL!

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-reentrancy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func makeBackup() throws -> URL {
        let source = DatabaseManager(path: scratch.appendingPathComponent("src-\(UUID().uuidString).db").path)
        try source.open()
        let url = scratch.appendingPathComponent("backup-\(UUID().uuidString).db")
        try source.backupDatabase(to: url)
        source.close()
        return url
    }

    func testSecondRestoreWhileOneIsRunningIsRefusedWithoutStateChange() async throws {
        let controller = IsolatedRuntime.makeController()
        let backup = try makeBackup()
        await controller.syncEngine.addActiveUploadForTesting(5)
        let first = Task { @MainActor in try? await controller.restoreDatabase(from: backup) }
        for _ in 0..<200 where !controller.isRestoring { await Task.yield() }
        XCTAssertTrue(controller.isRestoring)

        do {
            try await controller.restoreDatabase(from: backup)
            XCTFail("a concurrent restore must be refused")
        } catch {
            XCTAssertEqual(error as? RestoreQuiesceError, .restoreInProgress)
        }
        _ = await first.value
        XCTAssertFalse(controller.isRestoring)
    }

    func testRestoreAfterAppShutdownDoesNotRearmTheEngine() async throws {
        let controller = IsolatedRuntime.makeController()
        let backup = try makeBackup()
        await controller.shutdownAndWait()

        try? await controller.restoreDatabase(from: backup)
        try await Task.sleep(nanoseconds: 300_000_000)
        await controller.syncEngine.start()

        let running = await controller.syncEngine.isRunning
        XCTAssertFalse(running, "a shut-down engine must stay shut down")
    }

    func testRestoreAfterLaunchFailureLeavesTheFirstEngineStartToTheStartupTask() async throws {
        let blocked = scratch.appendingPathComponent("paperlesssync.db")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        let runtime = PaperlessSyncRuntime.makeLive(databasePath: blocked.path)
        let controller = AppController(dependencies: runtime.makeAppControllerDependencies())
        defer { _ = runtime }
        XCTAssertTrue(controller.uiOrchestrator.dbOpenFailed)
        let backup = try makeBackup()

        try await controller.restoreDatabase(from: backup)
        try await Task.sleep(nanoseconds: 300_000_000)

        let running = await controller.syncEngine.isRunning
        XCTAssertFalse(running, "recovery must finish before the engine's first start")
        controller.shutdown()
    }
}
