// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import SQLite3
import Synchronization
import XCTest

final class CloudPlaceholderIntakeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("placeholder-intake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    /// Polls up to `timeout` seconds for `condition`, so a loaded machine only slows the test down.
    private func eventually(timeout: TimeInterval = 8, _ condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// An event for a cloud placeholder is dropped without queueing; the same file is queued once it is local.
    func testIntake_skipsCloudPlaceholderUntilItIsLocal() async throws {
        let mockRepo = MockQueueRepository()
        let local = Mutex(false)
        let intake = FileEventIntake(
            syncRepo: mockRepo, settleDelay: .milliseconds(20), confirmDelay: .milliseconds(20),
            unstableRetryDelay: .milliseconds(50), minimumQuietPeriod: 0,
            placeholders: CloudPlaceholderGate(
                isDataless: { _ in !local.withLock { $0 } }, deferred: DeferredPlaceholders(fileURL: nil)
            )
        )
        let fileURL = tempDir.appendingPathComponent("evicted.pdf")
        try Data("content".utf8).write(to: fileURL)

        intake.submit(path: fileURL.path, exclusions: .none)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(mockRepo.addFileCalls.isEmpty, "A placeholder must not be queued")

        local.withLock { $0 = true }
        intake.submit(path: fileURL.path, exclusions: .none)
        let queued = try await eventually { mockRepo.addFileCalls.contains { $0.path == fileURL.path } }
        XCTAssertTrue(queued, "Queued once it is downloaded")
        XCTAssertEqual(mockRepo.addFileCalls.filter { $0.path == fileURL.path }.count, 1)
    }

    /// A full queue refuses the downloaded file, so it must stay deferred for a later scan.
    func testDeferralSurvivesAFullQueue() async throws {
        let database = DatabaseManager(path: ":memory:")
        try database.open()
        defer { database.close() }
        let rows = QueueRepository.maxQueueSize
        try database.sync { db in
            let sql = """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows))
            INSERT INTO queue (file_path, status, created_at, updated_at, file_size, file_mtime)
            SELECT '/full/' || i, 'done', 1, 1, 10, 1 FROM n;
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        let repo = CompositeSyncRepository(dbManager: database)
        let fileURL = tempDir.appendingPathComponent("downloaded.pdf")
        try Data("content".utf8).write(to: fileURL)
        let store = DeferredPlaceholders(fileURL: nil)
        store.add(fileURL.path)
        let intake = FileEventIntake(
            syncRepo: repo, settleDelay: .milliseconds(20), confirmDelay: .milliseconds(20),
            unstableRetryDelay: .milliseconds(50), minimumQuietPeriod: 0,
            placeholders: CloudPlaceholderGate(isDataless: { _ in false }, deferred: store)
        )

        intake.submit(path: fileURL.path, exclusions: .none)
        let handled = try await eventually { !intake.hasUncommittedEvents }
        XCTAssertTrue(handled)
        XCTAssertTrue(repo.notifications.capacity.isFull, "The queue refused the file")
        XCTAssertTrue(store.contains(fileURL.path))
    }

    /// A placeholder event stays unresolved until its deferral is on disk, then resolves on a later retry.
    func testPlaceholderEventStaysUnresolvedUntilTheDeferralIsSaved() async throws {
        let missing = tempDir.appendingPathComponent("later", isDirectory: true)
        let store = DeferredPlaceholders(fileURL: missing.appendingPathComponent("state.json"))
        let intake = FileEventIntake(
            syncRepo: MockQueueRepository(), settleDelay: .milliseconds(20), confirmDelay: .milliseconds(20),
            unstableRetryDelay: .milliseconds(50), minimumQuietPeriod: 0,
            placeholders: CloudPlaceholderGate(isDataless: { _ in true }, deferred: store)
        )
        let fileURL = tempDir.appendingPathComponent("evicted.pdf")
        try Data("content".utf8).write(to: fileURL)

        intake.submit(path: fileURL.path, exclusions: .none)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(intake.hasUncommittedEvents, "An unsaved deferral keeps the event pending")

        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        let resolved = try await eventually { !intake.hasUncommittedEvents }
        XCTAssertTrue(resolved, "The event resolves once the deferral is durable")
        XCTAssertTrue(store.contains(fileURL.path))
    }
}
