// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Synchronization
import XCTest

final class CloudPlaceholderIntakeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("placeholder-intake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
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
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(mockRepo.addFileCalls.filter { $0.path == fileURL.path }.count, 1, "Queued once it is downloaded")
    }
}
